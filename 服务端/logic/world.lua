--------------------------------------------------------------------------------
-- world.lua —— 世界内容：地图点、城市任务、任务详情
--
-- 【数据来源：直接读客户端配置】
--   离线服从**客户端进程内部**运行，所以真机上这些全局配置表已经加载好：
--     MapConfig  (app/cfg/data/maps)   { uid, id(=mapID), point, type, view, country, resID, scale }
--     CityConfig (app/cfg/data/city)   { cityID, name, prestige, bg, icon, ... }
--     TaskConfig (app/cfg/data/task)   { taskID, groupID, taskType, stars, mapPoint,
--                                        needPrestige, triggersID, lootGroup, isStoryLine, ... }
--   所以这里**不预生成任何数据表**，运行期用 MapConfig:getAll() / TaskConfig:getAll()
--   现取现算：客户端更新配置后，离线内容自动跟着变。
--
--   纯 Lua 单测里没有这些全局表，那几处一律 pcall + 类型判空降级成空表，
--   保证 logic 层在没有客户端环境时也能跑（返回空帧而不是崩）。
--
-- 【规则：城市 → 任务】
--   TaskConfig 里没有 cityId 字段，任务挂在 `mapPoint`（目的地地图点）上。
--   maps 表里每个点都有 `country`（国家/区域编号），城市点同样有。
--   因此「某城市的任务」= 「与这个城市同 country 的地图点上的任务」，
--   这正是线上客户端在地图上找活的同一套分组依据。
--
-- 【地图点下发】
--   MapPointsSC { mapId, points[{point, explore, triggerId}], curPointID, curCityId }
--   离线版：整张图 explore=1（已探索），curPoint 默认落在起始城市点。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C      = require "logic.const"

local M = {}

M.START_CITY = 100     -- app/cfg/data/city.lua 第一个城市：cityID=100
M.START_MAP  = 1       -- G_USER_MAP_ID.ONE
M.START_POINT = 100    -- 城市 100 对应的地图点（maps.lua 里 point=100, view=map_chengzhen_lv1）

--------------------------------------------------------------------------------
-- 客户端配置访问（真机有，单测没有）
--------------------------------------------------------------------------------

local function globalCfg(name)
    local v = rawget(_G, name)
    if type(v) == "table" then return v end
    return nil
end

-- 把 LuaBaseConfig 变成 id -> row 的表（getAll 返回 {id=row,...}，但不同版本可能不同）
local function allRows(cfgName)
    local cfg = globalCfg(cfgName)
    if not cfg then return {} end
    local okAll, all = pcall(function() return cfg:getAll() end)
    if okAll and type(all) == "table" then return all end
    local db = rawget(cfg, "datebase") or rawget(cfg, "database")
    if type(db) == "table" then return db end
    return {}
end

--------------------------------------------------------------------------------
-- 地图
--------------------------------------------------------------------------------

-- 取某张图的全部点（maps 表按 id 分组）
-- @return array { {point=, type=, view=, country=}, ... } 已按 point 升序
function M.mapRows(mapId)
    mapId = mapId or M.START_MAP
    local rows = {}
    local seen = {}

    local cfg = globalCfg("MapConfig")
    if cfg and type(cfg.maps) == "table" and type(cfg.maps[mapId]) == "table" then
        for _, v in pairs(cfg.maps[mapId]) do
            if type(v) == "table" and v.point and not seen[v.point] then
                seen[v.point] = true
                rows[#rows + 1] = v
            end
        end
    else
        for _, v in pairs(allRows("MapConfig")) do
            if type(v) == "table" and v.id == mapId and v.point and not seen[v.point] then
                seen[v.point] = true
                rows[#rows + 1] = v
            end
        end
    end

    table.sort(rows, function(a, b) return a.point < b.point end)
    return rows
end

-- 地图点 -> maps 行（不限地图）
function M.pointRow(pointId)
    for _, v in pairs(allRows("MapConfig")) do
        if type(v) == "table" and v.point == pointId then return v end
    end
    return nil
end

-- 城市 -> 所属国家/区域（用城市点的 country）
-- 约定：城市 cityID 与它的地图点 point 同号（maps.lua: point=100 是 map_chengzhen_lv1）
function M.cityCountry(cityId)
    local row = M.pointRow(cityId)
    if row and row.country then return row.country end
    return nil
end

-- 某张图上的「城池类」点（type==0 且 view 含 chengzhen/chengbao/mijing…）
function M.cityPoints(mapId)
    local out = {}
    for _, v in ipairs(M.mapRows(mapId)) do
        if v.type == 0 and type(v.view) == "string" and v.view:find("cheng") then
            out[#out + 1] = v
        end
    end
    return out
end

--------------------------------------------------------------------------------
-- 任务
--------------------------------------------------------------------------------

-- 城市可接任务：同 country 的地图点上的任务（按 taskID 升序）
-- @param cityId int|nil 默认 START_CITY
-- @param limit  int|nil 默认 6（客户端任务栏一屏就 6 条）
function M.tasksForCity(cityId, limit)
    cityId = cityId or M.START_CITY
    limit  = limit or 6

    local country = M.cityCountry(cityId)
    -- country -> true（用于 O(1) 判断某个 mapPoint 是否属于本城市）
    local pointOk = {}
    if country then
        for _, v in ipairs(M.mapRows(M.START_MAP)) do
            if v.country == country then pointOk[v.point] = true end
        end
    end

    local rows = {}
    for _, t in pairs(allRows("TaskConfig")) do
        if type(t) == "table" and t.taskID then
            local mp = t.mapPoint
            -- 没算 country 时退化成「城市点本身」，保证至少有内容
            local ok = (country and pointOk[mp]) or (mp == cityId)
            if ok and (t.isStoryLine or 0) == 0 then
                rows[#rows + 1] = t
            end
        end
    end

    table.sort(rows, function(a, b) return a.taskID < b.taskID end)
    if #rows > limit then
        local cut = {}
        for i = 1, limit do cut[i] = rows[i] end
        rows = cut
    end
    return rows
end

--------------------------------------------------------------------------------
-- 消息构造
--------------------------------------------------------------------------------

-- MapPointsSC（cmd=eMapMsg, sub=eMapPointsSC）
--------------------------------------------------------------------------------
-- 地图点 → 触发器
--
-- 【为什么必须给 triggerId】MapPointsView:initData 里是
--     if v.triggerId > 0 then ... self:openPoint(v) end
-- 只有 triggerId>0 的点才会被画出来（PointView / CastlePointView 由触发器 type 决定）。
-- triggerId=0 的点在客户端等于「不存在」，这就是地图一片空白的原因。
--
-- 【triggerId 从哪来】triggers 表没有 mapPoint 字段，但每条触发器都有
--   param1 = 所在地图点（实测：100090/100091/100092 的 param1=100，城市 100；
--          101001 的 param1=101，战斗点 101）。
-- 所以「点 p 的触发器」= triggers 里 param1==p 的那些行，按地图点类型挑：
--   地图点 type=0（城池/城堡，view 含 chengzhen/chengbao）→ TriggerTypeEnum.CITY_TRIGGER(2)
--   地图点 type=1（战斗点）                              → TriggerTypeEnum.BATTLE_TRIGGER(1)
-- 同一 param1 下有多条时取 id 最小的那条（线上最早开放的入口）。
--------------------------------------------------------------------------------

local TRIG_CITY   = 2   -- TriggerTypeEnum.CITY_TRIGGER
local TRIG_BATTLE = 1   -- TriggerTypeEnum.BATTLE_TRIGGER
local TRIG_CASTLE = 5   -- TriggerTypeEnum.CASTLE_TRIGGER

local trigIndex_    -- param1 -> { [type] = triggerID }
local trigIndexCfg_ -- 建缓存时用的 TriggersConfig 表；换表（测试注入/热重载）要重建

local function trigIndex()
    local cfg = globalCfg("TriggersConfig")
    if trigIndex_ and trigIndexCfg_ == cfg then return trigIndex_ end
    trigIndex_, trigIndexCfg_ = {}, cfg
    for _, row in pairs(allRows("TriggersConfig")) do
        local p1, tp, id = row.param1, row.type, row.id
        if type(p1) == "number" and type(tp) == "number" and type(id) == "number" then
            local slot = trigIndex_[p1]
            if not slot then slot = {}; trigIndex_[p1] = slot end
            local cur = slot[tp]
            if not cur or id < cur then slot[tp] = id end
        end
    end
    return trigIndex_
end

function M.triggerForPoint(point, pointType)
    local slot = trigIndex()[point]
    if not slot then return 0 end
    local want = (pointType == 0) and TRIG_CITY or TRIG_BATTLE
    if slot[want] then return slot[want] end
    -- 退路：同一地图点上任何一类触发器都比 0 强（否则这个点根本画不出来）
    for _, id in pairs(slot) do
        if type(id) == "number" and id > 0 then return id end
    end
    return 0
end

--------------------------------------------------------------------------------
-- 城堡触发器（TriggerTypeEnum.CASTLE_TRIGGER = 5）
--
-- 【为什么单独找】城堡类触发器在 triggers 表里 **param1 = 0**（没有绑定地图点），
-- 唯一一条是 id=211090「城堡驻地」。所以它进不了 trigIndex（按 param1 建索引）。
-- 客户端拿到城堡的条件是 mapPart.dec:62-69：
--     triggerID = mapPoint.triggerId
--     cfg = TriggersConfig:get(triggerID)
--     if cfg.type == TriggerTypeEnum.CASTLE_TRIGGER then
--         GameApp.user_:setCastleTriggerID(triggerID)
-- 而 CastleWnd:onEnterCastle（CastleWnd.dec:148-154）第一句就是
--     local castleTriggerID = GameApp.user_:getCastleTriggerID()
--     if castleTriggerID <= 0 then 弹 StringConfig 'notOpen'（真机显示「暂未获得城堡」）
-- ⇒ 必须把 211090 挂到某个 view=map_chengbao_* 的地图点上。
--------------------------------------------------------------------------------
local castleTriggerId_

function M.castleTriggerID()
    if castleTriggerId_ then return castleTriggerId_ end
    local best = 0
    for _, row in pairs(allRows("TriggersConfig")) do
        if row.type == TRIG_CASTLE and type(row.id) == "number" then
            if best == 0 or row.id < best then best = row.id end
        end
    end
    castleTriggerId_ = best
    return best
end

function M.buildMapPointsSC(store)
    local msg = pbwrap.new("MapMsg_pb", "MapPointsSC")
    local mapId = (store and store.mapId) or M.START_MAP
    msg.mapId = mapId

    for _, v in ipairs(M.mapRows(mapId)) do
        local p = msg.points:add()
        p.point = v.point
        p.explore = 1          -- 全图已探索：单机版没有迷雾限制
        -- 城堡点（view=map_chengbao_*）挂 CASTLE_TRIGGER，否则 CastleWnd 会弹
        -- 「暂未获得城堡」（见 M.castleTriggerID 注释）。
        if tostring(v.view or ""):find("map_chengbao", 1, true) then
            p.triggerId = M.castleTriggerID()
        else
            p.triggerId = M.triggerForPoint(v.point, v.type)
        end
    end

    msg.curPointID = (store and store.point) or M.START_POINT
    msg.curCityId  = (store and store.city)  or M.START_CITY
    return msg
end

-- ListAvailableTaskSC（cmd=eTaskMsg, sub=eListAvailableTaskSC）
function M.buildListAvailableTaskSC(cityId)
    cityId = cityId or M.START_CITY
    local msg = pbwrap.new("TaskMsg_pb", "ListAvailableTaskSC")
    msg.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
    msg.errDescription = ""
    msg.cityId = cityId
    for _, t in ipairs(M.tasksForCity(cityId)) do
        msg.taskIds:append(t.taskID)
    end
    return msg
end

-- SyncTaskDetailSC（cmd=eTaskMsg, sub=eSyncTaskDetailSC）
-- status: TaskStatus { eEmpty=1, eCanTakeOver=2, eInProcess=3, eHasBeenDone=4 }
function M.buildSyncTaskDetailSC(cityId, status)
    cityId = cityId or M.START_CITY
    status = status or 2      -- 全部标记「可接取」，让任务栏有可点的东西
    local msg = pbwrap.new("TaskMsg_pb", "SyncTaskDetailSC")
    for _, t in ipairs(M.tasksForCity(cityId)) do
        local d = msg.tasks:add()
        d.taskId  = t.taskID
        d.status  = status
        d.cityId  = cityId
        d.type    = t.taskType or 0
        d.gotMonth = 0
    end
    msg.todayMedalCount = 0
    msg.crystalRefreshCount = 0
    return msg
end

--------------------------------------------------------------------------------
-- 路由 handler
--------------------------------------------------------------------------------

-- eListAvailableTaskCS(cityId) -> ListAvailableTaskSC + SyncTaskDetailSC
function M.listAvailableTaskReq(ctx, req)
    local cityId = (req and req.cityId) or M.START_CITY
    if type(cityId) ~= "number" or cityId <= 0 then cityId = M.START_CITY end

    ctx.respond(C.cmd.TASK, C.pb.Task.eListAvailableTaskSC,
        M.buildListAvailableTaskSC(cityId))
    ctx.respond(C.cmd.TASK, C.pb.Task.eSyncTaskDetailSC,
        M.buildSyncTaskDetailSC(cityId))
    return nil
end

--------------------------------------------------------------------------------
-- 世界时间与年度资源结算（time-core）
--
-- 【协议依据】
--   * 服务端存档：store.user.worldTime 是全服月份（1 个月 = 1 单位；年号 = floor((time-1)/12)，
--     与客户端 Commonfun.monthToYearMonth 同源：25 = 第 2 年 1 月、37 = 第 3 年 1 月）。
--   * 客户端唯一的时间入口是 USER_PROP_TIME(254) 属性：
--       windows/MapTimeView.luac 显示 GameApp.user_:getProp(ThingPropID.USER_PROP_TIME)；
--       events/ThingBrushDataMsgHander.luac:42-44 收到 ThingBrushPropMsgSC{propID=254}
--         → PopQueue:addMsg(POP_MSG_TIME, body, true) → PopTimeMsg → MapTimeView 播时钟动画；
--       客户端从不本地改 USER_PROP_TIME（只有 ThingBrushPropMsgSC 写它）。
--   * 移动耗时（客户端同源，thing/part/mapPart.luac:165-193）：
--       起点国 = 当前地图点.country，终点国 = 目标点.country；同国 needTime=0；
--       跨国时 CountryConfig:getDistance(lastCountry, mapCfg.country) → { distance = 月数, silver = 银币直达价 }；
--     客户端 MovMapPointCS 请求体只有 { mapPoint, silver }（MapMsg_pb），**没有 month 字段**，
--     所以「走几个月」只能由服务端按同一份 CountryConfig 计算（M.moveCost）。
--     PromptCostMonthWnd 两个按钮：
--       步行：callback_(0) → MovMapPointCS(mapPoint)（silver 缺省 0）→ 服务端耗月 +distance；
--       银币直达：callback_(1) → MovMapPointCS(mapPoint, 1)（sendMessage 里 silver=1，见
--         GameController.luac:955-962，是「标记」不是价格）→ 服务端扣 CountryConfig.silver，
--         不推进时间，并写 DATA_SILVER_MOV_MONTH_U_D(50)=当前 worldTime（每月一次，PromptCostMonthWnd
--         用 movedMonth == USER_PROP_TIME 置灰按钮）。
--   * 回帧顺序：先推 ThingBrushPropMsgSC(254)（时间动画占 PopQueue），再回 MovMapPointSC。
--     客户端 MovMapPointSC 的到达回调（MapPointsView.luac:591-608 → PopQueue:pop(fun)）会排在
--     时间动画 FINISH 之后执行 → 播完时钟再自动点开目的地（城市 → 发 ClickMapCS → 服务端回
--     OpenCiytSC 开城）。MovMapPointSC.month 客户端不读（RunGameState.luac:1791-1801 只判 errCode），
--     但按契约回推进后的 worldTime，便于抓包核对。
--   * 【限制】主线限时点（mapPart.luac:197-238 StoryPart:getLimitStory().con_param==triggerId）
--     客户端不弹窗直接 MovMapPointCS；它的 freedomTime 推进属于主线模块，time-core 不处理。
--------------------------------------------------------------------------------

local function timeYear(t)
    t = tonumber(t) or 1
    if t < 1 then t = 1 end
    return math.floor((t - 1) / 12)
end
M.timeYear = timeYear

local function defaultWorldTime()
    return (C.OFFLINE and C.OFFLINE.startWorldTime) or 25
end

local function silverOf(store)
    local user = (type(store) == "table" and store.user) or {}
    local props = user.props or {}
    local v = tonumber(props[C.prop.USER_PROP_SILVER])
    if v == nil then v = tonumber(user.silver) end
    return v or 0
end

local function setSilver(store, value)
    store.user = store.user or {}
    local user = store.user
    user.props = user.props or {}
    user.props[C.prop.USER_PROP_SILVER] = value
    user.silver = value
end

local function pushBrushProp(ctx, uid, propID, value)
    if not (ctx and ctx.respond) then return end
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid or 0
    msg.propID = propID
    msg.valueType = 0            -- 0 = intValue（与 trade.lua:66-73 刷银币同写法）
    msg.intValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

local function pushDataRefresh(ctx, store)
    if not (ctx and ctx.respond) then return end
    local okP, part = pcall(require, "logic.part")
    if not (okP and type(part) == "table"
        and type(part.buildDataPartSC) == "function"
        and type(part.dataEntries) == "function") then
        return
    end
    local okB, sc = pcall(function()
        return part.buildDataPartSC(store, part.dataEntries(store))
    end)
    if okB and sc then
        ctx.respond(C.cmd.THING, C.pb.Thing.eDataRefreshSC, sc)
    end
end

-- 推进世界时间
-- @param store   存档
-- @param months  正整数（<=0 / nil 直接返回旧值，不动存档）
-- @param ctx     可选；有 ctx.respond 时推 USER_PROP_TIME 与跨年资源刷新帧
-- @return old, new
function M.advanceTime(store, months, ctx)
    if type(store) ~= "table" then return nil, nil end
    store.user = store.user or {}
    local user = store.user
    local old = tonumber(user.worldTime)
    if not old or old <= 0 then old = defaultWorldTime() end
    local n = tonumber(months)
    if not n then return old, old end
    n = math.floor(n)
    if n <= 0 then return old, old end

    local new = old + n
    user.worldTime = new

    -- 1) 时间属性帧（顶栏/地图时间条只认 ThingBrushPropMsgSC propID=254；
    --    uid 语义 = 用户表 uid，thing.ensureUser 在 store.user.uid 上分配）
    if ctx and ctx.respond then
        local uid = tonumber(user.uid) or 0
        if uid <= 0 then
            local okU, thing = pcall(require, "logic.thing")
            if okU and type(thing) == "table" and type(thing.ensureUser) == "function" then
                pcall(thing.ensureUser, store)
                uid = tonumber(user.uid) or 0
            end
        end
        pushBrushProp(ctx, uid, C.prop.USER_PROP_TIME, new)
    end

    -- 2) 年度资源结算：每跨 1 年算一次（12 个月一年；跨多年按年数一次结算）
    local years = timeYear(new) - timeYear(old)
    if years > 0 then
        local okE, economy = pcall(require, "logic.economy")
        if okE and type(economy) == "table" and type(economy.settleYears) == "function" then
            pcall(economy.settleYears, store, years, ctx)
        end
    end

    -- 3) 跨模块通知（castle/training 约定；ctx 可为 nil）
    local ok, c = pcall(require, "logic.castle")
    if ok and type(c) == "table" and c.onTimeAdvanced then
        pcall(c.onTimeAdvanced, store, old, new, ctx)
    end

    -- 3b) 婚配/生育/年龄推进：与 castle 同用 (store, oldTime, newTime, ctx) 约定。
    local okM, marriage = pcall(require, "logic.marriage")
    if okM and type(marriage) == "table" and type(marriage.onTimeAdvanced) == "function" then
        local okAdv = pcall(marriage.onTimeAdvanced, store, old, new, ctx)
        if not okAdv then print("[FAMILYDBG] onTimeAdvanced 失败: " .. tostring(okAdv)) end
    end

    -- 3c) 庄园/工坊：建筑完工、农场月度产出、配方月产
    local okN, manor = pcall(require, "logic.manor")
    if okN and type(manor) == "table" and type(manor.onTimeAdvanced) == "function" then
        local okAdv, errAdv = pcall(manor.onTimeAdvanced, store, old, new, ctx)
        if not okAdv then print("[MANORDBG] onTimeAdvanced 失败: " .. tostring(errAdv)) end
    end

    -- 4) 落盘
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    return old, new
end

-- 登录/心跳补结算：store.user.worldTime 的年号与结算台账 store.economy.lastSettledYear
-- 不同步时按差额补结算一次（老存档没有台账时只把台账对齐到当前年，不追补历史）。
-- @return 补结算的年数（0 = 无需补）
function M.catchUp(store, ctx)
    if type(store) ~= "table" or type(store.user) ~= "table" then return 0 end
    local now = tonumber(store.user.worldTime)
    if not now or now <= 0 then return 0 end
    local yNow = timeYear(now)
    local econ = store.economy
    local last = econ and tonumber(econ.lastSettledYear)
    if not last then
        store.economy = econ or {}
        store.economy.lastSettledYear = yNow
        if ctx and ctx.store_dirty then ctx.store_dirty() end
        return 0
    end
    last = math.floor(last)
    local diff = yNow - last
    if diff <= 0 then
        if diff < 0 then
            store.economy.lastSettledYear = yNow
            if ctx and ctx.store_dirty then ctx.store_dirty() end
        end
        return 0
    end
    local settled = 0
    local okE, economy = pcall(require, "logic.economy")
    if okE and type(economy) == "table" and type(economy.settleYears) == "function" then
        local okS, n = pcall(economy.settleYears, store, diff, ctx)
        if okS then settled = tonumber(n) or 0 end
    end
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    return settled
end

-- 移动代价：{ months = 步行耗时(月), silver = 银币直达价 }
-- 【客户端同源】thing/part/mapPart.luac:175-181：同国 0；跨国取 CountryConfig:getDistance(from,to)。
function M.moveCost(fromPoint, toPoint)
    local out = { months = 0, silver = 0 }
    fromPoint = tonumber(fromPoint)
    toPoint   = tonumber(toPoint)
    if not fromPoint or not toPoint or fromPoint == toPoint then return out end
    local a = M.pointRow(fromPoint)
    local b = M.pointRow(toPoint)
    if not a or not b then return out end
    local c1 = tonumber(a.country)
    local c2 = tonumber(b.country)
    if not c1 or not c2 or c1 == c2 then return out end
    local cfg = globalCfg("CountryConfig")
    if not cfg then return out end
    local ok, info = pcall(function()
        if type(cfg.getDistance) == "function" then return cfg:getDistance(c1, c2) end
        local db = rawget(cfg, "datebase") or rawget(cfg, "database")
        if type(db) ~= "table" or type(db[c1]) ~= "table" then return nil end
        for _, v in ipairs(db[c1].distance or {}) do
            if tonumber(v.countryId) == c2 then return v end
        end
        return nil
    end)
    if ok and type(info) == "table" then
        local m = math.floor(tonumber(info.distance) or 0)
        local s = math.floor(tonumber(info.silver) or 0)
        if m > 0 then out.months = m end
        if s > 0 then out.silver = s end
    end
    return out
end

-- eMoveCSC 既是请求也是响应（客户端 RunGameState 用同一个 id 注册 MovMapPointSC）
-- MovMapPointSC { errCode, mapPoint, month }
-- 客户端收到后：MapPointsView:MovMapPointSC → reqClickMapPoint(点) → 按触发器 type 打开对应窗口，
-- 所以「走到城市点」= 打开城市；不实现这一步，点远处城市会毫无反应。
function M.moveReq(ctx, req)
    local store = ctx.store
    local user = store.user or {}
    local point = (req and req.mapPoint) or M.START_POINT
    local prevPoint = tonumber(store.point) or M.START_POINT
    local cost = M.moveCost(prevPoint, point)

    -- 银币直达（PromptCostMonthWnd「银币」按钮 → MovMapPointCS(mapPoint, 1)，带外 silver=1 标记）
    local paidSilver = (req and (tonumber(req.silver) or 0) > 0) or false
    local instant = false
    if paidSilver and cost.silver > 0 then
        local cur = silverOf(store)
        if cur < cost.silver then
            -- RunGameState.luac:1794-1796：errCode~=eErrOK → 弹 move_failure，不移动
            local msg = pbwrap.new("MapMsg_pb", "MovMapPointSC")
            msg.errCode = (C.pb.Err and C.pb.Err.eErrNotEnoughSilver) or 21
            msg.mapPoint = prevPoint
            msg.month = tonumber(user.worldTime) or 600
            ctx.respond(C.cmd.MAP, C.pb.Map.eMoveCSC, msg)
            return nil
        end
        local after = cur - cost.silver
        setSilver(store, after)
        if ctx and ctx.respond then
            pushBrushProp(ctx, tonumber(user.uid) or 0, C.prop.USER_PROP_SILVER, after)
        end
        instant = true
    end

    store.point = point
    -- 城市点的 point 与 cityID 同号（city.lua cityID=100 ↔ maps point=100）
    local row = M.pointRow(point)
    -- 城市判定：MapConfig 行 type==0，或该点的触发器在 TriggersConfig 里 type==2（CITY_TRIGGER）。
    -- 实测有的版本 maps 表 type 全填 0/1 与真实用途不完全一致，两个条件取或更稳。
    -- 客户端 ClickMapCS 同时带 mapPoint 与 triggerId（GameController.dec:961-967），
    -- 战斗点往往不在 maps 表里（只有城市点有），所以优先用请求里的 triggerId。
    local trigId = (req and tonumber(req.triggerId) and tonumber(req.triggerId) > 0)
        and tonumber(req.triggerId)
        or M.triggerForPoint(point, (row and row.type) or 1)
    local isCity = (row and row.type == 0) or false
    if not isCity and trigId and trigId > 0 then
        local tcfg = globalCfg("TriggersConfig")
        if tcfg then
            local okT, trow = pcall(function() return tcfg:get(trigId) end)
            if okT and type(trow) == "table" and trow.type == 2 then isCity = true end
        end
    end
    if isCity then
        store.city = point
    end

    if instant then
        -- 银币直达当月只能一次：DATA_SILVER_MOV_MONTH_U_D(50) = 当前 worldTime
        -- （PromptCostMonthWnd.dec:80-81 movedMonth == USER_PROP_TIME 时按钮置灰）
        local wt = tonumber(user.worldTime) or defaultWorldTime()
        store.datas = store.datas or {}
        if store.datas[50] ~= wt then
            store.datas[50] = wt
            pushDataRefresh(ctx, store)
        end
    elseif cost.months > 0 then
        -- 步行耗月：先推时间帧，再回 MovMapPointSC（顺序见文件头注释）
        M.advanceTime(store, cost.months, ctx)
    end

    local msg = pbwrap.new("MapMsg_pb", "MovMapPointSC")
    msg.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
    msg.mapPoint = point
    msg.month = (store.user and tonumber(store.user.worldTime)) or 600
    ctx.respond(C.cmd.MAP, C.pb.Map.eMoveCSC, msg)
    return nil
end


-- ---------------------------------------------------------------------------
-- eRestCSC(3001/1065) 休息：地图左侧沙漏 → 确认框 → 客户端发 UserRestCSC{reserved}
--
-- 【客户端】windows/map/MapWndEntryController.luac:20-39 onRest：只有 canRest() 为真
--   才弹确认框（thing/user.luac:55-82：ctrflag 无 USER_FLAG_REST 位、
--   DATA_DAILY_LEFT_MONTH_U_D(31) > 0、无限时主线超时），确认回调 → GameController:UserRestCSC()
--   （GameController.luac:293-297，空 body）。回帧 RunGameState.luac:1489-1492 不读字段，
--   只 popQueue_:pop() + 发 UI_WAITING。
-- 【服务端】推进 1 个月世界时间：走 M.advanceTime(store, 1, ctx)（时间属性帧 254 →
--   跨年结算 → castle.onTimeAdvanced 实训；任务进度由下一拍心跳 task.tick 自然推进）。
--   回帧顺序与 moveReq 一致：先 ThingBrushPropMsgSC(254)（PopQueue 时间动画），
--   再回 UserRestCSC 收尾 —— 实测（v3 首次真机）不做这一条时 1065 无响应，时间永远卡在 C.E.602。
-- ---------------------------------------------------------------------------
function M.restReq(ctx, req)
    local store = ctx.store
    if type(store) ~= "table" then return nil end
    local old, new = M.advanceTime(store, 1, ctx)
    local msg = pbwrap.new("ThingMsg_pb", "UserRestCSC")
    ctx.respond(C.cmd.THING, C.pb.Thing.eRestCSC, msg)
    print(string.format("[RESTDBG] 休息：worldTime %s → %s", tostring(old), tostring(new)))
    return nil
end

-- ---------------------------------------------------------------------------
-- eMapClickPointCS(3006/1000) → OpenCiytSC(3006/1002)
-- 【为什么必须有】站在城市点上再点一次，客户端走的是
--   MapPointsView:reqClickMapPoint → controller:ClickMapCS（3006/1000）
--   → RunGameState:OpenCiytSC(ret) 只读 ret.cityID → 发 EventID.ENTER_MAP_CITY
--   → CityWnd 弹出。服务端不回 OpenCiytSC，城市就永远打不开（实测点了无任何反应）。
-- 非城市点（战斗/要塞）这里先按「走过去」处理，让客户端自己再点一次。
function M.clickMapReq(ctx, req)
    local store = ctx.store
    local point = (req and req.mapPoint) or M.START_POINT
    local row = M.pointRow(point)
    print(string.format("[CLICKDBG] req.mapPoint=%s req.triggerId=%s store.point=%s store.target=%s",
        tostring(req and req.mapPoint), tostring(req and req.triggerId),
        tostring(store and store.point), tostring(store and store.target)))
    -- 与 moveReq 同一套城市判定：row.type==0 或触发器 type==2（CITY_TRIGGER）
    -- 客户端 ClickMapCS 同时带 mapPoint 与 triggerId（GameController.dec:961-967），
    -- 战斗点往往不在 maps 表里（只有城市点有），所以优先用请求里的 triggerId。
    local trigId = (req and tonumber(req.triggerId) and tonumber(req.triggerId) > 0)
        and tonumber(req.triggerId)
        or M.triggerForPoint(point, (row and row.type) or 1)
    local isCity = (row and row.type == 0) or false
    if not isCity and trigId and trigId > 0 then
        local tcfg = globalCfg("TriggersConfig")
        if tcfg then
            local okT, trow = pcall(function() return tcfg:get(trigId) end)
            if okT and type(trow) == "table" and trow.type == 2 then isCity = true end
        end
    end
    if isCity then
        store.point = point
        store.city = point
        local msg = pbwrap.new("MapMsg_pb", "OpenCiytSC")
        msg.cityID = point
        ctx.respond(C.cmd.MAP, C.pb.Map.eOpenCitySC, msg)
        return nil
    end
    -- 【非城市点 = 战斗/要塞】
    -- 触发器 type==BATTLE_TRIGGER(1) 的点进入战斗：离线版由 logic/battle.lua 接管，
    -- 回一套 Init/Prepare 帧，客户端布阵完成后自己回 PrepareCS，服务端再自动结算。
    -- 其它类型（要塞/副本）离线暂无内容，只记日志，不回任何帧。
    if trigId and trigId > 0 then
        local tcfg = globalCfg("TriggersConfig")
        local trow = nil
        if tcfg then
            local okT, row = pcall(function() return tcfg:get(trigId) end)
            if okT and type(row) == "table" then trow = row end
        end
        local battleTrigger = rawget(_G, "BATTLE_TRIGGER") or 1
        if trow and trow.type == battleTrigger then
            require("logic.battle").enter(ctx, point, trigId)
            return nil
        end
    end
    -- 【严禁在这里回 MovMapPointSC】客户端收到「到点」后会立刻再发一次 ClickMapCS，
    -- 而服务端再回 MovMapPointSC 就形成 ClickMap↔Move 死循环（实测队列涨到 11 万帧、
    -- 客户端彻底不再消费，整个 socket 报废）。
    return nil
end

-- 心跳时机补发地图点
-- 【为什么不在登录里发】实测登录批次里的 MapPointsSC（cmd=3003/sub=1001）客户端**没有落地**：
--   MapWnd 打开时 MapPart:getAllPoints() 仍是 0 个点（MAPCENTER npt=0）。
--   心跳是「进游戏之后」才开始的通道，用它补发最稳；只发一次（store.mapSent）。
function M.maybeSendMapPoints(ctx)
    local store = ctx.store
    if not store or store.mapSent then return nil end
    if not store.user then return nil end          -- 还没建用户，等下一拍
    store.mapSent = true
    ctx.respond(C.cmd.MAP, C.pb.Map.eMapPointsSC, M.buildMapPointsSC(store))
    return nil
end

return M
