--[[
RobloxRpcPlugin — Studio plugin, 长轮询 broker.py 拉命令并 dispatch 到 Roblox API.

部署: 拷到 %LOCALAPPDATA%\Roblox\Plugins\ (Windows) 或 ~/Documents/Roblox/Plugins/ (macOS).
启动: Studio Plugins 工具栏 -> RobloxRpc -> Start.
]]

local HttpService          = game:GetService("HttpService")
local Selection            = game:GetService("Selection")
local LogService           = game:GetService("LogService")
local RunService           = game:GetService("RunService")
local ChangeHistoryService = game:GetService("ChangeHistoryService")
local SoundService         = game:GetService("SoundService")

local BROKER       = "http://127.0.0.1:17788"
local LOG_BUF_MAX  = 1000

local running     = false
local logBuffer   = {}
local lastError   = nil

LogService.MessageOut:Connect(function(msg, msgType)
    table.insert(logBuffer, { time = os.time(), msg = msg, type = msgType.Name })
    if #logBuffer > LOG_BUF_MAX then
        table.remove(logBuffer, 1)
    end
end)

----------------------------------------------------------------------
-- Path resolution
----------------------------------------------------------------------

local function resolvePath(path)
    if not path or path == "" or path == "/" then
        return game
    end
    if string.sub(path, 1, 1) == "/" then
        path = string.sub(path, 2)
    end
    local parts = string.split(path, "/")
    local cur = game
    for _, part in ipairs(parts) do
        if not cur then return nil, "not found mid-walk" end
        local nxt = cur:FindFirstChild(part)
        if not nxt and cur == game then
            local ok, svc = pcall(function() return game:GetService(part) end)
            if ok and svc then nxt = svc end
        end
        if not nxt then
            return nil, "path part not found: " .. tostring(part)
        end
        cur = nxt
    end
    return cur
end

local function instanceToPath(inst)
    if not inst then return "" end
    if inst == game then return "/" end
    local parts = {}
    local cur = inst
    while cur and cur ~= game do
        table.insert(parts, 1, cur.Name)
        cur = cur.Parent
    end
    return "/" .. table.concat(parts, "/")
end

----------------------------------------------------------------------
-- Value (de)serialization
----------------------------------------------------------------------

local function serializeValue(v)
    local t = typeof(v)
    if t == "nil" then return nil end
    if t == "boolean" or t == "number" or t == "string" then return v end
    if t == "Vector3" then return { v.X, v.Y, v.Z } end
    if t == "Vector2" then return { v.X, v.Y } end
    if t == "CFrame" then return { v:GetComponents() } end
    if t == "Color3"  then return { v.R, v.G, v.B } end
    if t == "UDim"    then return { v.Scale, v.Offset } end
    if t == "UDim2"   then return { v.X.Scale, v.X.Offset, v.Y.Scale, v.Y.Offset } end
    if t == "EnumItem"   then return tostring(v) end
    if t == "Instance"   then return instanceToPath(v) end
    if t == "BrickColor" then return v.Name end
    if t == "Vector3int16" then return { v.X, v.Y, v.Z } end
    if t == "Vector2int16" then return { v.X, v.Y } end
    if t == "Rect"        then return { v.Min.X, v.Min.Y, v.Max.X, v.Max.Y } end
    if t == "NumberRange" then return { v.Min, v.Max } end
    if t == "Region3" then
        local cf, sz = v.CFrame, v.Size
        return { cf.X, cf.Y, cf.Z, sz.X, sz.Y, sz.Z }
    end
    local ok, s = pcall(tostring, v)
    return ok and ("<" .. t .. ":" .. s .. ">") or ("<" .. t .. ">")
end

local function deserializeValue(v, hint)
    if v == nil then return nil end
    if hint == "Instance" and type(v) == "string" then
        return resolvePath(v)
    end
    if type(v) == "table" then
        local n = #v
        if hint == "Vector3"       or (hint == nil and n == 3) then return Vector3.new(v[1], v[2], v[3]) end
        if hint == "Vector2"       or (hint == nil and n == 2) then return Vector2.new(v[1], v[2]) end
        if hint == "Color3"        then return Color3.new(v[1], v[2], v[3]) end
        if hint == "UDim2"         or (hint == nil and n == 4) then return UDim2.new(v[1], v[2], v[3], v[4]) end
        if hint == "UDim"          then return UDim.new(v[1], v[2]) end
        if hint == "CFrame"        or (hint == nil and n == 12) then return CFrame.new(unpack(v)) end
        if hint == "Vector3int16"  then return Vector3int16.new(v[1], v[2], v[3]) end
        if hint == "Rect"          then return Rect.new(v[1], v[2], v[3], v[4]) end
        if hint == "NumberRange"   then return NumberRange.new(v[1], v[2]) end
        return v
    end
    if type(v) == "string" then
        if string.sub(v, 1, 5) == "Enum." then
            local parts = string.split(v, ".")
            local enum = Enum
            for i = 2, #parts do
                enum = enum and enum[parts[i]]
            end
            return enum
        end
        if hint == "BrickColor" then return BrickColor.new(v) end
        return v
    end
    return v
end

----------------------------------------------------------------------
-- Dispatch table
----------------------------------------------------------------------

local handlers = {}

handlers["/ping"] = function(params, body)
    return {
        pong = true,
        time = os.time(),
        placeName = game.Name,
        placeId   = game.PlaceId,
    }
end

handlers["/run/state"] = function(params, body)
    return {
        isRunning = RunService:IsRunning(),
        isRunMode = RunService:IsRunMode(),
        isStudio  = RunService:IsStudio(),
        isEdit    = RunService:IsEdit(),
    }
end

handlers["/services"] = function(params, body)
    local res = {}
    for _, c in ipairs(game:GetChildren()) do
        table.insert(res, { name = c.Name, class = c.ClassName, path = "/" .. c.Name })
    end
    return res
end

handlers["/tree"] = function(params, body)
    local rootPath = params.path or "/"
    local depth    = tonumber(params.depth) or 3
    local root, err = resolvePath(rootPath)
    if not root then return nil, err end
    local function walk(inst, d)
        local node = {
            name  = inst.Name,
            class = inst.ClassName,
            path  = instanceToPath(inst),
        }
        local kids = inst:GetChildren()
        if d > 0 and #kids > 0 then
            node.children = {}
            for _, c in ipairs(kids) do
                table.insert(node.children, walk(c, d - 1))
            end
        elseif #kids > 0 then
            node.childCount = #kids
        end
        return node
    end
    return walk(root, depth)
end

local DEFAULT_FIELDS = {
    "Name", "ClassName", "Archivable",
    "Position", "Size", "CFrame", "Orientation", "Rotation",
    "Anchored", "CanCollide", "Massless", "Material", "Color", "BrickColor",
    "Transparency", "Reflectance", "Shape",
    "Visible", "Active", "Enabled", "Disabled",
    "Text", "TextSize", "TextColor3", "Font", "TextScaled",
    "Image", "ImageColor3", "ScaleType",
    "Source",
    "Value",
    "AnchorPoint", "BackgroundColor3", "BackgroundTransparency",
    "BorderSizePixel", "ZIndex", "ClipsDescendants",
    "Volume", "Pitch", "PlaybackSpeed", "Looped", "SoundId",
}

handlers["/inst/get"] = function(params, body)
    local inst, err = resolvePath(params.path)
    if not inst then return nil, err end
    local fields
    if params.fields then
        fields = string.split(params.fields, ",")
    else
        fields = DEFAULT_FIELDS
    end
    local props = {}
    for _, name in ipairs(fields) do
        local ok, v = pcall(function() return inst[name] end)
        if ok and v ~= nil then
            props[name] = serializeValue(v)
        end
    end
    props.path  = instanceToPath(inst)
    props.class = inst.ClassName
    props.Attributes = inst:GetAttributes()
    local tagsOk, tags = pcall(function()
        return game:GetService("CollectionService"):GetTags(inst)
    end)
    if tagsOk then props.Tags = tags end
    return props
end

handlers["/inst/set"] = function(params, body)
    local p     = (body and body.path)  or params.path
    local field = (body and body.field) or params.field
    local raw   = body and body.value
    if raw == nil then raw = params.value end
    local hint  = (body and body.type) or params.type
    if not p or not field then return nil, "missing path/field" end
    local inst, err = resolvePath(p)
    if not inst then return nil, err end
    local v = deserializeValue(raw, hint)
    ChangeHistoryService:SetWaypoint("RobloxRpc set " .. field)
    local ok, e = pcall(function() inst[field] = v end)
    if not ok then return nil, "set failed: " .. tostring(e) end
    ChangeHistoryService:SetWaypoint("RobloxRpc set " .. field .. " done")
    return { ok = true, path = instanceToPath(inst), field = field }
end

handlers["/inst/create"] = function(params, body)
    local parentPath = (body and body.parent) or params.parent or "/Workspace"
    local class      = (body and body.class)  or params.class
    local name       = (body and body.name)   or params.name
    if not class then return nil, "missing class" end
    local parent, err = resolvePath(parentPath)
    if not parent then return nil, err end
    local ok, inst = pcall(Instance.new, class, parent)
    if not ok then return nil, "Instance.new failed: " .. tostring(inst) end
    if name then inst.Name = name end
    ChangeHistoryService:SetWaypoint("RobloxRpc create " .. class)
    return {
        path  = instanceToPath(inst),
        class = inst.ClassName,
        name  = inst.Name,
    }
end

handlers["/inst/delete"] = function(params, body)
    local p = (body and body.path) or params.path
    local inst, err = resolvePath(p)
    if not inst then return nil, err end
    local pathBefore = instanceToPath(inst)
    ChangeHistoryService:SetWaypoint("RobloxRpc delete")
    inst:Destroy()
    return { ok = true, deleted = pathBefore }
end

handlers["/inst/find"] = function(params, body)
    local rootPath  = params.root or "/"
    local nameMatch = params.name
    local classMatch= params.class
    local limit     = tonumber(params.limit) or 200
    local root, err = resolvePath(rootPath)
    if not root then return nil, err end
    local results = {}
    local function rec(inst)
        if #results >= limit then return end
        local ok = true
        if nameMatch  and inst.Name      ~= nameMatch  then ok = false end
        if classMatch and inst.ClassName ~= classMatch then ok = false end
        if ok and inst ~= root then
            table.insert(results, {
                path  = instanceToPath(inst),
                class = inst.ClassName,
                name  = inst.Name,
            })
        end
        for _, c in ipairs(inst:GetChildren()) do rec(c) end
    end
    rec(root)
    return { count = #results, matches = results }
end

handlers["/inst/reparent"] = function(params, body)
    local p          = (body and body.path)   or params.path
    local newParent  = (body and body.parent) or params.parent
    local inst, e1   = resolvePath(p)
    if not inst then return nil, e1 end
    local parent, e2 = resolvePath(newParent)
    if not parent then return nil, e2 end
    ChangeHistoryService:SetWaypoint("RobloxRpc reparent")
    inst.Parent = parent
    return { ok = true, newPath = instanceToPath(inst) }
end

----------------------------------------------------------------------
-- Attributes
----------------------------------------------------------------------

handlers["/attr/get"] = function(params, body)
    local inst, err = resolvePath(params.path)
    if not inst then return nil, err end
    return inst:GetAttributes()
end

handlers["/attr/set"] = function(params, body)
    local p   = (body and body.path)  or params.path
    local key = (body and body.key)   or params.key
    local v   = body and body.value
    if v == nil then v = params.value end
    local inst, err = resolvePath(p)
    if not inst then return nil, err end
    ChangeHistoryService:SetWaypoint("RobloxRpc attr " .. tostring(key))
    inst:SetAttribute(key, v)
    return { ok = true }
end

----------------------------------------------------------------------
-- Selection
----------------------------------------------------------------------

handlers["/select"] = function(params, body)
    local paths
    if body and body.paths then paths = body.paths
    elseif params.paths then paths = string.split(params.paths, ",")
    elseif params.path then paths = { params.path }
    else return nil, "missing path/paths" end

    local insts = {}
    for _, p in ipairs(paths) do
        local i = resolvePath(p)
        if i then table.insert(insts, i) end
    end
    Selection:Set(insts)
    return { selected = #insts }
end

handlers["/select/get"] = function(params, body)
    local res = {}
    for _, i in ipairs(Selection:Get()) do
        table.insert(res, { path = instanceToPath(i), class = i.ClassName, name = i.Name })
    end
    return res
end

handlers["/select/clear"] = function(params, body)
    Selection:Set({})
    return { ok = true }
end

----------------------------------------------------------------------
-- Script
----------------------------------------------------------------------

handlers["/script/read"] = function(params, body)
    local inst, err = resolvePath(params.path)
    if not inst then return nil, err end
    if not inst:IsA("LuaSourceContainer") then
        return nil, "not a script: " .. inst.ClassName
    end
    return { source = inst.Source, path = instanceToPath(inst), class = inst.ClassName }
end

handlers["/script/write"] = function(params, body)
    local p = (body and body.path) or params.path
    local inst, err = resolvePath(p)
    if not inst then return nil, err end
    if not inst:IsA("LuaSourceContainer") then
        return nil, "not a script: " .. inst.ClassName
    end
    local src = (body and body.source) or params.source or ""
    ChangeHistoryService:SetWaypoint("RobloxRpc script write")
    inst.Source = src
    return { ok = true, length = #src }
end

----------------------------------------------------------------------
-- Output / Console
----------------------------------------------------------------------

handlers["/output/logs"] = function(params, body)
    local limit = tonumber(params.limit) or 100
    local level = params.level
    local startIdx = math.max(1, #logBuffer - limit + 1)
    local res = {}
    for i = startIdx, #logBuffer do
        local e = logBuffer[i]
        if not level or e.type == level then
            table.insert(res, e)
        end
    end
    return res
end

handlers["/output/clear"] = function(params, body)
    logBuffer = {}
    return { ok = true }
end

-- /output/history — LogService:GetLogHistory() 一次拿 Studio 从启动到现在的所有 log
-- (不局限 plugin 加载之后, 比 /output/logs 更全, 但每次都重新调用 API)
handlers["/output/history"] = function(params, body)
    local limit = tonumber(params.limit) or 200
    local level = params.level  -- 可选过滤: Output/Info/Warning/Error (与 Enum.MessageType.Name 一致)
    local history = LogService:GetLogHistory()
    local total = #history
    local startIdx = math.max(1, total - limit + 1)
    local res = {}
    for i = startIdx, total do
        local e = history[i]
        local typeName = e.messageType and e.messageType.Name or "Output"
        if not level or typeName == level or typeName == ("Message" .. level) then
            table.insert(res, {
                msg  = e.message,
                time = e.timestamp,
                type = typeName,
            })
        end
    end
    return {
        total    = total,
        returned = #res,
        history  = res,
    }
end

----------------------------------------------------------------------
-- Sound / Audio (probe / play / stop)  +  Marketplace info / search
----------------------------------------------------------------------

local PROBE_FOLDER_NAME = "_RobloxRpc_Probe"
local probeSounds       = {}  -- id -> Sound (currently playing)

local function getProbeFolder()
    local f = workspace:FindFirstChild(PROBE_FOLDER_NAME)
    if not f then
        f = Instance.new("Folder")
        f.Name      = PROBE_FOLDER_NAME
        f.Archivable= false  -- 不进保存
        f.Parent    = workspace
    end
    return f
end

local function stopAllProbes()
    local count = 0
    for k, s in pairs(probeSounds) do
        if s and s.Parent then
            pcall(function() s:Stop() end)
            pcall(function() s:Destroy() end)
            count = count + 1
        end
        probeSounds[k] = nil
    end
    local f = workspace:FindFirstChild(PROBE_FOLDER_NAME)
    if f then
        for _, c in ipairs(f:GetChildren()) do
            pcall(function() c:Destroy() end)
        end
    end
    return count
end

handlers["/sound/probe"] = function(params, body)
    local id = tonumber(params.id or (body and body.id))
    if not id then return nil, "missing id" end
    local timeout = tonumber(params.timeout or (body and body.timeout)) or 5
    local parent = getProbeFolder()
    local sound = Instance.new("Sound")
    sound.Name    = "probe_" .. id
    sound.SoundId = "rbxassetid://" .. id
    sound.Volume  = 0
    sound.Parent  = parent
    local start = os.clock()
    while not sound.IsLoaded and (os.clock() - start) < timeout do
        task.wait(0.1)
    end
    local result = {
        id          = id,
        isLoaded    = sound.IsLoaded,
        timeLength  = sound.TimeLength,
        soundId     = sound.SoundId,
        elapsed     = os.clock() - start,
    }
    pcall(function() sound:Destroy() end)
    return result
end

handlers["/sound/play"] = function(params, body)
    local id        = tonumber(params.id or (body and body.id))
    local volume    = tonumber(params.volume or (body and body.volume)) or 0.4
    local duration  = tonumber(params.duration or (body and body.duration)) or 8
    local looped    = (body and body.looped) or (params.looped == "true")
    if not id then return nil, "missing id" end
    stopAllProbes()
    local parent = getProbeFolder()
    local sound = Instance.new("Sound")
    sound.Name    = "play_" .. id
    sound.SoundId = "rbxassetid://" .. id
    sound.Volume  = volume
    sound.Looped  = looped and true or false
    sound.Parent  = parent
    -- 等加载
    local start = os.clock()
    while not sound.IsLoaded and (os.clock() - start) < 5 do
        task.wait(0.1)
    end
    if not sound.IsLoaded then
        pcall(function() sound:Destroy() end)
        return nil, "sound failed to load within 5s, id=" .. id
    end
    -- Edit mode: 必须用 SoundService:PlayLocalSound, sound:Play() 在 Edit 不出声
    SoundService:PlayLocalSound(sound)
    probeSounds[id] = sound
    task.delay(duration, function()
        local s = probeSounds[id]
        if s and s.Parent then
            pcall(function() s:Stop() end)
            pcall(function() s:Destroy() end)
        end
        probeSounds[id] = nil
    end)
    return {
        id         = id,
        volume     = volume,
        duration   = duration,
        looped     = sound.Looped,
        timeLength = sound.TimeLength,
    }
end

handlers["/sound/stop"] = function(params, body)
    return { stopped = stopAllProbes() }
end

handlers["/market/info"] = function(params, body)
    local id = tonumber(params.id or (body and body.id))
    if not id then return nil, "missing id" end
    local url = "https://economy.roblox.com/v2/assets/" .. id .. "/details"
    local ok, response = pcall(function() return HttpService:GetAsync(url, true) end)
    if not ok then return nil, "fetch failed: " .. tostring(response) end
    local okJ, data = pcall(function() return HttpService:JSONDecode(response) end)
    if not okJ or type(data) ~= "table" then return nil, "parse failed" end
    return {
        id             = id,
        name           = data.Name,
        description    = data.Description,
        creator        = data.Creator and data.Creator.Name,
        creatorId      = data.Creator and data.Creator.Id,
        assetTypeId    = data.AssetTypeId,
        isPublicDomain = data.IsPublicDomain,
        isForSale      = data.IsForSale,
        priceInRobux   = data.PriceInRobux,
        created        = data.Created,
        updated        = data.Updated,
    }
end

local MARKET_CATEGORY = {
    Audio   = 9,
    Model   = 10,
    Decal   = 1,
    Mesh    = 40,
    Plugin  = 38,
    Video   = 62,
    Animation = 32,
}

-- ⚠ experimental: catalog 公开搜 audio 自 2024 privacy update 后基本拿不到;
-- Model / Decal / Mesh 公开可搜。authenticated 调要 Studio session cookie,
-- plugin HttpService 默认不自动注入 — 此 endpoint 走未认证 catalog API.
handlers["/market/search"] = function(params, body)
    local keyword   = params.keyword or (body and body.keyword) or ""
    local assetType = params.assetType or (body and body.assetType) or "Model"
    local limit     = tonumber(params.limit) or 30
    local catId     = MARKET_CATEGORY[assetType]
    if not catId then
        return nil, "unknown assetType: " .. assetType .. " (Audio/Model/Decal/Mesh/Plugin/Video/Animation)"
    end
    local url = string.format(
        "https://catalog.roblox.com/v1/search/items?category=%d&keyword=%s&limit=%d",
        catId, HttpService:UrlEncode(keyword), math.min(limit, 60)
    )
    local ok, response = pcall(function() return HttpService:GetAsync(url, true) end)
    if not ok then return nil, "search failed: " .. tostring(response) end
    local okJ, data = pcall(function() return HttpService:JSONDecode(response) end)
    if not okJ then return nil, "parse failed: " .. tostring(response):sub(1, 200) end
    local results = {}
    for _, item in ipairs((data and data.data) or {}) do
        table.insert(results, {
            id      = item.id,
            name    = item.name,
            creator = item.creatorName,
            price   = item.price,
        })
    end
    return {
        keyword   = keyword,
        assetType = assetType,
        count     = #results,
        items     = results,
        note      = (assetType == "Audio") and "audio 公开 search 自 2024 后受限, 结果可能为空" or nil,
    }
end

----------------------------------------------------------------------
-- Batch
----------------------------------------------------------------------

local function deepInterpolate(value, vars)
    if type(value) == "string" then
        return (string.gsub(value, "{{(.-)}}", function(key)
            local parts = string.split(key, ".")
            local cur = vars[parts[1]]
            for i = 2, #parts do
                if type(cur) ~= "table" then return "" end
                cur = cur[parts[i]]
            end
            if cur == nil then return "" end
            if type(cur) == "table" then return HttpService:JSONEncode(cur) end
            return tostring(cur)
        end))
    elseif type(value) == "table" then
        local t = {}
        for k, v in pairs(value) do
            t[k] = deepInterpolate(v, vars)
        end
        return t
    end
    return value
end

handlers["/batch"] = function(params, body)
    if not body or not body.commands then return nil, "missing commands" end
    local stop_on_error = body.stop_on_error
    if stop_on_error == nil then stop_on_error = true end
    local vars = {}
    local results = {}
    for i, cmd in ipairs(body.commands) do
        if cmd.sleep_ms then
            task.wait(cmd.sleep_ms / 1000)
            table.insert(results, { sleep_ms = cmd.sleep_ms })
        else
            local h = handlers[cmd.path]
            if not h then
                table.insert(results, { error = "no such endpoint: " .. tostring(cmd.path) })
                if stop_on_error and not cmd.ignore_error then
                    return { status = "error", at = i, results = results }
                end
            else
                local pp = deepInterpolate(cmd.params or {}, vars)
                local bb = deepInterpolate(cmd.body, vars)
                local ok, res, err = pcall(h, pp, bb)
                if not ok then
                    table.insert(results, { error = tostring(res) })
                    if stop_on_error and not cmd.ignore_error then
                        return { status = "error", at = i, results = results }
                    end
                elseif err then
                    table.insert(results, { error = err })
                    if stop_on_error and not cmd.ignore_error then
                        return { status = "error", at = i, results = results }
                    end
                else
                    table.insert(results, { result = res })
                    if cmd["as"] then vars[cmd["as"]] = res end
                end
            end
        end
    end
    return { status = "ok", count = #body.commands, results = results }
end

----------------------------------------------------------------------
-- Polling loop
----------------------------------------------------------------------

local function dispatch(cmd)
    local h = handlers[cmd.path]
    if not h then return nil, "no handler for " .. tostring(cmd.path) end
    local ok, res, err = pcall(h, cmd.params or {}, cmd.body)
    if not ok then return nil, tostring(res) end
    return res, err
end

local function postResult(id, result, errStr)
    local payload = { id = id }
    if result ~= nil then payload.result = result end
    if errStr  ~= nil then payload.error  = errStr  end
    local enc = HttpService:JSONEncode(payload)
    local ok, e = pcall(function()
        HttpService:PostAsync(BROKER .. "/_result", enc, Enum.HttpContentType.ApplicationJson)
    end)
    if not ok then
        lastError = tostring(e)
        warn("[RobloxRpc] post result failed: " .. tostring(e))
    end
end

local function pollLoop()
    print("[RobloxRpc] polling " .. BROKER)
    while running do
        local ok, response = pcall(function()
            return HttpService:GetAsync(BROKER .. "/_poll", true)
        end)
        if not ok then
            lastError = tostring(response)
            task.wait(2)
        else
            local okJ, data = pcall(function() return HttpService:JSONDecode(response) end)
            if okJ and type(data) == "table" and data.commands then
                for _, cmd in ipairs(data.commands) do
                    local res, err = dispatch(cmd)
                    postResult(cmd.id, res, err)
                end
            end
        end
    end
    print("[RobloxRpc] polling stopped")
end

----------------------------------------------------------------------
-- Toolbar
----------------------------------------------------------------------

local toolbar     = plugin:CreateToolbar("RobloxRpc")
local startButton = toolbar:CreateButton("Start",  "Start RobloxRpc polling broker", "")
local stopButton  = toolbar:CreateButton("Stop",   "Stop RobloxRpc polling",         "")
local statusButton= toolbar:CreateButton("Status", "Print RobloxRpc status to Output","")

startButton.Click:Connect(function()
    if running then
        warn("[RobloxRpc] already running")
        return
    end
    running = true
    task.spawn(pollLoop)
end)

stopButton.Click:Connect(function()
    if not running then
        warn("[RobloxRpc] not running")
        return
    end
    running = false
end)

statusButton.Click:Connect(function()
    print(string.format(
        "[RobloxRpc] running=%s broker=%s lastError=%s logBuf=%d",
        tostring(running), BROKER, tostring(lastError), #logBuffer
    ))
end)

plugin.Unloading:Connect(function()
    running = false
end)

print("[RobloxRpc] plugin loaded. Click Start to begin polling " .. BROKER)
