-- logic-resource.lua —— 资源垫底（logic/thing.lua ensureResources）离线单测
--
-- 起因：真机城堡「升级」弹窗里 银币 2780/50000 够、砂岩 140/0 红、木材 69/0 红，
-- 「确定」按钮灰（CastleLevelUpWnd.dec:218-221 → UIRewardHelper.checkCostEnough
-- 的 RESOUCE 分支走 ResourcePart:getResValue(id)，非 0/4 号资源没有缺省值）。
-- 消耗来自 LootConfig loot_group_id 36001..（type=5 是资源，param2=资源 id）：
--   36003(3→4) 银币2780 + 140×14 + 69×15
--   36005(5→6) 银币21000 + 420×14 + 125×101 + 525×15
--
-- 覆盖点：
--   1. newGame 后有 resources 表；ensureResources 按 const.OFFLINE.startResources 补齐
--   2. 数值覆盖到 36005 的门槛（14≥420、15≥525、101≥125）
--   3. ResourcePartSC 真的把 14/15/24/101 四行发出去（客户端按行建项）
--   4. 已有值 > 0 时不覆盖；= 0 时补种
--   5. 老存档（无 resources 字段）过 migrate 后能补上
--   6. ensureUser 是登录必经路径，必须顺带把资源垫上

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local thing = require "logic.thing"
local part = require "logic.part"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

local function val(store, id)
    local r = store.resources and store.resources[id]
    if type(r) == "table" then return tonumber(r.value) or 0 end
    return tonumber(r) or 0
end

-- 1) 新存档 + 垫底
local s = store_mod.newGame()
ok(type(s.resources) == "table", "newGame 必须建 resources 表")
thing.ensureResources(s)
ok(val(s, 14) == 9999, "砂岩(14) 应垫到 9999，实际 " .. tostring(val(s, 14)))
ok(val(s, 15) == 9999, "木材(15) 应垫到 9999，实际 " .. tostring(val(s, 15)))
ok(val(s, 24) == 9999, "金刚(24) 应垫到 9999")
ok(val(s, 101) == 9999, "花钢岩(101) 应垫到 9999")

-- 2) 覆盖到 36005 的门槛
ok(val(s, 14) >= 420, "砂岩要够 36005 的 420")
ok(val(s, 15) >= 525, "木材要够 36005 的 525")
ok(val(s, 101) >= 125, "花钢岩要够 36005 的 125")
ok(val(s, 24) >= 24, "金刚要够 36001 的 24")

-- 3) ResourcePartSC 真的带这四行
local entries = part.resourceEntries(s)
local seen = {}
for _, e in ipairs(entries) do seen[e.id] = e.value end
ok(seen[14] == 9999 and seen[15] == 9999 and seen[24] == 9999 and seen[101] == 9999,
    "resourceEntries 必须包含 14/15/24/101")
local sc = part.buildResourcePartSC(entries)
-- 编码能跑通即可（不 decode：ResourcePartSC 里有 int64/decimal 字段，
-- 纯 Lua 的 pbshim 解码侧没实现全部 wire type，会抛 SkipField nil）
local raw = pbwrap.encode("ThingMsg_pb", "ResourcePartSC", sc)
ok(type(raw) == "string" and #raw > 0, "ResourcePartSC 编码不能为空")
local sent = {}
for _, r in ipairs(sc.res) do sent[r.id] = r.value end
ok(sent[14] == 9999 and sent[15] == 9999 and sent[24] == 9999 and sent[101] == 9999,
    "ResourcePartSC 里 14/15/24/101 的值必须是 9999")
ok(#sc.res >= 4, "ResourcePartSC 至少 4 行，实际 " .. tostring(#sc.res))

-- 4) 不覆盖已有值；0 值补种
s.resources[15] = { value = 7 }
thing.ensureResources(s)
ok(val(s, 15) == 7, "已有值 7 不能被覆盖，实际 " .. tostring(val(s, 15)))
s.resources[15] = { value = 0 }
thing.ensureResources(s)
ok(val(s, 15) == 9999, "值为 0 时应补种回 9999，实际 " .. tostring(val(s, 15)))
-- 数字型旧数据也要能吃
local s2 = store_mod.newGame()
s2.resources[14] = 5
thing.ensureResources(s2)
ok(val(s2, 14) == 5, "number 型已有值同样不覆盖")

-- 5) 老存档 migrate
local old = store_mod.newGame()
old.resources = nil
store_mod.migrate(old)
ok(type(old.resources) == "table", "migrate 必须给老存档补 resources 表")
thing.ensureResources(old)
ok(val(old, 14) == 9999, "migrate + ensureResources 后老存档也有砂岩")

-- 6) ensureUser 是登录必经路径
local s3 = store_mod.newGame()
s3.resources = {}
local u = thing.ensureUser(s3)
ok(u ~= nil and val(s3, 14) == 9999, "ensureUser 必须顺带垫资源")

-- 7) 空存档也不炸
local s4 = store_mod.newGame()
s4.resources = nil
thing.ensureResources(s4)
ok(type(s4.resources) == "table" and val(s4, 14) == 9999, "resources 为 nil 时也能自建并垫底")

print(string.format("logic-resource: pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end
