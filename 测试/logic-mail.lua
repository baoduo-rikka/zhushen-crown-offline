-- logic-mail.lua —— 邮件系统（logic/social.lua 的 4000/1001,1002,1003,1008）离线单测
--
-- 覆盖：
--   A. 路由注册（含 LEAD_PATCH 模拟：init.lua 未合并 social.ROUTES 时只有 1001 被动注册）
--   B. 首次打开邮件：自动种入 2 封中文系统邮件；二次打开不重复种；删光后不复活
--   C. MailListSC 字段完整 + wire 可编解码 + 游标分页（page=0 旧邮件 / page=1 新邮件）
--   D. ReadMailCS：合法 id 标已读落盘；重复读幂等；非法/不存在 id 回错误码且不改状态
--   E. TakeMailCS：银币/水晶入账 + ThingBrushPropsMsgSC(uid=user.uid, propID, intValue)
--      幂等（重复领 / 同批重复 id 只发一次）、整批事务（含不支持类型整批拒绝、零发放）、
--      持久化（JSON 往返 + 重新 Store.load 读盘）
--   F. DeleteMailCS：未领取附件拒删、未读无附件拒删、整批校验、已读无附件/已领取真删除并落盘
--   G. 排行榜 / 服务器时间行为不变

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local Store = require "data.store"
local social = require "logic.social"
local thing = require "logic.thing"
local Err = C.pb.Err

local S = C.pb.Social
local CMD = C.cmd.SOCIAL

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. tostring(msg)) end
    return cond and true or false
end
local function eq(actual, expected, msg)
    return ok(actual == expected, string.format("%s（期望 %s，实际 %s）", tostring(msg), tostring(expected), tostring(actual)))
end

--------------------------------------------------------------------------------
-- 路由：模拟 Lead 在 init.lua 的 modules 表加入 "logic.social" 后的效果
--------------------------------------------------------------------------------
local function registerSocialRoutes()
    local router = Logic.router
    for _, r in ipairs(social.ROUTES) do router.on(r[1], r[2], r[3]) end
end

-- 1) 路由：Lead 已在 init.lua modules 加入 "logic.social"；这里再兜底注册一遍（幂等覆盖）
Logic.install()
local router = Logic.router
ok(router.get(CMD, S.eMailList) ~= nil, "init.lua 既有 4000/1001(MailList) 路由仍在")
local registered = {}
for _, name in ipairs({ "eReadMail", "eTakeMail", "eDeleteMail" }) do
    registered[name] = router.get(CMD, S[name]) ~= nil
end
print(string.format("[MAILTEST] 4000/1002,1003,1008 路由已注册=%s/%s/%s",
    tostring(registered.eReadMail), tostring(registered.eTakeMail), tostring(registered.eDeleteMail)))
registerSocialRoutes()
for _, name in ipairs({ "eReadMail", "eTakeMail", "eDeleteMail" }) do
    ok(router.get(CMD, S[name]) ~= nil, "4000/" .. S[name] .. " 路由存在")
end

-- 2) 请求类名解析：init.lua 只能通过 CLASS_OVERRIDE 把 eReadMail/eTakeMail/eDeleteMail 映射到
--    ReadMailCS/TakeMailCS/DeleteMailCS（枚举去 e 后不带 CS 后缀，约定反推不到）。
--    若 Lead 尚未在 init.lua 的 SocialMsg_pb 中加这三行，测试里按同样方式补一个运行时垫片，
--    其余测试全部走真实的 Logic.parseRequest / router / handler / protobuf wire 路径。
local classSimulated = false
if Logic.requestClassName(CMD, S.eReadMail) == nil then
    classSimulated = true
    local orig = Logic.requestClassName
    local extra = { [S.eReadMail] = "ReadMailCS", [S.eTakeMail] = "TakeMailCS", [S.eDeleteMail] = "DeleteMailCS" }
    Logic.requestClassName = function(cmdID, subID)
        local cls = orig(cmdID, subID)
        if cls ~= nil then return cls end
        if cmdID == CMD then return extra[subID] end
        return nil
    end
end
print("[MAILTEST] CLASS_OVERRIDE(eReadMail/eTakeMail/eDeleteMail): " ..
    (classSimulated and "init.lua 尚未登记 → 测试内模拟；生产必须由 Lead 在 init.lua 补 3 行" or "init.lua 已生效"))
eq(Logic.requestClassName(CMD, S.eMailList), "MailListCS", "1001 请求类")
eq(Logic.requestClassName(CMD, S.eReadMail), "ReadMailCS", "1002 请求类")
eq(Logic.requestClassName(CMD, S.eTakeMail), "TakeMailCS", "1003 请求类")
eq(Logic.requestClassName(CMD, S.eDeleteMail), "DeleteMailCS", "1008 请求类")
eq(Logic.requestClassName(CMD, S.eNewMail), nil, "1007 是 S→C，无 CS 请求类")
eq(Logic.requestClassName(CMD, S.eUnReadMail), nil, "1009 是 S→C，无 CS 请求类")
-- 解析器确认能按类名解码请求（wire 级）
do
    local probe = pbwrap.new("SocialMsg_pb", "TakeMailCS"); probe.reserve = 0; probe.id:append(11)
    local parsed = Logic.parseRequest(CMD, S.eTakeMail, pbwrap.encode(probe))
    ok(parsed ~= nil and parsed.id[1] == 11 and #parsed.id == 1, "parseRequest 1003 解出 id[1]=11")
    local probeR = pbwrap.new("SocialMsg_pb", "ReadMailCS"); probeR.id = 22
    local parsedR = Logic.parseRequest(CMD, S.eReadMail, pbwrap.encode(probeR))
    ok(parsedR ~= nil and parsedR.id == 22, "parseRequest 1002 解出 id=22")
end

--------------------------------------------------------------------------------
-- 测试环境：每个 store 独立；dirty 时真落盘到 测试/_sandbox/offline_save.json
--------------------------------------------------------------------------------
local SAVE_PATH = Store.path()
local dirtyCount = 0
local function newStore(silver, crystal)
    Store.reset()
    local st = Store.newGame()
    st.account = { userId = 10001, token = "offline", name = "tester" }
    st.user = nil
    local u = thing.ensureUser(st)
    u.silver = silver or 50000
    u.crystal = crystal or 500
    u.props[C.prop.USER_PROP_SILVER] = u.silver
    u.props[C.prop.USER_PROP_CRYSTAL] = u.crystal
    return st, u
end

local function send(st, sub, reqMsg, rawBytes)
    local raw = rawBytes or pbwrap.encode(reqMsg)
    local frames = Logic.handleFrame("game", CMD, sub, raw, {
        store = st,
        store_dirty = function() dirtyCount = dirtyCount + 1; Store.save(st) end,
    })
    return frames or {}
end

local function frameBySub(frames, cmd, sub)
    local out = {}
    for _, f in ipairs(frames) do
        if f.cmdID == cmd and f.subID == sub then out[#out + 1] = f end
    end
    return out
end

local function decodeMailList(frames)
    local fr = frameBySub(frames, CMD, S.eMailList)
    if #fr == 0 then return nil, frames end
    return pbwrap.decode("SocialMsg_pb", "MailListSC", fr[1].data), frames
end

local function requestList(st, id, page)
    local req = pbwrap.new("SocialMsg_pb", "MailListCS")
    req.id = id; req.page = page
    return decodeMailList(send(st, S.eMailList, req))
end

local function readByWire(st, id)
    local req = pbwrap.new("SocialMsg_pb", "ReadMailCS")
    req.id = id
    local frames = send(st, S.eReadMail, req)
    local fr = frameBySub(frames, CMD, S.eReadMail)[1]
    local sc = fr and pbwrap.decode("SocialMsg_pb", "ReadMailSC", fr.data) or nil
    local unread = {}
    for _, f in ipairs(frameBySub(frames, CMD, S.eUnReadMail)) do
        unread[#unread + 1] = pbwrap.decode("SocialMsg_pb", "UnReadMailSC", f.data)
    end
    return sc, unread, frames
end

local function takeByWire(st, ids)
    local req = pbwrap.new("SocialMsg_pb", "TakeMailCS")
    req.reserve = 0
    for _, id in ipairs(ids) do req.id:append(id) end
    local frames = send(st, S.eTakeMail, req)
    local fr = frameBySub(frames, CMD, S.eTakeMail)[1]
    local sc = fr and pbwrap.decode("SocialMsg_pb", "TakeMailSC", fr.data) or nil
    local brushes = {}
    for _, f in ipairs(frameBySub(frames, C.cmd.THING, C.pb.Thing.eBrushPropsSC)) do
        brushes[#brushes + 1] = pbwrap.decode("ThingMsg_pb", "ThingBrushPropsMsgSC", f.data)
    end
    local unread = {}
    for _, f in ipairs(frameBySub(frames, CMD, S.eUnReadMail)) do
        unread[#unread + 1] = pbwrap.decode("SocialMsg_pb", "UnReadMailSC", f.data)
    end
    return sc, brushes, unread, frames
end

local function deleteByWire(st, ids)
    local req = pbwrap.new("SocialMsg_pb", "DeleteMailCS")
    req.reserve = 0
    for _, id in ipairs(ids) do req.id:append(id) end
    local frames = send(st, S.eDeleteMail, req)
    local fr = frameBySub(frames, CMD, S.eDeleteMail)[1]
    local sc = fr and pbwrap.decode("SocialMsg_pb", "DeleteMailSC", fr.data) or nil
    local unread = {}
    for _, f in ipairs(frameBySub(frames, CMD, S.eUnReadMail)) do
        unread[#unread + 1] = pbwrap.decode("SocialMsg_pb", "UnReadMailSC", f.data)
    end
    return sc, unread, frames
end

local function decodeIds(container)
    local out = {}
    for i = 1, #container do out[i] = container[i] end
    return out
end

local function containsId(sc, id)
    for _, v in ipairs(decodeIds(sc.id)) do if v == id then return true end end
    return false
end

-- st.mail.items 里按 id 找邮件（测试自有实现；social.lua 的 findMail 是 local）
local function mailById(st, id)
    for _, m in ipairs((st.mail and st.mail.items) or {}) do
        if m.id == id then return m end
    end
    return nil
end

local function findWireMail(list, id)
    for _, m in ipairs(list.mails) do if m.id == id then return m end end
    return nil
end

local INT32_MAX = 2147483647

--------------------------------------------------------------------------------
-- B/C. 首次种子 + 列表字段 + protobuf 编码可解码
--------------------------------------------------------------------------------
print("== B/C 首次种子与列表字段 ==")
local st, user = newStore(50000, 500)
local userUid = user.uid
ok(type(userUid) == "number" and userUid > 0, "ensureUser 已分配 user.uid")
ok(st.mail == nil, "新档初始没有 store.mail")

local list, rawFrames = requestList(st, INT32_MAX, 0)
ok(list ~= nil, "首次 MailListCS 返回可解码的 MailListSC bytes")
ok(type(st.mail) == "table" and st.mail.seeded == true, "首次打开后 store.mail 已种入并置 seeded")
eq(#st.mail.items, 2, "种入 2 封邮件")
eq(#list.mails, 2, "MailListSC.mails 返回 2 封")
eq(list.page, 0, "MailListSC.page 回显请求 page=0")
eq(list.newMail, 0, "2 封时没有更多分页 → newMail=0")
ok(rawFrames[1] and rawFrames[1].cmdID == CMD and rawFrames[1].subID == S.eMailList, "首帧为 4000/1001 MailListSC")
-- 首帧种入后应追加 UnReadMailSC{status=1} 供红点
local unreadFrames = frameBySub(rawFrames, CMD, S.eUnReadMail)
eq(#unreadFrames, 1, "首次种信后主动推一帧 UnReadMailSC")
if unreadFrames[1] then
    local um = pbwrap.decode("SocialMsg_pb", "UnReadMailSC", unreadFrames[1].data)
    eq(um.status, 1, "存在未读 → UnReadMailSC.status=1")
end

-- wire 解码成 MailListSC 后逐字段校验
local rawDecoded = pbwrap.decode("SocialMsg_pb", "MailListSC", rawFrames[1].data)
eq(#rawDecoded.mails, 2, "wire 解码 MailListSC 仍有 2 封")
local TIME_PAT = "^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$"
for i, m in ipairs(list.mails) do
    ok(m.id > 0 and m.id < INT32_MAX, "mail[" .. i .. "].id 为正 int32: " .. tostring(m.id))
    eq(m.status, 0, "mail[" .. i .. "].status 新邮件为 0(未读)")
    ok(type(m.sendTime) == "string" and m.sendTime:match(TIME_PAT) ~= nil,
        "mail[" .. i .. "].sendTime 格式 yyyy-mm-dd HH:MM:SS，实际 " .. tostring(m.sendTime))
    local e = m.entity
    ok(e ~= nil, "mail[" .. i .. "].entity 存在")
    eq(e.receiver, 10001, "mail[" .. i .. "].entity.receiver")
    ok(type(e.receiverName) == "string" and #e.receiverName > 0, "receiverName 非空")
    ok(type(e.sender) == "number", "sender 为 int32")
    ok(type(e.senderName) == "string" and #e.senderName > 0, "senderName 非空")
    ok(type(e.title) == "string" and #e.title > 0, "title 非空")
    ok(type(e.content) == "string" and #e.content > 0, "content 非空")
    ok(type(e.loots) == "table" and type(e.rewards) == "table", "loots/rewards 容器存在")
end
-- 服务端每页按 id 从新到旧返回（客户端 MailWnd:uniqueData 会把所有页合并后按 id 升序展示）
ok(list.mails[1].id > list.mails[2].id, "页内按 id 从新到旧：mails[1]=" .. tostring(list.mails[1].id) .. " mails[2]=" .. tostring(list.mails[2].id))
ok(list.mails[2].id == 1 and list.mails[1].id == 2, "首档种入两封：欢迎信 id=1，启程礼 id=2")
local gift, welcome = list.mails[1], list.mails[2]
-- 中文内容（UTF-8 非 ASCII 字节）确实经过 wire 往返
ok(welcome.entity.title:find("欢迎") ~= nil, "欢迎信标题为中文欢迎语，实际 " .. tostring(welcome.entity.title))
ok(welcome.entity.senderName:find("诸神") ~= nil, "发件人为中文，实际 " .. tostring(welcome.entity.senderName))
eq(#welcome.entity.rewards, 0, "欢迎信无附件")
eq(#welcome.entity.loots, 0, "欢迎信 loots 为空")
ok(gift.entity.title:find("启程") ~= nil, "启程礼标题为离线启程礼，实际 " .. tostring(gift.entity.title))
eq(#gift.entity.rewards, 1, "启程礼有 1 个 RewardEntity")
if #gift.entity.rewards == 1 then
    local r = gift.entity.rewards[1]
    eq(r.rewardType, 2, "RewardEntity.rewardType = REWARD_TYPE.SILVER(2)")
    eq(r.count, 1000, "RewardEntity.count = 1000")
    eq(r.id, 0, "RewardEntity.id = 0")
end
local WELCOME_ID, GIFT_ID = welcome.id, gift.id

-- 二次打开不重复种；用解码后的 wire 请求再走一遍
local list2 = requestList(st, INT32_MAX, 0)
eq(#list2.mails, 2, "二次打开仍为 2 封（不重复种）")
eq(#st.mail.items, 2, "store.mail.items 仍为 2")
local rawReq = pbwrap.encode(pbwrap.new("SocialMsg_pb", "MailListCS"))
local list3 = decodeMailList(send(st, S.eMailList, nil, rawReq))
eq(#list3.mails, 2, "id=0,page=0 的 wire 请求也能解码并返回邮件")
-- 乱序 page 值：方向保底 0，page 原样回显
local listP3, _ = requestList(st, INT32_MAX, 3)
eq(listP3.page, 3, "page=3 原样回显")
eq(#listP3.mails, 2, "page=3 按旧方向保底仍返回邮件")
-- req=nil 不崩
local ctxNil = { role = "game", store = st, respond = function() end, store_dirty = function() end }
local okNil = pcall(social.mailListReq, ctxNil, nil)
ok(okNil, "mailListReq(ctx, nil) 不抛异常")

-- 持久化：首次落盘已触发；重新 Store.load 读回 seeded/items
ok(dirtyCount >= 1, "首次种信/回帧已触发 store_dirty")
ok(Store.path() == SAVE_PATH, "存档路径正常")
local reloaded = Store.load()
ok(type(reloaded.mail) == "table" and reloaded.mail.seeded == true, "重新读盘 store.mail.seeded 保留")
eq(#reloaded.mail.items, 2, "重新读盘仍有 2 封")
eq(reloaded.mail.items[2].id, GIFT_ID, "items[2] 为启程礼")
eq(reloaded.mail.items[2].entity.rewards[1].count, 1000, "重新读盘 RewardEntity 数值保留")
eq(reloaded.mail.items[1].entity.title, welcome.entity.title, "重新读盘中文标题保留")
-- 纯内存 JSON 往返（不依赖文件）
local round = Store.decode(Store.encode(st.mail))
eq(round.seeded, true, "JSON 往返 seeded")
eq(#round.items, 2, "JSON 往返 items 仍为数组 2 项")
eq(round.items[2].entity.rewards[1].rewardType, 2, "JSON 往返 rewardType 数值")
-- 模拟重启：用读盘的 store 再开列表 → 仍是同 2 封、不重种
Store.reset()
local stReboot = Store.load()
local lb = requestList(stReboot, INT32_MAX, 0)
eq(#lb.mails, 2, "重启读盘后仍 2 封")
eq(lb.mails[1].id, GIFT_ID, "重启后邮件 id 保持（最新在前）")
local st2 = newStore()
local l21 = requestList(st2, INT32_MAX, 0)
eq(#l21.mails, 2, "另一份新档独立种入 2 封")

--------------------------------------------------------------------------------
-- D. 读信
--------------------------------------------------------------------------------
print("== D ReadMail ==")
local sc, unread = readByWire(st, GIFT_ID)
ok(sc ~= nil, "ReadMailSC 可 wire 解码")
eq(sc and sc.errCode, Err.eErrOK, "合法 id → eErrOK(1)")
eq(sc and sc.id, GIFT_ID, "ReadMailSC.id 回显")
eq(#unread, 1, "标已读后推 1 帧 UnReadMailSC")
eq(unread[1] and unread[1].status, 1, "仍有一封未读 → status=1")
eq(findWireMail(requestList(st, INT32_MAX, 0), GIFT_ID).status, 1, "列表里该邮件 status=1(READ)")
eq(Store.load().mail.items[2].status, 1, "已读状态已落盘")
-- 重复读幂等
local scAgain, unreadAgain = readByWire(st, GIFT_ID)
eq(scAgain and scAgain.errCode, Err.eErrOK, "重复读合法 id 仍回 OK")
eq(#unreadAgain, 0, "无状态变化时不重复推 UnReadMailSC")
eq(Store.load().mail.items[2].status, 1, "重复读后仍为 READ")
-- 非法 id
local scBad, unreadBad = readByWire(st, 99999)
ok(scBad and scBad.errCode ~= Err.eErrOK, "不存在的 id 回错误码，实际 " .. tostring(scBad and scBad.errCode))
eq(scBad and scBad.errCode, Err.eOperationWrong, "不存在 id → eOperationWrong(12)")
eq(scBad and scBad.id, 99999, "错误回包回显 id")
eq(#unreadBad, 0, "错误回包不推未读状态")
local scZero = readByWire(st, 0)
eq(scZero and scZero.errCode, Err.eInvalidNum, "id=0 → eInvalidNum(2)")
local scNeg = readByWire(st, -5)
eq(scNeg and scNeg.errCode, Err.eInvalidNum, "负 id → eInvalidNum(2)")
eq(Store.load().mail.items[1].status, 0, "非法读请求不改任何邮件状态")
-- 读信不改余额
eq(user.silver, 50000, "读信不动银币")
-- req=nil 不崩
ok(pcall(social.readMailReq, ctxNil, nil), "readMailReq(ctx, nil) 不抛异常")

--------------------------------------------------------------------------------
-- E. 领奖：银币入账 + Thing 帧 + 幂等 + 事务
--------------------------------------------------------------------------------
print("== E TakeMail ==")
local tsc, brushes, tunread, tframes = takeByWire(st, { GIFT_ID })
ok(tsc ~= nil, "TakeMailSC 可 wire 解码")
eq(tsc and tsc.errCode, Err.eErrOK, "领取启程礼 → eErrOK")
eq(tsc and decodeIds(tsc.id)[1], GIFT_ID, "TakeMailSC.id 回显")
eq(#decodeIds(tsc.id), 1, "TakeMailSC.id 去重后 1 个")
eq(user.silver, 51000, "银币 50000 → 51000 只加一次")
eq(user.props[C.prop.USER_PROP_SILVER], 51000, "user.props[USER_PROP_SILVER] 同步 51000")
eq(Store.load().user.silver, 51000, "银币入账已落盘")
eq(Store.load().user.props[tostring(C.prop.USER_PROP_SILVER)] or Store.load().user.props[C.prop.USER_PROP_SILVER], 51000, "props[银币] 同步落盘")
eq(#brushes, 1, "推 1 帧 ThingBrushPropsMsgSC")
if brushes[1] then
    local b = brushes[1]
    eq(b.uid, userUid, "ThingBrushPropsMsgSC.uid 必须是 user.uid")
    eq(#b.propID, 1, "1 个属性")
    eq(b.propID[1], C.prop.USER_PROP_SILVER, "propID[1]=USER_PROP_SILVER")
    eq(b.intValue[1], 51000, "intValue[1]=51000")
end
eq(#tunread, 1, "领取后推 1 帧 UnReadMailSC")
eq(tunread[1] and tunread[1].status, 1, "GIFT 已领但 WELCOME 仍未读 → UnReadMailSC.status=1")
eq(findWireMail(requestList(st, INT32_MAX, 0), GIFT_ID).status, 2, "列表里 status=2(TAKE)")
-- 标题等字段仍在
local mAfter = findWireMail(requestList(st, INT32_MAX, 0), GIFT_ID)
eq(mAfter.entity.rewards[1].count, 1000, "领取后附件仍展示（灰显由 status 控制）")

-- 幂等：单封重复领
local silverBefore = user.silver
local tsc2, brushes2, tunread2, tframes2 = takeByWire(st, { GIFT_ID })
eq(tsc2 and tsc2.errCode, Err.eErrOK, "重复领取同一封 → 幂等 OK")
eq(tsc2 and decodeIds(tsc2.id)[1], GIFT_ID, "重复领取回显 id")
eq(user.silver, silverBefore, "重复领取银币不再增加")
eq(#brushes2, 0, "重复领取不再推 ThingBrushPropsMsgSC")
eq(#tunread2, 0, "重复领取无状态变化不推未读帧")
eq(#tframes2, 1, "重复领取只回 TakeMailSC 一帧")
ok(tframes2[1] and tframes2[1].cmdID == CMD and tframes2[1].subID == S.eTakeMail, "重复领取唯一帧是成功 TakeMailSC（客户端据此标 TAKE）")
-- 幂等：同批重复 id
social.appendMail(st, { title = "测试-银币250", senderName = "测试", rewards = { { rewardType = 2, id = 0, count = 250 } } })
local EXTRA_SILVER_ID = st.mail.items[#st.mail.items].id
local tsc3, brushes3 = takeByWire(st, { EXTRA_SILVER_ID, EXTRA_SILVER_ID })
eq(tsc3 and tsc3.errCode, Err.eErrOK, "同批重复 id → OK")
eq(user.silver, silverBefore + 250, "同批重复 id 只发一次 250")
eq(#decodeIds(tsc3.id), 1, "同批重复 id 回显去重为 1 个")
eq(#brushes3, 1, "合并为一帧资源刷新")
eq(brushes3[1] and brushes3[1].intValue[1], 51250, "刷新帧为最终余额 51250")

-- 水晶奖励
social.appendMail(st, { title = "测试-水晶30", senderName = "测试", rewards = { { rewardType = 3, id = 0, count = 30 } } })
local CRYSTAL_ID = st.mail.items[#st.mail.items].id
local tscC, brushesC = takeByWire(st, { CRYSTAL_ID })
eq(tscC and tscC.errCode, Err.eErrOK, "水晶奖励可领取")
eq(user.crystal, 530, "水晶 500 → 530")
eq(#brushesC, 1, "水晶推 1 帧资源刷新")
if brushesC[1] then
    eq(brushesC[1].propID[1], C.prop.USER_PROP_CRYSTAL, "propID=USER_PROP_CRYSTAL")
    eq(brushesC[1].intValue[1], 530, "intValue=530")
end
eq(user.silver, 51250, "领水晶不影响银币")

-- 事务失败：不支持类型（GOODS=4 / loots）+ 合法银币同一批 → 整批拒绝、零发放
local silverNow = user.silver
social.appendMail(st, { title = "测试-银币500-混合批次", senderName = "测试", rewards = { { rewardType = 2, id = 0, count = 500 } } })
local BATCH_OK_ID = st.mail.items[#st.mail.items].id
social.appendMail(st, { title = "测试-未支持类型GOODS", senderName = "测试", rewards = { { rewardType = 4, id = 10001, count = 1 }, { rewardType = 2, id = 0, count = 999 } } })
local GOODS_ID = st.mail.items[#st.mail.items].id
social.appendMail(st, { title = "测试-仅loots", senderName = "测试", loots = { 36001 } })
local LOOTS_ID = st.mail.items[#st.mail.items].id
social.appendMail(st, { title = "测试-负数奖励", senderName = "测试", rewards = { { rewardType = 2, id = 0, count = -100 } } })
local NEG_ID = st.mail.items[#st.mail.items].id

local function statusOf(id)
    for _, m in ipairs(st.mail.items) do if m.id == id then return m.status end end
    return nil
end
local function takeExpectFail(ids, expectedCode, label)
    local before = user.silver
    local beforeC = user.crystal
    local scF, brF, unF, allF = takeByWire(st, ids)
    ok(scF and scF.errCode == expectedCode, label .. " → 错误码 " .. tostring(expectedCode) .. "，实际 " .. tostring(scF and scF.errCode))
    eq(user.silver, before, label .. "：银币不变")
    eq(user.crystal, beforeC, label .. "：水晶不变")
    eq(#brF, 0, label .. "：不推资源帧")
    return scF, allF
end
takeExpectFail({ BATCH_OK_ID, GOODS_ID }, Err.eOperationWrong, "混合批次含 GOODS 类型")
eq(statusOf(BATCH_OK_ID), 0, "混合批次失败后合法银币邮件仍未领取")
eq(statusOf(GOODS_ID), 0, "混合批次失败后 GOODS 邮件仍未领取")
takeExpectFail({ GOODS_ID }, Err.eOperationWrong, "仅GOODS类型")
takeExpectFail({ LOOTS_ID }, Err.eOperationWrong, "仅loots字段")
takeExpectFail({ NEG_ID }, Err.eOperationWrong, "奖励数量为负")
takeExpectFail({ BATCH_OK_ID, 99999 }, Err.eOperationWrong, "含不存在 id")
eq(statusOf(BATCH_OK_ID), 0, "含不存在 id 失败后合法邮件仍未领取")
takeExpectFail({ WELCOME_ID }, Err.eOperationWrong, "无附件邮件不可领取")
eq(statusOf(WELCOME_ID), 0, "无附件邮件领取失败后仍保持未读")

-- 混合「已领取(GIFT)+未领取(BATCH_OK)」→ 应为 OK，只发 BATCH_OK 的 500
local beforeMix = user.silver
local scMix, brMix = takeByWire(st, { GIFT_ID, BATCH_OK_ID })
eq(scMix and scMix.errCode, Err.eErrOK, "已领取+未领取混合批次 → OK")
eq(user.silver, beforeMix + 500, "只发未领取那封的 500")
eq(#brMix, 1, "只推 1 帧资源刷新")
eq(statusOf(BATCH_OK_ID), 2, "BATCH_OK 标记 TAKE")
eq(statusOf(GIFT_ID), 2, "已领取邮件保持 TAKE")

-- 非法请求
local scEmpty = pbwrap.new("SocialMsg_pb", "TakeMailCS")
local frEmpty = frameBySub(send(st, S.eTakeMail, scEmpty), CMD, S.eTakeMail)[1]
local decEmpty = frEmpty and pbwrap.decode("SocialMsg_pb", "TakeMailSC", frEmpty.data)
eq(decEmpty and decEmpty.errCode, Err.eInvalidNum, "空 id 列表 → eInvalidNum(2)")
local scZeroTake = pbwrap.new("SocialMsg_pb", "TakeMailCS")
scZeroTake.id:append(0); scZeroTake.id:append(GOODS_ID)
local frZT = frameBySub(send(st, S.eTakeMail, scZeroTake), CMD, S.eTakeMail)[1]
local decZT = frZT and pbwrap.decode("SocialMsg_pb", "TakeMailSC", frZT.data)
eq(decZT and decZT.errCode, Err.eInvalidNum, "含 id=0 → eInvalidNum(2)")
ok(pcall(social.takeMailReq, ctxNil, nil), "takeMailReq(ctx, nil) 不抛异常")
-- 全部已领取 → 幂等 OK 无帧无入账
local sbAll = user.silver
local scAllTaken, brAll = takeByWire(st, { GIFT_ID, BATCH_OK_ID })
eq(scAllTaken and scAllTaken.errCode, Err.eErrOK, "整批均已领取 → OK")
eq(user.silver, sbAll, "整批均已领取不再发钱")
eq(#brAll, 0, "整批均已领取不发资源帧")

--------------------------------------------------------------------------------
-- F. 删除
--------------------------------------------------------------------------------
print("== F DeleteMail ==")
-- 未读无附件（WELCOME）不可删
local dsc1, _ = deleteByWire(st, { WELCOME_ID })
eq(dsc1 and dsc1.errCode, Err.eOperationWrong, "未读无附件邮件不可删")
ok(statusOf(WELCOME_ID) ~= nil, "拒删后邮件仍在")
-- 读过欢迎信（无附件）：标 READ 并落盘，之后才满足「已读无附件可删」
local scW, unreadW = readByWire(st, WELCOME_ID)
eq(scW and scW.errCode, Err.eErrOK, "读取欢迎信 → OK")
eq(scW and scW.id, WELCOME_ID, "欢迎信回显 id")
eq(statusOf(WELCOME_ID), 1, "欢迎信已读 status=1")
eq(unreadW[1] and unreadW[1].status, 1, "仍有其它未读 → UnReadMailSC.status=1")
eq(Store.load().mail.items[1].status, 1, "欢迎信已读状态已落盘")
-- 已读无附件可删（单独验证一次，后面再种一封用于最终混合删除）
social.appendMail(st, { title = "测试-已读无附件待删", senderName = "测试", status = 1 })
local DEL_PLAIN_ID = st.mail.items[#st.mail.items].id
local dPlain = deleteByWire(st, { DEL_PLAIN_ID })
eq(dPlain and dPlain.errCode, Err.eErrOK, "已读无附件邮件可删 → OK")
ok(mailById(st, DEL_PLAIN_ID) == nil, "已读无附件邮件已从内存删除")
ok(mailById(Store.load(), DEL_PLAIN_ID) == nil, "已读无附件邮件删除已落盘")
-- 已领取附件邮件可删
social.appendMail(st, { title = "测试-已领取待删", senderName = "测试", rewards = { { rewardType = 2, id = 0, count = 1 } }, status = 2 })
local DEL_TAKEN_ID = st.mail.items[#st.mail.items].id
local dTaken = deleteByWire(st, { DEL_TAKEN_ID })
eq(dTaken and dTaken.errCode, Err.eErrOK, "已领取附件邮件可删 → OK")
ok(mailById(st, DEL_TAKEN_ID) == nil, "已领取附件邮件已从内存删除")
-- 带附件未领取（先造两封新的）：混合批次含合法可删 + 未领取附件 → 整批拒绝
social.appendMail(st, { title = "测试-待删已领取", senderName = "测试", rewards = { { rewardType = 2, id = 0, count = 1 } }, status = 2 })
local DEL_OK_ID = st.mail.items[#st.mail.items].id
social.appendMail(st, { title = "测试-未领取附件", senderName = "测试", rewards = { { rewardType = 2, id = 0, count = 8888 } } })
local UNCLAIMED_ID = st.mail.items[#st.mail.items].id
local dsc2 = deleteByWire(st, { DEL_OK_ID, UNCLAIMED_ID })
eq(dsc2 and dsc2.errCode, Err.eOperationWrong, "含未领取附件整批拒删")
ok(statusOf(DEL_OK_ID) ~= nil, "混合拒删后合法邮件未被删")
local dsc3 = deleteByWire(st, { UNCLAIMED_ID })
eq(dsc3 and dsc3.errCode, Err.eOperationWrong, "未领取附件邮件不可删")
eq(mailById(st, UNCLAIMED_ID) ~= nil, true, "未领取附件邮件仍在 st.mail")
-- 非法 / 不存在 id
local dscZero = deleteByWire(st, { 0 })
eq(dscZero and dscZero.errCode, Err.eInvalidNum, "删除 id=0 → eInvalidNum(2)")
local dscBad = deleteByWire(st, { 88888 })
eq(dscBad and dscBad.errCode, Err.eOperationWrong, "删除不存在 id → eOperationWrong(12)")
local dreqEmpty = pbwrap.new("SocialMsg_pb", "DeleteMailCS")
local dfrE = frameBySub(send(st, S.eDeleteMail, dreqEmpty), CMD, S.eDeleteMail)[1]
eq(dfrE and pbwrap.decode("SocialMsg_pb", "DeleteMailSC", dfrE.data).errCode, Err.eInvalidNum, "删除空列表 → eInvalidNum(2)")
ok(pcall(social.deleteMailReq, ctxNil, nil), "deleteMailReq(ctx, nil) 不抛异常")

-- 无附件已读欢迎信真删除 + 已领取附件信真删除
local delCountBefore = #st.mail.items
local dsc4, dunread = deleteByWire(st, { WELCOME_ID, GIFT_ID })
ok(dsc4 ~= nil, "DeleteMailSC 可 wire 解码")
eq(dsc4 and dsc4.errCode, Err.eErrOK, "删除已读无附件 + 已领取附件 → OK")
local dIds = decodeIds(dsc4.id)
eq(#dIds, 2, "回显 2 个删除 id")
eq(dIds[1], WELCOME_ID, "回显顺序保持")
eq(dIds[2], GIFT_ID, "回显第 2 个")
eq(#st.mail.items, delCountBefore - 2, "store.mail.items 真删除 2 封")
ok(mailById(st, WELCOME_ID) == nil and mailById(st, GIFT_ID) == nil, "已删邮件不在内存存档")
eq(#dunread, 1, "删除后推 UnReadMailSC")
eq(dunread[1] and dunread[1].status, 1, "仍有未读（GOODS/LOOTS/NEG/UNCLAIMED）→ status=1")
local reloadedDel = Store.load()
eq(#reloadedDel.mail.items, delCountBefore - 2, "真删除已落盘（重新读盘数量一致）")
for _, m in ipairs(reloadedDel.mail.items) do
    ok(m.id ~= WELCOME_ID and m.id ~= GIFT_ID, "读盘后不含已删 id " .. tostring(m.id))
end
-- 再删同一 id → 不存在报错
local dsc5 = deleteByWire(st, { GIFT_ID })
eq(dsc5 and dsc5.errCode, Err.eOperationWrong, "重复删除→邮件不存在，回 eOperationWrong")

-- 删光不影响 seeded：不复活
local st3, u3 = newStore()
local l3 = requestList(st3, INT32_MAX, 0)
eq(#l3.mails, 2, "st3 首次种入 2 封")
readByWire(st3, l3.mails[1].id); readByWire(st3, l3.mails[2].id)
-- l3.mails[1]=启程礼（银币附件）：须先领取才能删
local t3 = takeByWire(st3, { l3.mails[1].id })
eq(t3 and t3.errCode, Err.eErrOK, "st3 先领取启程礼(1000银币) OK")
eq(u3.silver, 51000, "st3 余额 50000+1000=51000")
local d3 = deleteByWire(st3, { l3.mails[1].id, l3.mails[2].id })
eq(d3 and d3.errCode, Err.eErrOK, "st3 删除全部已读邮件 OK")
eq(#st3.mail.items, 0, "st3 邮件清空")
local l3b = requestList(st3, INT32_MAX, 0)
eq(#l3b.mails, 0, "删光后再打开不会重新种入")
eq(l3b.newMail, 0, "空列表 newMail=0")
eq(l3b.page, 0, "空列表 page 回显")
local unreadEmpty = frameBySub(send(st3, S.eMailList, nil, pbwrap.encode(pbwrap.new("SocialMsg_pb", "MailListCS"))), CMD, S.eUnReadMail)
eq(#unreadEmpty, 0, "无新种入时列表请求不再推未读帧")
-- 删光后 UnReadMailSC 应为 0：再读一封不存在 → 不推；用 loginFrames 验证纯读统计
eq(social.buildUnreadSC(st3).status, 0, "清空后 buildUnreadSC.status=0")
eq(social.loginFrames(st3)[1].subID, S.eUnReadMail, "loginFrames 返回 UnReadMailSC")
local stNoSeed
do local s = newStore(); stNoSeed = s end
eq(social.loginFrames(stNoSeed)[1].msg.status, 0, "未打开过邮件的新档：loginFrames status=0 且不种信")
ok(stNoSeed.mail == nil, "loginFrames 不修改存档（未种信）")

-- 老存档兼容：已有 items 但没有 seeded 标记 → 不重复发
do
    local stOld = newStore()
    stOld.mail = { nextId = 5, items = { { id = 4, status = 1, sendTime = "2026-01-01 00:00:00", entity = { receiver = 10001, receiverName = "x", sender = 0, senderName = "旧", title = "旧邮件", content = "c", loots = {}, rewards = {} } } } }
    local lo = requestList(stOld, INT32_MAX, 0)
    eq(#lo.mails, 1, "老存档已有邮件不再种入")
    eq(lo.mails[1].id, 4, "老存档邮件原样返回")
    eq(stOld.mail.seeded, true, "老存档被标记 seeded")
    local oldNew = social.appendMail(stOld, { title = "新增", senderName = "测试" })
    eq(oldNew.id, 5, "老存档 nextId 衔接且避开已有 id")
end

--------------------------------------------------------------------------------
-- E2. 分页（游标 id + page 方向）
--------------------------------------------------------------------------------
print("== E2 分页 ==")
local stP = newStore()
requestList(stP, INT32_MAX, 0)  -- 种 2 封：id 1,2
for i = 1, 23 do social.appendMail(stP, { title = "分页测试" .. i, senderName = "测试" }) end
eq(#stP.mail.items, 25, "共 25 封用于分页")
-- page=0 首页（最新）
local p1 = requestList(stP, INT32_MAX, 0)
eq(#p1.mails, 10, "第 1 页 10 条")
eq(p1.newMail, 1, "还有更多旧邮件 → newMail=1")
eq(p1.mails[1].id, 25, "首页第 1 条为最新 id 25")
eq(p1.mails[10].id, 16, "首页最后 1 条为 id 16")
for i = 2, #p1.mails do ok(p1.mails[i - 1].id > p1.mails[i].id, "旧方向页内 id 递减") end
-- page=0 第二页：id = 当前最小 id (16) → 15..6
local p2 = requestList(stP, p1.mails[10].id, 0)
eq(#p2.mails, 10, "第 2 页 10 条")
eq(p2.newMail, 1, "还有第 3 页 → newMail=1")
eq(p2.mails[1].id, 15, "第 2 页首条 id 15")
eq(p2.mails[10].id, 6, "第 2 页末条 id 6")
eq(p2.page, 0, "第 2 页 page 回显 0")
-- page=0 第三页：id=6 → 5..1，共 5 条，无更多
local p3 = requestList(stP, p2.mails[10].id, 0)
eq(#p3.mails, 5, "第 3 页 5 条")
eq(p3.newMail, 0, "没有更多旧邮件 → newMail=0")
eq(p3.mails[1].id, 5, "第 3 页首条 id 5")
eq(p3.mails[5].id, 1, "第 3 页末条 id 1")
-- 无更旧邮件
local p4 = requestList(stP, 1, 0)
eq(#p4.mails, 0, "最旧之后 → 空页")
eq(p4.newMail, 0, "空页 newMail=0")
-- page=1 新方向：id = 第 3 页最大 id(5) → 应返回 6..15（从游标往新取最近 10 条，升序）
local n1 = requestList(stP, p3.mails[1].id, 1)
eq(#n1.mails, 10, "新方向第 1 页 10 条")
eq(n1.newMail, 1, "新方向还有更近邮件 → newMail=1")
eq(n1.mails[1].id, 6, "新方向页内升序：首条 id 6")
eq(n1.mails[10].id, 15, "新方向页末条 id 15")
eq(n1.page, 1, "page=1 回显")
-- page=1 从 max(当前已取)=15 → 16..25
local n2 = requestList(stP, n1.mails[10].id, 1)
eq(#n2.mails, 10, "新方向第 2 页 10 条")
eq(n2.newMail, 0, "已到最新 → newMail=0")
eq(n2.mails[1].id, 16, "新方向第 2 页首条 16")
eq(n2.mails[10].id, 25, "新方向第 2 页末条 25")
-- page=1 游标已最新 → 空
local n3 = requestList(stP, 25, 1)
eq(#n3.mails, 0, "最新之后新方向为空")
eq(n3.newMail, 0, "空页 newMail=0")
-- 三页合并无重复且覆盖 1..25
local seenIds, allCovered = {}, true
for _, pg in ipairs({ p1, p2, p3 }) do
    for _, m in ipairs(pg.mails) do
        if seenIds[m.id] then allCovered = false end
        seenIds[m.id] = true
    end
end
for id = 1, 25 do if not seenIds[id] then allCovered = false end end
ok(allCovered, "三页合并无重复且覆盖全部 25 封")
-- 分页只读不种/不删
eq(#stP.mail.items, 25, "分页请求不增删邮件")
-- 分页响应 protobuf 可解码（取 raw wire 再解码比对）
local rawP1 = send(stP, S.eMailList, nil, pbwrap.encode((function() local q = pbwrap.new("SocialMsg_pb", "MailListCS"); q.id = INT32_MAX; q.page = 0; return q end)()))
local decP1 = pbwrap.decode("SocialMsg_pb", "MailListSC", rawP1[1].data)
eq(#decP1.mails, 10, "wire 往返分页 10 条")
eq(decP1.newMail, 1, "wire 往返 newMail=1")
eq(decP1.mails[1].id, 25, "wire 往返首条 id 25")

--------------------------------------------------------------------------------
-- G. 既有行为：排行榜 / 服务器时间不变
--------------------------------------------------------------------------------
print("== G 既有路由 ==")
local stG, uG = newStore(50000)
uG.leagueName = "自由佣兵团"
local rankReq = pbwrap.new("SocialMsg_pb", "GetRankListCS")
rankReq.version = 0; rankReq.userid = 10001; rankReq.rankType = social.RANK.RICH
local framesG = send(stG, S.eReqGetRankList, rankReq)
local rankFr = frameBySub(framesG, CMD, S.eGetRankListRet)[1]
ok(rankFr ~= nil, "排行榜仍注册并回 eGetRankListRet")
if rankFr then
    local rm = pbwrap.decode("SocialMsg_pb", "GetRankListSC", rankFr.data)
    eq(rm.rankType, social.RANK.RICH, "rankType 回显")
    eq(rm.rank, 1, "rank=1")
    eq(rm.value, 50000, "value=银币")
    eq(rm.totalNum, 1, "totalNum=1")
    eq(rm.items[1].name, "自由佣兵团", "RankItem.name")
end
local framesT = send(stG, S.eGetServerTimeCS, pbwrap.new("SocialMsg_pb", "GetServerTimeCS"))
local timeFr = frameBySub(framesT, CMD, S.eGetServerTimeSC)[1]
ok(timeFr ~= nil, "服务器时间仍注册并回 eGetServerTimeSC")
if timeFr then
    local tm = pbwrap.decode("SocialMsg_pb", "GetServerTimeSC", timeFr.data)
    ok(tm.serverTime:match(TIME_PAT) ~= nil, "serverTime 格式不变: " .. tostring(tm.serverTime))
end
-- 排行榜请求不会种邮件
ok(stG.mail == nil, "排行榜/时间请求不触碰 store.mail")

--------------------------------------------------------------------------------
-- H. 协议常量 / 纯函数导出
--------------------------------------------------------------------------------
print("== H 常量与纯函数 ==")
eq(S.eMailList, 1001, "eMailList=1001")
eq(S.eReadMail, 1002, "eReadMail=1002")
eq(S.eTakeMail, 1003, "eTakeMail=1003")
eq(S.eNewMail, 1007, "eNewMail=1007")
eq(S.eDeleteMail, 1008, "eDeleteMail=1008")
eq(S.eUnReadMail, 1009, "eUnReadMail=1009")
eq(Err.eErrOK, 1, "eErrOK=1")
eq(Err.eInvalidNum, 2, "eInvalidNum=2")
eq(Err.eOperationWrong, 12, "eOperationWrong=12")
eq(#social.ROUTES, 4, "social.ROUTES 导出 4 条（1001/1002/1003/1008）")
for _, r in ipairs(social.ROUTES) do ok(type(r[3]) == "function", "social.ROUTES handler 为函数") end
eq(social.MAIL.PAGE_SIZE, 10, "每页 10 条")
-- 独立纯构造：buildMailListSC(store, req) 不依赖 ctx
local pureStore = newStore()
local pureReq = pbwrap.new("SocialMsg_pb", "MailListCS"); pureReq.id = INT32_MAX; pureReq.page = 0
local pureMsg = social.buildMailListSC(pureStore, pureReq)
eq(#pureMsg.mails, 2, "buildMailListSC(store,req) 纯函数可用且会种子")
local wireRobust = pbwrap.encode(pureMsg)
eq(type(wireRobust), "string", "序列化成功")

print(string.format("logic-mail: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
