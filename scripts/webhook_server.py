#!/usr/bin/env python3
"""Webhook server with per-experiment log file switching.

POST /webhooks/*        -> log event
POST /control/new-log   -> switch to a new log file (body: {"name": "vc_iv4_h8"})
POST /control/flush     -> force flush buffer
GET  /health            -> health check
"""
import json, os, sys, time, threading
from http.server import HTTPServer, BaseHTTPRequestHandler
from socketserver import ThreadingMixIn

LOG_DIR = os.environ.get("LOG_DIR", "/data/logs")
PORT = int(os.environ.get("PORT", "5000"))

_buffer = []
_lock = threading.Lock()
_log_file = None
_log_name = "default"

def open_log(name):
    global _log_file, _log_name
    flush_buf()
    if _log_file:
        _log_file.close()
    _log_name = name
    path = os.path.join(LOG_DIR, f"{name}.jsonl")
    _log_file = open(path, "w", buffering=1)
    print(f"Logging to {path}", flush=True)

def flush_buf():
    global _buffer
    with _lock:
        if _buffer and _log_file:
            _log_file.writelines(_buffer)
            _log_file.flush()
            _buffer = []

def flusher():
    while True:
        time.sleep(1)
        flush_buf()

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n)
        path = self.path

        # Control endpoints
        if path == "/control/new-log":
            try:
                data = json.loads(body)
                name = data.get("name", f"log_{int(time.time())}")
            except Exception:
                name = f"log_{int(time.time())}"
            open_log(name)
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({"log": name}).encode())
            return

        if path == "/control/flush":
            flush_buf()
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'{"flushed":true}')
            return

        # Webhook event
        t = time.time()
        topic = path.strip("/").split("/")[-1]
        try:
            p = json.loads(body)
        except Exception:
            p = {}
        line = json.dumps({"t": t, "topic": topic, "payload": p}, separators=(",", ":")) + "\n"
        with _lock:
            _buffer.append(line)
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        if self.path == "/health":
            self.send_response(200)
            self.end_headers()
            self.wfile.write(json.dumps({"status": "ok", "log": _log_name}).encode())
        else:
            self.send_response(200)
            self.end_headers()
            self.wfile.write(b'ok')

    def log_message(self, *a):
        pass

os.makedirs(LOG_DIR, exist_ok=True)
open_log("default")
threading.Thread(target=flusher, daemon=True).start()
print(f"Webhook server on :{PORT}", flush=True)
class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True

ThreadingHTTPServer(("0.0.0.0", PORT), H).serve_forever()
