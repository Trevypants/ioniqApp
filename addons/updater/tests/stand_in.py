"""Answers the page in its tests, in place of the program.

GET /state and the orders give the state that the test put in with POST /test/state. GET /test/asked tells what the page
asked since then, and how many of its questions were open at the same time at most.
"""

from __future__ import annotations

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

LOCK = threading.Lock()
now = {"test": 0, "state": {}, "asked": [], "open": 0, "most": 0, "delay": 0.0, "broken": False}


class StandIn(BaseHTTPRequestHandler):
    def answer(self, content: object, status: int = 200) -> None:
        body = json.dumps(content).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def page(self) -> None:
        with LOCK:
            now["asked"].append(f"{self.command} {self.path}")
            now["open"] += 1
            now["most"] = max(now["most"], now["open"])
            test = now["test"]
        end = time.monotonic() + now["delay"]
        while time.monotonic() < end and now["test"] == test:
            time.sleep(0.02)
        with LOCK:
            # A question from before the last POST /test/state does not count any more
            now["open"] -= now["test"] == test
        self.answer(now["state"], 500 if now["broken"] else 200)

    def do_GET(self) -> None:
        if self.path == "/test/asked":
            self.answer({"asked": now["asked"], "most": now["most"]})
        else:
            self.page()

    def do_POST(self) -> None:
        if self.path == "/test/state":
            given = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            with LOCK:
                now.update(test=now["test"] + 1, asked=[], open=0, most=0, state=given["state"], delay=given["delay"], broken=given["broken"])
            self.answer({})
        else:
            self.page()

    def log_message(self, *_arguments: object) -> None:
        """Says nothing: the tests tell what went wrong."""


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), StandIn).serve_forever()
