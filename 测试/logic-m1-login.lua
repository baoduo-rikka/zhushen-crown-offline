--------------------------------------------------------------------------------
-- logic-m1-login.lua —— M1 验收测试：登录 → 建角色 → 进主界面
--
-- 纯 LuaJIT，不启动 Cocos。跑法：
--     powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 m1
--
-- 测试策略（对齐契约 §6「协议往返测试」）：
--   请求字节串一律由**客户端自己的 pb 模块 SerializeToString() 产出**
--   （与 GameController:sendMessage 的做法一致，GameController.dec:42），
--   喂给 logic 层，再把响应字节串用**同一个 pb 模块 ParseFromString()** 解析，
--   断言字段值。这样任何字段号/类型错误都会暴露。
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

-- 让 require "logic.*" / "data.*" 生效（logic-env 已把 服务端/ 加进 package.path）
local pbwrap    = require "logic.pbwrap"
local Logic     = require "logic.init"
local Store     = require "data.store"
local C         = require "logic.const"

local LoginMsg  = C.pb.Login
local GameMsg   = C.pb.Game
local ThingMsg  = C.pb.Thing
local ErrDef    = C.pb.Err
local GlobalDef = C.pb.Global

--------------------------------------------------------------------------------
-- 响应消息名反查表（测试专用：把 cmdID+subID 映射回消息类名以便解析）
--------------------------------------------------------------------------------
local MODS = {
    [C.cmd.LOGIN] = { mod = "LoginMsg_pb", rev = {
        [LoginMsg.eLoginRet]        = "LoginRet",
        [LoginMsg.eGetServerListRet] = "GetServerListRet",
    } },
    [C.cmd.GAME] = { mod = "GameMsg_pb", rev = {
        [GameMsg.eLoginGameRet]  = "LoginGameRet",
        [GameMsg.eCreateRoleRet] = "CreateRoleRet",
        [GameMsg.eRoleNameRet]   = "RoleNameRet",
        [GameMsg.eDescentRet]    = "RoleDescentRet",
    } },
    [C.cmd.THING] = { mod = "ThingMsg_pb", rev = {
        [ThingMsg.eCreateUserSC]     = "CreateUserMsgSC",
        [ThingMsg.eCreateActorSC]    = "CreateActorMsgSC",
        [ThingMsg.eGetDescentCSC]    = "GetDescentSC",
        [ThingMsg.eStoryPartSC]      = "StoryPartSC",
        [ThingMsg.eDataPartSC]       = "DataPartSC",
        [ThingMsg.eResourcePartSC]   = "ResourcePartSC",
        [ThingMsg.eStoryRefreshSC]   = "StoryPartSC",
        [ThingMsg.eDataRefreshSC]    = "DataPartSC",
        [ThingMsg.eResourceRefreshSC] = "ResourcePartSC",
        [ThingMsg.eWordTimeUpdated]  = "WorldTimeUpdated",
    } },
}

--------------------------------------------------------------------------------
-- 测试沙箱存档
--------------------------------------------------------------------------------
local store = Store.newGame()
Store.setCurrent(store)

Logic.install()
env.ok(Logic.routerName ~= nil, "路由已解析：" .. tostring(Logic.routerName))

local dirty_count = 0
local function opts()
    return { store = store, store_dirty = function() dirty_count = dirty_count + 1 end }
end

-- 模拟客户端发一帧；响应帧用客户端 pb 重新解析
local function send(role, cmdID, subID, reqMsg)
    local raw = reqMsg and reqMsg:SerializeToString() or ""
    local frames = Logic.handleFrame(role, cmdID, subID, raw, opts())
    local out = {}
    for i, f in ipairs(frames) do
        local item = { cmdID = f.cmdID, subID = f.subID, data = f.data }
        local info = MODS[f.cmdID]
        if info and info.rev[f.subID] then
            item.msgName = info.rev[f.subID]
            item.msg = pbwrap.decode(info.mod, item.msgName, f.data)
        end
        out[i] = item
    end
    return out
end

--------------------------------------------------------------------------------
env.section("0. 常量与陷阱自检")
--------------------------------------------------------------------------------
env.eq(GlobalDef.eLoginMsg, 2000, "eLoginMsg = 2000（GlobalMsgDef_pb.dec:82）")
env.eq(GlobalDef.eGameMsg, 3000, "eGameMsg = 3000（GlobalMsgDef_pb.dec:85）")
env.eq(GlobalDef.eThingMsg, 3001, "eThingMsg = 3001（GlobalMsgDef_pb.dec:88）")
env.eq(ErrDef.eErrOK, 1, "eErrOK = 1 —— 注意不是 0！（ErrCodeDef_pb.dec:45-47）")
env.eq(LoginMsg.eLoginReq, 1001, "eLoginReq")
env.eq(LoginMsg.eLoginRet, 1002, "eLoginRet")
env.eq(GameMsg.eLoginGameReq, 1003, "eLoginGameReq")
env.eq(GameMsg.eLoginGameRet, 1004, "eLoginGameRet")
env.eq(GameMsg.eHeartBeat, 2001, "eHeartBeat")

-- 客户端 protobuf 的 required 陷阱：
-- protobuf.dec:748-752 的 FindInitializationErrors 写的是 errors.append(...)，
-- 而 errors 是普通 table -> 只要缺 required 字段，SerializeToString 必崩。
do
    local bad = LoginMsg.LoginRet()
    local okSer = pcall(function() return bad:SerializeToString() end)
    env.eq(okSer, false, "缺 required 字段时 SerializeToString 抛错（所以必须用 Partial）")
    local okPartial = pcall(function() return bad:SerializePartialToString() end)
    env.eq(okPartial, true, "SerializePartialToString 不做 required 校验（安全路径）")
end

--------------------------------------------------------------------------------
env.section("0b. 消息字段写入规则（客户端 protobuf 的真实约束）")
--------------------------------------------------------------------------------
-- 规则来源（decrypted/assets/src/protobuf/protobuf.dec）：
--   * repeated 字段 setter 恒定报错           : protobuf.dec:349-352
--   * composite(message) 字段 setter 恒定报错 : protobuf.dec:367-370
--   * 只有非 repeated 标量字段可赋值（带类型检查）: protobuf.dec:373-390
do
    -- ① composite 字段：必须懒创建，不能整体赋值
    local a = LoginMsg.LoginRet()
    local qi = a.qInfo
    env.ok(qi ~= nil, "composite 字段 getter 懒创建：ret.qInfo 非 nil")
    qi.userId = 42
    env.eq(a.qInfo.userId, 42, "懒创建后逐字段赋值生效")

    local okAssign = pcall(function() a.qInfo = LoginMsg.QueueInfo() end)
    env.eq(okAssign, false,
        "**不能**整体赋值 composite 字段（protobuf.dec:367-370 会抛错）—— 只能懒创建")

    -- ② repeated 字段：必须 append，不能整体赋值
    local cr = GameMsg.CreateRoleReq()
    cr.name = "x"
    local okRep = pcall(function() cr.partIds = { 1, 2 } end)
    env.eq(okRep, false, "**不能**整体赋值 repeated 字段（protobuf.dec:349-352 会抛错）")
    cr.partIds:append(1)
    cr.partIds:append(2)
    env.eq(#cr.partIds, 2, "repeated 字段用 append 追加")
    env.eq(cr.partIds[2], 2, "append 后按序可读")

    -- ③ 标量字段可赋值；往返后 composite 仍可读（客户端 LoginNetState.dec:82 就这么读）
    a.errCode = ErrDef.eErrOK
    a.errDescription = ""
    local bytes = a:SerializePartialToString()
    local c = LoginMsg.LoginRet()
    c:ParseFromString(bytes)
    env.ok(c.qInfo ~= nil, "往返后 ret.qInfo 非 nil")
    env.eq(c.qInfo.userId, 42, "往返后 qInfo.userId = 42")
end

--------------------------------------------------------------------------------
env.section("1. 登录服务器：LoginReq -> LoginRet")
--------------------------------------------------------------------------------
do
    -- 完全按 GameController.dec:72-84 构造
    local req = LoginMsg.LoginReq()
    req.name = "tester"
    req.pass = "pw"
    req.serverId = 1
    req.language = "cn"
    req.platform = ""
    req.deviceId = "offline-uuid"
    req.channel = 0
    req.clientVersion = "2.1.36"

    local res = send("login", C.cmd.LOGIN, LoginMsg.eLoginReq, req)
    env.eq(#res, 1, "LoginReq 回 1 帧")
    local r = res[1]
    env.eq(r.cmdID, C.cmd.LOGIN, "响应 cmdID = eLoginMsg")
    env.eq(r.subID, LoginMsg.eLoginRet, "响应 subID = eLoginRet")
    env.eq(r.msg.errCode, ErrDef.eErrOK, "errCode = eErrOK（否则客户端卡在 INITGAME_WAITING）")
    env.ok(r.msg.qInfo ~= nil, "qInfo 存在（LoginNetState.dec:82 直接取嵌套字段）")
    env.ok(r.msg.qInfo.userId > 0, "qInfo.userId > 0（LoginNetState.dec:116）")
    env.ok(#r.msg.qInfo.userToken > 0, "qInfo.userToken 非空（LoginNetState.dec:117）")
    env.eq(r.msg.qInfo.pos, 0, "qInfo.pos = 0（LoginNetState.dec:85 pos>0 走排队分支）")
end

--------------------------------------------------------------------------------
env.section("2. 取服务器列表：GetServerListReq -> GetServerListRet")
--------------------------------------------------------------------------------
do
    local req = LoginMsg.GetServerListReq()
    req.userToken = store.account.token
    req.userId = store.account.userId
    req.language = "cn"

    local res = send("login", C.cmd.LOGIN, LoginMsg.eGetServerListReq, req)
    env.eq(#res, 1, "GetServerListReq 回 1 帧")
    local r = res[1]
    env.eq(r.subID, LoginMsg.eGetServerListRet, "响应 subID = eGetServerListRet")
    env.eq(r.msg.errCode, ErrDef.eErrOK, "errCode = eErrOK")
    env.ok(#r.msg.serverName > 0, "serverName 非空（required）")
    env.ok(#r.msg.serverAddr > 0, "serverAddr 非空（required，LoginNetState.dec:183）")
    env.ok(r.msg.serverPort > 0, "serverPort > 0（required，LoginNetState.dec:184）")
end

--------------------------------------------------------------------------------
env.section("3. 登录游戏服：LoginGameReq -> CreateUserSC + CreateActorSC + LoginGameRet")
--------------------------------------------------------------------------------
-- 本文件验证的是「手动建角色」链路（LoginGameRet.actorUid > 0 → ROLE_CREATE）。
-- 离线成品默认走 autoCreateRole（见 const.lua），所以这里显式关掉它；
-- 自动建号链路在最后单独断言（见文件末尾 §11）。
C.OFFLINE.autoCreateRole = false

local firstActorUid = 0
do
    local req = GameMsg.LoginGameReq()
    req.token = store.account.token
    req.usrId = store.account.userId
    req.msgIdx = 0
    req.language = "cn"
    req.clientVer = "2.1.36"
    req.deviceId = "offline-uuid"

    local res = send("game", C.cmd.GAME, GameMsg.eLoginGameReq, req)
    -- 帧数会随「新增部件」增长（城堡 3009、地图 3006 都是后加的），
    -- 所以断言改成「至少 8 帧 + 必须含关键帧」，用查找而不是写死下标。
    env.ok(#res >= 8, "新档 LoginGameReq 至少回 8 帧（实际 " .. #res .. " 帧）")
    local function findFrame(cmd, sub)
        for _, f in ipairs(res) do
            if f.cmdID == cmd and f.subID == sub then return f end
        end
    end

    -- 顺序至关重要（三条约束叠在一起）：
    --   RunGameState.dec:745   LoginGameRet 到达时 GameApp.user_ 必须已存在
    --   CreateRoleWnd.dec:236  角色必须已存在
    --   CreateRoleWnd.dec:243  血统部件必须已存在（否则 ipairs(nil) 崩）
    --   part/storyPart.dec:64  StoryPartSC 必须先到（否则 ENTER_GAME 时 pairs(nil) 崩）
    local want = {
        [1] = { C.cmd.THING, ThingMsg.eCreateUserSC,     "CreateUserSC" },
        [2] = { C.cmd.THING, ThingMsg.eCreateActorSC,    "CreateActorSC" },
        [3] = { C.cmd.THING, ThingMsg.eGetDescentCSC,    "GetDescentSC" },
        -- 4) ActorPartSC：把 uid 挂到用户身上（thingfactory.luac:167-186）。
        --    没有它 → 角色页「队伍」空、商店货架空（ShopEquipList:setActor 无 actor）。
        [4] = { C.cmd.THING, ThingMsg.eActorPartSC,      "ActorPartSC" },
        -- 5) 之后是各部件初始化。**CreateActorGroupSC 不在这里**：
        --    登录响应期间客户端还在 LoginGameState，而 eCreateActorGroupCSC 只在
        --    RunGameState.luac:79-81 注册 —— 真机实测服务端 TX 了 2 帧，
        --    客户端 actorGroups_ 仍是空表（商店货架空、角色页没队伍）。
        --    改由 M.flushPendingGroups 在"进游戏后的第一个请求"补发，见下方第二段断言。
        [5] = { C.cmd.THING, ThingMsg.eStoryPartSC,      "StoryPartSC" },
        [6] = { C.cmd.THING, ThingMsg.eDataPartSC,       "DataPartSC" },
        [7] = { C.cmd.THING, ThingMsg.eResourcePartSC,   "ResourcePartSC" },
        [8] = { C.cmd.THING, ThingMsg.ePvpPartSC,        "PvpPartSC" },
        -- 城堡 eCastlePartSC 挂在 cmd=3009 的 castleMsg 表（RunGameState.luac:319），
        -- 登录期发等于丢 —— 改由 flushPendingGroups 进游戏后补发，见下方断言。
        [9] = { C.cmd.GAME,  GameMsg.eLoginGameRet,     "LoginGameRet" },
    }
    for i, w in ipairs(want) do
        env.eq(res[i].cmdID, w[1], string.format("第%d帧模块 = %s", i, w[3]))
        env.eq(res[i].subID, w[2], string.format("第%d帧 subID = %s", i, w[3]))
    end

    -- 登录后补发编队：由**心跳**触发（LoginGameState 的消息表里没有该 subID，
    -- 挂在登录后首帧上补发会被静默丢弃 —— 真机实测），心跳是进入 RunGameState
    -- 之后才有的周期信号。期望带出 1 帧地图点 + 2 帧 CreateActorGroupSC。
    -- 第 1 拍心跳客户端可能还没进 RunGameState，补发挂在第 2 拍（或任意地图请求）上
    local hb2 = GameMsg.HeartBeat()
    hb2.heart = 1
    send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb2)
    hb2.heart = 2
    local flush = send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb2)
    local g0, g4 = nil, nil
    for _, f in ipairs(flush) do
        if f.subID == ThingMsg.eCreateActorGroupCSC then
            -- MODS 的 rev 表里未必登记了 eCreateActorGroupCSC，这里直接按名字解码
            local m = pbwrap.decode("ThingMsg_pb", "CreateActorGroupSC", f.data)
            if m.groupId == 0 and not g0 then g0 = m end
            if m.groupId == 4 and not g4 then g4 = m end
        end
    end
    -- v3：除 0 战斗组 / 4 先祖组 之外，还会补发训练所编组 1(教师)/2(历练)/3(学生)，
    -- 所以按 groupId 找而不是按帧序号取前两帧。
    env.ok(g0 ~= nil and g4 ~= nil, "进游戏后补发 CreateActorGroupSC 含战斗组(0) + 先祖组(4)")
    if g0 and g4 then
        env.eq(g0.errCode, (C.pb.Err and C.pb.Err.eErrOK) or 1, "战斗组帧 errCode = eErrOK(1)")
        env.eq(g4.errCode, (C.pb.Err and C.pb.Err.eErrOK) or 1, "先祖组帧 errCode = eErrOK(1)")
        env.ok(#g0.actorIds > 0, "战斗组 actorIds 非空")
        env.eq(store.pending.actorGroupsPending, nil, "补发后 pending 清理")
    end

    -- 城堡：必须在进游戏后补发（登录期该 cmd 的消息表还没注册）
    local cf = nil
    for _, f in ipairs(flush) do
        if f.cmdID == C.cmd.CASTLE and f.subID == C.pb.Castle.eCastlePartSC then cf = f end
    end
    env.ok(cf ~= nil, "进游戏后补发 CastlePartSC（castleMsg 表只在 RunGameState 注册）")
    if cf then
        local cm = pbwrap.decode("CastlelMsg_pb", "CastlePartSC", cf.data)
        env.ok(#cm.name > 0, "CastlePartSC.name 非空")
        env.ok(cm.library ~= nil, "CastlePartSC.library 存在（castlePart:init 会 table.sort(library.storyLogs)）")
        local buildingLevels = {}
        for _, b in ipairs(cm.buildings) do buildingLevels[b.id] = b.level end
        env.eq(buildingLevels[8], 1, "v6 训练所(8) 登录种子 Lv1（高阶成长入口）")
        env.eq(buildingLevels[13], 1, "v6 炼金工坊(13) 登录种子 Lv1（炼金入口）")
        env.eq(store.pending.castlePending, nil, "城堡补发后 pending 清理")
    end

    -- CreateUserMsgSC
    for i2 = 1, math.min(#res, 12) do
        print(string.format("[FRAMEDBG] %d cmd=%s sub=%s name=%s hasMsg=%s",
            i2, tostring(res[i2].cmdID), tostring(res[i2].subID),
            tostring(res[i2].msgName), tostring(res[i2].msg ~= nil)))
    end
    local u = res[1].msg
    env.ok(u.uid > 0, "CreateUserMsgSC.uid > 0（thingfactory.dec:64 getThing(uid)）")
    env.ok(#u.userName > 0, "CreateUserMsgSC.userName 非空（required）")
    env.ok(#u.userProps >= 1, "CreateUserMsgSC.userProps 至少 1 项")
    -- thingfactory.dec:117-119: userProps[i] -> propId USER_PROP_USERID + i - 1
    env.eq(u.userProps[1], store.account.userId,
        "userProps[1] = account.userId（thingfactory.dec:120 用它赋 userId_）")
    local silverIdx = C.prop.USER_PROP_SILVER - C.base.userProps
    env.eq(u.userProps[silverIdx], store.user.silver or 0, "userProps[silver] 对齐 USER_PROP_SILVER")

    -- CreateActorMsgSC
    local a = res[2].msg
    firstActorUid = a.uid
    env.ok(a.uid > 0, "CreateActorMsgSC.uid > 0")
    env.ok(#a.creatureProps > 0, "creatureProps 非空")
    env.ok(#a.actorProps > 0, "actorProps 非空")
    local idIdx = C.prop.CREATURE_PROP_ID - C.base.creatureProps
    env.eq(a.creatureProps[idIdx], C.DEFAULT_ACTOR_CFG_ID,
        "creatureProps[ID] = " .. C.DEFAULT_ACTOR_CFG_ID .. "（必须命中 actors 配置表）")
    local occIdx = C.prop.CREATURE_PROP_OCCUP - C.base.creatureProps
    env.eq(a.creatureProps[occIdx], 99, "creatureProps[OCCUP] = 99（jobs 表存在该 jobid）")
    local uidIdx = C.prop.ACTOR_PROP_USERID - C.base.actorProps
    env.eq(a.actorProps[uidIdx], store.user.uid, "actorProps[USERID] 指向 user.uid")

    -- 稠密性：客户端 ipairs 遇 nil 截断（thingfactory.dec:152/155）
    local dense_ok = true
    for i = 1, #a.creatureProps do
        if a.creatureProps[i] == nil then dense_ok = false break end
    end
    env.ok(dense_ok, "creatureProps 无 nil 空洞")
    env.eq(#a.creatureProps, C.range.creatureProps.to - C.base.creatureProps,
        "creatureProps 覆盖到 CREATURE_PROP_MAX-1")
    env.eq(#a.actorProps, C.range.actorProps.to - C.base.actorProps,
        "actorProps 覆盖到 ACTOR_PROP_MAX-1")

    -- LoginGameRet（位置会变，按 cmd/sub 查找）
    local lf = findFrame(C.cmd.GAME, C.pb.Game.eLoginGameRet)
    env.ok(lf ~= nil, "回包里有 LoginGameRet")
    local g = lf.msg
    env.eq(g.errCode, ErrDef.eErrOK, "LoginGameRet.errCode = eErrOK")
    env.eq(g.actorUid, firstActorUid,
        "actorUid 指向临时角色（RunGameState.dec:756 uid>0 → ROLE_CREATE → 建角色窗口）")
    env.eq(g.battle, 0, "battle = 0（RunGameState.dec:770 才发 ENTER_GAME）")
    env.eq(g.needIdCard, 0, "needIdCard = 0（否则弹实名窗）")

    -- GetDescentSC：**M1 的硬需求**，缺了客户端在建角色界面 ipairs(nil) 崩
    --   依据：CreateRoleWnd.dec:243-245 + app/thing/part/descent.dec:8-10
    local d = findFrame(C.cmd.THING, C.pb.Thing.eGetDescentCSC).msg  -- GetDescentSC 走 ThingMsg.eGetDescentCSC
    env.eq(d.uid, firstActorUid, "GetDescentSC.uid 指向同一角色")
    env.ok(d.partIds ~= nil, "GetDescentSC.partIds 非 nil（required composite）")
    local n = #d.partIds.descents
    env.ok(n > 0, "血统部件数 > 0（否则 descent:getPartIDs() 为 nil → ipairs 崩）")
    env.eq(n, 17, "descent_type=1 覆盖 17 种 part_type")
    local first = d.partIds.descents[1]
    env.ok(first.partId > 0, "partId 非 0")
    env.ok(first.giveWeights >= 0, "giveWeights 合法")
    -- 部分 part_type 覆盖：face/hair/eye/body 必须有（立绘渲染依赖）
    local seen = {}
    for i = 1, n do seen[d.partIds.descents[i].partId] = true end
    env.ok(seen[101001], "含 face 部件 101001")
    env.ok(seen[1101001], "含 hair 部件 1101001")
    env.ok(seen[301001], "含 eye 部件 301001")
    env.ok(seen[901001], "含 body 部件 901001")

    -- 部件 Init 组：必须早于 LoginGameRet（否则 ENTER_GAME 时 storyPart:updateAll() 崩）
    env.eq(#findFrame(C.cmd.THING, ThingMsg.eStoryPartSC).msg.storys, 0, "StoryPartSC storys 为空（新档）")
    env.eq(findFrame(C.cmd.THING, ThingMsg.eDataPartSC).msg.uid, store.user.uid, "DataPartSC.uid = user.uid（REQ 字段）")
    -- 不再发空表：key31=每日剩余月份（<=0 时地图点会弹「今日可推进的月份数到达上限」，
    -- 表现就是点了地图没反应），key43=当前 mapId。见 store.newGame 注释
    env.eq(#findFrame(C.cmd.THING, ThingMsg.eDataPartSC).msg.datas, 2, "DataPartSC datas = 2 条基准值（30/31）")
    local dm = {}
    for _, kv in ipairs(findFrame(C.cmd.THING, ThingMsg.eDataPartSC).msg.datas) do dm[kv.key] = kv.value end
    env.ok((dm[31] or 0) > 0, "DATA_DAILY_LEFT_MONTH_U_D(31) > 0")
    -- 43 是「时空之门地图点」不是 mapId；发正值会让 dataPart:78 getTimeMapId 崩
    env.eq(dm[43], nil, "不发 DATA_TIME_MAP_ID_U_D(43)（否则 getTimeMapId 崩）")
    -- 新档不再是空 res：logic/thing.lua ensureResources 会垫 14 砂岩 / 15 木材 /
    -- 24 金刚 / 101 花钢岩（城堡升级消耗，见 const.OFFLINE.startResources）。
    do
        local rres = findFrame(C.cmd.THING, ThingMsg.eResourcePartSC).msg.res
        -- 6 行：14/15/24/101 城堡升级材料 + 3 粮食 + 18 鱼（历练出发的 PracticeCostWnd
        -- checkCostEnough 要资源行，缺行=0 则「确定」灰，见 const.lua startResources 注释）
        local byId = {}
        for _, r in ipairs(rres) do byId[r.id] = r.value end
        -- v6：login 在 emitPartsInit 前补了炼金材料(87..等, 9999) 与
        -- growth.seedJobResources 的精英转职资源(913..=999)，行数由 6 扩张，不再写死总数。
        env.ok(#rres >= 16, "ResourcePartSC res 行数 >= 16（实际 " .. tostring(#rres) .. "）")
        env.eq(byId[87], 9999, "炼金材料(87) 垫底 9999")
        env.eq(byId[913], 999, "精英转职资源(913) 垫底 999")
        env.eq(byId[14], 9999, "砂岩(14) 垫底 9999")
        env.eq(byId[15], 9999, "木材(15) 垫底 9999")
        env.eq(byId[3], 9999, "粮食(3) 垫底 9999（历练消耗）")
        env.eq(byId[18], 9999, "鱼(18) 垫底 9999（历练消耗）")
    end
end

--------------------------------------------------------------------------------
env.section("4. 建角色：RoleNameReq / DescentReq / CreateRoleReq")
--------------------------------------------------------------------------------
do
    local req = GameMsg.RoleNameReq()
    req.reserved = 1                     -- GameController.dec:186
    local res = send("game", C.cmd.GAME, GameMsg.eRoleNameReq, req)
    env.eq(#res, 1, "RoleNameReq 回 1 帧")
    env.eq(res[1].subID, GameMsg.eRoleNameRet, "subID = eRoleNameRet")
    env.ok(#res[1].msg.name > 0, "RoleNameRet.name 非空（CreateRoleWnd.dec:222 直接 setText）")
end

do
    local req = GameMsg.RoleDescentReq()
    req.reserved = 1                     -- GameController.dec:193
    local res = send("game", C.cmd.GAME, GameMsg.eDescentReq, req)
    env.eq(#res, 3, "DescentReq 回 3 帧（CreateActorSC + GetDescentSC + DescentRet）")
    env.eq(res[1].subID, ThingMsg.eCreateActorSC, "1) 下发角色（CreateRoleWnd.dec:236 立即 getThing）")
    env.eq(res[2].subID, ThingMsg.eGetDescentCSC, "2) 下发血统部件（CreateRoleWnd.dec:243 ipairs）")
    env.eq(res[3].subID, GameMsg.eDescentRet, "3) 最后回 uid")
    env.eq(res[3].msg.uid, res[1].msg.uid, "DescentRet.uid 与下发的角色 uid 一致")
    env.eq(res[2].msg.uid, res[1].msg.uid, "GetDescentSC.uid 与下发的角色 uid 一致")
    env.ok(#res[2].msg.partIds.descents > 0, "血统部件非空")
    env.ok(res[1].msg.uid > 0, "血统角色 uid > 0")
end

do
    local req = GameMsg.CreateRoleReq()
    req.name = "测试勇者"
    req.partIds:append(1)                -- GameController.dec:177-179
    local res = send("game", C.cmd.GAME, GameMsg.eCreateRoleReq, req)
    env.ok(#res >= 8, "CreateRoleReq 至少回 8 帧（实际 " .. #res .. " 帧）")
    local function findFrame2(cmd, sub)
        for _, f in ipairs(res) do
            if f.cmdID == cmd and f.subID == sub then return f end
        end
    end
    -- 部件 Init 必须早于 CreateRoleRet（CreateRoleRet 成功即派发 ENTER_GAME，
    -- 见 RunGameState.dec:646；订阅者随即 storyPart:updateAll()）
    env.eq(res[1].subID, ThingMsg.eStoryPartSC, "第1帧 = StoryPartSC")
    env.eq(res[2].subID, ThingMsg.eDataPartSC, "第2帧 = DataPartSC")
    env.eq(res[3].subID, ThingMsg.eResourcePartSC, "第3帧 = ResourcePartSC")
    env.eq(res[4].subID, ThingMsg.ePvpPartSC, "第4帧 = PvpPartSC（建立 points_，否则 MapTimeView pairs(nil)）")
    env.ok(findFrame2(C.cmd.GAME, GameMsg.eCreateRoleRet) ~= nil, "含 CreateRoleRet")
    env.eq(findFrame2(C.cmd.GAME, GameMsg.eCreateRoleRet).msg.errCode, ErrDef.eErrOK, "CreateRoleRet.errCode = eErrOK（客户端才开 MainWnd）")
    env.ok(findFrame2(C.cmd.THING, ThingMsg.eStoryRefreshSC) ~= nil, "含 StoryRefreshSC（进游戏后的 UI 刷新）")
    env.ok(findFrame2(C.cmd.THING, ThingMsg.eDataRefreshSC) ~= nil, "含 DataRefreshSC")
    -- refresh 组帧序会随新增部件变化，改成集合包含断言
    local subs = {}
    for _, f in ipairs(res) do subs[f.subID] = true end
    env.ok(subs[ThingMsg.eDataRefreshSC], "含 DataRefreshSC")
    env.ok(subs[ThingMsg.eResourceRefreshSC], "含 ResourceRefreshSC")
    env.eq(store.role.created, true, "存档标记角色已创建")
    env.eq(store.actors[store.role.uid].name, "测试勇者", "角色名落档")
    env.ok(dirty_count > 0, "store_dirty 回调被调用（触发落盘）")
end

-- 部件内容非空时的往返（证明 repeated composite 的 :add() 路径可用）
do
    local Part = require "logic.part"
    store.datas = { [1001] = 7, [1002] = 0 }
    store.resources = { [1] = { value = 100, gen = 5, lastYear = 1, curYear = 2 },
                        [2] = 50 }
    store.storys = { [9] = 3 }

    local d = Part.buildDataPartSC(store, Part.dataEntries(store))
    env.eq(#d.datas, 2, "DataPartSC datas 入口数 = 2")
    env.eq(d.datas[1].key, 1001, "按 key 升序排序")
    env.eq(d.datas[1].value, 7, "value 正确")
    local r = Part.buildResourcePartSC(Part.resourceEntries(store))
    env.eq(#r.res, 2, "ResourcePartSC res 入口数 = 2")
    env.eq(r.res[1].id, 1, "res 按 id 升序")
    env.eq(r.res[1].value, 100, "res 表形态取值")
    env.eq(r.res[2].value, 50, "res 标量形态取值")
    local s = Part.buildStoryPartSC(Part.storyEntries(store))
    env.eq(#s.storys, 1, "StoryPartSC storys 入口数 = 1")
    env.eq(s.storys[1].key, 9, "story key 正确")
    store.datas, store.resources, store.storys = nil, nil, nil
end

--------------------------------------------------------------------------------
env.section("5. 复登：已有角色时应直接进主界面")
--------------------------------------------------------------------------------
do
    local req = GameMsg.LoginGameReq()
    req.token = store.account.token
    req.usrId = store.account.userId
    req.msgIdx = 0
    local res = send("game", C.cmd.GAME, GameMsg.eLoginGameReq, req)

    -- 定位 LoginGameRet（复登时它后面还有三个部件帧）
    local idx
    for i, f in ipairs(res) do
        if f.subID == GameMsg.eLoginGameRet then idx = i break end
    end
    env.ok(idx ~= nil, "复登响应里含 LoginGameRet")
    local g = res[idx].msg
    env.eq(g.errCode, ErrDef.eErrOK, "复登 errCode = eErrOK")
    env.eq(g.actorUid, 0,
        "已有角色时 actorUid = 0 → RunGameState.dec:762 直接开 MainWnd（不再弹建角色窗）")

    -- LoginGameRet 之后（进游戏了）必须紧跟三个 Refresh 帧
    env.eq(res[idx + 1].subID, ThingMsg.eStoryRefreshSC, "LoginGameRet 之后是 StoryRefreshSC")
    env.eq(res[idx + 2].subID, ThingMsg.eDataRefreshSC, "然后 DataRefreshSC")
    env.eq(res[idx + 3].subID, ThingMsg.eResourceRefreshSC, "然后 ResourceRefreshSC")
    -- 新增部件（地图点 3006）会插在 refresh 组里，因此用「集合」判定而不是帧数
    local tail = {}
    for i = idx + 1, #res do tail[res[i].subID] = true end
    env.ok(tail[ThingMsg.eStoryRefreshSC] and tail[ThingMsg.eDataRefreshSC]
        and tail[ThingMsg.eResourceRefreshSC], "LoginGameRet 之后有完整 refresh 组")
    env.ok(tail[C.pb.Map.eMapPointsSC], "LoginGameRet 之后有 MapPointsSC（地图点）")
end

--------------------------------------------------------------------------------
env.section("6. 心跳：客户端不需要响应")
--------------------------------------------------------------------------------
do
    local hb = GameMsg.HeartBeat()
    hb.heart = 3
    local res = send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb)
    -- 心跳本身仍无「回包语义」（客户端没有对应 handler），但现在承担离线侧的一次性补发：
    -- 进游戏后第一拍心跳会带 1 帧 MapPointsSC（见 login.heartBeat / world.maybeSendMapPoints）
    -- 心跳是「进 RunGameState 之后」的补发时机：地图点帧（若还没发过）与
    -- 登录期间被丢弃的编队帧都会挂在这一拍上，顺序不保证，逐帧分类断言。
    local nMap, nGroup = 0, 0
    for _, f in ipairs(res) do
        if f.cmdID == C.cmd.MAP and f.subID == C.pb.Map.eMapPointsSC then nMap = nMap + 1 end
        if f.cmdID == C.cmd.THING and f.subID == GameMsg.eHeartBeat then nGroup = nGroup end
        if f.subID == C.pb.Thing.eCreateActorGroupCSC then nGroup = nGroup + 1 end
    end
    env.ok(nMap <= 1, "地图点帧最多补发一次（幂等）")
    -- v3：一次 flush 会带 组 0/4 + 训练所组 1/2/3（共 5 帧）；没触发 flush 时为 0 帧
    env.ok(nGroup == 0 or nGroup == 2 or nGroup == 5, "编队帧成组补发（0 / 2 / 5 帧）")
end

--------------------------------------------------------------------------------
env.section("7. 未知请求不崩")
--------------------------------------------------------------------------------
do
    local frames, err = Logic.handleFrameRaw("game", C.cmd.GAME, 19999, "", opts())
    env.eq(#frames, 0, "未知 subID 返回 0 帧")
    env.eq(err, "unhandled", "未知 subID 报告 unhandled")
end

--------------------------------------------------------------------------------
env.section("8. 存档往返（store.lua）")
--------------------------------------------------------------------------------
do
    local before = Store.newGame()
    before.account.userId = 4242
    before.actors[7] = { uid = 7, name = "存档测试", props = { [1] = 2 } }
    before.role.uid = 7
    before.role.created = true

    env.ok(Store.save(before), "Store.save 返回 true")
    local loaded = Store.load()
    env.eq(loaded.account.userId, 4242, "account.userId 往返")
    env.eq(loaded.actors[7].name, "存档测试", "actors[7].name 往返")
    env.eq(loaded.role.created, true, "role.created 往返")
    env.contains(Store.path(), "offline_save.json", "存档路径含文件名")

    local s2 = Store.newGame()
    local a1 = Store.allocUid(s2, "actor")
    local a2 = Store.allocUid(s2, "actor")
    env.ok(a1 ~= a2 and a1 > 0 and a2 > 0, "allocUid 单调且非零")
end

--------------------------------------------------------------------------------
env.section("9. 逻辑层自检：路由表完整")
--------------------------------------------------------------------------------
do
    local router = Logic.resolveRouter()
    if router.list then
        local n = #router.list()
        env.eq(n, #Logic.ROUTES, "已注册路由数 = ROUTES 声明数（" .. n .. "）")
    end
    for _, r in ipairs(Logic.ROUTES) do
        local found = router.get and router.get(r[1], r[2])
        env.ok(found ~= nil, string.format("路由已注册 cmd=%d sub=%d (%s)", r[1], r[2], r[4]))
    end
end

--------------------------------------------------------------------------------
env.section("10. 世界时间同步（默认关闭；打开后位置正确）")
--------------------------------------------------------------------------------
do
    local Part = require "logic.part"
    local w = Part.buildWorldTimeUpdated(store)
    env.eq(w.wordTime, store.user.worldTime or 1, "WorldTimeUpdated.wordTime 取自 store.user.worldTime")

    -- 默认关闭：不应出现在帧序列里
    env.eq(C.FEATURE.worldTimeOnLogin, false, "默认关闭（等真机 M1 验收通过后再开）")
    local req = GameMsg.LoginGameReq()
    req.token = store.account.token
    req.usrId = store.account.userId
    req.msgIdx = 0
    local res = send("game", C.cmd.GAME, GameMsg.eLoginGameReq, req)
    local found = false
    for _, f in ipairs(res) do
        if f.subID == ThingMsg.eWordTimeUpdated then found = true end
    end
    env.eq(found, false, "关闭状态下不发送 eWordTimeUpdated")

    -- 打开后：必须排在 CreateUserSC 之后、LoginGameRet 之前
    C.FEATURE.worldTimeOnLogin = true
    local res2 = send("game", C.cmd.GAME, GameMsg.eLoginGameReq, req)
    -- 注意：这两处下标必须分开存，之前共用一个变量导致断言恒假（2026-12-07 修正）
    local idx_ut, idx_ret, cu
    for i, f in ipairs(res2) do
        -- 必须同时比 cmdID：城堡 CastlePartSC 的 subID 也是 1000（不同模块），只比 subID 会被覆盖
        if f.cmdID == C.cmd.THING and f.subID == ThingMsg.eCreateUserSC then cu = i end
        if f.cmdID == C.cmd.THING and f.subID == ThingMsg.eWordTimeUpdated then idx_ut = i end
        if f.cmdID == C.cmd.GAME and f.subID == GameMsg.eLoginGameRet then idx_ret = i end
    end
    env.ok(idx_ut ~= nil, "打开后含 eWordTimeUpdated")
    env.ok(cu ~= nil and idx_ut > cu, "eWordTimeUpdated 晚于 CreateUserSC（链路要读 GameApp.user_）")
    env.ok(idx_ut < idx_ret, "eWordTimeUpdated 早于 LoginGameRet")
    local wm
    for _, f in ipairs(res2) do
        if f.subID == ThingMsg.eWordTimeUpdated then wm = f.msg end
    end
    env.ok(wm ~= nil and wm.wordTime > 0, "wordTime > 0")
    C.FEATURE.worldTimeOnLogin = false   -- 还原
end

--------------------------------------------------------------------------------
-- 世界层：地图点必须带 triggerId（否则客户端 MapPointsView 不画这个点）
--------------------------------------------------------------------------------
do
    local world = require "logic.world"
    -- 注入最小 TriggersConfig：真机上它已由 cfg/allconfigs 加载，这里只验算法
    _G.TriggersConfig = {
        getAll = function()
            return {
                [100090] = { id = 100090, param1 = 100, type = 2 },  -- 城市点 100
                [101001] = { id = 101001, param1 = 101, type = 1 },  -- 战斗点 101
                [101005] = { id = 101005, param1 = 101, type = 1 },  -- 同点多条 → 取最小 id
            }
        end,
    }
    env.eq(world.triggerForPoint(100, 0), 100090, "城市点 100 → 城市触发器 100090")
    env.eq(world.triggerForPoint(101, 1), 101001, "战斗点 101 → 战斗触发器 101001（同点取最小 id）")
    env.eq(world.triggerForPoint(999, 1), 0, "没有触发器的点返回 0")
    _G.TriggersConfig = nil
end

os.exit(env.finish("M1 登录→建角色→主界面"))
