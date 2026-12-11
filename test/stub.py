#!/usr/bin/env python3
"""Dev stub for auditor testing: canned EPR /health, /search and package zip
on :9911. The EAR is the real dev Caddy (task ear); ES/Kibana come from
start-local."""
import http.server
import io
import json
import os
import zipfile

PORT = int(os.environ.get("STUB_PORT", "9911"))


class H(http.server.BaseHTTPRequestHandler):
    def send(self, body: bytes, ctype: str, code: int = 200):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        p = self.path
        if p == "/health":
            return self.send(json.dumps({"status": "ok"}).encode(), "application/json")
        if p.startswith("/search"):
            return self.send(json.dumps([{"name": "system", "version": "3.5.0"}]).encode(), "application/json")
        if p.startswith("/epr/"):
            buf = io.BytesIO()
            zipfile.ZipFile(buf, "w").writestr("manifest.yml", "x" * 2000)
            return self.send(buf.getvalue(), "application/zip")
        self.send(b'{"error":"not found"}', "application/json", 404)

    def log_message(self, *a):
        pass


http.server.HTTPServer(("127.0.0.1", PORT), H).serve_forever()
