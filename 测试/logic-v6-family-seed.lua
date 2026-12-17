-- logic-v6-family-seed.lua —— 离线家族性别/爵位种子 + 真实婚配→怀孕→生产闭环（wire 级）
--
-- 背景（真机可玩性缺口）：
--   1) thing.FAMILY_NAMES 原先把女性写成 sex=2，而客户端 SEX 只有 FEMALE=0 / MALE=1，
--      导致这些角色在婚配资格校验里既非男也非女；本测试防回归。
--   2) 婚配窗口 MarryWnd:initData 只列 `title>0 and title<=titleMax` 的未婚角色；
--      离线家族原模板 title 全 0 → 左列无候选人，相亲/婚配/怀孕/生育根本点不进去。
--   3) 走真实路由（Logic.handleFrame）跑通：推荐(真实异性家族成员) → 提亲/回信 →
--      婚礼 → 推进 3 个月 → 生产通知 → 子女血统/关系/存档往返。
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter v6-family

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local Logic = require "logic.init"
local Thing = require "logic.thing"
local marriage = require "logic.marriage"
local world = require "logic.world"

local P = C.prop
local MARRY = 3008
local CLAN = 3010
local OK = 1

Logic.install()

local function waitHttp() end -- noop

local function opts(store, dirtyFn)
    return { store = store, store_dirty = dirtyFn or function() end }
end

local function send(store, cmd, sub, reqObj)
    local frames = Logic.handleFrame("game", cmd, sub, pbwrap.encode(reqObj), opts(store))
    return frames or {}
end

local function findFrame(frames, cmd, sub)
    for _, f in ipairs(frames) do
        if f.cmdID == cmd and f.subID == sub then
            return f
        end
    end
    return nil
end

local function decodeFrame(f, mod, cls)
    return pbwrap.decode(mod, cls, f.data)
end

--------------------------------------------------------------------------------
env.section("A. 新存档：家族性别合法 + 成年先祖带爵位")
--------------------------------------------------------------------------------
local store = Store.newGame()
store.account = { userId = 1 }
Thing.ensureFamily(store, 10)

local byName = {}
local male, female, underage, teacher = 0, 0, 0, 0
for _, a in pairs(store.actors) do
    byName[a.name] = a
    local sex = tonumber(a.props[P.CREATURE_PROP_SEX])
    env.ok(sex == 0 or sex == 1, string.format("%s 性别为合法 SEX(0/1)，实际 %s", tostring(a.name), tostring(sex)))
    if sex == 1 then male = male + 1 elseif sex == 0 then female = female + 1 end
    local career = tonumber(a.props[P.ACTOR_PROP_CAREER_STATUS]) or 0
    local title = tonumber(a.props[P.ACTOR_PROP_TITLE]) or 0
    local age = tonumber(a.age) or 0
    if career == 2 then
        underage = underage + 1
        env.eq(title, 0, "未成年学徒不给爵位")
    elseif age >= 16 * 12 then
        env.eq(title, 1, tostring(a.name) .. " 成年先祖爵位=1（婚配候选可见）")
        if a.name == "离线教官·玖" then teacher = title end
    end
end
env.ok(male >= 4 and female >= 4, string.format("男女先祖都有多个（男%s 女%s）", male, female))
env.eq(underage, 1, "1 个未成年学徒")
env.ok(type(store.titles) == "table" and type(store.titles.owned) == "table", "爵位状态已建立")
local owns1 = false
for _, e in ipairs(store.titles and store.titles.owned or {}) do
    local id = type(e) == "table" and tonumber(e.id) or tonumber(e)
    if id == 1 then owns1 = true end
end
env.ok(owns1, "爵位 1（骑士）已记入已拥有列表，称号界面一致")

local role = Thing.commitRole(store, "测试主角")
store.role.uid = role.uid
store.role.created = true
local user = Thing.ensureUser(store)
user.worldTime = 25
user.props[P.USER_PROP_TIME] = 25
user.silver = 50000
user.props[P.USER_PROP_SILVER] = 50000

--------------------------------------------------------------------------------
env.section("B. 老存档迁移：sex=2→0、补爵位，不碰玩家亲生孩子")
--------------------------------------------------------------------------------
local old = Store.newGame()
old.actors = {
    [11] = { uid = 11, name = "离线先祖·贰", kind = "family", age = 276,
             props = { [P.CREATURE_PROP_SEX] = 2, [P.ACTOR_PROP_TITLE] = 0, [P.ACTOR_PROP_CAREER_STATUS] = 0 } },
    [12] = { uid = 12, name = "离线先祖·壹", kind = "family", age = 300,
             props = { [P.CREATURE_PROP_SEX] = 1, [P.ACTOR_PROP_TITLE] = 0, [P.ACTOR_PROP_CAREER_STATUS] = 0 } },
    [13] = { uid = 13, name = "宝宝甲", kind = "family", age = 0,
             props = { [P.CREATURE_PROP_SEX] = 1, [P.ACTOR_PROP_TITLE] = 0, [P.ACTOR_PROP_CAREER_STATUS] = 1 } },
}
Thing.ensureFamily(old, 10)
env.eq(old.actors[11].props[P.CREATURE_PROP_SEX], 0, "老存档女性 sex=2 迁移为 0")
env.eq(old.actors[11].props[P.ACTOR_PROP_TITLE], 1, "老存档成年先祖补爵位 1（女）")
env.eq(old.actors[12].props[P.ACTOR_PROP_TITLE], 1, "老存档成年先祖补爵位 1（男）")
env.eq(old.actors[13].props[P.ACTOR_PROP_TITLE], 0, "非模板角色（亲生孩子）不被补爵位")
env.eq(old.actors[13].props[P.CREATURE_PROP_SEX], 1, "亲生孩子性别不被改动")

--------------------------------------------------------------------------------
env.section("C. 真实路由：推荐 → 提亲 → 婚礼 → 怀孕 → 生产 → 家族关系")
--------------------------------------------------------------------------------
local husband = byName["离线先祖·壹"]
local wife = byName["离线先祖·贰"]
env.ok(husband and wife, "取到一男一女两位模板先祖")
env.eq(husband.props[P.CREATURE_PROP_SEX], 1, "壹 是男性(1)")
env.eq(wife.props[P.CREATURE_PROP_SEX], 0, "贰 是女性(0)")

-- 1) 推荐：必须命中真实异性家族成员（而非外族虚拟候选）
local req = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS")
req.actorUid = husband.uid
req.prestigeType = 1
local frames = send(store, MARRY, 1001, req)
local frec = findFrame(frames, MARRY, 1002)
env.ok(frec ~= nil, "MatchmakerRecommendCS → MatchmakerRecommendSC")
local rec = frec and decodeFrame(frec, "MarryMsg_pb", "MatchmakerRecommendSC")
env.eq(rec and rec.errCode, OK, "推荐成功（errCode=OK）")
env.eq(rec and rec.status, 2, "状态进入 eInMatchmaker(2)")
env.ok(rec and rec.info and rec.info.mateId == wife.uid, "推荐对象是真实女性家族成员 贰（不是外族虚拟候选）")
env.eq(rec and rec.info and rec.info.sex, 0, "推荐对象 sex=0")
env.eq(rec and rec.info and rec.info.socialStatus, 1, "推荐对象社会地位=爵位 1")
env.ok(store.actors[husband.uid].props[P.ACTOR_PROP_MARRY_STATUS] == 2, "男方婚姻状态写入 eInMatchmaker")

-- 2) 解锁情报可选：这里直接提亲
local letter = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS")
letter.actorUid = husband.uid
letter.mateId = rec.info.mateId
frames = send(store, MARRY, 1005, letter)
local freply = findFrame(frames, MARRY, 1010)
env.ok(freply ~= nil, "SendLoveLetterCS 推送 ReplyLoveLetterSC(1010)")
local reply = freply and decodeFrame(freply, "MarryMsg_pb", "ReplyLoveLetterSC")
env.eq(reply and reply.errCode, OK, "提亲成功")
env.ok(reply and reply.wedding and #reply.wedding == 1, "回信携带婚礼邀请")
env.eq(reply and reply.wedding and reply.wedding[1].refused, 0, "离线秒回不拒绝")

-- 3) 选婚礼档次完婚
local gift = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS")
gift.actorUid = husband.uid
gift.giftType = 1
frames = send(store, MARRY, 1011, gift)
local fgift = findFrame(frames, MARRY, 1012)
env.ok(fgift ~= nil, "ChooseWeddingGiftCS → ChooseWeddingGiftSC")
local gsc = fgift and decodeFrame(fgift, "MarryMsg_pb", "ChooseWeddingGiftSC")
env.eq(gsc and gsc.errCode, OK, "婚礼完成 errCode=OK")
env.eq(store.actors[husband.uid].spouseUid, wife.uid, "男方 spouseUid=女方")
env.eq(store.actors[wife.uid].spouseUid, husband.uid, "女方 spouseUid=男方")
env.eq(store.actors[wife.uid].props[P.ACTOR_PROP_MARRY_STATUS], 8, "女方婚礼后自动受孕 → 婚姻状态 ePregnant(8)")

-- v6 成就：一次真实完婚计 t40012/t40022 各 1；重放不得重复计数
local ac = store.achievement and store.achievement.counters or {}
env.eq(ac.t40012 or 0, 1, "完婚成就 t40012=1")
env.eq(ac.t40022 or 0, 1, "完婚成就 t40022=1")
frames = send(store, MARRY, 1011, gift)
local fgift2 = findFrame(frames, MARRY, 1012)
local gsc2 = fgift2 and decodeFrame(fgift2, "MarryMsg_pb", "ChooseWeddingGiftSC")
env.eq(gsc2 and gsc2.errCode, OK, "重放婚礼请求幂等返回 OK")
ac = store.achievement and store.achievement.counters or {}
env.eq(ac.t40012 or 0, 1, "重放不重复计 t40012")
env.eq(ac.t40022 or 0, 1, "重放不重复计 t40022")

-- 4) 推进 3 个月 → 到月生产（通过 module 的时间钩子 + 心跳代理）
local user2 = Thing.ensureUser(store)
local t0 = user2.worldTime
local preg
for _, p in ipairs(store.family and store.family.pregnancies or {}) do
    if p.motherUid == wife.uid then preg = p end
end
env.ok(preg ~= nil, "婚礼后自动受孕（孕期记录存在）")
env.eq(preg and preg.dueMonth, t0 + 3, "孕期 due = 当前 + 3 月")

user2.worldTime = t0 + 3
user2.props[P.USER_PROP_TIME] = t0 + 3
local hbFrames = {}
local proxy = {
    role = "game", store = store, store_dirty = function() end,
    respond = function(cmd, sub, msg) hbFrames[#hbFrames + 1] = { cmdID = cmd, subID = sub, msg = msg } end,
}
marriage.onHeartbeat(store, proxy)
local notice
for _, f in ipairs(hbFrames) do
    if f.cmdID == CLAN and f.subID == 1201 then notice = f.msg end
end
env.ok(notice ~= nil, "到月心跳推送 GotChildNoticeSC(3010/1201)")
local noticeDec = notice and pbwrap.decode("ClanMsg_pb", "GotChildNoticeSC", pbwrap.encode(notice))
env.ok(noticeDec and noticeDec.fatherDbId == husband.uid and noticeDec.motherDbId == wife.uid,
    "出生通知父亲/母亲 id 正确")
local childUid = noticeDec and noticeDec.childrenDbId and noticeDec.childrenDbId[1]
local child = childUid and store.actors[childUid]
env.ok(child ~= nil, "新生儿已写入 store.actors")
env.ok(child and (child.props[P.CREATURE_PROP_SEX] == 0 or child.props[P.CREATURE_PROP_SEX] == 1),
    "新生儿性别合法(0/1)")
env.ok(child and child.fatherUid == husband.uid and child.motherUid == wife.uid, "新生儿父母关系写入")
env.ok(child and type(child.descent) == "table" and type(child.descent.partIds) == "table" and #child.descent.partIds > 0,
    "新生儿携带血统部件")
env.ok(child and type(child.genetics) == "table" and child.generation == 1, "新生儿遗传元数据/世代=1")
env.eq(tonumber(child and child.props[P.ACTOR_PROP_TITLE]) or 0, 0, "新生儿无爵位（候选列表不会误显示婴儿）")
env.eq(store.actors[wife.uid].props[P.ACTOR_PROP_MARRY_STATUS], 9, "母亲进入哺乳/产后状态(9)")

-- 5) 再推进 1 个月不应重复生产
user2.worldTime = t0 + 4
user2.props[P.USER_PROP_TIME] = t0 + 4
local hb2 = {}
marriage.onHeartbeat(store, {
    role = "game", store = store, store_dirty = function() end,
    respond = function(cmd, sub, msg) hb2[#hb2 + 1] = { cmdID = cmd, subID = sub, msg = msg } end,
})
local dup = false
for _, f in ipairs(hb2) do if f.cmdID == CLAN and f.subID == 1201 then dup = true end end
env.ok(not dup, "已出生后不重复推送出生通知")

-- 6) 家族关系查询（真实路由）
local rel = pbwrap.new("ClanMsg_pb", "GetActorRelationshipCS")
rel.actorId = childUid
frames = send(store, CLAN, 1103, rel)
local frel = findFrame(frames, CLAN, 1104)
env.ok(frel ~= nil, "GetActorRelationshipCS → GetActorRelationshipSC")
local reld = frel and decodeFrame(frel, "ClanMsg_pb", "GetActorRelationshipSC")
env.ok(reld and reld.errCode == OK and reld.data, "关系查询成功")
env.eq(reld and reld.data and reld.data.fatherActorDbId, husband.uid, "关系：父亲")
env.eq(reld and reld.data and reld.data.motherActorDbId, wife.uid, "关系：母亲")

-- 7) 存档往返后孩子/配偶仍在
local loaded = Store.decode(Store.encode(store))
Store.restoreNumericKeys(loaded, 0)
env.ok(loaded.actors[childUid] ~= nil and loaded.actors[childUid].fatherUid == husband.uid,
    "存档往返后孩子仍存在且父母关系保持")
env.eq(loaded.actors[husband.uid].spouseUid, wife.uid, "存档往返后婚姻关系保持")

local code = env.finish("v6 家族种子：性别/爵位种子 + 真实婚配生育闭环")
os.exit(code)
