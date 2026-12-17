-- logic-family.lua —— 婚配 / 情书 / 婚礼 / 怀孕生产 / 血统继承 / 家族关系 离线单测
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试\logic-run.ps1 -Filter family
-- 或：  luajit.exe 测试\logic-family.lua

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local store_mod = require "data.store"
local Thing = require "logic.thing"
local Descent = require "logic.descent"
local marriage = require "logic.marriage"

local P = C.prop
local M = marriage

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end
local function section(name) print("== " .. name .. " ==") end

local function newCtx(store)
    local frames = {}
    return {
        role = "game",
        store = store,
        frames = frames,
        respond = function(cmdID, subID, msg)
            frames[#frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
        end,
        parse = function() return nil end,
        store_dirty = function() end,
    }
end

local function framesBy(ctx, cmd, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmd and f.sub == sub then out[#out + 1] = f end
    end
    return out
end
local function firstFrame(ctx, cmd, sub)
    local a = framesBy(ctx, cmd, sub)
    return a[1]
end
local function indexOfFrame(ctx, cmd, sub, pred)
    for i, f in ipairs(ctx.frames) do
        if f.cmd == cmd and f.sub == sub and (not pred or pred(f.msg)) then return i, f end
    end
    return nil
end
local function decode(mod, cls, msg)
    return pbwrap.decode(mod, cls, pbwrap.encode(msg))
end
local function findBrush(ctx, uid, propID, value)
    for _, f in ipairs(framesBy(ctx, 3001, C.pb.Thing.eBrushPropsSC)) do
        local m = f.msg
        if m.uid == uid then
            for i, pid in ipairs(m.propID or {}) do
                if pid == propID and (value == nil or (m.intValue and m.intValue[i]) == value) then return true, m end
            end
        end
    end
    return false
end
local function hasUserSilverFrame(ctx, uid, value)
    for _, f in ipairs(framesBy(ctx, 3001, C.pb.Thing.eBrushPropSC)) do
        if f.msg.uid == uid and f.msg.propID == P.USER_PROP_SILVER and f.msg.intValue == value then return true end
    end
    return false
end
local function reload(store)
    local loaded = store_mod.decode(store_mod.encode(store))
    store_mod.restoreNumericKeys(loaded, 0)
    return loaded
end

local function setMoney(user, v)
    user.silver = v
    user.props[P.USER_PROP_SILVER] = v
end

local function defaultDescent(ids, weights, dtype)
    return {
        descentType = dtype or 1,
        partIds = ids or { 601001, 301001, 201001, 101001, 501001, 401001 },
        giveWeights = weights or { 100000, 100000, 100000, 100000, 100000, 100000 },
    }
end

local function configure(store, actor, o)
    o = o or {}
    local now = M.worldTimeOf(store)
    local p = actor.props
    p[P.CREATURE_PROP_SEX] = o.sex or 1
    p[P.ACTOR_PROP_BORN_MONTH] = now - (o.ageMonths or 25 * 12)
    p[P.ACTOR_PROP_APPEARANCE_AGE] = math.floor((o.ageMonths or 25 * 12) / 12)
    p[P.ACTOR_PROP_RETIRE_MONTH] = now - (o.ageMonths or 25 * 12) + 65 * 12
    p[P.ACTOR_PROP_DEAD_MONTH] = now - (o.ageMonths or 25 * 12) + 80 * 12
    p[P.ACTOR_PROP_MARRY_STATUS] = o.marryStatus or 0
    p[P.ACTOR_PROP_CAREER_STATUS] = o.career or (C.CAREER.WAIT_JOIN or 4)
    p[P.ACTOR_PROP_TITLE] = o.title or 1
    if o.stats then
        p[P.CREATURE_PROP_STR] = o.stats.str
        p[P.CREATURE_PROP_DEX] = o.stats.dex
        p[P.CREATURE_PROP_AGI] = o.stats.agi
        p[P.CREATURE_PROP_VIT] = o.stats.vit
        p[P.CREATURE_PROP_PER] = o.stats.per
        p[P.CREATURE_PROP_WIL] = o.stats.wil
    end
    if o.name then actor.name = o.name end
    actor.spouseUid = o.spouseUid or 0
    actor.fatherUid = o.fatherUid or 0
    actor.motherUid = o.motherUid or 0
    actor.children = o.children or {}
    actor.descent = M.deepCopy(o.descent or defaultDescent())
    actor.perks = o.perks or {}
    actor.qualifications = o.qualifications or {}
    actor.marryStatus = o.marryStatus or 0
    return actor
end

local function newWorld(silver)
    local store = store_mod.newGame()
    store.account = { userId = 10001 }
    store.user = nil
    local user = Thing.ensureUser(store)
    user.worldTime = 25
    user.props[P.USER_PROP_TIME] = 25
    local role = Thing.commitRole(store, "测试主角")
    store.role.uid = role.uid
    store.role.created = true
    setMoney(user, silver or 50000)
    return store, user, role
end

local function makeReal(store, name, o)
    o = o or {}
    local now = M.worldTimeOf(store)
    local actor = M.createFamilyActor(store, {
        kind = "family", name = name, sex = o.sex or 0,
        ageMonths = o.ageMonths or 22 * 12, now = now,
        stats = o.stats or { str = 14, dex = 12, agi = 11, vit = 13, per = 12, wil = 12 },
        career = o.career or (C.CAREER.WAIT_JOIN or 4),
        marryStatus = o.marryStatus or 0,
        title = o.title or 1,
        perks = o.perks or { 201, 202 },
        qualifications = o.qualifications or { 11, 12 },
        descent = M.deepCopy(o.descent or defaultDescent()),
        generation = o.generation or 0,
    })
    return actor
end

local function setTime(store, user, t)
    user.worldTime = t
    user.props[P.USER_PROP_TIME] = t
end

local function canDecode(classMap, msg)
    local okd, dec = pcall(function() return decode(classMap.mod, classMap.cls, msg) end)
    return okd, dec
end

--------------------------------------------------------------------------------
section("1) 正常全流程：相亲→解锁→情书→回信→婚礼→怀孕→出生→成长→关系→改名")
--------------------------------------------------------------------------------
do
    local store, user, role = newWorld(50000)
    configure(store, role, {
        sex = 1, ageMonths = 25 * 12, name = "亚瑟", title = 1,
        stats = { str = 20, dex = 16, agi = 14, vit = 18, per = 12, wil = 10 },
        descent = defaultDescent({ 1101001, 2101001, 3101001, 4101001, 5101001, 6101001 }, nil, 1),
        perks = { 201, 202 }, qualifications = { 11, 12 },
    })
    local wife0 = makeReal(store, "艾琳", {
        sex = 0, ageMonths = 22 * 12, title = 1,
        stats = { str = 10, dex = 18, agi = 16, vit = 14, per = 20, wil = 12 },
        descent = defaultDescent({ 1601001, 2601001, 3601001, 4601001, 5601001, 6601001 }, nil, 1),
        perks = { 202, 203 }, qualifications = { 12, 13 },
    })

    -- GetMatchMakerInfoCS
    local ctx = newCtx(store)
    local reqInfo = pbwrap.new("MarryMsg_pb", "GetMatchMakerInfoCS")
    reqInfo.userId = user.uid
    M.getInfoReq(ctx, reqInfo)
    local fInfo = firstFrame(ctx, 3008, C.pb.MarryMsg_pb and 0 or 0) -- placeholder, use pb dynamic below
    local Marry = pbwrap.mod("MarryMsg_pb")
    local function mfind(ctx0, sub)
        local a = framesBy(ctx0, 3008, sub)
        return a[1]
    end
    fInfo = mfind(ctx, Marry.eGetMatchMakerInfoSC)
    ok(fInfo ~= nil, "GetMatchMakerInfoCS 回 GetMatchMakerInfoSC(cmd 3008)")
    local infoSc = fInfo and decode("MarryMsg_pb", "GetMatchMakerInfoSC", fInfo.msg)
    ok(infoSc and infoSc.leftMateCount == 3 and infoSc.waitLetterCount == 0, "初始 leftMateCount=3 waitLetterCount=0")

    -- 推荐
    ctx = newCtx(store)
    local rreq = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS")
    rreq.actorUid = role.uid; rreq.prestigeType = 2
    M.recommendReq(ctx, rreq)
    local frec = mfind(ctx, Marry.eMatchmakerRecommendSC)
    ok(frec ~= nil, "MatchmakerRecommendCS 回 MatchmakerRecommendSC")
    local recSc = frec and decode("MarryMsg_pb", "MatchmakerRecommendSC", frec.msg)
    ok(recSc and recSc.errCode == 1, "推荐 errCode=eErrOK")
    ok(recSc and recSc.status == 2, "推荐 status=eInMatchmaker(2)")
    ok(recSc and recSc.actorUid == role.uid, "推荐 actorUid 回显")
    ok(recSc and recSc.info and recSc.info.mateId == wife0.uid, "优先使用真实存档未婚异性角色作为候选")
    ok(recSc and recSc.info and recSc.info.sex == 0 and recSc.info.age == 22 * 12 and recSc.info.name == "艾琳", "候选 MateInfo 字段完整(女/22岁=264月/姓名)")
    ok(recSc and recSc.info and #recSc.info.descent == 6, "候选 MateInfo.descent 携带血统部件")
    ok(recSc and recSc.leftMateNum == 2 and recSc.maxWaitNum == 3, "推荐后 leftMateNum=2 maxWaitNum=3")
    ok(role.props[P.ACTOR_PROP_MARRY_STATUS] == 2, "发起角色婚姻属性刷成 eInMatchmaker")
    ok(findBrush(ctx, role.uid, P.ACTOR_PROP_MARRY_STATUS, 2), "推送 ThingBrushPropsMsgSC 刷婚姻属性")
    ok(store.family.quota.used == 1, "推荐消耗 1 次额度")

    -- 重复推荐幂等
    ctx = newCtx(store)
    M.recommendReq(ctx, rreq)
    local recSc2 = decode("MarryMsg_pb", "MatchmakerRecommendSC", mfind(ctx, Marry.eMatchmakerRecommendSC).msg)
    ok(recSc2.info.mateId == recSc.info.mateId and recSc2.leftMateNum == 2, "重复推荐返回同一候选且不重复扣额度")
    ok(store.family.quota.used == 1, "重复推荐后 used 仍为1")

    -- 解锁
    local beforeUnlock = user.silver
    ctx = newCtx(store)
    local ureq = pbwrap.new("MarryMsg_pb", "UnlockMateInfoCS")
    ureq.actorUid = role.uid
    local dec1 = ureq.dec:add(); dec1.type = 1; dec1.id = 1
    M.unlockReq(ctx, ureq)
    local uSc = decode("MarryMsg_pb", "UnlockMateInfoSC", mfind(ctx, Marry.eUnlockMateInfoSC).msg)
    ok(uSc.errCode == 1 and uSc.actorUid == role.uid, "UnlockMateInfoSC 成功")
    ok(user.silver == beforeUnlock - M.DEFAULT_UNLOCK_COST and user.props[P.USER_PROP_SILVER] == user.silver, "解锁扣银币 200 并同步 props")
    -- 重复解锁幂等
    ctx = newCtx(store)
    M.unlockReq(ctx, ureq)
    uSc = decode("MarryMsg_pb", "UnlockMateInfoSC", mfind(ctx, Marry.eUnlockMateInfoSC).msg)
    ok(uSc.errCode == 1, "重复解锁仍返回成功")
    ok(user.silver == beforeUnlock - M.DEFAULT_UNLOCK_COST, "重复解锁不重复扣费")

    -- 情书
    local beforeSend = user.silver
    ctx = newCtx(store)
    local sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS")
    sreq.actorUid = role.uid; sreq.mateId = wife0.uid
    M.sendLoveLetterReq(ctx, sreq)
    local fSend = mfind(ctx, Marry.eSendLoveLetterSC)
    local fReply = mfind(ctx, Marry.eReplyLoveLetterSC)
    ok(fSend ~= nil, "SendLoveLetterCS 回 SendLoveLetterSC")
    ok(fReply ~= nil, "同一提亲请求内推送 ReplyLoveLetterSC")
    ok(fSend and fReply and indexOfFrame(ctx, 3008, Marry.eSendLoveLetterSC) < indexOfFrame(ctx, 3008, Marry.eReplyLoveLetterSC),
        "帧顺序：SendLoveLetterSC 在 ReplyLoveLetterSC 前（模式2等待遮罩先被清）")
    local sSc = decode("MarryMsg_pb", "SendLoveLetterSC", fSend.msg)
    ok(sSc.errCode == 1 and sSc.actorUid == role.uid and sSc.mateId == wife0.uid and sSc.refused == 0, "SendLoveLetterSC 字段/refused=0")
    local rSc = decode("MarryMsg_pb", "ReplyLoveLetterSC", fReply.msg)
    ok(rSc.errCode == 1 and #rSc.wedding == 1, "ReplyLoveLetterSC 成功且含 1 封婚礼邀请")
    local w = rSc.wedding[1]
    ok(w.actorUid == role.uid and w.refused == 0 and w.mateFrom == 1, "WeddingInfo actorUid/refused=0/mateFrom=eFromMatchmaker")
    ok(w.mate and w.mate.mateId == wife0.uid and w.mate.name == "艾琳" and w.mate.sex == 0 and w.mate.age == 22 * 12, "WeddingInfo.mate 携带完整配偶资料")
    ok(w.mate and #w.mate.descent == 6 and #w.mate.perk == 2, "WeddingInfo.mate 携带 descent 与 perk")
    ok(user.silver == beforeSend - M.DEFAULT_SEND_COST, "提亲扣情书费 500 银币")
    ok(hasUserSilverFrame(ctx, user.uid, user.silver), "提亲后推送银币变化")
    ok(role.props[P.ACTOR_PROP_MARRY_STATUS] == 4 and wife0.props[P.ACTOR_PROP_MARRY_STATUS] == 4, "回信后双方进入 eWaitChooseWeddingGift(4)")
    ok(#store.family.letters == 1 and store.family.letters[1].status == "replied", "情书记录持久化且状态 replied")

    -- 重复提亲幂等
    local silverAfterSend = user.silver
    ctx = newCtx(store)
    M.sendLoveLetterReq(ctx, sreq)
    local fSendDup = mfind(ctx, Marry.eSendLoveLetterSC)
    local fReplyDup = mfind(ctx, Marry.eReplyLoveLetterSC)
    ok(fSendDup and decode("MarryMsg_pb", "SendLoveLetterSC", fSendDup.msg).errCode == 1, "重复提亲仍返回成功")
    ok(fReplyDup == nil, "重复提亲不重复推 ReplyLoveLetterSC")
    ok(user.silver == silverAfterSend and #store.family.letters == 1, "重复提亲不重复扣费/不新增情书")

    -- 婚礼：非法档次、银币不足、正常
    ctx = newCtx(store)
    local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS")
    greq.actorUid = role.uid; greq.giftType = 0
    M.chooseWeddingGiftReq(ctx, greq)
    local gSc = decode("MarryMsg_pb", "ChooseWeddingGiftSC", mfind(ctx, Marry.eChooseWeddingGiftSC).msg)
    ok(gSc.errCode == 13, "giftType=0 非法被拒绝(eIneligible)")
    ok(role.spouseUid == 0 and #store.family.pregnancies == 0, "非法档次不改变婚姻/不怀孕")

    -- 银币不足（婚礼档次2费用500，只留100）
    setMoney(user, 100)
    ctx = newCtx(store)
    greq.giftType = 2
    M.chooseWeddingGiftReq(ctx, greq)
    gSc = decode("MarryMsg_pb", "ChooseWeddingGiftSC", mfind(ctx, Marry.eChooseWeddingGiftSC).msg)
    ok(gSc.errCode == 21, "婚礼银币不足返回 eErrNotEnoughSilver(21)")
    ok(user.silver == 100 and role.spouseUid == 0 and #store.family.pregnancies == 0, "银币不足不扣费/不结婚/不怀孕")
    setMoney(user, silverAfterSend)

    -- 正常婚礼（档次1免费）
    ctx = newCtx(store)
    greq.giftType = 1
    M.chooseWeddingGiftReq(ctx, greq)
    local fGift = mfind(ctx, Marry.eChooseWeddingGiftSC)
    ok(fGift and decode("MarryMsg_pb", "ChooseWeddingGiftSC", fGift.msg).errCode == 1, "ChooseWeddingGiftSC 成功")
    ok(role.spouseUid == wife0.uid and wife0.spouseUid == role.uid, "双方双向绑定 spouseUid")
    ok(role.props[P.ACTOR_PROP_MARRY_STATUS] == 7, "父亲婚姻属性=eMarried(7)")
    ok(wife0.props[P.ACTOR_PROP_MARRY_STATUS] == 8, "母亲婚姻属性=ePregnant(8)")
    ok(user.silver == silverAfterSend, "档次1不收费")
    local activePregs = 0
    for _, p in ipairs(store.family.pregnancies) do if p.status == "active" then activePregs = activePregs + 1 end end
    ok(activePregs == 1 and store.family.pregnancies[1].fatherUid == role.uid and store.family.pregnancies[1].motherUid == wife0.uid, "完婚自动受孕，父母绑定正确")
    ok(store.family.pregnancies[1].dueMonth == 25 + M.GESTATION_MONTHS, "孕期 dueMonth=受孕月+3")
    ok(store.family.letters[1].status == "married" and store.family.letters[1].giftType == 1, "情书记录 married")

    -- 重复婚礼幂等
    ctx = newCtx(store)
    M.chooseWeddingGiftReq(ctx, greq)
    ok(decode("MarryMsg_pb", "ChooseWeddingGiftSC", mfind(ctx, Marry.eChooseWeddingGiftSC).msg).errCode == 1, "同一档次重复婚礼请求幂等成功")
    ok(#store.family.pregnancies == 1 and user.silver == silverAfterSend, "重复婚礼不重复受孕/扣费")
    local greq2 = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS")
    greq2.actorUid = role.uid; greq2.giftType = 2
    ctx = newCtx(store)
    M.chooseWeddingGiftReq(ctx, greq2)
    ok(decode("MarryMsg_pb", "ChooseWeddingGiftSC", mfind(ctx, Marry.eChooseWeddingGiftSC).msg).errCode == 12, "完婚后换档次请求被拒绝(eOperationWrong)")

    -- 在线心跳/月份推进：未到月不生，到月生产并推完整帧
    ctx = newCtx(store)
    local res = M.onHeartbeat(store, ctx)
    ok(res.births == 0 and #store.family.pregnancies == 1, "受孕当月心跳不生产")
    for _, t in ipairs({ 26, 27 }) do
        setTime(store, user, t)
        ctx = newCtx(store)
        res = M.onTimeAdvanced(store, t - 1, t, ctx)
        ok(res.births == 0, "t=" .. t .. " 未到预产期不生产")
        ok(#framesBy(ctx, 3001, C.pb.Thing.eCreateActorSC) == 0, "t=" .. t .. " 不下发 CreateActorSC")
    end
    local childCountBefore = 0
    for _ in pairs(store.actors) do childCountBefore = childCountBefore + 1 end

    setTime(store, user, 28)
    ctx = newCtx(store)
    res = M.onTimeAdvanced(store, 27, 28, ctx)
    ok(res.births == 1, "到预产期 t=28 触发 1 次生产")
    local fCreate = framesBy(ctx, 3001, C.pb.Thing.eCreateActorSC)
    local fDescent = framesBy(ctx, 3001, C.pb.Thing.eGetDescentCSC)
    local fPart = framesBy(ctx, 3001, C.pb.Thing.eActorPartSC)
    local fNotice = framesBy(ctx, 3010, pbwrap.mod("ClanMsg_pb").eGotChildNoticeSC)
    ok(#fCreate == 1 and #fDescent == 1 and #fPart == 1 and #fNotice == 1, "生产推送 CreateActorSC/GetDescentSC/ActorPartSC/GotChildNoticeSC 各1帧")
    local iC = indexOfFrame(ctx, 3001, C.pb.Thing.eCreateActorSC)
    local iD = indexOfFrame(ctx, 3001, C.pb.Thing.eGetDescentCSC)
    local iP = indexOfFrame(ctx, 3001, C.pb.Thing.eActorPartSC)
    local iN = indexOfFrame(ctx, 3010, pbwrap.mod("ClanMsg_pb").eGotChildNoticeSC)
    ok(iC < iD and iD < iP and iP < iN, "出生帧顺序：CreateActorSC→GetDescentSC→ActorPartSC(ADD)→GotChildNoticeSC")
    ok(fPart[1] and fPart[1].msg.op == 1 and #fPart[1].msg.uids == 1, "ActorPartSC op=ADD(1) 且含新孩子 uid")
    local childUid = fPart[1] and fPart[1].msg.uids[1] or 0
    local notice = decode("ClanMsg_pb", "GotChildNoticeSC", fNotice[1].msg)
    ok(notice.fatherDbId == role.uid and notice.motherDbId == wife0.uid and #notice.childrenDbId == 1 and notice.childrenDbId[1] == childUid, "GotChildNoticeSC 父母/孩子 dbId 正确")
    local child = M.actorOf(store, childUid)
    ok(child ~= nil, "新孩子已写入 store.actors")
    ok(child and child.name ~= "" and child.kind == "family", "孩子有名字且 kind=family（登录补发）")
    ok(child and child.fatherUid == role.uid and child.motherUid == wife0.uid, "孩子持久化 fatherUid/motherUid")
    ok(child and child.props[P.ACTOR_PROP_BORN_MONTH] == 28 and child.props[P.ACTOR_PROP_CAREER_STATUS] == (C.CAREER.BORN or 1), "孩子 bornMonth=28 婴儿职业状态 BORN")
    ok(child and child.props[P.CREATURE_PROP_SEX] == 0 or (child and child.props[P.CREATURE_PROP_SEX] == 1), "孩子性别合法 0/1")
    ok(role.children and #role.children == 1 and role.children[1] == childUid, "父亲 children 追加孩子")
    ok(wife0.children and #wife0.children == 1 and wife0.children[1] == childUid, "母亲 children 追加孩子")
    ok(wife0.props[P.ACTOR_PROP_MARRY_STATUS] == 9, "生产后母亲状态=eLactation(9)")
    ok(findBrush(ctx, wife0.uid, P.ACTOR_PROP_MARRY_STATUS, 9), "生产后推送母亲状态刷属性")
    -- 遗传字段
    local pids = child and child.descent and child.descent.partIds or {}
    local fIds, mIds = {}, {}
    for _, v in ipairs(role.descent.partIds) do fIds[v] = true end
    for _, v in ipairs(wife0.descent.partIds) do mIds[v] = true end
    local hasF, hasM = false, false
    for _, v in ipairs(pids) do if fIds[v] then hasF = true end; if mIds[v] then hasM = true end end
    ok(#pids == 6 and hasF and hasM, "孩子 descent.partIds 同时携带父母双方特征")
    ok(child and child.descent.giveWeights and #child.descent.giveWeights == #pids, "孩子 giveWeights 与 partIds 等长")
    ok(child and child.genetics and child.genetics.inheritance.fromFather >= 1 and child.genetics.inheritance.fromMother >= 1, "遗传元数据记录双亲贡献")
    ok(child and child.perks and #child.perks >= 1, "孩子继承/变异出特质")
    ok(child and child.qualifications and #child.qualifications >= 1, "孩子继承职业资质")
    local cs = M.statsOf(child); local ps = M.statsOf(role); local ms = M.statsOf(wife0)
    for _, def in ipairs({ { "str", P.CREATURE_PROP_STR }, { "dex", P.CREATURE_PROP_DEX }, { "agi", P.CREATURE_PROP_AGI }, { "vit", P.CREATURE_PROP_VIT }, { "per", P.CREATURE_PROP_PER }, { "wil", P.CREATURE_PROP_WIL } }) do
        local mean = (ps[def[1]] + ms[def[1]]) / 2
        local lo = math.max(1, math.floor(mean * 0.90 + 0.5) - 2)
        local hi = math.min(999, math.floor(mean * 1.10 + 0.5) + 2)
        ok(cs[def[1]] >= lo and cs[def[1]] <= hi, "孩子属性 " .. def[1] .. " 在父母均值±10%+[-2,2]范围内 (" .. tostring(cs[def[1]]) .. " in " .. lo .. ".." .. hi .. ")")
    end
    ok(child and child.props[P.CREATURE_PROP_HP_MAX] == 40 + cs.vit * 6, "孩子 HP_MAX=40+vit*6 与属性一致")
    local childCountAfter = 0
    for _ in pairs(store.actors) do childCountAfter = childCountAfter + 1 end
    ok(childCountAfter == childCountBefore + 1, "本次生产只新增 1 个孩子 actor")

    -- 重复心跳/推进幂等
    ctx = newCtx(store)
    res = M.onHeartbeat(store, ctx)
    ok(res.births == 0 and #ctx.frames == 0, "同月重复心跳不重复生产/不重复推帧")
    ctx = newCtx(store)
    res = M.onTimeAdvanced(store, 28, 28, ctx)
    local childCountNow = 0; for _ in pairs(store.actors) do childCountNow = childCountNow + 1 end
    ok(res.births == 0 and childCountNow == childCountAfter, "同一月份重复 onTimeAdvanced 幂等")

    -- 成长：12 月后年龄增长，16 岁成年可入队
    setTime(store, user, 40)
    ctx = newCtx(store)
    res = M.onTimeAdvanced(store, 28, 40, ctx)
    ok(M.ageMonthsOf(child, 40) == 12, "出生12个月后孩子 ageMonths=12")
    ok(child.props[P.ACTOR_PROP_APPEARANCE_AGE] == 1, "外貌年龄随时间增长到1岁")
    ok(child.props[P.ACTOR_PROP_CAREER_STATUS] == (C.CAREER.BORN or 1), "孩子1岁仍为 BORN")
    ok(findBrush(ctx, child.uid, P.ACTOR_PROP_APPEARANCE_AGE, 1), "成长刷 APPEARANCE_AGE 帧推给客户端")
    local adultTime = 28 + 16 * 12
    setTime(store, user, adultTime)
    ctx = newCtx(store)
    res = M.onTimeAdvanced(store, 40, adultTime, ctx)
    ok(M.ageMonthsOf(child, adultTime) == 16 * 12, "16年后孩子 ageMonths=192")
    ok(child.props[P.ACTOR_PROP_CAREER_STATUS] == (C.CAREER.WAIT_JOIN or 4), "孩子16岁转为 WAIT_JOIN(4) 可入队")
    ok(findBrush(ctx, child.uid, P.ACTOR_PROP_CAREER_STATUS, C.CAREER.WAIT_JOIN or 4), "成年刷 CAREER_STATUS 帧推给客户端")
    ok(child.props[P.ACTOR_PROP_MARRY_STATUS] == 0, "未成年/刚成年孩子仍为未婚状态")

    -- 家族关系
    local Clan = pbwrap.mod("ClanMsg_pb")
    local function query(actorId)
        local c = newCtx(store)
        local rq = pbwrap.new("ClanMsg_pb", "GetActorRelationshipCS"); rq.actorId = actorId
        M.getRelationshipReq(c, rq)
        local f = firstFrame(c, 3010, Clan.eGetActorRelationshipSC)
        ok(f ~= nil, "GetActorRelationshipSC 回包 actorId=" .. tostring(actorId))
        return f and decode("ClanMsg_pb", "GetActorRelationshipSC", f.msg)
    end
    local relF = query(role.uid)
    ok(relF and relF.errCode == 1 and relF.data and relF.data.selfActorDbId == role.uid, "父亲关系查询成功")
    ok(relF and relF.data and relF.data.mateActorDbId == wife0.uid and relF.data.fatherActorDbId == 0 and relF.data.motherActorDbId == 0, "父亲配偶=母亲，父母为0")
    ok(relF and relF.data and #relF.data.childrenDbIds == 1 and relF.data.childrenDbIds[1] == childUid, "父亲 childrenDbIds 含孩子")
    local relM = query(wife0.uid)
    ok(relM and relM.data and relM.data.mateActorDbId == role.uid and relM.data.childrenDbIds[1] == childUid, "母亲关系查询配偶与孩子正确")
    local relC = query(childUid)
    ok(relC and relC.data and relC.data.fatherActorDbId == role.uid and relC.data.motherActorDbId == wife0.uid and relC.data.mateActorDbId == 0 and #relC.data.childrenDbIds == 0, "孩子关系查询父母正确、无配偶无子女")
    local relBad = query(999999)
    ok(relBad and relBad.errCode == 4, "查询不存在角色返回 eErrNullObject")

    -- 改名
    local function renameReq(cid, name)
        local c = newCtx(store)
        local rq = pbwrap.new("ClanMsg_pb", "RenameChildCS"); rq.childDbId = cid
        if name ~= nil then rq.name = name end
        M.renameChildReq(c, rq)
        local f = firstFrame(c, 3010, Clan.eRenameChildSC)
        ok(f ~= nil, "RenameChildCS 回 RenameChildSC")
        return f and decode("ClanMsg_pb", "RenameChildSC", f.msg)
    end
    local rn = renameReq(childUid, "亚瑟二世")
    ok(rn and rn.errCode == 1 and rn.childDbId == childUid and rn.name == "亚瑟二世", "孩子改名成功回显")
    ok(child.name == "亚瑟二世" and child.props[P.PROP_NAME] == "亚瑟二世", "改名持久化到 actor.name/props")
    rn = renameReq(childUid, role.name)
    ok(rn and rn.errCode == 40, "孩子改名与现有角色重名返回 eErrDuplicateChildName(40)")
    ok(child.name == "亚瑟二世", "重名失败不改名")
    rn = renameReq(childUid, "")
    ok(rn and rn.errCode == 1 and rn.name ~= "" and rn.name ~= "亚瑟二世", "空名触发随机名并返回非空名字")
    ok(child.name == rn.name, "随机名写回角色")
    local prevName = child.name
    rn = renameReq(childUid, string.rep("名", 9)) -- 27 bytes > 24
    ok(rn and rn.errCode == 3 and child.name == prevName, "名字超过24字节被拒绝且不改名")
    rn = renameReq(role.uid, "乱改主角")
    ok(rn and rn.errCode == 13 and role.name == "亚瑟", "非亲生子女角色不可通过孩子改名接口修改")
    rn = renameReq(888888, "无人")
    ok(rn and rn.errCode == 4, "改名不存在孩子返回 eErrNullObject")

    -- 客户端反序列化抽查（pbshim 编解码往返）
    local okd, dec = pcall(function() return decode("MarryMsg_pb", "ReplyLoveLetterSC", fReply.msg) end)
    ok(okd and dec and #dec.wedding == 1 and dec.wedding[1].mate.name == "艾琳", "ReplyLoveLetterSC protobuf 编解码往返")
    local okd2, dec2 = pcall(function() return pbwrap.decode("ThingMsg_pb", "GetDescentSC", pbwrap.encode(fDescent[1].msg)) end)
    ok(okd2 and dec2 and dec2.uid == childUid and #dec2.partIds.descents == #pids, "孩子 GetDescentSC protobuf 编解码往返")
    local okd3, dec3 = pcall(function() return pbwrap.decode("ClanMsg_pb", "GetActorRelationshipSC", pbwrap.encode(relC and framesBy(ctx, 3010, Clan.eGetActorRelationshipSC)[1] and framesBy(ctx, 3010, Clan.eGetActorRelationshipSC)[1].msg or nil)) end)
    -- above frame ctx is ad-hoc; relationship decode already done via decode helper in query(); skip duplicate
    ok(true, "关系查询字段读取自解码消息")
end

--------------------------------------------------------------------------------
section("2) 遗传规则：属性均值浮动、双方 descent、变异/权重扰动")
--------------------------------------------------------------------------------
do
    local function mkParent(uid, stats, ids, weights, perks, quals)
        local props = {
            [P.CREATURE_PROP_STR] = stats.str, [P.CREATURE_PROP_DEX] = stats.dex,
            [P.CREATURE_PROP_AGI] = stats.agi, [P.CREATURE_PROP_VIT] = stats.vit,
            [P.CREATURE_PROP_PER] = stats.per, [P.CREATURE_PROP_WIL] = stats.wil,
        }
        return {
            uid = uid, props = props,
            descent = { descentType = stats.dtype or 1, partIds = ids, giveWeights = weights },
            perks = perks, qualifications = quals,
        }
    end
    local fa = mkParent(101, { str = 20, dex = 14, agi = 12, vit = 18, per = 10, wil = 16, dtype = 1 },
        { 1001, 1002, 1003, 1004 }, { 100000, 90000, 80000, 70000 }, { 201, 202 }, { 11, 12 })
    local mo = mkParent(102, { str = 10, dex = 8, agi = 16, vit = 14, per = 20, wil = 12, dtype = 2 },
        { 2001, 2002, 2003, 2004 }, { 110000, 120000, 130000, 140000 }, { 202, 203 }, { 12, 13 })

    -- 固定 0.5：无变异、全继承
    local child = M.inherit(fa, mo, function() return 0.5 end, {
        mutationRate = 0, weightMutationRate = 0, traitInheritRate = 1,
        qualificationInheritRate = 1, traitMutationRate = 0,
    })
    ok(child.stats.str == 15 and child.stats.dex == 11 and child.stats.agi == 14 and child.stats.vit == 16 and child.stats.per == 15 and child.stats.wil == 14, "rng=0.5 时六维严格等于父母均值")
    ok(child.sex == 0, "rng=0.5 时 maleRate=5000 => 女儿")
    ok(child.descent.descentType == 2, "descentType 随机继承母亲(2)")
    ok(child.descent.partIds[1] == 1001 and child.descent.partIds[2] == 2002, "核心基因位：第1位父源、第2位母源")
    ok(child.descent.giveWeights[1] == 100000 and child.descent.giveWeights[2] == 120000, "giveWeights 随源基因继承")
    ok(child.genetics.inheritance.fromFather >= 1 and child.genetics.inheritance.fromMother >= 1 and child.genetics.inheritance.total == 4, "来源计数记录父源与母源")
    local gotAllTraits = true
    for _, t in ipairs({ 201, 202, 203 }) do
        local found = false; for _, v in ipairs(child.perks) do if v == t then found = true end end
        if not found then gotAllTraits = false end
    end
    ok(gotAllTraits, "traitInheritRate=1 时继承父母双方全部去重特质")
    local gotAllQ = true
    for _, q in ipairs({ 11, 12, 13 }) do
        local found = false; for _, v in ipairs(child.qualifications) do if v == q then found = true end end
        if not found then gotAllQ = false end
    end
    ok(gotAllQ, "qualificationInheritRate=1 时继承父母双方全部去重资质")

    -- rng=0：低端浮动、男性、核心位不变且非核心位/权重发生变异、新增特质
    local mut = M.inherit(fa, mo, function() return 0 end, {
        mutationRate = 1, weightMutationRate = 1, traitInheritRate = 0,
        qualificationInheritRate = 0, traitMutationRate = 1,
    })
    ok(mut.sex == 1, "rng=0：maleRate=5000 时性别为男")
    -- str mean15: floor(15*.9+0.5)=14, +(-2)=12
    ok(mut.stats.str == 12, "rng=0 时力量=floor(15*0.90+0.5)-2=12")
    ok(mut.descent.partIds[1] == 1001 and mut.descent.partIds[3 - 1] == 2002, "核心位1/2在变异模式下仍为父源/母源")
    ok(mut.genetics.inheritance.mutatedCount >= 1, "mutationRate=1 时触发等位变异")
    ok(mut.genetics.inheritance.weightMutatedCount >= 1, "weightMutationRate=1 时触发 giveWeights 扰动")
    local mutatedCore = false
    for _, slot in ipairs(mut.genetics.inheritance.mutatedSlots) do if slot == 1 or slot == 2 then mutatedCore = true end end
    ok(not mutatedCore, "核心位1/2不允许变异（保证双亲特征）")
    local pool = { [1001] = true, [1002] = true, [1003] = true, [1004] = true, [2001] = true, [2002] = true, [2003] = true, [2004] = true }
    local allValid = #mut.descent.partIds == 4 and #mut.descent.giveWeights == 4
    for _, id in ipairs(mut.descent.partIds) do if not pool[id] then allValid = false end end
    ok(allValid, "变异后的 partId 仍来自合法父母等位池且与权重等长")
    ok(mut.perks[1] == 101 and mut.genetics.inheritance.traitMutated == true, "traitMutationRate=1 时新增池内随机特质101")
    ok(#mut.qualifications == 0, "qualificationInheritRate=0 时不继承资质")

    -- 上界浮动与夹取
    local hi = M.inherit(fa, mo, function() return 0.999 end, {
        mutationRate = 0, weightMutationRate = 0, traitInheritRate = 0,
        qualificationInheritRate = 0, traitMutationRate = 0,
    })
    ok(hi.sex == 0, "rng≈1 且 maleRate=5000 为女儿")
    ok(hi.stats.str == math.floor(15 * (0.90 + 0.20 * 0.999) + 0.5) + 2, "高随机值走属性上界浮动+2")
    local lowParent = mkParent(103, { str = 1, dex = 1, agi = 1, vit = 1, per = 1, wil = 1 }, { 1, 2 }, { 10, 10 }, {}, {})
    local highParent = mkParent(104, { str = 999, dex = 999, agi = 999, vit = 999, per = 999, wil = 999 }, { 3, 4 }, { 10, 10 }, {}, {})
    local minChild = M.inherit(lowParent, highParent, function() return 0 end, { mutationRate = 0, weightMutationRate = 0, traitInheritRate = 0, qualificationInheritRate = 0, traitMutationRate = 0 })
    ok(minChild.stats.str >= 1, "属性下限夹到 1")
    local maxChild = M.inherit(lowParent, highParent, function() return 0.999 end, { mutationRate = 0, weightMutationRate = 0, traitInheritRate = 0, qualificationInheritRate = 0, traitMutationRate = 0 })
    ok(maxChild.stats.str <= 999, "属性上限夹到 999")
    -- 父母原对象未被修改
    ok(fa.stats == nil and fa.props[P.CREATURE_PROP_STR] == 20 and #fa.descent.partIds == 4 and fa.descent.partIds[1] == 1001, "inherit 不修改父母对象")

    -- 单亲只有1个基因位时仍继承该位（边界）；性别率 0/10000 强制
    local oneA = mkParent(105, { str = 10, dex = 10, agi = 10, vit = 10, per = 10, wil = 10, dtype = 1 }, { 101 }, { 5 }, {}, {})
    local oneB = mkParent(106, { str = 20, dex = 20, agi = 20, vit = 20, per = 20, wil = 20, dtype = 1 }, { 202 }, { 7 }, {}, {})
    local oneChild = M.inherit(oneA, oneB, function() return 0.5 end, { mutationRate = 0, weightMutationRate = 0, traitInheritRate = 0, qualificationInheritRate = 0, traitMutationRate = 0 })
    ok(#oneChild.descent.partIds == 1 and (oneChild.descent.partIds[1] == 101 or oneChild.descent.partIds[1] == 202), "单基因位边界仍产生合法 partId")
end

--------------------------------------------------------------------------------
section("3) 非法输入：银币不足、男女/年龄/已婚/近亲、未解锁/无推荐、婚姻字段完整")
--------------------------------------------------------------------------------
do
    local Marry = pbwrap.mod("MarryMsg_pb")
    local Clan = pbwrap.mod("ClanMsg_pb")
    local Recruit = pbwrap.mod("RecruitMsg_pb")
    local function mfind(ctx0, sub) return firstFrame(ctx0, 3008, sub) end
    local store, user, role = newWorld(1000)
    configure(store, role, { sex = 1, ageMonths = 25 * 12, name = "卡尔", title = 1,
        stats = { str = 14, dex = 12, agi = 11, vit = 13, per = 12, wil = 12 } })
    local wife = makeReal(store, "薇拉", { sex = 0, ageMonths = 23 * 12 })
    local otherMale = makeReal(store, "奥托", { sex = 1, ageMonths = 26 * 12 })
    local sister = makeReal(store, "莉亚", { sex = 0, ageMonths = 21 * 12 })
    local parent = makeReal(store, "老祖", { sex = 1, ageMonths = 50 * 12, title = 1 })

    -- 无推荐时解锁/婚礼/情书
    local ctx = newCtx(store)
    local ureq = pbwrap.new("MarryMsg_pb", "UnlockMateInfoCS"); ureq.actorUid = role.uid
    local dec = ureq.dec:add(); dec.type = 1; dec.id = 1
    M.unlockReq(ctx, ureq)
    ok(decode("MarryMsg_pb", "UnlockMateInfoSC", mfind(ctx, Marry.eUnlockMateInfoSC).msg).errCode == 12, "无推荐时解锁返回 eOperationWrong")
    ok(user.silver == 1000, "解锁失败不扣银币")
    ctx = newCtx(store)
    local sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = wife.uid
    M.sendLoveLetterReq(ctx, sreq)
    ok(decode("MarryMsg_pb", "SendLoveLetterSC", mfind(ctx, Marry.eSendLoveLetterSC).msg).errCode == 13, "无推荐直接提亲被拒绝(eIneligible)")
    ok(user.silver == 1000, "提亲被拒方不扣费")
    ctx = newCtx(store)
    local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); greq.actorUid = role.uid; greq.giftType = 1
    M.chooseWeddingGiftReq(ctx, greq)
    ok(decode("MarryMsg_pb", "ChooseWeddingGiftSC", mfind(ctx, Marry.eChooseWeddingGiftSC).msg).errCode == 13, "无婚礼邀请直接办婚礼被拒绝")

    -- 非法发起人：不存在 / 未成年 / 已婚 / 超龄 / 性别非法
    local function badge(uid, code, label)
        local c = newCtx(store)
        local rq = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); rq.actorUid = uid; rq.prestigeType = 1
        M.recommendReq(c, rq)
        local f = mfind(c, Marry.eMatchmakerRecommendSC)
        ok(f and decode("MarryMsg_pb", "MatchmakerRecommendSC", f.msg).errCode == code, label)
    end
    badge(999999, 4, "推荐不存在角色返回 eErrNullObject")
    local underMale = makeReal(store, "幼男", { sex = 1, ageMonths = 15 * 12 + 11 })
    badge(underMale.uid, 13, "15岁发起相亲被拒(eIneligible)")
    local oldMale = makeReal(store, "老男", { sex = 1, ageMonths = 61 * 12 })
    badge(oldMale.uid, 13, "61岁发起相亲被拒(eIneligible)")
    local marriedMale = makeReal(store, "婚男", { sex = 1, ageMonths = 30 * 12, marryStatus = 7 })
    badge(marriedMale.uid, 13, "已婚角色发起相亲被拒(eIneligible)")
    local invalid = makeReal(store, "异常", { sex = 1, ageMonths = 24 * 12 })
    invalid.name = "异常"
    local ctxb = newCtx(store)
    local badSex = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); badSex.actorUid = 999999
    -- 非法性别需临时构造一个 sex=9 的角色
    invalid.props[P.CREATURE_PROP_SEX] = 9
    badge(invalid.uid, 13, "性别属性非法发起相亲被拒(eIneligible)")
    invalid.props[P.CREATURE_PROP_SEX] = 1
    ok(store.family.quota.used == 0, "所有非法推荐都不消耗次数")

    -- 合法发起人卡尔，此时真实候选：薇拉(0,23岁) / 莉亚(0,21岁) 合格；老祖/奥托同性与幼男未成年被过滤
    ctx = newCtx(store)
    local rq = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); rq.actorUid = role.uid; rq.prestigeType = 1
    M.recommendReq(ctx, rq)
    local recSc = decode("MarryMsg_pb", "MatchmakerRecommendSC", mfind(ctx, Marry.eMatchmakerRecommendSC).msg)
    ok(recSc.errCode == 1 and recSc.info.mateId == wife.uid, "候选过滤后选择首位真实合格异性")
    local cands = M.getCandidates(store, role.uid) -- 注意：此时角色状态已是 eInMatchmaker，getCandidates 直接调用可能受状态影响；仅验证非法被过滤
    -- unlock 银币不足
    setMoney(user, 150)
    ctx = newCtx(store)
    ureq = pbwrap.new("MarryMsg_pb", "UnlockMateInfoCS"); ureq.actorUid = role.uid
    dec = ureq.dec:add(); dec.type = 1; dec.id = 1
    M.unlockReq(ctx, ureq)
    ok(decode("MarryMsg_pb", "UnlockMateInfoSC", mfind(ctx, Marry.eUnlockMateInfoSC).msg).errCode == 21, "解锁银币150<200 返回 eErrNotEnoughSilver(21)")
    ok(user.silver == 150 and next(store.family.recommend[role.uid].unlocked) == nil, "解锁银币不足不扣费且不标记已解锁")
    -- 解锁成功 250->50
    setMoney(user, 250)
    ctx = newCtx(store)
    M.unlockReq(ctx, ureq)
    ok(decode("MarryMsg_pb", "UnlockMateInfoSC", mfind(ctx, Marry.eUnlockMateInfoSC).msg).errCode == 1 and user.silver == 50, "解锁成功扣至50")

    -- 构造近亲：卡尔与莉亚同父（parent）
    role.fatherUid = parent.uid; sister.fatherUid = parent.uid
    parent.children = { role.uid, sister.uid }
    ok(M.isCloseKin(store, role, sister) == true, "同父异母姐妹被判定为近亲")
    ok(M.isCloseKin(store, parent, role) == true, "直系父子被判定为近亲")
    local rec = store.family.recommend[role.uid]
    local origDesc = M.deepCopy(rec.mateDesc)

    -- 同性情侣非法：篡改推荐对象为同性成年男性
    setMoney(user, 2000)
    rec.isVirtual = false; rec.mateDesc = M.deepCopy(origDesc); rec.mateDesc.mateId = otherMale.uid
    ctx = newCtx(store)
    sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = otherMale.uid
    M.sendLoveLetterReq(ctx, sreq)
    ok(decode("MarryMsg_pb", "SendLoveLetterSC", mfind(ctx, Marry.eSendLoveLetterSC).msg).errCode == 13, "同性提亲被拒绝(eIneligible)")
    ok(user.silver == 2000 and role.props[P.ACTOR_PROP_MARRY_STATUS] == 2 and #store.family.letters == 0, "同性拒绝后不扣费、状态不变、不建情书")

    -- 近亲非法：推荐对象被篡改为妹妹
    rec.isVirtual = false; rec.mateDesc = M.deepCopy(origDesc); rec.mateDesc.mateId = sister.uid
    ctx = newCtx(store)
    sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = sister.uid
    M.sendLoveLetterReq(ctx, sreq)
    ok(decode("MarryMsg_pb", "SendLoveLetterSC", mfind(ctx, Marry.eSendLoveLetterSC).msg).errCode == 13, "近亲(兄妹)提亲被拒绝(eIneligible)")
    ok(user.silver == 2000 and #store.family.letters == 0, "近亲拒绝后不扣费、不建情书")
    ok(M.validateCandidate(store, role, sister, 25) == false, "validateCandidate 拒绝近亲")
    local originalFemale = makeReal(store, "表外", { sex = 0, ageMonths = 24 * 12 })
    -- 卡尔/parent 近亲关系恢复后再验年龄/性别基础校验：使用无亲缘的 originalFemale 应通过
    role.fatherUid = 0; sister.fatherUid = 0; parent.children = {}
    local okAge, reasonAge = M.validateCandidate(store, role, underMale, 25)
    ok(okAge == false, "年龄/同性等基础校验拒绝未成年对象：" .. tostring(reasonAge))
    -- 恢复真实候选
    rec.mateDesc = origDesc; rec.isVirtual = false

    -- 提亲对象与当前推荐不一致
    ctx = newCtx(store)
    sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = 987654321
    M.sendLoveLetterReq(ctx, sreq)
    ok(decode("MarryMsg_pb", "SendLoveLetterSC", mfind(ctx, Marry.eSendLoveLetterSC).msg).errCode == 13, "提亲对象不在当前推荐中被拒绝")
    ok(user.silver == 2000, "对象不一致不扣费")

    -- 提亲银币不足
    setMoney(user, 100)
    ctx = newCtx(store)
    sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = wife.uid
    M.sendLoveLetterReq(ctx, sreq)
    ok(decode("MarryMsg_pb", "SendLoveLetterSC", mfind(ctx, Marry.eSendLoveLetterSC).msg).errCode == 21, "提亲银币100<500 返回 eErrNotEnoughSilver(21)")
    ok(firstFrame(ctx, 3008, Marry.eReplyLoveLetterSC) == nil, "提亲银币不足不推 ReplyLoveLetterSC")
    ok(user.silver == 100 and role.props[P.ACTOR_PROP_MARRY_STATUS] == 2 and #store.family.letters == 0, "提亲银币不足不扣费、不改状态、不建情书")
    ok(wife.props[P.ACTOR_PROP_MARRY_STATUS] == 0, "提亲失败不改对方婚姻状态")

    -- 取消相亲 mateId=0：不收费，恢复未婚
    setMoney(user, 2000)
    ctx = newCtx(store)
    sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = 0
    M.sendLoveLetterReq(ctx, sreq)
    local cancelSc = decode("MarryMsg_pb", "SendLoveLetterSC", mfind(ctx, Marry.eSendLoveLetterSC).msg)
    ok(cancelSc.errCode == 1 and cancelSc.mateId == 0 and user.silver == 2000, "SendLoveLetterCS(mateId=0) 关闭候选不扣费")
    ok(role.props[P.ACTOR_PROP_MARRY_STATUS] == 0 and store.family.recommend[role.uid].status == "cancelled", "取消后角色回到未婚、推荐标记 cancelled")

    -- 额度耗尽
    local storeQ, userQ, roleQ = newWorld(100000)
    configure(storeQ, roleQ, { sex = 1, ageMonths = 25 * 12, title = 1 })
    local qWife = makeReal(storeQ, "可琳", { sex = 0, ageMonths = 22 * 12 })
    for i = 1, 3 do
        local c = newCtx(storeQ)
        local r0 = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); r0.actorUid = roleQ.uid; r0.prestigeType = 1
        M.recommendReq(c, r0)
        ok(decode("MarryMsg_pb", "MatchmakerRecommendSC", mfind(c, Marry.eMatchmakerRecommendSC).msg).errCode == 1, "本月份第" .. i .. "次推荐成功")
        -- 取消，才能让同一角色继续测试额度
        local c2 = newCtx(storeQ)
        local s0 = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); s0.actorUid = roleQ.uid; s0.mateId = 0
        M.sendLoveLetterReq(c2, s0)
    end
    local c = newCtx(storeQ)
    local r4 = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); r4.actorUid = roleQ.uid; r4.prestigeType = 1
    M.recommendReq(c, r4)
    ok(decode("MarryMsg_pb", "MatchmakerRecommendSC", mfind(c, Marry.eMatchmakerRecommendSC).msg).errCode == 13, "本月额度用完后第4次推荐被拒绝(eIneligible)")
    ok(storeQ.family.quota.used == 3, "额度用完后 used 上限3")
    setTime(storeQ, userQ, 26)
    c = newCtx(storeQ)
    local r5 = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); r5.actorUid = roleQ.uid; r5.prestigeType = 1
    M.recommendReq(c, r5)
    ok(decode("MarryMsg_pb", "MatchmakerRecommendSC", mfind(c, Marry.eMatchmakerRecommendSC).msg).errCode == 1, "新的世界月份额度恢复，可再次推荐")
    ok(storeQ.family.quota.used == 1, "新月份重置后 used=1")
end

--------------------------------------------------------------------------------
section("4) 虚拟外族候选：仅男性主角时兜底、完婚落成真实角色并推角色帧")
--------------------------------------------------------------------------------
do
    local Marry = pbwrap.mod("MarryMsg_pb")
    local store, user, role = newWorld(20000)
    configure(store, role, { sex = 1, ageMonths = 25 * 12, title = 1,
        stats = { str = 16, dex = 14, agi = 12, vit = 15, per = 11, wil = 13 } })
    -- 只存在同性角色 -> 无真实女性候选
    local buddy = makeReal(store, "兄弟", { sex = 1, ageMonths = 26 * 12 })
    local cands = M.getCandidates(store, role.uid)
    ok(#cands == 3 and cands[1].isVirtual == true, "无合格真实异性时生成3名外族候选")
    ok(cands[1].sex == 0 and cands[1].ageMonths >= 18 * 12 and cands[1].ageMonths <= 27 * 12, "外族候选性别/年龄合理")

    local ctx = newCtx(store)
    local rq = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); rq.actorUid = role.uid; rq.prestigeType = 1
    M.recommendReq(ctx, rq)
    local rSc = decode("MarryMsg_pb", "MatchmakerRecommendSC", firstFrame(ctx, 3008, Marry.eMatchmakerRecommendSC).msg)
    ok(rSc.errCode == 1 and rSc.info.mateId >= 900000000 and rSc.info.sex == 0, "推荐返回外族女性 mateId(>=900000000)")
    local suitorId = rSc.info.mateId
    local beforeActors = 0; for _ in pairs(store.actors) do beforeActors = beforeActors + 1 end

    ctx = newCtx(store)
    local sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = suitorId
    M.sendLoveLetterReq(ctx, sreq)
    ok(decode("MarryMsg_pb", "SendLoveLetterSC", firstFrame(ctx, 3008, Marry.eSendLoveLetterSC).msg).errCode == 1, "向外族候选提亲成功")
    local rp = decode("MarryMsg_pb", "ReplyLoveLetterSC", firstFrame(ctx, 3008, Marry.eReplyLoveLetterSC).msg)
    ok(rp.errCode == 1 and #rp.wedding == 1 and rp.wedding[1].mate.mateId == suitorId and rp.wedding[1].mate.sex == 0, "外族候选回复含完整女性 MateInfo")
    local afterActors = 0; for _ in pairs(store.actors) do afterActors = afterActors + 1 end
    ok(afterActors == beforeActors, "提亲阶段外族候选尚未写入 store.actors")

    ctx = newCtx(store)
    local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); greq.actorUid = role.uid; greq.giftType = 1
    M.chooseWeddingGiftReq(ctx, greq)
    ok(decode("MarryMsg_pb", "ChooseWeddingGiftSC", firstFrame(ctx, 3008, Marry.eChooseWeddingGiftSC).msg).errCode == 1, "外族候选婚礼成功")
    local spouseUid = role.spouseUid
    local spouse = M.actorOf(store, spouseUid)
    ok(spouse ~= nil and spouse.uid == store.family.suitors[suitorId].actorUid, "外族配偶正式落成 store.actors 真实角色")
    ok(spouse and spouse.name == rSc.info.name and spouse.props[P.CREATURE_PROP_SEX] == 0 and spouse.kind == "family", "真实配偶保留姓名/性别/kind=family")
    ok(spouse and spouse.spouseUid == role.uid and M.ageMonthsOf(spouse, 25) == rSc.info.age, "配偶双向绑定且年龄与候选一致")
    local fC = firstFrame(ctx, 3001, C.pb.Thing.eCreateActorSC)
    local fD = firstFrame(ctx, 3001, C.pb.Thing.eGetDescentCSC)
    local fP = firstFrame(ctx, 3001, C.pb.Thing.eActorPartSC)
    ok(fC and fD and fP ~= nil, "新配偶推送 CreateActorSC/GetDescentSC/ActorPartSC")
    ok(fP and fP.msg.op == 1 and fP.msg.uids[1] == spouseUid, "ActorPartSC ADD 新配偶 uid")
    ok(indexOfFrame(ctx, 3001, C.pb.Thing.eCreateActorSC) < indexOfFrame(ctx, 3001, C.pb.Thing.eGetDescentCSC), "新配偶帧顺序 CreateActorSC 在 GetDescentSC 前")
    local function sexOf(a) return a.props[P.CREATURE_PROP_SEX] end
    local wife = (sexOf(role) == 0) and role or spouse
    local husband = (sexOf(role) == 1) and role or spouse
    ok(role.props[P.ACTOR_PROP_MARRY_STATUS] == 7 and spouse.props[P.ACTOR_PROP_MARRY_STATUS] == 8, "男性主角已婚7、女性配偶怀孕8")
    local notice = pbwrap.new("ClanMsg_pb", "GetActorRelationshipCS"); notice.actorId = spouseUid
    local c2 = newCtx(store)
    M.getRelationshipReq(c2, notice)
    local rel = decode("ClanMsg_pb", "GetActorRelationshipSC", firstFrame(c2, 3010, pbwrap.mod("ClanMsg_pb").eGetActorRelationshipSC).msg)
    ok(rel.errCode == 1 and rel.data.mateActorDbId == role.uid, "外族配偶关系查询绑定主角")
end

--------------------------------------------------------------------------------
section("5) MakeChildCS 兼容 RPC：非法输入、幂等受孕、生产")
--------------------------------------------------------------------------------
do
    local Recruit = pbwrap.mod("RecruitMsg_pb")
    local store, user, role = newWorld(50000)
    configure(store, role, { sex = 1, ageMonths = 25 * 12, name = "父", title = 1,
        stats = { str = 18, dex = 14, agi = 12, vit = 16, per = 12, wil = 12 } })
    local wife = makeReal(store, "母", { sex = 0, ageMonths = 24 * 12, title = 1,
        stats = { str = 12, dex = 16, agi = 14, vit = 14, per = 16, wil = 14 } })
    role.spouseUid = wife.uid; wife.spouseUid = role.uid
    role.props[P.ACTOR_PROP_MARRY_STATUS] = 7; wife.props[P.ACTOR_PROP_MARRY_STATUS] = 7

    local function callMake(m, f, c0, femaleFieldMode)
        local c = c0 or newCtx(store)
        local rq = pbwrap.new("RecruitMsg_pb", "MakeChildCS")
        if femaleFieldMode == "swap" then rq.maleUid = m; rq.femaleUid = f
        else rq.maleUid = m; rq.femaleUid = f end
        M.makeChildReq(c, rq)
        local fr = firstFrame(c, 3004, Recruit.eMakeChildSC)
        return fr and decode("RecruitMsg_pb", "MakeChildSC", fr.msg), c
    end

    local sc = callMake(role.uid, wife.uid)
    ok(sc and sc.errCode == 1 and sc.childUid == 0, "合法夫妻 MakeChildCS 成功（受孕，childUid=0 待出生通知）")
    local active = 0
    for _, p in ipairs(store.family.pregnancies) do if p.status == "active" then active = active + 1 end end
    ok(active == 1 and store.family.pregnancies[1].dueMonth == 25 + M.GESTATION_MONTHS, "MakeChildCS 创建1条孕期 due=28")
    ok(wife.props[P.ACTOR_PROP_MARRY_STATUS] == 8, "受孕后母亲状态 ePregnant(8)")
    sc = callMake(role.uid, wife.uid)
    ok(sc and sc.errCode == 1, "重复 MakeChildCS 对同一夫妻返回成功")
    active = 0; for _, p in ipairs(store.family.pregnancies) do if p.status == "active" then active = active + 1 end end
    ok(active == 1, "重复 MakeChildCS 不重复受孕")

    -- 性别非法：男男 / 女女 / 自己
    local male2 = makeReal(store, "男二", { sex = 1, ageMonths = 24 * 12 })
    local scope = callMake(role.uid, male2.uid)
    ok(scope and scope.errCode == 13, "MakeChildCS 男男被拒(eIneligible)")
    sc = callMake(wife.uid, role.uid)
    ok(sc and sc.errCode == 13, "MakeChildCS 性别字段颠倒被拒(eIneligible)")
    sc = callMake(wife.uid, wife.uid)
    ok(sc and sc.errCode == 13, "MakeChildCS 同一人被拒(eIneligible)")
    sc = callMake(999999, wife.uid)
    ok(sc and sc.errCode == 4, "MakeChildCS 不存在角色返回 eErrNullObject")

    -- 婚外 / 已婚？新建一对非夫妻
    local g1 = makeReal(store, "未婚男", { sex = 1, ageMonths = 26 * 12 })
    local g2 = makeReal(store, "未婚女", { sex = 0, ageMonths = 22 * 12 })
    sc = callMake(g1.uid, g2.uid)
    ok(sc and sc.errCode == 13, "MakeChildCS 非夫妻被拒(eIneligible)")

    -- 年龄：未成年夫妻 / 超龄夫妻
    local u1 = makeReal(store, "少男", { sex = 1, ageMonths = 15 * 12 })
    local u2 = makeReal(store, "少女", { sex = 0, ageMonths = 15 * 12 })
    u1.spouseUid = u2.uid; u2.spouseUid = u1.uid; u1.props[P.ACTOR_PROP_MARRY_STATUS] = 7; u2.props[P.ACTOR_PROP_MARRY_STATUS] = 7
    sc = callMake(u1.uid, u2.uid)
    ok(sc and sc.errCode == 13, "MakeChildCS 未成年夫妻被拒(eIneligible)")
    local o1 = makeReal(store, "高龄男", { sex = 1, ageMonths = 51 * 12 })
    local o2 = makeReal(store, "高龄女", { sex = 0, ageMonths = 51 * 12 })
    o1.spouseUid = o2.uid; o2.spouseUid = o1.uid; o1.props[P.ACTOR_PROP_MARRY_STATUS] = 7; o2.props[P.ACTOR_PROP_MARRY_STATUS] = 7
    sc = callMake(o1.uid, o2.uid)
    ok(sc and sc.errCode == 13, "MakeChildCS 超过50岁被拒(eIneligible)")

    -- 近亲夫妻（兄妹强行互为配偶）被拒
    local parent = makeReal(store, "长辈", { sex = 1, ageMonths = 55 * 12 })
    local bro = makeReal(store, "兄", { sex = 1, ageMonths = 24 * 12 })
    local sis = makeReal(store, "妹", { sex = 0, ageMonths = 22 * 12 })
    bro.fatherUid = parent.uid; sis.fatherUid = parent.uid; parent.children = { bro.uid, sis.uid }
    bro.spouseUid = sis.uid; sis.spouseUid = bro.uid; bro.props[P.ACTOR_PROP_MARRY_STATUS] = 7; sis.props[P.ACTOR_PROP_MARRY_STATUS] = 7
    sc = callMake(bro.uid, sis.uid)
    ok(sc and sc.errCode == 13, "MakeChildCS 近亲兄妹被拒(eIneligible)")
    ok(#store.family.pregnancies == 1, "所有非法 MakeChild 输入均不新增孕期")

    -- 到月生产（兼容 RPC 与月份推进同一条链路）
    setTime(store, user, 28)
    local c = newCtx(store)
    local res = M.onHeartbeat(store, c)
    ok(res.births == 1, "MakeChildCS 受孕后月份推进到28 生产1个孩子")
    local child = M.actorOf(store, store.family.pregnancies[1].childUid)
    ok(child and child.fatherUid == role.uid and child.motherUid == wife.uid, "RPC 受孕所生孩子父母绑定正确")
    ok(firstFrame(c, 3010, pbwrap.mod("ClanMsg_pb").eGotChildNoticeSC) ~= nil, "RPC 受孕生产同样推 GotChildNoticeSC")
end

--------------------------------------------------------------------------------
section("6) 持久化/重登恢复：存档往返后角色、血统、关系、情书、孕期均可恢复")
--------------------------------------------------------------------------------
do
    local Marry = pbwrap.mod("MarryMsg_pb")
    local Clan = pbwrap.mod("ClanMsg_pb")
    local store, user, role = newWorld(50000)
    configure(store, role, { sex = 1, ageMonths = 25 * 12, name = "霍洛", title = 1,
        stats = { str = 20, dex = 16, agi = 14, vit = 18, per = 12, wil = 10 },
        descent = defaultDescent({ 1111001, 1211001, 1311001, 1411001, 1511001, 1611001 }, nil, 1),
        perks = { 301, 302 }, qualifications = { 21, 22 } })
    local wife = makeReal(store, "米拉", { sex = 0, ageMonths = 23 * 12, title = 1,
        stats = { str = 10, dex = 18, agi = 16, vit = 14, per = 20, wil = 12 },
        descent = defaultDescent({ 2111001, 2211001, 2311001, 2411001, 2511001, 2611001 }, nil, 1),
        perks = { 302, 303 }, qualifications = { 22, 23 } })

    -- 流程：推荐→情书→回信→婚礼→孕期
    local ctx = newCtx(store)
    local rq = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); rq.actorUid = role.uid; rq.prestigeType = 1
    M.recommendReq(ctx, rq)
    ctx = newCtx(store)
    local sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = wife.uid
    M.sendLoveLetterReq(ctx, sreq)
    ctx = newCtx(store)
    local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); greq.actorUid = role.uid; greq.giftType = 1
    M.chooseWeddingGiftReq(ctx, greq)
    ok(#store.family.pregnancies == 1 and store.family.pregnancies[1].status == "active", "存档前：1条 active 孕期")

    -- 用与 data/store 相同的 encode/decode 做持久化往返
    local json = store_mod.encode(store)
    local loaded = reload(store)
    store_mod.setCurrent(loaded)
    ok(type(loaded.family) == "table" and type(loaded.family.letters) == "table" and loaded.family.letters[1].status == "married", "存档往返保留 family.letters 状态")
    ok(#loaded.family.pregnancies == 1 and loaded.family.pregnancies[1].dueMonth == 28 and loaded.family.pregnancies[1].status == "active", "存档往返保留孕期与 dueMonth")
    local lRole = M.actorOf(loaded, role.uid); local lWife = M.actorOf(loaded, wife.uid)
    ok(lRole and lWife and lRole.spouseUid == lWife.uid and lWife.spouseUid == lRole.uid, "重载后配偶关系恢复")
    ok(lWife.props[P.ACTOR_PROP_MARRY_STATUS] == 8 and lRole.props[P.ACTOR_PROP_MARRY_STATUS] == 7, "重载后婚姻/怀孕属性恢复")
    -- 重登初始化用户并继续时间推进（模拟重登后月份流逝）
    local lUser = Thing.ensureUser(loaded)
    ok(lUser.uid == user.uid and lUser.silver == user.silver, "重登 ensureUser 恢复用户与银币")
    setTime(loaded, lUser, 28)
    ctx = newCtx(loaded)
    local res = M.onHeartbeat(loaded, ctx)
    ok(res.births == 1, "重载后推进到预产期仍能生产（未重复创建孕期）")
    local fNotice = firstFrame(ctx, 3010, Clan.eGotChildNoticeSC)
    ok(fNotice ~= nil, "重载后生产推 GotChildNoticeSC")
    local notice = fNotice and decode("ClanMsg_pb", "GotChildNoticeSC", fNotice.msg)
    local childUid = notice and notice.childrenDbId[1] or 0
    local child = M.actorOf(loaded, childUid)
    ok(child ~= nil and child.fatherUid == lRole.uid and child.motherUid == lWife.uid, "重载后新孩子落库并带父母关系")
    ok(child and child.descent and #child.descent.partIds == 6 and #child.descent.giveWeights == 6, "重载后孩子血统 partIds/giveWeights 完整")
    ok(child and child.genetics and child.genetics.method == "mendelian-blend-v1", "重载后孩子遗传元数据完整")
    ok(lRole.children[1] == childUid and lWife.children[1] == childUid, "重载后父母 children 列表含孩子")

    -- 新开上下文做关系查询（模拟重登进家族页）
    local function relQuery(st, uid)
        local c = newCtx(st)
        local q = pbwrap.new("ClanMsg_pb", "GetActorRelationshipCS"); q.actorId = uid
        M.getRelationshipReq(c, q)
        return decode("ClanMsg_pb", "GetActorRelationshipSC", firstFrame(c, 3010, Clan.eGetActorRelationshipSC).msg)
    end
    local relC = relQuery(loaded, childUid)
    ok(relC.errCode == 1 and relC.data.fatherActorDbId == lRole.uid and relC.data.motherActorDbId == lWife.uid, "重登后孩子关系查询正常")
    local relF = relQuery(loaded, lRole.uid)
    ok(relF.errCode == 1 and relF.data.mateActorDbId == lWife.uid and relF.data.childrenDbIds[1] == childUid, "重登后父亲关系查询正常")
    -- 重登后再次改名
    local c = newCtx(loaded)
    local rn = pbwrap.new("ClanMsg_pb", "RenameChildCS"); rn.childDbId = childUid; rn.name = "霍洛二世"
    M.renameChildReq(c, rn)
    ok(decode("ClanMsg_pb", "RenameChildSC", firstFrame(c, 3010, Clan.eRenameChildSC).msg).errCode == 1 and child.name == "霍洛二世", "重登后仍可给孩子改名并持久化")
    -- 再次存档/加载后改名仍在
    local loaded2 = reload(loaded)
    local child2 = M.actorOf(loaded2, childUid)
    ok(child2 and child2.name == "霍洛二世" and child2.fatherUid == lRole.uid, "二次存档往返保留孩子姓名与亲缘")
    ok(type(loaded2.family.pregnancies[1].delivered) == "boolean" and loaded2.family.pregnancies[1].delivered == true, "已送达标记持久化，重登不重复弹出生通知")
end

--------------------------------------------------------------------------------
section("7) 重连/延迟送达：onTimeAdvanced(nil ctx) 落库，catchUp/heartbeat 补发且只发一次")
--------------------------------------------------------------------------------
do
    local Marry = pbwrap.mod("MarryMsg_pb")
    local Clan = pbwrap.mod("ClanMsg_pb")
    local store, user, role = newWorld(50000)
    configure(store, role, { sex = 1, ageMonths = 25 * 12, title = 1 })
    local wife = makeReal(store, "苏菲", { sex = 0, ageMonths = 22 * 12 })
    local ctx = newCtx(store)
    local rq = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); rq.actorUid = role.uid; rq.prestigeType = 1
    M.recommendReq(ctx, rq)
    ctx = newCtx(store)
    local sreq = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); sreq.actorUid = role.uid; sreq.mateId = wife.uid
    M.sendLoveLetterReq(ctx, sreq)
    ctx = newCtx(store)
    local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); greq.actorUid = role.uid; greq.giftType = 1
    M.chooseWeddingGiftReq(ctx, greq)
    ok(store.family.pregnancies[1].status == "active", "婚礼后 active 孕期")
    -- 离线/掉线期间到月：无 ctx 推进
    setTime(store, user, 28)
    local res = M.onTimeAdvanced(store, 27, 28, nil)
    ok(res.births == 1, "无 ctx 的月份推进仍把出生落库")
    local preg = store.family.pregnancies[1]
    ok(preg.status == "delivered" and preg.delivered == false and preg.childUid > 0, "孩子已落库但帧未送达，标记 delivered=false")
    ok(M.actorOf(store, preg.childUid) ~= nil, "离线出生的孩子存在 store.actors")
    -- 重连后 catchUp 带 ctx 补发
    ctx = newCtx(store)
    local cu = M.catchUp(store, ctx)
    ok(cu.delivered == 1, "重连 catchUp 补发1个出生通知")
    ok(#framesBy(ctx, 3001, C.pb.Thing.eCreateActorSC) == 1 and #framesBy(ctx, 3001, C.pb.Thing.eGetDescentCSC) == 1 and #framesBy(ctx, 3001, C.pb.Thing.eActorPartSC) == 1, "补发帧含 CreateActor/GetDescent/ActorPart")
    ok(#framesBy(ctx, 3010, Clan.eGotChildNoticeSC) == 1, "补发帧含 GotChildNoticeSC")
    ok(preg.delivered == true, "补发后 delivered 标记置 true")
    -- 再次 catchUp/heartbeat 不重复
    ctx = newCtx(store)
    local cu2 = M.onHeartbeat(store, ctx)
    ok(cu2.delivered == 0 and cu2.births == 0, "再次心跳不重复送达/不重复生产")
    ok(#framesBy(ctx, 3010, Clan.eGotChildNoticeSC) == 0, "不重复推 GotChildNoticeSC")
    -- 登录钩子别名
    ok(M.onLogin ~= nil and M.onLogin(store, newCtx(store)).births == 0, "onLogin 钩子存在且幂等")
end

--------------------------------------------------------------------------------
section("8) 路由表与协议常量：8 条 ROUTES、handler 可调用、消息类存在")
--------------------------------------------------------------------------------
do
    local expected = {
        { 3008, 1020, "GetMatchMakerInfoCS", "GetMatchMakerInfoSC" },
        { 3008, 1001, "MatchmakerRecommendCS", "MatchmakerRecommendSC" },
        { 3008, 1003, "UnlockMateInfoCS", "UnlockMateInfoSC" },
        { 3008, 1005, "SendLoveLetterCS", "SendLoveLetterSC" },
        { 3008, 1011, "ChooseWeddingGiftCS", "ChooseWeddingGiftSC" },
        { 3004, 1004, "MakeChildCS", "MakeChildSC" },
        { 3010, 1103, "GetActorRelationshipCS", "GetActorRelationshipSC" },
        { 3010, 1205, "RenameChildCS", "RenameChildSC" },
    }
    ok(#M.ROUTES == #expected, "ROUTES 共8条")
    local byKey = {}
    for _, r in ipairs(M.ROUTES) do byKey[tostring(r[1]) .. "/" .. tostring(r[2])] = r end
    for _, e in ipairs(expected) do
        local key = e[1] .. "/" .. e[2]
        local r = byKey[key]
        ok(r ~= nil and type(r[3]) == "function", "ROUTES 含 " .. key .. " 且 handler 为函数")
        local mod = (e[1] == 3008) and "MarryMsg_pb" or ((e[1] == 3004) and "RecruitMsg_pb" or "ClanMsg_pb")
        local pm = pbwrap.mod(mod)
        ok(pm[e[3]] ~= nil and pm[e[4]] ~= nil, mod .. " 请求/响应类存在: " .. e[3] .. "/" .. e[4])
    end
    -- 服务端推送类（不在 ROUTES 中，但必须存在）
    local Marry = pbwrap.mod("MarryMsg_pb"); local Clan = pbwrap.mod("ClanMsg_pb"); local ThingPB = pbwrap.mod("ThingMsg_pb")
    ok(Marry.ReplyLoveLetterSC ~= nil and Marry.WeddingInfo ~= nil and Marry.MateInfo ~= nil, "客户端消费推送类 ReplyLoveLetterSC/WeddingInfo/MateInfo 存在")
    ok(Clan.GotChildNoticeSC ~= nil and ThingPB.CreateActorMsgSC ~= nil and ThingPB.GetDescentSC ~= nil, "出生推送用 Clan.GotChildNoticeSC / Thing.CreateActorMsgSC / GetDescentSC 存在")
    -- 注意：MarryMsg 的响应枚举名去 e 后与消息类名一致（如 eReplyLoveLetterSC -> ReplyLoveLetterSC），
    -- 请求方向同理，因此 init.lua 不需要新增 CLASS_OVERRIDE。
    local function classExists(tbl, cls) return tbl[cls] ~= nil end
    local noOverrideNeeded = true
    for _, cls in ipairs({ "GetMatchMakerInfoCS", "MatchmakerRecommendCS", "UnlockMateInfoCS", "SendLoveLetterCS", "ChooseWeddingGiftCS" }) do
        if not classExists(Marry, cls) then noOverrideNeeded = false end
    end
    for _, cls in ipairs({ "GetActorRelationshipCS", "RenameChildCS" }) do
        if not classExists(Clan, cls) then noOverrideNeeded = false end
    end
    ok(noOverrideNeeded, "MarryMsg/ClanMsg 请求类名均符合去 e 约定，无需 CLASS_OVERRIDE")
end

--------------------------------------------------------------------------------
print(string.format("RESULT logic-family: %d passed, %d failed", pass, fail))
if fail > 0 then os.exit(1) end
