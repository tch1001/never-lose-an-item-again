import json
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class UploadFixture(BaseHTTPRequestHandler):
    leaked = 0
    state_lock = threading.Lock()
    stats = {}
    preview_releases = {name: threading.Event() for name in ("preempt-preview-one", "preempt-preview-two")}

    def log_message(self, format, *args):
        pass

    def respond(self, status, value, *, length=True, headers=None):
        payload = value if isinstance(value, bytes) else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        if length:
            self.send_header("Content-Length", str(len(payload)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        try:
            self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def do_GET(self):
        if self.path.startswith("/release/"):
            name = self.path.rsplit("/", 1)[-1]
            if name in self.preview_releases:
                self.preview_releases[name].set()
        with self.state_lock:
            stats = {"leaked": type(self).leaked, **self.stats}
        self.respond(200, stats)

    def do_PUT(self):
        self.do_POST()

    def do_POST(self):
        name = self.path.rsplit("/", 1)[-1]
        with self.state_lock:
            self.stats[f"{name}-requests"] = self.stats.get(f"{name}-requests", 0) + 1
        if name in {"preempt-original", "paused-cancel"}:
            self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 64 * 1024)
        if name == "disconnect":
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        if name == "cancel-body":
            time.sleep(3)
            return
        length = int(self.headers.get("Content-Length", 0))
        if length <= 0 or length > 8 * 1024 * 1024 or self.headers.get("Content-Type") != "image/jpeg":
            self.respond(422, {"detail": "Invalid upload headers"})
            return
        received = bytearray()
        while len(received) < length:
            chunk = self.rfile.read(min(16 * 1024, length - len(received)))
            if not chunk:
                return
            received.extend(chunk)
            with self.state_lock:
                self.stats[f"{name}-bytes"] = len(received)
            time.sleep(0.002)
        with self.state_lock:
            self.stats[f"{name}-body-complete"] = 1
        if name == "preempt-original" and (length != 8 * 1024 * 1024 or received != b"B" * length):
            self.respond(422, {"detail": "Resumed body changed"})
            return
        if name in self.preview_releases and not self.preview_releases[name].wait(15):
            self.respond(503, {"detail": "Preview release timed out"})
            return
        if name in {"preview", "original", "no-date"}:
            expected_size = {"preview": 256 * 1024, "original": 8 * 1024 * 1024, "no-date": 1024}[name]
            expected_timestamp = "1750000000125.0" if name == "original" else None
            if (len(received) != expected_size or received != b"B" * expected_size
                    or self.command != ("PUT" if name == "preview" else "POST")
                    or self.headers.get("X-Captured-At-Unix-Milliseconds") != expected_timestamp):
                self.respond(422, {"detail": "Upload bytes, method or timestamp changed"})
                return
        if name in {"cancel", "timeout", "cancel-preview"}:
            time.sleep(3)
        if name in {"409", "413", "503"}:
            self.respond(int(name), {"detail": "Fixture rejection"})
        elif name == "redirect":
            self.respond(307, {}, headers={"Location": f"http://localhost:{self.server.server_port}/leaked"})
        elif name == "leaked":
            with self.state_lock:
                type(self).leaked += 1
            self.respond(500, {})
        elif name in {"large-response", "unknown-response"}:
            self.respond(200, b"x" * (64 * 1024 + 1), length=name != "unknown-response")
        elif name == "malformed":
            self.respond(200, b"not json")
        elif name == "missing-queued":
            self.respond(200, {"source_id": "fixture-source"})
        elif name == "empty-source":
            self.respond(200, {"source_id": " ", "queued_for_inference": True})
        elif self.command == "PUT":
            self.respond(200, {"capture_id": "wrong" if name == "mismatch" else name})
        else:
            self.respond(200, {"source_id": f"source-{name}", "queued_for_inference": name != "retry"})


if __name__ == "__main__":
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), UploadFixture)
    print(f"http://127.0.0.1:{server.server_port}", flush=True)
    server.serve_forever()
