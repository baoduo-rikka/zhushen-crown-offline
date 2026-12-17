--------------------------------------------------------------------------------
-- logic/services.lua —— 角色服务类协议（离线单机服务端）：
--   1) 理发师 BarberMsg(7001)：UnlockBarberDescentCS(1001) / SetBarberDescentCS(1002)
--      + 登录补发 BarberPartSC(1000)
--   2) 治疗 ThingMsg(3001)：CureActorCSC(1102)
--   3) 退休 ThingMsg(3001)：ActorApplyForRetireCS(1173) / RetireAllActorsOutOfTeamCS(1175)
--
-- 【协议依据（客户端 .dec 反汇编，只读核对；行号可复现）】
--   理发师：
--     * 发请求：net/GameController.dec:1555-1566 SetBarberDescentCS(actorDBId, desents)
--               -> BarberMsg_pb.SetBarberDescentCS{actorDBId, repeated desent}
--               net/GameController.dec:1568-1575 UnlockBarberDescentCS(desent)
--               -> BarberMsg_pb.UnlockBarberDescentCS{desent}
--     * 回包（与请求共用 subID，BarberMsg 表）：
--               net/RunGameState.dec:437-441 注册：
--                 eBarberPartSC(1000)        -> BarberPartSC -> BarberPart:init
--                 eBarberSetDescentCSC(1002) -> SetBarberDescentSC
--                 eBarberUnlockDescentCSC(1001)-> UnlocBarberDescentSC
--     * 消费：  net/RunGameState.dec:3262-3290
--               SetBarberDescentSC: 先清 UI_WAITING；errCode~=OK 只 printMsg；
--                 成功 -> WindowManager:getWindow(BarberWnd):SetBarberDescentSC()
--                 -> BarberWnd.dec:392-394 self:init(actorid,barberid) 重新读
--                    actor:getCom(DESCENT):getPartIDs()（BarberWnd.dec:100-110）
--                 ⇒ 必须先推 GetDescentSC(ThingMsg 3001/1026) 把新部件写入
--                    DescentPart，再推 SetBarberDescentSC，否则窗口初始化仍读旧发型。
--               UnlocBarberDescentSC: errCode~=OK 只 printMsg；成功 ->
--                 BarberPart:update(ret)（barberPart.dec:16-20，把 ret.desent
--                 insert 进 unlockDescents_）-> BarberWnd:UnlocBarberDescentSC()
--               BarberPartSC: BarberPart:init(ret)（barberPart.dec:10-15）遍历
--                 data.barber.descents 重建解锁表。该 Part 只在 createUser 时建
--                 （thingfactory.dec:90），登录补发必须在进游戏后（flushPendingGroups）。
--     * 配置：  app/cfg/data/barber.dec（zip 内 barber.lua，已 dump 核对）：
--                 barber = { { id=155, part={ hair={...}, beard={...}, tattoo={...} } } }
--                 条目字段：descentID, name, needPrestigeType, needPrestigeLv,
--                           silver(银币费用), unLockCost(可选，LootConfig 组 id)
--                 Part 键即 DescentConfig.part_type（hair/beard/tattoo）。
--               unLockCost=30053 -> LootConfig 30053：lt1_type=3(CRYSTAL)
--                 lt1_param1=25 => 解锁花 25 水晶（客户端 BarberWnd.dec:347-367
--                 用它展示花费；LootConfig:parseRow 把 lt 转成 rewards）。
--               BarberPartSC 结构：BarberPartSC{ barber = BARBERDBENTITY{ descents
--                 repeated int32 } }（pb schema：BarberMsg_pb）。
--     * 持久化：store.barber = { version=1, unlocked = { [descentID]=true } }
--               当前外观 = actor.descent.partIds（既有字段，入场即落盘；旧档兼容）。
--
--   治疗：
--     * 发请求：windows/InjuredDetailsWnd.dec:135-163 onCure(type)：
--                 0=永久肉体伤（角色按钮 :30-35），1=永久精神伤（:37-42）
--                 花费：REWARD_TYPE.RESOUCE, id=9001(type0)/9002(type1), num=1
--                 callback -> controller_:CureActorCS(ACTOR_PROP_ACTORID, type)
--               net/GameController.dec:490-496 CureActorCS(actorId,cureType)
--                 -> ThingMsg_pb.eCureActorCSC(1102)
--     * 回包：  net/RunGameState.dec:116 thingMsg[eCureActorCSC] 同 subID 1102
--               -> CureActorSC{errCode, actorId}；:2866-2875 成功才调
--               InjuredDetailsWnd:CureActorSC(ret) -> 重读 StatusPart:getInjured()。
--               ⇒ 成功前必须先推 RemoveStatusSC 移除伤情，否则刷新还是旧伤。
--     * 伤情模型（无独立 health/injury 字段，= StatusPart 里的 PERK 状态）：
--               thing/part/status.dec:627-642 getInjured() 只收
--                 ConstConfig:isPerksInjured(PerkConfig:get(statusId).gotType)
--                 （const.lua 配置 perksInjuredFilter = {2,5,6,8}，
--                  实现见 cfg/allconfigs.dec:2155-2162）。
--               windows/InjuredDetailsWnd.dec:85-103 分类：
--                 perkInfo.duration > 0            -> 临时伤（列表展示，不可按钮直治）
--                 duration == 0 且 woundType == 1  -> 永久肉体伤（type=0）
--                 duration == 0 且 woundType ~= 1  -> 永久精神伤（type=1）
--               状态存档沿用 logic/inventory.lua 的格式：
--                 store.actors[uid].statuses = { {id, statusId, creator, turns,
--                                                 gotMonth, gotFrom}, ... }
--               RemoveStatusSC{uid, id}（thingfactory.dec:576-590 -> removeStatus）
--               资源刷新挂 eResourceRefreshSC(1043)（同 inventory.lua 的 emitResourceRefresh）。
--     * 资源：  store.resources[9001|9002] = {value,...}；9001=生命灵药 9002=月之灵药
--               （cfg/data/resources.dec [9001]/[9002]：item_icon_shengminglingyao.png /
--                item_icon_yuezhilingyao.png）。
--     * 离线现状（诚实规则）：离线战斗/时间推进不产生伤情状态，所以正常存档里
--               可治伤情为 0 ⇒ 一律回 eOperationWrong 且不扣任何资源；若存档里
--               确有（例如丹药/将来的战斗写入的）永久伤，则按上面的真实规则治疗并
--               扣 1 个对应灵药。
--
--   退休：
--     * 发请求：windows/notice/ApplyForRetireWnd.dec:62-66 onSure：
--                 actor:canRetire() 后 controller_:ActorApplyForRetireCS(ACTOR_PROP_ACTORID)
--               :70-84 onAllRetire -> controller_:RetireAllActorsOutOfTeamCS()
--               net/GameController.dec:2259-2272 -> ThingMsg_pb.eActorApplyForRetireCS(1173)
--                 / eRetireAllActorsOutOfTeamCS(1175){userId=User:getUserID()}
--     * 回包：  net/RunGameState.dec:129-130 注册在 eActorApplyForRetireSC(1174) /
--               eRetireAllActorsOutOfTeamSC(1176)（注意与请求 subID 不同）
--               :4270-4286：errCode~=OK 只 printMsg；Apply 成功派发
--               EventID.REMOVE_TEAM_ACTOR(ret.actorId)（全工程无订阅者）后结束；
--               RetireAll 成功无后续动作。
--     * 客户端条件（服务端同步校验）：
--               thing/actor.dec:1292-1305 canRetire()：CAREER_STATUS==eInTeam(0)
--                 且 StatusPart 里有年龄特性（status.dec:574-590 AGE_PERKS
--                 = 50 衰老 / 65 年迈 / 80 垂暮 / 95 风烛）；
--               thing/part/actorPart.dec:98-112 haveRetireActor()：一键退休只处理
--                 CAREER_STATUS==eWaitJoinTeam(4) + 年龄特性 + 未被特别关注(组15)。
--               windows/notice/ApplyForRetireWnd.dec:54-58 退休金 = actor:getPension()
--                 （thing/actor.dec:1070-1078 = floor(pensionRate/10000 * 等级 *
--                  min(floor((USER_PROP_TIME - ACTOR_PROP_JOIN_TEAM_MONTH)/36),20))，
--                  LevelUpConfig.pensionRate）。
--     * 服务端行为：Apply 扣退休金(银币顶栏帧) -> CAREER_STATUS=eRetirement(7)
--               -> ThingBrushPropsMsgSC 刷属性（TeamWnd.dec:95 / CreatureDetailsWnd
--                 :244 / MarryWnd.dec:120 监听该属性变化）-> 从编队组摘除并推
--                 CreateActorGroupSC（组15 用 -dbId 单元素增量，同 actorPart.dec:252-258）
--               -> ActorApplyForRetireSC{gameErrCode=OK, actorId}。
--               RetireAll 对每个候选同样转 7 + 刷属性 + 摘组，汇总 actorIds 回
--               RetireAllActorsOutOfTeamSC；0 候选也回 OK 空表（客户端只看错误码）。
--     * 无奖励：ActorApplyForRetireSC 只有 gameErrCode/actorId 两字段，客户端没有
--               退休奖励/战绩/上墙消费点（全工程 grep 无对应 handler）；只把
--               retiredAt/retirePension 记在 actor 上留档，不伪造奖励。
--
-- 【给 Lead 的集成清单（本文件不碰共享文件）】
--   1. logic/init.lua 的 modules 列表加入 "logic.services"（自动合并 M.ROUTES）。
--   2. logic/const.lua：M.pb.Barber = pbwrap.mod("BarberMsg_pb")；
--      M.cmd.BARBER = M.pb.Global.eBarberMsg（7001）。
--   3. logic/init.lua CMD_MODULE 增加：
--        [C.pb.Global.eBarberMsg or 7001] = { mod="BarberMsg_pb", tbl=pbwrap.mod("BarberMsg_pb") }
--      CLASS_OVERRIDE 增加：
--        ThingMsg_pb = { ..., eCureActorCSC = "CureActorCS" }
--        BarberMsg_pb = {
--            eBarberSetDescentCSC   = "SetBarberDescentCS",
--            eBarberUnlockDescentCSC= "UnlockBarberDescentCS",
--        }
--      （Set/Unlock 的类名把 Barber 挪到后面了，约定反查失效；不登记就 req=nil。）
--   4. 登录补发（RunGameState 才注册 BarberPartSC，登录响应里发会被 LoginGameState 丢）：
--        login.loginGameReq:  store.pending = store.pending or {}; require("logic.services").onLoginGame(store)
--        login.flushPendingGroups: 在末尾 return frames 之前追加：
--          local okSv, sv = pcall(require, "logic.services")
--          if okSv and type(sv)=="table" and type(sv.loginFrames)=="function" then
--              local okF, sf = pcall(sv.loginFrames, store)
--              if okF and type(sf)=="table" then
--                  for _, f in ipairs(sf) do frames[#frames+1] = { cmdID=f.cmdID, subID=f.subID, msg=f.msg } end
--              end
--          end
--      （loginFrames 每个登录会话只出一次，由 onLoginGame 重置；每次登录都必须调用
--        onLoginGame，否则同进程重登时 BarberPartSC 不会再补发。）
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C = require "logic.const"

local M = {}

local P = C.prop
local ThingPB = C.pb.Thing
local Err = C.pb.Err
local BARBER_MOD = pbwrap.mod("BarberMsg_pb")
local BARBER_CMD = pbwrap.mod("GlobalMsgDef_pb").eBarberMsg or 7001
local THING_CMD = C.cmd.THING

local OK        = Err.eErrOK or 1
local E_INVALID = Err.eInvalidNum or 2
local E_NULL    = Err.eErrNullObject or 4
local E_OPWRONG = Err.eOperationWrong or 12
local E_INELIG  = Err.eIneligible or 13
local E_SILVER  = Err.eErrNotEnoughSilver or 21

-- 治疗药资源 id（windows/InjuredDetailsWnd.dec:151-157）
M.CURE_RES_FLESH = 9001
M.CURE_RES_MIND  = 9002

-- 奖励类型（app/base/global.dec:1061-1083 REWARD_TYPE；优先读客户端全局表）
local function rtype()
    local g = rawget(_G, "REWARD_TYPE")
    if type(g) == "table" then return g end
    return { EXP = 1, SILVER = 2, CRYSTAL = 3, GOODS = 4, RESOUCE = 5 }
end

-- 年龄特性（app/thing/part/status.dec:574-579 AGE_PERKS）
M.AGE_PERKS = { [50] = true, [65] = true, [80] = true, [95] = true }

--------------------------------------------------------------------------------
-- 小工具
--------------------------------------------------------------------------------
local function num(v, d)
    local n = tonumber(v)
    if n == nil then return d or 0 end
    return n
end

local function cfgGet(cfg, id)
    if type(cfg) ~= "table" then return nil end
    if type(cfg.get) == "function" then
        local ok, row = pcall(cfg.get, cfg, id)
        if ok and type(row) == "table" then return row end
    end
    local db = cfg.datebase
    if type(db) == "table" then
        local row = db[id]
        if type(row) == "table" then return row end
    end
    local row = cfg[id]
    if type(row) == "table" then return row end
    return nil
end

local function ensureUser(store)
    local ok, Thing = pcall(require, "logic.thing")
    if ok and type(Thing) == "table" and type(Thing.ensureUser) == "function" then
        local okU, user = pcall(Thing.ensureUser, store)
        if okU and type(user) == "table" then
            user.props = user.props or {}
            return user
        end
    end
    store.user = store.user or {}
    store.user.props = store.user.props or {}
    return store.user
end

local function userProps(user)
    user.props = user.props or {}
    return user.props
end

local function getSilver(store)
    local user = ensureUser(store)
    local props = userProps(user)
    local v = tonumber(props[P.USER_PROP_SILVER])
    if v == nil then v = tonumber(user.silver) or 0 end
    return v
end

local function getCrystal(store)
    local user = ensureUser(store)
    local props = userProps(user)
    local v = tonumber(props[P.USER_PROP_CRYSTAL])
    if v == nil then v = tonumber(user.crystal) or 0 end
    return v
end

local function respondBrushUserProp(ctx, user, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = user.uid or (user.props and user.props[P.USER_PROP_USERID]) or 0
    msg.propID = propID
    msg.valueType = 0
    msg.intValue = value
    ctx.respond(THING_CMD, ThingPB.eBrushPropSC, msg)
end

local function setSilver(store, value, ctx)
    local user = ensureUser(store)
    value = math.max(0, math.floor(tonumber(value) or 0))
    user.silver = value
    userProps(user)[P.USER_PROP_SILVER] = value
    if ctx then respondBrushUserProp(ctx, user, P.USER_PROP_SILVER, value) end
    return value
end

local function setCrystal(store, value, ctx)
    local user = ensureUser(store)
    value = math.max(0, math.floor(tonumber(value) or 0))
    user.crystal = value
    userProps(user)[P.USER_PROP_CRYSTAL] = value
    if ctx then respondBrushUserProp(ctx, user, P.USER_PROP_CRYSTAL, value) end
    return value
end

local function respondBrushActorProps(ctx, actor, ids, values)
    if not (ctx and ctx.respond and actor) then return end
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
    msg.uid = actor.uid
    pbwrap.fillRepeated(msg, "propID", ids)
    pbwrap.fillRepeated(msg, "intValue", values)
    ctx.respond(THING_CMD, ThingPB.eBrushPropsSC, msg)
end

local function resValue(store, id)
    local e = store and store.resources and store.resources[id]
    if type(e) == "table" then return num(e.value, 0) end
    return num(e, 0)
end

local function addRes(store, id, delta)
    store.resources = store.resources or {}
    local e = store.resources[id]
    if type(e) ~= "table" then
        e = { value = num(e, 0), gen = 0, lastYear = 0, curYear = 0 }
        store.resources[id] = e
    end
    e.value = num(e.value, 0) + delta
    return e.value
end

-- 资源刷新：eResourceRefreshSC(1043)（逻辑同 inventory.lua emitResourceRefresh）
local function respondResourceRefresh(ctx, store)
    if not (ctx and ctx.respond) then return end
    local okP, part = pcall(require, "logic.part")
    if not (okP and type(part) == "table") then return end
    if type(part.resourceEntries) ~= "function" or type(part.buildResourcePartSC) ~= "function" then return end
    local okE, entries = pcall(part.resourceEntries, store)
    if not (okE and entries) then return end
    local okM, msg = pcall(part.buildResourcePartSC, entries)
    if okM and msg then
        local okR, sub = pcall(function() return ThingPB.eResourceRefreshSC end)
        ctx.respond(THING_CMD, (okR and sub) or 1043, msg)
    end
end

-- 按 ACTOR_PROP_ACTORID（客户端请求里传的 dbId）查角色；找不到再退回 uid
local function actorByDbId(store, dbid)
    dbid = num(dbid, 0)
    if dbid <= 0 or type(store) ~= "table" or type(store.actors) ~= "table" then return nil end
    local byUid = nil
    for uid, actor in pairs(store.actors) do
        if type(actor) == "table" then
            local p = actor.props or {}
            local aid = num(p[P.ACTOR_PROP_ACTORID], uid)
            if aid == dbid then return actor end
            if num(uid, 0) == dbid then byUid = actor end
        end
    end
    return byUid
end

local function dbIdOf(actor, uid)
    local p = (type(actor) == "table" and actor.props) or {}
    return num(p[P.ACTOR_PROP_ACTORID], num(uid, 0))
end

local function careerOf(actor)
    local p = (type(actor) == "table" and actor.props) or {}
    return num(p[P.ACTOR_PROP_CAREER_STATUS], 0)
end

--------------------------------------------------------------------------------
-- 1. 理发师
--------------------------------------------------------------------------------

-- 配置兜底（仅当客户端 BarberConfig 不可用，如纯 Lua 单测未 stub 时使用；
-- 数值抄自 barber.dec [155] 行）
local FALLBACK_BARBER = {
    { descentID = 1113001, part = "hair",   silver = 200, needPrestigeType = 0, needPrestigeLv = 0 },
    { descentID = 1113002, part = "hair",   silver = 200, needPrestigeType = 0, needPrestigeLv = 0 },
    { descentID = 1113006, part = "hair",   silver = 200, needPrestigeType = 0, needPrestigeLv = 0 },
    { descentID = 1301000, part = "tattoo", silver = 100, needPrestigeType = 0, needPrestigeLv = 0 },
    { descentID = 1501000, part = "beard",  silver = 200, needPrestigeType = 0, needPrestigeLv = 0 },
    { descentID = 1101001, part = "hair",   silver = 200, needPrestigeType = 1, needPrestigeLv = 2 },
    { descentID = 1101901, part = "hair",   silver = 500, needPrestigeType = 1, needPrestigeLv = 5, unLockCost = 30053 },
    { descentID = 1301017, part = "tattoo", silver = 500, needPrestigeType = 1, needPrestigeLv = 4, unLockCost = 30053 },
}

local barberCacheCfg, barberCacheIdx

local function normalizeBarberEntry(raw, partName)
    if type(raw) ~= "table" then return nil end
    local id = num(raw.descentID, 0)
    if id <= 0 then return nil end
    return {
        descentID        = id,
        part             = raw.part or partName,
        silver           = num(raw.silver, 0),
        needPrestigeType = num(raw.needPrestigeType, 0),
        needPrestigeLv   = num(raw.needPrestigeLv, 0),
        unLockCost       = num(raw.unLockCost, 0),
        name             = raw.name or "",
    }
end

-- 返回 { [descentID] = entry }（entry.part = hair/beard/tattoo）
function M.barberIndex()
    local cfg = rawget(_G, "BarberConfig")
    if barberCacheIdx and barberCacheCfg == cfg then return barberCacheIdx end
    local idx = {}
    local rows = {}
    if type(cfg) == "table" then
        if type(cfg.barbers) == "table" then
            for _, b in pairs(cfg.barbers) do
                if type(b) == "table" and type(b.part) == "table" then rows[#rows + 1] = b end
            end
        elseif type(cfg.datebase) == "table" and type(cfg.datebase.barber) == "table" then
            for _, b in ipairs(cfg.datebase.barber) do
                if type(b) == "table" and type(b.part) == "table" then rows[#rows + 1] = b end
            end
        end
    end
    for _, b in ipairs(rows) do
        for partName, list in pairs(b.part) do
            if type(list) == "table" then
                for _, raw in ipairs(list) do
                    local e = normalizeBarberEntry(raw, partName)
                    if e and not idx[e.descentID] then idx[e.descentID] = e end
                end
            end
        end
    end
    if next(idx) == nil then
        for _, raw in ipairs(FALLBACK_BARBER) do
            local e = normalizeBarberEntry(raw, raw.part)
            if e then idx[e.descentID] = e end
        end
    end
    barberCacheCfg, barberCacheIdx = cfg, idx
    return idx
end

local function descentRow(id)
    local cfg = rawget(_G, "DescentConfig")
    return cfgGet(cfg, id)
end

local function partTypeOfDescent(id)
    local row = descentRow(id)
    if row and type(row.part_type) == "string" and row.part_type ~= "" then return row.part_type end
    local b = barberIndex()[id]
    if b and b.part then return b.part end
    local okD, D = pcall(require, "logic.descent")
    if okD and type(D) == "table" and type(D.DEFAULT_PARTS) == "table" then
        for _, p in ipairs(D.DEFAULT_PARTS) do
            if p.part_id == id then return p.part_type end
        end
    end
    return nil
end

local function weightOfDescent(id)
    local row = descentRow(id)
    return row and num(row.give_weights, 0) or 0
end

--------------------------------------------------------------------------------
-- store.barber：{ version=1, unlocked = { [descentID] = true } }
-- 兼容历史/手改存档：unlocked 也可能是数组 { [1]=1101901, ... }，统一归一成 map。
--------------------------------------------------------------------------------
function M.ensureBarber(store)
    if type(store.barber) ~= "table" then store.barber = {} end
    local b = store.barber
    if type(b.unlocked) ~= "table" then
        b.unlocked = {}
    else
        local out, dirty = {}, false
        for k, v in pairs(b.unlocked) do
            if type(k) == "number" and v == true then
                out[k] = true
            elseif type(k) == "number" and type(v) == "number" and v > 1 then
                out[v] = true; dirty = true
            elseif type(k) == "string" and tonumber(k) and (v == true or v == 1) then
                out[tonumber(k)] = true; dirty = true
            elseif type(k) ~= "number" or v ~= true then
                dirty = true
            end
        end
        if dirty then b.unlocked = out end
    end
    b.version = num(b.version, 1)
    return b
end

function M.isBarberUnlocked(store, descentID)
    local b = M.ensureBarber(store)
    return b.unlocked[num(descentID, 0)] == true
end

-- 声望等级：与客户端收到的 PrestigePartSC 同源（part.buildPrestigePartSC 给 id>0
-- 的种子是 lv2/4 ⇒ 1 级；store.task.prestige[id] 覆盖，例如主线解锁的 21=3200）。
local function prestigeLevel(store, ptype)
    ptype = num(ptype, 0)
    local cfg = rawget(_G, "PrestigeConfig")
    if type(cfg) ~= "table" or type(cfg.getLevel) ~= "function" then return nil end
    local value = nil
    local tp = store and store.task and store.task.prestige
    if type(tp) == "table" and tonumber(tp[ptype]) ~= nil then
        value = tonumber(tp[ptype])
    end
    if value == nil then
        if ptype == 0 then
            value = 0
        else
            local row = cfgGet(cfg, ptype)
            local lv2 = row and tonumber(row.lv2) or nil
            if lv2 and lv2 > 0 then
                value = math.max(1, math.floor(lv2 / 4))
            else
                value = 0
            end
        end
    end
    local ok, lvl = pcall(cfg.getLevel, cfg, ptype, value)
    if ok and type(lvl) == "number" then return lvl, value end
    return nil, value
end

-- @return ok(boolean), level(number|nil)
local function meetsPrestige(store, entry)
    local need = num(entry.needPrestigeLv, 0)
    if need <= 0 then return true, nil end
    local lvl = prestigeLevel(store, entry.needPrestigeType)
    if lvl == nil then return false, nil end
    return lvl >= need, lvl
end

-- 解锁花费：unLockCost 是 LootConfig 组 id（30053 -> 水晶 25）
local function unlockCostRewards(unLockCost)
    local cfg = rawget(_G, "LootConfig")
    local row = cfgGet(cfg, unLockCost)
    if type(row) == "table" then
        if type(row.rewards) == "table" and #row.rewards > 0 then
            local out = {}
            for _, r in ipairs(row.rewards) do
                if type(r) == "table" then
                    out[#out + 1] = { type = num(r.type, 0), num = num(r.num or r.count, 0), id = num(r.id, 0) }
                end
            end
            if #out > 0 then return out, "LootConfig.rewards" end
        end
        if row.lt1_type ~= nil then
            local out = {}
            for i = 1, 20 do
                local t = num(row["lt" .. i .. "_type"], 0)
                if t == 0 then break end
                out[#out + 1] = {
                    type = t,
                    num  = num(row["lt" .. i .. "_param1"], 0),
                    id   = num(row["lt" .. i .. "_param2"], 0),
                }
            end
            if #out > 0 then return out, "LootConfig.lt" end
        end
    end
    if num(unLockCost, 0) == 30053 then
        -- 配置不可用时的兜底：barber.dec 所有 unLockCost 都是 30053；loot 30053
        -- 原始配置 lt1_type=3(CRYSTAL) lt1_param1=25。
        return { { type = rtype().CRYSTAL or 3, num = 25, id = 0 } }, "fallback30053"
    end
    return nil, "LootConfig 缺少 " .. tostring(unLockCost)
end

local function collectCost(rewards)
    local RT = rtype()
    local cost = { crystal = 0, silver = 0, resources = {} }
    for _, r in ipairs(rewards or {}) do
        local n = num(r.num, 0)
        if n < 0 then return nil, "费用数量非法" end
        if r.type == (RT.CRYSTAL or 3) then
            cost.crystal = cost.crystal + n
        elseif r.type == (RT.SILVER or 2) then
            cost.silver = cost.silver + n
        elseif r.type == (RT.RESOUCE or 5) then
            if r.id <= 0 then return nil, "资源费用缺少 id" end
            cost.resources[r.id] = (cost.resources[r.id] or 0) + n
        else
            return nil, "不支持的解锁费用类型 type=" .. tostring(r.type)
        end
    end
    return cost
end

local function canAfford(store, cost)
    if cost.silver > 0 and getSilver(store) < cost.silver then return false, "silver" end
    if cost.crystal > 0 and getCrystal(store) < cost.crystal then return false, "crystal" end
    for id, n in pairs(cost.resources) do
        if resValue(store, id) < n then return false, "resource:" .. tostring(id) end
    end
    return true
end

local function payCost(ctx, store, cost)
    local usedRes = false
    if cost.silver > 0 then setSilver(store, getSilver(store) - cost.silver, ctx) end
    if cost.crystal > 0 then setCrystal(store, getCrystal(store) - cost.crystal, ctx) end
    local ids = {}
    for id in pairs(cost.resources) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        addRes(store, id, -cost.resources[id])
        usedRes = true
    end
    if usedRes then respondResourceRefresh(ctx, store) end
end

local function respondSetBarber(ctx, code, actorDBId, descents)
    local sc = pbwrap.new("BarberMsg_pb", "SetBarberDescentSC")
    sc.errCode = code or E_OPWRONG
    sc.actorDBId = num(actorDBId, 0)
    pbwrap.fillRepeated(sc, "desent", descents or {})
    ctx.respond(BARBER_CMD, BARBER_MOD.eBarberSetDescentCSC, sc)
    return sc
end

local function respondUnloc(ctx, code, desent)
    local sc = pbwrap.new("BarberMsg_pb", "UnlocBarberDescentSC")
    sc.errCode = code or E_OPWRONG
    sc.desent = num(desent, 0)
    ctx.respond(BARBER_CMD, BARBER_MOD.eBarberUnlockDescentCSC, sc)
    return sc
end

local function currentPartOfType(actor, partType)
    local d = actor and actor.descent
    if type(d) ~= "table" or type(d.partIds) ~= "table" then return nil end
    for _, id in ipairs(d.partIds) do
        if partTypeOfDescent(id) == partType then return id end
    end
    return nil
end

function M.buildBarberPartSC(store)
    local msg = pbwrap.new("BarberMsg_pb", "BarberPartSC")
    local b = M.ensureBarber(store)
    local ids = {}
    for id, v in pairs(b.unlocked) do
        if v and type(id) == "number" and id > 0 then ids[#ids + 1] = id end
    end
    table.sort(ids)
    -- 空解锁表时**不要**提前创建空 barber 子消息：客户端 protobuf/shim 对
    -- 空 composite 的序列化路径会卡死（实测 this build SerializePartialToString
    -- 空嵌套消息不返回）；不发字段时客户端 getter 懒创建空消息，:init 里
    -- ipairs(data.barber.descents) 仍是空表，安全。
    if #ids > 0 then
        local barber = pbwrap.nested(msg, "barber")
        for _, id in ipairs(ids) do barber.descents:append(id) end
    end
    return msg
end

-- BarberMsg_pb.eBarberUnlockDescentCSC(1001)：解锁收费外观
function M.unlockBarberDescentReq(ctx, req)
    local store = ctx and ctx.store
    if type(store) ~= "table" or type(ctx.respond) ~= "function" then return nil end
    local desent = num(req and req.desent, 0)

    local function fail(code, reason)
        respondUnloc(ctx, code, desent)
        print(string.format("[SERVICEDBG] UnlockBarberDescent 拒绝 desent=%s err=%s 原因=%s",
            tostring(desent), tostring(code), tostring(reason)))
        return nil
    end

    if desent <= 0 then return fail(E_NULL, "desent 无效") end
    local entry = M.barberIndex()[desent]
    if not entry then return fail(E_NULL, "外观不在 BarberConfig 中") end
    if not (entry.unLockCost and entry.unLockCost > 0) then return fail(E_OPWRONG, "该外观无需解锁") end
    if M.isBarberUnlocked(store, desent) then return fail(E_OPWRONG, "该外观已解锁") end
    local okP, lvl = meetsPrestige(store, entry)
    if not okP then
        return fail(E_INELIG, string.format("声望不足 type=%d need=%d have=%s",
            entry.needPrestigeType, entry.needPrestigeLv, tostring(lvl)))
    end
    local rewards, src = unlockCostRewards(entry.unLockCost)
    if not rewards then return fail(E_OPWRONG, src) end
    local cost, cerr = collectCost(rewards)
    if not cost then return fail(E_OPWRONG, cerr) end
    local afford, why = canAfford(store, cost)
    if not afford then return fail(E_INELIG, "解锁花费不足: " .. tostring(why)) end

    payCost(ctx, store, cost)
    local b = M.ensureBarber(store)
    b.unlocked[desent] = true
    respondUnloc(ctx, OK, desent)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[SERVICEDBG] UnlockBarberDescent 成功 desent=%d 花费(银=%d 水晶=%d) 来源=%s",
        desent, cost.silver, cost.crystal, tostring(src)))
    return nil
end

-- BarberMsg_pb.eBarberSetDescentCSC(1002)：换发型/胡须/纹身
function M.setBarberDescentReq(ctx, req)
    local store = ctx and ctx.store
    if type(store) ~= "table" or type(ctx.respond) ~= "function" then return nil end
    local actorDBId = num(req and req.actorDBId, 0)
    local reqList = {}
    for _, v in ipairs((req and req.desent) or {}) do
        reqList[#reqList + 1] = num(v, 0)
    end

    local function fail(code, reason)
        respondSetBarber(ctx, code, actorDBId, reqList)
        print(string.format("[SERVICEDBG] SetBarberDescent 拒绝 actor=%s descents=%s err=%s 原因=%s",
            tostring(actorDBId), table.concat(reqList, ","), tostring(code), tostring(reason)))
        return nil
    end

    if actorDBId <= 0 then return fail(E_NULL, "actorDBId 无效") end
    local actor = actorByDbId(store, actorDBId)
    if not actor then return fail(E_NULL, "角色不存在") end
    if #reqList == 0 then return fail(E_INVALID, "未选择新外观") end

    local idx = M.barberIndex()
    local seenPart, plans = {}, {}
    for _, did in ipairs(reqList) do
        local entry = (did > 0) and idx[did] or nil
        if not entry then return fail(E_NULL, "外观不在理发师配置内 id=" .. tostring(did)) end
        if not entry.part then return fail(E_OPWRONG, "外观缺少部位信息") end
        if seenPart[entry.part] then return fail(E_INVALID, "同一部位重复选择 " .. tostring(entry.part)) end
        seenPart[entry.part] = true
        plans[#plans + 1] = entry
    end

    -- 过滤未变化的项；校验解锁 / 声望；累计银币
    local changes, totalSilver = {}, 0
    for _, e in ipairs(plans) do
        local cur = currentPartOfType(actor, e.part)
        if cur ~= e.descentID then
            if e.unLockCost and e.unLockCost > 0 and not M.isBarberUnlocked(store, e.descentID) then
                return fail(E_INELIG, "外观未解锁 id=" .. tostring(e.descentID))
            end
            local okP, lvl = meetsPrestige(store, e)
            if not okP then
                return fail(E_INELIG, string.format("声望不足 type=%d need=%d have=%s",
                    e.needPrestigeType, e.needPrestigeLv, tostring(lvl)))
            end
            changes[#changes + 1] = e
            totalSilver = totalSilver + num(e.silver, 0)
        end
    end
    if #changes == 0 then return fail(E_OPWRONG, "所选外观与当前一致") end
    local silver = getSilver(store)
    if silver < totalSilver then
        return fail(E_SILVER, string.format("银币不足 need=%d have=%d", totalSilver, silver))
    end

    -- 应用：扣银币 -> 改 actor.descent -> GetDescentSC -> SetBarberDescentSC
    if totalSilver > 0 then setSilver(store, silver - totalSilver, ctx) end
    local okD, Descent = pcall(require, "logic.descent")
    if not (okD and type(Descent) == "table") then return fail(E_OPWRONG, "缺少 logic.descent") end
    local desc = Descent.ensureActorDescent(store, actor)
    desc.partIds = desc.partIds or {}
    desc.giveWeights = desc.giveWeights or {}
    local applied = {}
    for _, e in ipairs(changes) do
        local found = false
        for i, id in ipairs(desc.partIds) do
            if partTypeOfDescent(id) == e.part then
                desc.partIds[i] = e.descentID
                desc.giveWeights[i] = weightOfDescent(e.descentID)
                found = true
                break
            end
        end
        if not found then
            local n = #desc.partIds + 1
            desc.partIds[n] = e.descentID
            desc.giveWeights[n] = weightOfDescent(e.descentID)
        end
        applied[#applied + 1] = e.descentID
    end

    ctx.respond(THING_CMD, ThingPB.eGetDescentCSC, Descent.buildGetDescentSC(store, actor, desc))
    respondSetBarber(ctx, OK, actorDBId, applied)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[SERVICEDBG] SetBarberDescent 成功 actor=%d descents=%s 扣银币=%d",
        actorDBId, table.concat(applied, ","), totalSilver))
    return nil
end

-- 登录后补发（每个会话一次）：返回 { {cmdID, subID, msg}, ... }
local loginPushed = false

function M.onLoginGame(store)
    loginPushed = false
end

function M.loginFrames(store)
    local frames = {}
    if type(store) ~= "table" then return frames end
    if loginPushed then return frames end
    loginPushed = true
    frames[#frames + 1] = {
        cmdID = BARBER_CMD,
        subID = BARBER_MOD.eBarberPartSC,
        msg = M.buildBarberPartSC(store),
    }
    return frames
end

--------------------------------------------------------------------------------
-- 2. 治疗：ThingMsg.eCureActorCSC(1102)
--------------------------------------------------------------------------------
local function injuredFilterSet()
    local set = {}
    local cc = rawget(_G, "ConstConfig")
    local f = nil
    if type(cc) == "table" then
        f = cc.perksInjuredFilter
        if type(f) ~= "table" and type(cc.get) == "function" then
            local ok, r = pcall(cc.get, cc, "perksInjuredFilter")
            if ok and type(r) == "table" then f = r end
        end
        if type(f) ~= "table" and type(cc.getPerksInjuredFilter) == "function" then
            local ok, r = pcall(cc.getPerksInjuredFilter, cc)
            if ok and type(r) == "table" then f = r end
        end
    end
    if type(f) == "table" then
        for _, v in ipairs(f) do set[num(v, 0)] = true end
    end
    if next(set) == nil then
        -- const.lua 默认：perksInjuredFilter = { 2, 5, 6, 8 }
        for _, v in ipairs({ 2, 5, 6, 8 }) do set[v] = true end
    end
    return set
end

local function perkInfo(statusId)
    local cfg = rawget(_G, "PerkConfig")
    return cfgGet(cfg, statusId)
end

-- 是否属于本次 cureType 能治的「永久伤」：
--   cureType=0 -> duration==0 且 woundType==1（永久肉体伤）
--   cureType=1 -> duration==0 且 woundType~=1（永久精神伤）
-- 临时伤 duration>0 不在此列（InjuredDetailsWnd.dec:85-103）。
local function isPermanentInjuryOfType(st, filter, cureType)
    if type(st) ~= "table" then return false end
    local sid = num(st.statusId, 0)
    if sid <= 0 then return false end
    local info = perkInfo(sid)
    if type(info) ~= "table" then return false end
    if not filter[num(info.gotType, 0)] then return false end
    if num(info.duration, 0) ~= 0 then return false end
    local wt = num(info.woundType, 0)
    if cureType == 0 then return wt == 1 end
    return wt ~= 1
end

function M.cureActorReq(ctx, req)
    local store = ctx and ctx.store
    if type(store) ~= "table" or type(ctx.respond) ~= "function" then return nil end
    local actorId = num(req and req.actorId, 0)
    local cureType = num(req and req.cureType, -1)

    local function reply(code, reason)
        local sc = pbwrap.new("ThingMsg_pb", "CureActorSC")
        sc.errCode = code or E_OPWRONG
        sc.actorId = actorId
        -- 客户端把 CureActorSC 挂在 eCureActorCSC(1102) 同一个 subID 上
        ctx.respond(THING_CMD, ThingPB.eCureActorCSC, sc)
        print(string.format("[SERVICEDBG] CureActor %s actor=%s type=%s err=%s 原因=%s",
            (code == OK) and "成功" or "拒绝", tostring(actorId), tostring(cureType),
            tostring(code), tostring(reason)))
        return nil
    end

    if cureType ~= 0 and cureType ~= 1 then return reply(E_INVALID, "cureType 只能是 0/1") end
    if actorId <= 0 then return reply(E_NULL, "actorId 无效") end
    local actor = actorByDbId(store, actorId)
    if not actor then return reply(E_NULL, "角色不存在") end

    local filter = injuredFilterSet()
    local statuses = (type(actor.statuses) == "table") and actor.statuses or {}
    local removed = {}
    for _, st in pairs(statuses) do
        if isPermanentInjuryOfType(st, filter, cureType) then removed[#removed + 1] = st end
    end
    if #removed == 0 then return reply(E_OPWRONG, "没有对应类型的永久伤势（无伤可治）") end
    table.sort(removed, function(a, b) return num(a.id, 0) < num(b.id, 0) end)

    local resId = (cureType == 0) and M.CURE_RES_FLESH or M.CURE_RES_MIND
    if resValue(store, resId) < 1 then
        return reply(E_INVALID, "治疗药不足 resource=" .. tostring(resId))
    end

    -- ① 扣 1 个灵药；② 移除匹配的伤情状态；③ 推帧
    addRes(store, resId, -1)
    local rmSet = {}
    for _, st in ipairs(removed) do rmSet[st] = true end
    local kept = {}
    for _, st in pairs(statuses) do
        if not rmSet[st] then kept[#kept + 1] = st end
    end
    table.sort(kept, function(a, b)
        local ai = (type(a) == "table") and num(a.id, 0) or 0
        local bi = (type(b) == "table") and num(b.id, 0) or 0
        return ai < bi
    end)
    actor.statuses = kept

    for _, st in ipairs(removed) do
        local rm = pbwrap.new("ThingMsg_pb", "RemoveStatusSC")
        rm.uid = actor.uid
        rm.id = num(st.id, 0)
        ctx.respond(THING_CMD, ThingPB.eRemoveStatusSC, rm)
    end
    respondResourceRefresh(ctx, store)
    reply(OK, "")
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[SERVICEDBG] CureActor 移除 %d 条状态，消耗资源 %d×1", #removed, resId))
    return nil
end

--------------------------------------------------------------------------------
-- 3. 退休：ActorApplyForRetireCS(1173) / RetireAllActorsOutOfTeamCS(1175)
--------------------------------------------------------------------------------
local function hasAgePerk(actor)
    local st = type(actor) == "table" and actor.statuses
    if type(st) ~= "table" then return false end
    for _, s in pairs(st) do
        if type(s) == "table" and M.AGE_PERKS[num(s.statusId, -1)] then return true end
    end
    return false
end

-- 与客户端 Actor:getPension（actor.dec:1070-1078）同公式；配置缺失按 0 处理不抛错
local function computePension(store, actor)
    local p = actor.props or {}
    local level = num(p[P.CREATURE_PROP_LVL], 1)
    local row = cfgGet(rawget(_G, "LevelUpConfig"), level)
    local rate = row and num(row.pensionRate, 0) or 0
    if rate <= 0 then return 0 end
    local user = ensureUser(store)
    local props = userProps(user)
    local now = num(props[P.USER_PROP_TIME], num(user.worldTime, 0))
    local joinMonth = num(p[P.ACTOR_PROP_JOIN_TEAM_MONTH], 0)
    local factor = math.min(math.floor((now - joinMonth) / 36), 20)
    if factor < 0 then factor = 0 end
    local silver = math.floor(rate / 10000 * level * factor)
    if silver < 0 then silver = 0 end
    return silver
end

-- 从所有编队组移除 dbId；返回变更列表：
--   { gid, ids, name } 普通组（全量重发） / { gid=15, delta=-dbId } 特别关注
local function removeActorFromGroups(store, dbid)
    local changed = {}
    local groups = store.actorGroups
    if type(groups) ~= "table" then return changed end
    local gids = {}
    for gid in pairs(groups) do gids[#gids + 1] = gid end
    table.sort(gids, function(a, b)
        if type(a) == "number" and type(b) == "number" then return a < b end
        return tostring(a) < tostring(b)
    end)
    for _, gid in ipairs(gids) do
        local g = groups[gid]
        if type(g) == "table" and type(g.actors) == "table" then
            local hit, ids = false, {}
            for _, v in ipairs(g.actors) do
                if num(v, -1) == dbid then hit = true else ids[#ids + 1] = v end
            end
            if hit then
                g.actors = ids
                if gid == 15 then
                    changed[#changed + 1] = { gid = 15, delta = -dbid }
                else
                    changed[#changed + 1] = { gid = gid, ids = ids, name = g.name or "" }
                end
            end
        end
    end
    return changed
end

local function emitGroupFrames(ctx, store, changed)
    if type(changed) ~= "table" or #changed == 0 then return end
    local okT, Thing = pcall(require, "logic.thing")
    if not (okT and type(Thing) == "table" and type(Thing.buildActorGroupSC) == "function") then return end
    for _, c in ipairs(changed) do
        local msg
        if c.delta then
            msg = Thing.buildActorGroupSC(store, c.gid, { c.delta }, "")
        else
            msg = Thing.buildActorGroupSC(store, c.gid, c.ids, c.name)
        end
        ctx.respond(THING_CMD, ThingPB.eCreateActorGroupCSC, msg)
    end
end

-- ThingMsg.eActorApplyForRetireCS(1173) -> eActorApplyForRetireSC(1174)
function M.applyForRetireReq(ctx, req)
    local store = ctx and ctx.store
    if type(store) ~= "table" or type(ctx.respond) ~= "function" then return nil end
    local actorDBId = num(req and req.actorId, 0)

    local function fail(code, reason)
        local sc = pbwrap.new("ThingMsg_pb", "ActorApplyForRetireSC")
        sc.gameErrCode = code or E_OPWRONG
        sc.actorId = actorDBId
        ctx.respond(THING_CMD, ThingPB.eActorApplyForRetireSC, sc)
        print(string.format("[SERVICEDBG] ActorApplyForRetire 拒绝 actor=%s err=%s 原因=%s",
            tostring(actorDBId), tostring(code), tostring(reason)))
        return nil
    end

    if actorDBId <= 0 then return fail(E_NULL, "actorId 无效") end
    local actor = actorByDbId(store, actorDBId)
    if not actor then return fail(E_NULL, "角色不存在") end
    actor.props = actor.props or {}
    if careerOf(actor) ~= C.CAREER.IN_TEAM then
        return fail(E_OPWRONG, "角色生涯状态不是入队(" .. tostring(careerOf(actor)) .. ")")
    end
    if not hasAgePerk(actor) then
        return fail(E_INELIG, "角色没有年龄特性(50/65/80/95)，不具备退休资格")
    end
    local pension = computePension(store, actor)
    local silver = getSilver(store)
    if silver < pension then
        return fail(E_SILVER, string.format("银币不足以支付退休金 need=%d have=%d", pension, silver))
    end

    -- 扣退休金 -> 转 RETIREMENT -> 属性刷新 -> 摘编队组
    if pension > 0 then setSilver(store, silver - pension, ctx) end
    actor.props[P.ACTOR_PROP_CAREER_STATUS] = C.CAREER.RETIREMENT
    local user = ensureUser(store)
    actor.retiredAt = num(userProps(user)[P.USER_PROP_TIME], num(user.worldTime, 0))
    actor.retirePension = pension
    respondBrushActorProps(ctx, actor, { P.ACTOR_PROP_CAREER_STATUS }, { C.CAREER.RETIREMENT })
    local changed = removeActorFromGroups(store, actorDBId)
    emitGroupFrames(ctx, store, changed)

    local sc = pbwrap.new("ThingMsg_pb", "ActorApplyForRetireSC")
    sc.gameErrCode = OK
    sc.actorId = actorDBId
    ctx.respond(THING_CMD, ThingPB.eActorApplyForRetireSC, sc)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[SERVICEDBG] ActorApplyForRetire 成功 actor=%d 退休金=%d 摘组=%d",
        actorDBId, pension, #changed))
    return nil
end

-- ThingMsg.eRetireAllActorsOutOfTeamCS(1175) -> eRetireAllActorsOutOfTeamSC(1176)
function M.retireAllOutOfTeamReq(ctx, req)
    local store = ctx and ctx.store
    if type(store) ~= "table" or type(ctx.respond) ~= "function" then return nil end

    local function respondAll(code, ids)
        local sc = pbwrap.new("ThingMsg_pb", "RetireAllActorsOutOfTeamSC")
        sc.gameErrCode = code or E_OPWRONG
        pbwrap.fillRepeated(sc, "actorIds", ids or {})
        ctx.respond(THING_CMD, ThingPB.eRetireAllActorsOutOfTeamSC, sc)
        return sc
    end

    local user = ensureUser(store)
    local props = userProps(user)
    local reqUser = num(req and req.userId, 0)
    local myUser = num(props[P.USER_PROP_USERID], num(store.account and store.account.userId, 0))
    if reqUser > 0 and myUser > 0 and reqUser ~= myUser then
        respondAll(E_OPWRONG, {})
        print(string.format("[SERVICEDBG] RetireAll 拒绝 userId 不匹配 req=%s mine=%s",
            tostring(reqUser), tostring(myUser)))
        return nil
    end

    -- 特别关注组(15)：被关注的角色不参与一键退休（actorPart.dec:105）
    local follow = {}
    local g15 = store.actorGroups and store.actorGroups[15]
    if type(g15) == "table" and type(g15.actors) == "table" then
        for _, v in ipairs(g15.actors) do
            if num(v, 0) > 0 then follow[num(v, 0)] = true end
        end
    end

    local cand = {}
    for uid, actor in pairs(store.actors or {}) do
        if type(actor) == "table" then
            local dbid = dbIdOf(actor, uid)
            if careerOf(actor) == C.CAREER.WAIT_JOIN and hasAgePerk(actor) and not follow[dbid] then
                cand[#cand + 1] = { actor = actor, dbid = dbid, uid = num(uid, 0) }
            end
        end
    end
    table.sort(cand, function(a, b)
        if a.dbid ~= b.dbid then return a.dbid < b.dbid end
        return a.uid < b.uid
    end)

    local ids = {}
    local now = num(props[P.USER_PROP_TIME], num(user.worldTime, 0))
    for _, c in ipairs(cand) do
        c.actor.props = c.actor.props or {}
        c.actor.props[P.ACTOR_PROP_CAREER_STATUS] = C.CAREER.RETIREMENT
        c.actor.retiredAt = now
        c.actor.retirePension = 0
        respondBrushActorProps(ctx, c.actor, { P.ACTOR_PROP_CAREER_STATUS }, { C.CAREER.RETIREMENT })
        local changed = removeActorFromGroups(store, c.dbid)
        emitGroupFrames(ctx, store, changed)
        ids[#ids + 1] = c.dbid
    end

    respondAll(OK, ids)
    if #cand > 0 and ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[SERVICEDBG] RetireAll 候选=%d 已退休=%s", #cand, table.concat(ids, ",")))
    return nil
end

--------------------------------------------------------------------------------
-- 路由（Lead 把 "logic.services" 并入 init.lua 的 modules 列表后生效）
--------------------------------------------------------------------------------
M.ROUTES = {
    { BARBER_CMD, BARBER_MOD.eBarberUnlockDescentCSC, M.unlockBarberDescentReq,
      "理发师解锁外观（LootConfig unLockCost=30053 水晶×25）-> UnlocBarberDescentSC(7001/1001)" },
    { BARBER_CMD, BARBER_MOD.eBarberSetDescentCSC, M.setBarberDescentReq,
      "理发师换发型/胡须/纹身 -> GetDescentSC + SetBarberDescentSC + 银币刷新(7001/1002)" },
    { THING_CMD, ThingPB.eCureActorCSC, M.cureActorReq,
      "治疗永久伤（灵药 9001/9002）-> RemoveStatusSC + ResourceRefreshSC + CureActorSC(3001/1102)" },
    { THING_CMD, ThingPB.eActorApplyForRetireCS, M.applyForRetireReq,
      "申请退休（在队+年龄特性，扣退休金）-> CAREER_STATUS=7 + ActorApplyForRetireSC(3001/1173→1174)" },
    { THING_CMD, ThingPB.eRetireAllActorsOutOfTeamCS, M.retireAllOutOfTeamReq,
      "一键退休队外老人（候补+年龄特性+未关注）-> CAREER_STATUS=7 + RetireAllActorsOutOfTeamSC(3001/1175→1176)" },
}

return M
