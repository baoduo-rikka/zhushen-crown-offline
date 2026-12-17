--------------------------------------------------------------------------------
-- logic-env.lua —— 纯 LuaJIT 单测环境引导（不启动 Cocos）
--
-- 用法（在任意 logic-*.lua 测试脚本里）：
--     local env = dofile("E:/手游解包/诸神/离线改造/测试/logic-env.lua")
-- 或在脚本首行：
--     require("logic-env")   -- 需先把 测试/ 加进 package.path
--
-- 职责：
--   1. 把客户端解密后的 .dec 源码目录挂进 package.path（注意扩展名是 .dec）
--   2. 用 logic-pbshim.lua 顶替 `pb` C 模块（package.preload）
--   3. 提供 cc / FileSystem / cjson 的最小桩，使 data/store.lua 可在裸 LuaJIT 下跑
--   4. 暴露 assert 助手与 ROOT 路径
--------------------------------------------------------------------------------

local M = {}

--------------------------------------------------------------------------------
-- 0. 路径解析（编码无关）
--
-- 【为什么不能硬编码中文路径字面量】
-- 本文件是 UTF-8 编码，而 Windows CRT（本机 ANSI 代码页 = 936/GBK）在
-- fopen/loadfile 时按 ANSI 代码页解释路径字节。UTF-8 编码的中文路径字节
-- 不是合法 GBK 序列 → fopen 报 EILSEQ（"Illegal byte sequence"）→ require 失败。
--
-- 【三条可用通道，按可靠性排序】
--   1. **环境变量**（推荐，正式通道）：由 测试/logic-run.ps1 注入。
--      PowerShell 内部是 UTF-16，SetEnvironmentVariable 时 MSVCRT 会把环境块
--      按 ANSI 代码页转成字节给 `os.getenv` —— 与文件系统编码一致，实测 io.open 成功。
--   2. **arg[0] 反推**：shell 以 ANSI 代码页传参，字节形态同样与文件系统一致。
--   3. **目录探测**：io.popen("dir /b /ad")，用「能否 io.open 探针文件」判定，
--      不做中文字面量匹配。此路在部分受限环境下 popen 会崩，故用 pcall 兜住。
--------------------------------------------------------------------------------

local function to_slash(p) return (p:gsub("\\", "/")) end

local function dirname(p)
    return (p or ""):match("^(.*)[/\\][^/\\]*$")
end

local function is_file(p)
    local f = io.open(p, "rb")
    if f then f:close() return true end
    return false
end

local function list_subdirs(path)
    local t = {}
    local winpath = path:gsub("/", "\\")
    -- 注意：cmd 的 dir 需要反斜杠路径（正斜杠会被当成开关解析）
    local okp, p = pcall(io.popen, 'dir /b /ad "' .. winpath .. '" 2>nul')
    if not okp or not p then return t end
    local okr = pcall(function()
        for line in p:lines() do
            line = line:gsub("[\r\n]+$", "")
            if line ~= "" then t[#t + 1] = line end
        end
    end)
    pcall(function() p:close() end)
    if not okr then return {} end
    return t
end

M.list_subdirs = list_subdirs
M.is_file = is_file
M.dirname = dirname

local function env_path(name)
    local v = os.getenv(name)
    if v and v ~= "" then return to_slash(v):gsub("/+$", "") end
    return nil
end

-- 通道 1 + 2
local TESTS = env_path("ZS_TESTS")
if not TESTS then
    TESTS = dirname(to_slash((arg and arg[0]) or ""))
end
if not TESTS then
    error("logic-env: 无法确定测试目录；请用 测试/logic-run.ps1 运行，或设置 ZS_TESTS。")
end
local OFFLINE = env_path("ZS_OFFLINE") or dirname(TESTS)
local ROOT = env_path("ZS_ROOT") or dirname(OFFLINE)

-- 通道 3：发现含 decrypted/assets/src 的子目录（不靠名字匹配）
local function discover_child(root, probe)
    if not root then return nil end
    if is_file(root .. probe) then return root end
    for _, name in ipairs(list_subdirs(root)) do
        local cand = root .. "/" .. name
        if is_file(cand .. probe) then return cand end
    end
    return nil
end

-- 旧版解密树是 .dec（反编译产物），新版（2.1.36.87091）解开 XXTEA 后直接就是 .luac 明文
local DECRYPTED = env_path("ZS_DECRYPTED")
    or discover_child(ROOT, "/decrypted/assets/src/protobuf/protobuf.dec")
    or discover_child(ROOT, "/decrypted/assets/src/protobuf/protobuf.luac")
if not DECRYPTED then
    error("logic-env: 找不到 decrypted 源码目录。" ..
          "请设置 ZS_DECRYPTED 环境变量（指向 .../诸神皇冠_反汇编/decrypted）。" ..
          " ROOT=" .. tostring(ROOT))
end
local ASSETS_SRC = DECRYPTED .. "/assets/src"

M.ROOT = ROOT
M.DECRYPTED = DECRYPTED
M.ASSETS_SRC = ASSETS_SRC
M.OFFLINE = OFFLINE
M.TESTS = TESTS
-- 服务端目录：OFFLINE 本身，或 OFFLINE 下含 logic/protocol 的子目录
M.SERVER = env_path("ZS_SERVER")
    or discover_child(OFFLINE, "/logic/init.lua")
    or discover_child(OFFLINE, "/protocol/frame.lua")
    or OFFLINE

--------------------------------------------------------------------------------
-- 1. package.path
--------------------------------------------------------------------------------
-- 注意：客户端解密产物扩展名是 .dec，不是 .lua。
local paths = {
    TESTS .. "/?.lua",                                     -- 测试脚本互相 require
    M.SERVER .. "/?.lua",                                  -- 离线服务端模块（logic/router/...）
    M.SERVER .. "/?/init.lua",
    -- 客户端 addSearchPath("src/protobuf/")：require "protobuf"/"encoder"/... 落在这里
    ASSETS_SRC .. "/protobuf/?.dec",
    ASSETS_SRC .. "/protobuf/?/init.dec",
    ASSETS_SRC .. "/protobuf/?.luac",
    ASSETS_SRC .. "/protobuf/?/init.luac",
    -- 客户端 addSearchPath("src/app/net/pb_lua/")：require "LoginMsg_pb" 落在这里
    ASSETS_SRC .. "/app/net/pb_lua/?.dec",
    ASSETS_SRC .. "/app/net/pb_lua/?.luac",
    -- 点号路径：require "app.net.BaseState" -> src/app/net/BaseState.dec
    ASSETS_SRC .. "/?.dec",
    ASSETS_SRC .. "/?/init.dec",
    ASSETS_SRC .. "/?.luac",
    ASSETS_SRC .. "/?/init.luac",
    ASSETS_SRC .. "/?.lua",
}
package.path = table.concat(paths, ";") .. ";" .. package.path

--------------------------------------------------------------------------------
-- 2. pb C 模块 -> 纯 Lua shim
--------------------------------------------------------------------------------
package.preload["pb"] = function()
    return dofile(TESTS .. "/logic-pbshim.lua")
end

--------------------------------------------------------------------------------
-- 3. cc / FileSystem / cjson 最小桩
--------------------------------------------------------------------------------
-- 3a. cjson：优先真模块（LuaJIT 环境通常没有），否则用内置极简实现
local cjson_ok = pcall(require, "cjson")
if not cjson_ok then
    package.preload["cjson"] = function()
        return dofile(TESTS .. "/logic-json.lua")
    end
end
package.preload["json"] = function() return require("cjson") end

-- 3b. FileSystem 桩：写到 测试/_sandbox/ 下，便于断言落盘内容
local SANDBOX = TESTS .. "/_sandbox"
M.SANDBOX = SANDBOX

local function ensure_dir(p)
    -- 纯 Lua 无 mkdir；借 os.execute 建目录（仅在测试环境使用）
    os.execute('mkdir "' .. p:gsub("/", "\\") .. '" 2>nul')
end
M.ensure_dir = ensure_dir
ensure_dir(SANDBOX)

local fs_stub_install = function()
    FileSystem = {
        saveDir = SANDBOX .. "/",
        writablePath = SANDBOX .. "/",
        getWritablePath = function() return SANDBOX .. "/" end,
        isFileExist = function(p)
            local f = io.open(p, "rb")
            if f then f:close() return true end
            return false
        end,
        -- 极简文件 IO，供 store.lua 在没有 io 封装时使用
        writeFile = function(path, data)
            local f = assert(io.open(path, "wb"))
            f:write(data) f:close()
        end,
        readFile = function(path)
            local f = io.open(path, "rb")
            if not f then return nil end
            local d = f:read("*a") f:close()
            return d
        end,
        removeFile = function(path) os.remove(path) end,
    }
    return FileSystem
end
M.fs_stub_install = fs_stub_install
if not rawget(_G, "FileSystem") then fs_stub_install() end

-- 3c. cc 桩：只实现被逻辑层/存档层真正用到的部分
local function cc_stub_install()
    local Scheduler = {}
    function Scheduler:getInstance() return self end
    function Scheduler:performWithDelay(node, cb, delay)
        -- 测试环境立即执行（同步），逻辑层不应依赖它
        if cb then cb() end
    end

    cc = {
        Director = {
            getInstance = function()
                return {
                    getScheduler = function() return Scheduler end,
                    getWinSize = function() return { width = 1280, height = 720 } end,
                }
            end,
        },
        UserDefault = {
            getInstance = function()
                local store = {}
                return {
                    getStringForKey = function(_, k) return store[k] or "" end,
                    setStringForKey = function(_, k, v) store[k] = v end,
                    getIntegerForKey = function(_, k) return tonumber(store[k]) or 0 end,
                    setIntegerForKey = function(_, k, v) store[k] = v end,
                    flush = function() end,
                }
            end,
        },
        FileUtils = {
            getInstance = function()
                return {
                    getWritablePath = function() return SANDBOX .. "/" end,
                    isFileExist = function(_, p)
                        local f = io.open(p, "rb")
                        if f then f:close() return true end
                        return false
                    end,
                }
            end,
        },
        LOG = function() end,
    }
    return cc
end
M.cc_stub_install = cc_stub_install
if not rawget(_G, "cc") then cc_stub_install() end

--------------------------------------------------------------------------------
-- 4. 断言助手
--------------------------------------------------------------------------------
local checks, failures = 0, {}

local function ok(cond, msg)
    checks = checks + 1
    if not cond then
        failures[#failures + 1] = msg or "assertion failed"
        io.write("  [FAIL] ", tostring(msg), "\n")
    end
    return cond
end

local function eq(actual, expected, msg)
    checks = checks + 1
    if actual ~= expected then
        failures[#failures + 1] = string.format("%s: expected %s, got %s",
            msg or "eq", tostring(expected), tostring(actual))
        io.write("  [FAIL] ", tostring(msg), " — expected <",
            tostring(expected), "> got <", tostring(actual), ">\n")
        return false
    end
    return true
end

-- 深度比较（用于表结构）
local function deep_eq(a, b, path)
    path = path or "root"
    if type(a) ~= type(b) then
        ok(false, path .. ": type " .. type(a) .. " ~= " .. type(b))
        return false
    end
    if type(a) ~= "table" then
        return eq(a, b, path)
    end
    local good = true
    for k, v in pairs(a) do
        if not deep_eq(v, b[k], path .. "." .. tostring(k)) then good = false end
    end
    for k in pairs(b) do
        if a[k] == nil then
            ok(false, path .. "." .. tostring(k) .. ": 只在期望值里存在")
            good = false
        end
    end
    return good
end

local function contains(hay, needle, msg)
    checks = checks + 1
    if type(hay) ~= "string" or not hay:find(needle, 1, true) then
        failures[#failures + 1] = (msg or "contains") .. ": 未找到 " .. tostring(needle)
        io.write("  [FAIL] ", tostring(msg), " — 未找到 <", tostring(needle), ">\n")
        return false
    end
    return true
end

M.ok = ok
M.eq = eq
M.deep_eq = deep_eq
M.contains = contains

function M.section(name)
    io.write("== ", name, "\n")
end

-- 测试收尾：返回 0/1 作为进程退出码
function M.finish(title)
    io.write("\n---- ", title or "测试", " ----\n")
    if #failures == 0 then
        io.write(string.format("PASS  %d 项断言全部通过\n", checks))
        return 0
    end
    io.write(string.format("FAIL  %d / %d 项断言失败\n", #failures, checks))
    for _, f in ipairs(failures) do io.write("  - ", f, "\n") end
    return 1
end

return M
