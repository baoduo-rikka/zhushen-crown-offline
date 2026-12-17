--------------------------------------------------------------------------------
-- logic-store.lua —— 存档序列化回归
--
-- 为什么单独一个用例：真机存档曾长期「写了等于没写」。
-- 症状：改名/买货都正常、日志无异常，重启回到旧档，files/save/ 里空着。
-- 根因是 cjson 编码稀疏表直接抛错（`Cannot serialise table: excessively sparse array`），
-- 而 server.lua 里那次落盘包在 pcall 里 —— 错误被吞得干干净净。
-- 所以这里锁三件事：
--   1) 稀疏表（props[242]、datas[31]）能被 encode，且键值原样回来；
--   2) 连续整数数组仍然编成 JSON 数组（别全都退化成对象）；
--   3) Store.save 真能写盘（FileSystem 桩写到 测试/_sandbox/）。
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
dofile(script_dir .. "/logic-env.lua")

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then
        pass = pass + 1
        print("  PASS  " .. msg)
    else
        fail = fail + 1
        print("  FAIL: " .. msg)
    end
end

local Store = require("data.store")

-- 1) 稀疏表 round-trip
local sparse = {
    version = 1,
    props = { [242] = "霜狼团", [252] = 5, [262] = 2, [248] = 25 },
    datas = { [31] = 999, [43] = nil },
    flags = { true, false, true },
    actors = { [10001] = { uid = 10001, name = "A" }, [10007] = { uid = 10007, name = "B" } },
}
local enc = Store.encode(sparse)
ok(type(enc) == "string" and #enc > 0, "稀疏表必须能编码（长度 " .. tostring(#enc) .. "）")
ok(enc:find('"242"', 1, true) ~= nil, "稀疏数字键必须编成字符串键 \"242\"")
ok(enc:find('"霜狼团"', 1, true) ~= nil, "UTF-8 字符串原样保留")

local dec = Store.decode(enc)
ok(dec and dec.props and (dec.props["242"] == "霜狼团" or dec.props[242] == "霜狼团"),
    "解码后 242 必须还是霜狼团")
ok(dec and dec.flags and #dec.flags == 3 and dec.flags[2] == false,
    "连续数组保持数组形态（3 项、第 2 项 false）")
ok(dec and dec.actors and (dec.actors["10007"] or dec.actors[10007]) ~= nil,
    "稀疏 uid 键不丢")

-- 2) 空表不能编成 null（protobuf 侧要求 table）
ok(Store.encode({}) == "{}" or Store.encode({}) == "[]", "空表编码稳定")
ok(Store.encode({ a = {} }) == '{"a":{}}', "嵌套空表必须是 {}")

-- 3) 数字格式：整数不带小数点，避免 JSON 里出现 1e+15 之类
ok(Store.encode({ n = 50000 }) == '{"n":50000}', "整数原样输出")
ok(Store.encode({ n = 1.5 }) == '{"n":1.5}', "小数原样输出")

-- 4) 真落盘
local tbl = Store.newGame()
tbl.user.leagueName = "霜狼团"
tbl.user.props = tbl.user.props or {}
tbl.user.props[242] = "霜狼团"
local saved = Store.save(tbl)
ok(saved == true, "Store.save 必须返回 true")
local path = Store.path()
ok(type(path) == "string" and path:find("offline_save.json", 1, true) ~= nil,
    "存档路径必须指向 offline_save.json（实际 " .. tostring(path) .. "）")
local f = io.open(path, "rb")
ok(f ~= nil, "存档文件必须真的存在")
if f then
    local body = f:read("*a")
    f:close()
    ok(body:find('"霜狼团"', 1, true) ~= nil, "落盘内容里要有佣兵团名")
    ok(body:find("50000", 1, true) ~= nil, "落盘内容里要有起始银币")
end


-- 5) migrate 补 ACTOR_PROP_ACTORID(140)：老存档没这个属性 → 选人列表点谁都是 0
local mig = Store.newGame()
mig.actors = {
    [5] = { uid = 5, props = { [5] = 1 } },          -- 完全没 140
    [6] = { uid = 6, props = { [140] = 0 } },        -- 有但为 0
    [7] = { uid = 7, props = { [140] = 7 } },        -- 正常值不能被动
}
Store.migrate(mig)
ok(mig.actors[5].props[140] == 5, "migrate 必须把缺失的 140 补成 uid（实际 " ..
   tostring(mig.actors[5].props[140]) .. "）")
ok(mig.actors[6].props[140] == 6, "140=0 也要补成 uid")
ok(mig.actors[7].props[140] == 7, "已有合法 140 不能被覆盖")

-- 6) 训练所表在 migrate 后仍然可以被 castle 模块整表读写（不要求 migrate 建表）
ok(type(mig.castle) == "table" or mig.castle == nil, "migrate 不强制建 castle 表")


print(string.format("logic-store: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
