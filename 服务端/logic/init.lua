--------------------------------------------------------------------------------
-- init.lua —— logic 层的统一入口：注册全部路由 + 提供 ctx / 分发便捷函数
--
-- 【路由解析顺序】显式注入 > protocol.router（proto-dev 的正式实现）> router_min
--   本文件不硬依赖任何一方，因此协议层未就绪时也能独立单测。
--   真机 Boot 只需要：
--       local Logic = require("logic.init")
--       Logic.install()                       -- 自动找 protocol.router
--    或者显式：
--       Logic.install(require("protocol.router"))
--
-- 【ctx 契约】ctx = { role=, store=, respond=function(cmdID, subID, msg) end,
--                     parse=function(cmdID, subID, rawBytes)->req, store_dirty=function() end }
--   logic 层的 handler 一律用 ctx.respond 下发响应（一条请求可能回多个模块的消息）。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C = require "logic.const"
local MARRIAGE_MOD = pbwrap.mod("MarryMsg_pb")
local CLAN_MOD = pbwrap.mod("ClanMsg_pb")
local ACHIEVEMENT_MOD = pbwrap.mod("AchievementMsg_pb")

local M = {}

M.pbwrap = pbwrap
M.const = C

--------------------------------------------------------------------------------
-- 1. 反向映射：cmdID + subID -> 请求消息类
--
-- 不写死任何映射表，靠**命名约定**自动推导：
--   GameMsg_pb 里 eCreateRoleReq = 1001 且存在消息类 CreateRoleReq
--   => (3000, 1001) 的请求类是 GameMsg_pb.CreateRoleReq
-- 这样客户端加消息时服务端不需要改代码。
--------------------------------------------------------------------------------
local CMD_MODULE = {
    [C.cmd.LOGIN] = { mod = "LoginMsg_pb", tbl = C.pb.Login },
    [C.cmd.GAME]  = { mod = "GameMsg_pb",  tbl = C.pb.Game },
    [C.cmd.THING] = { mod = "ThingMsg_pb", tbl = C.pb.Thing },
    [C.cmd.TASK]  = { mod = "TaskMsg_pb",  tbl = C.pb.Task },
    [C.cmd.BATTLE] = { mod = "BattleMsg_pb", tbl = C.pb.Battle },
    -- 地图：ClickMapCS/MoveCSC/LeaveCiytCS 都在 eMapMsg(3003)
    -- 之前缺这一项，导致 ClickMapCS 的 mapPoint/triggerId 解析成 nil，
    -- 所有点位都被当成 START_POINT(城市 100)（战斗根本进不去的直接原因）。
    [C.cmd.MAP]   = { mod = "MapMsg_pb",   tbl = C.pb.Map },
    -- 交易：ShopBuyCS 在 eTradeMsg(3007)。不登记这一项时 handler 收到的
    -- req 永远是 nil（parseRequest 找不到类名 → 购买参数全 0，真机实测
    -- [TRADEDBG] 打印 shop=nil item=0）。
    [C.cmd.TRADE] = { mod = "TradeMsg_pb", tbl = C.pb.Trade },
    -- 社交：排行榜 GetRankListCS(1005) / 邮件 MailListCS(1001) / 服务器时间(3001)
    [C.cmd.SOCIAL] = { mod = "SocialMsg_pb", tbl = C.pb.Social },
    -- 佣兵团：SetMercenaryCS / UnlockMercenaryCS 都在 7000
    [C.cmd.MERCENARY] = { mod = "MercenaryMsg_pb", tbl = C.pb.Mercenary },
    -- 城堡：模块名比惯例多一个 l（CastlelMsg_pb），不登记这一项时
    -- requestClassName(3009,...) 恒为 nil ⇒ CastleSetNameCS/LevelUpCS 的参数
    -- 全被丢成 0，起名变空串、升级永远升城堡本体。
    [C.cmd.CASTLE] = { mod = "CastlelMsg_pb", tbl = C.pb.Castle },
    -- 酒馆招募（3004）：RecruitOpenCS / RecruitSelectCS / LaidOffActorCS / MakeChildCS
    -- 枚举名去 e 后与消息类名完全一致（RecruitMsg_pb.luac 实测），无需 CLASS_OVERRIDE。
    [C.cmd.RECRUIT] = { mod = "RecruitMsg_pb", tbl = C.pb.Recruit },
    -- 婚配(3008)与家族(3010)：不登记时婚配请求解析为 nil，提亲/庆祝等所有参数都会丢失。
    [C.pb.Global.eMarryMsg or 3008] = { mod = "MarryMsg_pb", tbl = MARRIAGE_MOD },
    [C.pb.Global.eClanMsg or 3010] = { mod = "ClanMsg_pb", tbl = CLAN_MOD },
    -- 成就与爵位(7002)：请求也要先解析 goal 才能开始/领取。
    [C.pb.Global.eAchievementMsg or 7002] = { mod = "AchievementMsg_pb", tbl = ACHIEVEMENT_MOD },
    -- v6 装备工坊 WorkSkillMsg(3011)：15 条强化/洗练/打造/附魔请求（logic/workskill.lua）
    [C.pb.Global.eWorkSkillMsg or 3011] = { mod = "WorkSkillMsg_pb", tbl = pbwrap.mod("WorkSkillMsg_pb") },
    -- v6 理发师 BarberMsg(7001)：解锁/设置外观（logic/services.lua）
    [C.pb.Global.eBarberMsg or 7001] = { mod = "BarberMsg_pb", tbl = pbwrap.mod("BarberMsg_pb") },
    -- v7 神殿神血 GodBloodMsg(3019)：开启/自动等级/供奉（logic/temple.lua）
    [C.pb.Global.eGodBloodMsg or 3019] = { mod = "GodBoodMsg_pb", tbl = pbwrap.mod("GodBoodMsg_pb") },
    -- v7 庄园/工坊 ManorMsg(3015)：开窗/建造/配方（logic/manor.lua）
    [C.pb.Global.eManorMsg or 3015] = { mod = "ManorMsg_pb", tbl = pbwrap.mod("ManorMsg_pb") },
}

-- subIdToClass[mod][subID] = "消息类名"
local subIdToClass = {}

-- protobuf.Message(desc) 返回的是 **可调用的 table**（protobuf.dec:869-912：
-- `local ns = setmetatable({}, message_meta._member)` 且 `_member.__call = _InitMethod`），
-- 不是 function。所以判定「是不是消息类」不能只看 type(v)=="function"，
-- 否则反向映射表会是空的（这个坑实际踩到过：CreateRoleReq.name 解析不出来）。
local function isMessageClass(v)
    if type(v) == "function" then return true end
    if type(v) == "table" and v.SerializeToString ~= nil then return true end
    return false
end

local function buildReverseMap()
    for _, info in pairs(CMD_MODULE) do
        if not subIdToClass[info.mod] then
            local rev = {}
            local tbl = info.tbl
            for k, v in pairs(tbl) do
                if type(k) == "string" and type(v) == "number" and k:sub(1, 1) == "e" then
                    local cand = k:sub(2)          -- eCreateRoleReq -> CreateRoleReq
                    if isMessageClass(tbl[cand]) then
                        rev[v] = cand
                    end
                end
            end
            subIdToClass[info.mod] = rev
        end
    end
end
buildReverseMap()

--------------------------------------------------------------------------------
-- 1b. 命名不一致的例外表（枚举名去掉 e 后 != 消息类名）
--
-- 反向映射靠命名约定，但客户端有若干处对不上，例如：
--   MapMsg_pb: eMapClickPointCS=1000  <->  类名 ClickMapCS（不是 MapClickPointCS）
-- 这种必须显式登记，否则 parseRequest 返回 nil、handler 拿到 req=nil，
-- 会把所有地图点都当成默认城市（真机表现：点任何点都弹同一个城市）。
--------------------------------------------------------------------------------
local CLASS_OVERRIDE = {
    MapMsg_pb = {
        eMapClickPointCS = "ClickMapCS",
        -- v6 竞技场：两条枚举去掉 e 后带 CSC 尾巴，真类名是 EnterArenaCS/JoinArenaCS
        -- （不登记时 logic/arena.lua 用 ctx.raw 自解码兜底，登记后走常规 parseRequest）
        eEnterArenaCSC = "EnterArenaCS",
        eJoinArenaCSC  = "JoinArenaCS",
        -- v7 神像突破：枚举带 CSC 尾巴，真类名 GodBreakCS
        eGodBreakCSC   = "GodBreakCS",
    },
    -- 商店购买：枚举叫 eShopBugCSC（客户端历史拼写），消息类却叫 ShopBuyCS，
    -- 去掉 e 之后的 "ShopBugCSC" 在模块里不存在 → 不显式登记就 req=nil
    -- （真机 [TRADEDBG] 实测 shop=nil item=0，len=9 的帧被丢弃）。
    TradeMsg_pb = {
        eShopBugCSC = "ShopBuyCS",
        -- 爵位购买：枚举 eBuyTitleCSC 去掉 e 后仍带尾巴，真类名 BuyTitleCS。
        eBuyTitleCSC = "BuyTitleCS",
    },
    -- 社交模块两处对不上（枚举名去掉 e 后不是类名）：
    --   eReqGetRankList=1005 → "ReqGetRankList"（不存在），真类名 GetRankListCS
    --   eMailList=1001       → "MailList"（不存在），真类名 MailListCS
    -- 不登记的话 parseRequest 返回 nil，排行榜只会拿到 rankType=0（声望榜），
    -- 而且点其它榜都画成同一份数据。
    SocialMsg_pb = {
        eReqGetRankList = "GetRankListCS",
        eMailList       = "MailListCS",
        eReadMail       = "ReadMailCS",
        eTakeMail       = "TakeMailCS",
        eDeleteMail     = "DeleteMailCS",
    },
    -- 佣兵团：两个请求枚举都多带了一个 C 尾巴，去 e 后对不上任何类：
    --   eSetMercenaryCSC=1001  → "SetMercenaryCSC"（不存在），真类名 SetMercenaryCS
    --   eUnLockMercenaryCSC    → "UnLockMercenaryCSC"（连大小写都不对），真类名 UnlockMercenaryCS
    -- 不登记 ⇒ req=nil ⇒ 改名/换旗全被回落成存档旧值（真机 [MERCDBG]
    -- name=自由佣兵团 flag=1 就是这么来的：明明点了确认，服务端读到的却是空请求）。
    MercenaryMsg_pb = {
        eSetMercenaryCSC     = "SetMercenaryCS",
        eUnLockMercenaryCSC  = "UnlockMercenaryCS",
    },
    -- 城堡：起名回包枚举也多一个 C 尾巴
    --   eCastleSetNameCSC=1004 → "CastleSetNameCSC"（不存在），真类名 CastleSetNameCS
    -- 不登记 ⇒ req=nil ⇒ 玩家输入的名字读不到（服务端只会回存档里的旧名）。
    CastlelMsg_pb = {
        eCastleSetNameCSC = "CastleSetNameCS",
        -- 训练所：同名 CSC 都要去掉尾巴才能对上类
        eCastleOpenNurseryCSC        = "OpenNurseryCS",
        eCastleOpenPracticeCSC       = "OpenPracticeCS",
        eCastleOpenLearnSkillCSC     = "OpenLearnSkillCS",
        eCastleNurserySetTeacherCSC  = "SetNurseryTeachersCS",
        eCastleNurserySetRunCSC      = "SetNurseryRunCS",
        eCastleNurserySetStudentsCSC = "SetNurseryStudentsCS",
        eCastlePracticeSetCSC        = "SetPracticeCS",
        eCastlePracticeReturnCSC     = "ReturnPracticeCS",
        eCastlePracticeTakeCSC       = "TakePracticeCS",
        eCastlePracticeSetOutCSC     = "SetOutPracticeCS",
        eCastleSetLearnSkillCSC      = "SetLearnSkillCS",
        -- v7 神殿/先祖：枚举名与真实类名存在 CSC/拼写差异
        eCastleBuildGodCSC          = "CastleBuildGodCS",
        eCastleDeleteGodCSC         = "CastleDeleteGodCS",
        eCastleOpenAcientCSC        = "CastleOpenAncientCS",
        eCastleAddAncientCSC        = "CastleAddAncientCS",
        eCastleRemoveAncientCSC     = "CastleRemoveAncientCS",
        eCastleAncientBindChildCSC  = "CastleAncientBindChildCS",
        eCastleBuyAncientSoltCSC    = "CastleBuyAncientSoltCS",
        eCastleSetGodPhotoCSC       = "CastleBuildGodCS",
    },
    -- Thing 模块：枚举名去掉 e 后都多一个 C 尾巴，对不上消息类名
    --   eCreateActorGroupCSC=1020 → "CreateActorGroupCSC"（不存在），真类名 CreateActorGroupCS
    --   eDeleteActorGroupCSC=1021 → "DeleteActorGroupCSC"（不存在），真类名 DeleteActorGroupCS
    --   eRestCSC=1065             → "RestCSC"（不存在），真类名 UserRestCSC
    -- 不登记 ⇒ req=nil ⇒ groupId/actorIds 全读成 0 → 保存进错的组（真机学校候补队列为空）。
    ThingMsg_pb = {
        eCreateActorGroupCSC = "CreateActorGroupCS",
        eDeleteActorGroupCSC = "DeleteActorGroupCS",
        eRestCSC             = "UserRestCSC",
        -- 成长：枚举 eEquipSkillCSC 去掉 e 后多一个 C；真类名 EquipSkillCS。
        eEquipSkillCSC       = "EquipSkillCS",
        -- 成就称号：SetTitleCS 的枚举名虽已一致，显式登记便于编码器解析。
        eSetTitleCS          = "SetTitleCS",
        -- v6 治疗：枚举 eCureActorCSC 多一个 C 尾巴，真类名 CureActorCS（logic/services.lua）
        eCureActorCSC        = "CureActorCS",
    },
    -- v6 婚配扩展：这两条枚举在客户端复用了别的请求类（见 文档/v6/marriage-ext.md §6.1）
    MarryMsg_pb = {
        eMatchmakerBatchRecommendCS = "MatchmakerRecommendCS",
        eSendLoveLetterToHoldMateCS = "SendLoveLetterCS",
    },
    -- v6 装备工坊：三条枚举名去 e 后与类名不符（logic/workskill.lua）
    WorkSkillMsg_pb = {
        eWorkSkillDischantCSC              = "WorkSkillDischantCS",
        eWorkSkillComCSC                   = "WorkSkillComCS",
        eWorkSkillRandomEnchantmentDebugCS = "WorkSkillRandomEnchantmentCS",
    },
    -- v6 理发师：两条枚举名与类名顺序不同（logic/services.lua）
    BarberMsg_pb = {
        eBarberSetDescentCSC    = "SetBarberDescentCS",
        eBarberUnlockDescentCSC = "UnlockBarberDescentCS",
    },
    -- v7 神血：两条请求枚举带 CSC 尾巴，真类名 DoConsecrateCS/OpenGodCS
    GodBoodMsg_pb = {
        eDoConsecrateCSC = "DoConsecrateCS",
        eOpenGodCSC      = "OpenGodCS",
    },
    -- 成就：枚举以 CSC 结尾，去掉 e 仍是 AchievementTakeCSC / AchievementStartCSC，
    -- 而实际请求消息类没有末尾的 C。缺映射会把 goal 解析成 0。
    AchievementMsg_pb = {
        eAchievementTakeCSC  = "AchievementTakeCS",
        eAchievementStartCSC = "AchievementStartCS",
    },
}
do
    local byMod = {}
    for _, info in pairs(CMD_MODULE) do byMod[info.mod] = info.tbl end
    for mod, map in pairs(CLASS_OVERRIDE) do
        local rev, tbl = subIdToClass[mod], byMod[mod]
        if rev and tbl then
            for enumName, clsName in pairs(map) do
                local sub = tbl[enumName]
                if type(sub) == "number" and tbl[clsName] then rev[sub] = clsName end
            end
        end
    end
end

M.isMessageClass = isMessageClass

-- 取 (cmdID, subID) 对应的请求消息类名；找不到返回 nil
function M.requestClassName(cmdID, subID)
    local info = CMD_MODULE[cmdID]
    if not info then return nil end
    local rev = subIdToClass[info.mod]
    return rev and rev[subID] or nil
end

-- 解析请求字节串为消息对象；失败返回 nil（handler 拿到 req=nil 也必须能工作）
function M.parseRequest(cmdID, subID, rawBytes)
    local clsName = M.requestClassName(cmdID, subID)
    if not clsName then return nil end
    local info = CMD_MODULE[cmdID]
    local ok, msg = pcall(pbwrap.decode, info.mod, clsName, rawBytes)
    if ok then return msg end
    return nil
end

--------------------------------------------------------------------------------
-- 2. 路由解析
--------------------------------------------------------------------------------
local function defaultRouter()
    if M.router then return M.router end
    local ok, r = pcall(require, "protocol.router")
    if ok and type(r) == "table" and r.on and r.dispatch then
        return r
    end
    return require("logic.router_min")
end

M.routerName = nil

function M.resolveRouter()
    if M.router then return M.router end
    local ok, r = pcall(require, "protocol.router")
    if ok and type(r) == "table" and r.on and r.dispatch then
        M.routerName = "protocol.router"
        M.router = r
    else
        M.routerName = "logic.router_min"
        M.router = require("logic.router_min")
    end
    return M.router
end

--------------------------------------------------------------------------------
-- 3. 注册全部 handler
--------------------------------------------------------------------------------
local login = require "logic.login"
local world = require "logic.world"
local battle = require "logic.battle"
local trade = require "logic.trade"
local social = require "logic.social"
local mercenary = require "logic.mercenary"
local castle = require "logic.castle"
local task   = require "logic.task"
local thing  = require "logic.thing"

local L, G = C.pb.Login, C.pb.Game

-- 路由表：{ cmdID, subID, handler, 说明 }
M.ROUTES = {
    -- ① 登录服务器
    { C.cmd.LOGIN, L.eLoginReq,         login.loginReq,         "登录请求 -> LoginRet(qInfo.userId/userToken)" },
    { C.cmd.LOGIN, L.eGetServerListReq, login.getServerListReq, "取服务器列表 -> GetServerListRet" },

    -- ③ 登录游戏服（回 4 帧，顺序不可变）
    { C.cmd.GAME,  G.eLoginGameReq,     login.loginGameReq,     "登录游戏服 -> CreateUserSC + CreateActorSC + GetDescentSC + LoginGameRet" },

    -- ④ 建角色
    { C.cmd.GAME,  G.eRoleNameReq,      login.roleNameReq,      "随机角色名 -> RoleNameRet.name" },
    { C.cmd.GAME,  G.eDescentReq,       login.descentReq,       "随机血统角色 -> CreateActorSC + GetDescentSC + DescentRet.uid" },
    { C.cmd.GAME,  G.eCreateRoleReq,    login.createRoleReq,    "建角色 -> CreateRoleRet" },

    -- ⑤ 心跳（客户端不注册响应 handler，无需回包）
    { C.cmd.GAME,  G.eHeartBeat,        login.heartBeat,        "心跳（无响应，见 login.lua 文件头 ⑤）" },

    -- ⑥ 任务：城市任务栏打开时客户端会发 eListAvailableTaskCS(cityId)
    --    v3：走 logic.task（两槽位语义），不能再走 world.listAvailableTaskReq ——
    --    world 的 SyncTaskDetailSC 会把 6 条城市任务全塞进 tasks，污染主线/支线槽位
    --    （文档/v3/task-mainline.md §4.1）。
    { C.cmd.TASK,  C.pb.Task.eListAvailableTaskCS, task.listAvailableTaskReq,
      "城市可接任务 -> ListAvailableTaskSC + SyncTaskDetailSC（两槽位）" },

    -- ⑦ 移动：点地图上的远处据点 → eMoveCSC → MovMapPointSC（id 复用，见 world.moveReq 注释）
    { C.cmd.MAP,   C.pb.Map.eMoveCSC,   world.moveReq,
      "移动地图点 -> MovMapPointSC（到点后客户端自动点开该点）" },
    { C.cmd.MAP,   C.pb.Map.eMapClickPointCS, world.clickMapReq,
      "点城市点(3006/1000) -> OpenCiytSC(cityID)，否则 CityWnd 永远不会弹" },
    -- ⑦b 休息（地图左侧沙漏）：客户端确认后发 UserRestCSC(3001/1065)。
    --    不回这条时 1065 永远 0 响应帧，时间卡死（v3 首次真机实测）。
    { C.cmd.THING, C.pb.Thing.eRestCSC, world.restReq,
      "休息 -> 世界时间 +1 月（ThingBrushPropMsgSC(254) + UserRestCSC 确认）" },

-- ⑦c 编队/候补队列保存：CreateActorGroupCS(1020) / DeleteActorGroupCS(1021)。
--    不回时学校候补教师队列（groupId=17）永远为空 → 「没有符合条件的教师」。
{ C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC, thing.createActorGroupReq,
      "保存队伍组 -> CreateActorGroupSC（存 store.actorGroups，登录后补发）" },
{ C.cmd.THING, C.pb.Thing.eDeleteActorGroupCSC, thing.deleteActorGroupReq,
      "删除队伍组 -> DeleteActorGroupSC" },

    -- ⑧ 战斗：客户端布阵完成后自己发 eBattlePrepareCS(3002/1024)
    --    服务端据此回 BattleStartSC + EndSC + ResultSC（离线 v1 自动判胜）
    { C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, battle.prepareReq,
      "布阵完成 -> BattleStartSC + BattleEndSC + BattleResultSC" },
    -- ⑨ 结算窗「确定」：BattleSkipCS -> BattleEndSC(isEnd=1) 收尾并退回地图
    { C.cmd.BATTLE, C.pb.Battle.eBattleSkipCS, battle.skipReq,
      "结算确定 -> BattleEndSC(收尾)  " },

    -- ⑩ 商店购买：ShopBuyCS 与 ShopBuySC 共用 subID（TradeMsg_pb.eShopBugCSC=1000）
    { C.cmd.TRADE,  C.pb.Trade.eShopBugCSC, trade.shopBuyReq,
      "商店购买 -> ShopBuySC + ThingBrushPropMsgSC(银币/水晶)" },

    -- ⑪ 社交（4000）：佣兵团窗口「排行榜」页的转圈就是缺这三条
    { C.cmd.SOCIAL, C.pb.Social.eReqGetRankList, social.getRankListReq,
      "排行榜请求 -> GetRankListSC(rankType 原样回显，自己是第 1 名)" },
    { C.cmd.SOCIAL, C.pb.Social.eMailList,       social.mailListReq,
      "邮件列表 -> MailListSC（离线版空列表，newMail=0）" },
    { C.cmd.SOCIAL, C.pb.Social.eGetServerTimeCS, social.getServerTimeReq,
      "服务器时间 -> GetServerTimeSC" },

    -- ⑫ 佣兵团（7000）：改名 / 换旗 / 解锁
    { C.cmd.MERCENARY, C.pb.Mercenary.eSetMercenaryCSC,    mercenary.setMercenaryReq,
      "改名换旗 -> SetMercenarySC + 刷 USER_PROP_LEAGUENAME/LEAGUEFLAG/EMBLEM_FLAG" },
    { C.cmd.MERCENARY, C.pb.Mercenary.eUnLockMercenaryCSC, mercenary.unlockMercenaryReq,
      "解锁旗帜 -> UnlockMercenarySC(errOK)" },

    -- ⑬ 城堡（3009）：开窗 / 起名 / 建造升级
    --    CastlePartSC(1000) 客户端无对应请求，登录与心跳主动推（见 castle.lua 文件头）
    { C.cmd.CASTLE, C.pb.Castle.eCastleOpenCS,    castle.openReq,
      "开城堡窗 -> 回推 CastlePartSC(3009/1000)" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleSetNameCSC, castle.setNameReq,
      "城堡起名/改名 -> CastleSetNameSC(name, isChange)" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleLevelUpCS, castle.levelUpReq,
      "建造/升级 -> eCastleRefreshSC(1001) 推全量 CastlePartSC" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleLeaveCS,   castle.leaveReq,
      "离开城堡（无回包）" },
    -- ⑭ 训练所三个子页（学校 / 历练 / 传授）
    --    这三个 CSC 不回包就会把整页锁在「等待中」遮罩里（见 castle.lua 注释），
    --    所以即使功能没做，也必须回 eErrOK 的空表把遮罩撤掉（eErrOK=1，不是 0）。
    { C.cmd.CASTLE, C.pb.Castle.eCastleOpenNurseryCSC,    castle.openNurseryReq,
      "学校：OpenNurserySC{eErrOK} 撤遮罩" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleOpenPracticeCSC,   castle.openPracticeReq,
      "历练：OpenPracticeSC{eErrOK} 撤遮罩" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleOpenLearnSkillCSC, castle.openLearnSkillReq,
      "传授：UpdateLearnSkillSC{eErrOK} 撤遮罩" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleNurserySetTeacherCSC,  castle.setNurseryReq,
      "学校：设教练（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleNurserySetRunCSC,      castle.setNurseryRunReq,
      "学校：开课（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleNurserySetStudentsCSC, castle.setNurseryStudentsReq,
      "学校：设学生（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastlePracticeSetCSC,        castle.setPracticeReq,
      "历练：编队（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastlePracticeReturnCSC,     castle.returnPracticeReq,
      "历练：召回（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastlePracticeTakeCSC,       castle.takePracticeReq,
      "历练：领取（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastlePracticeSetOutCSC,     castle.setOutPracticeReq,
      "历练：外出（收到即成功）" },
    { C.cmd.CASTLE, C.pb.Castle.eCastleSetLearnSkillCSC,      castle.setLearnSkillReq,
      "传授：选技能（收到即成功）" },
}

-- v3 模块化路由：新模块自己导出 M.ROUTES = {{cmd, sub, handler, "说明"}, ...}，
-- 本处按需拼进总表。用 pcall 包住 → 模块文件还没落地时不影响已有测试；
-- 文件一旦存在就自动接入（Lead 独占 init.lua，子代理不要改这里）。
do
    -- 顺序有意义：海量新模块先合并，legacy 模块里同键占位实现会被跳过。
    -- 婚配的 MakeChildCS 必须排在 recruit 旧的“不开放”占位之前。
    local modules = {
        -- v6：alchemy/workskill/services 为新增模块；顺序不影响既有占位（见文件头路由顺序说明）
        "logic.marriage", "logic.social", "logic.recruit", "logic.task",
        "logic.growth", "logic.achievement", "logic.trade", "logic.inventory",
        "logic.alchemy", "logic.workskill", "logic.services",
        -- v6 城市竞技场：MapMsg 3003/1004、1005（2 条路由；心跳由 arena.lua 包装 battle.tick 接管）
        "logic.arena",
        -- v7 神殿/先祖/神血：Castle 1021..1028、Map 1019、GodBlood 3019
        "logic.temple",
        -- v7 庄园/食品加工厂：ManorMsg 3015
        "logic.manor",
    }
    for _, name in ipairs(modules) do
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" and (type(mod.ROUTES) == "table" or type(mod.ROUTES_V6) == "table") then
            local seen = {}
            for _, r in ipairs(M.ROUTES) do
                if type(r) == "table" then seen[tostring(r[1]) .. "/" .. tostring(r[2])] = true end
            end
            local n = 0
            -- v6：模块可在不破坏旧 M.ROUTES 断言的前提下把新增路由放 ROUTES_V6
            -- （growth.lua：1177/1179 两条，旧 logic-growth.lua 硬断言 #growth.ROUTES==4）
            local lists = {}
            if type(mod.ROUTES) == "table" then lists[#lists + 1] = mod.ROUTES end
            if type(mod.ROUTES_V6) == "table" then lists[#lists + 1] = mod.ROUTES_V6 end
            for _, list in ipairs(lists) do
                for _, r in ipairs(list) do
                    local key = tostring(r[1]) .. "/" .. tostring(r[2])
                    if not seen[key] then
                        seen[key] = true
                        M.ROUTES[#M.ROUTES + 1] = r
                        n = n + 1
                    else
                        print("[ROUTES] 跳过重复路由 " .. name .. " " .. key)
                    end
                end
            end
            print("[ROUTES] 已合并 " .. name .. " 路由 " .. n .. " 条")
        else
            print("[ROUTES] 未加载模块 " .. name .. "（" .. tostring(ok and "无 M.ROUTES" or tostring(mod)) .. "）")
        end
    end
end

-- 路由第三列既允许直接给函数，也允许写 "module.fn" / "logic.module.fn" 字符串
-- （子代理模块按《v3 协作约定》可以导出字符串，这里统一解析）。
local function resolveHandler(h)
    if type(h) == "function" then return h end
    if type(h) ~= "string" then return h end
    local modName, fnName = h:match("^([%w_%.]+)[%.:]([%w_]+)$")
    if not modName then return h end
    local ok, mod = pcall(require, modName)
    if not ok then ok, mod = pcall(require, "logic." .. modName) end
    if ok and type(mod) == "table" and type(mod[fnName]) == "function" then
        return mod[fnName]
    end
    print("[ROUTES] 无法解析 handler: " .. tostring(h))
    return h
end

function M.install(router)
    router = router or M.resolveRouter()
    M.router = router
    for _, r in ipairs(M.ROUTES) do
        router.on(r[1], r[2], resolveHandler(r[3]))
    end

    -- 【进游戏后补发地图点】
    -- 登录批次里的 MapPointsSC 常常早于客户端 MapPart 就绪（实测 npt=0，地图没点），
    -- 所以放到「LoginGameReq 之外的下一帧游戏通道请求」再补一次：那时 MapPart 已经建好。
    router.postHook = function(ctx, cmdID, subID)
        if not ctx or ctx.role ~= "game" then return end
        local G = C.pb.Game
        -- 只在心跳这一拍补发地图点（见 part.lua emitPartsRefresh 末尾注释）：
        --   1) 心跳是进游戏后最先到的稳定通道；2) 两个 router 对 postHook 帧的
        --   交付时机不同（protocol.router 推到下一批、router_min 当场追加），
        --   固定在同一个 subID 上补发，两边帧序列才逐字节一致。
        if cmdID == C.cmd.GAME and subID == G.eHeartBeat then
            local store = ctx.store
            if store and store.mapPointsPending then
                store.mapPointsPending = nil
                local world = require "logic.world"
                ctx.respond(C.cmd.MAP, C.pb.Map.eMapPointsSC, world.buildMapPointsSC(store))
            end
        end
    end
    M.installed = true
    return router
end

--------------------------------------------------------------------------------
-- 4. ctx 构造与分发
--------------------------------------------------------------------------------

-- @param role  "login" | "game"
-- @param store 存档表（nil 则用 Store.current()）
-- @param opts  { store_dirty=function() end }
function M.makeCtx(role, store, opts)
    opts = opts or {}
    local ctx = {
        role = role,
        store = store or require("data.store").current(),
        store_dirty = opts.store_dirty,
        parse = M.parseRequest,
}
    return ctx
end

-- 处理一帧，返回待发送帧数组 { {cmdID=, subID=, data=<bytes>}, ... }
-- @param opts { store=, store_dirty= }
function M.handleFrame(role, cmdID, subID, rawData, opts)
    local router = M.resolveRouter()
    if not M.installed then M.install(router) end
    local ctx = M.makeCtx(role, opts and opts.store, opts)
    local frames = router.dispatchFrames(ctx, pbwrap.encode, cmdID, subID, rawData)
    -- 登录后补发（编队等只有 RunGameState 才注册的消息，见 logic/login.lua）
    --
    -- ⚠️ 触发时机只有「心跳」：LoginGameState 的消息表里没有 eCreateActorGroupCSC，
    --   客户端收到也只会静默丢掉；登录响应之后紧跟的几帧（GetPlayerData 等）也可能
    --   还在登录状态机里被消费。心跳（game/2001）是唯一确定"已经进 RunGameState"
    --   的周期信号 —— 真机实测：挂在任意首帧上补发，编队帧全部丢失。
    local p = ctx.store and ctx.store.pending
    if p and p.loginInFlight then p.loginInFlight = nil end

    -- 触发条件（真机两轮实测）：
    --   · 第 1 拍心跳常常在客户端还没切到 RunGameState 时就到了 → 帧被静默丢掉；
    --   · 地图请求（cmd=3003）只可能由 RunGameState 的地图界面发出，最可靠。
    -- 所以：心跳累计 >= 2 拍，或收到任意地图请求时才补发。
    local isHeart = (cmdID == C.cmd.GAME and subID == 2001)
    local isMap   = (cmdID == C.cmd.MAP)
    if p and isHeart then p.heartbeats = (p.heartbeats or 0) + 1 end
    -- 战斗结算挂在心跳上推进（见 logic/battle.lua 的 M.tick 注释）。
    -- 不依赖 store.pending：战斗可能发生在任何登录态，只要 store.battle.endPending 就推进。
    if isHeart then
        local okb, battle = pcall(require, "logic.battle")
        if okb and type(battle) == "table" and battle.tick then
            local okT, ticked = pcall(battle.tick, ctx)
            if okT and type(ticked) == "table" then
                for _, f in ipairs(ticked) do
                    frames[#frames + 1] = {
                        cmdID = f.cmdID, subID = f.subID, data = pbwrap.encode(f.msg),
                    }
                end
            elseif not okT then
                print("[BATTLEDBG] tick 失败: " .. tostring(ticked))
            end
        end
        -- 婚配/生育/成年时间推进：与战斗类似，心跳时补算并收集本批响应帧。
        -- router.dispatchFrames 的 child.respond 不外露，因此这里给轻量 ctx。
        local okM, marriage = pcall(require, "logic.marriage")
        if okM and type(marriage) == "table" and type(marriage.onHeartbeat) == "function"
                and type(ctx.store) == "table" and type(ctx.store.family) == "table" then
            local proxy = {
                role = "game", store = ctx.store, store_dirty = ctx.store_dirty,
                respond = function(cmd, sub, msg)
                    if msg ~= nil then
                        frames[#frames + 1] = { cmdID = cmd, subID = sub, data = pbwrap.encode(msg) }
                    end
                end,
            }
            local okF, info = pcall(marriage.onHeartbeat, ctx.store, proxy)
            if not okF then
                print("[FAMILYDBG] heartbeat 失败: " .. tostring(info))
            end
        end
    end
    local wantFlush = isMap or (p and isHeart and (p.heartbeats or 0) >= 2)
    if not wantFlush then return frames end
    local okF, extra = pcall(function()
        return require("logic.login").flushPendingGroups(ctx, ctx.store)
    end)
    if okF and type(extra) == "table" then
        for _, f in ipairs(extra) do
            frames[#frames + 1] = {
                cmdID = f.cmdID, subID = f.subID, data = pbwrap.encode(f.msg),
            }
            print(string.format("[FLUSHDBG] append sub=%d total=%d", f.subID, #frames))
        end
    elseif not okF then
        print("[FLUSHDBG] flush 失败: " .. tostring(extra))
    end
    return frames
end

-- 只拿响应描述（不序列化），便于单测断言字段
function M.handleFrameRaw(role, cmdID, subID, rawData, opts)
    local router = M.resolveRouter()
    if not M.installed then M.install(router) end
    local ctx = M.makeCtx(role, opts and opts.store, opts)
    return router.dispatch(ctx, cmdID, subID, rawData)
end

--------------------------------------------------------------------------------
-- 5. 加载即解析路由
--
-- 让 `M.router` / `M.routerName` 在 require 之后立即可读（否则它们是懒解析的，
-- 要等到第一次 install/handleFrame 才有值 —— 集成测试里踩过）。
-- 这里只是 require 一个纯 Lua 模块并记下名字，没有副作用。
--------------------------------------------------------------------------------
M.resolveRouter()

return M
