#!/usr/bin/env python3
"""
Simple HTTP server that drops connections on first request to test retry logic.
"""
import socket
import threading
from http.server import HTTPServer, BaseHTTPRequestHandler
import time

# Track requests per endpoint
request_counts = {}

class DropConnectionHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        print(f"[LOG] {format % args}")

    def do_GET(self):
        path = self.path
        request_counts[path] = request_counts.get(path, 0) + 1
        count = request_counts[path]

        print(f"\n📥 GET {path} - Request #{count}")

        if count == 1:
            print(f"⚠️  DROPPING connection on first attempt")
            # Close socket immediately to simulate connection drop
            self.wfile.close()
            self.rfile.close()
            self.connection.close()
            return
        else:
            print(f"✅ Responding successfully on retry (attempt #{count})")
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            response = f'{{"status": "success", "attempt": {count}, "message": "GET succeeded after retry"}}\n'
            self.wfile.write(response.encode())

    def do_POST(self):
        path = self.path
        request_counts[path] = request_counts.get(path, 0) + 1
        count = request_counts[path]

        print(f"\n📥 POST {path} - Request #{count}")

        if count == 1:
            print(f"⚠️  DROPPING connection on first attempt")
            self.wfile.close()
            self.rfile.close()
            self.connection.close()
            return
        else:
            print(f"❌ POST was retried! (attempt #{count}) - This should NOT happen with any policy")
            self.send_response(201)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            response = f'{{"status": "created", "attempt": {count}, "message": "POST was retried (unexpected)"}}\n'
            self.wfile.write(response.encode())

    def do_PUT(self):
        path = self.path
        request_counts[path] = request_counts.get(path, 0) + 1
        count = request_counts[path]

        print(f"\n📥 PUT {path} - Request #{count}")

        if count == 1:
            print(f"⚠️  DROPPING connection on first attempt")
            self.wfile.close()
            self.rfile.close()
            self.connection.close()
            return
        else:
            print(f"✅ PUT was retried! (attempt #{count}) - Expected with 'idempotent' policy")
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            response = f'{{"status": "updated", "attempt": {count}, "message": "PUT succeeded after retry"}}\n'
            self.wfile.write(response.encode())

    def do_DELETE(self):
        path = self.path
        request_counts[path] = request_counts.get(path, 0) + 1
        count = request_counts[path]

        print(f"\n📥 DELETE {path} - Request #{count}")

        if count == 1:
            print(f"⚠️  DROPPING connection on first attempt")
            self.wfile.close()
            self.rfile.close()
            self.connection.close()
            return
        else:
            print(f"✅ DELETE was retried! (attempt #{count}) - Expected with 'idempotent' policy")
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            response = f'{{"status": "deleted", "attempt": {count}, "message": "DELETE succeeded after retry"}}\n'
            self.wfile.write(response.encode())

if __name__ == '__main__':
    port = 9999
    server = HTTPServer(('', port), DropConnectionHandler)
    print(f"""
🚀 Mock Server Started on http://localhost:{port}

📋 This server will:
   - DROP connection on FIRST request to any endpoint
   - Respond successfully on SECOND request (retry)

🧪 Test Commands:

   1. Test GET with retry (should succeed):
      http_proxy=http://localhost:8888 curl -v http://localhost:{port}/api/get

   2. Test POST without retry (should fail with 502):
      http_proxy=http://localhost:8888 curl -v -X POST http://localhost:{port}/api/post

   3. Reset counters:
      curl http://localhost:{port}/reset

Expected behavior:
   - GET: First request drops, proxy retries, second succeeds ✅
   - POST: First request drops, proxy does NOT retry, client gets 502 ❌

✅ Server running. Press Ctrl+C to stop.
""")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n👋 Server stopped")
        server.shutdown()
