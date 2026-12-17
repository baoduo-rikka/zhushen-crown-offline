-- logic-social.lua —— 社交模块（logic/social.lua）离线单测
--
-- 覆盖点（对应 merc4.png 的排行榜转圈）：
--   1. GetRankListCS 必须经 CLASS_OVERRIDE 解析成 GetRankListCS（否则 rankType 丢失）
--   2. 回包 subID 是 eGetRankListRet(1006)，且 rankType 原样回显（MercenaryWnd:594-598 靠它索引）
--   3. items 每条的 name/userid/value 都是 required，必须齐全
--   4. 邮件 MailListCS 与 MailListSC 共用 subID 1001，page 必须回显；
--      v4 起邮件不再是空占位：首次打开自动种入 2 封系统邮件（欢迎信 + 带银币附件的启程礼），
--      更完整的读/领/删/分页/幂等/落盘用例见 测试/logic-mail.lua
--   5. 服务器时间必须是非空字符串

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local social = require "logic.social"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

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

-- 用全新存档（不读 _sandbox/offline_save.json 残留）：否则前一个 logic-mail 测试落盘的
-- 已种信存档会让这里的「首次打开种信」走成二次打开，导致 UnReadMailSC 不推送。
store_mod.reset()
local store = store_mod.newGame()
store_mod.setCurrent(store)
store.account = { userId = 10001 }
store.user = nil
local user = require("logic.thing").ensureUser(store)
user.leagueName = "自由佣兵团"
user.silver = 50000
user.props[C.prop.USER_PROP_LEAGUEFLAG] = 1

-- 1) 请求类名解析
local cls = Logic.requestClassName(C.cmd.SOCIAL, C.pb.Social.eReqGetRankList)
ok(cls == "GetRankListCS", "eReqGetRankList 必须解析成 GetRankListCS，实际 " .. tostring(cls))
local mcls = Logic.requestClassName(C.cmd.SOCIAL, C.pb.Social.eMailList)
ok(mcls == "MailListCS", "eMailList 必须解析成 MailListCS，实际 " .. tostring(mcls))

-- 2) 排行榜：RICH(4) 走银币
local ctx = newCtx(store)
local req = pbwrap.new("SocialMsg_pb", "GetRankListCS")
req.version = 0
req.userid = 10001
req.rankType = social.RANK.RICH
social.getRankListReq(ctx, req)

local rankFrame
for _, f in ipairs(ctx.frames) do
    if f.cmd == C.cmd.SOCIAL and f.sub == C.pb.Social.eGetRankListRet then rankFrame = f end
end
ok(rankFrame ~= nil, "必须回 eGetRankListRet(1006)")
if rankFrame then
    local m = rankFrame.msg
    ok(m.rankType == social.RANK.RICH, "rankType 必须原样回显（MercenaryWnd 用它做索引）")
    ok(m.rank == 1, "自己是第 1 名")
    ok(m.value == 50000, "RICH 榜的值取银币，实际 " .. tostring(m.value))
    ok(m.totalNum == 1, "totalNum = 1")
    ok(#m.items == 1, "items 必须 1 条")
    if #m.items == 1 then
        local it = m.items[1]
        ok(it.name == "自由佣兵团", "RankItem.name 必填，实际 " .. tostring(it.name))
        ok(it.userid == 10001, "RankItem.userid 必填")
        ok(it.value == 50000, "RankItem.value 与列表值一致")
    end
end

-- 3) req=nil（解析失败）不能抛异常，且 rankType 回 0
local ctxNil = newCtx(store)
local okCall = pcall(social.getRankListReq, ctxNil, nil)
ok(okCall, "req=nil 时 handler 不能抛异常")

-- 4) 邮件（v4 真实邮件闭环：首次打开种入系统邮件；分页字段语义见 logic-mail.lua）
local ctxMail = newCtx(store)
local mreq = pbwrap.new("SocialMsg_pb", "MailListCS")
mreq.id = 0
mreq.page = 3
social.mailListReq(ctxMail, mreq)
local mailFrame = ctxMail.frames[1]
ok(mailFrame and mailFrame.sub == C.pb.Social.eMailList, "邮件回包 subID 必须是 eMailList(1001)")
ok(mailFrame and mailFrame.msg.page == 3, "MailListSC.page 必须回显请求页")
ok(mailFrame and mailFrame.msg.newMail == 0, "离线版 newMail 仅表「还有下一页」，2 封时 newMail=0")
ok(mailFrame and #mailFrame.msg.mails == 2, "首次打开自动种入 2 封系统邮件，实际 " .. tostring(mailFrame and #mailFrame.msg.mails))
if mailFrame and #mailFrame.msg.mails == 2 then
    local newest, oldest = mailFrame.msg.mails[1], mailFrame.msg.mails[2]
    ok(newest.id > oldest.id and oldest.id > 0, "页内按 id 从新到旧返回")
    ok(type(oldest.entity.title) == "string" and oldest.entity.title:find("欢迎") ~= nil,
        "最旧一封是中文欢迎信，实际 " .. tostring(oldest.entity.title))
    ok(type(newest.entity.title) == "string" and newest.entity.title:find("启程") ~= nil,
        "最新一封是离线启程礼，实际 " .. tostring(newest.entity.title))
    ok(newest.status == 0 and oldest.status == 0, "新种入邮件均为未读(status=0)")
    local rw = newest.entity.rewards
    ok(#rw == 1 and rw[1].rewardType == 2 and rw[1].count == 1000,
        "启程礼带 1 个银币 RewardEntity(rewardType=2,count=1000)")
    ok(type(oldest.sendTime) == "string" and oldest.sendTime:match("^%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d$") ~= nil,
        "sendTime 格式 yyyy-mm-dd HH:MM:SS，实际 " .. tostring(oldest.sendTime))
end
-- 种入后追加的 UnReadMailSC{status=1} 让地图红点亮起
local unreadFrame = ctxMail.frames[2]
ok(unreadFrame and unreadFrame.sub == C.pb.Social.eUnReadMail and unreadFrame.msg.status == 1,
    "首次种信后推 UnReadMailSC{status=1}")
-- 再打开一次不重复种
local ctxMail2 = newCtx(store)
local mreq2 = pbwrap.new("SocialMsg_pb", "MailListCS")
mreq2.id = 2147483647
mreq2.page = 0
social.mailListReq(ctxMail2, mreq2)
local lastFrame = ctxMail2.frames[1]
ok(lastFrame and #lastFrame.msg.mails == 2, "二次打开仍为 2 封（不重复种入）")
ok(lastFrame and lastFrame.msg.page == 0 and lastFrame.msg.newMail == 0, "首页 page=0 回显，2 封时无更多页")
-- 旧单测里的 page=3 属非法方向值：只回显、方向按旧邮件保底；不得报错
ok(mailFrame and #mailFrame.msg.mails == 2, "page=3 属非 0/1 保底值，仅回显不清空邮件")

-- 5) 服务器时间
local ctxTime = newCtx(store)
social.getServerTimeReq(ctxTime, nil)
local tf = ctxTime.frames[1]
ok(tf and tf.sub == C.pb.Social.eGetServerTimeSC, "时间回包 subID 必须是 3002")
ok(tf and type(tf.msg.serverTime) == "string" and #tf.msg.serverTime >= 10,
    "serverTime 必须是非空字符串，实际 " .. tostring(tf and tf.msg.serverTime))

print(string.format("logic-social: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
