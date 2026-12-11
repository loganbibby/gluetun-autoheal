"""Stand-in for gluetun: an authenticated HTTP proxy whose docker health follows /tmp/healthy.

Marker files (they persist across container restarts; tests create them with docker exec):
  /tmp/stay-broken  never become healthy
  /tmp/slow-start   seconds to wait before becoming healthy
"""

import base64
import http.client
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

USER = os.environ.get("HTTPPROXY_USER", "")
PASSWORD = os.environ.get("HTTPPROXY_PASSWORD", "")
PORT = int(os.environ.get("PORT", "8888"))
HEALTHY = "/tmp/healthy"
EXPECTED_AUTH = "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()
# Blocked so a notification sent through the proxy cannot succeed.
BLOCKED_HOST = "test-discord"


class Proxy(BaseHTTPRequestHandler):
    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if USER and self.headers.get("Proxy-Authorization") != EXPECTED_AUTH:
            self.reply(407, headers=[("Proxy-Authenticate", 'Basic realm="stub"')])
            return

        url = urlsplit(self.path)
        if url.hostname == BLOCKED_HOST:
            self.reply(403)
            return

        try:
            upstream = http.client.HTTPConnection(
                url.hostname, url.port or 80, timeout=5
            )
            upstream.request("GET", url.path or "/")
            response = upstream.getresponse()
            self.reply(response.status, response.read())
        except (OSError, http.client.HTTPException):
            self.reply(502)


def mark_healthy(delay):
    time.sleep(delay)
    open(HEALTHY, "w").close()


if os.path.exists(HEALTHY):
    os.remove(HEALTHY)

# Binding happens here, so the flag below is only created once the proxy is listening.
server = ThreadingHTTPServer(("", PORT), Proxy)

if not os.path.exists("/tmp/stay-broken"):
    delay = 0
    if os.path.exists("/tmp/slow-start"):
        with open("/tmp/slow-start") as f:
            delay = int(f.read().strip())
    threading.Thread(target=mark_healthy, args=(delay,), daemon=True).start()

server.serve_forever()
