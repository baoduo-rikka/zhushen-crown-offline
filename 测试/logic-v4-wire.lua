-- logic-v4-wire.lua —— 新版协议真实 wire 解析与路由回归
local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1; print("  PASS: " .. msg)
    else fail = fail + 1; print("  FAIL: " .. msg) end
end
local function cls(cmd, sub)
    return Logic.requestClassName(cmd, sub)
end

print("== 新版请求路由类名 ==")
local M = pbwrap.mod("MarryMsg_pb")
local CL = pbwrap.mod("ClanMsg_pb")
local A = pbwrap.mod("AchievementMsg_pb")
local T = pbwrap.mod("TradeMsg_pb")
local TH = pbwrap.mod("ThingMsg_pb")
local MARRY_CMD = C.pb.Global.eMarryMsg or 3008
local CLAN_CMD = C.pb.Global.eClanMsg or 3010
local ACH_CMD = C.pb.Global.eAchievementMsg or 7002

ok(cls(MARRY_CMD, M.eGetMatchMakerInfoCS) == "GetMatchMakerInfoCS", "3008 GetMatchMakerInfoCS -> GetMatchMakerInfoCS")
ok(cls(MARRY_CMD, M.eMatchmakerRecommendCS) == "MatchmakerRecommendCS", "3008 MatchmakerRecommendCS -> MatchmakerRecommendCS")
ok(cls(MARRY_CMD, M.eUnlockMateInfoCS) == "UnlockMateInfoCS", "3008 UnlockMateInfoCS -> UnlockMateInfoCS")
ok(cls(MARRY_CMD, M.eSendLoveLetterCS) == "SendLoveLetterCS", "3008 SendLoveLetterCS -> SendLoveLetterCS")
ok(cls(MARRY_CMD, M.eChooseWeddingGiftCS) == "ChooseWeddingGiftCS", "3008 ChooseWeddingGiftCS -> ChooseWeddingGiftCS")
ok(cls(CLAN_CMD, CL.eGetActorRelationshipCS) == "GetActorRelationshipCS", "3010 GetActorRelationshipCS -> GetActorRelationshipCS")
ok(cls(CLAN_CMD, CL.eRenameChildCS) == "RenameChildCS", "3010 RenameChildCS -> RenameChildCS")
ok(cls(ACH_CMD, A.eAchievementStartCSC) == "AchievementStartCS", "7002 StartCSC override -> AchievementStartCS")
ok(cls(ACH_CMD, A.eAchievementTakeCSC) == "AchievementTakeCS", "7002 TakeCSC override -> AchievementTakeCS")
ok(cls(C.cmd.THING, TH.eEquipSkillCSC) == "EquipSkillCS", "3001 EquipSkillCSC override -> EquipSkillCS")
ok(cls(C.cmd.THING, TH.eSetTitleCS) == "SetTitleCS", "3001 SetTitleCS -> SetTitleCS")
ok(cls(C.cmd.TRADE, T.eBuyTitleCSC) == "BuyTitleCS", "3007 BuyTitleCS -> BuyTitleCS")

print("== 请求字节真实解码 ==")
local start = pbwrap.new("AchievementMsg_pb", "AchievementStartCS"); start.goal = 1001
local p = Logic.parseRequest(ACH_CMD, A.eAchievementStartCSC, pbwrap.encode(start))
ok(type(p) == "table" and p.goal == 1001, "AchievementStartCS goal=1001 wire 解码")
local take = pbwrap.new("AchievementMsg_pb", "AchievementTakeCS"); take.goal = 1001
p = Logic.parseRequest(ACH_CMD, A.eAchievementTakeCSC, pbwrap.encode(take))
ok(type(p) == "table" and p.goal == 1001, "AchievementTakeCS goal=1001 wire 解码")

local send = pbwrap.new("MarryMsg_pb", "SendLoveLetterCS"); send.actorUid = 101; send.mateId = 2
local raw = pbwrap.encode(send)
p = Logic.parseRequest(MARRY_CMD, M.eSendLoveLetterCS, raw)
ok(type(p) == "table" and p.actorUid == 101 and p.mateId == 2, "SendLoveLetterCS 字段 wire 解码")
local gift = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftCS"); gift.giftType = 2
p = Logic.parseRequest(MARRY_CMD, M.eChooseWeddingGiftCS, pbwrap.encode(gift))
ok(type(p) == "table" and p.giftType == 2, "ChooseWeddingGiftCS giftType=2 wire 解码")
local info = pbwrap.new("MarryMsg_pb", "GetMatchMakerInfoCS")
p = Logic.parseRequest(MARRY_CMD, M.eGetMatchMakerInfoCS, pbwrap.encode(info))
ok(type(p) == "table", "GetMatchMakerInfoCS wire 可解码")

print("== 成就爵位真实路由诊断 ==")
local s = store_mod.newGame()
s.actors = {
    [101] = { uid = 101, name = "A", props = { [155] = 0, [5] = 60 } },
}
local st = pbwrap.new("AchievementMsg_pb", "AchievementStartCS"); st.goal = 1001
local af, ae = Logic.handleFrameRaw("game", ACH_CMD, A.eAchievementStartCSC, pbwrap.encode(st), { store = s })
ok(ae == nil and type(af) == "table" and #af == 3 and af[2].msg.errCode == 1 and af[1].subID == 1000 and af[2].subID == 1002 and af[3].subID == 1003,
    "真实路由 AchievementStartCS(goal=1001) 返回 PartSC+StartSC(OK)+UpdateSC")
local buy = pbwrap.new("TradeMsg_pb", "BuyTitleCS"); buy.actorUid = 101; buy.title = 1
local bf, be = Logic.handleFrameRaw("game", C.cmd.TRADE, T.eBuyTitleCSC, pbwrap.encode(buy), { store = s })
print("    BuyTitle: bf=" .. type(bf) .. " n=" .. tostring(type(bf) == "table" and #bf or "n/a") .. " err=" .. tostring(be))
if type(bf) == "table" then
    for i, f in ipairs(bf) do print("      frame[" .. i .. "] cmd=" .. tostring(f.cmdID) .. " sub=" .. tostring(f.subID) .. " msg=" .. type(f.msg)) end
end
ok(be == nil and type(bf) == "table" and #bf >= 5, "真实路由 BuyTitle 返回至少5帧且无错误")

print(string.format("RESULT logic-v4-wire: %d passed, %d failed", pass, fail))
os.exit(fail == 0 and 0 or 1)
