--------------------------------------------------------------------------------
-- 测试/proto-frame.lua —— 帧编解码 + int16 边界的纯 Lua 回归
--
-- 验收点（task-1）：
--   * int16 边界 0/1/255/256/32767/-1 编解码正确
--   * round-trip 无损（含 \0、0xFF 等二进制 payload）
--   * 帧布局确认为 [cmdID:int16 LE][subID:int16 LE][payload]，**无长度前缀**
--------------------------------------------------------------------------------

local env = dofile((os.getenv("ZS_TESTS") or ".") .. "/proto-env.lua")
local eq, ok = env.eq, env.ok

local Frame = env.req("protocol.frame")

env.section("1. 模块自检（Frame.selfTest）")
do
    local good, errs = Frame.selfTest()
    ok(good, "Frame.selfTest 应全部通过；失败项: " .. table.concat(errs or {}, " | "))
    if not good then
        for _, e in ipairs(errs) do io.write("    - ", e, "\n") end
    end
end

env.section("2. int16 边界（task-1 指定：0/1/255/256/32767/-1）")
do
    local cases = {
        { 0,     "0000", 0     },
        { 1,     "0100", 1     },
        { 255,   "FF00", 255   },
        { 256,   "0001", 256   },
        { 32767, "FF7F", 32767 },
        { -1,    "FFFF", -1    },
    }
    for _, c in ipairs(cases) do
        local v, hex, want = c[1], c[2], c[3]
        local packed = Frame.packInt16(v)
        eq(#packed, 2, string.format("packInt16(%d) 应是 2 字节", v))
        eq(Frame.toHex(packed), hex, string.format("packInt16(%d) 字节", v))
        eq(Frame.unpackInt16(packed, 1), want, string.format("unpackInt16(%d)", v))
    end
end

env.section("3. 无符号/有符号等价写法（同一批 16 位）")
do
    eq(Frame.packInt16(-1), Frame.packInt16(65535), "-1 与 65535 编码应相同")
    eq(Frame.packInt16(-32768), Frame.packInt16(32768), "-32768 与 32768 编码应相同")
    eq(Frame.unpackInt16("\255\255", 1), -1, "FFFF 解码为有符号 -1（与客户端 readInt16 一致）")
end

env.section("4. 越界必须报错，不静默截断")
do
    for _, bad in ipairs({ 65536, -32769, 100000 }) do
        ok(not pcall(Frame.packInt16, bad), "packInt16(" .. bad .. ") 应当报错")
    end
    ok(not pcall(Frame.packInt16, "abc"), "packInt16(\"abc\") 应当报错")
    ok(not pcall(Frame.packInt16, nil), "packInt16(nil) 应当报错")
end

env.section("5. 帧布局 = [cmdID LE][subID LE][payload]，无长度前缀")
do
    local raw = Frame.encode(3000, 1001, "AB")
    -- 3000 = 0x0BB8 -> B8 0B ; 1001 = 0x03E9 -> E9 03
    eq(Frame.toHex(raw), "B80BE903" .. "4142", "帧字节序列")
    eq(#raw, 4 + 2, "帧长 = 4 + payload")

    -- 反证：如果存在 2 字节长度前缀，第 1~2 字节会是 0600；实际不是
    ok(Frame.toHex(raw):sub(1, 4) ~= "0600", "第 1~2 字节是 cmdID，不是长度前缀（无长度头）")

    -- 反过来：一个「带长度前缀」的串会被当成 cmdID=6 subID=payload前2字节，属于调用方误用
    local withLenPrefix = "\6\0" .. raw
    local c2, s2 = Frame.peek(withLenPrefix)
    eq(c2, 6, "带长度前缀的串会被多读 4 字节（说明本层确实不吃长度头）")
    eq(s2, 3000 % 65536 >= 32768 and 3000 - 65536 or 3000, "…subID 位置错位")
end

env.section("6. round-trip 无损（含二进制 payload）")
do
    local payloads = {
        "",
        "A",
        "\0",
        "\0\0\0\0",
        string.rep("\255", 7),
        string.rep("X", 1000),
        "pre\0mid\255tail",
        -- 一段真实 protobuf 字节（变长 varint + 长度分隔字段 + 带 0xFF 的串）
        "\8\150\1\18\5hello\26\3\255\254\253",
    }
    for i, p in ipairs(payloads) do
        local raw = Frame.encode(3001, 1005, p)
        local cmd, sub, data = Frame.decode(raw)
        eq(cmd, 3001, "round-trip cmdID #" .. i)
        eq(sub, 1005, "round-trip subID #" .. i)
        eq(data, p, "round-trip payload #" .. i)
        eq(#raw, 4 + #p, "round-trip 长度 #" .. i)

        -- 表形式
        local f = Frame.decodeFrame(raw)
        eq(f.cmdID, 3001, "decodeFrame.cmdID #" .. i)
        eq(f.subID, 1005, "decodeFrame.subID #" .. i)
        eq(f.data, p, "decodeFrame.data #" .. i)
        eq(Frame.encodeFrame(f), raw, "encodeFrame/decodeFrame 往返 #" .. i)
    end
end

env.section("7. 负数 cmdID/subID 往返（有符号语义自洽）")
do
    local raw = Frame.encode(-1, -2, "z")
    local cmd, sub, data = Frame.decode(raw)
    eq(cmd, -1, "cmdID 负数往返")
    eq(sub, -2, "subID 负数往返")
    eq(data, "z", "payload")
    -- cmdID=-1 -> FFFF ; subID=-2 -> FEFF
    eq(Frame.toHex(raw:sub(1, 4)), "FFFFFEFF", "负数 cmdID/subID 编码")
end

env.section("8. 过短帧必须被拒（不崩、不误读）")
do
    for _, bad in ipairs({ "", "A", "AB", "ABC" }) do
        local cmd, err = Frame.decode(bad)
        eq(cmd, nil, "过短帧应返回 nil: #" .. #bad)
        ok(type(err) == "string" and #err > 0, "过短帧应给出错误信息")
    end
    eq(Frame.decode(123), nil, "非 string 输入应被拒")
    ok(not Frame.isFrame("ABC"), "isFrame 对 3 字节返回 false")
    ok(Frame.isFrame("ABCD"), "isFrame 对 4 字节返回 true")
end

env.section("9. 空 payload 帧（长度恰好 4）")
do
    local raw = Frame.encode(3002, 1, "")
    eq(#raw, 4, "空 payload 帧长 4")
    local cmd, sub, data = Frame.decode(raw)
    eq(cmd, 3002, "空 payload cmdID")
    eq(sub, 1, "空 payload subID")
    eq(data, "", "空 payload 解出空串（不是 nil）")
    eq(Frame.encode(3002, 1, nil), raw, "payload=nil 等同空串")
end

env.section("10. 与客户端 BaseState 的消费方式一致")
do
    -- BaseState.dec:7-12 用 readInt16/readInt16/getLength/readData 消费，
    -- 这里用 bytearray 的纯 Lua 对象走一遍，确认帧字节串能被正确切分。
    local ba = env.req("protocol.bytearray")
    local payload = "\8\1\18\3abc"
    local raw = Frame.encode(3000, 1001, payload)
    local obj = ba.create(raw)

    eq(obj:readInt16(), 3000, "BaseState 风格 readInt16 -> cmdID")
    eq(obj:readInt16(), 1001, "BaseState 风格 readInt16 -> subID")
    local arrLen = obj:getLength()
    eq(arrLen, #raw, "getLength 恰为帧长（响应对象 size 必须等于帧长）")
    eq(obj:readData(arrLen - 4), payload, "readData(arrLen-4) -> payload")
end

io.write("\n")
os.exit(env.finish("proto-frame: 帧编解码与 int16 边界"))
