"""Stand-in for a Discord webhook: logs one line per POST."""

import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Webhook(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        try:
            body = json.dumps(json.loads(body))
        except ValueError:
            pass
        print("REQUEST", self.client_address[0], body, flush=True)
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


ThreadingHTTPServer(("", 8080), Webhook).serve_forever()
