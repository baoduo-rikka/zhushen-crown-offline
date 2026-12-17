--------------------------------------------------------------------------------
-- protocol/bytearray.lua —— ByteArray 兼容对象 + 与客户端原生 ByteArray 的适配
--
-- ============================ 为什么需要这个模块 ============================
--
-- 客户端两侧的接口都是 **C++ ByteArray**（tolua 绑定），不是 Lua string：
--
--   * 发：GameController.dec:41-54
--       local buffer = ByteArray:getInstance()
--       buffer:increaseSize(dataLen + 4)
--       buffer:writeInt16(cmdID) ... buffer:writeData(data, dataLen)
--       self.sock:send(buffer)                 <-- 我们收到的是 ByteArray
--
--   * 收：BaseState.dec:7-12
--       function BaseSate:onDataArrive(byteArray)
--           local cmdID = byteArray:readInt16();
--           local subID = byteArray:readInt16();
--           local arrLen = byteArray:getLength();
--           local arrData = byteArray:readData(arrLen-4);
--           self:onMsg(cmdID,subID,arrData,arrLen)
--       end
--       而 controller.dec:51 是 `self.cur_:onDataArrive(self.sock:getArriveData())`
--       <-- 我们返回的对象要能被上面这几行消费
--
-- **onDataArrive 只调方法，不做任何类型检查，也不把它交给原生层**
-- => 返回一个纯 Lua 表、只要实现这几个方法就 100% 兼容。
--    这消掉了整个项目唯一的高风险面（native 单例 / size 不复位 / 生命周期）。
--    默认走纯 Lua；native 路径保留为可开关的备选（见 M.setPreferNative）。
--
-- ==================== 汇编实证：ByteArray 的真实内存布局 ====================
-- （libcocos2dlua.so.asm，arm64）
--     +0x28 = buffer 指针
--     +0x30 = size（容量/长度）
--     +0x34 = pos（读写游标）
--     +0x38 = owned(copy) 标志
--
-- 关键推论 1：**帧长 = getPos()，不是 getLength()**
--   * Lua `Socket:send` 绑定（sub_79412C）把 ByteArray 交给底层时取的是：
--         LDR X1,[X0,#0x28]   ; buffer
--         LDR W2,[X0,#0x34]   ; ← pos，作为长度传给 socket->send(data,len)
--     即原生 socket 自己就用 pos 当长度。
--   * `ByteArray::increaseSize(int)`（asm 854684）：
--         LDR W8,[X19,#0x30]      ; size
--         CMP W8, W20
--         B.GE loc_7A7888         ; size >= n 时**只做 pos=0，size 不缩小**
--     => 先发大帧再发小帧时 getLength() 会比真实帧长大，用它读会带出陈旧尾巴。
--
-- 关键推论 2：**响应对象的 size 必须恰好等于帧长**
--   BaseState 用 `getLength()` 当 arrLen 再 `readData(arrLen-4)`。
--   若 size 偏大 → 读到尾部垃圾（protobuf 解析出错）；
--   若 size 偏小 → readData 越界返回 nil → 客户端 ParseFromString(nil) 崩。
--   => 用 `ByteArray:new(#s)`（size 恰好 = #s），绝不要用 getInstance()+increaseSize。
--
-- ==================== 汇编实证：Lua 可见的 ByteArray 方法只有 22 个 ============
-- `lua_register_ByteArray` 的字符串表（asm 820255-820460 连续 22 条
--  `DCB "xxx",0 ; DATA XREF: lua_register_ByteArray+N`）：
--     new readInt32 readUInt32 readInt16 readUInt16 readInt8 readUInt8
--     readString readData writeInt32 writeInt16 writeInt8 writeBuf writeString
--     writeData getPos setPos getLength getInstance increaseSize subBuffer emptyBuffer
--
-- **不在** Lua 绑定里的（虽然 C++ 符号表里有）：
--     getBuffer / create / leftLength / readByte / writeByte / readShort / writeShort
--     / readInt / writeInt / init / readBuffer / writeBuffer / getInstance 之外的静态工厂
-- => 任何 `ba:getBuffer()` / `ba:readByte()` / `ByteArray:create(...)` 的写法在真机上
--    都会抛错。**这是本项目早期踩过的坑，勿再犯。**
--
-- 附带实证：`readInt16` 确实存在（= ByteArray::readShort + SXTH 符号扩展），
-- 不需要别名包装；Lua 侧拿到的是**有符号** -32768..32767。
--
-- 附加实证：
--   * `getPos()`  → LDR S0,[X0,#0x34]        （asm sub_792D10）
--   * `setPos(n)`→ STR W0,[X20,#0x34]        （asm sub_792DEC，**不校验、不截断**）
--   * `getLength()` → LDR S0,[X0,#0x30]      （asm sub_792ED8）
--   * `writeData` 绑定参数：tolua_isusertype(1)+tolua_isstring(2)+tolua_isnumber(3)
--                 => `ba:writeData(luaString, len)`   （asm sub_792BE8）
--   * `ByteArray:new(n)`（asm sub_791D60）=
--         ByteArray::create(NULL, n, /*copy=*/1)
--     每次都是**新实例**（不是单例），size=n、pos=0；单例只有 getInstance()。
--------------------------------------------------------------------------------

local M = {}

local char  = string.char
local byte  = string.byte
local floor = math.floor
local rep   = string.rep
local sub   = string.sub

local NATIVE_NAME = "ByteArray"

--------------------------------------------------------------------------------
-- 一、纯 Lua 的 ByteArray 兼容实现
--------------------------------------------------------------------------------

local LuaBA = {}
LuaBA.__index = LuaBA
LuaBA.__name = "LuaByteArray"

local function newObj(buf, size, pos, growable)
    return setmetatable({
        buf_      = buf or "",
        size_     = size or 0,
        pos_      = pos or 0,
        growable_ = growable or false,
    }, LuaBA)
end

--- 按 size 建（对齐 native `ByteArray:new(n)`）。
-- ⚠️ 与 native 的唯一差异：native 的缓冲是 operator new[] 出来的**未初始化**内存，
--    本实现零填充。对帧路径无影响（写入后才读），但行为更确定。
-- 注意这是**普通函数**（参数就是 n）；`M.new` 做了点号/冒号两种调用的兼容。
function LuaBA.new(n)
    n = floor(tonumber(n) or 0)
    if n < 0 then n = 0 end
    return newObj(rep("\0", n), n, 0, false)
end

--- 用现成字节串建（size = #s，pos = 0）。这是 getArriveData 需要的形态。
function LuaBA.fromString(s)
    if type(s) ~= "string" then
        error("LuaByteArray.fromString: 需要 string，收到 " .. type(s), 2)
    end
    return newObj(s, #s, 0, false)
end

--- 可增长的空对象：给测试/组帧用（native 没有这个概念，写入前必须 increaseSize）。
function LuaBA.growable()
    return newObj("", 0, 0, true)
end

--------------------------------------------------------------------------------
-- 只读访问器（与 native 同义）
--------------------------------------------------------------------------------

function LuaBA:getLength()          -- native: [0x30] size
    return self.size_
end

function LuaBA:getPos()             -- native: [0x34] pos
    return self.pos_
end

function LuaBA:setPos(n)            -- native: 直接写 [0x34]，不校验
    self.pos_ = floor(tonumber(n) or 0)
    return self
end

--- 剩余可读字节数（native 有 leftLength()，但**未注册到 Lua**；这里只作扩展）
function LuaBA:leftLength()
    return self.size_ - self.pos_
end

--------------------------------------------------------------------------------
-- 读：语义严格照汇编
--   越界规则（asm readShort 853866 / readData 854070）：
--     pos + n > size  ->  readShort 返回 0（pos 不变）
--                         readData  返回 NULL（→ Lua nil，pos 不变）
--------------------------------------------------------------------------------

local function boundsOK(self, n)
    return self.pos_ + n <= self.size_
end

function LuaBA:readInt16()
    if not boundsOK(self, 2) then return 0 end
    local p = self.pos_
    local b1, b2 = byte(self.buf_, p + 1, p + 2)
    self.pos_ = p + 2
    local v = b1 + b2 * 256
    if v >= 32768 then v = v - 65536 end      -- SXTH：有符号
    return v
end

function LuaBA:readUInt16()
    if not boundsOK(self, 2) then return 0 end
    local p = self.pos_
    local b1, b2 = byte(self.buf_, p + 1, p + 2)
    self.pos_ = p + 2
    return b1 + b2 * 256
end

-- 注意：readInt8/readUInt8/readInt32/readUInt32 的**名字**在 lua_register_ByteArray
-- 里实证存在，但其绑定内部实现未逐行核对（不在帧路径上）。这里按命名约定实现：
-- Int* = 有符号、UInt* = 无符号、越界 = 0。真机探针会打印它们的实际行为供比对。
function LuaBA:readInt8()
    if not boundsOK(self, 1) then return 0 end
    local p = self.pos_
    local b = byte(self.buf_, p + 1)
    self.pos_ = p + 1
    if b >= 128 then b = b - 256 end
    return b
end

function LuaBA:readUInt8()
    if not boundsOK(self, 1) then return 0 end
    local p = self.pos_
    local b = byte(self.buf_, p + 1)
    self.pos_ = p + 1
    return b
end

function LuaBA:readInt32()
    if not boundsOK(self, 4) then return 0 end
    local p = self.pos_
    local b1, b2, b3, b4 = byte(self.buf_, p + 1, p + 4)
    self.pos_ = p + 4
    local v = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    if v >= 2147483648 then v = v - 4294967296 end
    return v
end

function LuaBA:readUInt32()
    if not boundsOK(self, 4) then return 0 end
    local p = self.pos_
    local b1, b2, b3, b4 = byte(self.buf_, p + 1, p + 4)
    self.pos_ = p + 4
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

--- 读 n 字节。越界返回 nil（对齐 native 返回 NULL → tolua push nil）。
function LuaBA:readData(n)
    n = floor(tonumber(n) or 0)
    if n < 0 then n = 0 end
    if not boundsOK(self, n) then
        return nil
    end
    local p = self.pos_
    local s = sub(self.buf_, p + 1, p + n)
    self.pos_ = p + n
    return s
end

--- 读 C 风格字符串（到 NUL 或末尾为止，跳过 NUL）。
-- native `readString` 的绑定实现未逐行核对；帧路径不使用它。
function LuaBA:readString()
    local p = self.pos_
    if p >= self.size_ then
        return nil
    end
    local stop = self.buf_:find("\0", p + 1, true)
    local s
    if stop then
        s = sub(self.buf_, p + 1, stop - 1)
        self.pos_ = stop
    else
        s = sub(self.buf_, p + 1)
        self.pos_ = self.size_
    end
    return s
end

--------------------------------------------------------------------------------
-- 写
--------------------------------------------------------------------------------

local function ensureWrite(self, n)
    if self.pos_ + n <= self.size_ then
        return true
    end
    if self.growable_ then
        -- 只在扩展对象上自动扩容（native 语义是必须先 increaseSize）
        local need = self.pos_ + n
        local keep = self.buf_ or ""
        self.buf_ = keep .. rep("\0", need - #keep)
        self.size_ = need
        return true
    end
    return false
end

local function writeLE(self, n, count)
    if not ensureWrite(self, count) then
        return self
    end
    n = n % (256 ^ count)
    local out = {}
    for i = 1, count do
        out[i] = char(n % 256)
        n = floor(n / 256)
    end
    local p = self.pos_
    self.buf_ = sub(self.buf_, 1, p) .. table.concat(out) .. sub(self.buf_, p + count + 1)
    self.pos_ = p + count
    return self
end

function LuaBA:writeInt16(v)
    local n = floor(tonumber(v) or 0)
    if n < 0 then n = n + 65536 end
    return writeLE(self, n, 2)
end

function LuaBA:writeInt8(v)
    local n = floor(tonumber(v) or 0)
    if n < 0 then n = n + 256 end
    return writeLE(self, n, 1)
end

function LuaBA:writeInt32(v)
    local n = floor(tonumber(v) or 0)
    if n < 0 then n = n + 4294967296 end
    return writeLE(self, n, 4)
end

--- 写原始字节。签名对齐 native：`writeData(string, len)`；len 可省略（默认 #s）。
function LuaBA:writeData(s, len)
    if type(s) ~= "string" then
        error("LuaByteArray:writeData 需要 string", 2)
    end
    len = len or #s
    len = floor(tonumber(len) or 0)
    if len < 0 then len = 0 end
    if len > #s then len = #s end
    if not ensureWrite(self, len) then
        return self
    end
    local p = self.pos_
    self.buf_ = sub(self.buf_, 1, p) .. sub(s, 1, len) .. sub(self.buf_, p + len + 1)
    self.pos_ = p + len
    return self
end

--- 写入另一个 ByteArray 的剩余可读字节（近似 native `writeBuf`）。
function LuaBA:writeBuf(other, len)
    if type(other) ~= "table" or other.buf_ == nil then
        return self
    end
    local s = sub(other.buf_, other.pos_ + 1)
    if len then s = sub(s, 1, len) end
    return self:writeData(s, #s)
end

function LuaBA:writeString(s, len)
    s = tostring(s)
    if len and len < #s then s = sub(s, 1, len) end
    return self:writeData(s, #s)
end

--------------------------------------------------------------------------------
-- 容量管理（语义严格照 asm increaseSize 854684）
--   size >= n : **只** pos = 0（size 不变）
--   size <  n : 重新分配 n 字节（**内容丢失**）、size = n、pos = 0
--------------------------------------------------------------------------------

function LuaBA:increaseSize(n)
    n = floor(tonumber(n) or 0)
    if n < 0 then n = 0 end
    if self.size_ < n then
        self.buf_ = rep("\0", n)      -- native 是未初始化内存；这里零填充
        self.size_ = n
    end
    self.pos_ = 0
    return self
end

function LuaBA:emptyBuffer()
    self.buf_ = ""
    self.size_ = 0
    self.pos_ = 0
    return self
end

--- 近似 native `subBuffer`（绑定实现未核对）。返回从 pos 起的剩余字节新对象。
function LuaBA:subBuffer()
    return LuaBA.fromString(sub(self.buf_, self.pos_ + 1))
end

--------------------------------------------------------------------------------
-- 非 native 的扩展（明确标注，勿在客户端代码里依赖）
--------------------------------------------------------------------------------

--- 取整个缓冲（size 字节）——用于日志/断言。native 无此方法。
function LuaBA:raw()
    return self.buf_
end

function LuaBA:isLuaByteArray()
    return true
end

M.LuaByteArray = LuaBA
M.fromString = LuaBA.fromString
M.newFrame  = LuaBA.growable     -- 可增长空对象（契约要求的 M.newFrame）

--- 兼容 `M.new(n)` 与 `M:new(n)` 两种写法（native 是 `ByteArray:new(n)`）。
-- 判据：第一个参数是 number 就当 n，否则（是 self/类表）取第二个。
local function newDual(a, b)
    local n = (type(a) == "number") and a or b
    return LuaBA.new(n or 0)
end
M.new = newDual

--------------------------------------------------------------------------------
-- 二、native 适配（可选；默认关闭，见 M.setPreferNative）
--------------------------------------------------------------------------------

local nativeState = nil          -- nil=未探测, false=不可用, table=可用信息
local nativeWarned = false

local function nativeClass()
    local C = rawget(_G, NATIVE_NAME)
    if C == nil then return nil end
    local t = type(C)
    if t ~= "table" and t ~= "userdata" then return nil end
    return C
end

--- 返回全局是否有 native ByteArray 类表
function M.hasNativeClass()
    return nativeClass() ~= nil
end

--- 真机/单测探针：完整往返一次，确认 native API 的真实行为。
-- 全部包在 pcall 里：任何一步不符合预期都判为不可用，自动退回纯 Lua。
-- @return ok boolean, info table|string
function M.probeNative()
    local C = nativeClass()
    if not C then
        return false, "无全局 " .. NATIVE_NAME
    end
    local info = {}
    local ok, err = pcall(function()
        local probe = "\1\2\3\4" .. "PAYLOAD"
        local ba = C:new(#probe)
        info.new_ok = true
        ba:writeData(probe, #probe)
        info.write_pos = ba:getPos()
        info.write_len = ba:getLength()
        ba:setPos(0)
        local a = ba:readInt16()
        local b = ba:readInt16()
        info.readInt16 = { a, b }
        local rest = ba:readData(#probe - 4)
        info.readData_rest = rest
        info.pos_after = ba:getPos()
        info.leftLength_visible = type(ba.leftLength) == "function"
        info.getBuffer_visible = type(ba.getBuffer) == "function"
        info.readByte_visible = type(ba.readByte) == "function"
        info.create_visible = type(C.create) == "function"
        if info.write_pos ~= #probe then
            error("getPos 不等于写入长度: " .. tostring(info.write_pos))
        end
        if info.write_len ~= #probe then
            error("getLength 不等于 #s: " .. tostring(info.write_len))
        end
        if a ~= 0x0201 or b ~= 0x0403 then
            error(string.format("readInt16 结果异常: %s, %s", tostring(a), tostring(b)))
        end
        if rest ~= "PAYLOAD" then
            error("readData 结果异常: " .. tostring(rest))
        end
    end)
    if not ok then
        return false, tostring(err)
    end
    return true, info
end

local function nativeUsable()
    if nativeState == nil then
        local ok, info = M.probeNative()
        nativeState = ok and info or false
        if not ok and not nativeWarned then
            nativeWarned = true
            -- 不 print 到 stdout 污染协议层；用 M.lastNativeError 暴露
            M.lastNativeError = info
        end
    end
    return nativeState ~= false
end

--- 是否优先使用 native ByteArray 构造响应对象。
-- **默认 false**（Lead 决策）：纯 Lua 对象已 100% 兼容 BaseState，
-- 且彻底消除 native 单例/size/生命周期风险。置 true 后仍会自动探针兜底。
M.preferNative = false

function M.setPreferNative(b)
    M.preferNative = (b == true)
    return M.preferNative
end

--- 构造 native 响应对象（仅当 M.preferNative 且探针通过时使用）
local function makeNative(s)
    local C = nativeClass()
    if not C then return nil, "无 native ByteArray" end
    local ba = C:new(#s)             -- ByteArray::create(NULL, #s, true)：新实例，size 恰好 = #s
    ba:writeData(s, #s)              -- 写原始字节，pos 推到 #s
    ba:setPos(0)                     -- 归零，让客户端 readInt16 从头读
    return ba
end

--------------------------------------------------------------------------------
-- 三、适配 API（契约：M.isByteArray / M.read / M.create / M.newFrame）
--------------------------------------------------------------------------------

--- 判据：有 getLength 方法即可（native userdata 与纯 Lua 表都满足）。
function M.isByteArray(v)
    if v == nil then return false end
    local t = type(v)
    if t ~= "table" and t ~= "userdata" then return false end
    local ok, f = pcall(function() return v.getLength end)
    return ok and f ~= nil
end

--- 取**权威帧长**。
-- native / LuaBA：getPos()（写游标 = 已写入字节数）
-- string：        #s
-- 其他：          getLength()（**降级路径，会打印一次告警**）
function M.length(v)
    if type(v) == "string" then
        return #v
    end
    if not M.isByteArray(v) then
        return nil, "不是 ByteArray 也不是 string: " .. type(v)
    end
    local ok, pos = pcall(function() return v:getPos() end)
    if ok and type(pos) == "number" then
        return pos
    end
    -- getPos 不存在（不该发生）：退回 getLength，并明确告警
    if not nativeWarned then
        nativeWarned = true
        io.write("[bytearray] 警告：对象没有 getPos()，降级用 getLength() 取长度；" ..
                 "若该对象复用过大帧，长度会偏大（increaseSize 不缩小 size）\n")
    end
    local ok2, len = pcall(function() return v:getLength() end)
    if ok2 and type(len) == "number" then
        return len
    end
    return nil, "既拿不到 getPos 也拿不到 getLength"
end

--- 把客户端发来的 ByteArray 解成**裸帧字节串**。
-- 只读路径：getPos 取长度 → setPos(0) → readData(len) → 还原 pos。
-- **不使用 getBuffer/readByte**（Lua 未注册）。
-- @param v ByteArray|string
-- @return raw string|nil, err string|nil
function M.read(v)
    if type(v) == "string" then
        return v
    end
    if not M.isByteArray(v) then
        return nil, "M.read 需要 ByteArray 或 string，收到 " .. type(v)
    end

    local len, lerr = M.length(v)
    if len == nil then
        return nil, lerr
    end
    if len < 4 then
        return nil, string.format("帧过短(%d < 4)", len)
    end

    local saved = len
    local okSet = pcall(function() v:setPos(0) end)
    if not okSet then
        return nil, "setPos(0) 失败"
    end

    local okRd, raw = pcall(function() return v:readData(len) end)
    pcall(function() v:setPos(saved) end)     -- 还原游标（无害：客户端下次 increaseSize 也归零）

    if not okRd then
        return nil, "readData 抛错: " .. tostring(raw)
    end
    if type(raw) ~= "string" then
        return nil, string.format("readData(%d) 越界返回 nil（size 不足）", len)
    end
    if #raw ~= len then
        return nil, string.format("readData 返回 %d 字节，期望 %d", #raw, len)
    end
    return raw
end

--- 裸帧字节串 -> 供 `sock:getArriveData()` 返回的对象。
-- 默认纯 Lua 对象（每次都是**独立实例**，不会互相覆盖）；
-- 若 M.preferNative 且 native 探针通过，则用 `ByteArray:new(#s)+writeData+setPos(0)`。
-- @param s string 裸帧
-- @return obj|nil, err
function M.create(s)
    if type(s) ~= "string" then
        return nil, "M.create 需要 string，收到 " .. type(s)
    end
    if #s < 4 then
        return nil, string.format("帧过短(%d < 4)", #s)
    end
    if M.preferNative and nativeUsable() then
        local ok, obj = pcall(makeNative, s)
        if ok and obj ~= nil then
            return obj
        end
        M.lastNativeError = tostring(obj)
    end
    return M.fromString(s)
end

--- 测试用：清掉 native 探针缓存，强制下次重新探测
function M.__resetProbeForTest()
    nativeState = nil
    M.lastNativeError = nil
    nativeWarned = false
    return true
end

--- 诊断信息（真机验证时打印）
function M.diagnostics()
    local ok, info = M.probeNative()
    return {
        native_class_present = M.hasNativeClass(),
        prefer_native        = M.preferNative,
        probe_ok             = ok,
        probe_info           = info,
        last_native_error    = M.lastNativeError,
        nativeWarned         = nativeWarned,
    }
end

return M
