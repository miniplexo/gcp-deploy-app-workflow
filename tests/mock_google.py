#!/usr/bin/env python3
"""Tiny stand-in for the Google APIs used by preflight-run.py (tests only).
Usage: mock_google.py PORTFILE CONFIG.json   CONFIG: {"grants": {"<path substring>": [permissions] | 404 | 403}}"""
import http.server
import json
import sys


class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _reply(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        if self.headers.get("Authorization") != "Bearer test-token":
            self.send_response(401); self.end_headers(); return
        for key, val in CFG["grants"].items():
            if key in self.path:
                if isinstance(val, int):
                    self.send_response(val); self.send_header("Content-Type", "application/json"); self.end_headers()
                    self.wfile.write(json.dumps({"error": {"message": "mock error %d" % val}}).encode()); return
                self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
                self.wfile.write(json.dumps({"permissions": val}).encode()); return
        self.send_response(404); self.end_headers()

    do_GET = do_POST = _reply


CFG = json.load(open(sys.argv[2]))
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_address[1]))
srv.serve_forever()
