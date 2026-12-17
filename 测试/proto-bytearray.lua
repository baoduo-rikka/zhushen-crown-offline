--------------------------------------------------------------------------------
-- 测试/proto-bytearray.lua —— ByteArray 兼容对象 + 适配层的语义回归
--
-- 本测试把 **汇编实证的语义** 逐条钉死：
--   * 内存布局 size(0x30) / pos(0x34)
--   * increaseSize：size >= n 时**只** pos=0，size 不缩小   ← 原实现的致命陷阱
--   * readInt16 越界返回 **0**（不是 nil、不抛错）
--   * readData  越界返回 **nil**
--   * readInt16 有符号（SXTH）
--   * 响应对象的 getLength() 必须**恰好等于帧长**（BaseState 用它当 arrLen）
--   * 「先大帧后小帧」时按 getLength 读会带出陈旧尾巴（反证原实现为何错）
--   * Lua 可见方法只有 22 个；getBuffer/readByte/create 在真机不存在（反证）
--------------------------------------------------------------------------------

local env = dofile((os.getenv("ZS_TESTS") or ".") .. "/proto-env.lua")
local eq, ok = env.eq, env.ok

local ba   = env.req("protocol.bytearray")
local Fake = env.FakeNativeByteArray

local function hex(s)
    local t = {}
    for i = 1, #s do t[i] = string.format("%02X", s:byte(i)) end
    return table.concat(t)
end

--------------------------------------------------------------------------------
env.section("1. 纯 Lua 对象：布局与访问器（size / pos 分离）")
do
    local o = ba.fromString("ABCDEFGH")
    eq(o:getLength(), 8, "getLength = size")
    eq(o:getPos(), 0, "新建对象 pos = 0")
    o:setPos(3)
    eq(o:getPos(), 3, "setPos 生效")
    eq(o:getLength(), 8, "setPos 不影响 size")
    o:setPos(99)                       -- native setPos 不校验、不截断
    eq(o:getPos(), 99, "setPos 不校验（与 asm sub_792DEC 一致）")
    eq(o:leftLength(), 8 - 99, "leftLength 可为负（仅扩展方法）")

    -- M.new 兼容点号/冒号两种写法（native 是 ByteArray:new(n)）
    eq(ba.new(7):getLength(), 7, "ba.new(7) 点号调用")
    eq(ba:new(7):getLength(), 7, "ba:new(7) 冒号调用")
    eq(ba.newFrame():getLength(), 0, "newFrame() 空对象")
end

env.section("2. readInt16：有符号 + 越界返回 0（asm readShort/SXTH）")
do
    local o = ba.fromString("\1\2\255\255\0\128")
    eq(o:readInt16(), 0x0201, "小端 0x0201")
    eq(o:readInt16(), -1, "FFFF -> 有符号 -1")
    eq(o:readInt16(), -32768, "0080 -> 有符号 -32768")
    eq(o:getPos(), 6, "pos 推进到末尾")
    eq(o:readInt16(), 0, "越界返回 0（不抛错、不是 nil）")
    eq(o:getPos(), 6, "越界时 pos 不变")
    eq(o:readUInt16(), 0, "readUInt16 越界也返回 0")
end

env.section("3. readData：越界返回 nil，成功返回精确长度")
do
    local o = ba.fromString("0123456789")
    eq(o:readData(4), "0123", "readData(4)")
    eq(o:getPos(), 4, "readData 推进 pos")
    eq(o:readData(6), "456789", "readData(6) 到末尾")
    eq(o:readData(1), nil, "越界返回 nil（对齐 native 返回 NULL -> tolua nil）")
    eq(o:getPos(), 10, "越界时 pos 不变")
    o:setPos(0)
    eq(o:readData(0), "", "readData(0) 返回空串")
    eq(o:readData(-1), "", "readData 负数按 0 处理")
end

env.section("4. increaseSize：size >= n 时只复位 pos，size 不缩小（asm 854684）")
do
    local o = ba.new(0)
    o:increaseSize(100)
    eq(o:getLength(), 100, "扩容到 100")
    o:setPos(50)
    o:increaseSize(8)                  -- 100 >= 8 -> 只 pos=0
    eq(o:getLength(), 100, "size 不缩小（关键！）")
    eq(o:getPos(), 0, "pos 被复位")
    o:increaseSize(200)                -- 100 < 200 -> 重新分配
    eq(o:getLength(), 200, "真正扩容到 200")
    eq(o:getPos(), 0, "pos 复位")
end

env.section("5. readInt8/UInt8/Int32 边界与符号")
do
    local o = ba.fromString("\255\128\127" .. "\1\0\0\128" .. "\255\255\255\255")
    eq(o:readInt8(), -1, "readInt8(FF) = -1")
    eq(o:readInt8(), -128, "readInt8(80) = -128")
    eq(o:readInt8(), 127, "readInt8(7F) = 127")
    eq(o:readInt32(), -2147483647, "readInt32(01000080) = -2147483647")
    eq(o:readInt32(), -1, "readInt32(FFFFFFFF) = -1")
    eq(o:readInt32(), 0, "越界返回 0")
end

--------------------------------------------------------------------------------
env.section("6. M.read：string / 纯 Lua 对象 / native 对象")
do
    eq(ba.read("hello"), "hello", "string 直接返回")

    -- 模拟客户端 sendMessage 之后的状态：size = 帧长、pos = 帧长（已写完）
    local function luaWritten(s)
        local o = ba.new(#s)
        o:writeData(s, #s)
        return o
    end
    local function fakeWritten(s)
        local o = Fake.new(#s)
        o:writeData(s, #s)
        return o
    end

    local wave = "\184\11\233\3PAY"        -- cmd=3000 sub=1001, 7 字节
    local lo = luaWritten(wave)
    eq(lo:getPos(), #wave, "写入后 pos = 帧长")
    eq(ba.length(lo), #wave, "length(纯 Lua) 用 getPos")
    eq(ba.read(lo), wave, "纯 Lua 对象：以 getPos 为长度、从头读")
    eq(lo:getPos(), #wave, "M.read 还原了 pos")

    local no = fakeWritten(wave)
    eq(no:getPos(), #wave, "native 写入后 pos = 帧长")
    eq(ba.length(no), #wave, "length(native) 用 getPos")
    eq(ba.read(no), wave, "native 对象：以 getPos 为长度、从头读")
    eq(no:getPos(), #wave, "M.read 还原了 native 的 pos")

    -- 帧长不足 4 字节一律拒绝（协议最小帧）
    local short = Fake.new(2); short:writeData("AB", 2)
    eq(ba.read(short), nil, "2 字节帧被拒")
    eq(ba.read(luaWritten("AB")), nil, "纯 Lua 2 字节帧被拒")

    -- pos = 0（已被复位）也要明确报错，而不是静默返回空串
    local rewound = Fake.fromBytes(wave)
    eq(rewound:getPos(), 0, "fromBytes 后 pos = 0")
    eq(ba.read(rewound), nil, "pos=0 的对象无法定长，明确失败")

    eq(ba.length("abcd"), 4, "length(string)")
    eq(ba.length(123), nil, "非 ByteArray 返回 nil")
    eq(ba.read(nil), nil, "nil 输入返回 nil")
    eq(ba.read(123), nil, "数字输入返回 nil")
end

--------------------------------------------------------------------------------
env.section("7. 【关键陷阱】先大帧后小帧：getPos 才是帧长，getLength 会带出陈旧尾巴")
do
    -- 完全复刻客户端的用法：GameController:sendMessage 用 ByteArray:getInstance() 单例
    local inst = Fake.getInstance()
    local bigPayload = string.rep("A", 996)          -- 大帧 1000 字节
    inst:increaseSize(4 + #bigPayload)
    inst:writeInt16(3000); inst:writeInt16(1001); inst:writeData(bigPayload, #bigPayload)
    eq(inst:getPos(), 1000, "大帧写完后 pos = 1000")

    -- 紧接着发一个小帧（客户端每次都 getInstance + increaseSize）
    local smallPayload = "XXXX"
    inst:increaseSize(4 + #smallPayload)             -- 1000 >= 8 -> size 不缩小
    inst:writeInt16(2000); inst:writeInt16(2); inst:writeData(smallPayload, #smallPayload)

    eq(inst:getLength(), 1000, "getLength 仍是 1000（size 不缩小）")
    eq(inst:getPos(), 8, "getPos = 8，这才是真实帧长")

    local raw = ba.read(inst)
    eq(#raw, 8, "M.read 必须只读 8 字节")
    eq(hex(raw), "D007" .. "0200" .. "58585858", "小帧内容正确")
    eq(raw:byte(1) + raw:byte(2) * 256, 2000, "cmdID = 2000 解析正确")

    -- 反证：任何按 getLength() 读的实现在这里都会读到 1000 字节（992 字节陈旧数据）
    inst:setPos(0)
    local stale = inst:readData(inst:getLength())
    eq(#stale, 1000, "按 getLength 读会得到 1000 字节")
    ok(stale ~= raw, "按 getLength 读 != 真实帧（这正是原 BA.read 的 bug）")
    eq(stale:sub(9, 12), "AAAA", "多出来的部分确实是上一帧的陈旧数据")
end

--------------------------------------------------------------------------------
env.section("8. M.create：响应对象的 size 必须恰好等于帧长")
do
    local frame = "\184\11\233\3" .. "PAYLOAD"     -- cmd=3000 sub=1001
    local obj = ba.create(frame)
    eq(obj:getLength(), #frame, "getLength == #frame（BaseState 用它当 arrLen）")
    eq(obj:getPos(), 0, "新建响应对象 pos = 0（客户端马上就 readInt16）")
    eq(obj:readInt16(), 3000, "客户端读出的 cmdID")
    eq(obj:readInt16(), 1001, "客户端读出的 subID")
    local arrLen = obj:getLength()
    eq(obj:readData(arrLen - 4), "PAYLOAD", "客户端 readData(arrLen-4)")

    -- 每次都是**独立实例**（Controller 可能连续取值，不能互相覆盖）
    local a = ba.create(frame)
    local b = ba.create("\184\11\234\3DIFFERENT")
    eq(a:readInt16(), 3000, "第一个对象未被第二个覆盖（cmdID）")
    eq(a:readInt16(), 1001, "第一个对象未被第二个覆盖（subID）")
    eq(a:readData(7), "PAYLOAD", "第一个对象的 payload 完好")
    eq(b:readInt16(), 3000, "第二个对象独立")
    eq(b:readInt16(), 1002, "第二个对象 subID 不同")
    eq(b:readData(9), "DIFFERENT", "第二个对象 payload")

    eq(ba.create("ABC"), nil, "过短帧被拒")
    eq(ba.create(nil), nil, "nil 被拒")
    ok(ba.isByteArray(obj), "create 的返回值是 ByteArray 兼容对象")
    ok(ba.isByteArray(Fake.fromBytes("ABCD")), "fake native 也被认作 ByteArray")
    ok(not ba.isByteArray("ABCD"), "string 不是 ByteArray")
    ok(not ba.isByteArray(nil), "nil 不是 ByteArray")
end

--------------------------------------------------------------------------------
env.section("9. native 适配路径：探针 + 开关 + 独立对象")
do
    -- 9a. 未装 native 时探针应失败
    env.uninstallFakeNative()
    local okNo, infoNo = ba.probeNative()
    eq(okNo, false, "无全局 ByteArray 时探针失败")
    ok(type(infoNo) == "string", "探针给出原因")

    -- 9b. 装上 fake native 后探针通过，并回报真实行为
    env.installFakeNative()
    local okYes, info = ba.probeNative()
    eq(okYes, true, "装了 native 后探针通过")
    ok(type(info) == "table", "探针返回信息表")
    eq(info.write_pos, 11, "native 探针：getPos == 写入长度")
    eq(info.readData_rest, "PAYLOAD", "native 探针：readData 正确")
    eq(info.getBuffer_visible, false, "native 无 getBuffer（汇编实证）")
    eq(info.readByte_visible, false, "native 无 readByte（汇编实证）")
    eq(info.create_visible, false, "native 无 create（汇编实证）")

    -- 9c. 默认走纯 Lua；打开开关后走 native，但语义不变
    ba.setPreferNative(false)
    local luaObj = ba.create("\184\11\233\3PAYLOAD")
    eq(luaObj:isLuaByteArray(), true, "默认返回纯 Lua 对象")

    ba.setPreferNative(true)
    local natObj = ba.create("\184\11\233\3PAYLOAD")
    eq(type(natObj.isLuaByteArray), "nil", "开关打开后返回 native 对象（不是纯 Lua 对象）")
    eq(natObj:getLength(), 11, "native 响应对象 size 恰好 = 帧长")
    eq(natObj:getPos(), 0, "native 响应对象 pos = 0")
    eq(natObj:readInt16(), 3000, "native 对象 readInt16")
    eq(natObj:readInt16(), 1001, "native 对象 readInt16 #2")
    eq(natObj:readData(7), "PAYLOAD", "native 对象 readData")

    -- 9d. native 存在但**接口不符合预期**时必须自动退回纯 Lua（不能卡死）
    ba.setPreferNative(true)
    local savedNew = Fake.new
    Fake.new = function() error("模拟 native new 在真机上不可用") end
    -- 强制重探
    ba.__resetProbeForTest()
    local o2 = ba.create("\184\11\233\3PAYLOAD")
    ok(o2 ~= nil, "native 不可用时仍能造出对象")
    eq(o2:readInt16(), 3000, "退回纯 Lua 后功能正常")
    Fake.new = savedNew
    ba.__resetProbeForTest()

    -- 9e. 复位到默认（纯 Lua）
    ba.setPreferNative(false)
    env.uninstallFakeNative()
end

--------------------------------------------------------------------------------
env.section("10. 反证：原实现的三个 API 在真机上不存在")
do
    env.installFakeNative()
    local o = Fake.fromBytes("ABCD")
    -- fake native 故意**只**暴露 lua_register_ByteArray 里那 22 个名字，
    -- 所以下面三个调用必须像真机一样失败。
    ok(type(o.getBuffer) ~= "function" or pcall(function() return o:getBuffer() end) == false,
       "getBuffer 不是可用方法（原 BA.read 第一路径必然失败）")
    ok(type(o.readByte) ~= "function", "readByte 不存在（原 BA.read 兜底路径必然失败）")
    ok(type(Fake.create) ~= "function", "ByteArray:create 不存在（原 BA.create 首选路径必然失败）")
    env.uninstallFakeNative()
end

io.write("\n")
os.exit(env.finish("proto-bytearray: ByteArray 语义与适配"))
