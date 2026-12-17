-- logic-growth.lua —— 角色成长（logic/growth.lua）离线单测
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter growth
-- 或：  luajit 测试/logic-growth.lua（需先由 logic-run.ps1 / 环境变量注入路径）
--
-- 覆盖：
--   A. 路由/真实枚举/回包 protobuf 可编码
--   B. 初始角色 + 非法转职不改状态 + 合法转职(99→6)全字段变化/持久化/帧
--   C. 真实职业链 99→100→110：扣银币、门槛校验、升级保留等级/经验/技能/槽
--   D. 技能学习：成功帧序/状态/扣费/持久化；非法 id、非根技能、重复、余额不足不改状态
--   E. 技能升级：已学→升级、连升、已装备升级保槽、最高级/未拥有/余额不足不改状态
--   F. 装配/替换/卸载：oldSkillId/槽位0基、同组替换、槽位解锁随转职变化、被动位掩码
--   G. 入站 EquipSkillCS/ChangeJobCS 经真实 protobuf 编码解码后驱动 handler

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local Thing = require "logic.thing"
local growth = require "logic.growth"

Logic.install()

local P = C.prop
local T = C.pb.Thing
local Err = C.pb.Err

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. tostring(msg)) end
end

local function newCtx(store)
    local ctx = {
        role = "game",
        store = store,
        frames = {},
        _dirty = 0,
        parse = function() return nil end,
    }
    ctx.store_dirty = function() ctx._dirty = ctx._dirty + 1 end
    ctx.respond = function(cmdID, subID, msg)
        ctx.frames[#ctx.frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
    end
    return ctx
end

local function newWorld()
    local store = store_mod.newGame()
    store.account = { userId = 10001 }
    store.user = nil
    local user = Thing.ensureUser(store)
    user.worldTime = 25
    user.props[P.USER_PROP_TIME] = 25
    -- 真实登录由 Thing.buildUserMsgSC 把 user.silver/crystal 写进 USER_PROP_*；这里补同样基线
    user.props[P.USER_PROP_SILVER] = tonumber(user.props[P.USER_PROP_SILVER]) or tonumber(user.silver) or 0
    user.props[P.USER_PROP_CRYSTAL] = tonumber(user.props[P.USER_PROP_CRYSTAL]) or tonumber(user.crystal) or 0
    local role = Thing.commitRole(store, "成长测试")
    store.role.uid = role.uid
    store.role.created = true
    return store, user, role
end

local function snap(store) return store_mod.encode(store) end

local function framesOf(ctx, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.sub == sub then out[#out + 1] = f end
    end
    return out
end

local function propsBrushed(ctx, uid, propId)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.sub == T.eBrushPropSC and f.msg.uid == uid and f.msg.propID == propId then
            out[#out + 1] = f.msg.intValue
        end
    end
    return out
end

local function arr(field)
    local out = {}
    for i, v in ipairs(field or {}) do out[i] = v end
    return out
end

local function eqList(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local SC_CLASS = {
    [T.eSkillsSC] = "SkillsSC",
    [T.eActiveSkillSC] = "ActiveSkillSC",
    [T.eEquipSkillCSC] = "EquipSkillSC",
    [T.eLearnSkillSC] = "LearnSkillSC",
    [T.eUpgradeSkillSC] = "UpgradeSkillSC",
    [T.eChangeJobSC] = "ChangeJobSC",
    [T.eBrushPropSC] = "ThingBrushPropMsgSC",
}

-- 每一帧都真实编码；认识的响应类再解码做往返验证
local function checkEncodable(ctx, label)
    local decoded = {}
    for i, f in ipairs(ctx.frames) do
        local okEnc, bytes = pcall(pbwrap.encode, f.msg)
        ok(okEnc and type(bytes) == "string" and #bytes > 0,
            string.format("%s frame[%d] encode: %s", label, i, tostring(bytes)))
        local cls = SC_CLASS[f.sub]
        if okEnc and cls then
            local okDec, d = pcall(pbwrap.decode, "ThingMsg_pb", cls, bytes)
            ok(okDec and type(d) == "table", string.format("%s frame[%d] decode %s: %s", label, i, cls, tostring(d)))
            decoded[i] = d
        end
    end
    return decoded
end

local function findFrame(ctx, sub, pred)
    for _, f in ipairs(ctx.frames) do
        if f.sub == sub and (not pred or pred(f.msg)) then return f end
    end
    return nil
end

--------------------------------------------------------------------------------
print("== A. 路由 / 枚举 / 可编码基线 ==")
ok(T.eSkillsSC == 1011 and T.eEquipSkillCSC == 1012 and T.eActiveSkillSC == 1032
    and T.eLearnSkillSC == 1038 and T.eUpgradeSkillSC == 1039
    and T.eChangeJobCS == 1040 and T.eChangeJobSC == 1041 and T.eBrushPropSC == 1005,
    "ThingMsg_pb 真实枚举数值")
ok(type(growth.ROUTES) == "table" and #growth.ROUTES == 4, "ROUTES 4 条")
local routeSubs = {}
for _, r in ipairs(growth.ROUTES) do
    ok(r[1] == C.cmd.THING and type(r[3]) == "function" and type(r[4]) == "string", "route 形状 cmd/handler/说明")
    routeSubs[r[2]] = r[3]
end
ok(routeSubs[T.eChangeJobCS] == growth.changeJobReq, "转职路由 eChangeJobCS")
ok(routeSubs[T.eLearnSkillSC] == growth.learnSkillReq, "学习路由 eLearnSkillSC(1038)")
ok(routeSubs[T.eUpgradeSkillSC] == growth.upgradeSkillReq, "升级路由 eUpgradeSkillSC(1039)")
ok(routeSubs[T.eEquipSkillCSC] == growth.equipSkillReq, "装配路由 eEquipSkillCSC(1012)")
ok(routeSubs[T.eActorSetGrowthPerkCS] == nil and routeSubs[T.eActorSetEliteTransCS] == nil,
    "未确认的成长天赋/精英传代不注册、不发假回包")
print("[info] init.requestClassName(THING,1038/1039/1012/1040) = "
    .. tostring(Logic.requestClassName(C.cmd.THING, 1038)) .. " / "
    .. tostring(Logic.requestClassName(C.cmd.THING, 1039)) .. " / "
    .. tostring(Logic.requestClassName(C.cmd.THING, 1012)) .. " / "
    .. tostring(Logic.requestClassName(C.cmd.THING, 1040)))
ok(Logic.requestClassName(C.cmd.THING, 1038) == "LearnSkillSC", "init 默认可把 1038 解为 LearnSkillSC(uid/skillId 对齐)")
ok(Logic.requestClassName(C.cmd.THING, 1039) == "UpgradeSkillSC", "init 默认可把 1039 解为 UpgradeSkillSC")
ok(Logic.requestClassName(C.cmd.THING, 1040) == "ChangeJobCS", "init 默认可解 1040 为 ChangeJobCS")
ok(growth.needsSkillsFlush({ skills = {}, slots = { 0, 0, 0, 0, 0, 0 } }) == false
    and growth.needsSkillsFlush({ skills = {}, slots = { 0, 50204 } }) == true
    and growth.needsSkillsFlush({ skills = { 1101 } }) == true
    and growth.needsSkillsFlush({ skills = {}, skillId = 50204 }) == true,
    "登录补发判定 helper：仅有已装配技能也要补 SkillsSC")

--------------------------------------------------------------------------------
print("== B. 初始角色 / 非法转职 / 合法转职 99→6 ==")
local store, user, role = newWorld()
local OCCUP = P.CREATURE_PROP_OCCUP
ok(store.actors[role.uid] == role, "actor 在 store.actors[uid]")
ok(role.props[OCCUP] == 99, "新角色初始职业 99")
ok(type(role.skills) == "table" and #role.skills == 0, "初始 skills 空表")
ok(role.props[P.CREATURE_PROP_LVL] == 1, "初始等级 1")
ok(user.props[P.USER_PROP_SILVER] == 50000, "初始银币 50000")
ok(growth.unlockSlotCount(99) == 3 and growth.unlockSlotCount(100) == 4
    and growth.unlockSlotCount(110) == 5 and growth.unlockSlotCount(6) == 4, "槽位解锁数 defSlot+3")
ok(growth.getJob(110).preJob == 100 and growth.getJob(100).silver == 30 and growth.getJob(110).silver == 200,
    "内嵌职业配置来自真实表字段")

local before = snap(store)
local ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = 999999, newJobId = 6 })
ok(#ctx.frames == 1 and ctx.frames[1].sub == T.eChangeJobSC and ctx.frames[1].msg.errCode == Err.eErrNullObject,
    "不存在角色 -> eErrNullObject")
ok(ctx._dirty == 0 and snap(store) == before, "不存在角色不改状态")

ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 99999 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0, "非法职业id -> eOperationWrong")
ok(snap(store) == before, "非法职业id不改状态")

ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 99 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0, "初始职业不可作为转入目标")
ok(snap(store) == before, "非法目标不改状态")

ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 100 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0, "LVL1 转 LVL10 职业 -> eOperationWrong")
ok(snap(store) == before, "等级不足不改状态/不扣费")

ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 110 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0, "跨阶 99→110 非法")
ok(snap(store) == before, "跨阶不改状态")

-- 合法：99→6（真实 jobs.lua: jobid=6 锐格守卫，preJob=99 reqLvl=1 无 reqloot → 0 银币）
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 6 })
local dec = checkEncodable(ctx, "99->6")
ok(ctx.frames[1].cmd == C.cmd.THING and ctx.frames[1].sub == T.eChangeJobSC, "首帧 ChangeJobSC")
ok(ctx.frames[1].msg.errCode == Err.eErrOK and ctx.frames[1].msg.uid == role.uid, "ChangeJobSC errOK uid")
ok(dec[1] and dec[1].errCode == Err.eErrOK and dec[1].uid == role.uid, "ChangeJobSC 编码往返字段")
ok(role.props[OCCUP] == 6, "OCCUP 真正更新为 6")
ok(role.props[P.CREATURE_PROP_STR] == 3 and role.props[P.CREATURE_PROP_DEX] == 3
    and role.props[P.CREATURE_PROP_AGI] == 1 and role.props[P.CREATURE_PROP_VIT] == 4
    and role.props[P.CREATURE_PROP_PER] == 0 and role.props[P.CREATURE_PROP_WIL] == 0,
    "六维按新旧职业基准平移: 3/3/1/4/0/0")
ok(role.props[P.CREATURE_PROP_HP_MAX] == 4 and role.props[P.CREATURE_PROP_HP] == 2, "HP_MAX 2*4/2=4，HP 钳制保留 2")
ok(role.props[P.CREATURE_PROP_PATK] == 6 and role.props[P.CREATURE_PROP_PDEF] == 2
    and role.props[P.CREATURE_PROP_MATK] == 0 and role.props[P.CREATURE_PROP_MDEF] == 0
    and role.props[P.CREATURE_PROP_BATTLE_AGI] == 1 and role.props[P.CREATURE_PROP_WGT_MAX] == 1300
    and role.props[P.CREATURE_PROP_PHIT] == 106 and role.props[P.CREATURE_PROP_MHIT] == 100,
    "派生属性按 thing.propsFromTemplate 同公式重算")
ok(eqList(propsBrushed(ctx, role.uid, OCCUP), { 6 }), "推 ThingBrushPropMsgSC OCCUP=6")
ok(eqList(propsBrushed(ctx, role.uid, P.CREATURE_PROP_STR), { 3 }), "推 STR=3")
ok(eqList(propsBrushed(ctx, role.uid, P.CREATURE_PROP_VIT), { 4 }), "推 VIT=4")
ok(eqList(propsBrushed(ctx, role.uid, P.CREATURE_PROP_HP_MAX), { 4 }), "推 HP_MAX=4")
ok(eqList(propsBrushed(ctx, role.uid, P.CREATURE_PROP_PATK), { 6 }), "推 PATK=6")
ok(findFrame(ctx, T.eSkillsSC) ~= nil, "转职后补 SkillsSC（槽位解锁变化）")
ok(ctx._dirty == 1, "成功转职 store_dirty 一次")
local decStore = store_mod.decode(snap(store))
local pa = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(pa and (pa.props[OCCUP] or pa.props[tostring(OCCUP)]) == 6, "持久化往返后 OCCUP=6")
ok(pa and (pa.props[P.CREATURE_PROP_LVL] or pa.props[tostring(P.CREATURE_PROP_LVL)]) == 1, "持久化往返等级=1")

--------------------------------------------------------------------------------
print("== C. 职业链 99→100→110：扣费/门槛/保留 ==")
store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 10
role.props[P.ACTOR_PROP_EXP] = 77
role.skills = { 1101 }
role.slots = { 50204, 0, 0, 0, 0, 0 }
local keepSkills = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 100 })
dec = checkEncodable(ctx, "99->100")
ok(role.props[OCCUP] == 100, "99→100 职业更新")
ok(user.props[P.USER_PROP_SILVER] == 49970 and user.silver == 49970, "扣 30 银币(20100 组 type2)")
ok(eqList(propsBrushed(ctx, user.uid, P.USER_PROP_SILVER), { 49970 }), "推银币刷新帧 49970")
ok(role.props[P.CREATURE_PROP_LVL] == 10 and role.props[P.ACTOR_PROP_EXP] == 77, "保留等级/经验")
ok(eqList(role.skills, { 1101 }) and eqList(role.slots, { 50204, 0, 0, 0, 0, 0 }), "保留已学技能/已装配槽")
ok(role.props[P.CREATURE_PROP_STR] == 4 and role.props[P.CREATURE_PROP_DEX] == 3
    and role.props[P.CREATURE_PROP_AGI] == 4 and role.props[P.CREATURE_PROP_VIT] == 1,
    "99→100 六维 4/3/4/1")
ok(role.props[P.CREATURE_PROP_HP_MAX] == 4 and role.props[P.CREATURE_PROP_HP] == 2, "99→100 HP_MAX=4 HP=2")
ok(role.props[P.CREATURE_PROP_PATK] == 8 and role.props[P.CREATURE_PROP_BATTLE_AGI] == 4
    and role.props[P.CREATURE_PROP_WGT_MAX] == 1400 and role.props[P.CREATURE_PROP_PHIT] == 106, "99→100 派生属性")
ok(growth.unlockSlotCount(role.props[OCCUP]) == 4, "轻步兵解锁内部槽 1..4")
ok(ctx._dirty == 1, "99→100 dirty")
decStore = store_mod.decode(snap(store))
pa = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(pa and (pa.props[OCCUP] or pa.props[tostring(OCCUP)]) == 100, "持久化往返 OCCUP=100")
ok(pa and eqList(pa.skills, { 1101 }) and eqList(pa.slots, { 50204, 0, 0, 0, 0, 0 }), "持久化往返 skills/slots")
ok(pa and (pa.props[P.CREATURE_PROP_STR] or pa.props[tostring(P.CREATURE_PROP_STR)]) == 4, "持久化往返 STR=4")

-- 100→110：先把模拟成长后的 STR/AGI、LVL 填到门槛
role.props[P.CREATURE_PROP_STR] = 20
role.props[P.CREATURE_PROP_AGI] = 12
role.props[P.CREATURE_PROP_LVL] = 30
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 110 })
dec = checkEncodable(ctx, "100->110")
ok(role.props[OCCUP] == 110 and user.props[P.USER_PROP_SILVER] == 49770, "100→110 OCCUP=110 扣 200 银币")
ok(role.props[P.CREATURE_PROP_STR] == 26 and role.props[P.CREATURE_PROP_DEX] == 2
    and role.props[P.CREATURE_PROP_AGI] == 14 and role.props[P.CREATURE_PROP_VIT] == 4,
    "100→110 六维 26/2/14/4")
ok(role.props[P.CREATURE_PROP_HP_MAX] == 8 and role.props[P.CREATURE_PROP_HP] == 2, "100→110 HP_MAX=8 HP 保留 2")
ok(role.props[P.CREATURE_PROP_PATK] == 52 and role.props[P.CREATURE_PROP_PDEF] == 2
    and role.props[P.CREATURE_PROP_BATTLE_AGI] == 14 and role.props[P.CREATURE_PROP_WGT_MAX] == 3600
    and role.props[P.CREATURE_PROP_PHIT] == 104, "100→110 派生属性")
ok(eqList(propsBrushed(ctx, user.uid, P.USER_PROP_SILVER), { 49770 }), "100→110 推银币 49770")
ok(ctx._dirty == 1 and eqList(role.slots, { 50204, 0, 0, 0, 0, 0 }), "100→110 dirty 且槽保留")
-- 同一目标重复转职：已不是 100，preJob 不匹配 → 拒绝且不改状态
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 110 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
    "重复转同职业拒绝且不改状态")

-- 等级不足
store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 9
role.props[P.CREATURE_PROP_STR] = 99
role.props[P.CREATURE_PROP_AGI] = 99
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 100 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
    "LVL9 转 100 等级不足")

-- 属性门槛不足：已有职业 100，LVL30，STR=5<15
store, user, role = newWorld()
role.props[OCCUP] = 100
role.props[P.CREATURE_PROP_LVL] = 30
role.props[P.CREATURE_PROP_STR] = 5
role.props[P.CREATURE_PROP_AGI] = 12
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 110 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
    "STR 5<15 属性门槛不足不改状态")

-- 银币不足
store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 10
user.props[P.USER_PROP_SILVER] = 10
user.silver = 10
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 100 })
dec = checkEncodable(ctx, "silver-fail")
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eErrNotEnoughSilver and ctx.frames[1].msg.uid == role.uid,
    "银币 10<30 -> eErrNotEnoughSilver")
ok(ctx._dirty == 0 and snap(store) == before, "银币不足不改状态不扣费")
-- 其他分支：500 法师(10 银币)、300 骑兵→320(先扣50再扣200)
store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 10
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 500 })
ok(role.props[OCCUP] == 500 and user.props[P.USER_PROP_SILVER] == 49990, "99→500 见习法师扣 10 银币")
ok(role.props[P.CREATURE_PROP_DEX] == 3 and role.props[P.CREATURE_PROP_PER] == 3 and role.props[P.CREATURE_PROP_WIL] == 3,
    "99→500 含 PER/WIL 基准平移")
checkEncodable(ctx, "99->500")

store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 10
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 300 })
ok(role.props[OCCUP] == 300 and user.props[P.USER_PROP_SILVER] == 49950, "99→300 见习骑兵扣 50 银币")
role.props[P.CREATURE_PROP_LVL] = 30
role.props[P.CREATURE_PROP_STR] = 16
role.props[P.CREATURE_PROP_DEX] = 9
role.props[P.CREATURE_PROP_VIT] = 10 -- val 门槛 10
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 320 })
ok(role.props[OCCUP] == 320 and user.props[P.USER_PROP_SILVER] == 49750, "300→320 中骑兵扣 200 银币")
checkEncodable(ctx, "300->320")

--------------------------------------------------------------------------------
print("== D. 技能学习 ==")
store, user, role = newWorld()
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 50204 })
dec = checkEncodable(ctx, "learn50204")
ok(#ctx.frames == 4, "学习成功 4 帧: LearnSkillSC/SkillsSC/ActiveSkillSC/银币")
ok(ctx.frames[1].sub == T.eLearnSkillSC and ctx.frames[1].msg.errCode == Err.eErrOK
    and ctx.frames[1].msg.uid == role.uid and ctx.frames[1].msg.skillId == 50204, "LearnSkillSC errOK uid skillId=50204")
ok(dec[1] and dec[1].errCode == Err.eErrOK and dec[1].uid == role.uid and dec[1].skillId == 50204, "LearnSkillSC 编码往返")
ok(ctx.frames[2].sub == T.eSkillsSC, "随后 SkillsSC")
local dsk = dec[2]
ok(dsk and eqList(arr(dsk.skills), { 50204 }) and eqList(arr(dsk.slots), { 0, 0, 0, 0, 0, 0 })
    and dsk.skillId == 0 and dsk.adSkillId == 0, "SkillsSC 编码往返 skills={50204} slots 6 个 0")
ok(ctx.frames[3].sub == T.eActiveSkillSC and dec[3].uid == role.uid and dec[3].skillId == 0 and dec[3].adSkillId == 0,
    "ActiveSkillSC 编码往返")
ok(dec[4] and dec[4].uid == user.uid and dec[4].propID == P.USER_PROP_SILVER and dec[4].intValue == 49970,
    "银币刷新帧编码往返 49970")
ok(eqList(role.skills, { 50204 }) and eqList(role.slots, { 0, 0, 0, 0, 0, 0 }), "状态: skills={50204}, slots 全 0")
ok(user.props[P.USER_PROP_SILVER] == 49970 and user.silver == 49970, "扣 30 银币")
ok(ctx._dirty == 1, "学习成功 dirty")
decStore = store_mod.decode(snap(store))
pa = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(pa and eqList(pa.skills, { 50204 }), "学习持久化往返 skills={50204}")

-- 非法：未知技能 / 非根技能 / 重复学习 / 余额不足 / 缺参数
before = snap(store)
for _, case in ipairs({
    { { uid = role.uid, skillId = 99999 }, "未知技能" },
    { { uid = role.uid, skillId = 50205 }, "直接学高阶 50205" },
    { { uid = role.uid, skillId = 50204 }, "重复学习 50204" },
    { { uid = role.uid, skillId = "50204" }, "字符串 skillId" },
    { { uid = role.uid }, "缺 skillId" },
    { { uid = role.uid, skillId = 1112 }, "直接学 1101 链末级 1112" },
}) do
    ctx = newCtx(store)
    growth.learnSkillReq(ctx, case[1])
    ok(#ctx.frames == 1 and ctx.frames[1].sub == T.eLearnSkillSC
        and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
        "学习失败不改状态: " .. case[2])
    checkEncodable(ctx, "learnfail:" .. case[2])
end
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = 888888, skillId = 50402 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eErrNullObject and ctx._dirty == 0 and snap(store) == before,
    "学习不存在角色 -> eErrNullObject")

-- 余额不足
store, user, role = newWorld()
user.props[P.USER_PROP_SILVER] = 10
user.silver = 10
before = snap(store)
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 50402 })
dec = checkEncodable(ctx, "learn-silver-fail")
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eErrNotEnoughSilver and ctx.frames[1].msg.skillId == 50402,
    "学习余额 10<30 -> eErrNotEnoughSilver 回显 skillId")
ok(ctx._dirty == 0 and snap(store) == before, "学习余额不足不改状态不扣费")

-- 同组已装备时再次学习也应拒绝（ownedStageOfGroup 覆盖 slots）
store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 11 -- 任意合法数值即可，学习不校验等级
role.skills = {}
role.slots = { [1] = 50204, [2] = 0, [3] = 0, [4] = 0, [5] = 0, [6] = 0 }
before = snap(store)
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 50204 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and snap(store) == before,
    "已装在同组 50204 时重复学习拒绝")

--------------------------------------------------------------------------------
print("== E. 技能升级 ==")
store, user, role = newWorld()
role.skills = { 50204 }
ctx = newCtx(store)
growth.upgradeSkillReq(ctx, { uid = role.uid, skillId = 50204 })
dec = checkEncodable(ctx, "upgrade50204")
ok(#ctx.frames == 4, "升级成功 4 帧")
ok(ctx.frames[1].sub == T.eUpgradeSkillSC and ctx.frames[1].msg.errCode == Err.eErrOK
    and ctx.frames[1].msg.uid == role.uid and ctx.frames[1].msg.skillId == 50204,
    "UpgradeSkillSC errOK 回显旧 id 50204")
ok(dec[1] and dec[1].errCode == Err.eErrOK and dec[1].uid == role.uid and dec[1].skillId == 50204, "UpgradeSkillSC 编码往返")
local dsk2 = dec[2]
ok(dsk2 and dsk2.uid == role.uid and eqList(arr(dsk2.skills), { 50205 }) and eqList(arr(dsk2.slots), { 0, 0, 0, 0, 0, 0 }),
    "权威 SkillsSC 已改为新 id 50205")
ok(dec[3] and dec[3].uid == role.uid and dec[3].skillId == 0 and dec[3].adSkillId == 0, "ActiveSkillSC 编码往返")
ok(dec[4] and dec[4].intValue == 49950 and dec[4].uid == user.uid, "升级扣 50 银币并推银币 49950")
ok(eqList(role.skills, { 50205 }) and user.props[P.USER_PROP_SILVER] == 49950 and ctx._dirty == 1,
    "状态 skills={50205} 银币 49950 dirty")
decStore = store_mod.decode(snap(store))
pa = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(pa and eqList(pa.skills, { 50205 }), "升级持久化往返 {50205}")

-- 已满级 / 非当前持有 / 未知 id / 越级
before = snap(store)
for _, case in ipairs({
    { { uid = role.uid, skillId = 50205 }, "50205 已满级 nextskill=0" },
    { { uid = role.uid, skillId = 50204 }, "旧 id 50204 已不拥有" },
    { { uid = role.uid, skillId = 99999 }, "未知技能" },
    { { uid = role.uid }, "缺 skillId" },
}) do
    ctx = newCtx(store)
    growth.upgradeSkillReq(ctx, case[1])
    ok(#ctx.frames == 1 and ctx.frames[1].sub == T.eUpgradeSkillSC
        and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
        "升级失败不改状态: " .. case[2])
    checkEncodable(ctx, "upgradefail:" .. case[2])
end

-- 50402 连升两级：50402→50403→50404，各扣 50
store, user, role = newWorld()
role.skills = { 50402 }
ctx = newCtx(store)
growth.upgradeSkillReq(ctx, { uid = role.uid, skillId = 50402 })
ok(eqList(role.skills, { 50403 }) and user.props[P.USER_PROP_SILVER] == 49950, "50402→50403")
checkEncodable(ctx, "upgrade50402")
ctx = newCtx(store)
growth.upgradeSkillReq(ctx, { uid = role.uid, skillId = 50403 })
ok(eqList(role.skills, { 50404 }) and user.props[P.USER_PROP_SILVER] == 49900, "50403→50404")
checkEncodable(ctx, "upgrade50403")

-- 升级余额不足
store, user, role = newWorld()
role.skills = { 50402 }
user.props[P.USER_PROP_SILVER] = 20
user.silver = 20
before = snap(store)
ctx = newCtx(store)
growth.upgradeSkillReq(ctx, { uid = role.uid, skillId = 50402 })
dec = checkEncodable(ctx, "upgrade-silver-fail")
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eErrNotEnoughSilver
    and ctx.frames[1].msg.skillId == 50402 and ctx._dirty == 0 and snap(store) == before,
    "升级余额 20<50 -> eErrNotEnoughSilver 不改状态")

-- 已装备技能升级：50204 占槽 1 → 升级后槽内变 50205，已学列表仍空
store, user, role = newWorld()
role.skills = { 50204 }
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 50204 })
ok(role.slots[1] == 50204 and #role.skills == 0, "先装配 50204 到内部槽1")
ctx = newCtx(store)
growth.upgradeSkillReq(ctx, { uid = role.uid, skillId = 50204 })
dec = checkEncodable(ctx, "upgrade-equipped")
ok(role.slots[1] == 50205 and #role.skills == 0, "已装备升级后槽内 50204→50205，已学列表不重复")
ok(dec[2] and eqList(arr(dec[2].skills), {}) and eqList(arr(dec[2].slots), { 50205, 0, 0, 0, 0, 0 }),
    "权威 SkillsSC slots[1]=50205")
ok(user.props[P.USER_PROP_SILVER] == 49950 and ctx._dirty == 1, "装备升级扣 50 银币")
-- 卸下升级后的技能：回到已学列表 {50205}
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 0 })
ok(ctx.frames[1].msg.errCode == Err.eErrOK and ctx.frames[1].msg.skillId == 0 and ctx.frames[1].msg.oldSkillId == 50205,
    "卸载回包 skillId=0 oldSkillId=50205")
ok(role.slots[1] == 0 and eqList(role.skills, { 50205 }), "卸载后旧技能 50205 回到已学列表")
checkEncodable(ctx, "unequip-upgraded")

--------------------------------------------------------------------------------
print("== F. 装配 / 替换 / 卸载 / 槽位限制 ==")
store, user, role = newWorld()
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 50204 })
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 50402 })
ok(eqList(role.skills, { 50204, 50402 }) and user.props[P.USER_PROP_SILVER] == 49940, "先学 50204/50402")

ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 50204 })
dec = checkEncodable(ctx, "equip50204")
ok(#ctx.frames == 3, "装配成功 3 帧: EquipSkillSC/SkillsSC/ActiveSkillSC")
ok(ctx.frames[1].sub == T.eEquipSkillCSC and ctx.frames[1].msg.errCode == Err.eErrOK
    and ctx.frames[1].msg.uid == role.uid and ctx.frames[1].msg.slot == 0
    and ctx.frames[1].msg.skillId == 50204 and ctx.frames[1].msg.oldSkillId == 0,
    "EquipSkillSC errOK slot(0基)=0 skillId=50204 oldSkillId=0")
ok(dec[1] and dec[1].errCode == Err.eErrOK and dec[1].slot == 0 and dec[1].skillId == 50204 and dec[1].oldSkillId == 0,
    "EquipSkillSC 编码往返（子ID为请求同一枚举1012）")
ok(role.slots[1] == 50204 and eqList(role.skills, { 50402 }), "内部槽1=50204，已学列表剩 50402")
ok(dec[2] and eqList(arr(dec[2].skills), { 50402 }) and eqList(arr(dec[2].slots), { 50204, 0, 0, 0, 0, 0 }),
    "SkillsSC 编码往返与状态一致")
ok(ctx._dirty == 1 and user.props[P.USER_PROP_SILVER] == 49940, "装配免费、dirty=1")
decStore = store_mod.decode(snap(store))
pa = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(pa and eqList(pa.slots, { 50204, 0, 0, 0, 0, 0 }) and eqList(pa.skills, { 50402 }), "装配持久化往返 slots/skills")

-- 同槽替换：50402 顶替 50204，oldSkillId=50204，50204 回已学列表
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 50402 })
dec = checkEncodable(ctx, "replace50402")
ok(ctx.frames[1].msg.errCode == Err.eErrOK and ctx.frames[1].msg.skillId == 50402 and ctx.frames[1].msg.oldSkillId == 50204,
    "替换回包 oldSkillId=50204 skillId=50402")
ok(role.slots[1] == 50402 and eqList(role.skills, { 50204 }), "槽1=50402，旧技能 50204 回已学列表")
ok(dec[2] and eqList(arr(dec[2].skills), { 50204 }) and eqList(arr(dec[2].slots), { 50402, 0, 0, 0, 0, 0 }),
    "替换后 SkillsSC 编码往返")
ok(ctx._dirty == 1 and #ctx.frames == 3, "替换 dirty 且无银币帧")

-- 同槽同技能重复装配 → 拒绝且不改状态
before = snap(store)
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 50402 })
dec = checkEncodable(ctx, "equip-same-fail")
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong
    and ctx.frames[1].msg.oldSkillId == 50402 and ctx._dirty == 0 and snap(store) == before,
    "同槽同技能拒绝且 oldSkillId=当前槽值")
ok(ctx.frames[1].msg.skillId == 50402 and ctx.frames[1].msg.slot == 0, "失败回包仍回显 sanitized slot/skillId")

-- 卸载：slot0 -> oldSkillId=50402，已学列表追加 50402
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 0 })
dec = checkEncodable(ctx, "unequip")
ok(ctx.frames[1].msg.errCode == Err.eErrOK and ctx.frames[1].msg.slot == 0
    and ctx.frames[1].msg.skillId == 0 and ctx.frames[1].msg.oldSkillId == 50402,
    "卸载回包 skillId=0 oldSkillId=50402")
ok(role.slots[1] == 0 and eqList(role.skills, { 50204, 50402 }), "卸载后槽1清空，旧技能回已学列表")
ok(dec[2] and eqList(arr(dec[2].skills), { 50204, 50402 }) and eqList(arr(dec[2].slots), { 0, 0, 0, 0, 0, 0 }),
    "卸载后 SkillsSC 编码往返")
ok(ctx._dirty == 1, "卸载 dirty")
-- 重复卸载空槽 → 拒绝
before = snap(store)
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 0 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
    "卸载空槽拒绝且不改状态")

-- 非法参数集合（在干净 actor 上：skills={50204}，无 slots）
store, user, role = newWorld()
role.skills = { 50204 }
before = snap(store)
for _, case in ipairs({
    { { uid = role.uid, slot = -1, skillId = 50204 }, "slot=-1" },
    { { uid = role.uid, slot = 6, skillId = 50204 }, "slot=6 越界(仅0..5)" },
    { { uid = role.uid, slot = 1.5, skillId = 50204 }, "小数 slot" },
    { { uid = role.uid, slot = "0", skillId = 50204 }, "字符串 slot" },
    { { uid = role.uid, slot = 0, skillId = "50204" }, "字符串 skillId" },
    { { uid = role.uid, slot = 0 }, "缺 skillId" },
    { { uid = role.uid, slot = 0, skillId = 1101 }, "未学习/不拥有 1101" },
    { { uid = role.uid, slot = 0, skillId = 99999 }, "未知技能 99999" },
    { { uid = role.uid, slot = 1, skillId = 50204 }, "内部槽2保留给职业被动" },
    { { uid = role.uid, slot = 2, skillId = 50204 }, "slot 掩码129不含内部槽3" },
    { { uid = role.uid, slot = 3, skillId = 50204 }, "slot 掩码129不含内部槽4且未解锁" },
}) do
    ctx = newCtx(store)
    growth.equipSkillReq(ctx, case[1])
    dec = checkEncodable(ctx, "equipfail:" .. case[2])
    ok(#ctx.frames == 1 and ctx.frames[1].sub == T.eEquipSkillCSC
        and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
        "非法装配不改状态: " .. case[2])
end
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = 424242, slot = 0, skillId = 50204 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eErrNullObject and snap(store) == before, "装配不存在角色")

-- 槽位解锁随转职变化 + 被动槽位掩码(120 → 内部槽4..7)
store, user, role = newWorld()
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 1101 })
before = snap(store)
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 0, skillId = 1101 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and snap(store) == before, "1101(slot=120) 不可装内部槽1")
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 3, skillId = 1101 })
dec = checkEncodable(ctx, "equip1101-locked")
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and snap(store) == before,
    "初心者仅解锁 1..3，内部槽4(slot=3)锁定")
-- 转职轻步兵：解锁 1..4
role.props[P.CREATURE_PROP_LVL] = 10
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 100 })
ok(role.props[OCCUP] == 100 and growth.unlockSlotCount(100) == 4, "转职轻步兵解锁槽4")
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 3, skillId = 1101 })
dec = checkEncodable(ctx, "equip1101-slotted")
ok(#ctx.frames == 3 and ctx.frames[1].msg.errCode == Err.eErrOK
    and ctx.frames[1].msg.slot == 3 and ctx.frames[1].msg.skillId == 1101 and ctx.frames[1].msg.oldSkillId == 0,
    "转职后可装 1101 到线槽3(内部槽4)，回包回显 slot=3")
ok(role.slots[4] == 1101 and #role.skills == 0, "内部 slots[4]=1101，已学列表清空")
ok(dec[2] and eqList(arr(dec[2].skills), {}) and eqList(arr(dec[2].slots), { 0, 0, 0, 1101, 0, 0 }),
    "SkillsSC 编码往返 slots={0,0,0,1101,0,0}")
ok(ctx._dirty == 1 and user.props[P.USER_PROP_SILVER] == 49940, "装配免费（学习 1101 扣 30 + 转职扣 30，余 49940）")
-- 已装备在槽4的技能不能再装到槽5（即使槽5也兼容掩码120且未解锁会先失败；这里直接验证同技能唯一）
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 3, skillId = 1101 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0, "槽4已有1101，重复装配拒绝")
-- 卸载槽4
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 3, skillId = 0 })
ok(ctx.frames[1].msg.errCode == Err.eErrOK and ctx.frames[1].msg.slot == 3 and ctx.frames[1].msg.oldSkillId == 1101,
    "卸载槽4 oldSkillId=1101")
ok(role.slots[4] == 0 and eqList(role.skills, { 1101 }), "卸载后 1101 回已学列表")
checkEncodable(ctx, "unequip1101")
ok(ctx._dirty == 1, "槽4卸载 dirty")

-- 槽2(线1)无论装备/卸载都拒绝
before = snap(store)
for _, req in ipairs({
    { uid = role.uid, slot = 1, skillId = 1101 },
    { uid = role.uid, slot = 1, skillId = 0 },
}) do
    ctx = newCtx(store)
    growth.equipSkillReq(ctx, req)
    ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and ctx._dirty == 0 and snap(store) == before,
        "槽2保留：装备/卸载均拒绝且不改状态")
end

--------------------------------------------------------------------------------
print("== G. 入站 protobuf 往返驱动 ==")
store, user, role = newWorld()
role.props[P.CREATURE_PROP_LVL] = 10
-- ChangeJobCS 真实编码 → 解码 → handler
local cj = pbwrap.new("ThingMsg_pb", "ChangeJobCS")
cj.uid = role.uid
cj.newJobId = 100
local cjBytes = pbwrap.encode(cj)
ok(cjBytes == pbwrap.encode(cj) and #cjBytes > 0, "ChangeJobCS 出站编码")
local cjDec = pbwrap.decode("ThingMsg_pb", "ChangeJobCS", cjBytes)
ok(cjDec.uid == role.uid and cjDec.newJobId == 100, "ChangeJobCS 往返字段")
ctx = newCtx(store)
growth.changeJobReq(ctx, cjDec)
ok(role.props[OCCUP] == 100 and user.props[P.USER_PROP_SILVER] == 49970, "解码后的 ChangeJobCS 驱动真实转职")
checkEncodable(ctx, "wire-changejob")

-- EquipSkillCS 真实编码 → 解码 → handler（旧客户端可正常发出）
local eq = pbwrap.new("ThingMsg_pb", "EquipSkillCS")
eq.uid = role.uid
eq.slot = 0
eq.skillId = 50402
local eqBytes = pbwrap.encode(eq)
local eqDec = pbwrap.decode("ThingMsg_pb", "EquipSkillCS", eqBytes)
ok(eqDec.uid == role.uid and eqDec.slot == 0 and eqDec.skillId == 50402, "EquipSkillCS 往返字段")
role.skills = { 50402 }
ctx = newCtx(store)
growth.equipSkillReq(ctx, eqDec)
ok(role.slots[1] == 50402 and ctx.frames[1].msg.errCode == Err.eErrOK, "解码后的 EquipSkillCS 驱动真实装配")
checkEncodable(ctx, "wire-equip")

-- 学习/升级：客户端补丁将用 LearnSkillSC()/UpgradeSkillSC() 作为请求体(uid=2,skillId=3 与 SC 同布局)
local lq = pbwrap.new("ThingMsg_pb", "LearnSkillSC")
lq.uid = role.uid
lq.skillId = 50204
local lqBytes = pbwrap.encode(lq)
local lqDec = pbwrap.decode("ThingMsg_pb", "LearnSkillSC", lqBytes)
ok(lqDec.uid == role.uid and lqDec.skillId == 50204, "学习请求可复用 LearnSkillSC 布局(uid/skillId)")
ctx = newCtx(store)
growth.learnSkillReq(ctx, lqDec)
ok(eqList(role.skills, { 50204 }) and ctx.frames[1].msg.errCode == Err.eErrOK, "解码后的学习请求驱动真实学习")
checkEncodable(ctx, "wire-learn")
local uq = pbwrap.new("ThingMsg_pb", "UpgradeSkillSC")
uq.uid = role.uid
uq.skillId = 50204
local uqDec = pbwrap.decode("ThingMsg_pb", "UpgradeSkillSC", pbwrap.encode(uq))
ok(uqDec.uid == role.uid and uqDec.skillId == 50204, "升级请求可复用 UpgradeSkillSC 布局(uid/skillId)")
ctx = newCtx(store)
growth.upgradeSkillReq(ctx, uqDec)
ok(eqList(role.skills, { 50205 }) and ctx.frames[1].msg.errCode == Err.eErrOK, "解码后的升级请求驱动真实升级")
checkEncodable(ctx, "wire-upgrade")

-- 可调离线成本参数生效（不污染其它测试：本段结束后恢复）
local oldLearn = growth.RULES.learnSilverCost
growth.RULES.learnSilverCost = 0
ctx = newCtx(store)
growth.learnSkillReq(ctx, { uid = role.uid, skillId = 1101 })
ok(#ctx.frames == 3 and ctx.frames[1].msg.errCode == Err.eErrOK and ctx.frames[3].sub == T.eActiveSkillSC,
    "learnSilverCost=0 时学习 1101 成功且不发银币帧")
growth.RULES.learnSilverCost = oldLearn

print(string.format("\n[logic-growth] pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end
