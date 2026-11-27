"""Standalone tests for mock_llm.py (stdlib only): python3 -m unittest mock/test_mock_llm.py"""
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from http.server import ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(__file__))
import mock_llm  # noqa: E402

SCRIPT = {
    "root": [
        {"run_code": {"code": "console.log(1)", "description": "one"}},
        {"text": "done"},
    ],
    "sub": {
        "rules": [
            {"match": r"FLAKY", "reply": "recovered", "fail_first": 1, "fail_status": 503},
            {"match": r"SLOW (?P<n>\d+)", "reply": "slow {n}", "delay_s": 0.5},
        ],
        "default": {"reply": "len={len}"},
    },
}


class MockLlmTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        cls.srv = ThreadingHTTPServer(("127.0.0.1", 0), mock_llm.Handler)
        cls.srv.daemon_threads = True
        cls.srv.state = mock_llm.State(SCRIPT, cls.tmp)
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.srv.server_address[1]}/v1/chat/completions"

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()

    def post(self, model, text, tools=None):
        body = {"model": model, "messages": [{"role": "user", "content": text}], "stream": False}
        if tools:
            body["tools"] = tools
        req = urllib.request.Request(self.url, json.dumps(body).encode(),
                                     {"Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError as e:
            return e.code, json.load(e)

    def test_root_script_and_side_calls(self):
        tools = [{"type": "function", "function": {"name": "run_code"}}]
        s, r = self.post("mock-root", "go", tools)
        self.assertEqual(r["choices"][0]["message"]["tool_calls"][0]["function"]["name"], "run_code")
        s, r = self.post("mock-root", "title please")  # no tools: must not consume a step
        self.assertEqual(r["choices"][0]["message"]["content"], "Mock session")
        s, r = self.post("mock-root", "go", tools)
        self.assertEqual(r["choices"][0]["message"]["content"], "done")

    def test_sub_rules_templates_and_default(self):
        self.assertEqual(self.post("mock-sub", "abcd")[1]["choices"][0]["message"]["content"], "len=4")

    def test_injected_failure_then_recovery(self):
        self.assertEqual(self.post("mock-sub", "FLAKY")[0], 503)
        s, r = self.post("mock-sub", "FLAKY")
        self.assertEqual((s, r["choices"][0]["message"]["content"]), (200, "recovered"))

    def test_parallel_delays_overlap(self):
        t0 = time.time()
        with ThreadPoolExecutor(8) as ex:
            replies = list(ex.map(lambda i: self.post("mock-sub", f"SLOW {i}")[1], range(8)))
        elapsed = time.time() - t0
        self.assertEqual([r["choices"][0]["message"]["content"] for r in replies],
                         [f"slow {i}" for i in range(8)])
        self.assertLess(elapsed, 2.0, "8 x 0.5 s delays should overlap, not run serially (4 s)")

    def test_requests_are_recorded(self):
        self.post("mock-sub", "CANARY-123")
        with open(os.path.join(self.tmp, "requests.jsonl")) as f:
            self.assertTrue(any("CANARY-123" in line for line in f))


if __name__ == "__main__":
    unittest.main()
