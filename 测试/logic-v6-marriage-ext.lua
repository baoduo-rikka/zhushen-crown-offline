-- logic-v6-marriage-ext.lua —— 婚配/情书/相亲剩余可选协议（批量相亲 / 相亲节 / 二次表白槽）
--
-- 覆盖：
--   A. 路由与协议类：7 条新增路由已并入 logic.init；classmap/wire 可解析（2021/2017 请求类复用）
--   B. 批量相亲：2021->2022（真实主人+外族补齐、扣 ViewAllEntriesCost*count、幂等、
--      银币不足/次数耗尽/不存在），2023 批量解锁记录（无回包类），批量候选提亲/婚礼/受孕
--   C. 相亲节：1008->1009（多人出席、扣 datingSilverCost、真实+虚拟候选、status=eInDatingFestival、
--      选人提亲 mateFrom=eFromDatingFestival、放弃取消、残留状态在普通相亲时自愈），及错误分支
--   D. 二次表白槽：被拒（settings.forceRefuse/refuseRate）-> ReplyLoveLetterSC(refused=1) + offer；
--      2009 加入/放弃（+ SyncSingleHoldMateInfo 2011）、2013 买槽位（扣水晶 150，BuyHoldNumSC 无 errCode）、
--      2015 移除（isSelect 保护）、2012 全量同步（GetMatchMakerInfoCS / 有数据心跳）、2017 二次表白
--      -> 2018 + ReplyLoveLetterSC(mateFrom=eFromHold) + RemoveHoldMateSC，再接现有婚礼/怀孕/生产链路；
--      错误分支：无 offer/槽满/爵位不足(41)/银币不足/水晶不足/不在槽位/角色已婚/性别不符 等
--   E. 存档往返：hold 槽位/buyNum/offer 往返后仍可用；旧存档缺 hold 字段兼容
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter v6-marriage-ext

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq
local section = env.section

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local Logic = require "logic.init"
local Thing = require "logic.thing"
local marriage = require "logic.marriage"
local pb = require "protocol.pb"

local P = C.prop
local M = marriage
local MARRY = C.pb.Global.eMarryMsg or 3008
local ThingPB = pbwrap.mod("ThingMsg_pb")
local Marry = pbwrap.mod("MarryMsg_pb")
local OK = C.pb.Err.eErrOK or 1
local E_NULL = C.pb.Err.eErrNullObject or 4
local E_INVALIDSTR = C.pb.Err.eErrInvalidStr or 3
local E_OPWRONG = C.pb.Err.eOperationWrong or 12
local E_INELIGIBLE = C.pb.Err.eIneligible or 13
local E_SILVER = C.pb.Err.eErrNotEnoughSilver or 21
local E_PRESTIGE = C.pb.Err.eErrPrestigeLevelInsufficient or 41

Logic.install()

local SUB = {
  batchRecCS = Marry.eMatchmakerBatchRecommendCS,
  batchRecSC = Marry.eMatchmakerBatchRecommendSC,
  batchUnlockCS = Marry.eMatchmakerBatchUnlockCS,
  datingCS = Marry.eSubmitDatingActorCS,
  datingSC = Marry.eSubmitDatingActorSC,
  holdAddCS = Marry.eUpdateHoldMateCS,
  holdAddSC = Marry.eUpdateHoldMateSC,
  syncSingle = Marry.eSyncSingleHoldMateInfo,
  syncAll = Marry.eSyncHoldMateInfo,
  buySlotCS = Marry.eBuyHoldNumCS,
  buySlotSC = Marry.eBuyHoldNumSC,
  holdRemoveCS = Marry.eRemoveHoldMateCS,
  holdRemoveSC = Marry.eRemoveHoldMateSC,
  holdLetterCS = Marry.eSendLoveLetterToHoldMateCS,
  holdLetterSC = Marry.eSendLoveLetterToHoldMateSC,
  recommendCS = Marry.eMatchmakerRecommendCS,
  recommendSC = Marry.eMatchmakerRecommendSC,
  sendLetterCS = Marry.eSendLoveLetterCS,
  sendLetterSC = Marry.eSendLoveLetterSC,
  replyLetterSC = Marry.eReplyLoveLetterSC,
  giftCS = Marry.eChooseWeddingGiftCS,
  giftSC = Marry.eChooseWeddingGiftSC,
  infoCS = Marry.eGetMatchMakerInfoCS,
  infoSC = Marry.eGetMatchMakerInfoSC,
}

--------------------------------------------------------------------------------
-- 通用测试工具
--------------------------------------------------------------------------------
local function newStore(silver, crystal)
  local store = Store.newGame()
  store.account = { userId = 10086 }
  store.user = nil
  local user = Thing.ensureUser(store)
  user.worldTime = 25
  user.props[P.USER_PROP_TIME] = 25
  local role = Thing.commitRole(store, "测试主角")
  store.role.uid = role.uid
  store.role.created = true
  user.silver = silver or 50000
  user.props[P.USER_PROP_SILVER] = user.silver
  user.crystal = crystal or 500
  user.props[P.USER_PROP_CRYSTAL] = user.crystal
  return store, user, role
end

local function setSilver(store, v)
  store.user.silver = v
  store.user.props[P.USER_PROP_SILVER] = v
end

local function setCrystal(store, v)
  store.user.crystal = v
  store.user.props[P.USER_PROP_CRYSTAL] = v
end

local function defaultDescent()
  return { descentType = 1,
    partIds = { 601001, 301001, 201001, 101001, 501001, 401001 },
    giveWeights = { 100000, 100000, 100000, 100000, 100000, 100000 } }
end

local function makeActor(store, name, o)
  o = o or {}
  local now = marriage.worldTimeOf(store)
  local actor = marriage.createFamilyActor(store, {
    kind = "family", name = name, sex = o.sex or 0,
    ageMonths = o.ageMonths or 22 * 12, now = now,
    stats = o.stats or { str = 14, dex = 12, agi = 11, vit = 13, per = 12, wil = 12 },
    career = o.career or (C.CAREER.WAIT_JOIN or 4),
    marryStatus = 0,
    title = o.title or 1,
    perks = { 201, 202 }, qualifications = { 11, 12 },
    descent = defaultDescent(), generation = 0,
  })
  actor.descent = defaultDescent()
  actor.perks = { 201, 202 }
  actor.qualifications = { 11, 12 }
  actor.spouseUid = 0
  actor.marryStatus = 0
  actor.props[P.ACTOR_PROP_MARRY_STATUS] = 0
  actor.props[P.ACTOR_PROP_TITLE] = o.title or 1
  return actor
end

local function newCtx(store)
  local frames = {}
  return {
    role = "game", store = store, frames = frames,
    parse = Logic.parseRequest,
    store_dirty = function() end,
    respond = function(cmd, sub, msg)
      frames[#frames + 1] = { cmdID = cmd, subID = sub, msg = msg }
    end,
  }
end

-- 走真实 init 路由 + init.parseRequest（适用于枚举去 e 即类名的协议）
local function sendRaw(store, sub, reqObj)
  local frames, err = Logic.handleFrameRaw("game", MARRY, sub, pbwrap.encode(reqObj), { store = store })
  return frames or {}, err
end

-- 2021/2017 请求类名与枚举不同：用 protocol.classmap 的权威 wire 解码后直接调用已注册路由 handler
-- （lead 需在 init.lua CLASS_OVERRIDE 补 eMatchmakerBatchRecommendCS/eSendLoveLetterToHoldMateCS）
local function sendWireCompat(store, sub, reqObj)
  local raw = pbwrap.encode(reqObj)
  local parsed = pb.parseFrame(MARRY, sub, raw)
  local handler
  for _, r in ipairs(Logic.ROUTES) do
    if r[1] == MARRY and r[2] == sub then handler = r[3] break end
  end
  if not handler then return {}, nil, nil end
  local frames = {}
  local ctx = {
    role = "game", store = store, parse = Logic.parseRequest, store_dirty = function() end,
    respond = function(cmd, s, msg) frames[#frames + 1] = { cmdID = cmd, subID = s, msg = msg } end,
  }
  local okCall, errCall = pcall(handler, ctx, parsed)
  if not okCall then error("handler error: " .. tostring(errCall)) end
  return frames, parsed, raw
end

local function findFrame(frames, sub)
  for _, f in ipairs(frames) do
    if f.subID == sub then return f end
  end
  return nil
end

local function frameIndex(frames, sub)
  for i, f in ipairs(frames) do
    if f.subID == sub then return i end
  end
  return nil
end

local function countFrames(frames, sub)
  local n = 0
  for _, f in ipairs(frames) do if f.subID == sub then n = n + 1 end end
  return n
end

local function decodeMsg(mod, cls, msg)
  return pbwrap.decode(mod, cls, pbwrap.encode(msg))
end

local function brushPropsFrame(frames, uid, propId, value)
  for _, f in ipairs(frames) do
    if f.subID == (ThingPB.eBrushPropsSC or 1067) then
      local m = f.msg
      if m.uid == uid then
        for i, pid in ipairs(m.propID or {}) do
          if pid == propId and (value == nil or (m.intValue or {})[i] == value) then return true, m end
        end
      end
    end
  end
  return false
end

local function brushUserPropFrame(frames, uid, propId, value)
  for _, f in ipairs(frames) do
    if f.subID == (ThingPB.eBrushPropSC or 1005) then
      local m = f.msg
      if m.uid == uid and m.propID == propId and (value == nil or m.intValue == value) then return true end
    end
  end
  return false
end

local function reload(store)
  local loaded = Store.decode(Store.encode(store))
  Store.restoreNumericKeys(loaded, 0)
  return loaded
end

local function makeRecommend(store, actorUid, prestigeType)
  local req = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS")
  req.actorUid = actorUid
  req.prestigeType = prestigeType or 1
  local frames, err = sendRaw(store, SUB.recommendCS, req)
  local sc = findFrame(frames, SUB.recommendSC)
  return sc and decodeMsg("MarryMsg_pb", "MatchmakerRecommendSC", sc.msg), frames, err
end

local function buildSendLetter(actorUid, mateId)
  local req = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS")
  req.actorUid = actorUid
  req.mateId = mateId
  return req
end

local function buildBatchUnlock(actorUid, unlocks)
  local req = pbwrap.new("MarryMsg_pb", "MatchmakerBatchUnlockCS")
  req.actorUid = actorUid
  for _, item in ipairs(unlocks) do
    local mi = req.mateDesc:add()
    mi.mateId = item[1]
    for i, id in ipairs(item[2]) do
      local d = mi.dec:add()
      d.type = i
      d.id = id
    end
  end
  return req
end

local function buildHoldAdd(actorUid, giveUp)
  local req = pbwrap.new("MarryMsg_pb", "UpdateHoldMateCS")
  req.actorUid = actorUid
  req.giveUp = giveUp and true or false
  return req
end

local function buildHoldLetter(actorUid, mateId)
  -- 客户端 GameController:SendLoveLetterToHoldMateCS 实际构造的是 MarryMsg_pb.SendLoveLetterCS
  local req = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS")
  req.actorUid = actorUid
  req.mateId = mateId
  return req
end

-- 通过真实流程制造一次被拒情书 + offer
local function refuseOne(store, actorUid, mateId)
  local rec = makeRecommend(store, actorUid, 1)
  assert(rec and rec.errCode == OK)
  local req = buildSendLetter(actorUid, rec.info.mateId)
  local frames, err = sendRaw(store, SUB.sendLetterCS, req)
  local reply = findFrame(frames, SUB.replyLetterSC)
  return rec, reply and decodeMsg("MarryMsg_pb", "ReplyLoveLetterSC", reply.msg), frames, err
end

--------------------------------------------------------------------------------
section("A) 路由合并 / 协议类 / wire 名")
--------------------------------------------------------------------------------
do
  local needSubs = {
    SUB.batchRecCS, SUB.batchUnlockCS, SUB.datingCS, SUB.holdAddCS,
    SUB.buySlotCS, SUB.holdRemoveCS, SUB.holdLetterCS,
  }
  local routeSet = {}
  for _, r in ipairs(Logic.ROUTES) do
    if r[1] == MARRY and type(r[3]) == "function" then routeSet[r[2]] = true end
  end
  local all = true
  for _, s in ipairs(needSubs) do if not routeSet[s] then all = false end end
  ok(all, "logic.init 路由表已包含 7 条新增 3008 路由（批量/相亲节/二次表白）")
  ok(#marriage.ROUTES >= 8 and type(marriage.EXT_ROUTES) == "table" and #marriage.EXT_ROUTES == 7, "marriage.ROUTES/EXT_ROUTES 导出正常")
  -- 2021/2017 请求类不是枚举去 e，classmap 权威映射到复用的请求类
  local cls2021 = pb.classNameFor(MARRY, SUB.batchRecCS)
  local cls2017 = pb.classNameFor(MARRY, SUB.holdLetterCS)
  local cls2023 = pb.classNameFor(MARRY, SUB.batchUnlockCS)
  local cls1008 = pb.classNameFor(MARRY, SUB.datingCS)
  ok(cls2021 == "MatchmakerRecommendCS", "3008/2021 classmap 映射请求类 MatchmakerRecommendCS，实际 " .. tostring(cls2021))
  ok(cls2017 == "SendLoveLetterCS", "3008/2017 classmap 映射请求类 SendLoveLetterCS，实际 " .. tostring(cls2017))
  ok(cls2023 == "MatchmakerBatchUnlockCS" and cls1008 == "SubmitDatingActorCS", "2023/1008 请求类常规映射")
  -- 新响应/推送类存在
  ok(Marry.MatchmakerBatchRecommendSC ~= nil and Marry.SubmitDatingActorSC ~= nil, "批量/相亲节响应类存在")
  ok(Marry.UpdateHoldMateSC ~= nil and Marry.SyncSingleHoldMateInfo ~= nil and Marry.SyncHoldMateInfo ~= nil, "二次表白响应/推送类存在")
  ok(Marry.BuyHoldNumSC ~= nil and Marry.RemoveHoldMateSC ~= nil and Marry.SendLoveLetterToHoldMateSC ~= nil, "买槽位/移除/二次表白 SC 类存在")
  -- 常规子号 init 约定类名（lead 集成后 2021/2017 也应非 nil；此处只断言不依赖 override 的部分）
  ok(Logic.requestClassName(MARRY, SUB.batchUnlockCS) == "MatchmakerBatchUnlockCS", "init 可解析 2023 请求类")
  ok(Logic.requestClassName(MARRY, SUB.datingCS) == "SubmitDatingActorCS", "init 可解析 1008 请求类")
  ok(Logic.requestClassName(MARRY, SUB.holdAddCS) == "UpdateHoldMateCS", "init 可解析 2009 请求类")
  ok(Logic.requestClassName(MARRY, SUB.buySlotCS) == "BuyHoldNumCS", "init 可解析 2013 请求类")
  ok(Logic.requestClassName(MARRY, SUB.holdRemoveCS) == "RemoveHoldMateCS", "init 可解析 2015 请求类")
end

--------------------------------------------------------------------------------
section("B) 批量相亲 2021/2022 + 2023 + 批量候选提亲/婚礼")
--------------------------------------------------------------------------------
do
  local store, user = newStore(50000, 500)
  local actor = makeActor(store, "批量男", { sex = 1, ageMonths = 25 * 12, title = 1 })
  local f1 = makeActor(store, "批量女甲", { sex = 0, ageMonths = 22 * 12, title = 1 })
  local f2 = makeActor(store, "批量女乙", { sex = 0, ageMonths = 24 * 12, title = 1 })

  -- 成功：真实候选 2 + 外族虚拟补齐 1 = 3
  local req = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS")
  req.actorUid = actor.uid
  req.prestigeType = 2
  local frames, parsed, raw = sendWireCompat(store, SUB.batchRecCS, req)
  ok(parsed ~= nil and parsed.actorUid == actor.uid and parsed.prestigeType == 2, "2021 请求经 classmap wire 解析出 actorUid/prestigeType")
  local fsc = findFrame(frames, SUB.batchRecSC)
  ok(fsc ~= nil, "MatchmakerBatchRecommendCS -> MatchmakerBatchRecommendSC")
  local sc = fsc and decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", fsc.msg)
  ok(sc and sc.errCode == OK and sc.status == 2 and sc.actorUid == actor.uid, "批量推荐成功 status=eInMatchmaker(2)")
  ok(sc and #sc.infos == 3, "批量候选数=min(leftMateCount,3)=3（实际 " .. tostring(sc and #sc.infos) .. "）")
  local ids = {}
  for _, mi in ipairs(sc and sc.infos or {}) do
    ids[#ids + 1] = { mateId = mi.mateId, virtual = mi.mateId >= 900000000 }
    ok(mi.sex == 0 and mi.age >= 16 * 12 and mi.name ~= "" and #mi.descent > 0, "批量 MateInfo 字段完整且为异性")
  end
  ok(ids[1].mateId == math.min(f1.uid, f2.uid) or (ids[1].mateId == f1.uid or ids[1].mateId == f2.uid), "真实候选优先出现在批量列表")
  local vCount = 0
  for _, x in ipairs(ids) do if x.virtual then vCount = vCount + 1 end end
  ok(vCount == 1, "真实候选不足时用外族虚拟候选补齐（虚拟数=1）")
  ok(sc and sc.leftMateNum == 0 and sc.curWaitNum == 0, "批量推荐后 leftMateNum=0/curWaitNum=0")
  ok(store.family.quota.used == 3, "批量推荐消耗 3 次额度")
  ok(user.silver == 50000 - M.DEFAULT_VIEWALL_COST * 3, "批量推荐扣 ViewAllEntriesCost*3 银币")
  ok(brushUserPropFrame(frames, user.uid, P.USER_PROP_SILVER, user.silver), "扣费推送银币刷属性帧")
  ok(actor.props[P.ACTOR_PROP_MARRY_STATUS] == 2 and brushPropsFrame(frames, actor.uid, P.ACTOR_PROP_MARRY_STATUS, 2), "发起角色置 eInMatchmaker 并刷属性")

  -- 幂等：重复批量请求不再扣次数/银币
  local silverAfterBatch = user.silver
  local frames2 = sendWireCompat(store, SUB.batchRecCS, req)
  local sc2 = decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", findFrame(frames2, SUB.batchRecSC).msg)
  ok(sc2.errCode == OK and #sc2.infos == 3 and sc2.infos[1].mateId == sc.infos[1].mateId, "重复批量推荐返回同一批候选")
  ok(user.silver == silverAfterBatch and store.family.quota.used == 3, "重复批量推荐不重复扣费/扣次数")

  -- 2023 批量解锁：无回包类，只记录解锁项
  local firstIds = { 1, 2, 3, 4 }
  local unlockReq = buildBatchUnlock(actor.uid, {
    { sc.infos[1].mateId, firstIds },
    { sc.infos[2].mateId, { 5, 6 } },
  })
  local uf, uerr = sendRaw(store, SUB.batchUnlockCS, unlockReq)
  ok(uerr == nil and #uf == 0, "MatchmakerBatchUnlockCS 无 SC 类也不回包（客户端不等待）")
  local rec = store.family.recommend[actor.uid]
  ok(rec and rec.status == "batch" and rec.unlocked, "批量推荐记录仍为 batch 且写入 unlocked")
  ok(rec and rec.unlocked[tostring(sc.infos[1].mateId)] and rec.unlocked[tostring(sc.infos[1].mateId)]["2:2"], "2023 解锁项按 mateId/type:id 记录")
  ok(rec and rec.unlocked[tostring(sc.infos[2].mateId)] and rec.unlocked[tostring(sc.infos[2].mateId)]["2:6"], "第二批解锁项记录正确")

  -- 批量窗口点选真实候选提亲：SendLoveLetterCS 走现有路由
  local mate1 = sc.infos[1].mateId
  local lreq = buildSendLetter(actor.uid, mate1)
  local lf, lerr = sendRaw(store, SUB.sendLetterCS, lreq)
  ok(lerr == nil, "批量候选提亲请求路由无错误")
  local lsc = findFrame(lf, SUB.sendLetterSC)
  local rsc = findFrame(lf, SUB.replyLetterSC)
  ok(lsc and rsc, "批量候选 SendLoveLetterCS -> SendLoveLetterSC + ReplyLoveLetterSC")
  local lscd = lsc and decodeMsg("MarryMsg_pb", "SendLoveLetterSC", lsc.msg)
  local rscd = rsc and decodeMsg("MarryMsg_pb", "ReplyLoveLetterSC", rsc.msg)
  ok(lscd and lscd.errCode == OK and lscd.mateId == mate1, "批量提亲 SendLoveLetterSC 成功回显 mateId")
  ok(rscd and rscd.errCode == OK and #rscd.wedding == 1 and rscd.wedding[1].refused == 0, "批量提亲秒回成功 WeddingInfo")
  ok(rscd and rscd.wedding[1].mateFrom == 1 and rscd.wedding[1].mate.mateId == mate1, "批量提亲 mateFrom=eFromMatchmaker 且配偶为所选候选")
  ok(user.silver == silverAfterBatch - M.DEFAULT_SEND_COST, "批量候选提亲扣 SendLoveLetterCost")
  ok(actor.props[P.ACTOR_PROP_MARRY_STATUS] == 4, "批量提亲后进入 eWaitChooseWeddingGift(4)")

  -- 批量候选提亲错误：错误 mateId
  local badf = sendRaw(store, SUB.sendLetterCS, buildSendLetter(actor.uid, 123456))
  local badsc = decodeMsg("MarryMsg_pb", "SendLoveLetterSC", findFrame(badf, SUB.sendLetterSC).msg)
  ok(badsc.errCode == E_INELIGIBLE, "不在批量候选中的 mateId 提亲被拒(eIneligible)")

  -- 完成婚礼 + 自动受孕，验证与现有链路不冲突
  local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS")
  greq.actorUid = actor.uid; greq.giftType = 1
  local gf = sendRaw(store, SUB.giftCS, greq)
  local gsc = decodeMsg("MarryMsg_pb", "ChooseWeddingGiftSC", findFrame(gf, SUB.giftSC).msg)
  ok(gsc.errCode == OK and actor.spouseUid == mate1, "批量候选完婚绑定真实配偶")
  ok(store.actors[mate1].props[P.ACTOR_PROP_MARRY_STATUS] == 8, "批量候选完婚女方自动受孕状态=8")
  local pregN = #(store.family.pregnancies or {})
  ok(pregN == 1 and store.family.pregnancies[1].motherUid == mate1, "批量候选婚礼创建 1 条孕期")
end

-- B2 错误分支：不存在角色 / 银币不足 / 次数耗尽
do
  local store, user = newStore(50000, 500)
  local actor = makeActor(store, "批量错误男", { sex = 1, ageMonths = 25 * 12, title = 1 })
  makeActor(store, "批量错误女", { sex = 0, ageMonths = 22 * 12, title = 1 })

  local req = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS")
  req.actorUid = 88888; req.prestigeType = 1
  local frames = sendWireCompat(store, SUB.batchRecCS, req)
  local sc = decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", findFrame(frames, SUB.batchRecSC).msg)
  ok(sc.errCode == E_NULL and sc.status == 0, "批量推荐不存在的角色 -> eErrNullObject 且 status!=2")
  ok(store.family.quota.used == 0 and user.silver == 50000, "批量失败不改额度/不扣银币")

  setSilver(store, 100)
  req.actorUid = actor.uid
  frames = sendWireCompat(store, SUB.batchRecCS, req)
  sc = decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", findFrame(frames, SUB.batchRecSC).msg)
  ok(sc.errCode == E_SILVER and sc.status == 0, "批量推荐银币不足 -> eErrNotEnoughSilver(21)")
  ok(user.silver == 100 and store.family.quota.used == 0 and actor.props[P.ACTOR_PROP_MARRY_STATUS] == 0,
     "银币不足不扣费/不扣次数/角色仍未婚")
  ok(store.family.recommend[actor.uid] == nil, "银币不足不建立批量推荐记录")

  -- 次数耗尽（settings.maxMatches=1）
  local store2, user2 = newStore(50000, 500)
  local a1 = makeActor(store2, "耗尽男1", { sex = 1, ageMonths = 25 * 12, title = 1 })
  local a2 = makeActor(store2, "耗尽男2", { sex = 1, ageMonths = 26 * 12, title = 1 })
  makeActor(store2, "耗尽女", { sex = 0, ageMonths = 23 * 12, title = 1 })
  local st2 = marriage.ensure(store2)
  st2.settings.maxMatches = 1
  st2.quota.max = 1
  local r1 = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); r1.actorUid = a1.uid; r1.prestigeType = 1
  local f1 = sendWireCompat(store2, SUB.batchRecCS, r1)
  local s1 = decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", findFrame(f1, SUB.batchRecSC).msg)
  ok(s1.errCode == OK and #s1.infos == 1 and s1.leftMateNum == 0, "额度=1 时批量只推荐 1 人")
  local silver2 = user2.silver
  local r2 = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); r2.actorUid = a2.uid; r2.prestigeType = 1
  local f2 = sendWireCompat(store2, SUB.batchRecCS, r2)
  local s2 = decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", findFrame(f2, SUB.batchRecSC).msg)
  ok(s2.errCode == E_INELIGIBLE and s2.status == 0, "本月相亲次数耗尽 -> eIneligible")
  ok(user2.silver == silver2 and store2.family.recommend[a2.uid] == nil, "次数耗尽不扣费/不建记录")
end

-- B3 无真实异性：批量候选全部为外族虚拟，可提亲+完婚落成真实角色
do
  local store = newStore(50000, 500)
  local actor = makeActor(store, "孤男", { sex = 1, ageMonths = 25 * 12, title = 1 })
  local req = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendCS"); req.actorUid = actor.uid; req.prestigeType = 1
  local frames = sendWireCompat(store, SUB.batchRecCS, req)
  local sc = decodeMsg("MarryMsg_pb", "MatchmakerBatchRecommendSC", findFrame(frames, SUB.batchRecSC).msg)
  ok(sc.errCode == OK and #sc.infos == 3, "无真实异性时批量推荐生成 3 个外族候选")
  local allVirtual = true
  for _, mi in ipairs(sc.infos) do if mi.mateId < 900000000 then allVirtual = false end end
  ok(allVirtual, "3 个候选全部为虚拟外族(900000xxx)")
  local vid = sc.infos[2].mateId
  local lf = sendRaw(store, SUB.sendLetterCS, buildSendLetter(actor.uid, vid))
  local rsc = decodeMsg("MarryMsg_pb", "ReplyLoveLetterSC", findFrame(lf, SUB.replyLetterSC).msg)
  ok(rsc.errCode == OK and rsc.wedding[1].mate.mateId == vid and rsc.wedding[1].mate.sex == 0, "批量虚拟候选提亲回信携带完整 MateInfo")
  local greq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); greq.actorUid = actor.uid; greq.giftType = 1
  local gf = sendRaw(store, SUB.giftCS, greq)
  local gsc = decodeMsg("MarryMsg_pb", "ChooseWeddingGiftSC", findFrame(gf, SUB.giftSC).msg)
  local spouse = store.actors[actor.spouseUid]
  ok(gsc.errCode == OK and actor.spouseUid > 0 and spouse and spouse.kind == "family" and spouse.name == sc.infos[2].name,
     "批量虚拟候选完婚落成真实 family 配偶")
end

--------------------------------------------------------------------------------
section("C) 相亲节 SubmitDatingActorCS/SC 1008/1009")
--------------------------------------------------------------------------------
do
  local store, user = newStore(50000, 500)
  local a1 = makeActor(store, "相亲节男", { sex = 1, ageMonths = 25 * 12, title = 1 })
  local a2 = makeActor(store, "相亲节女", { sex = 0, ageMonths = 21 * 12, title = 1 })
  local a3 = makeActor(store, "残留男", { sex = 1, ageMonths = 27 * 12, title = 1 })

  local req = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS")
  req.cityId = 101
  req.actorUid:append(a1.uid)
  req.actorUid:append(a2.uid)
  local frames, err = sendRaw(store, SUB.datingCS, req)
  ok(err == nil, "SubmitDatingActorCS 路由无错误")
  local fsc = findFrame(frames, SUB.datingSC)
  ok(fsc ~= nil, "SubmitDatingActorCS -> SubmitDatingActorSC")
  local sc = fsc and decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", fsc.msg)
  ok(sc and sc.errCode == OK and sc.cityId == 101, "相亲节提交成功且 cityId 回显")
  ok(sc and #sc.mateGroup == 2, "mateGroup 按出席角色返回 2 组")
  local g1, g2 = sc and sc.mateGroup[1], sc and sc.mateGroup[2]
  ok(g1 and g1.actorUid == a1.uid and g1.result == 0 and #g1.mates == 3, "男角色 result=eSucceed(0) 且 mates=3")
  ok(g2 and g2.actorUid == a2.uid and g2.result == 0 and #g2.mates == 3, "女角色 result=eSucceed(0) 且 mates=3")
  ok(g1 and g1.mates[1].mateId == a2.uid and g1.mates[1].sex == 0, "男角色首选真实异性 a2")
  ok(g2 and g2.mates[1].sex == 1 and g2.mates[1].mateId < 900000000, "女角色首选真实异性（非虚拟外族）")
  local g2HasA1 = false
  for _, mi in ipairs(g2 and g2.mates or {}) do if mi.mateId == a1.uid then g2HasA1 = true end end
  ok(g2HasA1, "女角色候选列表包含真实男性 a1")
  ok(user.silver == 50000 - M.DEFAULT_DATING_COST * 2, "相亲节按出席人数扣 datingSilverCost×2")
  ok(brushUserPropFrame(frames, user.uid, P.USER_PROP_SILVER, user.silver), "相亲节扣费刷银币帧")
  ok(a1.props[P.ACTOR_PROP_MARRY_STATUS] == 1 and a2.props[P.ACTOR_PROP_MARRY_STATUS] == 1, "出席角色进入 eInDatingFestival(1)")
  ok(brushPropsFrame(frames, a1.uid, P.ACTOR_PROP_MARRY_STATUS, 1), "推送出席角色婚姻状态帧")
  local rec1 = store.family.recommend[a1.uid]
  ok(rec1 and rec1.kind == "dating" and rec1.status == "dating" and #rec1.mateDescs == 3, "相亲节写入 dating 推荐记录")

  -- 放弃（SendLoveLetterCS mateId=0）：a2 状态回到未婚
  local cf = sendRaw(store, SUB.sendLetterCS, buildSendLetter(a2.uid, 0))
  local csc = decodeMsg("MarryMsg_pb", "SendLoveLetterSC", findFrame(cf, SUB.sendLetterSC).msg)
  ok(csc.errCode == OK and a2.props[P.ACTOR_PROP_MARRY_STATUS] == 0, "相亲节放弃后角色婚姻状态回未婚(0)")
  ok(store.family.recommend[a2.uid].status == "cancelled", "放弃后 dating 推荐记录置 cancelled")

  -- a1 选中相亲节候选提亲（mateFrom=eFromDatingFestival=2）
  local chosen = g1.mates[1].mateId
  local lf = sendRaw(store, SUB.sendLetterCS, buildSendLetter(a1.uid, chosen))
  local lsc = decodeMsg("MarryMsg_pb", "SendLoveLetterSC", findFrame(lf, SUB.sendLetterSC).msg)
  local rsc = decodeMsg("MarryMsg_pb", "ReplyLoveLetterSC", findFrame(lf, SUB.replyLetterSC).msg)
  ok(lsc.errCode == OK and rsc.errCode == OK and #rsc.wedding == 1, "相亲节选中候选可提亲并收到回信")
  ok(rsc.wedding[1].mateFrom == 2 and rsc.wedding[1].mate.mateId == chosen, "相亲节回信 mateFrom=eFromDatingFestival(2)")
  ok(a1.props[P.ACTOR_PROP_MARRY_STATUS] == 4, "相亲节选中后角色进入 eWaitChooseWeddingGift(4)")

  -- 残留 eInDatingFestival：普通相亲应自愈（清掉旧 dating 记录并继续推荐）
  local r3 = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS"); r3.cityId = 102
  r3.actorUid:append(a3.uid)
  local f3 = sendRaw(store, SUB.datingCS, r3)
  local s3 = decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", findFrame(f3, SUB.datingSC).msg)
  ok(s3.errCode == OK and a3.props[P.ACTOR_PROP_MARRY_STATUS] == 1, "单角色相亲节提交成功进入 eInDatingFestival")
  local rr, rf = makeRecommend(store, a3.uid, 1)
  ok(rr and rr.errCode == OK and rr.status == 2, "相亲节残留状态在普通相亲时自愈，可继续推荐")
  ok(store.family.recommend[a3.uid].kind ~= "dating" and store.family.recommend[a3.uid].status == "recommended", "旧 dating 记录被普通推荐替换")
end

-- C2 错误分支：空名单/cityId 非法/角色不存在/未成年/银币不足
do
  local store, user = newStore(50000, 500)
  local adult = makeActor(store, "相亲节成年", { sex = 1, ageMonths = 25 * 12, title = 1 })
  local child = makeActor(store, "相亲节未成年", { sex = 0, ageMonths = 15 * 12, title = 1 })

  local req = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS"); req.cityId = 101
  local f = sendRaw(store, SUB.datingCS, req)
  local sc = decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", findFrame(f, SUB.datingSC).msg)
  ok(sc.errCode == E_INVALIDSTR and #sc.mateGroup == 0, "空出席名单 -> eErrInvalidStr(3)")

  req = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS"); req.cityId = 0; req.actorUid:append(adult.uid)
  f = sendRaw(store, SUB.datingCS, req)
  sc = decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", findFrame(f, SUB.datingSC).msg)
  ok(sc.errCode == E_INVALIDSTR, "cityId=0 -> eErrInvalidStr")

  req = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS"); req.cityId = 101; req.actorUid:append(99999)
  f = sendRaw(store, SUB.datingCS, req)
  sc = decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", findFrame(f, SUB.datingSC).msg)
  ok(sc.errCode == E_NULL, "不存在角色 -> eErrNullObject(4)")

  req = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS"); req.cityId = 101; req.actorUid:append(child.uid)
  f = sendRaw(store, SUB.datingCS, req)
  sc = decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", findFrame(f, SUB.datingSC).msg)
  ok(sc.errCode == E_INELIGIBLE and child.props[P.ACTOR_PROP_MARRY_STATUS] == 0, "未成年出席 -> eIneligible 且不改状态")

  setSilver(store, 10)
  req = pbwrap.new("MarryMsg_pb", "SubmitDatingActorCS"); req.cityId = 101; req.actorUid:append(adult.uid)
  f = sendRaw(store, SUB.datingCS, req)
  sc = decodeMsg("MarryMsg_pb", "SubmitDatingActorSC", findFrame(f, SUB.datingSC).msg)
  ok(sc.errCode == E_SILVER and user.silver == 10, "相亲节银币不足 -> eErrNotEnoughSilver(21) 且不扣费")
  ok(adult.props[P.ACTOR_PROP_MARRY_STATUS] == 0 and store.family.recommend[adult.uid] == nil, "银币不足不改角色状态/不建记录")
end

--------------------------------------------------------------------------------
section("D) 二次表白槽：被拒 -> 挽留/买槽/移除/同步/二次表白 -> 婚礼怀孕")
--------------------------------------------------------------------------------
local function makeRefusedOfferStore(opts)
  opts = opts or {}
  local store, user = newStore(opts.silver or 50000, opts.crystal or 500)
  local st = marriage.ensure(store)
  st.settings.forceRefuse = true
  if opts.settings then
    for k, v in pairs(opts.settings) do st.settings[k] = v end
  end
  local actor = makeActor(store, opts.actorName or "挽留男", { sex = opts.actorSex or 1, ageMonths = 25 * 12, title = opts.actorTitle or 1 })
  local mate = makeActor(store, opts.mateName or "被拒女", { sex = opts.mateSex or 0, ageMonths = 22 * 12, title = opts.mateTitle or 1 })
  local rec, reply = refuseOne(store, actor.uid, mate.uid)
  st.settings.forceRefuse = nil -- 后续二次表白默认成功；需要再次被拒的场景自行重新打开
  return store, user, actor, mate, rec, reply
end

do
  local store, user, actor, mate, rec, reply = makeRefusedOfferStore()
  ok(rec and rec.errCode == OK and rec.info.mateId == mate.uid, "被拒场景：媒婆推荐命中真实女性")
  ok(reply and reply.errCode == OK and #reply.wedding == 1 and reply.wedding[1].refused == 1, "被拒情书 ReplyLoveLetterSC.wedding[1].refused=1")
  ok(actor.props[P.ACTOR_PROP_MARRY_STATUS] == 0, "被拒后发起角色婚姻状态退回未婚(0)")
  local offer = store.family.hold.offers[tostring(actor.uid)]
  ok(offer and offer.mateDesc.mateId == mate.uid and offer.refused == 1, "被拒后写入 hold.offers 供挽留流程消费")
  local lrec = store.family.letters[1]
  ok(lrec and lrec.status == "refused" and lrec.refused == 1, "被拒情书记录 status=refused")

  -- giveUp=true：放弃挽留，清 offer
  local f = sendRaw(store, SUB.holdAddCS, buildHoldAdd(actor.uid, true))
  local sc = decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(f, SUB.holdAddSC).msg)
  ok(sc.errCode == OK and sc.giveUp == true and sc.actorUid == actor.uid, "UpdateHoldMateCS(giveUp=true) 成功回显")
  ok(store.family.hold.offers[tostring(actor.uid)] == nil and #store.family.hold.mates == 0, "放弃后清 offer 且不加入槽位")
  ok(user.silver == 50000 - M.DEFAULT_SEND_COST, "放弃挽留不再额外扣费")

  -- 再次被拒后 giveUp=false：加入二次表白槽
  store.family.settings.forceRefuse = true
  local _, reply2 = refuseOne(store, actor.uid, mate.uid)
  ok(reply2 and reply2.wedding[1].refused == 1 and store.family.hold.offers[tostring(actor.uid)] ~= nil, "再次被拒重新生成 offer")
  store.family.settings.forceRefuse = nil
  local f2 = sendRaw(store, SUB.holdAddCS, buildHoldAdd(actor.uid, false))
  local sc2 = decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(f2, SUB.holdAddSC).msg)
  ok(sc2.errCode == OK and sc2.giveUp == false and sc2.actorUid == actor.uid, "UpdateHoldMateCS(giveUp=false) 加入槽位成功")
  local single = findFrame(f2, SUB.syncSingle)
  ok(single ~= nil, "加入槽位后推送 SyncSingleHoldMateInfo(2011)")
  local ss = single and decodeMsg("MarryMsg_pb", "SyncSingleHoldMateInfo", single.msg)
  local mi = ss and ss.mateInfo
  ok(mi and mi.mateId == mate.uid and mi.name == "被拒女" and mi.sex == 0 and mi.socialStatus == 1, "SyncSingleHoldMateInfo 携带完整 MateInfo")
  ok(mi and mi.isSelect == 0 and type(mi.tellMonth) == "number" and mi.tellMonth + 12 <= 25, "SyncSingle MateInfo 含 isSelect=0/tellMonth 且冷却已过（可立即二次表白）")
  ok(store.family.hold.offers[tostring(actor.uid)] == nil and #store.family.hold.mates == 1, "加入后清 offer 且槽位有 1 人")
  local entry = store.family.hold.mates[1]
  ok(entry.mateId == mate.uid and entry.source == "refused" and entry.desc.name == "被拒女", "槽位条目持久化对象资料")

  -- 没有 offer 时再次 giveUp=false -> eOperationWrong
  local f3 = sendRaw(store, SUB.holdAddCS, buildHoldAdd(actor.uid, false))
  local sc3 = decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(f3, SUB.holdAddSC).msg)
  ok(sc3.errCode == E_OPWRONG, "无待挽留对象时加入槽位 -> eOperationWrong(12)")
  ok(#store.family.hold.mates == 1, "错误请求不改槽位数据")

  -- 不存在的角色
  local f4 = sendRaw(store, SUB.holdAddCS, buildHoldAdd(99999, false))
  local sc4 = decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(f4, SUB.holdAddSC).msg)
  ok(sc4.errCode == E_NULL, "不存在的角色挽留加入 -> eErrNullObject(4)")

  -- 买槽位：扣水晶 150（BuyHoldNumSC 仅 buyNum 字段）
  ok(user.crystal == 500, "初始水晶 500")
  local bf, berr = sendRaw(store, SUB.buySlotCS, (function() local r = pbwrap.new("MarryMsg_pb", "BuyHoldNumCS"); r.userId = user.uid; return r end)())
  ok(berr == nil, "BuyHoldNumCS 路由无错误")
  local bsc = decodeMsg("MarryMsg_pb", "BuyHoldNumSC", findFrame(bf, SUB.buySlotSC).msg)
  ok(bsc.buyNum == 1 and store.family.hold.buyNum == 1, "购买槽位成功 buyNum 0->1")
  ok(user.crystal == 350 and user.props[P.USER_PROP_CRYSTAL] == 350, "购买槽位扣 150 水晶")
  ok(brushUserPropFrame(bf, user.uid, P.USER_PROP_CRYSTAL, 350), "购买槽位推送水晶刷属性帧")
  ok(store.family.recommend and store.family.recommend[actor.uid] ~= nil, "既有推荐数据不受买槽影响")
  -- 超上限：不扣水晶、buyNum 不变
  local bf2 = sendRaw(store, SUB.buySlotCS, (function() local r = pbwrap.new("MarryMsg_pb", "BuyHoldNumCS"); r.userId = user.uid; return r end)())
  local bsc2 = decodeMsg("MarryMsg_pb", "BuyHoldNumSC", findFrame(bf2, SUB.buySlotSC).msg)
  ok(bsc2.buyNum == 1 and user.crystal == 350, "超过可购上限 buyNum 保持 1、不重复扣水晶")

  -- 同步：GetMatchMakerInfoCS 推 SyncHoldMateInfo（2012）
  local infoReq = pbwrap.new("MarryMsg_pb", "GetMatchMakerInfoCS"); infoReq.userId = user.uid
  local inf = sendRaw(store, SUB.infoCS, infoReq)
  ok(findFrame(inf, SUB.infoSC) ~= nil, "GetMatchMakerInfoCS 仍回 GetMatchMakerInfoSC")
  local syncF = findFrame(inf, SUB.syncAll)
  ok(syncF ~= nil, "GetMatchMakerInfoCS 同时推送 SyncHoldMateInfo(2012)")
  local sync = syncF and decodeMsg("MarryMsg_pb", "SyncHoldMateInfo", syncF.msg)
  ok(sync and sync.buyNum == 1 and #sync.mateInfo == 1, "SyncHoldMateInfo buyNum=1 且含 1 个槽位 MateInfo")
  ok(sync and sync.mateInfo[1].mateId == mate.uid and sync.mateInfo[1].isSelect == 0, "SyncHoldMateInfo mateInfo 字段正确")

  -- 有槽位数据时心跳补发全量同步
  local hctx = newCtx(store)
  marriage.onHeartbeat(store, hctx)
  ok(findFrame(hctx.frames, SUB.syncAll) ~= nil, "存在二次表白槽位数据时心跳推送 SyncHoldMateInfo")

  -- RemoveHoldMateCS：isSelect=1 时客户端/服务端拒绝（回 mateId=0）
  entry.isSelect = 1
  local rf = sendRaw(store, SUB.holdRemoveCS, (function() local r = pbwrap.new("MarryMsg_pb", "RemoveHoldMateCS"); r.mateId = mate.uid; return r end)())
  local rmsc = decodeMsg("MarryMsg_pb", "RemoveHoldMateSC", findFrame(rf, SUB.holdRemoveSC).msg)
  ok(rmsc.mateId == 0 and #store.family.hold.mates == 1, "等待回信中的槽位(isSelect>0)不可移除（回 mateId=0）")
  entry.isSelect = 0

  -- 存档往返：槽位/buyNum 保持，且可继续二次表白
  local wasSilver = user.silver
  local loaded = reload(store)
  ok(loaded.family.hold.buyNum == 1 and #loaded.family.hold.mates == 1, "存档往返保留 buyNum 与槽位条目")
  ok(loaded.family.hold.mates[1].mateId == mate.uid and loaded.family.hold.mates[1].desc.name == "被拒女", "存档往返保留槽位对象资料")
  ok(loaded.user.crystal == 350 and loaded.actors[mate.uid] ~= nil, "存档往返保留水晶与角色")

  -- 二次表白 SendLoveLetterToHoldMateCS(2017) -> 2018 + ReplyLoveLetterSC(mateFrom=4) + RemoveHoldMateSC
  local hreq = buildHoldLetter(actor.uid, mate.uid)
  local hf, hparsed, hraw = sendWireCompat(loaded, SUB.holdLetterCS, hreq)
  ok(hparsed ~= nil and hparsed.actorUid == actor.uid and hparsed.mateId == mate.uid, "2017 请求经 classmap wire 解析出 actorUid/mateId")
  local hscF = findFrame(hf, SUB.holdLetterSC)
  local hrepF = findFrame(hf, SUB.replyLetterSC)
  local hrmF = findFrame(hf, SUB.holdRemoveSC)
  ok(hscF ~= nil and hrepF ~= nil and hrmF ~= nil, "二次表白推送 SendLoveLetterToHoldMateSC + ReplyLoveLetterSC + RemoveHoldMateSC")
  ok(frameIndex(hf, SUB.holdLetterSC) < frameIndex(hf, SUB.replyLetterSC)
     and frameIndex(hf, SUB.replyLetterSC) < frameIndex(hf, SUB.holdRemoveSC),
     "二次表白帧顺序：结果 SC -> 回信 -> 移除槽位（客户端弹窗/立绘时对象仍在 MarryPart）")
  local hsc = decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", hscF.msg)
  ok(hsc.errCode == OK and hsc.actorUid == actor.uid and hsc.mateId == mate.uid and hsc.refused == 0, "SendLoveLetterToHoldMateSC 字段完整 refused=0")
  local hrep = decodeMsg("MarryMsg_pb", "ReplyLoveLetterSC", hrepF.msg)
  ok(hrep.errCode == OK and #hrep.wedding == 1 and hrep.wedding[1].mateFrom == 4 and hrep.wedding[1].refused == 0,
     "二次表白回信成功 mateFrom=eFromHold(4)")
  ok(hrep.wedding[1].mate.mateId == mate.uid and hrep.wedding[1].actorUid == actor.uid, "二次表白回信携带原对象与发起角色")
  local hrmsc = decodeMsg("MarryMsg_pb", "RemoveHoldMateSC", hrmF.msg)
  ok(hrmsc.mateId == mate.uid and #loaded.family.hold.mates == 0, "二次表白成功后从槽位移除并推 RemoveHoldMateSC")
  ok(loaded.user.silver == wasSilver - M.DEFAULT_SEND_COST, "二次表白扣 SendLoveLetterCost 银币")
  local hletter = loaded.family.letters[loaded.family.letterIndex[tostring(actor.uid) .. ":" .. tostring(mate.uid)]]
  ok(hletter and hletter.status == "replied" and hletter.mateFrom == 4 and hletter.refused == 0, "二次表白情书记录 replied/mateFrom=4")

  -- 接现有婚礼/怀孕/生产链路（在同一份重载存档上）
  local gq = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); gq.actorUid = actor.uid; gq.giftType = 1
  local gf = sendRaw(loaded, SUB.giftCS, gq)
  local gsc = decodeMsg("MarryMsg_pb", "ChooseWeddingGiftSC", findFrame(gf, SUB.giftSC).msg)
  ok(gsc.errCode == OK and loaded.actors[actor.uid].spouseUid == mate.uid and loaded.actors[mate.uid].spouseUid == actor.uid,
     "二次表白完婚后与真实角色绑定配偶")
  ok(loaded.actors[mate.uid].props[P.ACTOR_PROP_MARRY_STATUS] == 8 and #loaded.family.pregnancies == 1,
     "二次表白婚礼自动受孕（女方状态 8/孕期 1 条）")
  local t = loaded.user.worldTime or 25
  local due = loaded.family.pregnancies[1].dueMonth
  loaded.user.worldTime = due
  loaded.user.props[P.USER_PROP_TIME] = due
  local bctx = newCtx(loaded)
  local res = marriage.onHeartbeat(loaded, bctx)
  ok(res.births == 1 and findFrame(bctx.frames, C.pb.Clan and C.pb.Clan.eGotChildNoticeSC or 1201) ~= nil,
     "二次表白婚姻线到月正常生产并推送出生通知")
  ok(loaded.actors[mate.uid].props[P.ACTOR_PROP_MARRY_STATUS] == 9, "产后母亲进入哺乳状态(9)")

  -- 二次表白错误分支（用新存档流程）
  local st2, u2, act2, mate2 = makeRefusedOfferStore()
  -- 先加入槽位
  local addf = sendRaw(st2, SUB.holdAddCS, buildHoldAdd(act2.uid, false))
  ok(decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(addf, SUB.holdAddSC).msg).errCode == OK, "错误分支基线：对象已加入槽位")
  -- 不在槽位中的对象
  local badMate = buildHoldLetter(act2.uid, 123456)
  local bf3 = sendWireCompat(st2, SUB.holdLetterCS, badMate)
  ok(decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", findFrame(bf3, SUB.holdLetterSC).msg).errCode == E_INELIGIBLE,
     "二次表白对象不在槽位 -> eIneligible")
  -- 不存在的角色
  local badActor = buildHoldLetter(99999, mate2.uid)
  local bf4 = sendWireCompat(st2, SUB.holdLetterCS, badActor)
  ok(decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", findFrame(bf4, SUB.holdLetterSC).msg).errCode == E_NULL,
     "二次表白角色不存在 -> eErrNullObject")
  -- 性别不符（女对女）
  local femaleActor = makeActor(st2, "挽留女", { sex = 0, ageMonths = 22 * 12, title = 1 })
  local bf5 = sendWireCompat(st2, SUB.holdLetterCS, buildHoldLetter(femaleActor.uid, mate2.uid))
  ok(decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", findFrame(bf5, SUB.holdLetterSC).msg).errCode == E_INELIGIBLE,
     "二次表白同性 -> eIneligible")
  -- 银币不足
  setSilver(st2, 100)
  local bf6 = sendWireCompat(st2, SUB.holdLetterCS, buildHoldLetter(act2.uid, mate2.uid))
  ok(decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", findFrame(bf6, SUB.holdLetterSC).msg).errCode == E_SILVER,
     "二次表白银币不足 -> eErrNotEnoughSilver(21)")
  ok(#st2.family.hold.mates == 1 and #bf6 == 1, "银币不足不改槽位、只回 1 帧错误 SC、不建情书")
  -- 已婚角色
  setSilver(st2, 50000)
  st2.actors[act2.uid].props[P.ACTOR_PROP_MARRY_STATUS] = 7
  st2.actors[act2.uid].marryStatus = 7
  local bf7 = sendWireCompat(st2, SUB.holdLetterCS, buildHoldLetter(act2.uid, mate2.uid))
  ok(decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", findFrame(bf7, SUB.holdLetterSC).msg).errCode == E_INELIGIBLE,
     "已婚角色二次表白 -> eIneligible")

  -- 移除槽位正常路径与幂等
  local st3, u3, act3, mate3 = makeRefusedOfferStore()
  sendRaw(st3, SUB.holdAddCS, buildHoldAdd(act3.uid, false))
  local rmf = sendRaw(st3, SUB.holdRemoveCS, (function() local r = pbwrap.new("MarryMsg_pb", "RemoveHoldMateCS"); r.mateId = mate3.uid; return r end)())
  local rmsc = decodeMsg("MarryMsg_pb", "RemoveHoldMateSC", findFrame(rmf, SUB.holdRemoveSC).msg)
  ok(rmsc.mateId == mate3.uid and #st3.family.hold.mates == 0, "RemoveHoldMateCS 正常移除槽位")
  local rmf2 = sendRaw(st3, SUB.holdRemoveCS, (function() local r = pbwrap.new("MarryMsg_pb", "RemoveHoldMateCS"); r.mateId = mate3.uid; return r end)())
  local rmsc2 = decodeMsg("MarryMsg_pb", "RemoveHoldMateSC", findFrame(rmf2, SUB.holdRemoveSC).msg)
  ok(rmsc2.mateId == mate3.uid and #st3.family.hold.mates == 0, "RemoveHoldMateCS 重复移除幂等不报错")
end

-- D2 错误分支：槽位已满 / 爵位不足(41) / 买槽位水晶不足 / 旧存档兼容
do
  local store, user, actor, mate = makeRefusedOfferStore({ settings = { holdFreeSlots = 0 } })
  local f = sendRaw(store, SUB.holdAddCS, buildHoldAdd(actor.uid, false))
  local sc = decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(f, SUB.holdAddSC).msg)
  ok(sc.errCode == E_INELIGIBLE and #store.family.hold.mates == 0, "二次表白槽位已满 -> eIneligible 且不加入")
  ok(store.family.hold.offers[tostring(actor.uid)] ~= nil, "槽满失败不清 offer（可购买槽位后再试）")

  local stP, uP, actP, mateP = makeRefusedOfferStore({ settings = { holdCheckPrestige = true }, actorTitle = 1, mateTitle = 3 })
  local fp = sendRaw(stP, SUB.holdAddCS, buildHoldAdd(actP.uid, false))
  local scp = decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(fp, SUB.holdAddSC).msg)
  ok(scp.errCode == E_PRESTIGE and #stP.family.hold.mates == 0, "挽留对象爵位高于角色 -> eErrPrestigeLevelInsufficient(41)")

  -- 买槽位水晶不足：BuyHoldNumSC 无 errCode，回 buyNum 不变且不扣水晶
  local stB, uB = newStore(50000, 100)
  local bb = sendRaw(stB, SUB.buySlotCS, (function() local r = pbwrap.new("MarryMsg_pb", "BuyHoldNumCS"); r.userId = uB.uid; return r end)())
  local bsc = decodeMsg("MarryMsg_pb", "BuyHoldNumSC", findFrame(bb, SUB.buySlotSC).msg)
  ok(bsc.buyNum == 0 and uB.crystal == 100 and stB.family.hold.buyNum == 0, "水晶不足购买槽位回 buyNum=0 不扣水晶")
  ok(#bb == 1, "水晶不足买槽位只回 BuyHoldNumSC 1 帧")

  -- 旧存档兼容：store.family 无 hold 字段
  local old = Store.newGame()
  old.family = { version = 1 }
  local stOld = marriage.ensure(old)
  ok(type(stOld.hold) == "table" and stOld.hold.buyNum == 0 and #stOld.hold.mates == 0 and type(stOld.hold.offers) == "table",
     "旧存档缺 hold 字段时自动补默认空槽位")
end

-- D3 二次表白再次被拒：保留在槽位、isSelect 复位、同步单条
do
  local store, user, actor, mate = makeRefusedOfferStore({ settings = { forceRefuseCode = 1 } })
  local f = sendRaw(store, SUB.holdAddCS, buildHoldAdd(actor.uid, false))
  ok(decodeMsg("MarryMsg_pb", "UpdateHoldMateSC", findFrame(f, SUB.holdAddSC).msg).errCode == OK, "再次被拒场景：先加入槽位")
  store.family.settings.forceRefuse = true
  local hf = sendWireCompat(store, SUB.holdLetterCS, buildHoldLetter(actor.uid, mate.uid))
  local hsc = decodeMsg("MarryMsg_pb", "SendLoveLetterToHoldMateSC", findFrame(hf, SUB.holdLetterSC).msg)
  local rep = decodeMsg("MarryMsg_pb", "ReplyLoveLetterSC", findFrame(hf, SUB.replyLetterSC).msg)
  ok(hsc.errCode == OK and hsc.refused == 1, "二次表白仍被拒 -> SendLoveLetterToHoldMateSC.refused=1")
  ok(rep.errCode == OK and rep.wedding[1].refused == 1 and rep.wedding[1].mateFrom == 4, "二次表白被拒 ReplyLoveLetterSC refused=1/mateFrom=4")
  ok(findFrame(hf, SUB.holdRemoveSC) == nil and #store.family.hold.mates == 1, "二次表白被拒不移除槽位")
  ok(store.family.hold.mates[1].isSelect == 0, "二次表白被拒后 isSelect 复位为 0")
  local sf = findFrame(hf, SUB.syncSingle)
  ok(sf ~= nil and decodeMsg("MarryMsg_pb", "SyncSingleHoldMateInfo", sf.msg).mateInfo.mateId == mate.uid, "二次表白被拒同步槽位单条状态")
end

local code = env.finish("v6 婚配扩展：批量相亲 / 相亲节 / 二次表白槽")
os.exit(code)
