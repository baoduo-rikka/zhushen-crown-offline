--------------------------------------------------------------------------------
-- const.lua —— logic 层用到的常量集中出口
--
-- 【硬性规则】不硬编码任何 cmdID / subID / 枚举数字 / 属性号。
-- 全部从客户端自带的 pb_lua/*.dec 与 app/thing/ThingPropID.dec 里取，
-- 这样服务端与客户端永远同源，客户端更新后不会静默错位。
--
-- 已核对的真实值（用于人工 sanity check，代码里仍走查表）：
--   GlobalMsgDef_pb: eLoginMsg = 2000 (GlobalMsgDef_pb.dec:82)
--                    eGameMsg  = 3000 (GlobalMsgDef_pb.dec:85)
--                    eThingMsg = 3001 (GlobalMsgDef_pb.dec:88)
--   ErrCodeDef_pb:   eErrOK   = 1    (ErrCodeDef_pb.dec:45-47)
--   LoginMsg_pb:     eLoginReq = 1001 / eLoginRet = 1002
--                    eGetServerListReq = 1005 / eGetServerListRet = 1006
--   GameMsg_pb:      eCreateRoleReq = 1001 / eCreateRoleRet = 1002
--                    eLoginGameReq  = 1003 / eLoginGameRet  = 1004
--                    eRoleNameReq   = 1005 / eRoleNameRet   = 1006
--                    eDescentReq    = 1007 / eDescentRet    = 1008
--                    eInitGame      = 1009
--                    eHeartBeat     = 2001
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"

local M = {}

--------------------------------------------------------------------------------
-- pb 模块出口（用名字引用，不记数字）
--------------------------------------------------------------------------------
M.pb = {
    Global = pbwrap.mod("GlobalMsgDef_pb"),
    Err    = pbwrap.mod("ErrCodeDef_pb"),
    Login  = pbwrap.mod("LoginMsg_pb"),
    Game   = pbwrap.mod("GameMsg_pb"),
    Thing  = pbwrap.mod("ThingMsg_pb"),
    -- 城堡：CastlePartSC 走单独的模块号 eCastleMsg(3009)，不在 eThingMsg 里
    Castle = pbwrap.mod("CastlelMsg_pb"),
    -- 地图：MapPointsSC 走 eMapMsg(3006)
    Map    = pbwrap.mod("MapMsg_pb"),
    -- 任务：eTaskMsg(3005)，ListAvailableTaskSC / SyncTaskDetailSC 都在这里
    Task   = pbwrap.mod("TaskMsg_pb"),
    -- 战斗：eBattleMsg(3002)，BattleInitSC/BattlePrepareSC/BattleStartSC/BattleEndSC 等
    Battle = pbwrap.mod("BattleMsg_pb"),
    -- 交易：eTradeMsg(3007)，ShopBuyCS/ShopBuySC 共用 subID 1000（见 logic/trade.lua）
    Trade  = pbwrap.mod("TradeMsg_pb"),
    -- 社交：eSocialMsg(4000)，排行榜 / 邮件 / 服务器时间（见 logic/social.lua）
    Social = pbwrap.mod("SocialMsg_pb"),
    -- 佣兵团：eMercenaryMsg(7000)，改名 / 旗帜 / 解锁（见 logic/mercenary.lua）
    Mercenary = pbwrap.mod("MercenaryMsg_pb"),
    -- 酒馆招募：eRecruitMsg(3004)，RecruitOpen/Select/LaidOff（见 logic/recruit.lua）
    Recruit = pbwrap.mod("RecruitMsg_pb"),
    -- v6：装备工坊强化/洗练/打造（eWorkSkillMsg=3011，见 logic/workskill.lua）
    WorkSkill = pbwrap.mod("WorkSkillMsg_pb"),
    -- v6：理发师（eBarberMsg=7001，见 logic/services.lua）
    Barber = pbwrap.mod("BarberMsg_pb"),
    -- v7：神殿/神血（eGodBloodMsg=3019，见 logic/temple.lua）
    GodBlood = pbwrap.mod("GodBoodMsg_pb"),
    -- v7：庄园/工坊（eManorMsg=3015，见 logic/manor.lua）
    Manor = pbwrap.mod("ManorMsg_pb"),
}

-- 模块号（cmdID）
M.cmd = {
    LOGIN = M.pb.Global.eLoginMsg,   -- 2000
    GAME  = M.pb.Global.eGameMsg,    -- 3000
    THING = M.pb.Global.eThingMsg,   -- 3001
    CASTLE = M.pb.Global.eCastleMsg, -- 3009（CastlePartSC / 建神 / 改城堡名都在这里）
    MAP    = M.pb.Global.eMapMsg,    -- 3006（MapPointsSC 地图点下发）
    TASK   = M.pb.Global.eTaskMsg,   -- 3005（任务列表 / 任务详情）
    BATTLE = M.pb.Global.eBattleMsg, -- 3002（战斗：Init/Prepare/Start/End/Result）
    TRADE  = M.pb.Global.eTradeMsg,  -- 3007（商店购买：ShopBuyCS→ShopBuySC 同 subID）
    SOCIAL = M.pb.Global.eSocialMsg, -- 4000（排行榜 / 邮件 / 服务器时间）
    MERCENARY = M.pb.Global.eMercenaryMsg, -- 7000（佣兵团改名 / 旗帜）
    RECRUIT = M.pb.Global.eRecruitMsg, -- 3004（酒馆招募 / 解雇，见 logic/recruit.lua）
    WORKSKILL = M.pb.Global.eWorkSkillMsg, -- 3011（装备强化/洗练/打造，见 logic/workskill.lua）
    BARBER = M.pb.Global.eBarberMsg,       -- 7001（理发师，见 logic/services.lua）
    GODBLOOD = M.pb.Global.eGodBloodMsg,   -- 3019（神殿神血供奉，见 logic/temple.lua）
    MANOR = M.pb.Global.eManorMsg,         -- 3015（庄园/食品加工厂，见 logic/manor.lua）
}

--------------------------------------------------------------------------------
-- 属性号 ThingPropID
--
-- 客户端把它定义成全局表（app/thing/ThingPropID.dec:1 `ThingPropID = {`），
-- 在真机进程里客户端早已加载；纯 Lua 单测里由这里 require 一次。
--------------------------------------------------------------------------------
local function loadThingPropID()
    local g = rawget(_G, "ThingPropID")
    if g then return g end
    pcall(require, "app.thing.ThingPropID")
    return rawget(_G, "ThingPropID")
end

M.prop = loadThingPropID()
if not M.prop then
    error("const: 无法加载 ThingPropID（app/thing/ThingPropID.dec）")
end

--------------------------------------------------------------------------------
-- 属性数组的映射基准（由 thingfactory.dec 的循环逆推，见 pbwrap.dense 注释）
--
--   userProps[i]      -> propId  USER_PROP_USERID + i - 1   => base = USER_PROP_USERID - 1
--   creatureProps[i]  -> propId  CREATURE_PROP_MIN + i      => base = CREATURE_PROP_MIN
--   actorProps[i]     -> propId  ACTOR_PROP_MIN + i         => base = ACTOR_PROP_MIN
--------------------------------------------------------------------------------
M.base = {
    userProps     = M.prop.USER_PROP_USERID - 1,   -- 244 - 1 = 243
    creatureProps = M.prop.CREATURE_PROP_MIN,      -- 2
    actorProps    = M.prop.ACTOR_PROP_MIN,         -- 131
}

--------------------------------------------------------------------------------
-- 发送范围（把数组填满到这些上限，避免客户端按绝对 propId 读时拿到 nil）
-- 依据：客户端 Thing:getProp 对缺失键返回 0（thing.dec:101-107），
-- 但 ipairs 遇到 nil 会截断数组（thingfactory.dec:117/152/155），
-- 所以必须**连续**填到上限。
--------------------------------------------------------------------------------
M.range = {
    userProps     = { from = M.prop.USER_PROP_USERID, to = M.prop.USER_PROP_MAX - 1 },
    creatureProps = { from = M.prop.CREATURE_PROP_MIN + 1, to = M.prop.CREATURE_PROP_MAX - 1 },
    actorProps    = { from = M.prop.ACTOR_PROP_MIN + 1, to = M.prop.ACTOR_PROP_MAX - 1 },
}

--------------------------------------------------------------------------------
-- 离线版固定文案
--------------------------------------------------------------------------------
M.OFFLINE = {
    serverName = "离线服",
    serverAddr = "127.0.0.1",   -- 被 LocalSocket 忽略，但不能为空（GetServerListRet 是 required）
    serverPort = 1,
    userName   = "player",
    token      = "offline",
    leagueName = "自由佣兵团",
}

--------------------------------------------------------------------------------
-- 功能开关（默认值 = 已由真机验证安全的状态）
--
-- 约定：任何「理论安全但未上真机」的推送都放这里，默认 false；
--       Lead 真机验证通过后再逐个打开，避免在未验证版本上叠加变量。
--------------------------------------------------------------------------------
-- 离线版启动策略
--   autoCreateRole = true  —— 登录时若还没有角色，服务端直接建号并让客户端
--   进主界面（LoginGameRet.actorUid = 0，RunGameState.dec:756-772 的分支）。
--   为什么默认开：本作成品的建角色界面依赖 LoginWnd 的弹窗链，而该链在
--   完全离线（无公告/无实名/无热更）环境下会留下无法回收的全屏模态层，
--   真机实测点击全失效。跳过 UI 直接给号，是单机版最稳的路径。
--   想保留"手动建角色"体验时把这里改 false 即可（服务端已同时支持）。
M.OFFLINE.autoCreateRole = true
M.OFFLINE.defaultRoleName = "无名者"

-- 离线起始经济与时间
--   startWorldTime >= 19 是硬性要求：CityConfig 里 weaponshop/armorshop 的
--   startMonth 为 19，世界时间不到 19 时城市建筑列表只剩酒馆/转职。
M.OFFLINE.startWorldTime = 25
M.OFFLINE.startSilver = 50000
M.OFFLINE.startCrystal = 500
-- 战斗组「队伍」只有 6 个槽位（编队页 3×2）。默认编队只放前 6 人，
-- 余下的人 findInGroup → -1（未出战），才能被学校选成候补教师（NurseryCtrl.dec:440-464）。
M.OFFLINE.teamSlots = 6

-- 离线起始资源（key = resources 表里的 resourcesID，value = 数量）
--   14  砂岩   SCRIPT_RESOURCE_NAME_14  item_icon_shayan.png
--   15  木材   SCRIPT_RESOURCE_NAME_15  item_icon_mucai.png
--   24  金刚   SCRIPT_RESOURCE_NAME_24  item_icon_jinggang.png
--   101 花钢岩 SCRIPT_RESOURCE_NAME_101 item_icon_huagangyan.png
-- 依据：城堡升级消耗来自 LootConfig（键是 loot_group_id），实测条目
--   36001(1→2) 银币480 + 24×14 + 12×15
--   36002(2→3) 银币1270 + 63×14 + 32×15
--   36003(3→4) 银币2780 + 140×14 + 69×15   ← 与真机截图完全一致
--   36004(4→5) 银币12600 + 440×14 + 38×101 + 315×15
--   36005(5→6) 银币21000 + 420×14 + 125×101 + 525×15
-- 离线版没有采矿/砍伐产出链，不给种子就会永远卡在「材料 0/0，确定按钮灰」。
-- 9999 覆盖到 36005；后续更高等级若不够，改这一行即可（存档里已有的值不会被覆盖，
-- 见 thing.lua 的 ensureResources 只在 <=0 时补）。
M.OFFLINE.startResources = {
    [14] = 9999,
    [15] = 9999,
    [24] = 9999,
    [101] = 9999,
    -- 历练「出发」按钮：PracticeCostWnd.dec:187-214 onSure → UIRewardHelper.checkCostEnough(costList, true)
    --   走 ResourcePart:getResValue(id) 比对，缺行=0 → sureBtn_ 灰、点了也没反应（真机 v3_t9：
    --   银币 50/50000、粮食 130/0、鱼 2/0 → 确定灰）。资源 id：3=粮食(RESOURCE_FOOD_TYPE,
    --   global.dec:1237)、18=鱼(resources 配置 item_icon_yu.png)。离线版没有种地/捕鱼产出链，
    --   和城堡材料一样给种子，否则历练永远发不了车。
    [3] = 9999,
    [18] = 9999,
}

M.FEATURE = {
    -- 世界时间同步 ThingMsg_pb.eWordTimeUpdated
    -- 风险已排除（见 logic/part.lua 的 WorldTimeUpdated 段与实现笔记 §12），
    -- 但仍等 M1 真机验收通过后再开。
    worldTimeOnLogin = false,
}

-- 新建角色默认使用的 actor 配置行（app/cfg/data/actors.dec -> actors.lua 的 id）
-- id=1: name=SCRIPT_ACTOR_NAME_1, occu=99, sex=1, lvl=1, hp=2, age=240(月)
-- occu=99 在 jobs 表里存在（jobid=99, bfmodel="chuxinzhe"），保证
-- Actor:getModle() 里 JobConfig:get(occ) 不为 nil（actor.dec:35-36）。
M.DEFAULT_ACTOR_CFG_ID = 1

-- 列表操作枚举（app/base/global.dec: OPERATE = {ADD=1, REMOVE=2, UPDATE=0}）
-- 用于 ActorPartSC.op：加角色 / 摘角色。
M.OPERATE = {
    UPDATE = 0,
    ADD    = 1,
    REMOVE = 2,
}

-- 角色职业状态枚举（app/base/global.dec: ActorCareerStatus，行号 1325-1340）
-- 只列离线版用到的几个；其余语义见 global.dec。
M.CAREER = {
    IN_TEAM       = 0,   -- 在编队
    BORN          = 1,
    UNDERAGE      = 2,   -- 未成年
    DIE_YOUNG     = 3,
    WAIT_JOIN     = 4,   -- 已成年、可入队（招募进来的角色用这个）
    MATE          = 5,
    WAIT_RETAIN   = 6,
    RETIREMENT    = 7,
    LAID_OFF      = 8,   -- 已解雇
    LAID_OFF_CLAN = 9,
    DISCARD       = 10,
    DEAD          = 11,
}

return M
