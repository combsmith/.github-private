#!/usr/bin/env python3
"""hooks-probe-stub.py: a loopback-only API error stub for the hooks probe (#2813).

Question (c) of the probe asks whether Claude Code's StopFailure hook fires when
the API answers 429 and when it answers 529, and which `error` type each reports.
The probe points the CLI's API base-URL override (ANTHROPIC_BASE_URL) at this stub
so neither status ever needs the real API. The stub listens on 127.0.0.1 only and
answers EVERY request with the one status it was started with, and an error body
in the API's shape:
    429  {"type": "error", "error": {"type": "rate_limit_error", ...}}
    529  {"type": "error", "error": {"type": "overloaded_error", ...}}

Each request appends "<METHOD> <path>" to --hits, so the probe can tell a run
that reached the stub from one that never got that far. Headers and bodies are
never recorded or logged (the CLI sends its API key header here).

Usage: hooks-probe-stub.py --status 429|529 --port-file <file> --hits <file>
The port is chosen by the OS and written to --port-file once the socket listens.
"""

import argparse
import json
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ERROR_TYPES = {
    429: ("rate_limit_error", "hooks probe: rate limited"),
    529: ("overloaded_error", "hooks probe: overloaded"),
}
MAX_BODY = 32 * 1024 * 1024


def make_handler(status, hits_path, lock):
    err_type, message = ERROR_TYPES[status]
    body = json.dumps(
        {"type": "error", "error": {"type": err_type, "message": message}},
        separators=(",", ":"),
    ).encode()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _answer(self):
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = 0
            if 0 < length <= MAX_BODY:
                self.rfile.read(length)  # drain; never kept
            with lock, open(hits_path, "a", encoding="utf-8") as fh:
                fh.write(f"{self.command} {self.path.split('?', 1)[0]}\n")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
            self.close_connection = True

        do_GET = do_POST = do_PUT = do_DELETE = _answer  # noqa: N815 (http.server naming)

        def do_HEAD(self):  # noqa: N802 (http.server naming)
            with lock, open(hits_path, "a", encoding="utf-8") as fh:
                fh.write(f"HEAD {self.path.split('?', 1)[0]}\n")
            self.send_response(status)
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "close")
            self.end_headers()
            self.close_connection = True

        def log_message(self, *args):  # never echo requests to the job log
            return

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--status", required=True, type=int, choices=sorted(ERROR_TYPES))
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--hits", required=True)
    args = parser.parse_args()

    fd = os.open(args.hits, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.close(fd)

    with ThreadingHTTPServer(
        ("127.0.0.1", 0), make_handler(args.status, args.hits, threading.Lock())
    ) as server:
        tmp = args.port_file + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(str(server.server_address[1]))
        os.replace(tmp, args.port_file)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
