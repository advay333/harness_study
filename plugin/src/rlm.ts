/**
 * Recursive Language Model (depth 1) for DeepSeek Harness 0.2.2-rc.2.
 *
 * Registers three tools. In PTC mode they are SDK bindings the root model can only call from
 * run_code programs, so their results land in the REPL, not in the root's context:
 *
 *   rlm_context({ offset?, length? }) -> string   the long prompt (or a slice), read from contextPath
 *   llm_query({ prompt })             -> string   one sub-model call; parallel-safe under Promise.all
 *   rlm_final({ text? | path? })      -> string   saves the final answer to answerPath, ends the turn
 *
 * Every sub-call appends one JSON line to usageLogPath (timing, sizes, attempts, token usage),
 * because nothing else records sub-call tokens per call.
 */
import type { Context } from '@deepseek-ai/cordis'
import { defineTool } from '@deepseek-ai/dsh-tools'
import { BlockAssembler } from '@deepseek-ai/dsh-llm'
import { HarnessError } from '@deepseek-ai/dsh-error'
import { appendFile, mkdir, readFile, stat, writeFile } from 'node:fs/promises'
import { createHash } from 'node:crypto'
import path from 'node:path'

export const name = 'rlm'
export const inject = ['tools', 'llm']

export interface Config {
  /** pi-ai route and model for llm_query sub-calls. */
  subProvider: string
  subModel: string
  /** Reasoning effort for sub-calls; omitted follows the route default. */
  subReasoning?: string
  /** Output cap per sub-call. */
  subMaxTokens?: number
  /** Sub-calls allowed per dsh process (one headless run). */
  maxSubCalls?: number
  /** Retries per sub-call for 429/5xx failures. */
  maxRetries?: number
  /** First backoff delay; doubles per retry, capped at 30 s. */
  retryBaseMs?: number
  /** Absolute paths. */
  contextPath: string
  answerPath: string
  usageLogPath: string
}

const RETRYABLE_CODES = new Set(['SERVER', 'RATE_LIMIT', 'RATE_LIMITED', 'QUOTA', 'OVERLOADED', 'TIMEOUT', 'NETWORK', 'UNAVAILABLE'])
const MAX_BACKOFF_MS = 30_000

const textOutput = {
  schema: { type: 'string' },
  render: (_args: unknown, value: string) => [{ type: 'text', text: value }],
} as const

export function apply(ctx: Context, raw: Config) {
  const cfg = {
    subMaxTokens: 8192,
    maxSubCalls: 200,
    maxRetries: 4,
    retryBaseMs: 1000,
    ...raw,
  }
  for (const key of ['subProvider', 'subModel', 'contextPath', 'answerPath', 'usageLogPath'] as const) {
    if (!cfg[key]) throw new HarnessError(`rlm plugin: config.${key} is required`, 'RLM_CONFIG')
  }

  let subCalls = 0
  let contextCache: { mtimeMs: number; size: number; text: string } | undefined

  const logUsage = async (record: Record<string, unknown>) => {
    await mkdir(path.dirname(cfg.usageLogPath), { recursive: true })
    await appendFile(cfg.usageLogPath, JSON.stringify(record) + '\n')
  }

  const loadContext = async () => {
    const s = await stat(cfg.contextPath)
    if (!contextCache || contextCache.mtimeMs !== s.mtimeMs || contextCache.size !== s.size) {
      contextCache = { mtimeMs: s.mtimeMs, size: s.size, text: await readFile(cfg.contextPath, 'utf8') }
    }
    return contextCache.text
  }

  ctx.tools.register(defineTool({
    name: 'rlm_context',
    description:
      'Return the task context (the long input you must work over) as a string, or the slice ' +
      '[offset, offset+length). Store it in a variable, e.g. `globalThis.context = await tools.rlm_context({})`, ' +
      'and never print it whole: only what you print reaches you. Call it again if the variable is lost.',
    parameters: {
      offset: { type: 'number', description: 'Start character index (default 0)' },
      length: { type: 'number', description: 'Number of characters (default: to the end)' },
    },
    output: textOutput,
    isConcurrencySafe: () => true,
    async execute(args) {
      const text = await loadContext()
      const start = Math.max(0, Math.floor(args.offset ?? 0))
      const end = args.length === undefined ? text.length : Math.min(text.length, start + Math.max(0, Math.floor(args.length)))
      return start === 0 && end === text.length ? text : text.slice(start, end)
    },
  }))

  ctx.tools.register(defineTool({
    name: 'llm_query',
    description:
      'Ask a sub-model one question and get its answer as a string. The sub-model sees ONLY `prompt` ' +
      '(include the text it must read in the prompt). Many calls can run at once: ' +
      '`await Promise.all(chunks.map(c => tools.llm_query({ prompt: ... })))`. ' +
      'Batch work into large prompts (about 100k-200k characters each) rather than many tiny calls. ' +
      'A failed call rejects with ToolCallError; catch it if you want to continue.',
    parameters: {
      prompt: { type: 'string', required: true, description: 'Full prompt for the sub-model' },
    },
    output: textOutput,
    isConcurrencySafe: () => true,
    async execute(args, exec) {
      const id = ++subCalls
      if (id > cfg.maxSubCalls) {
        await logUsage({ id, callId: exec.callId, rejected: 'budget', t_start: Date.now() })
        throw new HarnessError(`RLM sub-call budget exhausted: at most ${cfg.maxSubCalls} llm_query calls per run`, 'RLM_BUDGET')
      }
      const t0 = Date.now()
      const failures: { code: string; status?: number; message: string }[] = []
      for (let attempt = 0; ; attempt++) {
        const asm = new BlockAssembler()
        for await (const chunk of ctx.llm.stream({
          provider: cfg.subProvider,
          model: cfg.subModel,
          ...(cfg.subReasoning ? { reasoningEffort: cfg.subReasoning } : {}),
          maxTokens: cfg.subMaxTokens,
          messages: [{ role: 'user', content: [{ type: 'text', text: args.prompt }] }],
          purpose: 'rlm-subcall',
          signal: exec.signal,
        } as any)) asm.push(chunk)

        const finish = asm.finish as any
        if (finish.kind === 'error' || finish.kind === 'aborted') {
          const f = finish.failure ?? { code: 'UNKNOWN', message: 'unknown failure' }
          failures.push({ code: f.code, status: f.status, message: String(f.message).slice(0, 300) })
          const retryable = finish.kind === 'error' &&
            (RETRYABLE_CODES.has(f.code) || f.status === 429 || (f.status ?? 0) >= 500)
          if (retryable && attempt < cfg.maxRetries && !exec.signal.aborted) {
            const delay = Math.min(MAX_BACKOFF_MS, f.providerRetryAfterMs ?? cfg.retryBaseMs * 2 ** attempt)
            await sleep(delay, exec.signal)
            continue
          }
          await logUsage({ id, callId: exec.callId, t_start: t0, t_end: Date.now(), prompt_chars: args.prompt.length,
                           attempts: attempt + 1, finish: finish.kind, failures })
          throw new HarnessError(`llm_query failed after ${attempt + 1} attempt(s): ${f.code}${f.status ? ` ${f.status}` : ''}: ${String(f.message).slice(0, 300)}`,
                                 'RLM_SUBCALL_FAILED')
        }

        const answer = asm.blocks().filter((b: any) => b.type === 'text').map((b: any) => b.text).join('')
        await logUsage({ id, callId: exec.callId, t_start: t0, t_end: Date.now(), prompt_chars: args.prompt.length,
                         answer_chars: answer.length, attempts: attempt + 1, finish: finish.kind,
                         usage: asm.usage ?? null, ...(failures.length ? { failures } : {}) })
        return answer
      }
    },
  }))

  ctx.tools.register(defineTool({
    name: 'rlm_final',
    description:
      'Submit the final answer and end the task. Pass `text` for an answer you hold in a string, or `path` ' +
      'to a file you wrote in the workspace (for very long answers). After calling it, stop.',
    parameters: {
      text: { type: 'string', description: 'The final answer' },
      path: { type: 'string', description: 'Workspace file containing the final answer (relative or absolute)' },
    },
    output: textOutput,
    async execute(args, exec) {
      if ((args.text === undefined) === (args.path === undefined)) {
        throw new HarnessError('rlm_final needs exactly one of `text` or `path`', 'RLM_FINAL_ARGS')
      }
      const body = args.text !== undefined
        ? Buffer.from(args.text, 'utf8')
        : await readFile(path.resolve(process.cwd(), args.path as string))
      await mkdir(path.dirname(cfg.answerPath), { recursive: true })
      await writeFile(cfg.answerPath, body)
      const sha256 = createHash('sha256').update(body).digest('hex')
      await writeFile(cfg.answerPath + '.json', JSON.stringify({
        bytes: body.length, sha256, source: args.text !== undefined ? 'text' : 'path', saved_at: Date.now(),
      }) + '\n')
      exec.concludeTurn()
      return `final answer saved: ${body.length} bytes, sha256 ${sha256}`
    },
  }))
}

function sleep(ms: number, signal: AbortSignal) {
  return new Promise<void>((resolve, reject) => {
    if (signal.aborted) return reject(signal.reason)
    const t = setTimeout(() => { signal.removeEventListener('abort', onAbort); resolve() }, ms)
    const onAbort = () => { clearTimeout(t); reject(signal.reason) }
    signal.addEventListener('abort', onAbort, { once: true })
  })
}
