#!/usr/bin/env python3
"""otel-probe-sink.py: a loopback-only OTLP/HTTP-JSON sink for the OTel probe (#2704).

Claude Code has no file exporter. Its console exporter writes to the CLI's stdout,
which engine.sh parses as the --output-format json result, so console output would
corrupt the agent's result. The probe instead points the otlp exporter
(OTEL_EXPORTER_OTLP_PROTOCOL=http/json) at this sink. The sink listens on 127.0.0.1
only and appends each export request to a JSONL file on the runner. Nothing leaves
the runner.

One line per request:
    {"signal": "logs"|"metrics", "bytes": <body size on the wire>, "payload": <body JSON or null>}
Traces are acknowledged and dropped (out of scope for v1). The sink never logs a
request or its body. The capture is sensitive and is read only by
scripts/otel-probe-summary.sh, which prints counts, names and sizes.

Usage: otel-probe-sink.py --out <capture.jsonl> --port-file <file>
The port is chosen by the OS. It is written to --port-file once the socket is
listening, so a caller can wait for that file to appear.
"""

import argparse
import gzip
import json
import os
import threading
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SIGNALS = {"/v1/logs": "logs", "/v1/metrics": "metrics", "/v1/traces": "traces"}
MAX_BODY = 32 * 1024 * 1024


def make_handler(out_path, lock):
    class Handler(BaseHTTPRequestHandler):
        def _reply(self, code):
            body = b"{}"
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_POST(self):  # noqa: N802 (http.server naming)
            try:
                length = int(self.headers.get("Content-Length") or 0)
            except ValueError:
                length = -1
            if length < 0 or length > MAX_BODY:
                self._reply(413)
                return
            raw = self.rfile.read(length)
            signal = SIGNALS.get(self.path.split("?", 1)[0])
            if signal in ("logs", "metrics"):
                body = raw
                encoding = (self.headers.get("Content-Encoding") or "").lower()
                try:
                    if encoding == "gzip":
                        body = gzip.decompress(raw)
                    elif encoding == "deflate":
                        body = zlib.decompress(raw)
                    payload = json.loads(body)
                except Exception:  # Decompression and JSON parsing can raise various exceptions
                    payload = None
                line = json.dumps(
                    {"signal": signal, "bytes": len(raw), "payload": payload},
                    separators=(",", ":"),
                )
                with lock, open(out_path, "a", encoding="utf-8") as fh:
                    fh.write(line + "\n")
                    fh.flush()
            self._reply(200)

        def log_message(self, *args):  # never echo requests to the job log
            return

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", required=True)
    parser.add_argument("--port-file", required=True)
    args = parser.parse_args()

    # The capture is sensitive: create it owner-only before any request lands.
    fd = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.close(fd)

    server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(args.out, threading.Lock()))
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
