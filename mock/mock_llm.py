#!/usr/bin/env python3
"""Scriptable OpenAI-compatible chat-completions mock for $0 structural tests.

dsh reaches it through a custom pi-ai route (config/overlays/mock.yml). Two models:

- mock-root: replays a fixed list of steps, one per request that offers tools (a tool call or a
  text reply). Requests without tools (side calls such as session titles) get a fixed reply.
- mock-sub:  answers by regex rules over the prompt, with optional delay and injected failures.

Every request body is appended to <log-dir>/requests.jsonl. That file is the ground truth
for "what did the model see", which the structural checks rely on.

Script file (JSON):
{
  "root": [
    {"run_code": {"code": "...", "description": "..."}},
    {"tool": "<name>", "args": {...}},
    {"text": "final answer"}
  ],
  "sub": {
    "rules": [
      {"match": "<regex>", "reply": "<template>", "delay_s": 1.0,
       "fail_first": 2, "fail_status": 503}
    ],
    "default": {"reply": "SUB len={len} sha={sha8}"}
  }
}
Reply templates may use {len} (prompt chars), {sha8} (first 8 hex of the prompt's SHA-256),
{head} (first 40 chars) and the regex's named groups.

Usage: mock_llm.py --script FILE --log-dir DIR [--port 0] [--port-file FILE]
Only binds 127.0.0.1.
"""
import argparse
import hashlib
import json
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT_MODEL = "mock-root"
SUB_MODEL = "mock-sub"


class State:
    def __init__(self, script, log_dir):
        self.script = script
        self.log_dir = log_dir
        self.lock = threading.Lock()
        self.seq = 0
        self.root_step = 0
        self.rule_hits = {}
        self.calls = 0

    def next_seq(self):
        with self.lock:
            self.seq += 1
            return self.seq

    def log(self, name, record):
        with self.lock:
            with open(f"{self.log_dir}/{name}", "a", encoding="utf-8") as f:
                f.write(json.dumps(record, ensure_ascii=False) + "\n")


def prompt_text(body):
    """Concatenate the text of every message (system, user, tool results)."""
    parts = []
    for m in body.get("messages", []):
        c = m.get("content")
        if isinstance(c, str):
            parts.append(c)
        elif isinstance(c, list):
            parts.extend(p.get("text", "") for p in c if isinstance(p, dict))
    return "\n".join(parts)


def last_user_text(body):
    for m in reversed(body.get("messages", [])):
        if m.get("role") == "user":
            c = m.get("content")
            if isinstance(c, str):
                return c
            if isinstance(c, list):
                return "\n".join(p.get("text", "") for p in c if isinstance(p, dict))
    return ""


def estimate_tokens(body):
    # Deterministic stand-in for a tokenizer: about 4 characters per token over the whole request.
    return max(1, len(json.dumps(body.get("messages", []), ensure_ascii=False)) // 4 +
               len(json.dumps(body.get("tools", []), ensure_ascii=False)) // 4)


def root_reply(state):
    steps = state.script.get("root", [])
    with state.lock:
        i = state.root_step
        state.root_step += 1
    if i >= len(steps):
        return {"text": "MOCK: root script exhausted"}, i
    return steps[i], i


def sub_reply(state, prompt):
    sub = state.script.get("sub", {})
    for idx, rule in enumerate(sub.get("rules", [])):
        m = re.search(rule.get("match", ""), prompt, re.S)
        if not m:
            continue
        with state.lock:
            hits = state.rule_hits.get(idx, 0) + 1
            state.rule_hits[idx] = hits
        fail_first = int(rule.get("fail_first", 0))
        if hits <= fail_first:
            return None, rule, int(rule.get("fail_status", 503)), m
        return rule.get("reply", ""), rule, 200, m
    default = sub.get("default", {"reply": "SUB len={len} sha={sha8}"})
    return default.get("reply", ""), default, 200, None


def render(template, prompt, match):
    values = {"len": len(prompt), "sha8": hashlib.sha256(prompt.encode()).hexdigest()[:8],
              "head": prompt[:40]}
    if match:
        values.update({k: v for k, v in match.groupdict().items() if v is not None})
    try:
        return template.format(**values)
    except (KeyError, IndexError, ValueError):
        return template


class Handler(BaseHTTPRequestHandler):
    server_version = "mock-llm/1"

    def log_message(self, fmt, *args):  # keep stderr quiet; requests.jsonl is the log
        pass

    def _json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self._json(200, {"object": "list", "data": [
                {"id": ROOT_MODEL, "object": "model"}, {"id": SUB_MODEL, "object": "model"}]})
        else:
            self._json(404, {"error": {"message": "not found"}})

    def do_POST(self):
        state: State = self.server.state
        if not self.path.rstrip("/").endswith("/chat/completions"):
            self._json(404, {"error": {"message": "not found"}})
            return
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or b"{}")
        seq = state.next_seq()
        t0 = time.time()
        model = body.get("model", "")
        state.log("requests.jsonl", {"seq": seq, "t": t0, "model": model, "body": body})

        if model == SUB_MODEL:
            prompt = last_user_text(body)
            reply, rule, status, match = sub_reply(state, prompt)
            delay = float(rule.get("delay_s", 0)) if rule else 0.0
            if delay:
                time.sleep(delay)
            if status != 200:
                state.log("responses.jsonl", {"seq": seq, "model": model, "status": status,
                                              "t_start": t0, "t_end": time.time()})
                self._json(status, {"error": {"code": status, "message": f"mock injected {status}",
                                              "status": "UNAVAILABLE"}})
                return
            step = {"text": render(reply, prompt, match)}
        elif not body.get("tools"):
            # Side requests to the default model without tools (e.g. session titles) must not
            # consume root script steps.
            step = {"text": "Mock session"}
        else:
            step, index = root_reply(state)
            delay = float(step.get("delay_s", 0))
            if delay:
                time.sleep(delay)

        usage = {"prompt_tokens": estimate_tokens(body), "completion_tokens": 0}
        if "run_code" in step:
            tool_name, args = "run_code", step["run_code"]
        elif "tool" in step:
            tool_name, args = step["tool"], step.get("args", {})
        else:
            tool_name, args = None, None
        text = step.get("text", "")
        arguments = json.dumps(args) if tool_name else ""
        usage["completion_tokens"] = max(1, (len(text) + len(arguments)) // 4)
        usage["total_tokens"] = usage["prompt_tokens"] + usage["completion_tokens"]
        call_id = f"call_mock_{seq}"

        state.log("responses.jsonl", {"seq": seq, "model": model, "status": 200, "t_start": t0,
                                      "t_end": time.time(), "tool": tool_name, "text": text[:200]})
        if body.get("stream"):
            self._stream(model, text, tool_name, arguments, call_id, usage)
        else:
            msg = {"role": "assistant", "content": text or None}
            if tool_name:
                msg["tool_calls"] = [{"id": call_id, "type": "function",
                                      "function": {"name": tool_name, "arguments": arguments}}]
            self._json(200, {"id": f"mock-{seq}", "object": "chat.completion", "model": model,
                             "choices": [{"index": 0, "message": msg,
                                          "finish_reason": "tool_calls" if tool_name else "stop"}],
                             "usage": usage})

    def _stream(self, model, text, tool_name, arguments, call_id, usage):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()

        def send(obj):
            self.wfile.write(b"data: " + json.dumps(obj).encode() + b"\n\n")
            self.wfile.flush()

        base = {"id": f"mock-{call_id}", "object": "chat.completion.chunk", "model": model}
        send({**base, "choices": [{"index": 0, "delta": {"role": "assistant"}, "finish_reason": None}]})
        if text:
            send({**base, "choices": [{"index": 0, "delta": {"content": text}, "finish_reason": None}]})
        if tool_name:
            send({**base, "choices": [{"index": 0, "delta": {"tool_calls": [{
                "index": 0, "id": call_id, "type": "function",
                "function": {"name": tool_name, "arguments": arguments}}]}, "finish_reason": None}]})
        send({**base, "choices": [{"index": 0, "delta": {},
                                   "finish_reason": "tool_calls" if tool_name else "stop"}]})
        send({**base, "choices": [], "usage": usage})
        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--script", required=True)
    ap.add_argument("--log-dir", required=True)
    ap.add_argument("--port", type=int, default=0)
    ap.add_argument("--port-file")
    a = ap.parse_args()
    with open(a.script, encoding="utf-8") as f:
        script = json.load(f)
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    srv.daemon_threads = True
    srv.state = State(script, a.log_dir)
    port = srv.server_address[1]
    if a.port_file:
        with open(a.port_file, "w") as f:
            f.write(str(port))
    print(f"mock-llm listening on 127.0.0.1:{port}", file=sys.stderr, flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
