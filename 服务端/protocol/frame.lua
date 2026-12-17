--------------------------------------------------------------------------------
-- protocol/frame.lua —— 裸协议帧编解码（契约 §4.1/§4.2/§4.4）
--
-- 【线上格式】客户端 GameController:sendMessage（GameController.dec:41-54）：
--     local data  = request:SerializeToString()
--     local dataLen = request:ByteSize()
--     local buffer = ByteArray:getInstance()
--     buffer:increaseSize(dataLen + 4)
--     buffer:writeInt16(cmdID)
--     buffer:writeInt16(subCmdID)
--     buffer:writeData(data, dataLen)
--     self.sock:send(buffer)
--   => 帧体 = [cmdID:int16 LE][subID:int16 LE][protobuf payload]
--
-- 【本模块处理的帧**没有**长度前缀】
--   长度前缀是**原生 socket 层**（BufferAsySocket::send 的 `STRH W21,[X0],#2`）
--   和压缩（SnapyCodec）加的；LocalSocket 完全取代了原生 socket，
--   所以 send()收到的、以及 getArriveData()要还回去的，都是**裸帧**。
--   BaseState.dec:7-12 也是按裸帧消费的（上来就 readInt16 取 cmdID）。
--   => 本模块的 encode/decode 一律不加也不读长度头。
--
-- 【为什么手写字节序，不用 string.pack】
--   实测本机 LuaJIT 2.1.1720049189：
--     $ luajit -e "print(type(string.pack))"  ->  nil
--   string.pack 是 Lua 5.3 的，LuaJIT 2.1（Lua 5.1 语义）没有。
--   因此用 string.char/byte + 算术实现小端 int16。**不依赖 bit 库**，
--   这样同一份代码在 LuaJIT / Lua 5.1 / 5.3 下行为一致，便于纯 Lua 回归测试。
--
-- 【与原生 ByteArray 的语义对齐（汇编实证）】
--   ByteArray::readShort()（asm 853866）返回的是 LDRH 无符号值，
--   但 Lua 绑定 readInt16（asm sub_792010）做了 `SXTH W8,W0` 再 pushnumber，
--   所以 Lua 侧拿到的是**有符号**-32768..32767。
--   本模块 decode 同样返回有符号值，与客户端读出来的一致。
--------------------------------------------------------------------------------

local Frame = {}

Frame.HEADER_SIZE = 4

local char  = string.char
local byte  = string.byte
local floor = math.floor

-- int16 表示范围：编码时同时接受有符号写法（-1）与无符号写法（65535），
-- 因为同一批 16 位在两侧可能被当成不同符号；超出范围一律报错，避免静默截断。
local INT16_MIN, INT16_MAX = -32768, 65535

--------------------------------------------------------------------------------
-- int16 原语（小端）
--------------------------------------------------------------------------------

--- 把整数编成 2 字节小端串。
-- @param v number  -32768..65535
-- @return string   2 字节
function Frame.packInt16(v)
    local n = tonumber(v)
    if n == nil then
        error("frame.packInt16: 需要数字，收到 " .. type(v) .. " (" .. tostring(v) .. ")", 2)
    end
    n = floor(n + 0.5)                       -- 容忍浮点（ByteSize 等算出来的）
    if n < INT16_MIN or n > INT16_MAX then
        error(string.format("frame.packInt16: %d 超出 int16 范围 [%d, %d]",
            n, INT16_MIN, INT16_MAX), 2)
    end
    n = n % 65536                            -- Lua 的 % 是 floor 取模，-1 -> 65535
    return char(n % 256, floor(n / 256))
end

--- 从串的 pos 处读 2 字节小端，返回**有符号**值（与客户端 readInt16 一致）。
-- 越界返回 nil（调用方自行判定）。
function Frame.unpackInt16(s, pos)
    pos = pos or 1
    local b1, b2 = byte(s, pos, pos + 1)
    if b1 == nil or b2 == nil then
        return nil
    end
    local v = b1 + b2 * 256
    if v >= 32768 then
        v = v - 65536
    end
    return v
end

--- 把 int16 编成串。与 packInt16 同义，命名更贴近"字段"语义。
Frame.int16 = Frame.packInt16

--------------------------------------------------------------------------------
-- 帧编解码
--------------------------------------------------------------------------------

--- 组帧：[cmdID][subID][payload]
-- @param cmdID number
-- @param subID number
-- @param payload string|nil  protobuf 字节串（可为空串，不能为 nil）
-- @return string 裸帧
function Frame.encode(cmdID, subID, payload)
    if payload == nil then payload = "" end
    if type(payload) ~= "string" then
        error("frame.encode: payload 必须是 string，收到 " .. type(payload), 2)
    end
    return Frame.packInt16(cmdID) .. Frame.packInt16(subID) .. payload
end

--- 解帧。返回三个值，便于 socket 热路径直接用。
-- @return cmdID(number, 有符号) | nil
-- @return subID(number, 有符号) | errMsg(string)
-- @return payload(string) | nil
function Frame.decode(raw)
    if type(raw) ~= "string" then
        return nil, "frame.decode: 需要 string，收到 " .. type(raw), nil
    end
    local n = #raw
    if n < Frame.HEADER_SIZE then
        return nil, string.format("frame.decode: 帧过短(%d < %d)", n, Frame.HEADER_SIZE), nil
    end
    local cmdID = Frame.unpackInt16(raw, 1)
    local subID = Frame.unpackInt16(raw, 3)
    local payload = (n > Frame.HEADER_SIZE) and raw:sub(Frame.HEADER_SIZE + 1) or ""
    return cmdID, subID, payload
end

--- 解帧成表。
-- @return frame table {cmdID=,subID=,data=,size=} | nil
-- @return errMsg string|nil
function Frame.decodeFrame(raw)
    local cmdID, subID, payload = Frame.decode(raw)
    if cmdID == nil then
        return nil, subID                    -- 出错时第二个返回值是错误信息
    end
    return {
        cmdID = cmdID,
        subID = subID,
        data  = payload,
        size  = #raw,
    }
end

--- 表 -> 串
-- @param frame table {cmdID=,subID=,data=}
function Frame.encodeFrame(frame)
    if type(frame) ~= "table" then
        error("frame.encodeFrame: 需要 table", 2)
    end
    return Frame.encode(frame.cmdID, frame.subID, frame.data)
end

--- 只取头部（不校验 payload），用于日志/路由前的快速分流。
function Frame.peek(raw)
    if type(raw) ~= "string" or #raw < Frame.HEADER_SIZE then
        return nil, nil
    end
    return Frame.unpackInt16(raw, 1), Frame.unpackInt16(raw, 3)
end

function Frame.isFrame(raw)
    return type(raw) == "string" and #raw >= Frame.HEADER_SIZE
end

--- 组帧（消息对象版）：把「容易写错的长度计算」封在这里。
--
-- ⚠️ 这里**故意不接受 msg:ByteSize()**。logic-dev 实测（测试/logic-smoke-pb.lua）：
--   protoc-gen-lua 的 ByteSize 缓存不会因嵌套子消息修改而失效，
--   会出现 ByteSize()==4 而实际序列化 8 字节的情况。
--   帧长必须取 `#序列化字节`。客户端自己在 GameController.dec:42-48 用的是
--   ByteSize，那是客户端侧且自洽（它 SerializeToString 与 ByteSize 同源），
--   服务端一律以 #bytes 为准。
--
-- @param cmdID number
-- @param subID number
-- @param msg   protobuf 消息对象（有 SerializePartialToString/SerializeToString）
-- @param serialize function|nil  自定义序列化函数，默认用 pbwrap（若可用）
-- @return string 裸帧
function Frame.encodeMsg(cmdID, subID, msg, serialize)
    local bytes
    if serialize then
        bytes = serialize(msg)
    else
        -- 延迟加载，避免 frame.lua 强依赖 protobuf（纯帧测试时不需要）
        local ok, pbwrap = pcall(require, "logic.pbwrap")
        if not ok or not pbwrap then
            ok, pbwrap = pcall(require, "offline.logic.pbwrap")
        end
        if not ok or not pbwrap then
            error("frame.encodeMsg: 找不到 logic.pbwrap，请显式传 serialize 函数", 2)
        end
        bytes = pbwrap.encode(msg)
    end
    if type(bytes) ~= "string" then
        error("frame.encodeMsg: 序列化结果不是 string: " .. type(bytes), 2)
    end
    return Frame.encode(cmdID, subID, bytes)
end

--- 调试用：把裸帧渲染成可读串（不含 protobuf 解码）
function Frame.describe(raw)
    local cmdID, subID, payload = Frame.decode(raw)
    if cmdID == nil then
        return "<invalid frame: " .. tostring(subID) .. ">"
    end
    return string.format("cmd=%d sub=%d payload=%d bytes", cmdID, subID, #payload)
end

--------------------------------------------------------------------------------
-- 自检用例表（测试/proto-frame.lua 直接遍历它）
--
-- 覆盖 task-1 要求的 int16 边界：0 / 1 / 255 / 256 / 32767 / -1
-- 以及两侧等价写法（65535 ≡ -1、32768 ≡ -32768）。
--------------------------------------------------------------------------------
Frame.INT16_CASES = {
    -- { 输入值, 期望的 2 字节（十六进制）, 期望解码回来的有符号值 }
    { 0,     "0000", 0 },
    { 1,     "0100", 1 },
    { 255,   "FF00", 255 },
    { 256,   "0001", 256 },
    { 32767, "FF7F", 32767 },
    { -1,    "FFFF", -1 },
    { 65535, "FFFF", -1 },        -- 同一批 16 位的无符号写法
    { -32768,"0080", -32768 },
    { 32768, "0080", -32768 },    -- 同上
    { 4660,  "3412", 4660 },      -- 0x1234 小端
}

local function toHex(s)
    local out = {}
    for i = 1, #s do
        out[i] = string.format("%02X", byte(s, i))
    end
    return table.concat(out)
end

Frame.toHex = toHex

--- 纯 Lua 自检：不依赖任何外部模块。返回 ok(boolean), 失败详情(table)
function Frame.selfTest()
    local errs = {}
    for _, c in ipairs(Frame.INT16_CASES) do
        local v, hex, want = c[1], c[2], c[3]
        local got = Frame.packInt16(v)
        if toHex(got) ~= hex then
            errs[#errs + 1] = string.format("packInt16(%d) = %s, 期望 %s", v, toHex(got), hex)
        end
        local back = Frame.unpackInt16(got, 1)
        if back ~= want then
            errs[#errs + 1] = string.format("unpackInt16(packInt16(%d)) = %s, 期望 %s",
                v, tostring(back), tostring(want))
        end
    end
    -- 越界必须报错
    for _, bad in ipairs({ 65536, -32769, 1.5e9 }) do
        local okc = pcall(Frame.packInt16, bad)
        if okc then
            errs[#errs + 1] = string.format("packInt16(%s) 应当报错但没有", tostring(bad))
        end
    end
    -- 帧往返
    local payloads = { "", "A", "\0\1\2\3", string.rep("\255", 300), "payload-\0-mixed" }
    for _, p in ipairs(payloads) do
        local raw = Frame.encode(3000, 1001, p)
        local cmd, sub, data = Frame.decode(raw)
        if cmd ~= 3000 or sub ~= 1001 or data ~= p then
            errs[#errs + 1] = string.format("帧往返失败 payload#%d", #p)
        end
        if #raw ~= 4 + #p then
            errs[#errs + 1] = string.format("帧长错误: %d, 期望 %d", #raw, 4 + #p)
        end
    end
    -- 过短帧必须被拒
    for _, bad in ipairs({ "", "A", "AB", "ABC" }) do
        local cmd = Frame.decode(bad)
        if cmd ~= nil then
            errs[#errs + 1] = "过短帧 " .. toHex(bad) .. " 应当被拒"
        end
    end
    return #errs == 0, errs
end

return Frame
