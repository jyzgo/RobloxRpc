"""RobloxRpc Python client wrapper.

零依赖 (urllib only). 用法:

    from rbx_rpc import ping, inst_create, inst_set, Batch
    print(ping())

    b = Batch()
    b.inst_create("/Workspace", "Part", name="P1", as_="p1")
    b.inst_set("/Workspace/P1", "Position", [0, 10, 0], type_hint="Vector3")
    print(b.run())
"""

import json
import os
import urllib.error
import urllib.parse
import urllib.request

BROKER = os.environ.get("ROBLOXRPC_BROKER", "http://127.0.0.1:17788")
DEFAULT_TIMEOUT = 60


def _request(method, path, params=None, body=None, timeout=DEFAULT_TIMEOUT):
    url = BROKER + path
    if params:
        qs = urllib.parse.urlencode(
            {k: (",".join(map(str, v)) if isinstance(v, (list, tuple)) else v) for k, v in params.items()}
        )
        url += "?" + qs
    data = None
    headers = {"Accept": "application/json"}
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        try:
            return json.loads(raw)
        except Exception:
            return {"ok": False, "error": raw, "code": e.code}
    except urllib.error.URLError as e:
        return {"ok": False, "error": f"connection failed: {e.reason}"}


def call(path, params=None, body=None, timeout=DEFAULT_TIMEOUT):
    """通用入口。body 给 POST, 没 body 走 GET。"""
    method = "POST" if body is not None else "GET"
    return _request(method, path, params=params, body=body, timeout=timeout)


# ---- shortcuts ----------------------------------------------------------

def ping():
    return call("/ping")


def health():
    return call("/_health")


def run_state():
    return call("/run/state")


def services():
    return call("/services")


def tree(path="/", depth=3):
    return call("/tree", {"path": path, "depth": depth})


def inst_get(path, fields=None):
    p = {"path": path}
    if fields:
        p["fields"] = ",".join(fields) if isinstance(fields, (list, tuple)) else fields
    return call("/inst/get", p)


def inst_set(path, field, value, type_hint=None):
    body = {"path": path, "field": field, "value": value}
    if type_hint:
        body["type"] = type_hint
    return call("/inst/set", body=body)


def inst_create(parent, class_name, name=None):
    body = {"parent": parent, "class": class_name}
    if name:
        body["name"] = name
    return call("/inst/create", body=body)


def inst_delete(path):
    return call("/inst/delete", body={"path": path})


def inst_find(name=None, class_name=None, root="/", limit=200):
    p = {"root": root, "limit": limit}
    if name:
        p["name"] = name
    if class_name:
        p["class"] = class_name
    return call("/inst/find", p)


def inst_reparent(path, parent):
    return call("/inst/reparent", body={"path": path, "parent": parent})


def attr_get(path):
    return call("/attr/get", {"path": path})


def attr_set(path, key, value):
    return call("/attr/set", body={"path": path, "key": key, "value": value})


def select(paths):
    if isinstance(paths, str):
        paths = [paths]
    return call("/select", body={"paths": list(paths)})


def select_get():
    return call("/select/get")


def select_clear():
    return call("/select/clear")


def script_read(path):
    return call("/script/read", {"path": path})


def script_write(path, source):
    return call("/script/write", body={"path": path, "source": source})


def output_logs(limit=100, level=None):
    p = {"limit": limit}
    if level:
        p["level"] = level
    return call("/output/logs", p)


def output_clear():
    return call("/output/clear")


def output_history(limit=200, level=None):
    """LogService:GetLogHistory() — Studio 启动至今所有 log (不限 plugin 加载后)。"""
    p = {"limit": limit}
    if level:
        p["level"] = level
    return call("/output/history", p)


# ---- Sound / Audio probe-play-stop --------------------------------------

def sound_probe(asset_id, timeout=5):
    return call("/sound/probe", {"id": asset_id, "timeout": timeout})


def sound_play(asset_id, volume=0.4, duration=8, looped=False):
    return call("/sound/play", body={
        "id": asset_id, "volume": volume,
        "duration": duration, "looped": looped,
    })


def sound_stop():
    return call("/sound/stop")


def market_info(asset_id):
    return call("/market/info", {"id": asset_id})


def market_search(keyword, asset_type="Model", limit=30):
    return call("/market/search", {
        "keyword": keyword, "assetType": asset_type, "limit": limit,
    })


# ---- Batch --------------------------------------------------------------

class Batch:
    """积命令一次性发, 减少 plugin 轮询周期。

    示例:
        b = Batch()
        b.inst_create("/Workspace", "Part", name="P1", as_="p1")
        b.inst_set("/Workspace/P1", "Position", [0, 10, 0], type_hint="Vector3")
        b.inst_set("/Workspace/P1", "BrickColor", "Bright red")
        print(b.run())
    """

    def __init__(self, stop_on_error=True):
        self.commands = []
        self.stop_on_error = stop_on_error

    def add(self, path, params=None, body=None, as_=None, ignore_error=False):
        cmd = {"path": path}
        if params: cmd["params"] = params
        if body is not None: cmd["body"] = body
        if as_: cmd["as"] = as_
        if ignore_error: cmd["ignore_error"] = True
        self.commands.append(cmd)
        return self

    def sleep_ms(self, ms):
        self.commands.append({"sleep_ms": ms})
        return self

    # 常用 helper
    def inst_create(self, parent, class_name, name=None, as_=None):
        body = {"parent": parent, "class": class_name}
        if name: body["name"] = name
        return self.add("/inst/create", body=body, as_=as_)

    def inst_set(self, path, field, value, type_hint=None):
        body = {"path": path, "field": field, "value": value}
        if type_hint: body["type"] = type_hint
        return self.add("/inst/set", body=body)

    def inst_delete(self, path, ignore_error=False):
        return self.add("/inst/delete", body={"path": path}, ignore_error=ignore_error)

    def inst_reparent(self, path, parent):
        return self.add("/inst/reparent", body={"path": path, "parent": parent})

    def attr_set(self, path, key, value):
        return self.add("/attr/set", body={"path": path, "key": key, "value": value})

    def select(self, paths):
        if isinstance(paths, str): paths = [paths]
        return self.add("/select", body={"paths": list(paths)})

    def script_write(self, path, source):
        return self.add("/script/write", body={"path": path, "source": source})

    def run(self, timeout=120):
        return call(
            "/batch",
            body={"commands": self.commands, "stop_on_error": self.stop_on_error},
            timeout=timeout,
        )


if __name__ == "__main__":
    import pprint
    pprint.pp(ping())
