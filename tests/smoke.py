"""Broker 冒烟测试 — 不依赖 Roblox Studio.

启 broker, 起一个假 plugin (Python 长轮询 echo 回 result), 跑几个客户端调用.
验证 broker 命令分发 / batch / 超时.
"""

import json
import os
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
BROKER = "http://127.0.0.1:17788"

sys.path.insert(0, ROOT)
import rbx_rpc  # noqa


def wait_broker(timeout=5):
    end = time.time() + timeout
    while time.time() < end:
        try:
            with urllib.request.urlopen(BROKER + "/_health", timeout=1) as r:
                if r.status == 200:
                    return True
        except (urllib.error.URLError, ConnectionRefusedError):
            time.sleep(0.1)
    return False


def fake_plugin(stop_event):
    """模拟 Roblox plugin: 长轮询拿命令, echo {echo: cmd} 回 result."""
    while not stop_event.is_set():
        try:
            with urllib.request.urlopen(BROKER + "/_poll", timeout=30) as r:
                data = json.loads(r.read().decode())
            for cmd in data.get("commands", []):
                if cmd["path"] == "/_force_error":
                    res_body = {"id": cmd["id"], "error": "forced"}
                else:
                    res_body = {"id": cmd["id"], "result": {"echo": cmd}}
                req = urllib.request.Request(
                    BROKER + "/_result",
                    data=json.dumps(res_body).encode(),
                    headers={"Content-Type": "application/json"},
                )
                urllib.request.urlopen(req, timeout=5).read()
        except urllib.error.URLError:
            if stop_event.is_set(): break
            time.sleep(0.5)
        except Exception as e:
            print(f"[fake_plugin] {e}", flush=True)
            time.sleep(0.5)


def main():
    broker_script = os.path.join(ROOT, "broker.py")
    print(f"starting broker: {broker_script}")
    env = os.environ.copy()
    proc = subprocess.Popen(
        [sys.executable, "-u", broker_script],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env=env,
    )
    try:
        assert wait_broker(5), "broker didn't come up"
        print("broker up")

        stop_event = threading.Event()
        t = threading.Thread(target=fake_plugin, args=(stop_event,), daemon=True)
        t.start()
        time.sleep(0.3)

        # 1) ping
        r = rbx_rpc.ping()
        assert r.get("ok"), f"ping failed: {r}"
        assert r["result"]["echo"]["path"] == "/ping", r
        print("OK  /ping")

        # 2) GET with params
        r = rbx_rpc.tree(path="/Workspace", depth=2)
        assert r.get("ok"), r
        echoed = r["result"]["echo"]
        assert echoed["params"]["path"] == "/Workspace", echoed
        assert echoed["params"]["depth"] == "2", echoed
        print("OK  /tree (GET params)")

        # 3) POST body
        r = rbx_rpc.inst_create("/Workspace", "Part", name="X")
        assert r.get("ok"), r
        echoed = r["result"]["echo"]
        assert echoed["body"]["class"] == "Part", echoed
        assert echoed["body"]["name"] == "X", echoed
        print("OK  /inst/create (POST body)")

        # 4) Batch
        b = rbx_rpc.Batch()
        b.inst_create("/Workspace", "Part", name="A", as_="a")
        b.inst_set("/Workspace/A", "Position", [0, 5, 0], type_hint="Vector3")
        b.sleep_ms(50)
        b.inst_delete("/Workspace/A", ignore_error=True)
        r = b.run()
        assert r.get("ok"), r
        echoed = r["result"]["echo"]
        assert echoed["path"] == "/batch", echoed
        assert len(echoed["body"]["commands"]) == 4, echoed
        print("OK  /batch")

        # 5) error propagation
        r = rbx_rpc.call("/_force_error")
        assert not r.get("ok"), r
        assert r.get("error") == "forced", r
        print("OK  error propagation")

        print("\nALL PASSED")
    finally:
        stop_event = locals().get("stop_event")
        if stop_event:
            stop_event.set()
        proc.terminate()
        try:
            out, _ = proc.communicate(timeout=3)
            if out:
                print("--- broker output ---")
                print(out.decode(errors="replace"))
        except subprocess.TimeoutExpired:
            proc.kill()


if __name__ == "__main__":
    main()
