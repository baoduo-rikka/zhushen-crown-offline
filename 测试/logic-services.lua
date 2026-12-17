-- logic-services.lua —— 角色服务类协议单测（理发师 / 治疗 / 退休）
--
-- 覆盖：
--   A. ROUTES 枚举/路由表与 pb 枚举一致
--   B. 理发师：BarberPartSC 登录补发（每会话一次 + onLoginGame 重置）
--   C. 理发师：UnlockBarberDescentCS 成功/已拥有/不可解锁/未知/声望不足/水晶不足
--   D. 理发师：SetBarberDescentCS 成功帧序(银币→GetDescentSC→SetBarberDescentSC)与失败分支
--   E. 理发师：解锁后佩戴需声望的收费发型；存档往返后 unlocked/current 保留
--   F. 治疗：按 status 伤情 + 灵药 9001/9002 扣费、只移除对应永久伤、无伤拒绝、药不足拒绝
--   G. 退休：ApplyForRetire 成功（扣退休金/CAREER_STATUS=7/组更新/帧序）与失败分支
--   H. 退休：RetireAllActorsOutOfTeam 只退候补+有年龄特性+未关注，幂等；userId 不匹配拒绝
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter services

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

--------------------------------------------------------------------------------
-- 假配置（真机为客户端全局表；纯 Lua 环境按约定 pcall/rawget 兜底）
--------------------------------------------------------------------------------
_G.BarberConfig = {
    barbers = {
        [155] = {
            id = 155,
            part = {
                hair = {
                    { descentID = 1101001, name = "hair_1101001", needPrestigeType = 1, needPrestigeLv = 2, silver = 200 },
                    { descentID = 1113001, name = "hair_1113001", needPrestigeType = 0, needPrestigeLv = 0, silver = 200 },
                    { descentID = 1113002, name = "hair_1113002", needPrestigeType = 0, needPrestigeLv = 0, silver = 200 },
                    { descentID = 1101901, name = "hair_1101901", needPrestigeType = 1, needPrestigeLv = 5, silver = 500, unLockCost = 30053 },
                },
                tattoo = {
                    { descentID = 1301000, name = "tattoo_1301000", needPrestigeType = 0, needPrestigeLv = 0, silver = 100 },
                    { descentID = 1301017, name = "tattoo_1301017", needPrestigeType = 1, needPrestigeLv = 4, silver = 500, unLockCost = 30053 },
                },
                beard = {
                    { descentID = 1501000, name = "beard_1501000", needPrestigeType = 0, needPrestigeLv = 0, silver = 200 },
                },
            },
        },
    },
}

local PRESTIGE = {
    [0] = { lv1 = 0, lv2 = 4000, lv3 = 15000, lv4 = 150000, lv5 = 1200000, lv6 = 10000000 },
    [1] = { lv1 = 0, lv2 = 3200, lv3 = 12000, lv4 = 100000, lv5 = 800000, lv6 = 5000000 },
}
_G.PrestigeConfig = {
    get = function(self, id) return PRESTIGE[tonumber(id)] end,
    getLevel = function(self, id, value)
        local p = PRESTIGE[tonumber(id)]
        if not p then return 0 end
        if value < p.lv1 then return 0
        elseif value < p.lv2 then return 1
        elseif value < p.lv3 then return 2
        elseif value < p.lv4 then return 3
        elseif value < p.lv5 then return 4
        elseif value < p.lv6 then return 5
        else return 6 end
    end,
}

local DESC = {
    [1101001] = { part_id = 1101001, part_type = "hair", give_weights = 0 },
    [1113001] = { part_id = 1113001, part_type = "hair", give_weights = 0 },
    [1113002] = { part_id = 1113002, part_type = "hair", give_weights = 0 },
    [1101901] = { part_id = 1101901, part_type = "hair", give_weights = 0 },
    [1301000] = { part_id = 1301000, part_type = "tattoo", give_weights = 0 },
    [1301017] = { part_id = 1301017, part_type = "tattoo", give_weights = 0 },
    [1501000] = { part_id = 1501000, part_type = "beard", give_weights = 0 },
}
_G.DescentConfig = { get = function(self, id) return DESC[tonumber(id)] end }

local PERKS = {
    [50]  = { gotType = 1, duration = 180, woundType = 1 },
    [65]  = { gotType = 1, duration = 180, woundType = 1 },
    [80]  = { gotType = 1, duration = 180, woundType = 1 },
    [95]  = { gotType = 1, duration = 0,   woundType = 1 },
    [501] = { gotType = 2, duration = 0,   woundType = 1 },   -- 永久肉体伤（可治 type0）
    [502] = { gotType = 5, duration = 0,   woundType = 2 },   -- 永久精神伤（可治 type1）
    [503] = { gotType = 2, duration = 180, woundType = 1 },   -- 临时伤（不可直接治）
    [504] = { gotType = 1, duration = 0,   woundType = 1 },   -- 非受伤滤表 gotType=1
}
_G.PerkConfig = { get = function(self, id) return PERKS[tonumber(id)] end }
_G.ConstConfig = { perksInjuredFilter = { 2, 5, 6, 8 } }
_G.LootConfig = {
    get = function(self, id)
        if tonumber(id) == 30053 then
            return { loot_group_id = 30053, rewards = { { type = 3, num = 25, id = 0 } } }
        end
        return nil
    end,
}
-- 30 级 pensionRate=40000；worldTime=100、JOIN_TEAM_MONTH=0 ⇒ floor(40000/10000*30*floor(100/36))=240
_G.LevelUpConfig = {
    get = function(self, level)
        if tonumber(level) == 30 then return { level = 30, pensionRate = 40000 } end
        if tonumber(level) == 1 then return { level = 1, pensionRate = 10000 } end
        return nil
    end,
}

--------------------------------------------------------------------------------
-- 模块与常量
--------------------------------------------------------------------------------
local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local Thing = require "logic.thing"
local Descent = require "logic.descent"
local SV = require "logic.services"

local P = C.prop
local BARBER_MOD = pbwrap.mod("BarberMsg_pb")
local BARBER_CMD = BARBER_MOD and pbwrap.mod("GlobalMsgDef_pb").eBarberMsg or 7001
local THING_CMD = C.cmd.THING
local OK = 1
local E_INVALID = 2
local E_NULL = 4
local E_OPWRONG = 12
local E_INELIG = 13
local E_SILVER = 21

--------------------------------------------------------------------------------
-- 测试助手
--------------------------------------------------------------------------------
local function newStore()
    local s = Store.newGame()
    local user = Thing.ensureUser(s)
    s.account.userId = 7
    user.worldTime = 100
    user.props = user.props or {}
    user.props[P.USER_PROP_TIME] = 100
    user.props[P.USER_PROP_USERID] = 7
    user.silver = 50000
    user.props[P.USER_PROP_SILVER] = 50000
    user.crystal = 500
    user.props[P.USER_PROP_CRYSTAL] = 500
    return s, user
end

local function addActor(s, opts)
    opts = opts or {}
    local actor = Thing.createActor(s, {
        name = opts.name or "测试角色",
        kind = "role",
        props = opts.props,
    })
    actor.props[P.ACTOR_PROP_CAREER_STATUS] = (opts.career ~= nil) and opts.career or 0
    actor.statuses = opts.statuses or {}
    if opts.dbId then actor.props[P.ACTOR_PROP_ACTORID] = opts.dbId end
    Descent.ensureActorDescent(s, actor)
    if opts.parts then
        actor.descent.partIds = opts.parts
        actor.descent.giveWeights = {}
        for i = 1, #opts.parts do actor.descent.giveWeights[i] = 0 end
    end
    return actor
end

local function newCtx(store)
    local ctx = { role = "game", store = store, frames = {}, dirty = 0 }
    ctx.respond = function(cmd, sub, msg)
        ctx.frames[#ctx.frames + 1] = { cmd = cmd, sub = sub, msg = msg }
    end
    ctx.store_dirty = function() ctx.dirty = ctx.dirty + 1 end
    return ctx
end

local function framesOf(ctx, cmd, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmd and f.sub == sub then out[#out + 1] = f end
    end
    return out
end
local function frameOf(ctx, cmd, sub)
    return framesOf(ctx, cmd, sub)[1]
end
local function indexOfFrame(ctx, cmd, sub)
    for i, f in ipairs(ctx.frames) do
        if f.cmd == cmd and f.sub == sub then return i end
    end
    return nil
end
local function dbId(actor)
    return actor.props[P.ACTOR_PROP_ACTORID] or actor.uid
end
local function partsContain(actor, id)
    for _, v in ipairs(actor.descent.partIds or {}) do
        if v == id then return true end
    end
    return false
end
local function roundtrip(s)
    local text = Store.encode(s)
    return Store.restoreNumericKeys(Store.decode(text), 0)
end

--------------------------------------------------------------------------------
env.section("A. ROUTES 与 pb 枚举/字段名核对")
--------------------------------------------------------------------------------
do
    eq(BARBER_CMD, 7001, "eBarberMsg cmd=7001")
    eq(THING_CMD, 3001, "eThingMsg cmd=3001")
    eq(BARBER_MOD.eBarberPartSC, 1000, "eBarberPartSC=1000")
    eq(BARBER_MOD.eBarberUnlockDescentCSC, 1001, "eBarberUnlockDescentCSC=1001")
    eq(BARBER_MOD.eBarberSetDescentCSC, 1002, "eBarberSetDescentCSC=1002")
    eq(C.pb.Thing.eCureActorCSC, 1102, "eCureActorCSC=1102")
    eq(C.pb.Thing.eActorApplyForRetireCS, 1173, "eActorApplyForRetireCS=1173")
    eq(C.pb.Thing.eActorApplyForRetireSC, 1174, "eActorApplyForRetireSC=1174")
    eq(C.pb.Thing.eRetireAllActorsOutOfTeamCS, 1175, "eRetireAllActorsOutOfTeamCS=1175")
    eq(C.pb.Thing.eRetireAllActorsOutOfTeamSC, 1176, "eRetireAllActorsOutOfTeamSC=1176")

    eq(type(SV.ROUTES), "table", "M.ROUTES 是表")
    eq(#SV.ROUTES, 5, "ROUTES 共 5 条（理发师 2 + 治疗 1 + 退休 2）")
    local seen = {}
    for _, r in ipairs(SV.ROUTES) do
        seen[tostring(r[1]) .. "/" .. tostring(r[2])] = true
        eq(type(r[3]), "function", "路由 handler 是函数 " .. tostring(r[1]) .. "/" .. tostring(r[2]))
    end
    ok(seen["7001/1001"] and seen["7001/1002"], "理发师两条路由挂在 7001")
    ok(seen["3001/1102"] and seen["3001/1173"] and seen["3001/1175"], "治疗/退休切在 3001")
end

--------------------------------------------------------------------------------
env.section("B. BarberPartSC 登录补发（每会话一次）")
--------------------------------------------------------------------------------
do
    local s = newStore()
    -- 旧档兼容：没有 store.barber / unlocked 为数组形式
    s.barber = { version = 1, unlocked = { 1101901, 1301017 } }
    SV.onLoginGame(s)
    local f1 = SV.loginFrames(s)
    eq(#f1, 1, "首次登录补发 1 帧")
    eq(f1[1].cmdID, 7001, "BarberPartSC cmd=7001")
    eq(f1[1].subID, 1000, "BarberPartSC sub=1000")
    local sc = f1[1].msg
    eq(#sc.barber.descents, 2, "BarberPartSC.barber.descents 含 2 个已解锁")
    eq(sc.barber.descents[1], 1101901, "descents 升序第 1 个")
    eq(sc.barber.descents[2], 1301017, "descents 升序第 2 个")
    local wire = pbwrap.decode("BarberMsg_pb", "BarberPartSC", pbwrap.encode(sc))
    eq(#wire.barber.descents, 2, "BarberPartSC wire 往返保留 descents")
    eq(wire.barber.descents[2], 1301017, "wire descents[2] 值")
    eq(#SV.loginFrames(s), 0, "同一会话第二次调用不重复补发")
    SV.onLoginGame(s)
    eq(#SV.loginFrames(s), 1, "onLoginGame 后新会话重新补发")
    -- 未解锁过的空档也能正常编解码
    local s2 = newStore()
    local m2 = SV.buildBarberPartSC(s2)
    -- 注意：这里先 pickle 再访问 m2.barber：protoc-gen-lua 对「已存在但全空的子消息」
    -- 的序列化会卡死；客户端消费的是解码后的消息，getter 会懒创建空子消息。
    local w2 = pbwrap.decode("BarberMsg_pb", "BarberPartSC", pbwrap.encode(m2))
    eq(#w2.barber.descents, 0, "无解锁时 barber.descents 为空（wire 往返正常）")
    eq(#w2.barber.descents, 0, "解码后访问 barber 子消息安全（懒创建空容器）")
    eq(SV.isBarberUnlocked(s, 1101901), true, "isBarberUnlocked 认数组旧格式")
end

--------------------------------------------------------------------------------
env.section("C. UnlockBarberDescentCS 成功与错误分支")
--------------------------------------------------------------------------------
do
    local s, user = newStore()
    local ctx = newCtx(s)
    -- C1 未知外观
    SV.unlockBarberDescentReq(ctx, { desent = 999999 })
    local r = frameOf(ctx, 7001, 1001).msg
    eq(r.errCode, E_NULL, "未知 descentID → eErrNullObject")
    eq(user.crystal, 500, "未知外观不扣水晶")
    eq(r.desent, 999999, "回包回显 desent")

    -- C2 免费外观（无 unLockCost）不能走解锁
    local ctx2 = newCtx(s)
    SV.unlockBarberDescentReq(ctx2, { desent = 1101001 })
    eq(frameOf(ctx2, 7001, 1001).msg.errCode, E_OPWRONG, "无需解锁的外观 → eOperationWrong")
    eq(user.crystal, 500, "不扣水晶")

    -- C3 默认声望等级 1 < 需求 5
    local ctx3 = newCtx(s)
    SV.unlockBarberDescentReq(ctx3, { desent = 1101901 })
    eq(frameOf(ctx3, 7001, 1001).msg.errCode, E_INELIG, "声望不达标 → eIneligible")
    eq(user.crystal, 500, "声望不足不扣水晶")
    eq(SV.isBarberUnlocked(s, 1101901), false, "声望不足不解锁")

    -- C4 声望达标后成功解锁：扣 25 水晶，推水晶刷新帧 + UnlocBarberDescentSC
    s.task = { prestige = { [1] = 800000 } }   -- lv5
    local ctx4 = newCtx(s)
    SV.unlockBarberDescentReq(ctx4, { desent = 1101901 })
    eq(ctx4.dirty, 1, "解锁成功 store_dirty=1")
    eq(user.crystal, 475, "解锁扣 25 水晶 500→475")
    eq(user.props[P.USER_PROP_CRYSTAL], 475, "user.props 水晶同步 475")
    eq(SV.isBarberUnlocked(s, 1101901), true, "已写入 owned")
    local okFrame = frameOf(ctx4, 7001, 1001).msg
    eq(okFrame.errCode, OK, "UnlocBarberDescentSC errCode=eErrOK")
    eq(okFrame.desent, 1101901, "UnlocBarberDescentSC 回显 desent")
    local brush = frameOf(ctx4, THING_CMD, C.pb.Thing.eBrushPropSC)
    ok(brush ~= nil, "推了水晶 ThingBrushPropMsgSC")
    eq(brush.msg.propID, P.USER_PROP_CRYSTAL, "刷新的属性是 USER_PROP_CRYSTAL")
    eq(brush.msg.intValue, 475, "刷新值 475")
    ok(indexOfFrame(ctx4, THING_CMD, C.pb.Thing.eBrushPropSC)
        < indexOfFrame(ctx4, 7001, 1001), "水晶刷新帧在 UnlocBarberDescentSC 之前")

    -- C5 重复解锁：幂等拒绝，不重复扣费
    local ctx5 = newCtx(s)
    SV.unlockBarberDescentReq(ctx5, { desent = 1101901 })
    eq(frameOf(ctx5, 7001, 1001).msg.errCode, E_OPWRONG, "已拥有再解锁 → eOperationWrong")
    eq(user.crystal, 475, "重复解锁不扣水晶")
    eq(#framesOf(ctx5, THING_CMD, C.pb.Thing.eBrushPropSC), 0, "重复解锁不推刷新帧")
    eq(ctx5.dirty, 0, "重复解锁不标脏")

    -- C6 水晶不足
    local s6, u6 = newStore()
    u6.crystal = 10; u6.props[P.USER_PROP_CRYSTAL] = 10
    s6.task = { prestige = { [1] = 800000 } }
    local ctx6 = newCtx(s6)
    SV.unlockBarberDescentReq(ctx6, { desent = 1301017 })
    eq(frameOf(ctx6, 7001, 1001).msg.errCode, E_INELIG, "水晶不足 → eIneligible")
    eq(u6.crystal, 10, "水晶不足不扣费")
    eq(SV.isBarberUnlocked(s6, 1301017), false, "水晶不足不解锁")
    eq(ctx6.dirty, 0, "失败不标脏")

    -- C7 解锁另一款（需声望 lv4，type=1）成功
    local ctx7 = newCtx(s)
    SV.unlockBarberDescentReq(ctx7, { desent = 1301017 })
    eq(frameOf(ctx7, 7001, 1001).msg.errCode, OK, "第二款解锁成功")
    eq(user.crystal, 450, "再扣 25 水晶 475→450")
    eq(SV.isBarberUnlocked(s, 1301017), true, "第二款写入 owned")

    -- C8 req=nil 不抛错
    local ctx8 = newCtx(s)
    local okCall = pcall(SV.unlockBarberDescentReq, ctx8, nil)
    ok(okCall, "req=nil 不抛错")
    eq(frameOf(ctx8, 7001, 1001).msg.errCode, E_NULL, "req=nil → eErrNullObject")
end

--------------------------------------------------------------------------------
env.section("D. SetBarberDescentCS 成功帧序与错误分支")
--------------------------------------------------------------------------------
do
    local s, user = newStore()
    local actor = addActor(s, { name = "理发角色", parts = { 1101001, 1301000, 1501000 } })
    local aid = dbId(actor)

    -- D1 成功：免费声望发型 1101001 → 1113001（200 银币）
    local ctx = newCtx(s)
    SV.setBarberDescentReq(ctx, { actorDBId = aid, desent = { 1113001 } })
    eq(ctx.dirty, 1, "换装有改动 store_dirty=1")
    eq(user.silver, 49800, "扣 200 银币 50000→49800")
    eq(user.props[P.USER_PROP_SILVER], 49800, "user.props 银币同步")
    eq(partsContain(actor, 1113001), true, "hair 槽替换为 1113001")
    eq(partsContain(actor, 1101001), false, "旧发型 1101001 已不在列表")
    eq(partsContain(actor, 1301000), true, "tattoo 槽未动")
    eq(partsContain(actor, 1501000), true, "beard 槽未动")
    eq(#actor.descent.partIds, 3, "部件数量不变")
    local ret = frameOf(ctx, 7001, 1002).msg
    eq(ret.errCode, OK, "SetBarberDescentSC errCode=eErrOK")
    eq(ret.actorDBId, aid, "回显 actorDBId")
    eq(#ret.desent, 1, "回显 desent 1 项")
    eq(ret.desent[1], 1113001, "回显新发型 descentID")
    local gd = frameOf(ctx, THING_CMD, C.pb.Thing.eGetDescentCSC)
    ok(gd ~= nil, "推了 GetDescentSC")
    eq(gd.msg.uid, actor.uid, "GetDescentSC.uid = 角色 uid")
    local gdParts = {}
    for _, dp in ipairs(gd.msg.partIds.descents) do gdParts[#gdParts + 1] = dp.partId end
    ok(#gdParts == 3 and gdParts[1] == 1113001, "GetDescentSC 带新部件列表")
    local iGet = indexOfFrame(ctx, THING_CMD, C.pb.Thing.eGetDescentCSC)
    local iSet = indexOfFrame(ctx, 7001, 1002)
    local iSilver = indexOfFrame(ctx, THING_CMD, C.pb.Thing.eBrushPropSC)
    ok(iSilver and iSilver < iGet, "银币刷新帧在 GetDescentSC 之前")
    ok(iGet and iSet and iGet < iSet, "GetDescentSC 必须先于 SetBarberDescentSC（窗口重读 DescentPart）")
    local brush = framesOf(ctx, THING_CMD, C.pb.Thing.eBrushPropSC)[1].msg
    eq(brush.propID, P.USER_PROP_SILVER, "刷新属性为银币")
    eq(brush.intValue, 49800, "银币刷新值 49800")
    -- wire roundtrip
    local w = pbwrap.decode("BarberMsg_pb", "SetBarberDescentSC", pbwrap.encode(ret))
    eq(w.errCode, OK, "SetBarberDescentSC wire errCode")
    eq(w.desent[1], 1113001, "SetBarberDescentSC wire desent[1]")

    -- D2 幂等：同一外观再提交 → 无变化拒绝，不扣费
    local ctx2 = newCtx(s)
    SV.setBarberDescentReq(ctx2, { actorDBId = aid, desent = { 1113001 } })
    eq(frameOf(ctx2, 7001, 1002).msg.errCode, E_OPWRONG, "与当前一致 → eOperationWrong")
    eq(user.silver, 49800, "无变化不扣银币")
    eq(#framesOf(ctx2, THING_CMD, C.pb.Thing.eGetDescentCSC), 0, "无变化不推 GetDescentSC")
    eq(ctx2.dirty, 0, "无变化不标脏")

    -- D3 角色不存在
    local ctx3 = newCtx(s)
    SV.setBarberDescentReq(ctx3, { actorDBId = 999999, desent = { 1113002 } })
    eq(frameOf(ctx3, 7001, 1002).msg.errCode, E_NULL, "角色不存在 → eErrNullObject")
    eq(user.silver, 49800, "不扣费")

    -- D4 空 desent
    local ctx4 = newCtx(s)
    SV.setBarberDescentReq(ctx4, { actorDBId = aid, desent = {} })
    eq(frameOf(ctx4, 7001, 1002).msg.errCode, E_INVALID, "空外观列表 → eInvalidNum")

    -- D5 不在理发师配置内的 descentID
    local ctx5 = newCtx(s)
    SV.setBarberDescentReq(ctx5, { actorDBId = aid, desent = { 777777 } })
    eq(frameOf(ctx5, 7001, 1002).msg.errCode, E_NULL, "未知外观 → eErrNullObject")
    eq(user.silver, 49800, "不扣费")

    -- D6 同部位重复（两款都是 hair）
    local ctx6 = newCtx(s)
    SV.setBarberDescentReq(ctx6, { actorDBId = aid, desent = { 1113001, 1113002 } })
    eq(frameOf(ctx6, 7001, 1002).msg.errCode, E_INVALID, "同部位重复 → eInvalidNum")

    -- D7 未解锁的收费外观
    local ctx7 = newCtx(s)
    SV.setBarberDescentReq(ctx7, { actorDBId = aid, desent = { 1101901 } })
    eq(frameOf(ctx7, 7001, 1002).msg.errCode, E_INELIG, "未解锁外观 → eIneligible")
    eq(user.silver, 49800, "未解锁不扣费")
    eq(partsContain(actor, 1113001), true, "未解锁不改部件")

    -- D8 已解锁但声望不足（type1 默认 lv1 < 5）
    s.barber = { version = 1, unlocked = { [1101901] = true } }
    local ctx8 = newCtx(s)
    SV.setBarberDescentReq(ctx8, { actorDBId = aid, desent = { 1101901 } })
    eq(frameOf(ctx8, 7001, 1002).msg.errCode, E_INELIG, "已解锁但声望不足 → eIneligible")
    eq(partsContain(actor, 1113001), true, "声望不足不改部件")

    -- D9 声望达标但银币不足
    s.task = { prestige = { [1] = 800000 } }
    user.silver = 100; user.props[P.USER_PROP_SILVER] = 100
    local ctx9 = newCtx(s)
    SV.setBarberDescentReq(ctx9, { actorDBId = aid, desent = { 1101901 } })
    eq(frameOf(ctx9, 7001, 1002).msg.errCode, E_SILVER, "银币不足 → eErrNotEnoughSilver")
    eq(user.silver, 100, "银币不足不扣费")
    eq(partsContain(actor, 1113001), true, "银币不足不改部件")
    eq(ctx9.dirty, 0, "银币不足不标脏")

    -- D10 补足银币后成功佩戴已解锁+声望达标的 1101901（500 银币）
    user.silver = 50000; user.props[P.USER_PROP_SILVER] = 50000
    local ctx10 = newCtx(s)
    SV.setBarberDescentReq(ctx10, { actorDBId = aid, desent = { 1101901 } })
    eq(frameOf(ctx10, 7001, 1002).msg.errCode, OK, "声望+解锁齐全 → 成功")
    eq(user.silver, 49500, "扣 500 银币")
    eq(partsContain(actor, 1101901), true, "hair 换成 1101901")
    eq(partsContain(actor, 1113001), false, "旧发型 1113001 移除")
    eq(partsContain(actor, 1301000), true, "tattoo 未受影响")

    -- D11 一次换两个部位（hair 1113002 + tattoo 1301017：需先解锁 1301017 并把声望调高）
    s.task = { prestige = { [1] = 800000 } }
    user.crystal = 500; user.props[P.USER_PROP_CRYSTAL] = 500
    local ctxU = newCtx(s)
    SV.unlockBarberDescentReq(ctxU, { desent = 1301017 })
    eq(frameOf(ctxU, 7001, 1001).msg.errCode, OK, "先解锁纹身 1301017")
    local ctx11 = newCtx(s)
    SV.setBarberDescentReq(ctx11, { actorDBId = aid, desent = { 1113002, 1301017 } })
    eq(frameOf(ctx11, 7001, 1002).msg.errCode, OK, "同时换 hair+tattoo 成功")
    eq(user.silver, 49500 - (200 + 500), "合计扣 700 银币")
    eq(partsContain(actor, 1113002), true, "hair=1113002")
    eq(partsContain(actor, 1301017), true, "tattoo=1301017")
    eq(partsContain(actor, 1101901), false, "旧发型 1101901 移除")
    eq(partsContain(actor, 1301000), false, "旧纹身 1301000 移除")
    eq(#frameOf(ctx11, 7001, 1002).msg.desent, 2, "回显 2 个新外观")

    -- D12 req=nil 不抛错
    local ctx12 = newCtx(s)
    ok(pcall(SV.setBarberDescentReq, ctx12, nil), "req=nil 不抛错")
    eq(frameOf(ctx12, 7001, 1002).msg.errCode, E_NULL, "req=nil → eErrNullObject")
end

--------------------------------------------------------------------------------
env.section("E. 理发师存档往返（unlocked / current descent / 旧档）")
--------------------------------------------------------------------------------
do
    local s, user = newStore()
    local actor = addActor(s, { name = "存档角色" })
    local aid = dbId(actor)
    s.task = { prestige = { [1] = 800000 } }
    local ctx = newCtx(s)
    SV.unlockBarberDescentReq(ctx, { desent = 1101901 })
    SV.setBarberDescentReq(ctx, { actorDBId = aid, desent = { 1101901 } })
    eq(partsContain(actor, 1101901), true, "换装后当前发型=1101901")
    eq(user.crystal, 475, "水晶 475")
    eq(user.silver, 49500, "银币 49500")

    local back = roundtrip(s)
    eq(back.barber.unlocked[1101901], true, "往返后 unlocked[1101901]=true")
    local backActor = back.actors[actor.uid]
    ok(backActor ~= nil, "往返后角色存在")
    eq(partsContain(backActor, 1101901), true, "往返后当前发型仍 1101901")
    eq(back.user.props[P.USER_PROP_CRYSTAL], 475, "往返后水晶 props")

    -- 重载后的新 store 上重复解锁被拒（幂等只依据持久化 owned）
    local ctx2 = newCtx(back)
    SV.unlockBarberDescentReq(ctx2, { desent = 1101901 })
    eq(frameOf(ctx2, 7001, 1001).msg.errCode, E_OPWRONG, "往返后再次解锁 → eOperationWrong")

    -- 老档完全没有 store.barber / actor.descent 时：ensureBarber 建默认，不抛错
    local old = newStore()
    old.barber = nil
    local b = SV.ensureBarber(old)
    ok(type(b) == "table" and type(b.unlocked) == "table", "旧档 ensureBarber 建默认结构")
    eq(SV.isBarberUnlocked(old, 1101901), false, "旧档默认无已解锁")
    local m = SV.buildBarberPartSC(old)
    eq(#m.barber.descents, 0, "旧档 BarberPartSC 空解锁表")
end

--------------------------------------------------------------------------------
env.section("F. CureActorCS 治疗（永久伤 state 模型 + 灵药 9001/9002）")
--------------------------------------------------------------------------------
do
    local s, user = newStore()
    local actor = addActor(s, {
        name = "伤员",
        statuses = {
            { id = 11, statusId = 501 },  -- 永久肉体伤
            { id = 12, statusId = 503 },  -- 临时伤（不治）
            { id = 13, statusId = 502 },  -- 永久精神伤
            { id = 14, statusId = 504 },  -- 非受伤滤表
        },
    })
    local aid = dbId(actor)
    s.resources[9001] = { value = 2, gen = 0, lastYear = 0, curYear = 0 }
    s.resources[9002] = { value = 1, gen = 0, lastYear = 0, curYear = 0 }

    -- F1 治疗肉体伤：只移除 statusId=501，保留临时伤/精神伤/非伤，扣 9001×1
    local ctx = newCtx(s)
    SV.cureActorReq(ctx, { actorId = aid, cureType = 0 })
    eq(ctx.dirty, 1, "治疗成功 store_dirty=1")
    eq(s.resources[9001].value, 1, "9001 生命灵药 2→1")
    eq(s.resources[9002].value, 1, "9002 不受影响")
    local remain = {}
    for _, st in ipairs(actor.statuses) do remain[st.statusId] = (remain[st.statusId] or 0) + 1 end
    ok(remain[501] == nil, "永久肉体伤 501 已移除")
    eq(remain[503], 1, "临时伤 503 保留")
    eq(remain[502], 1, "精神伤 502 保留")
    eq(remain[504], 1, "非伤 perk 504 保留")
    eq(#actor.statuses, 3, "剩 3 条状态")
    local rm = framesOf(ctx, THING_CMD, C.pb.Thing.eRemoveStatusSC)
    eq(#rm, 1, "推 1 帧 RemoveStatusSC")
    eq(rm[1].msg.uid, actor.uid, "RemoveStatusSC.uid = 角色 uid")
    eq(rm[1].msg.id, 11, "RemoveStatusSC.id = 状态实例 id 11")
    local cur = frameOf(ctx, THING_CMD, C.pb.Thing.eCureActorCSC)
    ok(cur ~= nil, "回包挂在 eCureActorCSC(1102)")
    eq(cur.msg.errCode, OK, "CureActorSC errCode=eErrOK")
    eq(cur.msg.actorId, aid, "CureActorSC.actorId 回显")
    ok(frameOf(ctx, THING_CMD, C.pb.Thing.eResourceRefreshSC) ~= nil, "推了 ResourceRefreshSC 刷新灵药数量")
    ok(indexOfFrame(ctx, THING_CMD, C.pb.Thing.eRemoveStatusSC)
        < indexOfFrame(ctx, THING_CMD, C.pb.Thing.eCureActorCSC), "RemoveStatusSC 在 CureActorSC 之前")
    local w = pbwrap.decode("ThingMsg_pb", "CureActorSC", pbwrap.encode(cur.msg))
    eq(w.errCode, OK, "CureActorSC wire errCode=1")
    eq(w.actorId, aid, "CureActorSC wire actorId")

    -- F2 幂等：再治肉体伤已无对应伤 → 拒绝且不扣药
    local ctx2 = newCtx(s)
    SV.cureActorReq(ctx2, { actorId = aid, cureType = 0 })
    eq(frameOf(ctx2, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, E_OPWRONG, "无伤可治 → eOperationWrong")
    eq(s.resources[9001].value, 1, "拒绝不扣 9001")
    eq(#framesOf(ctx2, THING_CMD, C.pb.Thing.eRemoveStatusSC), 0, "拒绝不推 RemoveStatusSC")
    eq(ctx2.dirty, 0, "拒绝不标脏")

    -- F3 治疗精神伤：移除 statusId=502，扣 9002 1→0
    local ctx3 = newCtx(s)
    SV.cureActorReq(ctx3, { actorId = aid, cureType = 1 })
    eq(frameOf(ctx3, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, OK, "精神伤治疗成功")
    eq(s.resources[9002].value, 0, "9002 月之灵药 1→0")
    eq(framesOf(ctx3, THING_CMD, C.pb.Thing.eRemoveStatusSC)[1].msg.id, 13, "移除状态实例 13")
    local still = false
    for _, st in ipairs(actor.statuses) do if st.statusId == 502 then still = true end end
    eq(still, false, "502 已从 statuses 移除")

    -- F4 再次治精神伤：无伤拒绝
    local ctx4 = newCtx(s)
    SV.cureActorReq(ctx4, { actorId = aid, cureType = 1 })
    eq(frameOf(ctx4, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, E_OPWRONG, "无精神伤 → eOperationWrong")

    -- F5 有伤但灵药不足：拒绝且不删状态
    local s5, _ = newStore()
    local actor5 = addActor(s5, { name = "缺药", statuses = { { id = 21, statusId = 501 } } })
    s5.resources[9001] = { value = 0, gen = 0, lastYear = 0, curYear = 0 }
    local ctx5 = newCtx(s5)
    SV.cureActorReq(ctx5, { actorId = dbId(actor5), cureType = 0 })
    eq(frameOf(ctx5, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, E_INVALID, "灵药不足 → eInvalidNum")
    eq(#actor5.statuses, 1, "灵药不足不移除状态")
    eq(s5.resources[9001].value, 0, "灵药不足不扣到负数")
    eq(ctx5.dirty, 0, "失败不标脏")

    -- F6 非法 cureType / 角色不存在 / req=nil
    local ctx6 = newCtx(s)
    SV.cureActorReq(ctx6, { actorId = aid, cureType = 5 })
    eq(frameOf(ctx6, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, E_INVALID, "cureType=5 → eInvalidNum")
    local ctx7 = newCtx(s)
    SV.cureActorReq(ctx7, { actorId = 888888, cureType = 0 })
    eq(frameOf(ctx7, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, E_NULL, "角色不存在 → eErrNullObject")
    local ctx8 = newCtx(s)
    ok(pcall(SV.cureActorReq, ctx8, nil), "req=nil 不抛错")
    eq(frameOf(ctx8, THING_CMD, C.pb.Thing.eCureActorCSC).msg.errCode, E_INVALID, "req=nil → cureType 非法 eInvalidNum")

    -- F7 存档往返：剩余状态与灵药一致
    local back = roundtrip(s)
    local ba = back.actors[actor.uid]
    eq(#ba.statuses, 2, "往返后剩 2 条状态（503/504）")
    eq(back.resources[9001].value, 1, "往返后 9001=1")
    eq(back.resources[9002].value, 0, "往返后 9002=0")
end

--------------------------------------------------------------------------------
env.section("G. ActorApplyForRetireCS 申请退休")
--------------------------------------------------------------------------------
do
    local s, user = newStore()
    local actor = addActor(s, {
        name = "待退老兵",
        career = C.CAREER.IN_TEAM,
        statuses = { { id = 31, statusId = 50 } },   -- 年龄特性「衰老」
        props = {
            [P.CREATURE_PROP_LVL] = 30,
            [P.ACTOR_PROP_JOIN_TEAM_MONTH] = 0,
        },
    })
    local aid = dbId(actor)
    s.actorGroups = {
        [0] = { name = "队伍", actors = { aid, 999 } },
        [4] = { name = "先祖", actors = { aid } },
        [15] = { name = "", actors = { aid } },
    }
    local silverBefore = user.silver
    local ctx = newCtx(s)
    SV.applyForRetireReq(ctx, { actorId = aid })
    eq(ctx.dirty, 1, "退休成功 store_dirty=1")
    eq(actor.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "CAREER_STATUS → 7(eRetirement)")
    eq(actor.retirePension, 240, "退休金按客户端 getPension 公式 = 240")
    eq(user.silver, silverBefore - 240, "银币扣退休金 50000→49760")
    eq(user.props[P.USER_PROP_SILVER], silverBefore - 240, "user.props 银币同步")

    local silverBrush = frameOf(ctx, THING_CMD, C.pb.Thing.eBrushPropSC)
    ok(silverBrush ~= nil, "推了银币扣款帧")
    eq(silverBrush.msg.propID, P.USER_PROP_SILVER, "刷新银币")
    eq(silverBrush.msg.intValue, silverBefore - 240, "刷新值 49760")
    local careerBrush = frameOf(ctx, THING_CMD, C.pb.Thing.eBrushPropsSC)
    ok(careerBrush ~= nil, "推了 ThingBrushPropsMsgSC 刷 CAREER_STATUS")
    eq(careerBrush.msg.uid, actor.uid, "属性帧 uid = 角色 uid")
    eq(careerBrush.msg.propID[1], P.ACTOR_PROP_CAREER_STATUS, "刷新的属性号=ACTOR_PROP_CAREER_STATUS")
    eq(careerBrush.msg.intValue[1], C.CAREER.RETIREMENT, "刷新值=7")
    -- 组更新：组 0/4 全量去掉该 dbId，组 15 推 -dbId 单元素增量
    local grpFrames = framesOf(ctx, THING_CMD, C.pb.Thing.eCreateActorGroupCSC)
    local byGid = {}
    for _, f in ipairs(grpFrames) do byGid[f.msg.groupId] = f.msg end
    ok(byGid[0] ~= nil and #byGid[0].actorIds == 1 and byGid[0].actorIds[1] == 999, "组0 去掉退休者，保留 999")
    eq(byGid[0].name, "队伍", "组0 名称保留")
    ok(byGid[4] ~= nil and #byGid[4].actorIds == 0, "组4 清空")
    ok(byGid[15] ~= nil and #byGid[15].actorIds == 1 and byGid[15].actorIds[1] == -aid, "组15 推 -dbId 单元素增量")
    eq(s.actorGroups[0].actors[1], 999, "持久化组0 去掉退休者")
    eq(#s.actorGroups[4].actors, 0, "持久化组4 清空")
    eq(#s.actorGroups[15].actors, 0, "持久化组15 清空")

    local sc = frameOf(ctx, THING_CMD, C.pb.Thing.eActorApplyForRetireSC)
    ok(sc ~= nil, "回包挂在 eActorApplyForRetireSC(1174)")
    eq(sc.msg.gameErrCode, OK, "ActorApplyForRetireSC gameErrCode=eErrOK")
    eq(sc.msg.actorId, aid, "回显 actorId")
    ok(indexOfFrame(ctx, THING_CMD, C.pb.Thing.eBrushPropsSC)
        < indexOfFrame(ctx, THING_CMD, C.pb.Thing.eActorApplyForRetireSC), "属性刷新帧在回包之前")
    local w = pbwrap.decode("ThingMsg_pb", "ActorApplyForRetireSC", pbwrap.encode(sc.msg))
    eq(w.gameErrCode, OK, "ActorApplyForRetireSC wire gameErrCode=1")
    eq(w.actorId, aid, "ActorApplyForRetireSC wire actorId")

    -- G2 重复申请：已退休 → eOperationWrong，不重复扣费
    local ctx2 = newCtx(s)
    SV.applyForRetireReq(ctx2, { actorId = aid })
    eq(frameOf(ctx2, THING_CMD, C.pb.Thing.eActorApplyForRetireSC).msg.gameErrCode, E_OPWRONG, "已退休再申请 → eOperationWrong")
    eq(user.silver, silverBefore - 240, "不重复扣退休金")
    eq(#framesOf(ctx2, THING_CMD, C.pb.Thing.eBrushPropSC), 0, "不推银币帧")
    ok(frameOf(ctx2, THING_CMD, C.pb.Thing.eBrushPropSC) == nil, "无重复扣费帧")

    -- G3 角色不存在
    local ctx3 = newCtx(s)
    SV.applyForRetireReq(ctx3, { actorId = 123456 })
    eq(frameOf(ctx3, THING_CMD, C.pb.Thing.eActorApplyForRetireSC).msg.gameErrCode, E_NULL, "角色不存在 → eErrNullObject")

    -- G4 在队但无年龄特性
    local s4, u4 = newStore()
    local a4 = addActor(s4, { name = "年轻在队", career = C.CAREER.IN_TEAM, statuses = {} })
    local ctx4 = newCtx(s4)
    SV.applyForRetireReq(ctx4, { actorId = dbId(a4) })
    eq(frameOf(ctx4, THING_CMD, C.pb.Thing.eActorApplyForRetireSC).msg.gameErrCode, E_INELIG, "无年龄特性 → eIneligible")
    eq(a4.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.IN_TEAM, "状态不变")
    eq(u4.silver, 50000, "不扣银币")
    eq(ctx4.dirty, 0, "失败不标脏")

    -- G5 有年龄特性但不在队（career=4 候补）→ 不能走单个退休
    local s5, _ = newStore()
    local a5 = addActor(s5, { name = "候补老兵", career = C.CAREER.WAIT_JOIN, statuses = { { id = 41, statusId = 80 } } })
    local ctx5 = newCtx(s5)
    SV.applyForRetireReq(ctx5, { actorId = dbId(a5) })
    eq(frameOf(ctx5, THING_CMD, C.pb.Thing.eActorApplyForRetireSC).msg.gameErrCode, E_OPWRONG, "非入队状态 → eOperationWrong")

    -- G6 银币不足支付退休金
    local s6, u6 = newStore()
    local a6 = addActor(s6, {
        name = "富人老兵", career = C.CAREER.IN_TEAM,
        statuses = { { id = 51, statusId = 95 } },
        props = { [P.CREATURE_PROP_LVL] = 30, [P.ACTOR_PROP_JOIN_TEAM_MONTH] = 0 },
    })
    u6.silver = 100; u6.props[P.USER_PROP_SILVER] = 100
    local ctx6 = newCtx(s6)
    SV.applyForRetireReq(ctx6, { actorId = dbId(a6) })
    eq(frameOf(ctx6, THING_CMD, C.pb.Thing.eActorApplyForRetireSC).msg.gameErrCode, E_SILVER, "银币不足 → eErrNotEnoughSilver")
    eq(a6.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.IN_TEAM, "银币不足状态不变")
    eq(u6.silver, 100, "银币不足不扣费")
    eq(ctx6.dirty, 0, "银币不足不标脏")

    -- G7 存档往返：退休状态/退休金/组保持
    local back = roundtrip(s)
    local ba = back.actors[actor.uid]
    eq(ba.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "往返后仍为退休状态 7")
    eq(ba.retirePension, 240, "往返后 retirePension=240 保留")
    eq(#back.actorGroups[4].actors, 0, "往返后组4 仍为空")
    eq(back.user.silver, silverBefore - 240, "往返后银币一致")
end

--------------------------------------------------------------------------------
env.section("H. RetireAllActorsOutOfTeamCS 一键退休")
--------------------------------------------------------------------------------
do
    local s, user = newStore()
    local a = addActor(s, { name = "候补A", career = C.CAREER.WAIT_JOIN, statuses = { { id = 61, statusId = 50 } } })
    local b = addActor(s, { name = "候补B", career = C.CAREER.WAIT_JOIN, statuses = { { id = 62, statusId = 80 } } })
    local c = addActor(s, { name = "候补年轻", career = C.CAREER.WAIT_JOIN, statuses = {} })
    local d = addActor(s, { name = "在队老兵", career = C.CAREER.IN_TEAM, statuses = { { id = 63, statusId = 50 } } })
    local e = addActor(s, { name = "被关注候补", career = C.CAREER.WAIT_JOIN, statuses = { { id = 64, statusId = 95 } } })
    local f = addActor(s, { name = "候补F", career = C.CAREER.WAIT_JOIN, statuses = { { id = 65, statusId = 65 } } })
    local ids = {}
    for _, x in ipairs({ a, b, c, d, e, f }) do ids[x.name] = dbId(x) end
    s.actorGroups = {
        [15] = { name = "", actors = { ids["被关注候补"] } },
        [17] = { name = "候补教师", actors = { ids["候补A"], ids["候补年轻"] } },
    }

    -- H1 userId 不匹配 → 拒绝且不改任何角色
    local ctxBad = newCtx(s)
    SV.retireAllOutOfTeamReq(ctxBad, { userId = 999 })
    local bad = frameOf(ctxBad, THING_CMD, C.pb.Thing.eRetireAllActorsOutOfTeamSC)
    ok(bad ~= nil, "回包挂在 eRetireAllActorsOutOfTeamSC(1176)")
    eq(bad.msg.gameErrCode, E_OPWRONG, "userId 不匹配 → eOperationWrong")
    eq(a.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.WAIT_JOIN, "userId 错不改角色A")
    eq(#bad.msg.actorIds, 0, "拒绝时 actorIds 空")
    eq(ctxBad.dirty, 0, "拒绝不标脏")

    -- H2 正常一键退休：只退 A/B/F
    local ctx = newCtx(s)
    SV.retireAllOutOfTeamReq(ctx, { userId = 7 })
    local sc = frameOf(ctx, THING_CMD, C.pb.Thing.eRetireAllActorsOutOfTeamSC).msg
    eq(sc.gameErrCode, OK, "gameErrCode=eErrOK")
    -- 排序按 dbId 升序：A/B/F 的 dbId 递增（addActor 分配 uid 递增）
    eq(#sc.actorIds, 3, "共退休 3 人（A/B/F）")
    local got = { [sc.actorIds[1]] = true, [sc.actorIds[2]] = true, [sc.actorIds[3]] = true }
    ok(got[ids["候补A"]] and got[ids["候补B"]] and got[ids["候补F"]], "actorIds 恰为 A/B/F 的 dbId")
    eq(a.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "A → 7")
    eq(b.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "B → 7")
    eq(f.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "F → 7")
    eq(c.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.WAIT_JOIN, "无年龄特性的候补C 不退")
    eq(d.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.IN_TEAM, "在队的 D 不由一键退休处理")
    eq(e.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.WAIT_JOIN, "被特别关注的 E 不退")
    eq(ctx.dirty, 1, "成功 store_dirty=1")
    local brushes = framesOf(ctx, THING_CMD, C.pb.Thing.eBrushPropsSC)
    eq(#brushes, 3, "每位退休者一帧属性刷新")
    local allCareer7 = true
    for _, fr in ipairs(brushes) do
        if fr.msg.propID[1] ~= P.ACTOR_PROP_CAREER_STATUS or fr.msg.intValue[1] ~= C.CAREER.RETIREMENT then
            allCareer7 = false
        end
    end
    ok(allCareer7, "属性刷新帧均为 CAREER_STATUS=7")
    local g17 = nil
    for _, fr in ipairs(framesOf(ctx, THING_CMD, C.pb.Thing.eCreateActorGroupCSC)) do
        if fr.msg.groupId == 17 then g17 = fr.msg end
    end
    ok(g17 ~= nil, "组17 推了更新帧")
    eq(#g17.actorIds, 1, "组17 只剩候补年轻")
    eq(g17.actorIds[1], ids["候补年轻"], "组17 保留非退休成员")
    eq(s.actorGroups[15].actors[1], ids["被关注候补"], "特别关注组不动")
    eq(user.silver, 50000, "一键退休不涉及银币")

    -- H3 幂等：再一键退休已无候选 → OK 空表，不推属性帧、不标脏
    local ctx2 = newCtx(s)
    SV.retireAllOutOfTeamReq(ctx2, { userId = 7 })
    local sc2 = frameOf(ctx2, THING_CMD, C.pb.Thing.eRetireAllActorsOutOfTeamSC).msg
    eq(sc2.gameErrCode, OK, "无候选也回 eErrOK")
    eq(#sc2.actorIds, 0, "无候选 actorIds 空")
    eq(#framesOf(ctx2, THING_CMD, C.pb.Thing.eBrushPropsSC), 0, "无候选不推属性帧")
    eq(ctx2.dirty, 0, "无候选不标脏")

    -- H4 存档往返：退休状态保持
    local back = roundtrip(s)
    eq(back.actors[a.uid].props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "往返后 A 仍退休")
    eq(back.actors[e.uid].props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.WAIT_JOIN, "往返后被关注者仍候补")
    eq(back.actorGroups[15].actors[1], ids["被关注候补"], "往返后组15 保留")

    -- H5 无参数不抛错（userId 缺省不做账号校验）
    local s5, _ = newStore()
    local x5 = addActor(s5, { name = "候补X", career = C.CAREER.WAIT_JOIN, statuses = { { id = 71, statusId = 50 } } })
    local ctx5 = newCtx(s5)
    ok(pcall(SV.retireAllOutOfTeamReq, ctx5, nil), "req=nil 不抛错")
    eq(frameOf(ctx5, THING_CMD, C.pb.Thing.eRetireAllActorsOutOfTeamSC).msg.gameErrCode, OK, "req=nil 按当前用户处理")
    eq(x5.props[P.ACTOR_PROP_CAREER_STATUS], C.CAREER.RETIREMENT, "req=nil 时仍正常退休候补")
end

local code = env.finish("services：理发师 / 治疗 / 退休")
os.exit(code)
