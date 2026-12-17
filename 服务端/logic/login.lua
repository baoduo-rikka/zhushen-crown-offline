--------------------------------------------------------------------------------
-- login.lua —— M1：登录握手 → 建角色 → 进主界面
--
-- 全链路依据（客户端代码，逐条给行号）：
--
-- ① LoginReq -> LoginRet
--    LoginNetState.dec:79-132 LoginRet
--      :83  errCode ~= eErrOK 就弹提示并 INITGAME_WAITING（卡住）
--      :84-91 errCode == eErrAssignedServer 时读 qInfo.pos（>0 走排队提示）
--      :92-110 errCode == eErrInvalidClientVer 时读 ret.version
--      :116-117 Account.userID = qInfo.userId ; Account.token = qInfo.userToken
--      :119-130 ret.platform / ret.name / ret.pass（第三方账号，离线版留空）
--      :131 self.owner_:GetServerListReq()
--    字段（LoginMsg_pb.dec）：errCode(req,enum) errDescription(req,string)
--      qInfo(req,QueueInfo) name/pass/platform/version(opt,string)
--
-- ② GetServerListReq -> GetServerListRet
--    LoginNetState.dec:172-188
--      :182-184 CONNECTS.gameServer.serverName/serverAddr/serverPort = ...
--      :187 setState(CONNECTS.LoginGameState)
--    字段：errCode(req) errDescription(req) serverName(req) serverAddr(req) serverPort(req,int32)
--
-- ③ LoginGameReq -> [CreateUserMsgSC] -> [CreateActorMsgSC] -> LoginGameRet
--    GameController.dec:211-223 LoginGameReq 发 token/usrId/msgIdx/language/clientVer/age/deviceId
--    RunGameState.dec:726-796 LoginGameRet
--      :745-749  **GameApp.user_ 必须已存在**，否则弹 sock_connect_error 并 return（卡住）
--                → 所以 CreateUserMsgSC 必须先于 LoginGameRet 下发
--      :755-761  actorUid > 0 → EventID.ROLE_CREATE(uid) → CreateRoleWnd 显示
--                （needIdCard>0 时改为 GameApp.createRoleUID，等实名窗口关闭后再发）
--      :762-774  actorUid == 0 → 直接显示 MainWnd + ENTER_GAME + 启动心跳
--      :770-772  battle == 0 才发 ENTER_GAME
--      :783-786  needIdCard>0 → 弹实名窗
--      :788-793  phone 为空 → LOGIN_GAME_NOT_BIND_PHONE 事件
--
-- ④ 建角色三连
--    RoleNameReq  -> RoleNameRet{name}      RunGameState.dec:654-658
--    RoleDescentReq -> RoleDescentRet{uid}  RunGameState.dec:660-664
--                    （该 uid 的角色必须已通过 CreateActorMsgSC 下发：
--                      CreateRoleWnd.dec:236-240 立刻 getThing(uid) 并读 PROP_NAME）
--    CreateRoleReq -> CreateRoleRet{errCode,errDescription}
--                    RunGameState.dec:633-652，成功则显示 MainWnd + ENTER_GAME
--
-- ⑤ HeartBeat
--    NetChecker.dec:13-23 每 3 秒发一次，heart 从 0 递增
--    RunGameState.dec:37-46 的消息表里 **没有** eHeartBeat 的响应 handler
--    NetChecker.dec:70-93 断线重连只在 controller_:isConnect() 为 false 时触发；
--    离线版 LocalSocket 一直保持 self.sock 非 nil → 不会触发重连。
--    => 心跳**不需要**服务端回包。这里仍然登记 handler 以便统计与将来扩展。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C = require "logic.const"
local Thing = require "logic.thing"

local M = {}

local L, G, E = C.pb.Login, C.pb.Game, C.pb.Err

--------------------------------------------------------------------------------
-- 小工具
--------------------------------------------------------------------------------

local function ok_ret(modName, clsName)
    local ret = pbwrap.new(modName, clsName)
    ret.errCode = E.eErrOK
    ret.errDescription = ""
    return ret
end

-- 随机角色名（离线版本地生成，玩家可在建角色界面改名）
local SURNAME = { "艾", "洛", "卡", "雷", "米", "诺", "塞", "泰", "维", "伊", "奥", "德" }
local GIVEN = { "尔文", "德森", "丽娅", "洛特", "安卡", "希尔", "穆斯", "琳娜", "格文", "托雷" }
local name_seq = 0

function M.randomName()
    name_seq = name_seq + 1
    local s = SURNAME[(name_seq * 7) % #SURNAME + 1]
    local g = GIVEN[(name_seq * 3) % #GIVEN + 1]
    return s .. g
end

--------------------------------------------------------------------------------
-- ① 登录
--------------------------------------------------------------------------------
function M.loginReq(ctx, req)
    local store = ctx.store
    store.account = store.account or {}
    store.account.userId = store.account.userId or 1
    store.account.token = store.account.token or C.OFFLINE.token
    store.account.serverId = store.account.serverId or 1

    local ret = pbwrap.new("LoginMsg_pb", "LoginRet")
    ret.errCode = E.eErrOK
    ret.errDescription = ""

    -- qInfo 是 required 的嵌套消息。**只能懒创建后逐字段写**：
    --   protobuf.dec:367-370 对 composite 字段的 setter 恒定报错
    --   （`ret.qInfo = QueueInfo()` 会抛 "Assignment not allowed to composite field"）
    local qi = pbwrap.nested(ret, "qInfo")
    qi.userId = store.account.userId
    qi.userToken = store.account.token
    qi.pos = 0                            -- LoginNetState.dec:85/138：>0 会走排队分支
    qi.serverId = store.account.serverId
    qi.startTime = 0

    -- 第三方账号信息留空（LoginNetState.dec:121 要求 platform 与 name 同时非空才处理）
    ret.platform = ""
    ret.name = ""
    ret.pass = ""

    ctx.respond(C.cmd.LOGIN, L.eLoginRet, ret)
end

--------------------------------------------------------------------------------
-- ② 服务器列表
--------------------------------------------------------------------------------
function M.getServerListReq(ctx, req)
    local ret = ok_ret("LoginMsg_pb", "GetServerListRet")
    -- 三项都是 required（否则 LoginNetState.dec:182-184 拿到空串/0）。
    -- serverAddr/port 不会被真正使用（离线版 Controller.connect 被替换），
    -- 但必须是合法非空值，避免客户端拼 URL 时出错。
    ret.serverName = C.OFFLINE.serverName
    ret.serverAddr = C.OFFLINE.serverAddr
    ret.serverPort = C.OFFLINE.serverPort
    ctx.respond(C.cmd.LOGIN, L.eGetServerListRet, ret)
end

--------------------------------------------------------------------------------
-- ③-b 登录后补发：编队
--
-- 为什么需要单独一趟：CreateActorGroupSC 只被 RunGameState 注册
-- （app/net/RunGameState.luac:79-81），登录响应期间发出的同名字帧会被
-- LoginGameState 的消息表丢弃。所以登录时只记 pending，等客户端真的进了
-- 游戏（第一个 3003 请求）再补发。
--------------------------------------------------------------------------------
function M.flushPendingGroups(ctx, store)
    local p = store and store.pending
    if not p then return nil end
    -- 任务补发条件：只认本次登录显式标记（loginGameReq 置 taskPending，flush 后清掉）。
    -- 【不要】把 store.task 是否有槽位当条件 —— 那样每次心跳 flush 都会再发一帧
    -- SyncTaskDetailSC（wantFlush 在 heartbeats>=2 后每拍都成立），刷帧没意义。
    local hasTask = p.taskPending and true or false
    if not (p.actorGroupsPending or p.castlePending or p.prestigePending
            or p.mercenaryPending or p.goodsPending or hasTask) then
        return nil
    end
    local ThingMod = require "logic.thing"
    local ids = p.actorGroupDbIds or {}
    -- 只下发非零 uid：客户端 ActorGroup.actors_ 会被 UI 直接遍历，
    -- 塞 0 会让 getName(0) 拿到空对象（真机上表现为队伍里出现 NULL 项）。
    local battle = {}
    for i = 1, #ids do
        if (ids[i] or 0) > 0 then battle[#battle + 1] = ids[i] end
    end
    local needGroups = p.actorGroupsPending and true or false
    p.actorGroupsPending = nil

    local frames = {}
    -- 【角色本体也要延后】理由同编队：eCreateActorSC / eActorPartSC 只在
    -- RunGameState 注册（app/net/RunGameState.luac:50/56），登录响应期间
    -- 发出的同名字帧会被 LoginGameState 丢弃 —— 真机实测：ActorPart 里有
    -- uid=2，但 thingTable_ 里只有 User（CreateActor 帧被丢），于是战斗结算
    -- 拿不到角色、角色页队伍全空。
    local uids = p.actorUids
    if uids and #uids > 0 then
        p.actorUids = nil
        local pbwrap = require "logic.pbwrap"
        for _, uid in ipairs(uids) do
            local actor = store.actors and store.actors[uid]
            if actor then
                frames[#frames + 1] = {
                    cmdID = C.cmd.THING, subID = C.pb.Thing.eCreateActorSC,
                    msg = ThingMod.buildActorMsgSC(store, actor),
                }
                -- 【头像/立绘】UnitActorItem 画头像读的是角色的"外观部件"
                --   （descent partIDs），只有 CreateActor 帧时头像与战斗小人都是空白
                --   ——真机表现为队伍六格只有主角有脸、其余 5 格空框。
                --   主角的原因是建号流程里 Descent.emitForActor 已经发过部件；
                --   家族成员走这条补发路径，必须同样补一份。
                if actor.kind == "family" then
                    -- 注意：本函数的 ctx 是心跳侧的轻量上下文，没有 respond；
                    -- Descent.emitForActor 需要能发帧，这里给一个只收集帧的代理。
                    local proxy = {
                        respond = function(cmd, sub, msg)
                            frames[#frames + 1] = { cmdID = cmd, subID = sub, msg = msg }
                        end,
                    }
                    require("logic.descent").emitForActor(proxy, store, actor)
                end
            end
        end
        local ap = pbwrap.new("ThingMsg_pb", "ActorPartSC")
        ap.master = (store.user and store.user.uid) or 0
        ap.op = 0
        for _, uid in ipairs(uids) do ap.uids:append(uid) end
        frames[#frames + 1] = {
            cmdID = C.cmd.THING, subID = C.pb.Thing.eActorPartSC, msg = ap,
        }
        print("[ACTORDBG] 进游戏后补发角色 " .. #uids .. " 个: "
            .. table.concat(uids, ","))
    end

    -- 【技能】CreateActorSC 里不带技能；ThingFactory:SkillsSC 才 addSkill →
    --   SkillPart.skillIds_。教官模板带 50204/50402，不补这一针的话
    --   TeachSkillCtrl:onChoiceTeacher 的 `table_nums(getAllSkillIds()) > 1`
    --   恒假 → 传授页选不出教师；ChoiceTeachSkillWnd 技能列表也是空的。
    --   必须排在 CreateActorSC 之后（handler 里 getThing(uid) 要能取到角色）；
    --   这里独立于 uids 列表，遍历 store.actors（任何有技能的角色都补）。
    do
        local pbwrap2 = require "logic.pbwrap"
        local skeys = {}
        local okG, growthMod = pcall(require, "logic.growth")
        for uid, actor in pairs(store.actors or {}) do
            if type(actor) == "table" and (
                    (type(actor.skills) == "table" and #actor.skills > 0)
                    or (okG and type(growthMod) == "table" and type(growthMod.needsSkillsFlush) == "function"
                        and growthMod.needsSkillsFlush(actor))) then
                skeys[#skeys + 1] = uid
            end
        end
        table.sort(skeys)
        for _, uid in ipairs(skeys) do
            local actor = store.actors[uid]
            local sk = pbwrap2.new("ThingMsg_pb", "SkillsSC")
            sk.uid = uid
            pbwrap2.fillRepeated(sk, "skills", actor.skills or {})
            pbwrap2.fillRepeated(sk, "slots", actor.slots or {})
            sk.skillId = tonumber(actor.skillId) or 0
            sk.adSkillId = tonumber(actor.adSkillId) or 0
            frames[#frames + 1] = {
                cmdID = C.cmd.THING, subID = C.pb.Thing.eSkillsSC, msg = sk,
            }
            print("[ACTORDBG] 补发技能 uid=" .. tostring(uid) .. " n=" .. #(actor.skills or {}))
        end
    end

    print("[ACTORDBG] 进游戏后补发编队: " .. table.concat(battle, ","))
    if needGroups then
        -- 0 战斗组 / 4 先祖组：玩家没手动编过队时用全体角色 uid 垫底（v1 兼容行为）；
        -- 编过队（CreateActorGroupCS 存进 store.actorGroups[0]）则以玩家保存的为准。
        local groups = ThingMod.actorGroups(store)
        local function pick(gid, fallback)
            local g = groups[gid]
            if type(g) == "table" and type(g.actors) == "table" then
                local any = false
                for _, v in ipairs(g.actors) do if (tonumber(v) or 0) > 0 then any = true end end
                if any then return g.actors, g.name or "" end
            end
            return fallback, nil
        end
        -- 【v3】队伍只有 6 格：默认战斗组只垫前 6 人。剩下 3 人不在任何组里
        --   （findInGroup → -1），满足学校「≥20 岁 未出战」的候补教师筛选；
        --   9 个全塞进组 0 的话选教师永远「没有符合条件的教师」。
        local teamSlots = (C.OFFLINE and C.OFFLINE.teamSlots) or 6
        local battleDefault = {}
        for i = 1, math.min(#battle, teamSlots) do battleDefault[i] = battle[i] end
        local g0, n0 = pick(0, battleDefault)
        local g4, n4 = pick(4, battle)
        frames[#frames + 1] = { cmdID = C.cmd.THING,
            subID = C.pb.Thing.eCreateActorGroupCSC,
            msg = ThingMod.buildActorGroupSC(store, 0, g0, n0 or "队伍") }
        frames[#frames + 1] = { cmdID = C.cmd.THING,
            subID = C.pb.Thing.eCreateActorGroupCSC,
            msg = ThingMod.buildActorGroupSC(store, 4, g4, n4 or "先祖") }
        -- 其余自建组（如 17 候补教师队列）：有存才发
        for gid, g in pairs(groups) do
            if gid ~= 0 and gid ~= 4 and type(g) == "table" then
                local ids = g.actors or {}
                local any = false
                for _, v in ipairs(ids) do if (tonumber(v) or 0) > 0 then any = true end end
                if any then
                    frames[#frames + 1] = { cmdID = C.cmd.THING,
                        subID = C.pb.Thing.eCreateActorGroupCSC,
                        msg = ThingMod.buildActorGroupSC(store, gid, ids, g.name or "") }
                    print("[GROUPB] 登录补发组 " .. tostring(gid))
                end
            end
        end
        -- v3：训练所编组 —— 1 学校教师 / 3 学校学生 / 2 历练队伍。
        --   ActorPart:hasTeacher() 只认组 1（有 >0 的 uid）；学校「选学生 / 重点培养 /
        --   EditTeam」先判 hasTeacher()，不补发就一直提示「请先选择教师」。
        --   组 2 供 PracticeView:updateActors 用 getAllTeamActors(2) 去重。
        local okC, CastleMod = pcall(require, "logic.castle")
        if okC and type(CastleMod) == "table"
            and type(CastleMod.trainGroupSpecs) == "function" then
            for _, sp in ipairs(CastleMod.trainGroupSpecs(store)) do
                frames[#frames + 1] = { cmdID = C.cmd.THING,
                    subID = C.pb.Thing.eCreateActorGroupCSC,
                    msg = ThingMod.buildActorGroupSC(store, sp.gid, sp.ids, sp.name) }
            end
            print("[GROUPB] 登录补发训练所编组 1/3/2")
        end
    end

    -- 城堡：eCastlePartSC 只被 RunGameState 的 castleMsg 表注册
    -- （RunGameState.luac:319），登录期发等于丢。
    if p.castlePending then
        p.castlePending = nil
        frames[#frames + 1] = {
            cmdID = C.cmd.CASTLE, subID = C.pb.Castle.eCastlePartSC,
            msg = require("logic.part").buildCastlePartSC(store),
        }
        print("[ACTORDBG] 进游戏后补发 CastlePartSC")
    end

    -- 声望：ePrestigePartSC(1049) 同样只挂在 RunGameState 的 thingMsg 表上
    --   （app/net/RunGameState.dec:95），登录响应里发会被丢弃。
    if p.prestigePending then
        p.prestigePending = nil
        -- v3：走 task.buildPrestigePartSC —— 在 part.buildPrestigePartSC 基础上套用
        -- store.task.prestige[21]=3200（主线完成解锁点金工坊），否则重登后声望 21
        -- 掉回 800（1 级），城堡点金工坊又显示"声望不足"（文档/v3/task-mainline.md §4.3）。
        local prestigeMsg
        local okT, taskMod = pcall(require, "logic.task")
        if okT and type(taskMod) == "table"
            and type(taskMod.buildPrestigePartSC) == "function" then
            local okB, m = pcall(taskMod.buildPrestigePartSC, store)
            if okB then prestigeMsg = m end
        end
        if not prestigeMsg then
            prestigeMsg = require("logic.part").buildPrestigePartSC(store)
        end
        frames[#frames + 1] = {
            cmdID = C.cmd.THING, subID = C.pb.Thing.ePrestigePartSC,
            msg = prestigeMsg,
        }
        print("[ACTORDBG] 进游戏后补发 PrestigePartSC")
    end

    -- 背包道具：eCreateGoodsSC / ePackageAddItemSC 同样只挂在 RunGameState
    -- 的消息表上（RunGameState.dec 注册），登录期发会被 LoginGameState 丢掉。
    -- store.things 里 kind=="goods" 的记录按 uid 升序补 CreateGoodsSC，
    -- 再用一帧 PackageAddItemSC 统一装包（帧构造复用 battle.buildGoodsFrames）。
    if p.goodsPending then
        p.goodsPending = nil
        local list = {}
        for _, t in pairs(store.things or {}) do
            if type(t) == "table" and t.uid and t.goodsId
                and (t.kind == nil or t.kind == "goods") then
                list[#list + 1] = t
            end
        end
        table.sort(list, function(a, b) return (a.uid or 0) < (b.uid or 0) end)
        if #list > 0 then
            local okB, battleMod = pcall(require, "logic.battle")
            if okB and battleMod and type(battleMod.buildGoodsFrames) == "function" then
                for _, f in ipairs(battleMod.buildGoodsFrames(list)) do
                    -- 只取 CreateGoodsSC：物品实体建好后统一走下面的 PackageSC。
                    -- 不能再提前发 PackageAddItemSC —— PackagePart:init() 只在
                    -- PackageSC 里调用，提前 addItem 会让 equipments_/items_ 仍为 nil，
                    -- 真机登录补包时触发 listener(dataarrive) 抛错并丢掉整个背包。
                    if f.subID ~= C.pb.Thing.ePackageAddItemSC then
                        frames[#frames + 1] = f
                    end
                end
            end
        end
        -- 无论背包是否为空都发一帧 PackageSC：它负责 PackagePart:init()，
        -- 空包也必须初始化，否则第一次获得道具/战利品时仍会崩在 nil 索引。
        local pkg = require("logic.pbwrap").new("ThingMsg_pb", "PackageSC")
        local itemUids = {}
        for _, t in ipairs(list) do itemUids[#itemUids + 1] = t.uid end
        require("logic.pbwrap").fillRepeated(pkg, "items", itemUids)
        frames[#frames + 1] = {
            cmdID = C.cmd.THING, subID = C.pb.Thing.ePackageSC, msg = pkg,
        }
        print("[ACTORDBG] 进游戏后补发背包 PackageSC，道具 " .. #list .. " 件")
        -- 装备栏与丹药状态必须排在 PackageSC 之后：PackageSC 才初始化
        -- PackagePart.items_/equipments_，且角色的装备/状态同样属于 RunGameState。
        local okInv, invMod = pcall(require, "logic.inventory")
        if okInv and type(invMod) == "table" and type(invMod.buildLoginFrames) == "function" then
            local okIF, invFrames = pcall(invMod.buildLoginFrames, store)
            if okIF and type(invFrames) == "table" then
                for _, f in ipairs(invFrames) do
                    frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
                end
                print("[INVDBG] 进游戏后补发装备/状态 " .. #invFrames .. " 帧")
            else
                print("[INVDBG] buildLoginFrames 失败: " .. tostring(invFrames))
            end
        else
            print("[INVDBG] inventory 模块不可用: " .. tostring(okInv and invMod or okInv))
        end
        -- v6 装备工坊登录补发（必须排在 PackageSC 之后）：WorkSkillPartSC(公式解锁) /
        -- 带 params+affixes 的 CreateGoodsSC（强化/洗练后的装备实例数据）/ 符文同步。
        -- 见 文档/v6/workskill.md §8.2；出错只打印不影响其它补发。
        do
            local okWS, wsMod = pcall(require, "logic.workskill")
            if okWS and type(wsMod) == "table" and type(wsMod.buildLoginFrames) == "function" then
                local okF, wf = pcall(wsMod.buildLoginFrames, store)
                if okF and type(wf) == "table" then
                    for _, f in ipairs(wf) do
                        frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
                    end
                    if #wf > 0 then print("[WORKSKILLDBG] 进游戏后补发工坊数据 " .. #wf .. " 帧") end
                elseif not okF then
                    print("[WORKSKILLDBG] buildLoginFrames 失败: " .. tostring(wf))
                end
            end
        end
    end

    -- 佣兵团：eMercenaryPartSC(7000/1000) 同样只挂在 RunGameState
    --   （app/net/RunGameState.dec:431），登录期发会被 LoginGameState 丢掉。
    if p.mercenaryPending then
        p.mercenaryPending = nil
        frames[#frames + 1] = {
            cmdID = C.cmd.MERCENARY, subID = C.pb.Mercenary.eMercenaryPartSC,
            msg = require("logic.mercenary").buildPartSC(store),
        }
        -- 头部名字/旗/徽走的是 User 属性 242/252/262，不在登录下发的
        -- 属性整段区间里（242 在 dense 区间 [243,..) 之外，是字符串）。
        -- 不补这一针，重启后窗口头部回落成默认「自由佣兵团」，
        -- 明明存档里存的是改过的名字 —— 真机就是这么复现的。
        require("logic.mercenary").pushUserFlagFrames({
            store = store,
            respond = function(cmd, sub, msg)
                frames[#frames + 1] = { cmdID = cmd, subID = sub, msg = msg }
            end,
        })
        print("[ACTORDBG] 进游戏后补发 MercenaryPartSC + 名字/旗/徽属性")
    end

    -- 任务槽位（v3）：进游戏后立刻补一帧 SyncTaskDetailSC，让 TaskPart.trunkTask_/
    -- branchTask_ 就绪；否则不打开任务栏直接进城堡时 trunkTask_ 为 nil，
    -- isEndTask2() 恒 false，点金工坊仍显示"通关主线任务"（文档/v3/task-mainline.md §4.3）。
    if hasTask then
        p.taskPending = nil
        local okT, taskMod = pcall(require, "logic.task")
        if okT and type(taskMod) == "table" and type(taskMod.loginFrames) == "function" then
            local okF, tframes = pcall(taskMod.loginFrames, store)
            if okF and type(tframes) == "table" then
                for _, f in ipairs(tframes) do
                    frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
                end
                print("[ACTORDBG] 进游戏后补发 SyncTaskDetailSC  " .. #tframes .. " 帧")
            else
                print("[TASKDBG] loginFrames 失败: " .. tostring(tframes))
            end
        end
    end

    -- 婚配/生育：进游戏后补算世界时间并补发已出生但尚未送达的通知。
    -- 注意这里必须把帧收集到 frames 里；flush 的 ctx 是外层轻量上下文，没有 respond。
    do
        local okM, marriage = pcall(require, "logic.marriage")
        if okM and type(marriage) == "table" and type(marriage.onLogin) == "function"
                and type(store.family) == "table" then
            local proxy = {
                role = "game", store = store,
                store_dirty = function()
                    if ctx and type(ctx.store_dirty) == "function" then ctx.store_dirty() end
                end,
                respond = function(cmd, sub, msg)
                    if msg ~= nil then
                        frames[#frames + 1] = { cmdID = cmd, subID = sub, msg = msg }
                    end
                end,
            }
            local okF, info = pcall(marriage.onLogin, store, proxy)
            if not okF then
                print("[FAMILYDBG] onLogin 失败: " .. tostring(info))
            end
        end
    end

    -- 社交/邮件：首次登录种入离线欢迎信与启程礼，之后只读统计未读红点并补发。
    do
        local okS, socialMod = pcall(require, "logic.social")
        if okS and type(socialMod) == "table" then
            if type(socialMod.ensureSeed) == "function" then
                local okSeed, seedErr = pcall(socialMod.ensureSeed, store)
                if not okSeed then print("[MAILDBG] ensureSeed 失败: " .. tostring(seedErr)) end
            end
            if type(socialMod.loginFrames) == "function" then
                local okL, mf = pcall(socialMod.loginFrames, store)
                if okL and type(mf) == "table" then
                    for _, f in ipairs(mf) do
                        frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
                    end
                elseif not okL then
                    print("[MAILDBG] loginFrames 失败: " .. tostring(mf))
                end
            end
        end
    end

    -- 成就：只在新会话首次可靠补发（地图请求或第二拍心跳触发的 flush）时
    -- 推进/刷新一次并补 AchievementPartSC；否则只打开成就窗的客户端没有 PartDB。
    if not p.achPushed then
        local okA, ach = pcall(require, "logic.achievement")
        if okA and type(ach) == "table" and type(ach.onEnter) == "function" then
            local sentAch = false
            local proxy = {
                role = "game", store = store,
                store_dirty = function()
                    if ctx and type(ctx.store_dirty) == "function" then ctx.store_dirty() end
                end,
                respond = function(cmd, sub, msg)
                    if msg ~= nil then
                        sentAch = true
                        frames[#frames + 1] = { cmdID = cmd, subID = sub, msg = msg }
                    end
                end,
            }
            local okE, info = pcall(ach.onEnter, proxy, store)
            if okE then
                p.achPushed = sentAch
                if sentAch then print("[ACHDBG] 进游戏后补发 AchievementPartSC") end
            else
                print("[ACHDBG] onEnter 失败: " .. tostring(info))
            end
        end
    end
    -- v6 理发师 BarberPartSC（每会话只补发一次；同 CreateActor* 只在 RunGameState 注册）
    do
        local okSv, sv = pcall(require, "logic.services")
        if okSv and type(sv) == "table" and type(sv.loginFrames) == "function" then
            local okSf, sf = pcall(sv.loginFrames, store)
            if okSf and type(sf) == "table" then
                for _, f in ipairs(sf) do
                    frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
                end
                if #sf > 0 then print("[SERVICEDBG] 进游戏后补发 BarberPartSC") end
            elseif not okSf then
                print("[SERVICEDBG] loginFrames 失败: " .. tostring(sf))
            end
        end
    end
    -- v7 神殿/神血首包：WishPartSC + SynGodListSC（RunGameState 才注册）
    local okT, temple = pcall(require, "logic.temple")
    if okT and type(temple) == "table" and type(temple.loginFrames) == "function" then
        local okTF, tf = pcall(temple.loginFrames, store)
        if okTF and type(tf) == "table" then
            for _, f in ipairs(tf) do frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg } end
        elseif not okTF then
            print("[TEMPLEDBG] loginFrames 失败: " .. tostring(tf))
        end
    end
    return frames
end

--------------------------------------------------------------------------------
-- ③ 登录游戏服
--------------------------------------------------------------------------------
function M.loginGameReq(ctx, req)
    -- 登录响应当前这批帧仍在 LoginGameState 消息表下派发，期间不要做
    -- "进游戏后补发"（见 M.flushPendingGroups 注释）。
    if ctx.store then
        ctx.store.pending = ctx.store.pending or {}
        ctx.store.pending.loginInFlight = true
        -- 成就 Part 推送是“每会话一次”的进游戏补发，不能跨登录复用。
        ctx.store.pending.achPushed = nil
        -- v6 理发师：重置会话级 BarberPartSC 补发标记（同进程重登必须再发一次）
        pcall(function() require("logic.services").onLoginGame(store) end)
        -- v6 竞技场：清掉杀进程/断线残留的战斗会话，避免首拍心跳补发一张过期结算窗
        -- （见 文档/v6/arena.md §6.3；与普通战斗残留机制一致，这里只对 arena 做隔离清理）
        if type(ctx.store.battle) == "table" and ctx.store.battle.kind == "arena" then
            ctx.store.battle = nil
        end
        if type(ctx.store.arena) == "table" and ctx.store.arena.active ~= nil then
            ctx.store.arena.active = nil
        end
    end
    local store = ctx.store
    local ThingMod = require "logic.thing"
    local Descent = require "logic.descent"
    -- 本响应内已经下发过 CreateActorMsgSC 的 uid（避免重复建同一角色）
    local sentActorUids = {}

    -- 3a. 先建/取 User（必须在 LoginGameRet 之前到达客户端，见文件头 ③ 依据）
    local user = ThingMod.ensureUser(store)

    -- 3a-1. 【顺序修正】自动建号时先把角色建出来，再发 CreateUserSC。
    --   原因：CreateUserMsgSC 里要带 USER_PROP_CAPTAIN（`MercenaryWnd.dec:518` 的
    --   团长头像靠它取 getActorByDbID(CAPTAIN)），而团长 id 只能从 store.actors
    --   里拿。原实现先 respond(CreateUserSC) 后建角色 → CAPTAIN 永远是 0 →
    --   佣兵团页「当前团长 NULL / 年龄 0」（真机 shots/merc4.png、merc5.png）。
    --   commitRole 只改内存不发帧（thing.lua:299-315），因此提前调用安全。
    local preRole = nil
    if not (store.role and store.role.created) and C.OFFLINE.autoCreateRole then
        local preName = (store.pending and store.pending.roleName)
            or C.OFFLINE.defaultRoleName
        preRole = ThingMod.commitRole(store, preName)
    end

    -- 3a-2. 补足离线家族角色（主角 1 + 先祖 5），否则角色页队伍六格只有 1 格有头像、
    --   编队页没有可编入的人。必须在收集 actorUids 之前建好，才会随登录批次下发。
    --   【只在自动建号模式生效】建角色流程（actorUid>0，客户端要弹建角色窗）
    --   必须保持"一个临时血统角色"的帧序，否则 CreateRoleWnd 的首帧断言会错位
    --   （真机/单测 M1 都是靠 res[1]=CreateActorSC 定位的）。
    --   【v3】家族 8 人（共 9 个角色）：队伍只有 6 个槽位（C.OFFLINE.teamSlots），
    --   多出来的 3 人 findInGroup 返回 -1 → 满足学校「≥20 岁 未出战」的候补教师筛选。
    if C.OFFLINE.autoCreateRole then
        -- v3：10 人 = 前 8 个先祖（战斗/候补）+ 教官（30 级/轻步兵/两技能）+ 学徒（10 岁/未成年）
        --   多出来的两人支撑训练所「历练 / 传授 / 学校」的筛选条件（见 thing.lua FAMILY_NAMES）。
        ThingMod.ensureFamily(store, 10)
        -- v6 炼金队（组 13）：AlchemyRoomWnd 提交要求组内有人，否则确定按钮灰。
        -- ensureAlchemistGroup 只补 store.actorGroups[13]，随登录编队补发（flushPendingGroups）。
        pcall(function() require("logic.alchemy").ensureAlchemistGroup(store, 1) end)
        -- v7 神殿/先祖：建两位真实死亡先祖，供 AncestorsWnd 的 getAncestor() 筛选
        pcall(function()
            local temple = require("logic.temple")
            temple.ensure(store)
            temple.seedAncestors(store)
        end)
        -- v7 庄园/工坊：初始农场/食品加工厂 Lv1 + 护卫/劳工编组
        pcall(function()
            local manor = require("logic.manor")
            manor.ensure(store)
            manor.seedGroups(store)
        end)
    end

    ctx.respond(C.cmd.THING, C.pb.Thing.eCreateUserSC, ThingMod.buildUserMsgSC(store))

    -- 3b. 决定 actorUid
    --     未建角色 -> 下发临时血统角色，actorUid 指向它，客户端弹建角色窗口
    --     已建角色 -> actorUid = 0，客户端直接进主界面
    --                 （RunGameState.dec:756/762 的分支语义）
    --
    --   【必须同时下发 GetDescentSC】CreateRoleWnd.dec:243-245 会立刻
    --   `ipairs(descent:getPartIDs())`，而 DescentPart 只有 setPartIDs 被调用过
    --   才有非 nil 的 partIDs_（part/descent.dec:8-10）。少这一帧客户端必崩。
    local actorUid = 0
    if not (store.role and store.role.created) and C.OFFLINE.autoCreateRole then
        -- 【离线自动建号】直接落到"已有角色"分支，客户端不会弹建角色界面。
        --   commitRole 内部会：建 Actor、写 store.role.uid/created、下发 CreateActorSC。
        --   （自动建号时角色已在 3a-1 提前建好，这里直接复用，不再二次 commitRole）
        local name = (store.pending and store.pending.roleName)
            or C.OFFLINE.defaultRoleName
        local actor = preRole or ThingMod.commitRole(store, name)
        sentActorUids[actor.uid] = true
        Descent.emitForActor(ctx, store, actor)
        actorUid = 0
    elseif not (store.role and store.role.created) then
        local actor = ThingMod.ensureDescentActor(store)
        sentActorUids[actor.uid] = true
        Descent.emitForActor(ctx, store, actor)
        actorUid = actor.uid
    else
        local role = store.actors[store.role.uid]
        if role then
            Descent.emitForActor(ctx, store, role)
        end
    end

    -- 3b-2. 下发角色本体（CreateActorMsgSC）+ 用户-角色索引（ActorPartSC）
    --   【为什么必须有】客户端「队伍」列表来自用户 ActorPart 的 uids_
    --   （thingfactory.luac:167-186 ActorPartSC -> actorPart:addActor(uid)），
    --   而队伍列表为空会连带导致：角色页显示「没有可加入编队的先祖」、
    --   商店货架为空（ShopEquipList:setActor 拿不到角色就无法过滤可穿装备）。
    --   实测 2.1.36：只发 User/Data/Story/Resource/Pvp/Castle 时角色页全空。
    --   【顺序】CreateActorMsgSC 必须在 ActorPartSC 之前，客户端 addActor 时
    --   要能从 thingTable_ 里取到该 uid（thingfactory.luac:167 起）。
    do
        local uids = {}
        for uid in pairs(store.actors or {}) do uids[#uids + 1] = uid end
        table.sort(uids)
        if actorUid > 0 then
            -- 建角色流程：CreateRoleWnd 立刻要读该 uid 的 Actor 与血统部件，
            -- 必须同批下发（这条路径本来就随 LoginGameState 派发，见测试 M1）。
            for _, uid in ipairs(uids) do
                if not sentActorUids[uid] then
                    ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorSC,
                        ThingMod.buildActorMsgSC(store, store.actors[uid]))
                end
            end
            if #uids > 0 then
                local ap = pbwrap.new("ThingMsg_pb", "ActorPartSC")
                ap.master = (store.user and store.user.uid) or 0
                ap.op = 0
                for _, uid in ipairs(uids) do ap.uids:append(uid) end
                ctx.respond(C.cmd.THING, C.pb.Thing.eActorPartSC, ap)
            end
        else
            -- 已建角色直接进主界面：eCreateActorSC / eActorPartSC 只在
            -- RunGameState 注册（RunGameState.luac:50/56），登录响应期间发出
            -- 会被 LoginGameState 丢弃（真机实测 thingTable_ 里只剩 User），
            -- 统一记 pending，由 M.flushPendingGroups 在进游戏后补发。
            store.pending = store.pending or {}
            store.pending.actorUids = uids
        end
        store.pending = store.pending or {}
        store.pending.actorGroupsPending = true
        store.pending.prestigePending = true
        -- v3 任务槽位：每次登录都补发 SyncTaskDetailSC（flushPendingGroups 末尾）
        store.pending.taskPending = true
        -- 背包里的道具（商店买/战斗掉/任务给的）也要在进游戏后补发 CreateGoodsSC，
        -- 否则同 CreateActorSC 一样会被 LoginGameState 丢掉（见 flushPendingGroups）。
        store.pending.goodsPending = true
        store.pending.actorGroupDbIds = {}
        for _, uid in ipairs(uids) do
            local a = store.actors[uid]
            store.pending.actorGroupDbIds[#store.pending.actorGroupDbIds + 1] =
                (a and a.props and a.props[C.prop.ACTOR_PROP_ACTORID]) or uid
        end
        print("[ACTORDBG] 角色 " .. #uids .. " 个"
            .. (actorUid > 0 and "同批下发" or "延后到进游戏后补发") .. ": "
            .. table.concat(uids, ","))
    end

    -- 3c. 世界时间同步（默认关闭，见 const.lua: M.FEATURE）
    --     位置：必须晚于 CreateUserSC（WorldTimeUpdated 链路会读 GameApp.user_），
    --     早于 LoginGameRet（让客户端在进游戏前就拿到时间）。
    if C.FEATURE.worldTimeOnLogin then
        ctx.respond(C.cmd.THING, C.pb.Thing.eWordTimeUpdated,
            require("logic.part").buildWorldTimeUpdated(store))
    end

    -- 3c-1. 离线补结算：上次下线到现在跨过的整年按年度结算资源（见 world.catchUp）。
    --       必须在 emitPartsInit 之前，补出来的资源才会随 ResourcePartSC 一起下发。
    pcall(function() require("logic.world").catchUp(store, nil) end)

    -- v6 精英职业转职消耗资源垫底（growth.jobCostResourceIds：913-921 勋章/20/22 等）：
    -- 离线没有对应产出/兑换链，不垫底时精英转职按钮恒灰（见 文档/v6/growth-elite.md §4.1）。
    pcall(function() require("logic.growth").seedJobResources(store, 999) end)

    -- v6 功能建筑种子：离线档默认只建城堡/市场/铁匠/佣兵/图书馆，训练所(8)与炼金工坊(13)
    -- 缺失时 ActorSetGrowthPerk / CastleAlchemy 会永远返回「建筑等级未解锁」。这里只补缺失项，
    -- 不覆盖玩家已建等级；让高阶成长与炼金入口在离线版直接可用。
    pcall(function()
        local castle = require("logic.castle").ensure(store)
        for _, id in ipairs({ 8, 13, 9 }) do
            if not castle.buildings[id] then castle.buildings[id] = { level = 1, upStartTime = 0 } end
        end
    end)

    -- v6 炼金材料垫底（见 文档/v6/alchemy.md §6）：只补缺失/已耗尽的 id，不动已有值；
    -- 【不要】放进 const.OFFLINE.startResources —— thing.ensureResources 会在
    -- 资源<=0 时按 startResources 自动回填 9999（测试/玩法会变成无限材料）。
    do
        store.resources = type(store.resources) == "table" and store.resources or {}
        local alchMats = { 87, 88, 89, 106, 107, 110, 113, 115, 123, 125 }
        for _, rid in ipairs(alchMats) do
            local r = store.resources[rid]
            local cur = type(r) == "table" and (tonumber(r.value) or 0) or tonumber(r) or 0
            if cur <= 0 then
                local gen, ly, cy = 0, 0, 0
                if type(r) == "table" then
                    gen = tonumber(r.gen) or 0; ly = tonumber(r.lastYear) or 0; cy = tonumber(r.curYear) or 0
                end
                store.resources[rid] = { value = 9999, gen = gen, lastYear = ly, curYear = cy }
            end
        end
    end

    -- v7 工坊/神血材料垫底：只补缺失/耗尽资源，保证配方/供奉可提交
    pcall(function() require("logic.manor").seedRecipeResources(store, 9999) end)
    pcall(function() require("logic.temple").seedGodBloodResources(store, 9999) end)

    -- 3d. LoginGameRet 之前必须先建好用户部件
    --     客户端收到会触发 ENTER_GAME 的那一帧时会同步跑
    --     PopQueue.dec:487-490 / enterGameHandler.dec:35-39 的 storyPart:updateAll()，
    --     而 storyLine_ 只有 StoryPart:init() 才建（part/storyPart.dec:64-67）
    --     ⇒ 没先发 StoryPartSC 就是 pairs(nil) 崩。详见 part.lua 文件头。
    require("logic.part").emitPartsInit(ctx, store)

    -- 3d. LoginGameRet
    local ret = pbwrap.new("GameMsg_pb", "LoginGameRet")
    ret.errCode = E.eErrOK
    ret.errDescription = ""
    ret.actorUid = actorUid
    ret.battle = 0            -- RunGameState.dec:770 battle==0 才发 ENTER_GAME
    ret.needIdCard = 0        -- >0 会弹实名窗（RunGameState.dec:783-786）
    -- 离线版：给一个假手机号，客户端就认为"已绑定"
    --   依据 RunGameState.dec:788-793：phone 为空 → sendEvent(LOGIN_GAME_NOT_BIND_PHONE)
    --   而 app/windows/map/MapWndEventRouter.luac:95 收到该事件会弹出
    --   "检测到您未绑定手机号，是否前往绑定？" 模态框，挡在主界面上。
    ret.phone = "13800000000"
    ctx.respond(C.cmd.GAME, G.eLoginGameRet, ret)
    -- 补发改为「心跳触发」（见 init.lua:handleFrame），所以在发完 LoginGameRet
    -- 之后直接清标志即可，不再担心同一批里提前 flush。

    -- 3e. 只有真的进游戏了（actorUid == 0，RunGameState.dec:762-772）才补 Refresh；
    --     否则 bEnterGame 还是 false，发了也是白发（等 CreateRoleRet 那条路径再补）。
    if actorUid == 0 then
        require("logic.part").emitPartsRefresh(ctx, store)
    end
    if store.pending then store.pending.loginInFlight = nil end

    -- 3f. 落盘
    if ctx.store_dirty then ctx.store_dirty() end
end

--------------------------------------------------------------------------------
-- ④ 建角色三连
--------------------------------------------------------------------------------
function M.roleNameReq(ctx, req)
    local ret = pbwrap.new("GameMsg_pb", "RoleNameRet")
    ret.name = M.randomName()
    ctx.respond(C.cmd.GAME, G.eRoleNameRet, ret)
end

function M.descentReq(ctx, req)
    local store = ctx.store
    local ThingMod = require "logic.thing"
    local Descent = require "logic.descent"

    -- 重新掷一个临时血统角色
    store.pending = store.pending or {}
    store.pending.descentUid = 0
    local actor = ThingMod.ensureDescentActor(store)

    -- 先把角色 + 它的血统部件推给客户端
    --   CreateRoleWnd.dec:236 立刻 getThing(uid) 并 getPhotoRetain()
    --   CreateRoleWnd.dec:243-245 立刻 ipairs(descent:getPartIDs())
    -- 顺序必须是 CreateActorSC -> GetDescentSC -> DescentRet
    Descent.emitForActor(ctx, store, actor)

    local ret = pbwrap.new("GameMsg_pb", "RoleDescentRet")
    ret.uid = actor.uid
    ctx.respond(C.cmd.GAME, G.eDescentRet, ret)
end

function M.createRoleReq(ctx, req)
    local store = ctx.store
    local ThingMod = require "logic.thing"

    local name = (req and req.name) or ""
    if name == "" then name = store.pending and store.pending.roleName or "" end
    if name == "" then name = M.randomName() end

    local actor = ThingMod.commitRole(store, name)
    local Part = require "logic.part"

    -- 【顺序】部件 Init 组必须在 CreateRoleRet **之前**
    --   CreateRoleRet 成功时客户端会同步派发 ENTER_GAME（RunGameState.dec:646），
    --   两个订阅者立刻 storyPart:updateAll()（PopQueue.dec:487-490 /
    --   enterGameHandler.dec:35-39），而 storyLine_ 只有 StoryPartSC 才会建立。
    Part.emitPartsInit(ctx, store)

    -- CreateRoleRet 没有 role 字段（见 schema：只有 errCode/errDescription），
    -- 客户端 RunGameState.dec:633-652 成功后直接开 MainWnd，不再读角色数据。
    local ret = ok_ret("GameMsg_pb", "CreateRoleRet")
    ctx.respond(C.cmd.GAME, G.eCreateRoleRet, ret)

    -- 进游戏后再补一组 Refresh，让 UI 在 bEnterGame == true 时收到刷新事件
    Part.emitPartsRefresh(ctx, store)

    if ctx.store_dirty then ctx.store_dirty() end
    -- 【注意】必须返回 nil：handler 的**非 nil 返回值会被路由当作一条响应消息**
    -- （契约 §4.4 `handler(ctx, req) -> resp | nil | respArray`）。
    -- 角色数据请从 ctx.store.actors[ctx.store.role.uid] 取。
    return nil
end

--------------------------------------------------------------------------------
-- ⑤ 心跳：客户端不注册响应 handler，无需回包（见文件头 ⑤）
--------------------------------------------------------------------------------
function M.heartBeat(ctx, req)
    -- 有意不回包。保留 handler 以便将来做延迟统计。
    -- 心跳是进游戏后才有的稳定通道：地图点在这里补发（见 world.maybeSendMapPoints 注释）
    require("logic.world").maybeSendMapPoints(ctx)
    -- 任务/主线推进：tick 内部用 ctx.respond 发 SubmitTaskSC / SyncTaskDetailSC /
    -- PrestigeRefreshSC / CastleRefreshSC，走的是同一条响应通道，无需额外帧搬运。
    -- 挂在心跳是因为 protocol.router 不调用 router.postHook（只有 router_min 调）。
    local okT, taskMod = pcall(require, "logic.task")
    if okT and type(taskMod) == "table" and type(taskMod.tick) == "function" then
        local ok2, err = pcall(taskMod.tick, ctx)
        if not ok2 then print("[TASKDBG] 心跳 tick 失败: " .. tostring(err)) end
    end
    return nil
end

--------------------------------------------------------------------------------
-- 附：纯逻辑查询（不涉及消息），供测试与后续里程碑使用
--------------------------------------------------------------------------------
function M.isRoleCreated(store)
    return store.role ~= nil and store.role.created == true
end

return M
