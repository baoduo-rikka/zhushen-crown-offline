--------------------------------------------------------------------------------
-- 测试/proto-env.lua —— 协议层纯 LuaJIT 单测环境（不启动 Cocos）
--
-- 用法（每个 proto-*.lua 测试脚本首行）：
--     local env = dofile((os.getenv("ZS_TESTS") or ".") .. "/proto-env.lua")
-- 或由 测试/proto-run.ps1 注入 ZS_* 后直接 require。
--
-- 职责（在 logic-env.lua 之上追加，**不修改** logic-dev 的文件）：
--   1. 原样复用 logic-env.lua：package.path（含 .dec）、pb C 模块 shim、cc/FileSystem 桩、
--      断言助手 ok/eq/deep_eq/contains/finish。
--   2. 把 cc 调度器换成**延迟到下一帧**的可泵调度器（logic-env 的桩是「立即执行」，
--      那会把异步语义测没）。并提供 env.pump() 手动推进一帧。
--   3. 注册 package.preload["offline.Offline"]，让 core/server.lua 的
--      scheduleNextFrame 走我们的延迟队列（等价于真机的 Cocos 调度器）。
--   4. 提供一套**独立的** fake native ByteArray（22 个 Lua 可见方法，语义按汇编），
--      用来验证 protocol/bytearray.lua 的 native 适配路径与探针，
--      并复现「getInstance 单例 + increaseSize 不缩 size」的陷阱。
--
-- 【为什么 fake ByteArray 要独立实现，而不是复用 bytearray.lua 的 shim】
--   若用被测对象自己的实现去当"原生参照"，两边同一个 bug 会互相抵消，测试失去意义。
--   这里用另一套字段名（__size/__pos）与另一套代码路径重写一遍，
--   双方只有「照汇编语义」这一条共同约定。
--------------------------------------------------------------------------------

local M = {}

local function to_slash(p) return (p:gsub("\\", "/")) end
local function dirname(p) return (p or ""):match("^(.*)[/\\][^/\\]*$") end

local TESTS = os.getenv("ZS_TESTS")
if not TESTS or TESTS == "" then
    TESTS = dirname(to_slash((arg and arg[0]) or ""))
end
if not TESTS or TESTS == "" then
    error("proto-env: 无法确定测试目录；请用 测试/proto-run.ps1 运行，或设置 ZS_TESTS")
end

--------------------------------------------------------------------------------
-- 1. 复用 logic-env.lua
--------------------------------------------------------------------------------
local base = dofile(TESTS .. "/logic-env.lua")
M.base = base

for _, k in ipairs({ "ROOT", "DECRYPTED", "ASSETS_SRC", "OFFLINE", "TESTS", "SERVER", "SANDBOX" }) do
    M[k] = base[k]
end

-- 断言助手直接转发（测试脚本用 env.eq / env.ok / env.finish）
M.ok         = base.ok
M.eq         = base.eq
M.deep_eq    = base.deep_eq
M.contains   = base.contains
M.section    = base.section
M.finish     = base.finish

--------------------------------------------------------------------------------
-- 2. 延迟调度器（模拟 Cocos「下一帧」）
--------------------------------------------------------------------------------
local pending = {}          -- FIFO：待执行的调度回调
local pumpDepth = 0
local schedHandleSeq = 0
local schedHandles = {}

local function schedule(fn)
    if type(fn) ~= "function" then return nil end
    pending[#pending + 1] = fn
    return #pending
end

M.schedule = schedule

--- 推进 n 帧调度（默认 1 帧）。
-- 每帧执行**调用时已入队**的回调快照；回调里新入队的留到下一帧，
-- 语义与 Cocos scheduleScriptFunc(…, 0 延迟)/下一帧回调一致。
-- @param n number 帧数
-- @param maxSteps number 安全上限（防止被测代码无限自我重排导致死循环）
function M.pump(n, maxSteps)
    n = n or 1
    maxSteps = maxSteps or 10000
    local steps = 0
    for _ = 1, n do
        local batch = pending
        pending = {}
        for _, fn in ipairs(batch) do
            steps = steps + 1
            if steps > maxSteps then
                error("proto-env.pump: 调度回调超过上限 " .. maxSteps ..
                      "（被测代码可能在无限自我重排）")
            end
            local ok, err = pcall(fn)
            if not ok then
                M.scheduleErrors = M.scheduleErrors or {}
                M.scheduleErrors[#M.scheduleErrors + 1] = tostring(err)
            end
        end
        pumpDepth = pumpDepth + 1
    end
    return steps
end

function M.pendingCount()
    return #pending
end

M.scheduleErrors = {}

--- 换掉 cc 的调度器：logic-env 装的是「立即执行」，这里必须改成延迟。
local deferredScheduler = {}
function deferredScheduler:getInstance() return self end
function deferredScheduler:performWithDelay(node, cb, delay) return schedule(cb) end
function deferredScheduler:scheduleScriptFunc(cb, interval, paused)
    schedHandleSeq = schedHandleSeq + 1
    schedHandles[schedHandleSeq] = cb
    return schedHandleSeq
end
function deferredScheduler:unscheduleScriptEntry(handle)
    schedHandles[handle] = nil
end
function deferredScheduler:unscheduleAllCallbacks()
    schedHandles = {}
    pending = {}
end

if cc and cc.Director then
    cc.Director.getInstance = function()
        return {
            getScheduler = function() return deferredScheduler end,
            getWinSize   = function() return { width = 1280, height = 720 } end,
        }
    end
end

-- 让 core/server.lua 的 scheduleNextFrame 走我们的延迟队列
-- （它先 pcall(require,"offline.Offline")，命中则用 Offline.scheduleNextFrame）
package.preload["offline.Offline"] = function()
    return {
        scheduleNextFrame = schedule,
        isStub = true,
    }
end
package.preload["offline.Server"] = function()
    return require("core.server")
end

-- 入包后协议层模块的 require 名是 offline.protocol.xxx（服务端/protocol → src/offline/protocol）。
-- 单测环境里 package.path 指向 服务端/，所以模块名是 protocol.xxx。
-- 这里做别名，让 core/server.lua 里 `require("offline.protocol.bytearray")` 这类
-- 真机写法的代码在单测里也能命中——否则测的就不是真机路径。
for _, n in ipairs({ "bytearray", "frame", "pb", "router", "classmap" }) do
    package.preload["offline.protocol." .. n] = function()
        return require("protocol." .. n)
    end
end

M.deferredScheduler = deferredScheduler

--------------------------------------------------------------------------------
-- 3. fake native ByteArray —— 独立实现，语义照汇编
--
--    内存布局（真机）：+0x28 buffer / +0x30 size / +0x34 pos / +0x38 owned
--    Lua 可见方法（lua_register_ByteArray 的 22 条 DCB）：
--      new readInt32 readUInt32 readInt16 readUInt16 readInt8 readUInt8
--      readString readData writeInt32 writeInt16 writeInt8 writeBuf writeString
--      writeData getPos setPos getLength getInstance increaseSize subBuffer emptyBuffer
--
--    故意**只暴露这 22 个名字**：任何 `getBuffer()/readByte()/create()` 的调用
--    在这里也会像真机一样失败 —— 这正是要测的。
--------------------------------------------------------------------------------
local Fake = {}
Fake.__index = Fake
Fake.__name = "FakeNativeByteArray"

local fchar, fbyte, ffloor, frep, fsub =
    string.char, string.byte, math.floor, string.rep, string.sub

local function fnew(size)
    return setmetatable({ __buf = frep("\0", size or 0), __size = size or 0, __pos = 0, __owned = true }, Fake)
end

local function fensure(self, n)
    if self.__pos + n > self.__size then return false end
    return true
end

function Fake:getLength() return self.__size end
function Fake:getPos() return self.__pos end
function Fake:setPos(n) self.__pos = ffloor(tonumber(n) or 0) end

function Fake:readInt16()
    if not fensure(self, 2) then return 0 end
    local p = self.__pos
    local b1, b2 = fbyte(self.__buf, p + 1, p + 2)
    self.__pos = p + 2
    local v = b1 + b2 * 256
    if v >= 32768 then v = v - 65536 end
    return v
end

function Fake:readUInt16()
    if not fensure(self, 2) then return 0 end
    local p = self.__pos
    local b1, b2 = fbyte(self.__buf, p + 1, p + 2)
    self.__pos = p + 2
    return b1 + b2 * 256
end

function Fake:readInt8()
    if not fensure(self, 1) then return 0 end
    local p = self.__pos
    local b = fbyte(self.__buf, p + 1)
    self.__pos = p + 1
    if b >= 128 then b = b - 256 end
    return b
end

function Fake:readUInt8()
    if not fensure(self, 1) then return 0 end
    local p = self.__pos
    local b = fbyte(self.__buf, p + 1)
    self.__pos = p + 1
    return b
end

function Fake:readInt32()
    if not fensure(self, 4) then return 0 end
    local p = self.__pos
    local b1, b2, b3, b4 = fbyte(self.__buf, p + 1, p + 4)
    self.__pos = p + 4
    local v = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    if v >= 2147483648 then v = v - 4294967296 end
    return v
end

function Fake:readUInt32()
    if not fensure(self, 4) then return 0 end
    local p = self.__pos
    local b1, b2, b3, b4 = fbyte(self.__buf, p + 1, p + 4)
    self.__pos = p + 4
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

function Fake:readData(n)
    n = ffloor(tonumber(n) or 0)
    if not fensure(self, n) then return nil end
    local p = self.__pos
    local s = fsub(self.__buf, p + 1, p + n)
    self.__pos = p + n
    return s
end

function Fake:readString()
    local p = self.__pos
    if p >= self.__size then return nil end
    local stop = self.__buf:find("\0", p + 1, true)
    if stop then
        local s = fsub(self.__buf, p + 1, stop - 1)
        self.__pos = stop
        return s
    end
    local s = fsub(self.__buf, p + 1)
    self.__pos = self.__size
    return s
end

local function fwriteLE(self, n, count)
    if not fensure(self, count) then return end
    n = n % (256 ^ count)
    local out = {}
    for i = 1, count do
        out[i] = fchar(n % 256)
        n = ffloor(n / 256)
    end
    local p = self.__pos
    self.__buf = fsub(self.__buf, 1, p) .. table.concat(out) .. fsub(self.__buf, p + count + 1)
    self.__pos = p + count
end

function Fake:writeInt16(v)
    local n = ffloor(tonumber(v) or 0)
    if n < 0 then n = n + 65536 end
    fwriteLE(self, n, 2)
end

function Fake:writeInt8(v)
    local n = ffloor(tonumber(v) or 0)
    if n < 0 then n = n + 256 end
    fwriteLE(self, n, 1)
end

function Fake:writeInt32(v)
    local n = ffloor(tonumber(v) or 0)
    if n < 0 then n = n + 4294967296 end
    fwriteLE(self, n, 4)
end

function Fake:writeData(s, len)
    if type(s) ~= "string" then return end
    len = ffloor(tonumber(len) or #s)
    if len > #s then len = #s end
    if not fensure(self, len) then return end
    local p = self.__pos
    self.__buf = fsub(self.__buf, 1, p) .. fsub(s, 1, len) .. fsub(self.__buf, p + len + 1)
    self.__pos = p + len
end

function Fake:writeBuf(other, len)
    if type(other) ~= "table" or other.__buf == nil then return end
    local s = fsub(other.__buf, other.__pos + 1)
    if len then s = fsub(s, 1, len) end
    self:writeData(s, #s)
end

function Fake:writeString(s, len)
    s = tostring(s)
    if len and len < #s then s = fsub(s, 1, len) end
    self:writeData(s, #s)
end

--- 语义照 asm increaseSize(854684)：size >= n 时**只** pos=0，size 不缩小
function Fake:increaseSize(n)
    n = ffloor(tonumber(n) or 0)
    if self.__size < n then
        self.__buf = frep("\0", n)
        self.__size = n
    end
    self.__pos = 0
end

function Fake:emptyBuffer()
    self.__buf, self.__size, self.__pos = "", 0, 0
end

function Fake:subBuffer()
    return fnew(0):__assignFrom(fsub(self.__buf, self.__pos + 1))
end

function Fake.__assignFrom(self, s)
    self.__buf, self.__size, self.__pos = s, #s, 0
    return self
end

-- 静态工厂：ByteArray:new(n) == ByteArray::create(NULL, n, true)
-- 兼容点号/冒号两种写法（真机是 `ByteArray:new(n)`）
function Fake.new(a, b)
    local n = (type(a) == "number") and a or b
    return fnew(ffloor(tonumber(n) or 0))
end

-- 单例（asm getInstance: 全局 qword_183AED8）
local singleton = nil
function Fake.getInstance(cls)
    if not singleton then singleton = fnew(0) end
    return singleton
end

--- 用现成字节串造一个（测试辅助，**不是** native API —— 故意不叫 create，
--- 因为 native 的 `create` 并未注册到 Lua，真机上不可用）
function Fake.fromBytes(s)
    local o = fnew(#s)
    o:writeData(s, #s)
    o:setPos(0)
    return o
end

M.FakeNativeByteArray = Fake

--- 安装/卸载全局 ByteArray（模拟真机环境）
function M.installFakeNative()
    _G.ByteArray = Fake
end

function M.uninstallFakeNative()
    _G.ByteArray = nil
end

function M.hasFakeNative()
    return rawget(_G, "ByteArray") == Fake
end

--------------------------------------------------------------------------------
-- 4. 便捷：require 协议层模块（两种布局都试）
--------------------------------------------------------------------------------
function M.req(name)
    local ok, mod = pcall(require, "offline." .. name)
    if ok and mod ~= nil then return mod end
    return require(name)
end

--- 载入客户端 protobuf 栈（会装 pb shim + 设 package.path）
function M.loadPb()
    local pb = M.req("protocol.pb")
    local ok, report = pcall(pb.verify)
    M.pbVerifyOk = ok
    M.pbVerifyReport = report
    return pb
end

return M
