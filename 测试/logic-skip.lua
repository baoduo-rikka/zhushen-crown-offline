-- 战斗结算「确定」(BattleSkipCS 3002/1009) 路由回归测试
--
-- 背景：客户端 BattleResultWnd:onClose() → GameController:BattleSkipCS() 发
--   eBattleSkipCS(3002/1009)，服务端必须回 BattleEndSC(1007, isEnd=1)，
--   客户端 RunGameState:BattleEndSC → BattleManager.endBattle() 才会销毁战斗场景、
--   恢复 MainWnd。不回包 ⇒ 战斗场景永久保留、点击全部失效。
--
-- 关键坑（本次踩到）：router.dispatch 的返回值只认「单条消息」或「消息数组」，
--   返回 {cmdID=,subID=,msg=} 帧表会被 isRespMsg 丢掉（真机表现为 0 个响应帧）。
--   handler 必须调 ctx.respond(cmdID, subID, msg)。
--
-- 跑法：powershell -NoProfile -File 测试/logic-run.ps1 skip
local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local Logic  = require "logic.init"
local Store  = require "data.store"
local C      = require "logic.const"
local pb     = require "protocol.pb"
local pbwrap = require "logic.pbwrap"

Logic.install()

local FAILED = 0
local function check(name, cond, detail)
    if cond then
        print(string.format("  PASS  %s", name))
        return true
    end
    print(string.format("  FAIL  %s | %s", name, tostring(detail)))
    FAILED = FAILED + 1
    return false
end

print("== BattleSkipCS(3002/1009) ==")

check("eBattleSkipCS 枚举 = 1009", tonumber(C.pb.Battle.eBattleSkipCS) == 1009,
    C.pb.Battle.eBattleSkipCS)

local store = Store.new and Store.new() or Store.current()
-- 制造一个"战斗中"的存档，验证 skip 会清掉
store.battle = { triggerId = 101, endPending = true, ally = 2 }

local frames = Logic.handleFrame("game", C.cmd.BATTLE, C.pb.Battle.eBattleSkipCS, "",
    { store = store })

check("产生 1 帧", type(frames) == "table" and #frames == 1, frames and #frames)
local f = frames and frames[1]
check("cmd = 3002", f and tonumber(f.cmdID) == 3002, f and f.cmdID)
check("sub = 1007 (BattleEndSC)", f and tonumber(f.subID) == 1007, f and f.subID)
check("payload 非空", f and type(f.data) == "string" and #f.data > 0, f and f.data)
check("store.battle 已清空", store.battle == nil, tostring(store.battle))

local msg = pb.parse("BattleMsg_pb", "BattleEndSC", f.data)
check("isEnd = 1", tonumber(msg.isEnd) == 1, msg.isEnd)
check("resvered = 1", tonumber(msg.resvered) == 1, msg.resvered)

print("== 完成 ==")
if FAILED > 0 then
    print(string.format("FAILED %d", FAILED))
    os.exit(1)
end
print("ALL PASS")
