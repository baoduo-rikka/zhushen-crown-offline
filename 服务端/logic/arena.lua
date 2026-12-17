--------------------------------------------------------------------------------
-- arena.lua —— 城市竞技场（EnterArenaCS → EnterArenaSC；JoinArenaCS → 3 回合离线战斗）
--
-- 【协议依据（客户端源码，文件:行号以 诸神皇冠_反汇编/decrypted 为准）】
--   * 进入竞技场：城市界面 CityHandler.dec:136-138 onArena(cityID)
--       → GameController.dec:978-982 EnterArenaCS(cityID)
--       → MapMsg_pb.EnterArenaCS{cityID}  发 (eMapMsg=3003, eEnterArenaCSC=1004)
--       → 回包 EnterArenaSC{cityID,open,battle,prestige,over,level,lastPrestige}
--       → RunGameState.dec:1664-1669 EnterArenaSC：
--             if ret.open == 1 and ret.over == 0 then
--                 LEAVE_MAP_CITY; ArenaWnd:init(ret)
--             end
--       → ArenaWnd.dec:62-94 init(ret)：
--             CityConfig:get(ret.cityID) 必须存在；
--             按 CityConfig.city.arena 的 startMonth/endMonth 与
--             USER_PROP_TIME 选当前赛季 arenaID（getCurEntry）；
--             ArenaConfig:get(arenaID).levels 逐项 createItem（:96-127 读
--             levels[i].silver/name/rank/levelStr/rewardPrestigeStr/rewardSilverStr/des）。
--       ⇒ 无真实城市 / 无当季赛季配置时不能回 open=1（窗口会空/直接 return）。
--
--   * 参战：ArenaWnd.dec:152-183 onSure：
--       先读 DataPart:getValue(DataPropID.DATA_DAILY_LEFT_MONTH_U_D=31)，
--       <=0 直接弹 stamina_not_enough 不发包；
--       levels[level].prestiges 为空 → ArenaFestivalWnd 关闭回调里
--       JoinArenaCS(cityID, -1, level)；否则选声望后
--       JoinArenaCS(cityID, prestigeID, level)。
--       GameController.dec:984-990：request.level = level - 1（**0 基下标**！），
--       发 (eMapMsg=3003, eJoinArenaCSC=1005)。
--       回包 JoinArenaSC{cityID, errCode}：RunGameState.dec:1744-1749
--       只在 errCode ~= eErrOK 时打印并清等待；成功分支**不做事**，
--       但 GameController:JoinArenaCS 发过 UI_WAITING 遮罩，
--       真正清遮罩的是后续的 BattleInitSC（RunGameState.dec:1496-1500）。
--       ⇒ 成功必须继续推战斗帧，不能只回 JoinArenaSC(OK)。
--
--   * 参战后的真实客户端链路（离线复用 logic/battle.lua 的 v1 自动结算通路）：
--       BattleInitSC{levelid,triggerId}        → BattleManager.initBattle
--       BattlePrepareSC{creatures,finished=1}  → prepare 状态；locs 为空 ⇒
--             BattleAssistPrepareState:needPut()=false（battleassiststate_prepare.dec:20-26）
--             → 客户端自己回 BattlePrepareCS{creatures}（同文件 :66-75）
--       BattleStartSC{levelid,allys,enemys,...} → BattleManager.startBattle
--       （BattlePrepareCS 已由 init.lua 路由到 battle.prepareReq，本模块只负责
--         把 store.battle 按 battle.lua 期望的字段摆好）
--       BattleEndSC{isEnd=0} → endBattle + 弹 ArenaNextWaitWnd（RunGameState.dec:1502-1508）
--       BattleInitSC(下一回合) → 隐藏 ArenaNextWaitWnd（:1499）
--       最后一回合：BattleEndSC{isEnd=1} + BattleResultSC{win,triggerId,rewards,mvps,battleIndex}
--             → BattleResultRewardWnd（battleIndex+1 显示连胜，BattleResultRewardWnd.dec:94-99）
--             → 关闭后 BattleResultWnd → 关闭发 BattleSkipCS → battle.skipReq 收尾。
--
--   * 配置数据（打包/stage/src/app/cfg/data/arena.luac 内嵌 arena.lua）：
--       ArenaConfig[1].levels[1..3]：
--         silver=50/100/200，battles 每级 3 场（triggerId/monsterDeck/lvl/atk/def/loots）
--         prestiges（level 1 没有；level 2/3 有 -1 与 1..6，带 prestigeLvl 门槛）
--       loots 每项 {prestige=选中的声望id, loot=战利品组id}；
--       LootConfig[group]（loot.luac 按 loot_group_id 索引）：
--         type=2 SILVER（银币）；type=6 PRESTIGE（param1=数值, param2=声望id）；
--         type=5 RESOUCE（param1=数值, param2=资源id，如 1/82/84/86）。
--       选中的 prestige 决定用哪条 loot；prestige=-1 时那条 loot 会给 1..6 各一份。
--       trigger 行（triggers.luac 2000201 等）type=6、is_mainline=0，param 为空，
--       param1 指向 levels.luac 的关卡（202011 → arena2011.json）。
--
--   * 数值口径（客户端没有配置的，标注【离线规则/纯推断】）：
--       - 每日参战上限 M.DAILY_LIMIT=3（DataPropID 无竞技场专属每日字段；
--         客户端只校验 DATA_DAILY_LEFT_MONTH_U_D(31) > 0 作为体力门）。
--       - 换月（store.user.worldTime 变化）视为新的一天，重置每日次数。
--       - 胜率：基础 50%，我方平均等级与敌方等级（battle.lvl 区间随机）每差 1 级 ±5%，
--         夹在 10%~95%；随机数用存档内 LCG（store.arena.rngState），
--         测试/联调可用 M.setSeed(store, seed) 注入。
--       - 敌方单位：配置只给了 monsterDeck id（服务端私有表，离线无此表）。
--         离线从 MonstersConfig 里挑 lvl 落在 battle.lvl 区间、model 与职业
--         JobConfig.bfmodel 对得上、mainhand=0（不查装备模型）、hp=0（非城墙）的行，
--         按固定顺序取 3 个，作为离线替身（不冒充原版怪物组）。
--       - 竞技场积分 points：每赢一回合 +1（EnterArenaSC.prestige 回显）；
--         通关某级后把 store.arena.level 提到该级（EnterArenaSC.level 回显）。
--       - EnterArenaSC 的 battle/prestige/over/level/lastPrestige 客户端当前版本
--         只读 open/over/cityID；其余字段按上述语义填写，不伪造客户端字段。
--       - 声望奖励写入 store.task.prestige[id]（与 logic/part.lua、logic/task.lua
--         的 PrestigePartSC 同一份权威数据），并推 PrestigeRefreshSC 刷新；
--         store.datas[104]（DATA_TOTAL_WIN_ARENA_U_D）累计竞技场胜场并推 DataRefreshSC；
--         成就埋点 t10031（贵族竞技场胜场）。
--
-- 【存档结构（向后兼容：缺失字段全部按默认值补齐）】
--   store.arena = {
--     seasonKey = "1:1", seasonId = 1, seasonStart = 1,   -- 当前赛季（arenaID:startMonth）
--     points = 0,            -- 本赛季竞技场积分
--     lastPrestige = 0,      -- 上赛季积分（换赛季时归档）
--     level = 0,             -- 本赛季已通关最高等级（1 基）
--     lastCityID = 0, lastLevel = 0, lastPrestigeId = -1,
--     daily = { day = <worldTime>, count = 0 },
--     rngState = 0,          -- LCG 状态（可注入种子）
--     stats = { wins = 0, loses = 0, runs = 0 },
--     active = nil | {      -- 进行中的一次参战（断线重进可幂等续推）
--        cityID, arenaID, levelIndex, prestige, round, totalRounds,
--        wins, cost, startedDay,
--        battles = { {triggerId, monsterDeck, lvl, atk, def, loots}, ... },  -- 配置快照
--        rewards = { {type, num, id}, ... },   -- 本次已累计发放的奖励（结算窗展示）
--     },
--   }
--   store.battle = { kind="arena", round, totalRounds, triggerId, levelId, ally,
--                    monsters={uid...}, monsterIds={...}, participants, ... }
--     —— 复用 battle.prepareReq 读取的会话结构，结算由本模块包装 battle.tick 完成。
--
-- 【与 init.lua / battle.lua 的接线（只读，不改它们）】
--   * 本文件在 require 时把 logic.battle.tick 包一层：只有 store.battle.kind=="arena"
--     才走 M.arenaTick，其余原样调用原 battle.tick。init.lua 心跳是
--     `require("logic.battle").tick(ctx)` 动态取函数，所以包装生效；
--     init.lua 只需把 "logic.arena" 加进 modules 列表即可自动合并 M.ROUTES。
--   * 请求解析：枚举 eEnterArenaCSC/eJoinArenaCSC 去掉 e 后带尾巴 C，和消息类
--     EnterArenaCS/JoinArenaCS 对不上 → 建议 Lead 在 init.lua CLASS_OVERRIDE
--     补 MapMsg_pb = { eEnterArenaCSC="EnterArenaCS", eJoinArenaCSC="JoinArenaCS" }。
--     未补时本模块 handler 也会用 ctx.raw 自行解码兜底（req 为 nil 时）。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C      = require "logic.const"
local battle = require "logic.battle"

local M = {}

local P    = C.prop
local MapPB = C.pb.Map
local ThingPB = C.pb.Thing
local BattlePB = C.pb.Battle
local Err  = C.pb.Err

local OK          = Err.eErrOK
local E_INVALID   = Err.eInvalidNum
local E_NULL      = Err.eErrNullObject
local E_OPWRONG   = Err.eOperationWrong
local E_INELIGIBLE = Err.eIneligible
local E_SILVER    = Err.eErrNotEnoughSilver
local E_PRESTIGE  = Err.eErrPrestigeLevelInsufficient

-- REWARD_TYPE（base/global.dec:1061-1085）
local REWARD_SILVER   = 2
local REWARD_RESOUCE  = 5
local REWARD_PRESTIGE = 6

-- 【离线规则】每日参战上限（客户端无此配置，见文件头）
M.DAILY_LIMIT   = 3
-- 【离线规则】每场敌方单位数
M.ENEMY_COUNT   = 3
-- 【离线规则】胜率基准与等级修正
M.BASE_WIN_RATE = 0.5
M.LVL_WIN_STEP  = 0.05
M.MIN_WIN_RATE  = 0.10
M.MAX_WIN_RATE  = 0.95

-- DataPropID（app/thing/DataPropID.dec）
local DATA_DAILY_STAMINA = 31    -- DATA_DAILY_LEFT_MONTH_U_D
local DATA_WIN_ARENA     = 104   -- DATA_TOTAL_WIN_ARENA_U_D

--------------------------------------------------------------------------------
-- 配置读取（真机有客户端全局表；单测里 stub _G.<CfgName>，缺配置安全降级）
--------------------------------------------------------------------------------
local function cfgGet(name, id)
    local cfg = rawget(_G, name)
    if type(cfg) ~= "table" then return nil end
    if type(cfg.get) == "function" then
        local ok, row = pcall(cfg.get, cfg, id)
        if ok and type(row) == "table" then return row end
        return nil
    end
    if type(cfg.datebase) == "table" then
        local row = cfg.datebase[id]
        if type(row) == "table" then return row end
    end
    return nil
end
M.cfgGet = cfgGet

local function cfgAll(name)
    local cfg = rawget(_G, name)
    if type(cfg) ~= "table" then return nil end
    if type(cfg.getAll) == "function" then
        local ok, rows = pcall(cfg.getAll, cfg)
        if ok and type(rows) == "table" then return rows end
    end
    if type(cfg.datebase) == "table" then return cfg.datebase end
    return nil
end

local function worldTime(store)
    local user = type(store) == "table" and store.user or nil
    return tonumber(user and user.worldTime) or 0
end

-- 轻量取 user：**不调用 thing.ensureUser**（它会把 silver<=0 重置成起步资金 50000，
-- 会让「银币刚好花光」的玩家在奖励结算时凭空多出 5 万银币，也会让 0 银币通过报名校验）。
local function ensureUserLite(store)
    store.user = store.user or {}
    local user = store.user
    user.props = user.props or {}
    if not user.uid or user.uid == 0 then
        local ok, StoreMod = pcall(require, "data.store")
        if ok and type(StoreMod) == "table" and type(StoreMod.allocUid) == "function" then
            local okA, uid = pcall(StoreMod.allocUid, store, "thing")
            if okA and tonumber(uid) then user.uid = uid end
        end
    end
    return user
end

local function deepCopy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do out[k] = deepCopy(val) end
    return out
end

--------------------------------------------------------------------------------
-- 存档状态
--------------------------------------------------------------------------------
function M.ensure(store)
    if type(store) ~= "table" then return {} end
    if type(store.arena) ~= "table" then store.arena = {} end
    local a = store.arena
    a.points       = tonumber(a.points) or 0
    a.lastPrestige = tonumber(a.lastPrestige) or 0
    a.level        = tonumber(a.level) or 0
    a.seasonId     = tonumber(a.seasonId) or 0
    a.seasonStart  = tonumber(a.seasonStart) or 0
    if type(a.seasonKey) ~= "string" then a.seasonKey = "" end
    a.lastCityID     = tonumber(a.lastCityID) or 0
    a.lastLevel      = tonumber(a.lastLevel) or 0
    a.lastPrestigeId = tonumber(a.lastPrestigeId) or -1
    a.rngState       = tonumber(a.rngState) or 0
    if type(a.daily) ~= "table" then a.daily = {} end
    a.daily.day   = tonumber(a.daily.day) or -1
    a.daily.count = tonumber(a.daily.count) or 0
    if type(a.stats) ~= "table" then a.stats = {} end
    a.stats.wins  = tonumber(a.stats.wins) or 0
    a.stats.loses = tonumber(a.stats.loses) or 0
    a.stats.runs  = tonumber(a.stats.runs) or 0
    if a.active ~= nil and type(a.active) ~= "table" then a.active = nil end
    return a
end

-- 换月（worldTime 变化）重置每日参战次数；返回是否改动
function M.ensureDaily(store)
    local a = M.ensure(store)
    local day = worldTime(store)
    if a.daily.day ~= day then
        a.daily.day = day
        a.daily.count = 0
        return true
    end
    return false
end

-- 注入随机种子（测试/联调用）；之后本存档的胜率掷点可复现
function M.setSeed(store, seed)
    local a = M.ensure(store)
    local s = math.floor(math.abs(tonumber(seed) or 1)) % 2147483646 + 1
    a.rngState = s
    return s
end

-- 存档内 LCG：返回 [0, n-1]
local function rngNext(store, n)
    local a = M.ensure(store)
    local s = tonumber(a.rngState) or 0
    if s <= 0 then
        local uid = tonumber(store.account and store.account.userId) or 1
        s = (uid * 100003 + 7919) % 2147483646 + 1
    end
    s = (s * 16807) % 2147483647
    a.rngState = s
    return s % (n or 1000)
end

--------------------------------------------------------------------------------
-- 赛季解析（与 ArenaWnd.dec:70-84 的 getCurEntry 完全同口径）
--------------------------------------------------------------------------------
function M.resolveSeason(cityID, time)
    local cityCfg = cfgGet("CityConfig", cityID)
    if type(cityCfg) ~= "table" then return nil end
    local entries = cityCfg.arena
    if type(entries) ~= "table" then return nil end
    time = tonumber(time) or 0
    local entry
    for _, v in ipairs(entries) do
        if type(v) == "table" then
            local sm = tonumber(v.startMonth)
            local em = v.endMonth
            if sm and sm <= time and (em == nil or em == -1 or time < (tonumber(em) or 0)) then
                entry = v
                break
            end
        end
    end
    if not entry then return nil end
    local arenaID = tonumber(entry.id)
    if not arenaID then return nil end
    local arenaCfg = cfgGet("ArenaConfig", arenaID)
    if type(arenaCfg) ~= "table" then return nil end
    local levels = arenaCfg.levels
    if type(levels) ~= "table" or #levels == 0 then return nil end
    return {
        cityID = cityID,
        arenaID = arenaID,
        entry = entry,
        arenaCfg = arenaCfg,
        levels = levels,
    }
end

-- 赛季变化时归档上赛季积分并清空本赛季进度
function M.syncSeason(store, season)
    local a = M.ensure(store)
    local key = tostring(season.arenaID) .. ":" .. tostring(season.entry.startMonth or 0)
    if a.seasonKey ~= key then
        if a.seasonKey ~= "" then
            a.lastPrestige = a.points
        end
        a.seasonKey   = key
        a.seasonId    = season.arenaID
        a.seasonStart = tonumber(season.entry.startMonth) or 0
        a.points      = 0
        a.level       = 0
        a.active      = nil
        if type(store.battle) == "table" and store.battle.kind == "arena" then
            store.battle = nil
        end
        return true
    end
    return false
end

--------------------------------------------------------------------------------
-- 声望值 / 声望等级（与 logic/part.lua 的 PrestigePartSC 权威口径一致）
--------------------------------------------------------------------------------
function M.prestigeValue(store, id)
    id = tonumber(id) or 0
    if id == 0 then return 0 end
    local over = nil
    if type(store) == "table" and type(store.task) == "table"
        and type(store.task.prestige) == "table" then
        over = tonumber(store.task.prestige[id])
    end
    local seed = 100
    local cfg = cfgGet("PrestigeConfig", id)
    if type(cfg) == "table" then
        local lv2 = tonumber(cfg.lv2) or 0
        if lv2 > 0 then seed = math.max(1, math.floor(lv2 / 4)) else seed = 0 end
    end
    local v = over or 0
    if seed > v then v = seed end
    return v
end

function M.prestigeLevel(store, id)
    local val = M.prestigeValue(store, id)
    local cfg = cfgGet("PrestigeConfig", id)
    if type(cfg) ~= "table" then
        -- 无配置：按声望值粗判（纯推断兜底）
        if val >= 3200 then return 2 end
        if val > 0 then return 1 end
        return 0
    end
    local function th(k) return tonumber(cfg[k]) or 0 end
    if val < th("lv1") then return 0 end
    if val < th("lv2") then return 1 end
    if val < th("lv3") then return 2 end
    if val < th("lv4") then return 3 end
    if val < th("lv5") then return 4 end
    if val < th("lv6") then return 5 end
    return 6
end

local function validatePrestige(store, levelCfg, prestige)
    local list = levelCfg and levelCfg.prestiges
    if type(list) ~= "table" or #list == 0 then
        -- 该等级不要求选声望：客户端固定发 -1（ArenaWnd.dec:162-168）
        if prestige == -1 then return nil end
        return E_INVALID
    end
    local picked
    for _, e in ipairs(list) do
        if type(e) == "table" and tonumber(e.prestige) == prestige then
            picked = e
            break
        end
    end
    if not picked then return E_INVALID end
    local needLv = tonumber(picked.prestigeLvl) or 0
    if prestige > 0 and needLv > 0 then
        local curLv = M.prestigeLevel(store, prestige)
        if curLv < needLv then return E_PRESTIGE end
    end
    return nil
end

--------------------------------------------------------------------------------
-- 阵容 / 角色
--------------------------------------------------------------------------------
function M.hasLineup(store)
    if type(store) ~= "table" or type(store.actors) ~= "table" then return false end
    for uid, a in pairs(store.actors) do
        if type(a) == "table" and a.kind ~= "descent" then
            return true
        end
    end
    return false
end

local function pickAlly(store)
    local uid = tonumber(battle.allyUid(store)) or 0
    local actors = type(store) == "table" and store.actors or nil
    if type(actors) == "table" and actors[uid] then return uid end
    local ids = {}
    if type(actors) == "table" then
        for k, a in pairs(actors) do
            if type(k) == "number" and type(a) == "table" and a.kind ~= "descent" then
                ids[#ids + 1] = k
            end
        end
    end
    table.sort(ids)
    if ids[1] then return ids[1] end
    return uid
end

local function actorLevelOf(store, uid)
    local a = store.actors and store.actors[uid]
    local props = type(a) == "table" and a.props or nil
    local lv = tonumber(props and props[P.CREATURE_PROP_LVL]) or 0
    if lv <= 0 then lv = tonumber(a and a.level) or 0 end
    if lv <= 0 then lv = 1 end
    return lv
end

local function teamLevel(store, participants)
    local sum, n = 0, 0
    for _, uid in ipairs(participants or {}) do
        sum = sum + actorLevelOf(store, uid)
        n = n + 1
    end
    if n == 0 then
        local uid = pickAlly(store)
        sum = actorLevelOf(store, uid)
        n = 1
    end
    return sum / n
end

--------------------------------------------------------------------------------
-- 敌方怪物（离线替身，见文件头）
--------------------------------------------------------------------------------
local monsterCache = {}

local function collectMonsters(minL, maxL)
    local rows = cfgAll("MonstersConfig") or cfgAll("MonsterConfig")
    if type(rows) ~= "table" then return {} end
    local jobCfg = rawget(_G, "JobConfig")
    local ids = {}
    for rid, row in pairs(rows) do
        local id = tonumber(rid)
        if id and type(row) == "table" then
            local lvl = tonumber(row.lvl) or 0
            if lvl >= minL and lvl <= maxL then
                local model = row.model
                local mh = tonumber(row.mainhand) or 0
                local hp = tonumber(row.hp) or 0
                local wall = tonumber(row.isWall) or 0
                local ok = type(model) == "string" and model ~= "" and mh == 0 and hp == 0 and wall == 0
                if ok and type(jobCfg) == "table" and type(jobCfg.get) == "function" then
                    local occ = tonumber(row.occu) or 0
                    local okJ, job = pcall(jobCfg.get, jobCfg, occ)
                    ok = okJ and type(job) == "table" and job.bfmodel == model
                end
                if ok then ids[#ids + 1] = id end
            end
        end
    end
    table.sort(ids)
    return ids
end

local function enemyIdsFor(store, battleCfg, count)
    local lvl = type(battleCfg) == "table" and battleCfg.lvl or nil
    local minL = tonumber(type(lvl) == "table" and lvl[1]) or 1
    local maxL = tonumber(type(lvl) == "table" and lvl[2]) or minL
    if maxL < minL then minL, maxL = maxL, minL end
    local key = tostring(minL) .. ":" .. tostring(maxL)
    local cand = monsterCache[key]
    if not cand then
        cand = collectMonsters(minL, maxL)
        monsterCache[key] = cand
    end
    local ids = {}
    if #cand == 0 then return ids end
    local n = math.min(count or M.ENEMY_COUNT, #cand)
    local start = rngNext(store, #cand)
    for i = 1, n do
        ids[i] = cand[((start + i - 1) % #cand) + 1]
    end
    return ids
end

--------------------------------------------------------------------------------
-- 战斗帧构造（复用 battle.lua 暴露的属性构造器与站位表）
--------------------------------------------------------------------------------
local function newFrame(cmd, sub, msg)
    return { cmdID = cmd, subID = sub, msg = msg }
end

local function emit(ctx, frame)
    if frame and frame.msg ~= nil then
        ctx.respond(frame.cmdID, frame.subID, frame.msg)
    end
end

local function brushUserProp(uid, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = tonumber(uid) or 0
    msg.propID = propID
    msg.valueType = 0
    msg.intValue = value
    return msg
end

-- 构造一回合的起始帧：CreatePlayerMsgSC(我方) + CreateMonsterMsgSC×N + 我方战场属性
--   + BattleInitSC + BattlePrepareSC。每回合都重建我方 Player：上一回合/上一场战斗结束时
--   Battle:destroy() 会把它从 thingTable_ 清掉，不补就下一回合 BattlePrepareSC 取不到生物。
local function buildRoundStart(store, sess)
    local out = {}
    out[#out + 1] = newFrame(C.cmd.THING, ThingPB.eCreatePlayerSC,
        battle.buildAllyPlayerMsg(store, sess.ally))
    local ids = sess.monsterIds or {}
    for i, mid in ipairs(ids) do
        local mrow = cfgGet("MonstersConfig", mid) or cfgGet("MonsterConfig", mid) or {}
        local sc = pbwrap.new("ThingMsg_pb", "CreateMonsterMsgSC")
        sc.uid = sess.monsters[i] or (battle.MON_UID_BASE + i)
        sc.name = tostring(mrow.name or ("怪物" .. tostring(mid)))
        pbwrap.fillRepeated(sc, "creaturePublicProps", battle._creatureProps(mrow, sc.uid))
        local tile = battle.ENEMY_TILES[i] or battle.ENEMY_TILES[#battle.ENEMY_TILES]
        -- TEAM.ENEMY = 1（base/global.dec）
        pbwrap.fillRepeated(sc, "battlePublicProps", battle._battleProps(tile.x, tile.y, 1, 1))
        out[#out + 1] = newFrame(C.cmd.THING, ThingPB.eCreateMonsterSC, sc)
    end

    local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
    brush.uid = sess.ally
    local propIds, vals = {}, {}
    local function put(propId, v)
        propIds[#propIds + 1] = propId
        vals[#vals + 1] = v
    end
    put(P.BATTLE_PROP_TILEX, battle.ALLY_TILE.x)
    put(P.BATTLE_PROP_TILEY, battle.ALLY_TILE.y)
    put(P.BATTLE_PROP_TEAM, 0)
    put(P.BATTLE_PROP_GROUP, 0)
    put(P.BATTLE_PROP_TURN, 0)
    put(P.BATTLE_PROP_MOVNUM, 1)
    put(P.BATTLE_PROP_ACTNUM, 1)
    put(P.BATTLE_PROP_ATKNUM, 1)
    put(P.BATTLE_PROP_AATKNUM, 1)
    put(P.BATTLE_PROP_MOV, 3)
    put(P.BATTLE_PROP_AP, 10)
    pbwrap.fillRepeated(brush, "propID", propIds)
    pbwrap.fillRepeated(brush, "intValue", vals)
    out[#out + 1] = newFrame(C.cmd.THING, ThingPB.eBrushPropsSC, brush)

    local init = pbwrap.new("BattleMsg_pb", "BattleInitSC")
    init.levelid = sess.levelId
    init.triggerId = sess.triggerId
    out[#out + 1] = newFrame(C.cmd.BATTLE, BattlePB.eBattleInitSC, init)

    local pre = pbwrap.new("BattleMsg_pb", "BattlePrepareSC")
    pbwrap.fillRepeated(pre, "creatures", { sess.ally })
    pre.finished = 1
    out[#out + 1] = newFrame(C.cmd.BATTLE, BattlePB.eBattlePrepareSC, pre)
    return out
end

-- 为 active 的第 round 回合建 store.battle（battle.prepareReq 会接着发 BattleStartSC）
local function makeRoundSession(store, active, round)
    local battles = active.battles or {}
    local bcfg = battles[round] or {}
    local triggerId = tonumber(bcfg.triggerId) or 0
    local row = cfgGet("TriggersConfig", triggerId)
    local levelId = battle.levelIdOf(row)
    local ids = enemyIdsFor(store, bcfg, M.ENEMY_COUNT)
    local monsters = {}
    local base = battle.MON_UID_BASE + (round or 1) * 100
    for i = 1, #ids do monsters[i] = base + i end
    local ally = pickAlly(store)
    local sess = {
        kind = "arena",
        arenaCityID = active.cityID,
        arenaLevelIndex = active.levelIndex,
        arenaPrestige = active.prestige,
        round = round,
        totalRounds = active.totalRounds,
        triggerId = triggerId,
        levelId = levelId,
        resultId = tonumber(row and row.result_id) or 0,
        ally = ally,
        monsters = monsters,
        monsterIds = ids,
        participants = { ally },
        endPending = false,
    }
    store.battle = sess
    return sess
end

--------------------------------------------------------------------------------
-- 奖励读取与发放
--------------------------------------------------------------------------------
local function lootRewardsOf(lootId)
    lootId = tonumber(lootId) or 0
    if lootId <= 0 then return {} end
    local row = cfgGet("LootConfig", lootId)
    if type(row) ~= "table" then return {} end
    local out = {}
    if type(row.rewards) == "table" then
        for _, r in ipairs(row.rewards) do
            if type(r) == "table" then
                local t = tonumber(r.type) or 0
                if t > 0 then
                    out[#out + 1] = { type = t, num = tonumber(r.num) or 0, id = tonumber(r.id) or 0 }
                end
            end
        end
        return out
    end
    for i = 1, 20 do
        local t = tonumber(row["lt" .. i .. "_type"]) or 0
        if t == 0 then break end
        out[#out + 1] = {
            type = t,
            num  = tonumber(row["lt" .. i .. "_param1"]) or 0,
            id   = tonumber(row["lt" .. i .. "_param2"]) or 0,
        }
    end
    return out
end

function M.pickLootId(battleCfg, prestige)
    local loots = type(battleCfg) == "table" and battleCfg.loots or nil
    if type(loots) ~= "table" then return 0 end
    local fallback
    for _, e in ipairs(loots) do
        if type(e) == "table" then
            local p = tonumber(e.prestige) or -1
            if p == prestige then return tonumber(e.loot) or 0 end
            if p == -1 then fallback = tonumber(e.loot) or 0 end
        end
    end
    if fallback then return fallback end
    local first = loots[1]
    return type(first) == "table" and (tonumber(first.loot) or 0) or 0
end

local function addRewardEntry(list, t, num, id)
    id = id or 0
    for _, r in ipairs(list) do
        if r.type == t and (r.id or 0) == id then
            r.num = r.num + num
            return
        end
    end
    list[#list + 1] = { type = t, num = num, id = id }
end

-- 发放一组奖励（银币/资源/声望），并把展示条目并入 accList
-- @return changes { silverAfter=, res={[id]=add}, prestige={[id]=add}, data=bool }
local function grantRewards(store, rewards, accList)
    local changes = { res = {}, prestige = {}, data = false }
    for _, r in ipairs(rewards or {}) do
        local t, num, id = tonumber(r.type) or 0, tonumber(r.num) or 0, tonumber(r.id) or 0
        if t > 0 and num > 0 then
            if t == REWARD_SILVER then
                changes.silver = (changes.silver or 0) + num
            elseif t == REWARD_RESOUCE then
                if id == 0 then
                    changes.silver = (changes.silver or 0) + num
                else
                    changes.res[id] = (changes.res[id] or 0) + num
                end
            elseif t == REWARD_PRESTIGE then
                if id > 0 then
                    changes.prestige[id] = (changes.prestige[id] or 0) + num
                end
            end
            addRewardEntry(accList, t, num, id)
        end
    end

    if (changes.silver or 0) > 0 then
        local user = ensureUserLite(store)
        local props = user.props
        local cur = tonumber(props[P.USER_PROP_SILVER] or user.silver) or 0
        local after = cur + changes.silver
        props[P.USER_PROP_SILVER] = after
        user.silver = after
        changes.silverAfter = after
    end

    for id, add in pairs(changes.res) do
        store.resources = store.resources or {}
        local cur = store.resources[id]
        if type(cur) ~= "table" then
            cur = { value = tonumber(cur) or 0, gen = 0, lastYear = 0, curYear = 0 }
            store.resources[id] = cur
        end
        cur.value = (tonumber(cur.value) or 0) + add
    end

    for id, add in pairs(changes.prestige) do
        local cur = M.prestigeValue(store, id)
        store.task = store.task or {}
        store.task.prestige = store.task.prestige or {}
        store.task.prestige[id] = cur + add
    end
    return changes
end

local function buildPrestigePartSC(store)
    local msg
    local okT, task = pcall(require, "logic.task")
    if okT and type(task) == "table" and type(task.buildPrestigePartSC) == "function" then
        local ok, m = pcall(task.buildPrestigePartSC, store)
        if ok and type(m) == "table" then msg = m end
    end
    if not msg then
        local okP, part = pcall(require, "logic.part")
        if okP and type(part) == "table" and type(part.buildPrestigePartSC) == "function" then
            local ok, m = pcall(part.buildPrestigePartSC, store)
            if ok and type(m) == "table" then msg = m end
        end
    end
    return msg
end

-- 奖励/状态变化后的刷新帧（顶栏银币 / 声望部件 / 资源栏 / DataPart）
local function buildRefreshFrames(store, changes)
    local out = {}
    if not changes then return out end
    local user = store.user or {}
    if changes.silverAfter ~= nil then
        out[#out + 1] = newFrame(C.cmd.THING, ThingPB.eBrushPropSC,
            brushUserProp(user.uid, P.USER_PROP_SILVER, changes.silverAfter))
    end
    if type(changes.prestige) == "table" and next(changes.prestige) ~= nil then
        local msg = buildPrestigePartSC(store)
        if msg then
            out[#out + 1] = newFrame(C.cmd.THING, ThingPB.ePrestigeRefreshSC, msg)
        end
    end
    if type(changes.res) == "table" and next(changes.res) ~= nil then
        local okP, part = pcall(require, "logic.part")
        if okP and type(part) == "table"
            and type(part.buildResourcePartSC) == "function"
            and type(part.resourceEntries) == "function" then
            local okB, sc = pcall(function()
                return part.buildResourcePartSC(part.resourceEntries(store))
            end)
            if okB and sc then
                out[#out + 1] = newFrame(C.cmd.THING, ThingPB.eResourceRefreshSC, sc)
            end
        end
    end
    if changes.data then
        local okP, part = pcall(require, "logic.part")
        if okP and type(part) == "table"
            and type(part.buildDataPartSC) == "function"
            and type(part.dataEntries) == "function" then
            local okB, sc = pcall(function()
                return part.buildDataPartSC(store, part.dataEntries(store))
            end)
            if okB and sc then
                out[#out + 1] = newFrame(C.cmd.THING, ThingPB.eDataRefreshSC, sc)
            end
        end
    end
    return out
end

--------------------------------------------------------------------------------
-- 胜率掷点（【离线规则】见文件头）
--------------------------------------------------------------------------------
function M.rollWin(store, sess, battleCfg)
    local lvl = type(battleCfg) == "table" and battleCfg.lvl or nil
    local minL = tonumber(type(lvl) == "table" and lvl[1]) or 1
    local maxL = tonumber(type(lvl) == "table" and lvl[2]) or minL
    if maxL < minL then minL, maxL = maxL, minL end
    local enemyLvl = minL + rngNext(store, maxL - minL + 1)
    local participants = (sess and sess.participants) or { sess and sess.ally }
    local myLvl = teamLevel(store, participants)
    local rate = M.BASE_WIN_RATE + (myLvl - enemyLvl) * M.LVL_WIN_STEP
    if rate < M.MIN_WIN_RATE then rate = M.MIN_WIN_RATE end
    if rate > M.MAX_WIN_RATE then rate = M.MAX_WIN_RATE end
    local roll = rngNext(store, 1000)
    return roll < math.floor(rate * 1000 + 0.5)
end

--------------------------------------------------------------------------------
-- 心跳推进：arena 会话的回合结算 / 连战推进
--
-- 由 logic/battle.tick 的包装调用（见文件末尾），返回待发帧数组
-- { {cmdID=, subID=, msg=}, ... }（与 battle.tick 同契约）。
--------------------------------------------------------------------------------
function M.arenaTick(ctx)
    ctx = ctx or {}
    local store = ctx.store or {}
    local sess = store.battle
    if type(sess) ~= "table" or sess.kind ~= "arena" then return nil end
    if not sess.endPending then return nil end
    if sess.rewarded then
        store.battle = nil
        return nil
    end
    sess.rewarded = true

    local out = {}
    local function push(cmd, sub, msg)
        out[#out + 1] = newFrame(cmd, sub, msg)
    end

    local a = M.ensure(store)
    local active = type(a.active) == "table" and a.active or nil
    local round = tonumber(sess.round) or (active and tonumber(active.round)) or 1
    local total = tonumber(sess.totalRounds) or (active and tonumber(active.totalRounds)) or round
    if total < round then total = round end

    local battles = active and active.battles or nil
    local battleCfg = type(battles) == "table" and battles[round] or nil

    local win = M.rollWin(store, sess, battleCfg)

    -- 1) 本回合奖励（仅胜利）
    local changes
    if win then
        if not active then
            active = { wins = 0, rewards = {}, round = round, totalRounds = total, levelIndex = sess.arenaLevelIndex or 1 }
            a.active = active
        end
        active.rewards = type(active.rewards) == "table" and active.rewards or {}
        local lootId = M.pickLootId(battleCfg, tonumber(active.prestige) or tonumber(sess.arenaPrestige) or -1)
        local rewards = lootRewardsOf(lootId)
        changes = grantRewards(store, rewards, active.rewards)

        active.wins = (tonumber(active.wins) or 0) + 1
        a.points = (tonumber(a.points) or 0) + 1
        a.stats.wins = (a.stats.wins or 0) + 1
        store.datas = store.datas or {}
        store.datas[DATA_WIN_ARENA] = (tonumber(store.datas[DATA_WIN_ARENA]) or 0) + 1
        changes.data = true

        -- 成就埋点：t10031 贵族竞技场胜场（真实达标只记真实胜利）
        local okA, ach = pcall(require, "logic.achievement")
        if okA and type(ach) == "table" and type(ach.recordEvent) == "function" then
            pcall(ach.recordEvent, store, "t10031", 1,
                { store = store, store_dirty = ctx.store_dirty })
        end
    end

    local winTeam = win and 0 or 1   -- TEAM.ALLY=0 / TEAM.ENEMY=1（base/global.dec）

    if win and round < total then
        -- 2) 还有下一回合：BattleEndSC(isEnd=0) 弹 ArenaNextWaitWnd，随后立即发下一回合 Init/Prepare
        local e = pbwrap.new("BattleMsg_pb", "BattleEndSC")
        e.resvered = 0
        e.isEnd = 0
        push(C.cmd.BATTLE, BattlePB.eBattleEndSC, e)

        if active then
            active.round = round + 1
            a.active = active
            local nextSess = makeRoundSession(store, active, round + 1)
            for _, f in ipairs(buildRoundStart(store, nextSess)) do out[#out + 1] = f end
        else
            store.battle = nil
        end
        for _, f in ipairs(buildRefreshFrames(store, changes)) do out[#out + 1] = f end
        if ctx.store_dirty then pcall(ctx.store_dirty) end
        print(string.format("[ARENADBG] 竞技场回合胜 round=%d/%d 进入下一回合 trigger=%s",
            round, total, tostring(sess.triggerId)))
        return out
    end

    -- 3) 最后一回合（或失败）：收尾结算
    local e = pbwrap.new("BattleMsg_pb", "BattleEndSC")
    e.resvered = 0
    e.isEnd = 1
    push(C.cmd.BATTLE, BattlePB.eBattleEndSC, e)

    local r = pbwrap.new("BattleMsg_pb", "BattleResultSC")
    r.win = winTeam
    r.triggerId = tonumber(sess.triggerId) or 0
    r.battleIndex = 0
    r.taskType = 0
    if win and active then
        local wins = tonumber(active.wins) or 0
        r.battleIndex = wins > 0 and (wins - 1) or 0   -- 客户端显示连胜 = battleIndex + 1
        for _, rw in ipairs(active.rewards or {}) do
            local m = r.rewards:add()
            m.type = tonumber(rw.type) or 0
            m.reward1 = tonumber(rw.num) or 0
            m.reward2 = tonumber(rw.id) or 0
        end
    end
    -- mvps：只填真实存在于存档的角色（BattleResultWnd 会用 uid 去 thingTable_ 取角色）
    local mvps = {}
    for _, uid in ipairs(battle.participants(sess)) do
        if store.actors and store.actors[uid] then
            mvps[#mvps + 1] = uid
        end
    end
    for _, uid in ipairs(mvps) do
        local mvp = r.mvps:add()
        mvp.actorUId = uid
        mvp.mvpFlg = 0
        mvp.killCount = 1
        mvp.exp = 0
        mvp.realAddExp = 0
    end
    push(C.cmd.BATTLE, BattlePB.eBattleResultSC, r)

    -- 4) 收尾状态
    local cleared = win and round >= total
    if active then
        a.lastCityID = tonumber(active.cityID) or a.lastCityID
        a.lastLevel = tonumber(active.levelIndex) or a.lastLevel
        a.lastPrestigeId = tonumber(active.prestige) or a.lastPrestigeId
        if cleared and (tonumber(active.levelIndex) or 0) > (tonumber(a.level) or 0) then
            a.level = tonumber(active.levelIndex)
        end
    end
    if win then
        a.lastPrestige = a.points or 0
    else
        a.stats.loses = (a.stats.loses or 0) + 1
    end
    a.active = nil
    store.battle = nil
    store.lastBattleTrigger = tonumber(sess.triggerId) or store.lastBattleTrigger

    for _, f in ipairs(buildRefreshFrames(store, changes)) do out[#out + 1] = f end
    if ctx.store_dirty then pcall(ctx.store_dirty) end
    print(string.format("[ARENADBG] 竞技场结算 win=%s round=%d/%d trigger=%s silver=%s prestige=%s",
        tostring(win), round, total, tostring(sess.triggerId),
        tostring(changes and changes.silverAfter), tostring(store.task and store.task.prestige and "ok" or "-")))
    return out
end

--------------------------------------------------------------------------------
-- 请求解码兜底（CLASS_OVERRIDE 未登记时 init.parseRequest 返回 nil）
--------------------------------------------------------------------------------
local function ensureReq(ctx, req, clsName)
    if type(req) == "table" then return req end
    if type(ctx) == "table" and type(ctx.raw) == "string" then
        local ok, m = pcall(pbwrap.decode, "MapMsg_pb", clsName, ctx.raw)
        if ok and type(m) == "table" then return m end
    end
    return nil
end

local function respondEnter(ctx, cityID, open, over, a)
    local sc = pbwrap.new("MapMsg_pb", "EnterArenaSC")
    sc.cityID = tonumber(cityID) or 0
    sc.open = open
    sc.over = over
    sc.battle = tonumber(a and a.daily and a.daily.count) or 0
    sc.prestige = tonumber(a and a.points) or 0
    sc.level = tonumber(a and a.level) or 0
    sc.lastPrestige = tonumber(a and a.lastPrestige) or 0
    ctx.respond(C.cmd.MAP, MapPB.eEnterArenaCSC, sc)
    return nil
end

local function respondJoin(ctx, cityID, errCode)
    local sc = pbwrap.new("MapMsg_pb", "JoinArenaSC")
    sc.cityID = tonumber(cityID) or 0
    sc.errCode = errCode
    ctx.respond(C.cmd.MAP, MapPB.eJoinArenaCSC, sc)
    return nil
end

--------------------------------------------------------------------------------
-- eEnterArenaCSC(3003/1004) → EnterArenaSC
--------------------------------------------------------------------------------
function M.enterArenaReq(ctx, req)
    local store = ctx.store or {}
    req = ensureReq(ctx, req, "EnterArenaCS")
    local cityID = tonumber(req and req.cityID) or 0
    local a = M.ensure(store)
    M.ensureDaily(store)

    local season = M.resolveSeason(cityID, worldTime(store))
    if not season then
        print(string.format("[ARENADBG] 开窗失败 city=%s（无城市/无当季竞技场配置）", tostring(cityID)))
        return respondEnter(ctx, cityID, 0, 1, a)
    end
    M.syncSeason(store, season)
    a.lastCityID = cityID
    print(string.format("[ARENADBG] 开窗 city=%d arenaID=%d 今日已战=%d 积分=%d 等级=%d",
        cityID, season.arenaID, a.daily.count or 0, a.points or 0, a.level or 0))
    return respondEnter(ctx, cityID, 1, 0, a)
end

--------------------------------------------------------------------------------
-- eJoinArenaCSC(3003/1005) → JoinArenaSC + 扣银币 + 第 1 回合战斗帧
--------------------------------------------------------------------------------
function M.joinArenaReq(ctx, req)
    local store = ctx.store or {}
    req = ensureReq(ctx, req, "JoinArenaCS")
    local cityID = tonumber(req and req.cityID) or 0
    local prestige = tonumber(req and req.prestige)
    if prestige == nil then prestige = -1 end
    local levelRaw = tonumber(req and req.level) or -1
    local levelIndex = levelRaw + 1          -- 客户端发 level-1（GameController.dec:988）

    local a = M.ensure(store)
    local season = M.resolveSeason(cityID, worldTime(store))
    if not season then
        print(string.format("[ARENADBG] 参战拒绝 city=%s 无当季赛季", tostring(cityID)))
        return respondJoin(ctx, cityID, E_NULL)
    end
    M.syncSeason(store, season)
    M.ensureDaily(store)

    local levelCfg = season.levels[levelIndex]
    if type(levelCfg) ~= "table" then
        print(string.format("[ARENADBG] 参战拒绝 city=%d 非法等级 levelIndex=%d", cityID, levelIndex))
        return respondJoin(ctx, cityID, E_NULL)
    end
    local battles = levelCfg.battles
    if type(battles) ~= "table" or #battles == 0 then
        return respondJoin(ctx, cityID, E_OPWRONG)
    end

    local perr = validatePrestige(store, levelCfg, prestige)
    if perr then
        print(string.format("[ARENADBG] 参战拒绝 city=%d prestige=%d 校验失败 err=%d", cityID, prestige, perr))
        return respondJoin(ctx, cityID, perr)
    end

    -- 幂等/防重放：已有进行中的参战
    local active = a.active
    if type(active) == "table" then
        if tonumber(active.cityID) == cityID and tonumber(active.levelIndex) == levelIndex
            and tonumber(active.prestige) == prestige then
            -- 同一请求重放：不再扣费/扣次数，只补发当前回合起始帧
            respondJoin(ctx, cityID, OK)
            local sess = store.battle
            if type(sess) == "table" and sess.kind == "arena" and tonumber(sess.round) == tonumber(active.round) then
                if not sess.endPending then
                    for _, f in ipairs(buildRoundStart(store, sess)) do emit(ctx, f) end
                end
            else
                local newSess = makeRoundSession(store, active, tonumber(active.round) or 1)
                for _, f in ipairs(buildRoundStart(store, newSess)) do emit(ctx, f) end
            end
            print(string.format("[ARENADBG] 参战重放(幂等) city=%d level=%d round=%s",
                cityID, levelIndex, tostring(active.round)))
            return nil
        end
        print("[ARENADBG] 参战拒绝：已有进行中的参战")
        return respondJoin(ctx, cityID, E_OPWRONG)
    end

    -- 阵容
    if not M.hasLineup(store) then
        print("[ARENADBG] 参战拒绝：没有可出战角色")
        return respondJoin(ctx, cityID, E_INELIGIBLE)
    end
    -- 体力门（客户端 ArenaWnd.dec:153-159 同口径；离线不消耗 31）
    if (tonumber(store.datas and store.datas[DATA_DAILY_STAMINA]) or 0) <= 0 then
        print("[ARENADBG] 参战拒绝：DATA_DAILY_LEFT_MONTH_U_D <= 0")
        return respondJoin(ctx, cityID, E_INELIGIBLE)
    end
    -- 每日次数（离线规则）
    if (tonumber(a.daily.count) or 0) >= M.DAILY_LIMIT then
        print(string.format("[ARENADBG] 参战拒绝：今日次数已用尽 %d/%d", a.daily.count, M.DAILY_LIMIT))
        return respondJoin(ctx, cityID, E_INELIGIBLE)
    end

    -- 银币（直接用 store.user，不经过 thing.ensureUser，避免 silver<=0 被重置成 50000）
    local user = ensureUserLite(store)
    local cost = tonumber(levelCfg.silver) or 0
    local silver = tonumber(user.props[P.USER_PROP_SILVER] or user.silver) or 0
    if silver < cost then
        print(string.format("[ARENADBG] 参战拒绝：银币不足 有=%d 需=%d", silver, cost))
        return respondJoin(ctx, cityID, E_SILVER)
    end
    local after = silver - cost
    user.props[P.USER_PROP_SILVER] = after
    user.silver = after

    -- 扣次数 + 建 active
    a.daily.count = (tonumber(a.daily.count) or 0) + 1
    a.stats.runs = (tonumber(a.stats.runs) or 0) + 1
    a.lastCityID = cityID
    a.lastLevel = levelIndex
    a.lastPrestigeId = prestige
    a.active = {
        cityID = cityID,
        arenaID = season.arenaID,
        levelIndex = levelIndex,
        prestige = prestige,
        round = 1,
        totalRounds = #battles,
        wins = 0,
        cost = cost,
        startedDay = worldTime(store),
        battles = deepCopy(battles),
        rewards = {},
    }

    -- 回 JoinArenaSC(OK)
    respondJoin(ctx, cityID, OK)
    -- 顶栏银币
    emit(ctx, newFrame(C.cmd.THING, ThingPB.eBrushPropSC,
        brushUserProp(user.uid, P.USER_PROP_SILVER, after)))

    -- 第 1 回合战斗帧
    local sess = makeRoundSession(store, a.active, 1)
    for _, f in ipairs(buildRoundStart(store, sess)) do emit(ctx, f) end
    if ctx.store_dirty then pcall(ctx.store_dirty) end
    print(string.format("[ARENADBG] 参战成功 city=%d arenaID=%d level=%d prestige=%d cost=%d 银币=%d 今日=%d/%d rounds=%d enemies=%d",
        cityID, season.arenaID, levelIndex, prestige, cost, after, a.daily.count, M.DAILY_LIMIT,
        #battles, #(sess.monsterIds or {})))
    return nil
end

--------------------------------------------------------------------------------
-- 心跳挂钩：包装 logic.battle.tick（只拦 kind=="arena" 的会话）
--------------------------------------------------------------------------------
do
    if not battle.__arenaWrapped and type(battle.tick) == "function" then
        local origTick = battle.tick
        battle.__arenaWrapped = true
        battle.tick = function(ctx)
            local store = ctx and ctx.store
            local sess = store and store.battle
            if type(sess) == "table" and sess.kind == "arena" then
                local ok, out = pcall(M.arenaTick, ctx)
                if ok then return out end
                print("[ARENADBG] arenaTick 失败: " .. tostring(out))
                return nil
            end
            return origTick(ctx)
        end
    end
end

--------------------------------------------------------------------------------
-- 路由导出（与 init.lua modules 自动合并机制兼容）
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.MAP, MapPB.eEnterArenaCSC, M.enterArenaReq,
      "进入城市竞技场 -> EnterArenaSC(open/over/cityID/battle/prestige/level/lastPrestige)" },
    { C.cmd.MAP, MapPB.eJoinArenaCSC,  M.joinArenaReq,
      "竞技场参战 -> JoinArenaSC + 扣银币 + 离线 3 回合战斗（BattleInit/Prepare/End/Result）" },
}

return M
