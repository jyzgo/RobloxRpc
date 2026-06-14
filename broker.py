"""RobloxRpc broker.

本机 HTTP server. 客户端走 curl/python, plugin 长轮询拉命令、POST 结果。

Endpoints:
  Client:
    GET/POST /<any>       — 入队, 等 plugin 执行返回
    POST     /batch       — 同上, body 是 batch JSON
    GET      /_health     — broker 自身探活 (不走 plugin)
  Plugin:
    GET      /_poll       — 长轮询拿待执行命令 (max 25s)
    POST     /_result     — 上报执行结果 {id, result, error}
"""

import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

HOST = "127.0.0.1"
PORT = int(os.environ.get("ROBLOXRPC_PORT", "17788"))
POLL_TIMEOUT_S = 25
RESULT_TIMEOUT_S = 60

_lock = threading.Lock()
_pending = []        # 待 plugin 拉的命令
_results = {}        # cmd_id -> {result, error}
_waiters = {}        # cmd_id -> threading.Event (client 等结果)
_seq = 0
_new_cmd = threading.Event()


def enqueue(path, params, body):
    global _seq
    with _lock:
        _seq += 1
        cid = _seq
        _pending.append({"id": cid, "path": path, "params": params, "body": body})
        ev = threading.Event()
        _waiters[cid] = ev
    _new_cmd.set()
    return cid, ev


def wait_result(cid, ev, timeout=RESULT_TIMEOUT_S):
    fired = ev.wait(timeout=timeout)
    with _lock:
        r = _results.pop(cid, None)
        _waiters.pop(cid, None)
    return r if fired else None


def poll_pending(timeout_s=POLL_TIMEOUT_S):
    deadline = time.time() + timeout_s
    while True:
        with _lock:
            if _pending:
                taken = list(_pending)
                _pending.clear()
                return taken
        remaining = deadline - time.time()
        if remaining <= 0:
            return []
        _new_cmd.wait(timeout=remaining)
        _new_cmd.clear()


def submit_result(cid, result, error):
    with _lock:
        _results[cid] = {"result": result, "error": error}
        ev = _waiters.get(cid)
    if ev:
        ev.set()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        return

    def _send(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _read_body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0:
            return None
        raw = self.rfile.read(length)
        if not raw:
            return None
        try:
            return json.loads(raw.decode("utf-8"))
        except Exception:
            return raw.decode("utf-8", errors="replace")

    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        self._dispatch("POST")

    def _dispatch(self, method):
        parsed = urlparse(self.path)
        path = parsed.path
        params = {k: (v[0] if len(v) == 1 else v) for k, v in parse_qs(parsed.query).items()}
        body = self._read_body() if method == "POST" else None

        if path == "/_health":
            with _lock:
                return self._send(200, {
                    "ok": True,
                    "broker": "alive",
                    "pending": len(_pending),
                    "waiters": len(_waiters),
                    "seq": _seq,
                })

        if path == "/_poll":
            cmds = poll_pending()
            return self._send(200, {"commands": cmds})

        if path == "/_result":
            if not isinstance(body, dict) or "id" not in body:
                return self._send(400, {"ok": False, "error": "missing id"})
            try:
                cid = int(body["id"])
            except (TypeError, ValueError):
                return self._send(400, {"ok": False, "error": "bad id"})
            submit_result(cid, body.get("result"), body.get("error"))
            return self._send(200, {"ok": True})

        cid, ev = enqueue(path, params, body)
        r = wait_result(cid, ev)
        if r is None:
            return self._send(504, {"ok": False, "error": "timeout: plugin did not respond"})
        if r.get("error"):
            return self._send(500, {"ok": False, "error": r["error"]})
        return self._send(200, {"ok": True, "result": r.get("result")})


def main():
    server = ThreadingHTTPServer((HOST, PORT), Handler)
    print(f"RobloxRpc broker listening on http://{HOST}:{PORT}", flush=True)
    print(f"  Plugin polling:  GET  /_poll", flush=True)
    print(f"  Client example:  curl http://{HOST}:{PORT}/ping", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nshutting down", flush=True)
        server.shutdown()


if __name__ == "__main__":
    main()
