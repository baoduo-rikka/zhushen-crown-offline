--------------------------------------------------------------------------------
-- inventory.lua —— 背包/装备穿戴卸下/丹药使用（离线单机服务端）
--
-- 【协议依据（客户端 .dec 反汇编）】
--   * 装备穿戴：windows/notice/ObtainEquipWnd.dec onSure 调
--       controller_:EquipmentCS(角色uid, 装备实例uid, equip:getSlot())
--     net/GameController.dec EquipmentCS 内部把 loc 减 1 再发线上
--       EquipmentCS{uid=角色uid, equipment=装备实例uid, loc=槽位-1, owner=}
--     槽位由客户端 ConstConfig:getEquipType(装备配置.type).slot 决定：
--       EquipSlot（app/base/global.dec:606-616）
--         MAINHAND=1 OFFHAND=2 HEAD=3 BODY=4 SHOES=5 ORNAMENT=6
--         FASHION_HEAD=7 FASHION_BODY=8
--     windows/edit/EditEquipWnd.dec 卸下时调 EquipmentCS(角色uid, 装备uid, 0)
--       → 线上 loc = -1。
--     回包 ThingFactory:EquipmentSC（thingfactory.dec:364-390）：
--       for i,v in ipairs(ret.equipments) do
--         local equip = GetThing(v)
--         if equip then equipPart:addEquip(i, equip) else equipPart:removeEquip(i) end
--       end
--     ⇒ ret.equipments 是「按下标=槽位号」的整表快照，空槽必须补 0 占位保持
--       稠密（不能留 nil 洞）；替换时把该槽 uid 换成新 uid，客户端 addEquip 内
--       部会先 removeEquip(old)。EquipmentSC 没有 errCode 字段，非法请求的处
--       理是「不改状态、回当前快照让客户端回滚」。
--   * 属性变化：ThingFactory:ThingBrushProp（thingfactory.dec:277-310）读
--       ThingBrushPropMsgSC{uid, propID, valueType=0, intValue} 并
--       thing:setProp(propID, value, true) 刷新面板；uid 为角色（Actor）id。
--     本模块把 EquipmentConfig 的 atk 累加到 CREATURE_PROP_PATK(25)、pdef
--     累加到 CREATURE_PROP_PDEF(26)；卸下/替换按差值精确回退。实际真表：
--       武器 atk 3..208；护甲(type 71/72/73) pdef 0..148；盾牌无 atk/pdef。
--     str=需求力量、wgt=重量、hitrate/blockrate 是系数/概率，不是平加属性，
--     因此不映射进 PHIT/BLK。
--   * 丹药：windows/castle/alchemy/AlchemyPillWnd.dec:98-127 读
--       ResouceConfig:get(resourceId).perkId / perkGroup / duration，
--       数量取 ResourcePart:getResValue(id)，已服状态
--       statusPart:getStatusById(perkId)，剩余月份 =
--       status.gotMonth - user:getProp(USER_PROP_TIME)。
--     AlchemyUsePillSureWnd.dec:53-58 发 DrugActorCS{actorId, resourceId, num}
--       （界面限制 1..20）。回包 DrugActorSC{errCode, actorId} 后窗口整表刷新
--       （AlchemyPillWnd.dec:170-182），所以状态帧与资源刷新帧必须先于
--       DrugActorSC 发出。
--     StatusPart:addStatus（status.dec:122-174）：data.id 是状态实例 id，
--       data.statusId 是 StatusConfig 键；同 id 重复 addStatus 会直接 return。
--     续服同种丹药：先 RemoveStatusSC{uid, id=旧实例id}，再 AddStatusSC 新实例。
--   * 资源刷新：ResourcePartSC 同样用于 eResourceRefreshSC（Go voyage
--     RunGameState 注册），内容为 part.buildResourcePartSC(part.resourceEntries)。
--
-- 【存档结构（store，随 data/store.lua JSON 持久化）】
--   store.things[uid]        = { uid, goodsId, itemId, count=1, kind="goods" }
--   store.actors[uid].equip  = { [槽位1..8] = 装备实例uid }
--   store.actors[uid].equipBonus = { [属性号] = 已累加的装备加成 }
--   store.actors[uid].statuses   = { {statusId, creator, turns=0, id, gotMonth, gotFrom=0}, ... }
--   store.nextStatusId       = 已分配的最大状态实例 id
--   store.resources[id]      = { value, gen, lastYear, curYear }（丹药数量）
--
-- 【登录补发】Lead 在 login.flushPendingGroups 的 PackageSC 帧之后调用
--   inventory.buildLoginFrames(store) 并把返回帧逐条 ctx.respond 即可
--   （EquipmentSC 依赖 PackageSC 已初始化 PackagePart；状态 AddStatusSC 同批）。
--------------------------------------------------------------------------------
local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local SC = require "logic.shopcfg"

local P = C.prop or {}

local MAX_SLOT = 8

-- 装备类型 → 槽位回退表（客户端 cfg const.equipments 的 type→slot 字段）
--   1..60 武器 → 1 主手；61..66 盾/书 → 2 副手；
--   71 头 → 3；72 身 → 4；73 脚 → 5；74 饰品 → 6；91 时装头 → 7；92/95 时装身 → 8
local SLOT_OF_TYPE = {
    [71] = 3, [72] = 4, [73] = 5, [74] = 6,
    [91] = 7, [92] = 8, [95] = 8,
}

local function num(v, default)
    local n = tonumber(v)
    if n == nil then return default or 0 end
    return n
end

local function subid(name, default)
    local t = C.pb and C.pb.Thing
    if type(t) == "table" and type(t[name]) == "number" then return t[name] end
    return SC.enum("ThingMsg_pb", name, default)
end

local function errval(name, default)
    return SC.err(name, default)
end

local PR_OCCUP = (type(P.CREATURE_PROP_OCCUP) == "number") and P.CREATURE_PROP_OCCUP or 6
local PR_PATK  = (type(P.CREATURE_PROP_PATK) == "number") and P.CREATURE_PROP_PATK or 25
local PR_PDEF  = (type(P.CREATURE_PROP_PDEF) == "number") and P.CREATURE_PROP_PDEF or 26
local PR_TIME  = (type(P.USER_PROP_TIME) == "number") and P.USER_PROP_TIME or 248

M.SLOT_NAMES = {
    [1] = "MAINHAND", [2] = "OFFHAND", [3] = "HEAD", [4] = "BODY",
    [5] = "SHOES", [6] = "ORNAMENT", [7] = "FASHION_HEAD", [8] = "FASHION_BODY",
}

--------------------------------------------------------------------------------
-- 配置/槽位
--------------------------------------------------------------------------------
-- 取装备定义行（EquipmentConfig）
function M.equipRowOfThing(store, thingUid)
    local t = store and store.things and store.things[thingUid]
    if type(t) ~= "table" then return nil, nil end
    local goodsId = num(t.goodsId or t.itemId, 0)
    local row = SC.row("EquipmentConfig", goodsId)
    return row, t
end

-- 由装备定义行求槽位：优先客户端 ConstConfig:getEquipType(type).slot，退回静态表
function M.slotOfRow(row)
    if type(row) ~= "table" then return nil end
    local t = num(row.type, 0)
    local cc = rawget(_G, "ConstConfig")
    if type(cc) == "table" and type(cc.getEquipType) == "function" then
        local ok, et = pcall(function() return cc:getEquipType(t) end)
        if ok and type(et) == "table" and tonumber(et.slot) then
            return num(et.slot, nil)
        end
    end
    local s = SLOT_OF_TYPE[t]
    if s then return s end
    if t >= 1 and t <= 60 then return 1 end
    if t >= 61 and t <= 66 then return 2 end
    return nil
end

-- 职业限制（仅当客户端 ConstConfig + JobConfig 都存在时校验；缺配置时不拦）
local function jobAllows(actor, row, slot)
    local cc = rawget(_G, "ConstConfig")
    local jc = rawget(_G, "JobConfig")
    if type(cc) ~= "table" or type(cc.getEquipType) ~= "function" then return true end
    if type(jc) ~= "table" or type(jc.get) ~= "function" then return true end
    local occ = tonumber(actor.props and actor.props[PR_OCCUP]) or 0
    local ok, job = pcall(function() return jc:get(occ) end)
    if not (ok and type(job) == "table") then return true end
    local etype = num(row.type, 0)
    if slot == 1 or slot == 2 then
        -- 真表核对（jobs.lua 解包数据）：游戏内 JobConfig 的 weapontypes 全部为空表，
        -- 客户端 Actor:canWearWeapon 在空表时会 false，只能用真实客户端运行期数据才准；
        -- 离线服务端不做过度拦截：仅当 weapontypes 是非空映射且明确不含该武器类型时才拒绝。
        if type(job.weapontypes) == "table" and next(job.weapontypes) ~= nil then
            local allowed = job.weapontypes[etype]
            if allowed == nil then allowed = job.weapontypes[tostring(etype)] end
            if allowed == nil or allowed == false or allowed == 0 then return false end
        end
        return true
    elseif slot == 3 or slot == 4 or slot == 5 then
        -- 真表 armortype 为 1..4，装备 armor 为 0..（0=不限/未知）；仅当两侧都为正数
        -- 且不同才拒绝，避免把 armor=0 的通用防具误拒。
        local jt = tonumber(job.armortype) or 0
        local ea = tonumber(row.armor) or 0
        if jt > 0 and ea > 0 and jt ~= ea then return false end
        return true
    end
    return true
end

--------------------------------------------------------------------------------
-- 存档字段辅助
--------------------------------------------------------------------------------
local function actorOf(store, actorUid)
    if type(store) ~= "table" or type(store.actors) ~= "table" then return nil end
    return store.actors[actorUid]
end

local function ensureEquip(actor)
    if type(actor.equip) ~= "table" then actor.equip = {} end
    return actor.equip
end

local function ensureStatuses(actor)
    if type(actor.statuses) ~= "table" then actor.statuses = {} end
    return actor.statuses
end

local function equippedByOther(store, selfUid, thingUid)
    for aid, a in pairs(store.actors or {}) do
        if tonumber(aid) ~= tonumber(selfUid) and type(a) == "table" and type(a.equip) == "table" then
            for s, u in pairs(a.equip) do
                if num(u, -1) == num(thingUid, -2) then return tonumber(aid), num(s, 0) end
            end
        end
    end
    return nil
end

--------------------------------------------------------------------------------
-- 属性加成：atk → PATK、pdef → PDEF（按当前已装备实例汇总）
--------------------------------------------------------------------------------
function M.computeBonus(store, actor)
    local bonus = {}
    local eq = (type(actor) == "table" and type(actor.equip) == "table") and actor.equip or {}
    local slots = {}
    for s in pairs(eq) do slots[#slots + 1] = s end
    table.sort(slots, function(a, b) return tostring(a) < tostring(b) end)
    for _, s in ipairs(slots) do
        local row = M.equipRowOfThing(store, eq[s])
        if row then
            local atk = num(row.atk, 0)
            local pdef = num(row.pdef, 0)
            if atk ~= 0 then bonus[PR_PATK] = (bonus[PR_PATK] or 0) + atk end
            if pdef ~= 0 then bonus[PR_PDEF] = (bonus[PR_PDEF] or 0) + pdef end
        end
    end
    return bonus
end

-- 重算并写回 actor.props，返回发生变化的属性列表（不负责发帧）
function M.recalcActor(store, actor)
    local old = (type(actor.equipBonus) == "table") and actor.equipBonus or {}
    local new = M.computeBonus(store, actor)
    actor.props = actor.props or {}
    local seen, ids = {}, {}
    for id in pairs(old) do if not seen[id] then seen[id] = true; ids[#ids + 1] = id end end
    for id in pairs(new) do if not seen[id] then seen[id] = true; ids[#ids + 1] = id end end
    table.sort(ids)
    local changed = {}
    for _, id in ipairs(ids) do
        local delta = num(new[id], 0) - num(old[id], 0)
        if delta ~= 0 then
            local cur = tonumber(actor.props[id]) or 0
            actor.props[id] = cur + delta
            changed[#changed + 1] = { propID = id, value = actor.props[id], delta = delta }
        end
    end
    actor.equipBonus = {}
    for id, v in pairs(new) do if v ~= 0 then actor.equipBonus[id] = v end end
    return changed
end

-- 发属性变化帧（ThingBrushPropMsgSC，每属性一条）
function M.emitBrush(ctx, actor, changed)
    local uid = tonumber(actor.uid) or 0
    for _, ch in ipairs(changed or {}) do
        local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
        msg.uid = uid
        msg.propID = ch.propID
        msg.valueType = 0
        msg.intValue = ch.value
        ctx.respond(C.cmd.THING, subid("eBrushPropSC", 1005), msg)
    end
end

--------------------------------------------------------------------------------
-- 帧构造
--------------------------------------------------------------------------------
-- 构造 EquipmentSC 整表快照（equipments[1..8]，空槽为 0，稠密）
function M.buildEquipmentSC(store, actorUid)
    local actor = actorOf(store, actorUid)
    local eq = (type(actor) == "table" and type(actor.equip) == "table") and actor.equip or {}
    local msg = pbwrap.new("ThingMsg_pb", "EquipmentSC")
    msg.uid = actorUid or 0
    local arr = {}
    for slot = 1, MAX_SLOT do
        arr[slot] = num(eq[slot], 0)
    end
    pbwrap.fillRepeated(msg, "equipments", arr)
    return msg
end

-- 构造 AddStatusSC{uid, statusInfo}
function M.buildAddStatusSC(actorUid, info)
    local msg = pbwrap.new("ThingMsg_pb", "AddStatusSC")
    msg.uid = actorUid or 0
    local si = msg.statusInfo
    si.statusId = info.statusId
    si.creator = info.creator or actorUid or 0
    si.turns = info.turns or 0
    si.id = info.id
    si.gotMonth = info.gotMonth or 0
    si.gotFrom = info.gotFrom or 0
    return msg
end

local function respondEquipment(ctx, store, actorUid)
    local msg = M.buildEquipmentSC(store, actorUid)
    ctx.respond(C.cmd.THING, subid("eEquipmentSC", 1016), msg)
    return msg
end

--------------------------------------------------------------------------------
-- 装备请求：EquipmentCS（1017）→ EquipmentSC（1016）+ 属性帧
--   req.uid=角色uid  req.equipment=装备实例uid
--   req.loc < 0  → 卸下（客户端卸下发 loc=0，被 GameController 减 1）
--   req.loc >= 0 → 穿到槽位 loc+1（1..8）
--------------------------------------------------------------------------------
function M.equipmentReq(ctx, req)
    local store = ctx.store or {}
    local actorUid = num(req and req.uid, 0)
    local equipUid = num(req and req.equipment, 0)
    local loc = num(req and req.loc, 0)

    local actor = actorOf(store, actorUid)
    if not actor then
        print(string.format("[INVDBG] 装备请求忽略：角色不存在 uid=%s equip=%s loc=%s",
            tostring(actorUid), tostring(equipUid), tostring(loc)))
        return nil
    end
    if type(actor.uid) ~= "number" then actor.uid = actorUid end
    local eq = ensureEquip(actor)

    local function reject(reason)
        -- EquipmentSC 无 errCode：保持状态不变，回当前快照让客户端回滚
        respondEquipment(ctx, store, actorUid)
        print(string.format("[INVDBG] 装备请求拒绝 uid=%d equip=%s loc=%s 原因=%s",
            actorUid, tostring(equipUid), tostring(loc), tostring(reason)))
        return nil
    end

    if equipUid <= 0 then return reject("装备实例uid非法") end

    ---------------------------------------------------------------------------
    -- 卸下：loc < 0
    ---------------------------------------------------------------------------
    if loc < 0 then
        local foundSlot = nil
        for s, u in pairs(eq) do
            if num(u, -1) == equipUid then foundSlot = num(s, 0); break end
        end
        if not foundSlot then
            respondEquipment(ctx, store, actorUid)
            print(string.format("[INVDBG] 卸下忽略：角色%d 未装备 uid=%d（幂等）", actorUid, equipUid))
            return nil
        end
        eq[foundSlot] = nil
        local changed = M.recalcActor(store, actor)
        respondEquipment(ctx, store, actorUid)
        M.emitBrush(ctx, actor, changed)
        print(string.format("[INVDBG] 卸下装备 角色=%d 装备=%d 槽位=%d 属性变化=%d 项",
            actorUid, equipUid, foundSlot, #changed))
        return nil
    end

    ---------------------------------------------------------------------------
    -- 穿戴 / 替换：loc >= 0，目标槽位 = loc + 1
    ---------------------------------------------------------------------------
    local row = M.equipRowOfThing(store, equipUid)
    if not row then return reject("装备实例不存在或EquipmentConfig缺失") end
    if num(row.isVirtual, 0) > 0 then return reject("虚拟装备不可穿戴") end
    local slot = M.slotOfRow(row)
    local wantSlot = loc + 1
    if not slot or wantSlot < 1 or wantSlot > MAX_SLOT then return reject("非法槽位") end
    if slot ~= wantSlot then
        return reject(string.format("槽位不匹配 请求=%d 装备实际=%d", wantSlot, slot))
    end
    if not jobAllows(actor, row, slot) then return reject("职业/护甲类型不满足穿戴条件") end
    local otherUid = equippedByOther(store, actorUid, equipUid)
    if otherUid then return reject("装备已被其他角色穿戴 actor=" .. tostring(otherUid)) end

    if num(eq[slot], 0) == equipUid then
        -- 已经穿在该槽：幂等，回快照即可（不加属性）
        respondEquipment(ctx, store, actorUid)
        print(string.format("[INVDBG] 穿戴幂等 角色=%d 装备=%d 槽位=%d", actorUid, equipUid, slot))
        return nil
    end

    -- 若该实例被同一角色误放在别的槽（异常存档），先清掉旧槽
    for s, u in pairs(eq) do
        if num(s, 0) ~= slot and num(u, -1) == equipUid then eq[s] = nil end
    end
    local oldUid = eq[slot]
    eq[slot] = equipUid
    local changed = M.recalcActor(store, actor)
    respondEquipment(ctx, store, actorUid)
    M.emitBrush(ctx, actor, changed)
    print(string.format("[INVDBG] 穿戴装备 角色=%d 装备=%d goodsId=%d 槽位=%d(%s) 替换旧=%s 属性变化=%d 项",
        actorUid, equipUid, num(row.id, 0), slot, tostring(M.SLOT_NAMES[slot] or "?"),
        tostring(oldUid or "无"), #changed))
    return nil
end

--------------------------------------------------------------------------------
-- 丹药：DrugActorCS（1140）→ RemoveStatusSC? + AddStatusSC + ResourceRefreshSC + DrugActorSC（1141）
--------------------------------------------------------------------------------
local function emitResourceRefresh(ctx, store)
    local okP, part = pcall(require, "logic.part")
    if not (okP and type(part) == "table") then return nil end
    if type(part.resourceEntries) ~= "function" or type(part.buildResourcePartSC) ~= "function" then return nil end
    local okE, res = pcall(part.resourceEntries, store)
    if not (okE and res) then return nil end
    local okM, msg = pcall(part.buildResourcePartSC, res)
    if not (okM and msg) then return nil end
    ctx.respond(C.cmd.THING, subid("eResourceRefreshSC", 1043), msg)
    return msg
end

local function nextStatusId(store)
    local maxId = tonumber(store.nextStatusId) or 0
    for _, a in pairs(store.actors or {}) do
        if type(a) == "table" and type(a.statuses) == "table" then
            for _, st in pairs(a.statuses) do
                local v = tonumber(st.id) or 0
                if v > maxId then maxId = v end
            end
        end
    end
    store.nextStatusId = maxId + 1
    return store.nextStatusId
end

-- 查角色身上指定 statusId（= ResouceConfig.perkId）的状态
function M.findStatus(actor, statusId)
    if type(actor) ~= "table" or type(actor.statuses) ~= "table" then return nil end
    for _, st in pairs(actor.statuses) do
        if tonumber(st.statusId) == tonumber(statusId) then return st end
    end
    return nil
end

function M.drugActorReq(ctx, req)
    local store = ctx.store or {}
    local actorId = num(req and req.actorId, 0)
    local resourceId = num(req and req.resourceId, 0)
    local takeNum = num(req and req.num, 0)

    local function reply(errCode, reason)
        local sc = pbwrap.new("ThingMsg_pb", "DrugActorSC")
        sc.errCode = errCode
        sc.actorId = actorId
        ctx.respond(C.cmd.THING, subid("eDrugActorSC", 1141), sc)
        print(string.format("[INVDBG] 使用丹药%s 角色=%d 资源=%d 数量=%s err=%s 原因=%s",
            errCode == errval("eErrOK", 1) and "成功" or "拒绝", actorId, resourceId,
            tostring(takeNum), tostring(errCode), tostring(reason or "")))
        return sc
    end

    local actor = actorOf(store, actorId)
    if not actor then return reply(errval("eErrUnknown", 6666), "角色不存在") end
    local row = SC.row("ResouceConfig", resourceId)
    if not row then return reply(errval("eErrUnknown", 6666), "ResouceConfig无此资源") end
    local perkId = num(row.perkId, 0)
    if perkId <= 0 then return reply(errval("eErrException", 17), "该资源不是可服用丹药(perkId=0)") end
    if takeNum < 1 or takeNum ~= math.floor(takeNum) or takeNum > 20 then
        return reply(errval("eInvalidNum", 2), "数量非法(仅允许1..20整数)")
    end

    store.resources = store.resources or {}
    local ent = store.resources[resourceId]
    local have = 0
    if type(ent) == "table" then have = tonumber(ent.value) or 0 else have = tonumber(ent) or 0 end
    if have < takeNum then
        return reply(errval("eInvalidNum", 2), "数量不足 have=" .. tostring(have))
    end

    local duration = num(row.duration, 0)
    if duration <= 0 then duration = 1 end
    local okT, THING = pcall(require, "logic.thing")
    local user = (okT and type(THING) == "table" and type(THING.ensureUser) == "function") and THING.ensureUser(store) or store.user or {}
    local now = tonumber(user.props and user.props[PR_TIME]) or tonumber(user.worldTime) or 1

    -- 1) 扣资源
    if type(ent) == "table" then
        ent.value = have - takeNum
    else
        store.resources[resourceId] = { value = have - takeNum, gen = 0, lastYear = 0, curYear = 0 }
    end

    -- 2) 状态：同种效果已存在 → 续期（旧实例移除后新实例补上）；否则新增
    local statuses = ensureStatuses(actor)
    local old = M.findStatus(actor, perkId)
    local baseMonth = now
    if old then
        local oldGot = tonumber(old.gotMonth) or 0
        if oldGot > baseMonth then baseMonth = oldGot end
        local remain = {}
        for _, st in ipairs(statuses) do
            if st ~= old then remain[#remain + 1] = st end
        end
        actor.statuses = remain
        statuses = remain
        local rm = pbwrap.new("ThingMsg_pb", "RemoveStatusSC")
        rm.uid = actorId
        rm.id = tonumber(old.id) or 0
        ctx.respond(C.cmd.THING, subid("eRemoveStatusSC", 1015), rm)
    end
    local info = {
        statusId = perkId,
        creator = actorId,
        turns = 0,
        id = nextStatusId(store),
        gotMonth = baseMonth + duration * takeNum,
        gotFrom = 0,
    }
    statuses[#statuses + 1] = info

    -- 3) 帧顺序：状态变化 → 资源刷新 → DrugActorSC 结果
    ctx.respond(C.cmd.THING, subid("eAddStatusSC", 1013), M.buildAddStatusSC(actorId, info))
    emitResourceRefresh(ctx, store)
    return reply(errval("eErrOK", 1), "")
end

--------------------------------------------------------------------------------
-- 登录补发帧：EquipmentSC（每个有装备的角色一条）+ AddStatusSC（每条状态一条）
--   Lead 在 login.flushPendingGroups 的 PackageSC 之后调用：
--     for _, f in ipairs(inv.buildLoginFrames(store)) do
--         ctx.respond(f.cmdID, f.subID, f.msg)
--     end
--------------------------------------------------------------------------------
function M.buildLoginFrames(store)
    local frames = {}
    store = store or {}
    local actors = store.actors or {}
    local aids = {}
    for aid, a in pairs(actors) do
        if type(a) == "table" then
            local n = tonumber(aid) or tonumber(a.uid)
            if n then
                local hasEquip = type(a.equip) == "table" and next(a.equip) ~= nil
                local hasStatus = type(a.statuses) == "table" and #a.statuses > 0
                if hasEquip or hasStatus then aids[#aids + 1] = n end
            end
        end
    end
    table.sort(aids)
    for _, aid in ipairs(aids) do
        local a = actors[aid]
        if type(a) == "table" and type(a.equip) == "table" and next(a.equip) ~= nil then
            frames[#frames + 1] = {
                cmdID = C.cmd.THING,
                subID = subid("eEquipmentSC", 1016),
                msg = M.buildEquipmentSC(store, aid),
                desc = "登录补发装备栏快照 actor=" .. tostring(aid),
            }
        end
    end
    for _, aid in ipairs(aids) do
        local a = actors[aid]
        if type(a) == "table" and type(a.statuses) == "table" then
            local sorted = {}
            for _, st in ipairs(a.statuses) do sorted[#sorted + 1] = st end
            table.sort(sorted, function(x, y) return (tonumber(x.id) or 0) < (tonumber(y.id) or 0) end)
            for _, st in ipairs(sorted) do
                frames[#frames + 1] = {
                    cmdID = C.cmd.THING,
                    subID = subid("eAddStatusSC", 1013),
                    msg = M.buildAddStatusSC(aid, st),
                    desc = "登录补发丹药状态 actor=" .. tostring(aid) .. " statusId=" .. tostring(st.statusId),
                }
            end
        end
    end
    return frames
end

--------------------------------------------------------------------------------
-- 路由导出（Lead 由 M.ROUTES 自动并入）
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.THING, subid("eEquipmentCS", 1017), M.equipmentReq,
      "穿戴/卸下/替换装备 EquipmentCS(1017) -> EquipmentSC(1016)+ThingBrushPropMsgSC(1005)" },
    { C.cmd.THING, subid("eDrugActorCS", 1140), M.drugActorReq,
      "炼金丹药使用 DrugActorCS(1140) -> RemoveStatusSC?/AddStatusSC(1013)/ResourceRefreshSC(1043)/DrugActorSC(1141)" },
}

return M
