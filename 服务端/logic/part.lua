--------------------------------------------------------------------------------
-- part.lua —— 主界面立刻消费的三个「部件」推送
--
-- 依据（客户端注册点 → 处理器 → ThingFactory 实现）：
--
--   ThingMsg_pb.eStoryPartSC(1044)     RunGameState.dec:91
--       -> RunGameState:StoryPartSC -> ThingFactory:StoryPartSC   thingfactory.dec:733-751
--   ThingMsg_pb.eStoryRefreshSC(1045)  RunGameState.dec:92   （同一个 processor，bUpdate=true）
--   ThingMsg_pb.eDataPartSC(1069)      RunGameState.dec:105
--       -> RunGameState:DataPartSC  -> ThingFactory:DataPartSC    thingfactory.dec:816-822
--   ThingMsg_pb.eDataRefreshSC(1070)   RunGameState.dec:106  （同一个 processor，bUpdate=true）
--   ThingMsg_pb.eResourcePartSC(1042)  RunGameState.dec:89
--       -> RunGameState:ResourcePartSC -> ThingFactory:ResourcePartSC  thingfactory.dec:704-731
--   ThingMsg_pb.eResourceRefreshSC(1043) RunGameState.dec:90 （同一个 processor，bUpdate=true）
--
-- 消息结构（logic-pb-schema.json）：
--   StoryPartSC   { storys  repeated DbEntity_pb.KeyValue }
--   DataPartSC    { uid int32 REQ, datas repeated DbEntity_pb.KeyValue }
--   ResourcePartSC{ res    repeated DbEntity_pb.Resource }
--   KeyValue      { key int32 REQ, value int32 REQ }
--   Resource      { id, value, gen, lastYear, curYear 全部 int32 REQ;
--                   lastyearBranch[], curyearBranch[] repeated int32 }
--
-- 客户端消费细节：
--   thingfactory.dec:739-750  `if not bUpdate then storyPart:init() end` 然后逐个 add/update
--                             ⇒ 首次下发必须是 **非 update 语义**（handler 由 SC/Refresh 决定）
--   thingfactory.dec:704-731  ResourcePartSC 对每个 res 调 `resPart:getResValue(v.id)`
--                             ⇒ 部件必须先存在（createUser 已装载，thingfactory.dec:72）
--   part/dataPart.dec:8-13    `DataPart:init(data)` 里 `self.datas_ = {}`，然后 setData
--                             ⇒ **必须下发 DataPartSC，否则 datas_ 为 nil**
--                               （好在 getValue 对 nil 是安全的：dataPart.dec:33-36）
--
-- 【为什么「空表也要发」】
--   这三个部件的 ctor 都不初始化内部表，只有收到 SC 才会建。
--   空表推送把内部结构建立起来（等价于「新玩家的干净状态」），
--   能让后续所有读取走上已初始化路径，而不是依赖客户端的 nil 兜底。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C = require "logic.const"

local M = {}

--------------------------------------------------------------------------------
-- StoryPartSC：store.maps 之类预留；M1/M2 首版发空 storys（= 新玩家干净状态）
-- ------------------------------------------------------------------------------
-- @param entries table|nil  { {key=, value=}, ... }
function M.buildStoryPartSC(entries)
    local msg = pbwrap.new("ThingMsg_pb", "StoryPartSC")
    for _, e in ipairs(entries or {}) do
        local kv = msg.storys:add()          -- repeated composite -> :add()
        kv.key = e.key or 0
        kv.value = e.value or 0
    end
    return msg
end

--------------------------------------------------------------------------------
-- DataPartSC：uid 是 REQ，必须填
-- ------------------------------------------------------------------------------
function M.buildDataPartSC(store, entries)
    local msg = pbwrap.new("ThingMsg_pb", "DataPartSC")
    msg.uid = (store.user and store.user.uid) or 0
    for _, e in ipairs(entries or {}) do
        local kv = msg.datas:add()
        kv.key = e.key or 0
        kv.value = e.value or 0
    end
    return msg
end

--------------------------------------------------------------------------------
-- ResourcePartSC
-- ------------------------------------------------------------------------------
-- @param res table|nil  { {id=, value=, gen=, lastYear=, curYear=}, ... }
function M.buildResourcePartSC(res)
    local msg = pbwrap.new("ThingMsg_pb", "ResourcePartSC")
    for _, r in ipairs(res or {}) do
        local item = msg.res:add()
        item.id = r.id or 0
        item.value = r.value or 0
        item.gen = r.gen or 0
        item.lastYear = r.lastYear or 0
        item.curYear = r.curYear or 0
        for _, v in ipairs(r.lastyearBranch or {}) do
            item.lastyearBranch:append(v)
        end
        for _, v in ipairs(r.curyearBranch or {}) do
            item.curyearBranch:append(v)
        end
    end
    return msg
end

--------------------------------------------------------------------------------
-- PvpPartSC（ePvpPartSC = 1047）
-- ------------------------------------------------------------------------------
-- 为什么必须发：主界面一建好就会走 MapTimeView.dec:33-34 / 146-147
--     local pvpPart = GameApp.user_:getCom(ComponentID.PvpPart)
--     local points  = pvpPart:getPoints()
--   而 pvpPart.dec:6-11 的 ctor 里 `self.points_` 是被注释掉的，
--   只有 PvpPart:init(data)（pvpPart.dec:13-25）才 `self.points_ = {}`。
--   ⇒ 不发这一帧，getPoints() 返回 nil，MapTimeView 里 pairs(nil) 直接抛
--     `bad argument #1 to 'pairs' (table expected, got nil)`，主界面卡死。
--
-- 消息结构：PvpPartSC { points repeated PriPvpPoint }
--   PriPvpPoint { trigger, matchTime, nextTime, attackNum, attackTime, defTime }
-- 离线版没有联网 PVP，发空 repeated 即可（客户端 ipairs 得到空表，
-- 之后 isDefend/getPoints 全部落在"无据点"的安全分支）。
-- ------------------------------------------------------------------------------
function M.buildPvpPartSC(points)
    local msg = pbwrap.new("ThingMsg_pb", "PvpPartSC")
    for _, p in ipairs(points or {}) do
        local item = msg.points:add()
        item.trigger = p.trigger or 0
        item.matchTime = p.matchTime or 0
        item.nextTime = p.nextTime or 0
        item.attackNum = p.attackNum or 0
        item.attackTime = p.attackTime or 0
        item.defTime = p.defTime or 0
    end
    return msg
end

--------------------------------------------------------------------------------
-- CastlePartSC（cmd = eCastleMsg / sub = eCastlePartSC）
--
-- 为什么必须发：城堡页 `app/windows/castle/CastleWnd.luac:26` 建完 UI 就去
--   GameApp.user_:getCom(ComponentID.CastlePart) 取建筑列表；
-- 而 `part/castlePart.luac:6-8` 的 ctor 里 `self.buildings_` 是注释掉的，
-- 只有 CastlePart:init(data)（castlePart.luac:10-53）才建 buildings_/collects_/
-- ancients_。没收到这一帧 ⇒ 城堡页全黑（实测 tab_5 只剩页签）。
--
-- 消息结构（obtained via 打包/pb_fields.py --msg CastlelMsg_pb CastlePartSC）：
--   CastlePartSC { 1 required name:string
--                  2 repeated buildings:DbEntity_pb.BUILDING
--                  3 optional library:DbEntity_pb.LIBRARY
--                  4 repeated ancients:DbEntity_pb.ANCIENTENTITY }
--   LIBRARY { 1 repeated storylogs:STORYLOG  2 repeated bookcollect:int32
--             3 repeated equipmentcollect:int32  4 repeated artifactcollect:int32
--             5 optional exp:int32  6 optional lv:int32  7 optional rewardslv:int32 }
--
-- init 里有三处会被 nil 打死，必须满足：
--   castlePart.luac:25 `table.sort(library.storyLogs, ...)`  ⇒ library 必须是**表**（嵌套消息 getter 懒建，空的也行）
--   :28-29 `#library.storyLogs` / ipairs                            ⇒ storyLogs 可为空 repeated
--   :52 initHandbookData(library) 再读 bookCollect/equipmentCollect/artifactCollect/exp/lv/rewardsLv
--   :15/:44 ipairs(data.buildings)/ipairs(data.ancients)             ⇒ 空 repeated 即可
-- 离线版暂时没有城堡建筑与先祖（属于后续里程碑），先发空壳让页面能开、能点。
--------------------------------------------------------------------------------
function M.buildCastlePartSC(store)
    -- 实体与存档都归 logic/castle.lua 管（名称、建筑等级、图书馆空壳），
    -- 这里只做转发：登录补发、城堡开窗、升级刷新三处必须字节一致，
    -- 否则「起名后重进游戏名字变回离线城堡」这类漂移会再出现。
    return require("logic.castle").buildPartSC(store)
end

--------------------------------------------------------------------------------
-- PrestigePartSC（cmd = eThingMsg / sub = ePrestigePartSC = 1049）
--
-- 为什么必须发：佣兵团页「声望」页签
--   `app/windows/main/MercenaryWnd.dec:404-418` 的列表是
--   `for id, value in pairs(prestigePart:getDatas())` —— 数据行来自服务端，
--   而 `prestigePart.dec:8-12` 的加载逻辑里 **完全没有缺省行**：
--   收不到 prestiges 就是空表 ⇒ 声望 Tab 一片空白（实测 merc1.png）。
--   同一帧还要满足 :302-306 的两处范围读数：
--     `prestigePart:getValue(0)`   → PrestigeConfig:getWorldLvDes(worldPrestige)
--     `PrestigeConfig:getWorldRate(worldPrestige)`
--   即 id=0 是"知名度/世界声望"，必须存在。
--
-- 消息结构（打包/pb_fields.py --msg ThingMsg_pb PrestigePartSC）：
--   PrestigePartSC { 1 repeated prestiges:DbEntity_pb.KEYVALUE
--                    2 required aadd:int32        （lua 侧字段名 aAdd）
--                    3 repeated cds:DbEntity_pb.KEYVALUE
--                    4 repeated rewards:DbEntity_pb.LKEYVALUE }
--   KEYVALUE { 1 required key:int32  2 required value:int32 }
--
-- 取值：`cfg/data/prestige.dec` 里共 16 个 id（0-5,6,7,8,9,10,11,12,21,50,98）。
--
-- 【value 不能全给 0】MercenaryWnd.dec:407-409 的渲染条件是
--       if id > 0 and value > 0 then ... end
--   全 0 ⇒ 声望 Tab 只有表头、一行都没有（真机 merc5.png 空列表就是这么来的）。
--   所以 id>0 的档位给「本级 25% 进度」：读客户端 PrestigeConfig 的 lv2 门槛，
--   value = lv2/4，既保证 >0，又保证 getLevel() 仍停在第 1 级、进度条不满。
--   id=0 是世界知名度（窗口头部「知名度：默默无闻 0/100」），保持 0。
--------------------------------------------------------------------------------
M.PRESTIGE_IDS = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 21, 50, 98 }

-- 读客户端配置（离线服务端跑在客户端进程里，PrestigeConfig 就是游戏本体那份）
-- 【v6 真机联动修复】种子必须让 getLevel(id, value) >= 2：
--   * 客户端 MarryPrestigeWnd:initData（marry/MarryPrestigeWnd.dec:88-100,120-138）
--     选结交家族要求 `prestigePart:getLevel(prestige) >= 爵位档 prestigeMin`
--     （CastleConfig matchMaker.levels[1].prestigeMin[1]=2）。原种子 value=lv2/4 →
--     getLevel=1 → 联姻窗 6 个家族全部红字锁死、确定按钮灰，玩家根本发不出推荐请求。
--   * 城市爵位商店 TitleBuyWnd（city/TitleBuyWnd.dec:66-72）同样要求 level >= prestigeLvl
--     （第一条爵位 prestigeLvl=2）→ 原来一条爵位也买不到。
--   PrestigeConfig:getLevel（allconfigs.dec:1213-1231）：lv2<=value<lv3 → 2 级，
--   故种子取 lv2 门槛本身即可；id=0 世界知名度仍为 0（part 下方循环不变）。
local function prestigeSeed(id)
    local ok, cfg = pcall(function() return PrestigeConfig:get(id) end)
    if ok and type(cfg) == "table" then
        local lv2 = tonumber(cfg.lv2) or 0
        if lv2 > 0 then return lv2 end
    end
    return 3200
end

function M.buildPrestigePartSC(store)
    local msg = pbwrap.new("ThingMsg_pb", "PrestigePartSC")
    -- required aadd：客户端 init 里 `self.totalAdd_ = data.aAdd`，
    -- 缺失时 protobuf 解码直接失败整帧（不是 nil 兜底）。
    -- 【字段名是 camelCase 的 aAdd】protobuf.dec:864 的 __newindex 只认
    -- pb 里声明的 lua 名，写 `msg.aadd` 会抛 "aadd not found"（单测实测）。
    msg.aAdd = 0
    for _, id in ipairs(M.PRESTIGE_IDS) do
        local kv = msg.prestiges:add()
        kv.key = id
        kv.value = (id == 0) and 0 or prestigeSeed(id)
    end
    return msg
end

--------------------------------------------------------------------------------
-- 下发：分为「初始化」与「刷新」两组
--
-- 【关键顺序约束 —— 必须在下发 LoginGameRet / CreateRoleRet **之前** 发 Init 组】
--
-- 客户端一收到会触发进游戏的那一帧，就会同步派发 ENTER_GAME，而两个订阅者都会
-- 立刻遍历 StoryPart 的内部表：
--   PopQueue.dec:487-490        local storyPart = GameApp.user_:getCom(ComponentID.StoryPart)
--                               if storyPart then storyPart:updateAll() end
--   enterGameHandler.dec:35-39  同样 storyPart:updateAll()
--   StoryPart:updateAll()       part/storyPart.dec:114-119
--                               for _,v in pairs(self.storyLine_) do ...
--   而 self.storyLine_ **只有 StoryPart:init() 才会建立**（part/storyPart.dec:64-67）：
--       function StoryPart:init()  self.storyLine_ = {}  self.isFinish_ = false  end
--   ⇒ 没收到 StoryPartSC 就进游戏 = pairs(nil) 崩。
--   同理 DataPart 的 datas_ 只有 DataPart:init 建（part/dataPart.dec:8-13），
--   ResourcePart 也只有收到 ResourcePartSC 才建内部表。
--
-- 触发 ENTER_GAME 的两处（都在各自 handler 的**末尾**）：
--   RunGameState.dec:770-772  LoginGameRet 且 actorUid == 0 且 battle == 0
--   RunGameState.dec:646      CreateRoleRet 成功
--
-- 【为什么还要在 Ret 之后补一组 Refresh】
--   Init 组到达时 GameApp.bEnterGame 还是 false，部件末尾派发的 UI 刷新事件
--   （如 ResourcePartSC 的 RESOURCE_PART_REFRESH，thingfactory.dec:730）会被界面忽略。
--   客户端的 SC / Refresh 是两套语义，正好对应这个需求：
--     eDataPartSC    -> ThingFactory:DataPartSC   -> DataPart:init(ret)     （thingfactory.dec:816-822）
--     eDataRefreshSC -> ThingFactory:DataRefreshSC-> DataPart:update(ret)   （thingfactory.dec:824-830）
--   所以进游戏后再发一组 Refresh，让 UI 在 bEnterGame == true 时收到刷新事件。
--------------------------------------------------------------------------------

-- Init 组：建立各部件的内部结构（必须早于触发 ENTER_GAME 的那一帧）
function M.emitPartsInit(ctx, store)
    do
        local ks = {}
        for k, v in pairs(store.datas or {}) do ks[#ks+1] = tostring(k) .. "=" .. tostring(v) end
        table.sort(ks)
        print("[DATADBG] emitPartsInit datas: " .. table.concat(ks, ","))
    end
    ctx.respond(C.cmd.THING, C.pb.Thing.eStoryPartSC,
        M.buildStoryPartSC(M.storyEntries(store)))
    ctx.respond(C.cmd.THING, C.pb.Thing.eDataPartSC,
        M.buildDataPartSC(store, M.dataEntries(store)))
    ctx.respond(C.cmd.THING, C.pb.Thing.eResourcePartSC,
        M.buildResourcePartSC(M.resourceEntries(store)))
    -- 空 PVP 据点：只为让 PvpPart:init 建立 points_（见 buildPvpPartSC 注释）
    ctx.respond(C.cmd.THING, C.pb.Thing.ePvpPartSC, M.buildPvpPartSC(nil))
    -- 城堡空壳：只为让 CastlePart:init 建立 buildings_/collects_/ancients_，
    -- 否则点「城堡」页签是纯黑（见 buildCastlePartSC 注释）。
    -- 【不能在登录响应里发】eCastlePartSC 挂在 cmd=3009 的 castleMsg 表上
    -- （app/net/RunGameState.luac:319），登录期间客户端还在 LoginGameState，
    -- 该表不存在 ⇒ 帧被当未知消息丢掉，真机表现是城堡页弹「暂未获得城堡」。
    -- 记 pending，由 login.flushPendingGroups 在进游戏后补发。
    if store then
        store.pending = store.pending or {}
        store.pending.castlePending = true
        -- 佣兵团解锁列表：eMercenaryPartSC 只被 RunGameState 的 mercenaryMsg 表注册
        -- （app/net/RunGameState.dec:431），登录响应期间发等于丢；不补这一帧时
        -- 旗帜选择窗里每个图标都是锁（ChangeFlagWnd.dec:196 isUnlockFlagBg 恒 false）。
        store.pending.mercenaryPending = true
    end
end

-- Refresh 组：进游戏后补一轮刷新事件（bUpdate 语义）
function M.emitPartsRefresh(ctx, store)
    ctx.respond(C.cmd.THING, C.pb.Thing.eStoryRefreshSC,
        M.buildStoryPartSC(M.storyEntries(store)))
    ctx.respond(C.cmd.THING, C.pb.Thing.eDataRefreshSC,
        M.buildDataPartSC(store, M.dataEntries(store)))
    ctx.respond(C.cmd.THING, C.pb.Thing.eResourceRefreshSC,
        M.buildResourcePartSC(M.resourceEntries(store)))
    -- 地图点：放在进游戏之后发，因为 MapPart:addMapPoints 里会弹「职业解锁」等界面，
    -- 只有在 bEnterGame == true 时窗口系统才正常工作（同 StoryPart 的理由）。
    local world = require "logic.world"
    ctx.respond(C.cmd.MAP, C.pb.Map.eMapPointsSC, world.buildMapPointsSC(store))
    -- 这一帧常常早于客户端 MapPart 就绪（实测地图上没点），所以再挂一个「下一拍心跳补发」标记。
    -- 只用心跳这一拍补发，是为了让帧序列**确定**：protocol.router 会把 postHook 产生的帧
    -- 推到下一批，而 router_min 当场追加，若挂在任意请求上两边就会错位（集成测试踩过）。
    store.mapPointsPending = true
end

--------------------------------------------------------------------------------
-- WorldTimeUpdated（世界时间同步）
--
-- 消息：ThingMsg_pb.WorldTimeUpdated { wordTime int32 REQ }
--   （字段名拼写就是 "wordTime"，不是 "worldTime" —— 见 logic-pb-schema.json）
-- 客户端：RunGameState.dec:103 注册 -> RunGameState:WorldTimeUpdated（RunGameState.dec:1450-1453）
--         -> GameApp.popQueue_:WorldTimeUpdated(wordTime)（PopQueue.dec:353-363）
--
-- 【风险评估结论：可以推】（已逐条核实，见实现笔记 §8.1 / §12）
--   1. PopQueue 是**弹窗队列**不是消息闸门：PopQueue.dec:385
--      `if self:isEmpty() or (not GameApp.bEnterGame) then ... return end`
--      —— 没进游戏只是不入队/直接返回，不会卡住。
--   2. WorldTimeUpdated 里调 addMsg **不传 bPop**（PopQueue.dec:359）
--      → 不会触发 pop()。
--   3. 节日查询链路 nil 安全：
--      DataPart:getValue 开头 `if not self.datas_ then return 0 end`（part/dataPart.dec:33-36）
--      → FestivalPart:isStart 恒 false（festivalPart.dec:74-75 `> 0`）
--      → getCurFestival() 返回 nil（festivalPart.dec:78-90）→ 不入队
--      → isOpen 里的 worShipPart 分支被 isStart 挡在前面，走不到（festivalPart.dec:34-46）
--
-- 【默认关闭】真机 M1 验收通过后再打开（const.lua: M.FEATURE.worldTimeOnLogin）。
-- 原因：不要在未经真机验证的版本上同时叠加多个变量。
--------------------------------------------------------------------------------
function M.buildWorldTimeUpdated(store)
    local msg = pbwrap.new("ThingMsg_pb", "WorldTimeUpdated")
    msg.wordTime = (store.user and store.user.worldTime) or 1
    return msg
end
--------------------------------------------------------------------------------
-- 存档 -> 消息条目 的转换（当前存档里这些还是空表，先留好接口）
--------------------------------------------------------------------------------
function M.storyEntries(store)
    local out = {}
    for k, v in pairs(store.storys or {}) do
        if type(k) == "number" then out[#out + 1] = { key = k, value = v } end
    end
    table.sort(out, function(a, b) return a.key < b.key end)
    return out
end

function M.dataEntries(store)
    local out = {}
    for k, v in pairs(store.datas or {}) do
        if type(k) == "number" then out[#out + 1] = { key = k, value = v } end
    end
    table.sort(out, function(a, b) return a.key < b.key end)
    return out
end

function M.resourceEntries(store)
    local out = {}
    for k, v in pairs(store.resources or {}) do
        if type(k) == "number" then
            local r = { id = k }
            if type(v) == "table" then
                r.value = v.value or 0
                r.gen = v.gen or 0
                r.lastYear = v.lastYear or 0
                r.curYear = v.curYear or 0
                r.lastyearBranch = v.lastyearBranch
                r.curyearBranch = v.curyearBranch
            else
                r.value = v or 0
                r.gen = 0
                r.lastYear = 0
                r.curYear = 0
            end
            out[#out + 1] = r
        end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

return M
