#!/usr/bin/env python3
"""Fill prompts/root.md for one task.

Usage: build_prompt.py TEMPLATE CONTEXT_FILE QUESTION_FILE MAX_SUB_CALLS > task.txt
Placeholders: {{CONTEXT_CHARS}} {{CONTEXT_LINES}} {{CONTEXT_HEAD}} {{QUESTION}} {{MAX_SUB_CALLS}}
"""
import sys

template, context_file, question_file, max_calls = sys.argv[1:5]
with open(context_file, encoding="utf-8") as f:
    context = f.read()
with open(question_file, encoding="utf-8") as f:
    question = f.read().strip()
with open(template, encoding="utf-8") as f:
    text = f.read()
values = {
    "CONTEXT_CHARS": f"{len(context):,}",
    "CONTEXT_LINES": f"{context.count(chr(10)):,}",
    "CONTEXT_HEAD": context[:500].replace("```", "'''"),
    "QUESTION": question,
    "MAX_SUB_CALLS": str(max_calls),
}
for k, v in values.items():
    text = text.replace("{{" + k + "}}", v)
sys.stdout.write(text)
