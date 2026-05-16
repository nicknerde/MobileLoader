print("trying mobile loader")

local socket = require("socket")
local http = require("socket.http")

local Loader = {}

local TCP_PORT = 38038
local UDP_PORT = 38037
local HTTP_PORT = 8037
local MAGIC = "DISCOVER_SERVER"
local RESPONSE = "SERVER_HERE"

local Runtime = {
    serverIP = nil,
    connected = false,
    tcpThread = nil,
    project = nil,
    modules = {},
    env = nil,
    state = {},
    downloading = false,
}

local toThread = love.thread.newChannel()
local fromThread = love.thread.newChannel()
local udpChannel = love.thread.newChannel()

local originalPrint = print

local function tableToString(t, indent)
    indent = indent or 0
    local pad = string.rep("  ", indent)
    local out = {}

    for k, v in pairs(t) do
        local value = type(v) == "table" and tableToString(v, indent + 1) or tostring(v)
        out[#out + 1] = pad .. tostring(k) .. " = " .. value
    end

    return "{ " .. table.concat(out, ", ") .. " }"
end

local function concatArgs(...)
    local values = {...}
    for i = 1, #values do
        values[i] = type(values[i]) == "table" and tableToString(values[i]) or tostring(values[i])
    end
    return table.concat(values, " ")
end

local function sendToServer(line)
    toThread:push(line)
end

local function reportError(context, err)
    local message = "ERROR " .. tostring(context) .. " " .. tostring(err):gsub("\n", "\\n")
    originalPrint(message)
    sendToServer(message)
end

print = function(...)
    local str = concatArgs(...)
    _G.globalOutput = (_G.globalOutput or "") .. "\n" .. str
    originalPrint(str)
    sendToServer("LOG " .. str)
end

local Json = {}

function Json.decode(text)
    local index = 1

    local function fail(message)
        error(message .. " at " .. tostring(index), 0)
    end

    local function peek()
        return text:sub(index, index)
    end

    local function skipWhitespace()
        while text:sub(index, index):match("%s") do
            index = index + 1
        end
    end

    local function parseString()
        if peek() ~= '"' then
            fail("expected string")
        end

        index = index + 1
        local out = {}

        while index <= #text do
            local c = text:sub(index, index)
            if c == '"' then
                index = index + 1
                return table.concat(out)
            end

            if c == "\\" then
                local escaped = text:sub(index + 1, index + 1)
                local map = {
                    ['"'] = '"',
                    ["\\"] = "\\",
                    ["/"] = "/",
                    b = "\b",
                    f = "\f",
                    n = "\n",
                    r = "\r",
                    t = "\t",
                }

                if map[escaped] then
                    out[#out + 1] = map[escaped]
                    index = index + 2
                elseif escaped == "u" then
                    out[#out + 1] = "?"
                    index = index + 6
                else
                    fail("bad escape")
                end
            else
                out[#out + 1] = c
                index = index + 1
            end
        end

        fail("unterminated string")
    end

    local parseValue

    local function parseNumber()
        local startIndex = index
        local c = peek()

        if c == "-" then
            index = index + 1
        end

        while peek():match("%d") do
            index = index + 1
        end

        if peek() == "." then
            index = index + 1
            while peek():match("%d") do
                index = index + 1
            end
        end

        c = peek()
        if c == "e" or c == "E" then
            index = index + 1
            c = peek()
            if c == "+" or c == "-" then
                index = index + 1
            end
            while peek():match("%d") do
                index = index + 1
            end
        end

        local value = tonumber(text:sub(startIndex, index - 1))
        if value == nil then
            fail("bad number")
        end
        return value
    end

    local function parseArray()
        index = index + 1
        local out = {}
        skipWhitespace()

        if peek() == "]" then
            index = index + 1
            return out
        end

        while true do
            out[#out + 1] = parseValue()
            skipWhitespace()

            local c = peek()
            if c == "]" then
                index = index + 1
                return out
            end
            if c ~= "," then
                fail("expected array comma")
            end
            index = index + 1
        end
    end

    local function parseObject()
        index = index + 1
        local out = {}
        skipWhitespace()

        if peek() == "}" then
            index = index + 1
            return out
        end

        while true do
            skipWhitespace()
            local key = parseString()
            skipWhitespace()

            if peek() ~= ":" then
                fail("expected object colon")
            end
            index = index + 1

            out[key] = parseValue()
            skipWhitespace()

            local c = peek()
            if c == "}" then
                index = index + 1
                return out
            end
            if c ~= "," then
                fail("expected object comma")
            end
            index = index + 1
        end
    end

    function parseValue()
        skipWhitespace()

        local c = peek()
        if c == '"' then
            return parseString()
        end
        if c == "{" then
            return parseObject()
        end
        if c == "[" then
            return parseArray()
        end
        if c == "-" or c:match("%d") then
            return parseNumber()
        end

        if text:sub(index, index + 3) == "true" then
            index = index + 4
            return true
        end
        if text:sub(index, index + 4) == "false" then
            index = index + 5
            return false
        end
        if text:sub(index, index + 3) == "null" then
            index = index + 4
            return nil
        end

        fail("unexpected json value")
    end

    local ok, result = pcall(parseValue)
    if not ok then
        return nil, result
    end

    skipWhitespace()
    if index <= #text then
        return nil, "trailing json data at " .. tostring(index)
    end

    return result
end

local function safePath(path)
    path = tostring(path or ""):gsub("\\", "/")
    path = path:gsub("^/+", "")

    if path == "" or path:find("%.%.", 1, true) then
        return nil, "unsafe path: " .. path
    end

    return path
end

local function ensureDirectoryFor(path)
    local directory = path:match("^(.*)/[^/]+$")
    if directory and directory ~= "" then
        love.filesystem.createDirectory(directory)
    end
end

local function deleteTree(path)
    if love.filesystem.getInfo(path, "file") then
        love.filesystem.remove(path)
        return
    end

    if not love.filesystem.getInfo(path, "directory") then
        return
    end

    for _, name in ipairs(love.filesystem.getDirectoryItems(path)) do
        deleteTree(path .. "/" .. name)
    end

    love.filesystem.remove(path)
end

local function copyTree(fromPath, toPath)
    local info = love.filesystem.getInfo(fromPath)
    if not info then
        return nil, "missing path: " .. fromPath
    end

    if info.type == "file" then
        local data, readErr = love.filesystem.read(fromPath)
        if not data then
            return nil, readErr
        end
        ensureDirectoryFor(toPath)
        local ok, writeErr = love.filesystem.write(toPath, data)
        if not ok then
            return nil, writeErr
        end
        return true
    end

    love.filesystem.createDirectory(toPath)
    for _, name in ipairs(love.filesystem.getDirectoryItems(fromPath)) do
        local ok, err = copyTree(fromPath .. "/" .. name, toPath .. "/" .. name)
        if not ok then
            return nil, err
        end
    end

    return true
end

local function urlEncodePath(path)
    local encoded = path:gsub("([^%w%-%._~/])", function(c)
        return string.format("%%%02X", string.byte(c))
    end)
    return encoded:gsub(" ", "%%20")
end

local function normalizeManifest(data)
    if type(data) ~= "table" then
        return nil, "push data must be object"
    end

    local files = data.files
    if type(files) ~= "table" then
        return nil, "push data must contain files array"
    end

    local normalized = {
        files = {},
        entry = data.entry or "main.lua",
        baseUrl = data.baseUrl,
    }

    for i, file in ipairs(files) do
        local path = type(file) == "table" and file.path or file
        local cleanPath, err = safePath(path)
        if not cleanPath then
            return nil, "file " .. tostring(i) .. ": " .. err
        end
        normalized.files[#normalized.files + 1] = cleanPath
    end

    local cleanEntry, err = safePath(normalized.entry)
    if not cleanEntry then
        return nil, "entry: " .. err
    end
    normalized.entry = cleanEntry

    return normalized
end

local function downloadFile(baseUrl, remotePath, localPath)
    local url = baseUrl .. urlEncodePath(remotePath)
    local body, code = http.request(url)

    if code ~= 200 or type(body) ~= "string" then
        return nil, "download failed " .. tostring(code) .. " " .. remotePath
    end

    ensureDirectoryFor(localPath)
    local ok, err = love.filesystem.write(localPath, body)
    if not ok then
        return nil, err
    end

    return true
end

local function projectPath(projectRoot, path)
    if type(path) ~= "string" then
        return path
    end

    local cleanPath = path:gsub("\\", "/")
    if cleanPath:sub(1, #projectRoot + 1) == projectRoot .. "/" then
        return cleanPath
    end
    if cleanPath:sub(1, 1) == "/" or cleanPath:find("%.%.", 1, true) then
        return cleanPath
    end

    local resolved = projectRoot .. "/" .. cleanPath
    if love.filesystem.getInfo(resolved) then
        return resolved
    end

    return cleanPath
end

local function makeProjectLove(projectRoot)
    local filesystem = setmetatable({}, {
        __index = function(_, key)
            return love.filesystem[key]
        end,
    })

    function filesystem.read(path, ...)
        return love.filesystem.read(projectPath(projectRoot, path), ...)
    end

    function filesystem.getInfo(path, ...)
        return love.filesystem.getInfo(projectPath(projectRoot, path), ...)
    end

    function filesystem.lines(path, ...)
        return love.filesystem.lines(projectPath(projectRoot, path), ...)
    end

    function filesystem.load(path, ...)
        return love.filesystem.load(projectPath(projectRoot, path), ...)
    end

    function filesystem.newFileData(path, ...)
        return love.filesystem.newFileData(projectPath(projectRoot, path), ...)
    end

    function filesystem.getDirectoryItems(path, ...)
        return love.filesystem.getDirectoryItems(projectPath(projectRoot, path), ...)
    end

    local graphics = setmetatable({}, {
        __index = function(_, key)
            return love.graphics[key]
        end,
    })

    function graphics.newShader(arg1, arg2, ...)
        if type(arg1) == "string" and love.filesystem.getInfo(projectPath(projectRoot, arg1), "file") then
            local code, err = love.filesystem.read(projectPath(projectRoot, arg1))
            if not code then
                error(err, 2)
            end
            return love.graphics.newShader(code, arg2, ...)
        end

        return love.graphics.newShader(arg1, arg2, ...)
    end

    function graphics.newImage(path, ...)
        return love.graphics.newImage(projectPath(projectRoot, path), ...)
    end

    function graphics.newFont(pathOrSize, ...)
        if type(pathOrSize) == "string" then
            return love.graphics.newFont(projectPath(projectRoot, pathOrSize), ...)
        end
        return love.graphics.newFont(pathOrSize, ...)
    end

    local audio = setmetatable({}, {
        __index = function(_, key)
            return love.audio[key]
        end,
    })

    function audio.newSource(path, ...)
        return love.audio.newSource(projectPath(projectRoot, path), ...)
    end

    local sound = setmetatable({}, {
        __index = function(_, key)
            return love.sound[key]
        end,
    })

    function sound.newSoundData(path, ...)
        return love.sound.newSoundData(projectPath(projectRoot, path), ...)
    end

    local image = setmetatable({}, {
        __index = function(_, key)
            return love.image[key]
        end,
    })

    function image.newImageData(path, ...)
        return love.image.newImageData(projectPath(projectRoot, path), ...)
    end

    return setmetatable({
        filesystem = filesystem,
        graphics = graphics,
        audio = audio,
        sound = sound,
        image = image,
    }, {
        __index = function(_, key)
            return love[key]
        end,
    })
end

local function makeProjectRequire(projectRoot)
    return function(name)
        if Runtime.modules[name] ~= nil then
            return Runtime.modules[name]
        end

        local path = projectRoot .. "/" .. name:gsub("%.", "/") .. ".lua"
        local code, readErr = love.filesystem.read(path)
        if not code then
            local ok, module = pcall(require, name)
            if ok then
                Runtime.modules[name] = module
                return module
            end

            error(
                "module not found: " .. tostring(name) ..
                " (project: " .. tostring(readErr) .. "; system: " .. tostring(module) .. ")",
                2
            )
        end

        local fn, loadErr = load(code, "@" .. path, "t", Runtime.env)
        if not fn then
            error(loadErr, 2)
        end

        Runtime.modules[name] = true
        local result = fn()
        if result == nil then
            result = true
        end
        Runtime.modules[name] = result
        return result
    end
end

local function loadProject(projectRoot, entry)
    Runtime.modules = {}
    Runtime.state = {}
    local projectLove = makeProjectLove(projectRoot)
    local callbackNames = {
        "load",
        "update",
        "draw",
        "mousepressed",
        "mousereleased",
        "mousemoved",
        "wheelmoved",
        "keypressed",
        "keyreleased",
        "textinput",
        "touchpressed",
        "touchreleased",
        "touchmoved",
        "gamepadpressed",
        "gamepadreleased",
        "joystickpressed",
        "joystickreleased",
        "resize",
        "focus",
        "visible",
        "quit",
    }
    Runtime.env = setmetatable({
        Runtime = Runtime,
        Loader = Loader,
        love = projectLove,
        print = print,
        pairs = pairs,
        ipairs = ipairs,
        type = type,
        tostring = tostring,
        tonumber = tonumber,
        math = math,
        string = string,
        table = table,
        pcall = pcall,
        xpcall = xpcall,
        error = error,
        assert = assert,
    }, {__index = _G})
    Runtime.env.require = makeProjectRequire(projectRoot)

    local entryPath = projectRoot .. "/" .. entry
    local code, readErr = love.filesystem.read(entryPath)
    if not code then
        return nil, "entry read failed: " .. tostring(readErr)
    end

    local fn, loadErr = load(code, "@" .. entryPath, "t", Runtime.env)
    if not fn then
        return nil, loadErr
    end

    local ok, result = pcall(fn)
    if not ok then
        return nil, result
    end

    local usesLoveCallbacks = false
    if type(result) ~= "table" then
        result = Runtime.env.App or Runtime.env.app
        if type(result) ~= "table" then
            usesLoveCallbacks = true
            result = {}
            for _, name in ipairs(callbackNames) do
                result[name] = projectLove[name]
            end
        end
    end

    result.__usesLoveCallbacks = usesLoveCallbacks
    Runtime.project = result

    if type(Runtime.project.load) == "function" then
        local loadOk, loadErr
        if Runtime.project.__usesLoveCallbacks then
            loadOk, loadErr = pcall(Runtime.project.load)
        else
            loadOk, loadErr = pcall(Runtime.project.load, Runtime.project)
        end
        if not loadOk then
            return nil, loadErr
        end
    end

    return true
end

local function clearRuntime()
    Runtime.project = nil
    Runtime.modules = {}
    Runtime.env = nil
    Runtime.state = {}
    collectgarbage("collect")
    sendToServer("CLEARED")
    print("Project cleared")
end

local function pushProject(jsonText)
    if Runtime.downloading then
        reportError("push", "download already running")
        return
    end

    Runtime.downloading = true

    local data, jsonErr = Json.decode(jsonText)
    if not data then
        Runtime.downloading = false
        reportError("push_json", jsonErr)
        return
    end

    local manifest, manifestErr = normalizeManifest(data)
    if not manifest then
        Runtime.downloading = false
        reportError("push_manifest", manifestErr)
        return
    end

    local baseUrl = manifest.baseUrl or ("http://" .. tostring(Runtime.serverIP) .. ":" .. tostring(HTTP_PORT) .. "/")
    if baseUrl:sub(-1) ~= "/" then
        baseUrl = baseUrl .. "/"
    end

    local stageRoot = "incoming_project"
    local activeRoot = "active_project"

    deleteTree(stageRoot)
    love.filesystem.createDirectory(stageRoot)

    for _, path in ipairs(manifest.files) do
        local ok, err = downloadFile(baseUrl, path, stageRoot .. "/" .. path)
        if not ok then
            Runtime.downloading = false
            deleteTree(stageRoot)
            reportError("push_download", err)
            return
        end
    end

    if not love.filesystem.getInfo(stageRoot .. "/" .. manifest.entry, "file") then
        Runtime.downloading = false
        deleteTree(stageRoot)
        reportError("push_entry", "entry not downloaded: " .. manifest.entry)
        return
    end

    local oldProject = Runtime.project
    local oldModules = Runtime.modules
    local oldEnv = Runtime.env
    local oldState = Runtime.state

    local ok, loadErr = loadProject(stageRoot, manifest.entry)
    if not ok then
        Runtime.project = oldProject
        Runtime.modules = oldModules
        Runtime.env = oldEnv
        Runtime.state = oldState
        Runtime.downloading = false
        deleteTree(stageRoot)
        reportError("push_load", loadErr)
        return
    end

    deleteTree(activeRoot)
    local copyOk, copyErr = copyTree(stageRoot, activeRoot)
    deleteTree(stageRoot)

    if not copyOk then
        Runtime.project = oldProject
        Runtime.modules = oldModules
        Runtime.env = oldEnv
        Runtime.state = oldState
        Runtime.downloading = false
        reportError("push_activate", copyErr)
        return
    end

    local reloadOk, reloadErr = loadProject(activeRoot, manifest.entry)
    if not reloadOk then
        Runtime.project = oldProject
        Runtime.modules = oldModules
        Runtime.env = oldEnv
        Runtime.state = oldState
        Runtime.downloading = false
        reportError("push_reload", reloadErr)
        return
    end

    Runtime.downloading = false
    sendToServer("PUSH_OK " .. tostring(#manifest.files))
    print("Project pushed:", #manifest.files .. " files")
end

local udpThreadCode = [[
    local socket = require("socket")
    local udpChannel, udpPort, magic, response = ...

    local function getLocalIp()
        local probe = socket.udp()
        probe:settimeout(0)
        probe:setpeername("8.8.8.8", 53)
        local ip = probe:getsockname()
        probe:close()
        return ip or "127.0.0.1"
    end

    local function getBroadcast(ip)
        local a, b, c = ip:match("^(%d+)%.(%d+)%.(%d+)%.%d+$")
        if not a then
            return "255.255.255.255"
        end
        return table.concat({a, b, c, "255"}, ".")
    end

    local localIp = getLocalIp()
    local broadcast = getBroadcast(localIp)
    local udp = assert(socket.udp())

    assert(udp:setsockname(localIp, 0))
    assert(udp:setoption("broadcast", true))
    udp:settimeout(3)

    while true do
        udp:sendto(magic, broadcast, udpPort)
        local data, ip = udp:receivefrom()
        if data == response then
            udpChannel:push(ip)
            break
        end
        socket.sleep(0.5)
    end

    udp:close()
]]

local tcpThreadCode = [[
    local socket = require("socket")
    local host, port, toThread, fromThread = ...

    local client = socket.tcp()
    client:settimeout(1)
    local connected = false
    local queue = {}

    local function reconnect()
        connected = false
        client:close()
        client = socket.tcp()
        client:settimeout(1)
    end

    while true do
        if not connected then
            if client:connect(host, port) then
                connected = true
                client:send("HELLO love2d_mobile_loader\n")
                fromThread:push("CONNECTED")
            else
                socket.sleep(1)
            end
        end

        while true do
            local msg = toThread:pop()
            if not msg then
                break
            end

            if connected then
                local ok = client:send(msg .. "\n")
                if not ok then
                    queue[#queue + 1] = msg
                    reconnect()
                    break
                end
            else
                queue[#queue + 1] = msg
            end
        end

        if connected and #queue > 0 then
            for _, msg in ipairs(queue) do
                local ok = client:send(msg .. "\n")
                if not ok then
                    reconnect()
                    break
                end
            end
            if connected then
                queue = {}
            end
        end

        if connected then
            while true do
                local line, err = client:receive("*l")
                if not line then
                    if err and err ~= "timeout" then
                        fromThread:push("DISCONNECTED " .. tostring(err))
                        reconnect()
                    end
                    break
                end

                local ping = line:match("^PING%s+(%d+)")
                if ping then
                    client:send("PONG " .. ping .. "\n")
                else
                    fromThread:push(line)
                end
            end
        end

        socket.sleep(0.05)
    end
]]

local function handleServerLine(line)
    if line == "CONNECTED" then
        Runtime.connected = true
        print("Connected accepted:", Runtime.serverIP)
        sendToServer("READY")
        return
    end

    local disconnected = line:match("^DISCONNECTED%s+(.+)$")
    if disconnected then
        Runtime.connected = false
        print("Disconnected from server:", disconnected)
        return
    end

    if line == "clear()" or line == "CLEAR" then
        clearRuntime()
        return
    end

    local jsonText = line:match("^push%((.*)%)$")
    if jsonText then
        pushProject(jsonText)
        return
    end

    print("Unknown server command:", line)
end

local function callProjectFunction(name, ...)
    local project = Runtime.project
    if not project then
        return
    end

    project.__disabledCallbacks = project.__disabledCallbacks or {}
    if project.__disabledCallbacks[name] then
        return
    end

    local fn = project[name]
    if type(fn) ~= "function" then
        return
    end

    local ok, err
    if project.__usesLoveCallbacks then
        ok, err = xpcall(fn, debug.traceback, ...)
    else
        ok, err = xpcall(fn, debug.traceback, project, ...)
    end

    if not ok then
        project.__disabledCallbacks[name] = true
        reportError(name, err)
    end
end

function Loader.start()
    love.thread.newThread(udpThreadCode):start(udpChannel, UDP_PORT, MAGIC, RESPONSE)
end

function Loader.update(dt)
    if not Runtime.serverIP then
        local ip = udpChannel:pop()
        if ip then
            Runtime.serverIP = ip
            print("Server found:", Runtime.serverIP)
        end
        return
    end

    if not Runtime.tcpThread then
        Runtime.tcpThread = love.thread.newThread(tcpThreadCode)
        Runtime.tcpThread:start(Runtime.serverIP, TCP_PORT, toThread, fromThread)
    end

    while true do
        local line = fromThread:pop()
        if not line then
            break
        end
        handleServerLine(line)
    end

    callProjectFunction("update", dt)
end

function Loader.draw()
    callProjectFunction("draw")
end

function Loader.mousepressed(x, y, button, istouch, presses)
    callProjectFunction("mousepressed", x, y, button, istouch, presses)
end

function Loader.mousereleased(x, y, button, istouch, presses)
    callProjectFunction("mousereleased", x, y, button, istouch, presses)
end

function Loader.mousemoved(x, y, dx, dy, istouch)
    callProjectFunction("mousemoved", x, y, dx, dy, istouch)
end

function Loader.wheelmoved(x, y)
    callProjectFunction("wheelmoved", x, y)
end

function Loader.keypressed(key, scancode, isrepeat)
    callProjectFunction("keypressed", key, scancode, isrepeat)
end

function Loader.keyreleased(key, scancode)
    callProjectFunction("keyreleased", key, scancode)
end

function Loader.textinput(text)
    callProjectFunction("textinput", text)
end

function Loader.touchpressed(id, x, y, dx, dy, pressure)
    callProjectFunction("touchpressed", id, x, y, dx, dy, pressure)
end

function Loader.touchreleased(id, x, y, dx, dy, pressure)
    callProjectFunction("touchreleased", id, x, y, dx, dy, pressure)
end

function Loader.touchmoved(id, x, y, dx, dy, pressure)
    callProjectFunction("touchmoved", id, x, y, dx, dy, pressure)
end

function Loader.gamepadpressed(joystick, button)
    callProjectFunction("gamepadpressed", joystick, button)
end

function Loader.gamepadreleased(joystick, button)
    callProjectFunction("gamepadreleased", joystick, button)
end

function Loader.joystickpressed(joystick, button)
    callProjectFunction("joystickpressed", joystick, button)
end

function Loader.joystickreleased(joystick, button)
    callProjectFunction("joystickreleased", joystick, button)
end

function Loader.resize(w, h)
    callProjectFunction("resize", w, h)
end

function Loader.focus(focused)
    callProjectFunction("focus", focused)
end

function Loader.visible(visible)
    callProjectFunction("visible", visible)
end

function Loader.quit()
    local project = Runtime.project
    if not project or type(project.quit) ~= "function" then
        return
    end

    if project.__usesLoveCallbacks then
        return project.quit()
    end

    return project:quit()
end

function Loader.send(command)
    sendToServer(command)
end

function Loader.clear()
    clearRuntime()
end

function Loader.push(jsonText)
    pushProject(jsonText)
end

function Loader.isConnected()
    return Runtime.connected
end

function Loader.getRuntime()
    return Runtime
end

function love.errhand(msg)
    local errMsg = "Love2D Error:\n" .. tostring(msg) .. "\n" .. debug.traceback()
    originalPrint(errMsg)
    reportError("love_errhand", errMsg)
end

Loader.start()

return Loader
