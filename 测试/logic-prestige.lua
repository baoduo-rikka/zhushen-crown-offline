-- logic-prestige.lua —— 声望部件（logic/part.lua:buildPrestigePartSC）离线单测
--
-- 背景：佣兵团页「声望」Tab 的列表完全由服务端下行驱动
--   （app/windows/main/MercenaryWnd.dec:404 `pairs(prestigePart:getDatas())`），
--   而 thing/part/prestigePart.dec 的 init/update 里没有任何缺省行
--   ⇒ 少发一帧就是空白页。
-- 本测试锁住：required aAdd 存在、id=0 存在、16 个 id 全覆盖、编码往返一致。

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local Logic = require "logic.init"
Logic.install()

local part = require "logic.part"
local pbwrap = require "logic.pbwrap"

local pass, fail = 0, 0
local function ok(cond, m)
    if cond then pass = pass + 1 else fail = fail + 1; print("  FAIL: " .. m) end
end

local msg = part.buildPrestigePartSC({})

ok(msg ~= nil, "builder 返回非 nil")
-- 字段名是 camelCase 的 aAdd：protobuf.dec:864 的 __newindex 只认 pb 里声明的
-- lua 名，写成 aadd 会抛 "aadd not found"（首版单测就踩了这个）。
ok(msg.aAdd == 0, "required aAdd 必须显式赋值（缺字段整帧解码失败）")

local n = #msg.prestiges
ok(n == #part.PRESTIGE_IDS, "prestiges 行数 = " .. #part.PRESTIGE_IDS .. "（实际 " .. n .. "）")

local seen = {}
for _, kv in ipairs(msg.prestiges) do seen[kv.key] = kv.value end
ok(seen[0] == 0, "id=0（知名度）存在且 value=0（MercenaryWnd.dec:302 getValue(0)）")
ok(seen[1] ~= nil, "id=1 存在")
ok(seen[98] ~= nil, "id=98 存在（配置表最大 id）")
-- 渲染门槛：MercenaryWnd.dec:407 `if id > 0 and value > 0 then` —— 全 0 就是空列表。
ok(seen[1] > 0, "id>0 的档位必须 > 0，否则声望 Tab 一行都不画（实际 " .. tostring(seen[1]) .. "）")
local allPos, zeroId = true, nil
for k, v in pairs(seen) do
    if k > 0 and not (v > 0) then allPos = false end
    if k > 0 and (zeroId == nil or v < seen[zeroId]) then zeroId = k end
end
ok(allPos, "除 id=0 外每个档位都 > 0")
ok(seen[5] == seen[1], "同配置档位取同一比例（lv2/4 ⇒ id1 与 id5 相等，" ..
    tostring(seen[5]) .. " vs " .. tostring(seen[1]) .. "）")

-- 编码 → 解码往返
local bytes = pbwrap.encode(msg)
ok(type(bytes) == "string" and #bytes > 0, "编码后字节数 > 0（实际 " .. tostring(bytes and #bytes) .. "）")

local decoded = pbwrap.decode("ThingMsg_pb", "PrestigePartSC", bytes)
ok(decoded ~= nil, "解码成功")
ok(decoded and #decoded.prestiges == #part.PRESTIGE_IDS, "解码后行数一致")
ok(decoded and decoded.aAdd == 0, "解码后 aAdd 仍为 0")
local first = decoded and decoded.prestiges[1]
ok(first and first.key == 0, "解码后首行 key=0（顺序保持）")

print(string.format("logic-prestige: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
