--------------------------------------------------------------------------------
-- logic-smoke-pb.lua —— 单测环境与 protobuf 基础契约自检
--
-- 这个脚本回答一个问题：**「不启动 Cocos 的纯 LuaJIT」到底能不能跑服务端逻辑？**
-- 它逐条验证下面这些前置条件；任何一条挂掉，后面的 M1/M2 测试都无从谈起。
--
--   1. 客户端自带的纯 Lua protobuf（.dec 源码）能被 require
--   2. pb_lua/*.dec 描述符表能被 require
--   3. `pb` C 模块的 9 个原语在纯 Lua 下有等价实现，且语义一致（logic-pbshim.lua）
--   4. 消息类是可调用的 table（不是 function）
--   5. 标量字段可赋值；composite/repeated 字段**不可**赋值（只能懒创建/append）
--   6. SerializePartialToString 可用；SerializeToString 在缺 required 时崩（客户端上游 bug）
--   7. 序列化 -> 解析 往返无损，嵌套消息与 repeated 都正确
--   8. read_tag 返回的是**标签字节串**（这个坑曾导致「解析成功但字段全默认值」）
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

--------------------------------------------------------------------------------
env.section("1. require 客户端模块")
--------------------------------------------------------------------------------
local protobuf = require "protobuf"
env.ok(protobuf ~= nil, "require protobuf")
env.ok(type(protobuf.Message) == "function", "protobuf.Message 是函数")

local LoginMsg  = require "LoginMsg_pb"
local GameMsg   = require "GameMsg_pb"
local ErrDef    = require "ErrCodeDef_pb"
local GlobalDef = require "GlobalMsgDef_pb"
env.ok(LoginMsg ~= nil, "require LoginMsg_pb")
env.ok(GameMsg ~= nil, "require GameMsg_pb")

--------------------------------------------------------------------------------
env.section("2. 消息类是可调用 table（不是 function）")
--------------------------------------------------------------------------------
-- protobuf.dec:869-912 Message() 返回 setmetatable({}, _member)，
-- 靠 _member.__call 实现构造。曾误判为 function，导致反向映射表为空。
env.eq(type(LoginMsg.LoginRet), "table", "LoginRet 是 table")
env.ok(getmetatable(LoginMsg.LoginRet) ~= nil, "LoginRet 有 metatable（__call 构造）")
env.ok(LoginMsg.LoginRet.SerializeToString ~= nil, "LoginRet 有 SerializeToString（经 __index 取到）")
local inst = LoginMsg.LoginRet()
env.eq(type(inst), "table", "调用消息类得到实例")

--------------------------------------------------------------------------------
env.section("3. 枚举/常量真实值（不猜）")
--------------------------------------------------------------------------------
env.eq(GlobalDef.eLoginMsg, 2000, "eLoginMsg = 2000（GlobalMsgDef_pb.dec:82）")
env.eq(GlobalDef.eGameMsg, 3000, "eGameMsg = 3000（GlobalMsgDef_pb.dec:85）")
env.eq(GlobalDef.eThingMsg, 3001, "eThingMsg = 3001（GlobalMsgDef_pb.dec:88）")
env.eq(ErrDef.eErrOK, 1, "eErrOK = 1 **不是 0**（ErrCodeDef_pb.dec:45-47）")
env.eq(LoginMsg.eLoginReq, 1001, "eLoginReq")
env.eq(LoginMsg.eLoginRet, 1002, "eLoginRet")
env.eq(LoginMsg.eGetServerListReq, 1005, "eGetServerListReq")
env.eq(LoginMsg.eGetServerListRet, 1006, "eGetServerListRet")
env.eq(GameMsg.eLoginGameReq, 1003, "eLoginGameReq")
env.eq(GameMsg.eHeartBeat, 2001, "eHeartBeat")

--------------------------------------------------------------------------------
env.section("4. 字段写入规则")
--------------------------------------------------------------------------------
do
    local m = LoginMsg.LoginRet()
    m.errCode = 1
    env.eq(m.errCode, 1, "标量字段可赋值")

    local qi = m.qInfo
    env.ok(qi ~= nil, "composite 字段 getter 懒创建")
    local okA = pcall(function() m.qInfo = LoginMsg.QueueInfo() end)
    env.eq(okA, false, "composite 字段不可整体赋值（protobuf.dec:367-370）")

    local cr = GameMsg.CreateRoleReq()
    local okB = pcall(function() cr.partIds = { 1 } end)
    env.eq(okB, false, "repeated 字段不可整体赋值（protobuf.dec:349-352）")
    cr.partIds:append(7)
    env.eq(#cr.partIds, 1, "repeated 字段用 append")
    env.eq(cr.partIds[1], 7, "append 的值可读回")

    -- 未赋值的标量读出来是 default_value，而不是 nil
    env.eq(LoginMsg.LoginRet().errDescription, "", "未赋值的 string 字段读出 default ''")
end

--------------------------------------------------------------------------------
env.section("5. SerializeToString 的 required 陷阱")
--------------------------------------------------------------------------------
-- protobuf.dec:748-752 FindInitializationErrors 里写的是 errors.append(...)，
-- 而 errors = {} 是普通表 => 缺 required 字段时 SerializeToString 必崩。
do
    local bad = LoginMsg.LoginRet()          -- 一个 required 都没填
    local ok1 = pcall(function() return bad:SerializeToString() end)
    env.eq(ok1, false, "缺 required 时 SerializeToString 抛错")
    local ok2, bytes = pcall(function() return bad:SerializePartialToString() end)
    env.eq(ok2, true, "SerializePartialToString 不受影响（服务端必须用它）")
    env.eq(bytes, "", "全默认值的消息序列化为空串")
end

--------------------------------------------------------------------------------
env.section("6. 往返：标量 / 嵌套 / repeated")
--------------------------------------------------------------------------------
do
    local m = LoginMsg.LoginRet()
    m.errCode = ErrDef.eErrOK
    m.errDescription = ""
    local qi = m.qInfo
    qi.userId = 10001
    qi.userToken = "offline-token"
    qi.pos = 0
    qi.serverId = 1
    qi.startTime = 0
    local bytes = m:SerializePartialToString()
    env.ok(#bytes > 0, "序列化非空")

    local m2 = LoginMsg.LoginRet()
    m2:ParseFromString(bytes)
    env.eq(m2.errCode, ErrDef.eErrOK, "往返 errCode")
    env.eq(m2.qInfo.userId, 10001, "往返嵌套 qInfo.userId")
    env.eq(m2.qInfo.userToken, "offline-token", "往返嵌套 qInfo.userToken")

    -- repeated 往返 + 不同长度
    local cr = GameMsg.CreateRoleReq()
    cr.name = "勇者"
    for i = 1, 5 do cr.partIds:append(i * 100) end
    local b2 = cr:SerializePartialToString()
    local cr2 = GameMsg.CreateRoleReq()
    cr2:ParseFromString(b2)
    env.eq(cr2.name, "勇者", "往返字符串（含中文）")
    env.eq(#cr2.partIds, 5, "repeated 往返长度")
    env.eq(cr2.partIds[5], 500, "repeated 往返末元素")

    -- 空 repeated
    local cr3 = GameMsg.CreateRoleReq()
    cr3.name = "x"
    local b3 = cr3:SerializePartialToString()
    local cr4 = GameMsg.CreateRoleReq()
    cr4:ParseFromString(b3)
    env.eq(#cr4.partIds, 0, "空 repeated 往返为 0 项")
end

--------------------------------------------------------------------------------
env.section("7. 负数与 int64（pb shim 原语）")
--------------------------------------------------------------------------------
local pb = require "pb"
local function enc(f, v)
    local out = {}
    f(function(chunk) out[#out + 1] = chunk end, v)
    return table.concat(out)
end
env.eq(enc(pb.varint_encoder, 0), "\0", "varint 0")
env.eq(enc(pb.varint_encoder, 127), "\127", "varint 127")
env.eq(enc(pb.varint_encoder, 128), "\128\1", "varint 128")
env.eq(enc(pb.varint_encoder, 300), "\172\2", "varint 300")
env.eq(#enc(pb.signed_varint_encoder, -1), 10, "signed varint -1 为 10 字节（符号扩展到 64 位）")

local v, p = pb.varint_decoder("\172\2", 0)
env.eq(v, 300, "varint_decoder 300")
env.eq(p, 2, "varint_decoder 新 pos（0-based）")
local sv = pb.signed_varint_decoder(enc(pb.signed_varint_encoder, -1), 0)
env.eq(sv, -1, "signed varint 往返 -1（lo/hi 精确还原，不能直接减 2^64）")
local sv2 = pb.signed_varint_decoder(enc(pb.signed_varint_encoder, -123456789), 0)
env.eq(sv2, -123456789, "signed varint 往返 -123456789")
local sv3 = pb.signed_varint_decoder(enc(pb.signed_varint_encoder, 2147483647), 0)
env.eq(sv3, 2147483647, "signed varint 往返 int32 max")

env.eq(pb.zig_zag_encode32(0), 0, "zigzag 0")
env.eq(pb.zig_zag_encode32(-1), 1, "zigzag -1")
env.eq(pb.zig_zag_decode32(1), -1, "unzigzag 1")

--------------------------------------------------------------------------------
env.section("8. read_tag 必须返回标签字节串（曾踩的坑）")
--------------------------------------------------------------------------------
-- protobuf.dec:307-308 用 encoder.TagBytes(...) 作 _decoders_by_tag 的键，
-- protobuf.dec:675-676 用 ReadTag 的返回值去查这张表。
-- 若 read_tag 返回数字，所有字段都会落到 SkipField：
-- 表现为「ParseFromString 不报错，但字段全是默认值」。
do
    local tag, newpos = pb.read_tag("\8\1", 0)
    env.eq(type(tag), "string", "read_tag 返回字符串（不是数字）")
    env.eq(tag, "\8", "read_tag 返回编码后的标签字节")
    env.eq(newpos, 1, "read_tag 前进 1 字节")

    -- 两字节标签（field number >= 16）
    local tag2, np2 = pb.read_tag("\176\1", 0)
    env.eq(#tag2, 2, "两字节标签原样返回")
    env.eq(np2, 2, "两字节标签前进 2 字节")

    -- 端到端证明：字段号 >= 16 的字段也能正确解析
    local m = LoginMsg.LoginRet()
    local qi = m.qInfo                     -- qInfo 是 field 3；再用 serverId=field5
    qi.serverId = 12345
    m.version = "v9"                       -- LoginRet.version 是 field 7（1 字节标签）
    local b = m:SerializePartialToString()
    local m2 = LoginMsg.LoginRet()
    m2:ParseFromString(b)
    env.eq(m2.qInfo.serverId, 12345, "多字节标签字段往返正确")
    env.eq(m2.version, "v9", "字符串字段往返正确")
end

--------------------------------------------------------------------------------
env.section("9. ByteSize 缓存不可信（协议层请注意）")
--------------------------------------------------------------------------------
-- 复现条件：**先读过一次 ByteSize（把缓存标为 clean），再修改嵌套子消息**，
-- 父消息的字节数缓存不会失效（_cached_byte_size_dirty 的传播依赖 listener 链，
-- 对新挂上的子消息不生效）。
-- 影响：GameController.dec:42-48 用 `request:ByteSize()` 作为 frame 长度，
--       服务端侧**绝不能**照抄；帧长一律取 `#serialize 的结果`。
do
    local m = LoginMsg.LoginRet()
    m.errCode = 1
    local _ = m:ByteSize()          -- 关键：先让缓存 clean

    m.errDescription = ""
    local _2 = m:ByteSize()         -- 再次 clean

    local qi = m.qInfo
    qi.userId = 42                  -- 改嵌套子消息

    local bytes = m:SerializePartialToString()
    env.eq(#bytes, 8, "实际序列化字节数 = 8")
    env.eq(m:ByteSize(), 4, "ByteSize() 仍返回陈旧的 4（缓存未失效）")
    env.ok(m:ByteSize() ~= #bytes,
        "ByteSize() 与实际长度不一致 → 协议层必须用 #bytes 而非 ByteSize()")
end

os.exit(env.finish("单测环境 + protobuf 基础契约"))
