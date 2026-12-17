--------------------------------------------------------------------------------
-- descent.lua —— 血统部件（DescentPart）
--
-- 【为什么 M1 就必须做这个】
-- 客户端 CreateRoleWnd.dec:243-245 在建角色界面上直接遍历血统部件：
--     local descent = actor:getCom(ComponentID.DESCENT)
--     local parts = descent:getPartIDs()
--     for _,ID in ipairs(parts) do ... end
-- 而 app/thing/part/descent.dec:8-10 的构造是 `self.partIDs_ = nil`，
-- 只有 setPartIDs 被调用过才有值 ⇒ **ipairs(nil) 直接崩**。
-- setPartIDs 的唯一来源是 ThingMsg_pb.eGetDescentCSC -> GetDescentSC
-- （RunGameState.dec:82 注册 -> ThingFactory:GetDescentSC，thingfactory.dec:613-638）。
--
-- 结论：只要服务端下发了 actor 而没下发它的 GetDescentSC，
--       客户端一进建角色界面就会崩。所以下发顺序必须是
--       eCreateActorSC  ->  eGetDescentCSC  ->  （客户端才渲染建角色界面）
--       而 LoginGameRet 触发 ROLE_CREATE 渲染，所以三者都要在 LoginGameRet 之前。
--
-- 消息结构（logic-pb-schema.json / ThingMsg_pb.dec）：
--     GetDescentSC { uid int32 REQ, partIds DescentDBEntity REQ }
--     DescentDBEntity { descents repeated DescentPart }
--     DescentPart { partId int32 REQ, giveWeights int32 REQ }
-- 客户端消费：thingfactory.dec:622-627
--     local partids = {}
--     for _,v in ipairs(ret.partIds.descents) do table.insert(partids, v.partId) end
--     descentPart:setPartIDs(partids)
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C = require "logic.const"

local M = {}

--------------------------------------------------------------------------------
-- 默认血统部件模板
--
-- 生成命令（可复现，别手改）：
--     python 测试/logic-cfgdump.py --descent-lua 1
-- 含义：descent_type=1（王国住民 1）里，每个 part_type 取 part_id 最小者。
-- part_type 全集来自 app/cfg/data/descent.dec（内嵌 descent.lua，共 18 种：
--   hair tattoo eye face mouth eyebrow nose beard ear clothes
--   hair_color beard_color skin_color eyebrow_color eye_color stigma body accessory）
-- descent_type=1 覆盖其中 17 种。带 *_color 后缀的 part_type 在配置里
-- male_res/female_res 为空，走 PhotoConfig:getColor 路径（descent.dec:70-71）。
--------------------------------------------------------------------------------
M.DEFAULT_TYPE = 1

M.DEFAULT_PARTS = {
    { part_type = "beard",         part_id = 1501000,  give_weights = 0 },       -- beard_000_m
    { part_type = "beard_color",   part_id = 10401001, give_weights = 0 },
    { part_type = "body",          part_id = 901001,   give_weights = 0 },       -- body_001_m
    { part_type = "clothes",       part_id = 1001001,  give_weights = 0 },       -- clothes_citizen1_001_m
    { part_type = "ear",           part_id = 601001,   give_weights = 100000 },  -- ear_kingdom1_001_m
    { part_type = "eye",           part_id = 301001,   give_weights = 100000 },  -- eye_kingdom1_001_m
    { part_type = "eye_color",     part_id = 10301001, give_weights = 0 },
    { part_type = "eyebrow",       part_id = 201001,   give_weights = 100000 },  -- eyebrow_kingdom1_001_m
    { part_type = "eyebrow_color", part_id = 10201001, give_weights = 0 },
    { part_type = "face",          part_id = 101001,   give_weights = 100000 },  -- face_kingdom1_001_m
    { part_type = "hair",          part_id = 1101001,  give_weights = 0 },       -- hair_kingdom1_001_m
    { part_type = "hair_color",    part_id = 10101001, give_weights = 100000 },
    { part_type = "mouth",         part_id = 501001,   give_weights = 100000 },  -- mouth_kingdom1_001_m
    { part_type = "nose",          part_id = 401001,   give_weights = 100000 },  -- nose_kingdom1_001_m
    { part_type = "skin_color",    part_id = 10001001, give_weights = 100000 },
    { part_type = "stigma",        part_id = 1201000,  give_weights = 0 },       -- stigma_000_m
    { part_type = "tattoo",        part_id = 1301000,  give_weights = 0 },       -- tattoo_000_m
}

--------------------------------------------------------------------------------
-- 取某血统组的部件表
--
-- 真机进程里 DescentConfig 已加载，用它对每个 part_id 做一次存在性校验，
-- 防止客户端版本更新后 part_id 失效（校验失败只丢弃该项并告警，不崩）。
-- 纯 Lua 测试环境没有 DescentConfig，直接用模板。
--------------------------------------------------------------------------------
-- 从**客户端配置本身**推导建角色界面能接受的部件表。
--
-- 为什么不能只用静态模板：CreateRoleWnd:refreshCheckBox（CreateRoleWnd.dec:120-128）会
--   curIndex = getRoleTypeIndex(descentParts_[partType])   -- 在 getRoleType() 的池子里找
-- 池子来自 DescentConfig:getCreateRolePools(part_type)，而 allconfigs.dec:674-688 的
-- loadEnd 只把 **descent_type == 13 且 random_weights > 0 且 male_res ~= 'null'** 的条目
-- 放进池子。我们若发 descent_type=1 的 part_id，池子里找不到同 id ⇒ curIndex=nil
-- ⇒ CreateRoleWnd.dec:126 `setCurrent(i)`（i 是未定义全局）⇒
--   CheckBoxCtrl.dec:60 attempt to compare nil with number，建角色界面直接崩。
--
-- 所以离线版必须按"池子里的 part_id"发：每个 part_type 取池子第一项。
function M.partsFromClientConfig()
    local constCfg = rawget(_G, "ConstConfig")
    local descCfg = rawget(_G, "DescentConfig")
    if type(constCfg) ~= "table" or type(constCfg.createRolePart) ~= "table" then
        return nil
    end
    if type(descCfg) ~= "table" or type(descCfg.getCreateRolePools) ~= "function" then
        return nil
    end
    local out, missing = {}, {}
    for _, entry in ipairs(constCfg.createRolePart) do
        local ptype = entry.type
        local okPool, pool = pcall(function() return descCfg:getCreateRolePools(ptype) end)
        if okPool and type(pool) == "table" and #pool > 0 then
            local pick = pool[1]
            if pick and pick.part_id then
                out[#out + 1] = {
                    part_type = ptype,
                    part_id = pick.part_id,
                    give_weights = pick.random_weights or 0,
                }
            end
        else
            missing[#missing + 1] = tostring(ptype)
        end
    end
    if _G.print and #out > 0 then
        print(string.format("[descent] 按客户端池子取部件 %d 项", #out) ..
              (#missing > 0 and ("；无池子的 part_type: " .. table.concat(missing, ",")) or ""))
    end
    if #out == 0 then
        return nil
    end
    return out
end

function M.partsForType(dtype)
    local fromClient = M.partsFromClientConfig()
    if fromClient then
        return fromClient
    end
    local cfg = rawget(_G, "DescentConfig")
    if not cfg or not cfg.get then
        return M.DEFAULT_PARTS
    end
    local out = {}
    for _, p in ipairs(M.DEFAULT_PARTS) do
        local ok, row = pcall(function() return cfg:get(p.part_id) end)
        if ok and row then
            out[#out + 1] = p
        elseif _G.print then
            print(string.format("[descent] part_id=%d 不在客户端 DescentConfig 中，已跳过",
                p.part_id))
        end
    end
    if #out == 0 then
        -- 客户端配置与模板完全不匹配时，宁可发全量模板也不要发空（空 = 客户端 ipairs(nil) 崩）
        return M.DEFAULT_PARTS
    end
    return out
end

--------------------------------------------------------------------------------
-- 把血统部件挂到 actor 记录上（存档持久化）
--------------------------------------------------------------------------------
function M.ensureActorDescent(store, actor)
    if actor.descent and actor.descent.partIds and #actor.descent.partIds > 0 then
        return actor.descent
    end
    local parts = M.partsForType(M.DEFAULT_TYPE)
    local ids, weights = {}, {}
    for i, p in ipairs(parts) do
        ids[i] = p.part_id
        weights[i] = p.give_weights or 0
    end
    actor.descent = {
        descentType = M.DEFAULT_TYPE,
        partIds = ids,
        giveWeights = weights,
    }
    return actor.descent
end

--------------------------------------------------------------------------------
-- 构造 GetDescentSC
--
-- 注意字段写入规则（见 pbwrap 文件头）：
--   * partIds 是 composite(REQUIRED) -> 只能懒创建，不能整体赋值
--   * descents 是 repeated composite  -> 用容器 :add() 追加元素（containers.dec:_RCFC_meta.add）
--------------------------------------------------------------------------------
function M.buildGetDescentSC(store, actor, descent)
    descent = descent or M.ensureActorDescent(store, actor)

    local msg = pbwrap.new("ThingMsg_pb", "GetDescentSC")
    msg.uid = actor.uid

    local db = pbwrap.nested(msg, "partIds")        -- DescentDBEntity
    for i, partId in ipairs(descent.partIds) do
        local dp = db.descents:add()                -- 返回一个新的 DescentPart
        dp.partId = partId
        dp.giveWeights = descent.giveWeights[i] or 0
    end
    return msg
end

--------------------------------------------------------------------------------
-- 便捷：下发一个 actor 的「CreateActorMsgSC + GetDescentSC」两帧
-- （调用方负责保证顺序：CreateActorSC 一定在 GetDescentSC 之前）
--------------------------------------------------------------------------------
function M.emitForActor(ctx, store, actor)
    local Thing = require "logic.thing"
    ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorSC, Thing.buildActorMsgSC(store, actor))
    ctx.respond(C.cmd.THING, C.pb.Thing.eGetDescentCSC, M.buildGetDescentSC(store, actor))
end

return M
