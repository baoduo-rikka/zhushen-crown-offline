local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local pbwrap = require "logic.pbwrap"
local C = require "logic.const"
print("C.prop?", type(C.prop), C.prop and C.prop.USER_PROP_SILVER)
local r = pbwrap.new("BattleMsg_pb","BattleResultSC")
print("r.rewards", type(r.rewards))
local rw = pbwrap.new("BattleMsg_pb","Reward")
print("rw", type(rw), rw.type)
local ok, err = pcall(pbwrap.fillRepeated, r, "rewards", { rw })
print("fill rewards", ok, err)
local mvp = pbwrap.new("BattleMsg_pb","Mvp")
local ok2, err2 = pcall(pbwrap.fillRepeated, r, "mvps", { mvp })
print("fill mvps", ok2, err2)
