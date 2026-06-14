# RobloxRpc

轻量 Roblox Studio HTTP 远控。`curl` 直调 Studio,跑 batch 命令,改 Instance,读 Output。

灵感来自 [scene-rpc (Unity 版)](https://github.com/) 的设计哲学:零依赖、curl 直调、批处理优势压倒单调 MCP。

## 架构

```
curl / Python client
        ↓ HTTP
broker.py        (本机 127.0.0.1:17788)
        ↑ 长轮询
RobloxRpcPlugin  (Studio 内,Luau)
        ↓
   Roblox API
```

Roblox `HttpService` 不能监听端口 (沙箱限制), 所以必须三层架构, plugin 主动长轮询 broker。

**单次调用延迟** ~50-150ms。**Batch 模式碾压 MCP**: 50 条命令 1 个 request,省 49 次轮询周期。

## 部署

### 1. 启 broker (Python ≥3.10, 零依赖)

```bash
python broker.py
```

监听 `http://127.0.0.1:17788`。

### 2. 装 plugin 到 Studio

把 `RobloxRpcPlugin.lua` 拷到 Studio LocalPlugins 目录:

- **Windows**: `%LOCALAPPDATA%\Roblox\Plugins\RobloxRpcPlugin.lua`
- **macOS**: `~/Documents/Roblox/Plugins/RobloxRpcPlugin.lua`

或者用 Rojo/Argon 同步过去。

### 3. 在 Studio 里启动

打开任何 place → Plugins 工具栏看到 **RobloxRpc** → 点 **Start**。

Output 出现 `[RobloxRpc] polling started` 即生效。

### 4. 测试

```bash
curl http://127.0.0.1:17788/ping
# {"ok":true,"result":{"pong":true,"time":1234567890,"placeName":"Baseplate"}}
```

## Endpoint 全表

### 探活
| Path | Method | 说明 |
|---|---|---|
| `/ping` | GET | 返回 `{pong, time, placeName}` |
| `/run/state` | GET | `{isRunning, isRunMode, isStudio, isEdit}` |
| `/services` | GET | 顶层 service 列表 |

### Tree / Instance
| Path | Method | 参数 |
|---|---|---|
| `/tree` | GET | `path=/Workspace&depth=3` |
| `/inst/get` | GET | `path=/Workspace/Part&fields=Name,Position` (fields 省略=常见属性) |
| `/inst/set` | POST | body: `{path, field, value, type?}` |
| `/inst/create` | POST | body: `{parent, class, name?}` |
| `/inst/delete` | POST | body: `{path}` |
| `/inst/find` | GET | `root=/Workspace&name=Foo&class=Part` |
| `/inst/reparent` | POST | body: `{path, parent}` |

### Attributes
| `/attr/get?path=` | `/attr/set` body=`{path,key,value}` |

### Selection
| `/select` body=`{paths:[...]}` | `/select/get` | `/select/clear` |

### Script
| `/script/read?path=` | `/script/write` body=`{path,source}` |

### Output / Console
| `/output/logs?limit=100&level=MessageError` | `/output/clear` |
| `/output/history?limit=200&level=Error` | `LogService:GetLogHistory()` — Studio 启动至今全部 log, 比 /logs 更全 |

### Sound / Audio (试听 + ID 验证)
| Path | Method | 说明 |
|---|---|---|
| `/sound/probe?id=N&timeout=5` | GET | 临时建 Sound 等 IsLoaded, 返回 `{isLoaded, timeLength}` |
| `/sound/play?id=N&volume=0.4&duration=8` | GET/POST | Studio 里试播 8 秒, 自动停 |
| `/sound/stop` | GET | 停所有试播 + 清 `_RobloxRpc_Probe` folder |

### Marketplace
| Path | Method | 说明 |
|---|---|---|
| `/market/info?id=N` | GET | plugin 走 `economy.roblox.com/v2/assets/N/details` 拿元数据 (`{name, creator, isPublicDomain, assetTypeId}`) |
| `/market/search?keyword=X&assetType=Model&limit=30` | GET | ⚠ experimental: catalog 公开 search, Audio 自 2024 privacy 后基本搜不到, Model/Decal/Mesh 仍可搜 |

### Batch
| `POST /batch` body=`{commands:[...], stop_on_error?:true}` |

Batch JSON:
```json
{
  "stop_on_error": true,
  "commands": [
    {"path":"/inst/create","body":{"parent":"/Workspace","class":"Part","name":"P1"},"as":"p1"},
    {"path":"/inst/set","body":{"path":"/Workspace/P1","field":"Position","value":[0,10,0],"type":"Vector3"}},
    {"sleep_ms": 200},
    {"path":"/inst/delete","body":{"path":"/Workspace/P1"},"ignore_error":true}
  ]
}
```

变量引用: 命令加 `"as":"foo"`, 后续 `"{{foo.path}}"` 取该命令返回的字段。

## 路径约定

`/Workspace/Folder/Part` — 顶层是 service (Workspace/ReplicatedStorage/ServerStorage/ServerScriptService/Lighting/StarterPlayer/StarterGui...),分隔符 `/`。

`/` 单独 = `game` 本身。

## Value 序列化

| Roblox 类型 | JSON 形式 |
|---|---|
| `Vector3` | `[x, y, z]` |
| `Vector2` | `[x, y]` |
| `CFrame` | `[x,y,z, r00..r22]` (12 浮点) |
| `Color3` | `[r, g, b]` (0-1) |
| `UDim2` | `[xs, xo, ys, yo]` |
| `EnumItem` | `"Enum.Material.Wood"` |
| `Instance` 引用 | path 字符串 |
| `BrickColor` | `"Bright red"` |
| number/string/bool | 直接 |

写入时 `type` 字段帮 broker 反序列化, 不给的话按长度猜。

## Python wrapper

```python
from rbx_rpc import call, ping, inst_create, inst_set, Batch

print(ping())

# 单调
inst_create("/Workspace", "Part", name="Foo")
inst_set("/Workspace/Foo", "Position", [0, 10, 0], type_hint="Vector3")

# Batch
b = Batch()
b.inst_create("/Workspace", "Part", name="P1", as_="p1")
b.inst_set("/Workspace/P1", "Position", [5, 5, 5], type_hint="Vector3")
b.inst_set("/Workspace/P1", "BrickColor", "Bright red")
result = b.run()
print(result)
```

## 已知限制

- **没有 screenshot endpoint** — Roblox 没给 plugin 直接抓 viewport 的 API (`StudioService:TakeScreenshot()` 会弹用户对话框,不能编程拿)。退而求其次用 `/tree` + `/inst/get` 让 AI 读文本描述。
- **不能 Play/Stop** — Plugin API 不允许编程控制 Run/Play, 只能用户按 F5。可以读 `/run/state`。
- **轮询周期下限 ~75ms** — `HttpService` 不支持 stream/SSE, 长轮询周期决定 RT 下限。
- **Plugin 跨 Studio 重启不持久** — Studio 重开要重新点 Start (后续可加 Setting 自动启动)。
- **Property 完整列表** — 没有官方 API 拿 Instance 全部 writable property, `/inst/get` 不给 `fields` 时返回常见属性白名单。

## 跟 Rojo/Argon 的关系

互补不冲突:

- **Rojo/Argon**: 文件层, 双向同步 .lua 源码, 声明式
- **RobloxRpc**: 运行时态, 命令式改 workspace Instance / 读 Output / 控 Selection

## 安全

broker 只绑 `127.0.0.1`, 不暴露到网络。Plugin 也只连本机 broker。

## License

MIT
