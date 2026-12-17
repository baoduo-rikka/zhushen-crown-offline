--------------------------------------------------------------------------------
-- 测试/proto-pb-roundtrip.lua —— 用客户端自己的 pb 模块做编解码往返
--
-- 验收点（task-1）：
--   「用客户端 pb 模块 SerializeToString() 产出的字节喂给 handleFrame，
--     返回帧能被同一模块 ParseFromString() 正确解析」
--   在纯 LuaJIT（不启动 Cocos）下完成，pb C 模块由 测试/logic-pbshim.lua 顶替。
--
-- 附带钉死三条硬规则（logic-dev 实测 + 本测试独立复核）：
--   * 必须用 SerializePartialToString（SerializeToString 在 required 未赋值时崩）
--   * 帧长必须取 #序列化字节，不能用 msg:ByteSize()
--   * 发送/接收对象是 ByteArray 兼容对象（getLength 恰为帧长）
--------------------------------------------------------------------------------

local env = dofile((os.getenv("ZS_TESTS") or ".") .. "/proto-env.lua")
local eq, ok = env.eq, env.ok

local pb    = env.req("protocol.pb")
local Frame = env.req("protocol.frame")
local BArr  = env.req("protocol.bytearray")

--------------------------------------------------------------------------------
env.section("1. pb.verify：cmdID 映射表 vs 客户端真实常量")
do
    local good, report = pb.verify()
    ok(good, "pb.verify 应通过；cmdErrors=" ..
        table.concat(report.cmdErrors or {}, "; ") ..
        " missing=" .. table.concat(report.missingModules or {}, ","))
    eq(report.checked, 30, "证据表覆盖 30 个 cmdID 枚举")
    eq(#report.cmdErrors, 0, "无 cmdID 不匹配（客户端未改协议）")
    eq(#report.missingModules, 0, "30 个 pb 模块全部可 require")

    -- cmdID 一律从客户端常量现取
    eq(pb.cmdId("eLoginMsg"), 2000, "eLoginMsg")
    eq(pb.cmdId("eGameMsg"), 3000, "eGameMsg")
    eq(pb.cmdId("eThingMsg"), 3001, "eThingMsg")
    eq(pb.cmdId("eMapMsg"), 3003, "eMapMsg")
    eq(pb.moduleForCmd(2000), "LoginMsg_pb", "moduleForCmd(2000)")
    eq(pb.moduleForCmd(3009), "CastlelMsg_pb", "moduleForCmd(3009) —— 客户端模块名少个 e")
    eq(pb.moduleForCmd(3016), "BeautyContestMsg_pb", "moduleForCmd(3016) —— 名字不一致")
    eq(pb.moduleForCmd(3019), "GodBoodMsg_pb", "moduleForCmd(3019) —— 客户端拼写 GodBood")
    eq(pb.moduleForCmd(7003), "Region_pb", "moduleForCmd(7003) —— 无 Msg 后缀")
end

--------------------------------------------------------------------------------
env.section("2. (cmdID, subID) -> 消息类 的反向映射")
do
    local LoginMsg_pb = pb.load("LoginMsg_pb")
    local GameMsg_pb  = pb.load("GameMsg_pb")

    eq(pb.classNameFor(2000, LoginMsg_pb.eLoginReq), "LoginReq", "2000/eLoginReq -> LoginReq")
    eq(pb.classNameFor(2000, LoginMsg_pb.eLoginRet), "LoginRet", "2000/eLoginRet -> LoginRet")
    eq(pb.classNameFor(2000, LoginMsg_pb.eGetServerListReq), "GetServerListReq",
       "2000/eGetServerListReq -> GetServerListReq")
    eq(pb.classNameFor(3000, GameMsg_pb.eLoginGameReq), "LoginGameReq",
       "3000/eLoginGameReq -> LoginGameReq")
    eq(pb.classNameFor(3000, GameMsg_pb.eCreateRoleReq), "CreateRoleReq",
       "3000/eCreateRoleReq -> CreateRoleReq")

    local cls, mod, clsName = pb.classFor(2000, LoginMsg_pb.eLoginReq)
    eq(mod, "LoginMsg_pb", "classFor 返回模块名")
    eq(clsName, "LoginReq", "classFor 返回类名")
    ok(pb.isMessageClass(cls), "LoginReq 是消息类（可调用 table，不是 function）")
    eq(type(cls), "table", "消息类是可调用 table（protobuf.dec:869-912）")

    eq(pb.classNameFor(9999, 1), nil, "未知 cmdID 返回 nil")
    ok(nil ~= pb.describe(2000, LoginMsg_pb.eLoginReq), "describe 有输出")
    eq(pb.describe(2000, LoginMsg_pb.eLoginReq),
       string.format("LoginMsg_pb.LoginReq(2000/%d)", LoginMsg_pb.eLoginReq),
       "describe 文本")
end

--------------------------------------------------------------------------------
env.section("2b. classmap（权威映射）与命名约定兜底的对比")
do
    local ThingMsg_pb = pb.load("ThingMsg_pb")
    local BarberMsg_pb = pb.load("BarberMsg_pb")
    local MapMsg_pb = pb.load("MapMsg_pb")

    local total, byNum, warnings, broken = pb.classmapStats()
    ok(total >= 277, "classmap 索引条数 " .. total)
    eq(byNum, total, "全部索引条目都解析出了数字（常量确实存在）")
    eq(#(warnings or {}), 0, "解析期无告警: " .. table.concat(warnings or {}, " | "))

    -- 【客户端 bug 实证】生成器校验出 5 个发包点引用了**不存在的常量与类**：
    --   GameController.dec:376  eLearnSkillCS    -> 常量应为 eLearnSkillSC，类应为 LearnSkillSC
    --   GameController.dec:384  eUpgradeSkillCS  -> eUpgradeSkillSC / UpgradeSkillSC
    --   GameController.dec:805  eSubmitTaskCS    -> eSubmitTaskSC / SubmitTaskSC
    --   GameController.dec:1339 eGetBasicInfoCS  -> eGetBasicInfoSC / GetBasicInfoSC
    --   GameController.dec:408  eSetLeagueCSC    -> 常量与类都没有任何候选
    -- 后果：`local request = ThingMsg_pb.LearnSkillCS()` 是 attempt to call nil，
    -- 即便侥幸通过，`sendMessage(_, nil, _)` 会在 ByteArray:writeInt16(nil) 处 tolua_error。
    -- => 这 5 个功能在客户端根本发不出去，离线服务端不必为它们写 handler。
    eq(#broken, 5, "恰好 5 个客户端发包点是坏的")
    local btext = {}
    for _, b in ipairs(broken) do
        btext[#btext + 1] = b.sub .. "(" .. b.src .. "): " .. tostring(b.why)
    end
    local bt = table.concat(btext, " | ")
    for _, name in ipairs({ "eLearnSkillCS", "eUpgradeSkillCS", "eSubmitTaskCS",
                            "eGetBasicInfoCS", "eSetLeagueCSC" }) do
        ok(bt:find(name, 1, true) ~= nil, "BROKEN 段包含 " .. name)
    end
    ok(bt:find("eLearnSkillSC", 1, true) ~= nil, "BROKEN 段给出疑似正确常量名")
    ok(bt:find("LearnSkillSC", 1, true) ~= nil, "BROKEN 段给出疑似正确类名")

    -- 这 5 个不可用映射**不得**进入索引（否则会静默错配）
    local ThingMsg_pb0 = pb.load("ThingMsg_pb")
    eq(pb.classNameFor(pb.cmdId("eThingMsg"), ThingMsg_pb0.eRestCSC), "UserRestCSC",
       "正常映射仍可用（对照）")

    local function pair(cmdEnum, modName, subConst)
        return pb.classNameFor(pb.cmdId(cmdEnum), pb.load(modName)[subConst])
    end

    -- 这些是「命名约定会猜错」的实证反例，必须以 classmap 为准
    eq(pair("eThingMsg", "ThingMsg_pb", "eRestCSC"), "UserRestCSC",
       "eRestCSC -> UserRestCSC（约定会猜 RestCSC）")
    eq(pb.classNameSource, "classmap", "来源标记为 classmap")
    eq(pair("eThingMsg", "ThingMsg_pb", "eCreateActorGroupCSC"), "CreateActorGroupCS",
       "eCreateActorGroupCSC -> CreateActorGroupCS（约定会猜 ...CSC）")
    eq(pair("eBarberMsg", "BarberMsg_pb", "eBarberSetDescentCSC"), "SetBarberDescentCS",
       "eBarberSetDescentCSC -> SetBarberDescentCS")

    -- 客户端跨模块发送：MapMsg 的 eSubmitResCS 实际带的是 GamePassMsg_pb 的对象
    local cls, mod = pb.classNameFor(pb.cmdId("eMapMsg"), MapMsg_pb.eSubmitResCS)
    eq(cls, "GamePassSubmitTaskCS", "eSubmitResCS -> GamePassSubmitTaskCS")
    eq(mod, "GamePassMsg_pb", "eSubmitResCS 的模块是 GamePassMsg_pb（跨模块）")

    -- classmap 只覆盖**请求方向**（GameController.dec 的 284 个发包点）。
    -- 响应方向（SC）没有权威来源：客户端 SC 分发是按 cmdID 挂模块函数、
    -- 再在函数内部按 subID 分支，没有可机械抽取的 (subID -> 类名) 绑定。
    -- 所以响应类名必须由 logic 层显式给出（logic-dev 正是这么做的）。
    -- eCreateUserSC 就是「约定会猜错」的响应例子：真实类是 CreateUserMsgSC。
    local respCls = pb.classNameFor(pb.cmdId("eThingMsg"), ThingMsg_pb.eCreateUserSC)
    eq(respCls, nil, "响应方向无权威映射：classmap 未覆盖且约定猜不出（返回 nil 而不是错答案）")

    -- 消息类必须真的存在且可调用
    for _, r in ipairs({
        { "ThingMsg_pb", "UserRestCSC" },
        { "ThingMsg_pb", "CreateActorGroupCS" },
        { "ThingMsg_pb", "CreateUserMsgSC" },
        { "GamePassMsg_pb", "GamePassSubmitTaskCS" },
    }) do
        local c = pb.class(r[1], r[2])
        ok(pb.isMessageClass(c), r[1] .. "." .. r[2] .. " 是消息类")
        ok(pb.isMessage(c()), r[1] .. "." .. r[2] .. " 可实例化")
    end

    -- classmap 未覆盖的请求会退到命名约定，且来源被标注为 convention
    eq(pb.classNameFor(pb.cmdId("eLoginMsg"), LoginMsg_pb.eLoginReq), "LoginReq",
       "classmap 覆盖的请求（LoginReq 两者一致）")

    -- 按**名字**查映射（对号段变动免疫），用于生成流程/文档核对
    local row = pb.classmapByName("eThingMsg", "eRestCSC")
    ok(type(row) == "table", "classmapByName 命中")
    eq(row.cls, "UserRestCSC", "classmapByName 的类名")
    eq(row.enumMod, "ThingMsg_pb", "classmapByName 的常量模块")
    eq(pb.classmapByName("eLoginMsg", "eNotExist"), nil, "不存在的名字返回 nil")
end

--------------------------------------------------------------------------------
env.section("3. 【验收】请求方向：客户端序列化 -> 帧 -> 服务端解析")
do
    local LoginMsg_pb = pb.load("LoginMsg_pb")
    local cmdID, subID = pb.cmdId("eLoginMsg"), LoginMsg_pb.eLoginReq

    -- 用客户端自己的类造请求（required 字段：name / pass 等）
    -- 字段类型来自 LoginMsg_pb.dec:555-620（type 9=string, 5=int32, 14=enum）
    -- 注意 language 是**字符串**（客户端传 CONNECTS.curlanguage = "lngcn"/"lngtw"/"lngen"，
    -- GameApp.dec:927-939），不是数字。
    local req = LoginMsg_pb.LoginReq()
    req.name          = "offline_tester"
    req.pass          = "pw123"
    req.serverId      = 1
    req.language      = "lngcn"
    req.platform      = ""
    req.deviceId      = "device-uuid-0001"
    req.channel       = 1001
    req.clientVersion = "2.1.36"

    local bytes = req:SerializePartialToString()
    ok(#bytes > 0, "请求序列化非空，长度 " .. #bytes)

    -- 组帧（无长度前缀）
    local raw = Frame.encode(cmdID, subID, bytes)
    eq(#raw, 4 + #bytes, "帧长 = 4 + payload")

    -- 服务端侧解帧 + 反查消息类 + 解析
    local c, s, payload = Frame.decode(raw)
    eq(c, 2000, "解出 cmdID")
    eq(s, LoginMsg_pb.eLoginReq, "解出 subID")
    eq(payload, bytes, "payload 字节完全一致")

    local parsed, err = pb.parseFrame(c, s, payload)
    ok(parsed ~= nil, "parseFrame 成功: " .. tostring(err))
    eq(parsed.name, "offline_tester", "往返 name")
    eq(parsed.pass, "pw123", "往返 pass")
    eq(parsed.serverId, 1, "往返 serverId")
    eq(parsed.language, "lngcn", "往返 language（字符串枚举）")
    eq(parsed.channel, 1001, "往返 channel（数字）")
    eq(parsed.deviceId, "device-uuid-0001", "往返 deviceId")
    eq(parsed.clientVersion, "2.1.36", "往返 clientVersion")
end

--------------------------------------------------------------------------------
env.section("4. 【验收】响应方向：服务端构造 -> 帧 -> 客户端模块解析")
do
    local LoginMsg_pb  = pb.load("LoginMsg_pb")
    local ErrCodeDef_pb = pb.load("ErrCodeDef_pb")
    local cmdID, subID = pb.cmdId("eLoginMsg"), LoginMsg_pb.eLoginRet

    -- 服务端构造响应。注意：qInfo 是 composite 字段，**不能整体赋值**
    -- （protobuf.dec:367-370 setter 恒定 error），只能 getter 懒创建后逐字段写。
    local ret = LoginMsg_pb.LoginRet()
    ret.errCode        = ErrCodeDef_pb.eErrOK
    ret.errDescription = ""
    local qInfo = ret.qInfo                    -- getter 懒创建
    qInfo.userId    = 10086
    qInfo.userToken = "offline-token-abc"
    qInfo.pos       = 0

    local bytes = pb.serialize(ret)
    ok(#bytes > 0, "响应序列化非空，长度 " .. #bytes)
    eq(#bytes, pb.size(ret), "pb.size 等于实际字节数")

    local raw = Frame.encode(cmdID, subID, bytes)

    -- 模拟客户端：Controller.onSocketEvent -> getArriveData() -> BaseState:onDataArrive
    local obj = BArr.create(raw)
    local gotCmd = obj:readInt16()
    local gotSub = obj:readInt16()
    local arrLen = obj:getLength()
    local arrData = obj:readData(arrLen - 4)
    eq(gotCmd, 2000, "客户端读出的 cmdID")
    eq(gotSub, LoginMsg_pb.eLoginRet, "客户端读出的 subID")
    eq(arrLen, #raw, "arrLen(getLength) 恰为帧长")
    eq(arrData, bytes, "客户端取到的 payload 一致")

    -- LoginNetState:LoginRet（LoginNetState.dec:79-131）就是这么解析的
    local clientRet = LoginMsg_pb.LoginRet()
    clientRet:ParseFromString(arrData)
    eq(clientRet.errCode, ErrCodeDef_pb.eErrOK, "客户端解析 errCode")
    eq(clientRet.errDescription, "", "客户端解析 errDescription")
    eq(clientRet.qInfo.userId, 10086, "客户端解析嵌套 qInfo.userId")
    eq(clientRet.qInfo.userToken, "offline-token-abc", "客户端解析 qInfo.userToken")
    eq(clientRet.qInfo.pos, 0, "客户端解析 qInfo.pos")
end

--------------------------------------------------------------------------------
env.section("5. 硬规则：SerializeToString 在 required 缺失时崩，必须用 Partial")
do
    local LoginMsg_pb = pb.load("LoginMsg_pb")

    -- LoginReq.name / pass 的 label = 2（required，见 LoginMsg_pb.dec:555-573）
    local partial = LoginMsg_pb.LoginReq()
    partial.serverId = 7                       -- 故意不设 name/pass

    local okPartial, bytesPartial = pcall(function() return partial:SerializePartialToString() end)
    eq(okPartial, true, "SerializePartialToString 不做 required 校验，安全")
    eq(type(bytesPartial), "string", "Partial 返回字节串")

    local okFull, errFull = pcall(function() return partial:SerializeToString() end)
    eq(okFull, false, "SerializeToString 在 required 缺失时必须失败（errors.append bug）")
    ok(type(errFull) == "string" and errFull:find("append", 1, true) ~= nil,
       "失败原因应当是 errors.append（实际: " .. tostring(errFull) .. "）")

    -- 客户端不校验 required，所以服务端发 Partial 完全兼容
    local clientSide = LoginMsg_pb.LoginReq()
    clientSide:ParseFromString(bytesPartial)
    eq(clientSide.serverId, 7, "客户端能解析缺 required 的 Partial 字节")
    eq(clientSide.name, "", "缺省 required 字段读出来是默认值")
end

--------------------------------------------------------------------------------
env.section("6. 硬规则：帧长必须取 #序列化字节，不能用 ByteSize()")
do
    local LoginMsg_pb = pb.load("LoginMsg_pb")

    local m = LoginMsg_pb.LoginRet()
    m.errCode = 1
    m.errDescription = ""
    m:ByteSize()                               -- 先让缓存 clean
    m.qInfo.userId = 42                        -- 再改嵌套子消息
    local b = m:SerializePartialToString()

    eq(pb.size(m), #b, "pb.size 恒等于实际序列化长度（本封装不走 ByteSize）")

    -- logic-dev 报告的陈旧缓存：改了嵌套子消息后 ByteSize 不失效。
    -- 两种结果都算通过，但都必须打印出来，让人知道为什么协议层禁用 ByteSize。
    local bs = m:ByteSize()
    if bs ~= #b then
        ok(true, string.format("已复现 ByteSize 陈旧缓存：ByteSize()=%d 而 #bytes=%d —— 帧长只能用 #bytes",
            bs, #b))
        env.byteSizeStale = true
    else
        ok(true, string.format("本环境 ByteSize()=%d 与 #bytes 一致（协议层仍不使用它）", bs))
        env.byteSizeStale = false
    end

    -- 用 #bytes 组帧，解析回来必须完整
    local raw = Frame.encode(2000, LoginMsg_pb.eLoginRet, b)
    local _, _, payload = Frame.decode(raw)
    local back = LoginMsg_pb.LoginRet()
    back:ParseFromString(payload)
    eq(back.errCode, 1, "errCode 往返")
    eq(back.qInfo.userId, 42, "嵌套 qInfo.userId 往返（帧长用 #bytes 才不截断）")
end

--------------------------------------------------------------------------------
env.section("7. 多模块响应流水线（一条请求回多帧，顺序即解析顺序）")
do
    local GameMsg_pb  = pb.load("GameMsg_pb")
    local ThingMsg_pb = pb.load("ThingMsg_pb")

    -- 响应类名从**客户端真实类表**取（响应方向没有权威 classmap，见 2b 节说明）。
    -- 实测 ThingMsg_pb 的类名是 CreateUserMsgSC（不是 eCreateUserSC 暗示的 CreateUserSC）。
    local CreateUserCls = pb.class("ThingMsg_pb", "CreateUserMsgSC")
    local cmdThing = pb.cmdId("eThingMsg")
    eq(pb.cmdId("eThingMsg"), 3001, "eThingMsg = 3001")
    ok(pb.isMessageClass(CreateUserCls), "CreateUserMsgSC 是消息类")

    local frames = {}
    -- CreateUserMsgSC (ThingMsg) —— RunGameState 要求它先到
    do
        local m = CreateUserCls()
        m.uid = 1
        m.userName = "offline_player"
        local props = m.userProps
        for i = 1, 5 do props:append(i * 10) end   -- repeated 只能 append
        frames[#frames + 1] = {
            cmdID = cmdThing,
            subID = ThingMsg_pb.eCreateUserSC,
            msg   = m,
        }
    end
    -- LoginGameRet (GameMsg)
    do
        local m = GameMsg_pb.LoginGameRet()
        m.errCode = 0
        m.errDescription = ""
        m.actorUid = 0
        frames[#frames + 1] = {
            cmdID = pb.cmdId("eGameMsg"),
            subID = GameMsg_pb.eLoginGameRet,
            msg   = m,
        }
    end

    -- 序列化 + 组帧
    local raws = {}
    for i, f in ipairs(frames) do
        raws[i] = Frame.encode(f.cmdID, f.subID, pb.serialize(f.msg))
        ok(#raws[i] > 4, "第 " .. i .. " 帧非空")
    end

    -- 客户端逐帧消费（每帧一个 ByteArray 对象，互不覆盖）
    local objs = {}
    for i, r in ipairs(raws) do
        objs[i] = BArr.create(r)
    end
    for i, o in ipairs(objs) do
        eq(o:getLength(), #raws[i], "第 " .. i .. " 帧对象 size == 帧长")
    end

    -- 第 1 帧
    local c1 = objs[1]:readInt16()
    local s1 = objs[1]:readInt16()
    eq(c1, cmdThing, "第 1 帧 cmdID = eThingMsg")
    eq(s1, ThingMsg_pb.eCreateUserSC, "第 1 帧 subID = eCreateUserSC")
    local p1 = objs[1]:readData(objs[1]:getLength() - 4)
    -- 响应方向没有权威 classmap，parseFrame 解析不了，必须显式指定类
    local back1, perr = pb.parseFrame(c1, s1, p1)
    eq(back1, nil, "响应方向 parseFrame 找不到类（classmap 只覆盖请求）")
    ok(type(perr) == "string", "给出可读错误： " .. tostring(perr))
    back1 = CreateUserCls()
    back1:ParseFromString(p1)          -- 客户端 RunGameState 就是这么解析的
    eq(back1.userName, "offline_player", "CreateUserMsgSC.userName 往返")
    eq(#back1.userProps, 5, "repeated userProps 长度")
    eq(back1.userProps[1], 10, "repeated userProps[1]")
    eq(back1.userProps[5], 50, "repeated userProps[5]")

    -- 第 2 帧
    local c2 = objs[2]:readInt16()
    local s2 = objs[2]:readInt16()
    eq(c2, pb.cmdId("eGameMsg"), "第 2 帧 cmdID = eGameMsg")
    eq(s2, GameMsg_pb.eLoginGameRet, "第 2 帧 subID = eLoginGameRet")
    local p2 = objs[2]:readData(objs[2]:getLength() - 4)
    local back2 = GameMsg_pb.LoginGameRet()
    back2:ParseFromString(p2)
    eq(back2.errCode, 0, "LoginGameRet.errCode")
    eq(back2.actorUid, 0, "LoginGameRet.actorUid == 0 表示直接进主界面")
end

--------------------------------------------------------------------------------
env.section("8. 未知 (cmdID, subID)：不崩，给出可读错误")
do
    local msg, err = pb.parseFrame(4242, 4242, "abc")
    eq(msg, nil, "未知消息返回 nil")
    ok(type(err) == "string" and #err > 0, "给出错误信息: " .. tostring(err))
    eq(pb.describe(4242, 4242):find("未登记", 1, true) ~= nil, true, "describe 标注未登记")
end

io.write("\n")
os.exit(env.finish("proto-pb-roundtrip: 客户端 pb 模块编解码往返"))
