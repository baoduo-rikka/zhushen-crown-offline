--------------------------------------------------------------------------------
-- logic/growth.lua — 角色成长（离线版，独立新增模块）
--   转职 ChangeJobCS/SC；技能 学习 LearnSkill / 升级 UpgradeSkill / 装配 EquipSkill
--   以及 SkillsSC / ActiveSkillSC / ThingBrushPropMsgSC 刷新帧。
--
-- 【协议依据（客户端反汇编源码，未修改）】
--   GameController.dec:363-394 请求字段：
--     EquipSkillCS {uid, slot=调用方slot-1(0基), skillId}  sub eEquipSkillCSC(1012)
--     ChangeJobCS  {uid, newJobId}                         sub eChangeJobCS(1040)
--     LearnSkillCS / UpgradeSkillCS: 原客户端引用了不存在的 pb 常量/类（见
--     protocol/README.md 的 BROKEN 段）；服务端仍按真实枚举 eLearnSkillSC(1038) /
--     eUpgradeSkillSC(1039) 收请求，请求内存布局与 LearnSkillSC/UpgradeSkillSC 的
--     uid(2)/skillId(3) 一致。真机若要点亮编辑技能页的学习/升级按钮，需打包侧
--     客户端补丁用 LearnSkillSC()/UpgradeSkillSC() 与 eLearnSkillSC/eUpgradeSkillSC
--     作为请求对象与 sub（或在 Offline.lua 内做等价别名）。
--   RunGameState.dec:64-69 响应映射：
--     eSkillsSC -> SkillsSC；eEquipSkillCSC -> EquipSkillSC(先判 errCode==ErrOK)；
--     eActiveSkillSC -> ActiveSkillSC；eLearnSkillSC -> LearnSkillSC(判 errCode)；
--     eUpgradeSkillSC -> UpgradeSkillSC(判 errCode)；eChangeJobSC -> ChangeJobSC。
--   thing/thingfactory.dec:481-545 客户端消费：
--     SkillsSC{uid,skills[],slots[],skillId,adSkillId}：clear 后逐个 addSkill，
--       ipairs(slots) 的 1基下标 setSlot(k,v)，再 setSkillID/setAdSkillID。
--     EquipSkillSC{errCode,uid,slot,skillId,oldSkillId}：updateSkill(slot+1, skillId, oldSkillId)
--     LearnSkillSC{errCode,uid,skillId}：skillPart:LearnSkill(skillId)（新学的具体技能 id）
--     UpgradeSkillSC{errCode,uid,skillId}：skillPart:UpgradeSkill(skillId)。
--       【客户端怪癖】SkillPart:UpgradeSkill 与 EditSkillWnd:UpgradeSkill 都拿
--       ret.skillId 当“旧技能 id”：找该 id 的配置，再取 cfg.nextskill 作为升级后的
--       新 id，并据此重标槽/列表项。故本模块 UpgradeSkillSC.skillId 回显被升级的
--       旧技能 id，并在其后补一帧权威 SkillsSC（承载升级后的新 id）。
--     ActiveSkillSC{uid,skillId,adSkillId}：skillPart:activeSkill(skillId, adSkillId)。
--     ChangeJobSC{errCode,uid}：仅派发 CHANGE_JOP_SUCCEED；角色页数值靠后续
--       ThingBrushPropMsgSC{uid,propID,valueType=0,intValue} 的 setProp 刷新。
--   ThingMsg_pb.dec 真实枚举（已核对 .name/.number，不硬编码数字）：
--     eSkillsSC=1011,eEquipSkillCSC=1012,eActiveSkillSC=1032,eLearnSkillSC=1038,
--     eUpgradeSkillSC=1039,eChangeJobCS=1040,eChangeJobSC=1041,eBrushPropSC=1005,
--     eActorSetGrowthPerkCS=1177,eActorSetGrowthPerkSC=1178,eActorSetEliteTransCS=1179。
--   CSSkills/转职配置：客户端 cfg/data/{jobs,skills,learnSkills}.dec 实为 zip 内 lua 文本。
--
-- 【状态（存档 store.actors[uid]）】
--   actor.props[cprop]：CREATURE_PROP_OCCUP 等，见 logic/thing.lua propsFromTemplate。
--   actor.skills：已学但未装配的具体技能 id 列表（与 castle.lua / login.lua 一致）。
--   actor.slots：1 基内部槽位下标 -> 具体技能 id（0 表示空）；线槽位 wire=内部-1。
--   actor.skillId / actor.adSkillId：套装/普通主动技能展示位（可为 nil，视为 0）。
--
-- 【离线规则（不是原版服务端逐行复刻；原服务端配置不在包内，均明确可测）】
--   职业与技能数据：本文件内嵌从原版 jobs.lua / skills.lua 抽取的真实子集
--   （JOBS 10 个职业：99/6/100/110/200/220/300/310/320/500；4 条真实技能链：
--   50204→50205、50402→50403→50404→50405、1101..1112、1201..1212）。
--   转职：角色须存在；目标须在 JOBS 且非初始职业 99；preJob 必须等于当前职业；
--         LVL >= reqLvl；STR/DEX/AGI/VIT(PER/WIL) 满足 reqstr/reqdex/reqagi/reqval/
--         reqpre/reqwil；银币 >= 该职业 reqloot 战利品组中 type=2 的银币数（无则 0）。
--         reqmappoint 记录但不校验（离线无地图解锁状态机）。同职业/重复转回不允许。
--         成功后 OCCUP=新职业；六维按新旧职业配置基准差平移后四舍五入取整
--         （对应 ChangeJobSucceedWnd 用 JobConfig 差值展示的成长），等级/经验/已学技能/
--         已装配槽全部保留；HP_MAX 按新旧职业 hp 系数等比缩放四舍五入，HP 钳制到新上限
--         （不免费回满）；按 thing.propsFromTemplate 相同公式重算派生属性并逐项
--         ThingBrushPropMsgSC 推送；扣银币写回 user.props[USER_PROP_SILVER]/user.silver
--         并推银币刷新帧。失败只回 ChangeJobSC{errCode,uid}，不扣费不改状态。
--   学习：仅能学内嵌技能链的 1 级（rank==1，即 50204/50402/1101/1201）；同一 groupID
--         已拥有任意一级（不管在已学列表还是已装配）拒绝；不校验职业/前置技能书；
--         消耗离线定价银币 learnSilverCost（默认 30）。成功把具体 id 追加到 actor.skills。
--   升级：请求的 skillId 必须是当前实际拥有的某一级（已学未装或已装在槽）且配置
--         nextskill>0，升级后的 newId 在表内且未被拥有；消耗 upgradeSilverCost（默认 50）。
--         成功把已学列表/所有槽中的 oldId 替换为 newId（装备中的技能升级后仍占原槽）；
--         回 UpgradeSkillSC{errCode=OK,uid,skillId=oldId} + 权威 SkillsSC。
--   装配/卸载：EquipSkillCS{uid,slot(0基),skillId}；slot 须为整数 0..5（内部 1..6）。
--         内部槽 2 为职业被动专用，离线不开放；槽位上限解锁数 = 当前职业 defSlot+3
--         （精英再+2，本表无精英职业），超限视为锁定；目标技能须已拥有且未被装到别的槽；
--         技能配置 slot 位掩码必须包含内部槽位（slot==0 表示通用）；同槽同技能拒绝。
--         skillId==0 为卸载：仅非槽2且该槽非空可卸，旧技能回到已学列表。
--         装配无银币消耗。成功回 EquipSkillSC{errCode=OK,uid,slot=wire,skillId,
--         oldSkillId=原槽技能或0} + SkillsSC + ActiveSkillSC。失败仅回错误码 SC 不改状态。
--   每次成功改动调用 ctx.store_dirty()；所有成功响应帧都用 pbwrap 真编码。
--   【v6 高阶成长：精英职阶 / 精英属性方向 / 训练所学习方向（倾向）】
--   协议 1177/1178（训练所倾向，不是多槽天赋选择）：
--     GameController.dec:2351-2357 ActorSetGrowthPerkCS{actorId=1,perkGroup=2} -> sub 1177
--     RunGameState.dec:139,884-891  eActorSetGrowthPerkSC(1178) {gameErrCode,actorId}：
--       gameErrCode==OK 才派发 UPDATE_ACTOR_GROWTH_PERK(actorId)；actorId 是
--       ACTOR_PROP_ACTORID（不是 thing uid），NurseryStudentCtrl.dec:238-246 用它查人。
--     NurseryTrendWnd.dec:81-103,193-203：curTrend 取自 actor 的 ACTOR_PROP_PERK_TREND(182)，
--       perkGroup 即选中的 trend（CastleConfig.train.levels[L].nursery.subPerkPool[].trend）。
--       onSure 只在 curTrend ~= actor 当前值时才发；已入训练所的学生在 UI 上禁止修改。
--     客户端不修改本地 prop：服务端成功时先推 ThingBrushPropMsgSC(uid,182,trend)
--       再回 ActorSetGrowthPerkSC(OK, actorId)；失败只回 SC 错误码、不改存档。
--     不消耗银币/资源；无槽位/点数。存档写 actor.props[182] 并镜像 actor.perkTrend。
--     方向效果（训练产出特性池按方向筛选）由 M.trendPerkPool() 暴露；离线 castle.lua
--       尚未接特性结算，本模块不改 castle.lua。
--   协议 1179（精英额外属性方向，无响应 SC，单向请求）：
--     GameController.dec:2379-2387 ActorSetEliteTransCS{actorId=1,lock=2,str=3,vit=4,per=5}
--       -> sub 1179；ThingMsg_pb 无对应 SC 类（不编造回包）。
--     EliteExtraPropSwapWnd.dec:61-80,129-138：仅 actor:isElite() 才发；lock=1 解锁/2 锁定；
--       str/vit/per 各为 0/1，分别选 力量(0)/技巧(1)、体质(0)/敏捷(1)、感知(0)/意志(1)。
--       线值 CREATURE_PROP_ELITE_TRANS(44) = lock*1000 + str*100 + vit*10 + per
--       （解码见 EliteExtraPropSwapWnd.dec:69-79 与 PropertyPanel.dec:103-120；0=用职业默认
--       defaultEliteTrans，1000/2000 视为 {0,0,0}）。
--     效果文案 UI_ELITE_EXTRA_PROP_DETAIL(String2) 给出系数：力量→物攻 +力量*0.25；
--       体质→生命上限 +体质*0.75；感知→法攻/法防各 +感知*0.2；技巧/敏捷/意志为战斗内
--       溢出转化（离线战斗未建模，只保存方向）。本模块按上述系数即时重算并在切换时
--       以「旧方向加成→新方向加成」差值调整 HP_MAX，其它派生属性按基准+新加重重算。
--     非法请求（非精英/参数非 0/1/不存在角色）：协议无错误回包，静默不改状态不推帧。
--   精英职阶转职仍走既有 ChangeJobCS：客户端 ChangeJobItem.dec:207-241 把 50 级前置职业
--     条目替换成精英 jobid(9xxx) 后照常发 ChangeJobCS(uid, eliteJobId)；真实 jobs.lua 的
--     精英条目 preJob=三阶职业、reqLvl=50、req 属性门槛、reqloot 消耗（多为 type=5 资源）。
--     本文件 v6 补入 jobs.lua 的全部 73 个可转职职业（111..9712，含 37 个 isElite=1 精英），
--     新职业按完整 reqloot 校验/扣减 银币(type=2) 与资源(type=5, store.resources)，
--     Resource 变化推 eResourceRefreshSC；v4 原有 10 职业仍只扣银币（保持既有测试/存档行为）。
--     精英解锁技能内部槽 1..9（defSlot4+3+2）；非精英仍为 1..6（旧存档 6 项数组兼容）。
--   【仍未实现】训练所产出结算里按倾向过滤特性池（castle.lua 属 Lead/其他代理范围）。
--   v6 新增路由导出在 M.ROUTES_V6（保持 M.ROUTES 仍为 v4 的 4 条，避免破坏旧单测；
--   Lead 合并见 文档/v6/growth-elite.md）。
--------------------------------------------------------------------------------
local C = require "logic.const"
local pbwrap = require "logic.pbwrap"

local M = {}

local P = C.prop
local Err = C.pb.Err
local OK = Err.eErrOK
local E_NULL = Err.eErrNullObject
local E_OP = Err.eOperationWrong
local E_SILVER = Err.eErrNotEnoughSilver

local MAX_SLOTS = 6
local ELITE_MAX_SLOTS = 9

-- 离线可调参数（测试可临时改小，不改必过大）
M.RULES = {
    learnSilverCost = 30,
    upgradeSilverCost = 50,
    maxSlots = MAX_SLOTS,
    eliteMaxSlots = ELITE_MAX_SLOTS,
    enforceMapPoint = false,
    -- 新增的高阶(50 级)/精英职业是否按 reqloot 的 type5 资源消耗真实校验/扣减（默认 true）
    enforceJobResCost = true,
    -- 训练所倾向：真实校验来源为 CastleConfig.train.levels[trainingLv+1].nursery.subPerkPool
    -- 找不到当前等级 nursery 时退回全等级并集，再无配置则退回 0..4（见 allowedTrends）
    trendFallback = { 0, 1, 2, 3, 4 },
}

--------------------------------------------------------------------------------
-- 内嵌原版配置子集（数值逐项取自 jobs.dec/jobs.lua、skills.dec/skills.lua）
-- silver：该职业 reqloot 战利品组首个 type=2(REWARD_TYPE.SILVER) 行的 lt1_param1；
--         同组 type=5 等资源/道具消耗离线未建模（见文档 growth.md）。
--------------------------------------------------------------------------------
M.JOBS = {
    [99] = { jobid = 99, name = "SCRIPT_JOB_NAME_99", jobtype = 3, bfmodel = "chuxinzhe", hp = 2,
        reqLvl = 1, reqloot = 0, silver = 0, defSlot = 0, isElite = 0, starter = true,
        req = {},
        base = { str = 1.0, dex = 1.0, agi = 1.0, vit = 1.0, per = 0.0, wil = 0.0 } },
    [6] = { jobid = 6, name = "SCRIPT_JOB_NAME_6", jobtype = 3, bfmodel = "ruigeshouwei", hp = 4,
        reqLvl = 1, preJob = 99, reqloot = 0, silver = 0, defSlot = 1, isElite = 0, reqmappoint = 0,
        req = {},
        base = { str = 2.4, dex = 2.0, agi = 0.8, vit = 3.8, per = 0.0, wil = 0.0 } },
    [100] = { jobid = 100, name = "SCRIPT_JOB_NAME_100", jobtype = 3, bfmodel = "qingbubing", hp = 4,
        reqLvl = 10, preJob = 99, reqloot = 20100, silver = 30, defSlot = 1, isElite = 0, reqmappoint = 106,
        req = {},
        base = { str = 2.6, dex = 2.4, agi = 3.8, vit = 1.2, per = 0.0, wil = 0.0 } },
    [110] = { jobid = 110, name = "SCRIPT_JOB_NAME_110", jobtype = 3, bfmodel = "fuzhanshi", hp = 8,
        reqLvl = 30, preJob = 100, reqloot = 20110, silver = 200, defSlot = 2, isElite = 0, reqmappoint = 350,
        req = { str = 15, agi = 10 },
        base = { str = 8.8421, dex = 1.6842, agi = 5.6842, vit = 3.7895, per = 0.0, wil = 0.0 } },
    [200] = { jobid = 200, name = "SCRIPT_JOB_NAME_200", jobtype = 4, bfmodel = "zhongbubing", hp = 4,
        reqLvl = 10, preJob = 99, reqloot = 20200, silver = 30, defSlot = 1, isElite = 0, reqmappoint = 106,
        req = {},
        base = { str = 2.6667, dex = 2.2222, agi = 0.8889, vit = 4.2222, per = 0.0, wil = 0.0 } },
    [220] = { jobid = 220, name = "SCRIPT_JOB_NAME_220", jobtype = 4, bfmodel = "dunweibing", hp = 8,
        reqLvl = 30, preJob = 200, reqloot = 20220, silver = 200, defSlot = 2, isElite = 0, reqmappoint = 350,
        req = { dex = 10, val = 15 },
        base = { str = 4.0, dex = 5.7778, agi = 1.7778, vit = 8.4444, per = 0.0, wil = 0.0 } },
    [300] = { jobid = 300, name = "SCRIPT_JOB_NAME_300", jobtype = 1, bfmodel = "jianxiqibing", hp = 4,
        reqLvl = 10, preJob = 99, reqloot = 20300, silver = 50, defSlot = 1, isElite = 0, reqmappoint = 106,
        req = {},
        base = { str = 3.5, dex = 2.5, agi = 1.5, vit = 2.5, per = 0.0, wil = 0.0 } },
    [310] = { jobid = 310, name = "SCRIPT_JOB_NAME_310", jobtype = 1, bfmodel = "qingqibing", hp = 8,
        reqLvl = 30, preJob = 300, reqloot = 20310, silver = 200, defSlot = 2, isElite = 0, reqmappoint = 350,
        req = { str = 10, dex = 15 },
        base = { str = 6.0, dex = 7.5, agi = 2.0, vit = 4.5, per = 0.0, wil = 0.0 } },
    [320] = { jobid = 320, name = "SCRIPT_JOB_NAME_320", jobtype = 1, bfmodel = "zhongqibing", hp = 8,
        reqLvl = 30, preJob = 300, reqloot = 20320, silver = 200, defSlot = 2, isElite = 0, reqmappoint = 553,
        req = { str = 15, val = 10 },
        base = { str = 7.5, dex = 3.5, agi = 2.0, vit = 7.0, per = 0.0, wil = 0.0 } },
    [500] = { jobid = 500, name = "SCRIPT_JOB_NAME_500", jobtype = 5, bfmodel = "jianxifashi", hp = 4,
        reqLvl = 10, preJob = 99, reqloot = 20500, silver = 10, defSlot = 1, isElite = 0, reqmappoint = 450,
        req = {},
        base = { str = 0.0, dex = 2.0, agi = 0.4, vit = 0.8, per = 3.4, wil = 3.4 } },
    -- ---- v6：jobs.lua 其余可转职职业（占位/怪物行除外）+ 37 个精英职阶 ----
    -- 字段逐项取自客户端 cfg/data/jobs.dec（zip 内 jobs.lua）：silver=type2 lt_param1，
    -- resCost=type5 {[lt_param2]=lt_param1}；eliteTrans=defaultEliteTrans（精英才有）。
    [111] = { jobid = 111, name = "SCRIPT_JOB_NAME_111", jobtype = 3, bfmodel = "kuangzhanshi", hp = 12, reqLvl = 50, preJob = 110, reqloot = 20111, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 550, req = { str = 30, dex = 0, agi = 22, val = 0, pre = 0, wil = 0 }, resCost = { [915]=1, [24]=3, [20]=10 }, base = { str = 13, dex = 2.5, agi = 8.875, vit = 5.625, per = 0, wil = 0 } },
    [112] = { jobid = 112, name = "SCRIPT_JOB_NAME_112", jobtype = 3, bfmodel = "jiansheng", hp = 12, reqLvl = 50, preJob = 110, reqloot = 20112, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 363, req = { str = 22, dex = 0, agi = 30, val = 0, pre = 0, wil = 0 }, resCost = { [918]=1, [203]=1 }, base = { str = 9.5, dex = 5.625, agi = 13, vit = 1.875, per = 0, wil = 0 } },
    [120] = { jobid = 120, name = "SCRIPT_JOB_NAME_120", jobtype = 3, bfmodel = "liumang", hp = 8, reqLvl = 30, preJob = 100, reqloot = 20120, silver = 200, defSlot = 2, isElite = 0, eliteTrans = nil, reqmappoint = 307, req = { str = 0, dex = 10, agi = 15, val = 0, pre = 0, wil = 0 }, resCost = { [20]=5, [22]=3 }, base = { str = 2.9474, dex = 5.6842, agi = 8.8421, vit = 2.5263, per = 0, wil = 0 } },
    [121] = { jobid = 121, name = "SCRIPT_JOB_NAME_121", jobtype = 3, bfmodel = "cike", hp = 12, reqLvl = 50, preJob = 120, reqloot = 20121, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 553, req = { str = 0, dex = 22, agi = 30, val = 0, pre = 0, wil = 0 }, resCost = { [909]=1, [20]=20, [203]=1 }, base = { str = 2.5, dex = 11.375, agi = 13.625, vit = 2.5, per = 0, wil = 0 } },
    [122] = { jobid = 122, name = "SCRIPT_JOB_NAME_122", jobtype = 3, bfmodel = "juedoushi", hp = 12, reqLvl = 50, preJob = 120, reqloot = 20122, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 155, req = { str = 0, dex = 30, agi = 22, val = 0, pre = 0, wil = 0 }, resCost = { [916]=1, [202]=1, [203]=1 }, base = { str = 5.625, dex = 13, agi = 8.25, vit = 3.125, per = 0, wil = 0 } },
    [123] = { jobid = 123, name = "SCRIPT_JOB_NAME_123", jobtype = 3, bfmodel = "anyedaoke", hp = 12, reqLvl = 50, preJob = 120, reqloot = 20123, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 801, req = { str = 22, dex = 0, agi = 0, val = 0, pre = 30, wil = 0 }, resCost = { [920]=1 }, base = { str = 8.625, dex = 0, agi = 6.25, vit = 2.1875, per = 12.9375, wil = 0 } },
    [129] = { jobid = 129, name = "SCRIPT_JOB_NAME_129", jobtype = 5, bfmodel = "shiren", hp = 12, reqLvl = 50, preJob = 500, reqloot = 20129, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 466, req = { str = 0, dex = 0, agi = 22, val = 0, pre = 30, wil = 0 }, resCost = { [914]=1, [22]=12, [103]=8 }, base = { str = 0, dex = 0, agi = 6.75, vit = 3, per = 15, wil = 5.25 } },
    [211] = { jobid = 211, name = "SCRIPT_JOB_NAME_211", jobtype = 3, bfmodel = "dajianshi", hp = 12, reqLvl = 50, preJob = 110, reqloot = 20211, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 307, req = { str = 26, dex = 26, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [913]=1, [24]=8, [202]=1 }, base = { str = 13.2589, dex = 8.0357, agi = 3.3482, vit = 5.3571, per = 0, wil = 0 } },
    [221] = { jobid = 221, name = "SCRIPT_JOB_NAME_221", jobtype = 4, bfmodel = "wangshijinwei", hp = 12, reqLvl = 50, preJob = 220, reqloot = 20221, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 255, req = { str = 0, dex = 22, agi = 0, val = 30, pre = 0, wil = 0 }, resCost = { [913]=1, [24]=8, [118]=1 }, base = { str = 6.0268, dex = 8.7054, agi = 2.0089, vit = 13.2589, per = 0, wil = 0 } },
    [222] = { jobid = 222, name = "SCRIPT_JOB_NAME_222", jobtype = 4, bfmodel = "shenyingshiwei", hp = 12, reqLvl = 50, preJob = 220, reqloot = 20123, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 911, req = { str = 0, dex = 30, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [920]=1 }, base = { str = 4.2339, dex = 11.0081, agi = 6.4718, vit = 8.2863, per = 0, wil = 0 } },
    [223] = { jobid = 223, name = "SCRIPT_JOB_NAME_223", jobtype = 4, bfmodel = "yongshijingying", hp = 12, reqLvl = 50, preJob = 220, reqloot = 20223, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 37004, req = { str = 0, dex = 26, agi = 0, val = 26, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 8.25, dex = 10.5, agi = 0.75, vit = 10.5, per = 0, wil = 0 } },
    [230] = { jobid = 230, name = "SCRIPT_JOB_NAME_230", jobtype = 4, bfmodel = "banjiaqiangbing", hp = 8, reqLvl = 30, preJob = 200, reqloot = 20230, silver = 250, defSlot = 2, isElite = 0, eliteTrans = nil, reqmappoint = 553, req = { str = 10, dex = 0, agi = 0, val = 15, pre = 0, wil = 0 }, resCost = { [13]=15 }, base = { str = 5.7778, dex = 3.1111, agi = 1.7778, vit = 9.3333, per = 0, wil = 0 } },
    [231] = { jobid = 231, name = "SCRIPT_JOB_NAME_231", jobtype = 4, bfmodel = "banjiajingying", hp = 12, reqLvl = 50, preJob = 230, reqloot = 20231, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 564, req = { str = 22, dex = 0, agi = 0, val = 30, pre = 0, wil = 0 }, resCost = { [913]=1, [24]=22 }, base = { str = 8.7054, dex = 4.6875, agi = 2.0089, vit = 14.5982, per = 0, wil = 0 } },
    [232] = { jobid = 232, name = "SCRIPT_JOB_NAME_232", jobtype = 4, bfmodel = "shengdianqishi", hp = 12, reqLvl = 50, preJob = 230, reqloot = 20232, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 569, req = { str = 22, dex = 0, agi = 0, val = 30, pre = 0, wil = 0 }, resCost = { [916]=1, [24]=8, [119]=2 }, base = { str = 8.0357, dex = 3.3482, agi = 2.0089, vit = 11.9196, per = 0, wil = 4.6875 } },
    [311] = { jobid = 311, name = "SCRIPT_JOB_NAME_311", jobtype = 1, bfmodel = "huangjiaqibing", hp = 12, reqLvl = 50, preJob = 310, reqloot = 20311, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 155, req = { str = 22, dex = 30, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [901]=1, [24]=12, [117]=1 }, base = { str = 9, dex = 11.25, agi = 3, vit = 6.75, per = 0, wil = 0 } },
    [312] = { jobid = 312, name = "SCRIPT_JOB_NAME_312", jobtype = 1, bfmodel = "luexiqibing", hp = 12, reqLvl = 50, preJob = 310, reqloot = 20312, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 552, req = { str = 22, dex = 0, agi = 30, val = 0, pre = 0, wil = 0 }, resCost = { [917]=1, [107]=6, [117]=1 }, base = { str = 8.25, dex = 4.5, agi = 11.25, vit = 6, per = 0, wil = 0 } },
    [313] = { jobid = 313, name = "SCRIPT_JOB_NAME_313", jobtype = 1, bfmodel = "yiqibing", hp = 12, reqLvl = 50, preJob = 310, reqloot = 20313, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 549, req = { str = 30, dex = 0, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [913]=1, [24]=24, [117]=1 }, base = { str = 12.75, dex = 2.25, agi = 3, vit = 12, per = 0, wil = 0 } },
    [314] = { jobid = 314, name = "SCRIPT_JOB_NAME_314", jobtype = 1, bfmodel = "qingqibing_pf", hp = 12, reqLvl = 50, preJob = 310, reqloot = 20314, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 40002, req = { str = 30, dex = 22, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [901]=1, [24]=24, [117]=1 }, base = { str = 10.875, dex = 10.15, agi = 2.9, vit = 5.075, per = 0, wil = 0 } },
    [321] = { jobid = 321, name = "SCRIPT_JOB_NAME_321", jobtype = 1, bfmodel = "zhongjiaqishi", hp = 12, reqLvl = 50, preJob = 320, reqloot = 20321, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 553, req = { str = 30, dex = 0, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [913]=1, [24]=24, [117]=1 }, base = { str = 12.75, dex = 4.5, agi = 2.25, vit = 10.5, per = 0, wil = 0 } },
    [322] = { jobid = 322, name = "SCRIPT_JOB_NAME_322", jobtype = 1, bfmodel = "diguoqibing", hp = 12, reqLvl = 50, preJob = 320, reqloot = 20322, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 667, req = { str = 0, dex = 30, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [916]=1, [24]=16, [117]=1 }, base = { str = 6.75, dex = 9, agi = 1.5, vit = 7.5, per = 0, wil = 5.25 } },
    [323] = { jobid = 323, name = "SCRIPT_JOB_NAME_323", jobtype = 1, bfmodel = "kongbuqishi", hp = 12, reqLvl = 50, preJob = 320, reqloot = 20323, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 550, req = { str = 30, dex = 0, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [915]=1, [24]=18, [117]=1 }, base = { str = 12, dex = 3, agi = 6, vit = 9, per = 0, wil = 0 } },
    [324] = { jobid = 324, name = "SCRIPT_JOB_NAME_324", jobtype = 1, bfmodel = "tianqiqishi", hp = 12, reqLvl = 50, preJob = 320, reqloot = 20324, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 736, req = { str = 0, dex = 0, agi = 0, val = 22, pre = 0, wil = 30 }, resCost = { [916]=1, [24]=18, [117]=1 }, base = { str = 0, dex = 0, agi = 0, vit = 9.75, per = 5.25, wil = 15 } },
    [400] = { jobid = 400, name = "SCRIPT_JOB_NAME_400", jobtype = 2, bfmodel = "lieshou", hp = 4, reqLvl = 10, preJob = 99, reqloot = 20400, silver = 30, defSlot = 1, isElite = 0, eliteTrans = nil, reqmappoint = 106, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = {  }, base = { str = 1.75, dex = 3.75, agi = 3, vit = 1.5, per = 0, wil = 0 } },
    [410] = { jobid = 410, name = "SCRIPT_JOB_NAME_410", jobtype = 2, bfmodel = "duangongshou", hp = 8, reqLvl = 30, preJob = 400, reqloot = 20410, silver = 200, defSlot = 2, isElite = 0, eliteTrans = nil, reqmappoint = 350, req = { str = 0, dex = 15, agi = 10, val = 0, pre = 0, wil = 0 }, resCost = { [20]=6, [15]=4 }, base = { str = 3.5, dex = 8, agi = 6.5, vit = 2, per = 0, wil = 0 } },
    [411] = { jobid = 411, name = "SCRIPT_JOB_NAME_411", jobtype = 2, bfmodel = "changgongshou", hp = 12, reqLvl = 50, preJob = 410, reqloot = 20411, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 307, req = { str = 22, dex = 30, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [913]=1, [24]=4, [102]=8 }, base = { str = 9.75, dex = 12.75, agi = 4.5, vit = 3, per = 0, wil = 0 } },
    [412] = { jobid = 412, name = "SCRIPT_JOB_NAME_412", jobtype = 2, bfmodel = "youxia", hp = 12, reqLvl = 50, preJob = 410, reqloot = 20412, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 450, req = { str = 0, dex = 30, agi = 22, val = 0, pre = 0, wil = 0 }, resCost = { [914]=1, [24]=3, [102]=6 }, base = { str = 5.25, dex = 12, agi = 9.75, vit = 3, per = 0, wil = 0 } },
    [413] = { jobid = 413, name = "SCRIPT_JOB_NAME_413", jobtype = 2, bfmodel = "conglinlieshou", hp = 12, reqLvl = 50, preJob = 410, reqloot = 20413, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 470, req = { str = 0, dex = 22, agi = 30, val = 0, pre = 0, wil = 0 }, resCost = { [914]=1, [202]=1, [103]=9 }, base = { str = 6, dex = 10.5, agi = 11.25, vit = 2.25, per = 0, wil = 0 } },
    [414] = { jobid = 414, name = "SCRIPT_JOB_NAME_414", jobtype = 2, bfmodel = "mogongshou", hp = 12, reqLvl = 50, preJob = 410, reqloot = 20414, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 39010, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 30, wil = 22 }, resCost = { [914]=1, [203]=2 }, base = { str = 0, dex = 0, agi = 3, vit = 2.25, per = 14.25, wil = 10.5 } },
    [420] = { jobid = 420, name = "SCRIPT_JOB_NAME_420", jobtype = 2, bfmodel = "nushou", hp = 8, reqLvl = 30, preJob = 400, reqloot = 20420, silver = 250, defSlot = 2, isElite = 0, eliteTrans = nil, reqmappoint = 553, req = { str = 0, dex = 15, agi = 0, val = 10, pre = 0, wil = 0 }, resCost = { [13]=5, [15]=10 }, base = { str = 4.5, dex = 7.5, agi = 2, vit = 6, per = 0, wil = 0 } },
    [421] = { jobid = 421, name = "SCRIPT_JOB_NAME_421", jobtype = 2, bfmodel = "dunnushou", hp = 12, reqLvl = 50, preJob = 420, reqloot = 20421, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 553, req = { str = 0, dex = 30, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [919]=1, [24]=4, [102]=8 }, base = { str = 6.75, dex = 11.25, agi = 3, vit = 9, per = 0, wil = 0 } },
    [422] = { jobid = 422, name = "SCRIPT_JOB_NAME_422", jobtype = 2, bfmodel = "zhongnushou", hp = 12, reqLvl = 50, preJob = 420, reqloot = 20422, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 564, req = { str = 0, dex = 30, agi = 0, val = 22, pre = 0, wil = 0 }, resCost = { [919]=1, [24]=8, [102]=12 }, base = { str = 8.25, dex = 9, agi = 2.25, vit = 10.5, per = 0, wil = 0 } },
    [510] = { jobid = 510, name = "SCRIPT_JOB_NAME_510", jobtype = 5, bfmodel = "deluyi", hp = 8, reqLvl = 30, preJob = 500, reqloot = 20510, silver = 250, defSlot = 2, isElite = 0, eliteTrans = nil, reqmappoint = 450, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 15, wil = 10 }, resCost = { [22]=9, [15]=7 }, base = { str = 0, dex = 0, agi = 0.8421, vit = 2.5263, per = 10.5263, wil = 6.1053 } },
    [511] = { jobid = 511, name = "SCRIPT_JOB_NAME_511", jobtype = 5, bfmodel = "gaojiedeluyi", hp = 12, reqLvl = 50, preJob = 510, reqloot = 20511, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 450, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 30, wil = 22 }, resCost = { [914]=1, [110]=8, [103]=10 }, base = { str = 0, dex = 0, agi = 3.125, vit = 1.875, per = 15.5, wil = 9.5 } },
    [521] = { jobid = 521, name = "SCRIPT_JOB_NAME_521", jobtype = 5, bfmodel = "lianjinshushi", hp = 12, reqLvl = 50, preJob = 510, reqloot = 20521, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 552, req = { str = 0, dex = 22, agi = 0, val = 0, pre = 0, wil = 30 }, resCost = { [910]=1, [203]=2 }, base = { str = 0, dex = 7.625, agi = 1.875, vit = 3.75, per = 5, wil = 11.75 } },
    [610] = { jobid = 610, name = "SCRIPT_JOB_NAME_610", jobtype = 5, bfmodel = "mushi", hp = 8, reqLvl = 30, preJob = 500, reqloot = 20610, silver = 300, defSlot = 2, isElite = 0, eliteTrans = nil, reqmappoint = 564, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 10, wil = 15 }, resCost = { [22]=10 }, base = { str = 0, dex = 0, agi = 0.8421, vit = 1.6842, per = 6.9474, wil = 10.5263 } },
    [611] = { jobid = 611, name = "SCRIPT_JOB_NAME_611", jobtype = 5, bfmodel = "gaojiemushi", hp = 12, reqLvl = 50, preJob = 610, reqloot = 20611, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 564, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 22, wil = 30 }, resCost = { [916]=1, [203]=2 }, base = { str = 0, dex = 0, agi = 1.25, vit = 2.5, per = 10.75, wil = 15.5 } },
    [612] = { jobid = 612, name = "SCRIPT_JOB_NAME_612", jobtype = 4, bfmodel = "zhongjiasenglv", hp = 12, reqLvl = 50, preJob = 610, reqloot = 20612, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 564, req = { str = 0, dex = 0, agi = 0, val = 30, pre = 0, wil = 22 }, resCost = { [916]=1, [24]=10, [119]=1 }, base = { str = 3.3482, dex = 2.0089, agi = 2.0089, vit = 11.9196, per = 4.0179, wil = 6.6964 } },
    [613] = { jobid = 613, name = "SCRIPT_JOB_NAME_613", jobtype = 5, bfmodel = "diguomishi", hp = 12, reqLvl = 50, preJob = 610, reqloot = 20613, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 901, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 22, wil = 30 }, resCost = { [916]=1, [112]=8, [206]=3 }, base = { str = 0, dex = 0, agi = 0, vit = 3.125, per = 12.9375, wil = 13.9375 } },
    [614] = { jobid = 614, name = "SCRIPT_JOB_NAME_614", jobtype = 5, bfmodel = "shiyueqishi", hp = 12, reqLvl = 50, preJob = 610, reqloot = 20614, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 52012, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 22, wil = 30 }, resCost = { [901]=1, [23]=24, [117]=1 }, base = { str = 0, dex = 0, agi = 2.25, vit = 1.5, per = 14.25, wil = 12 } },
    [712] = { jobid = 712, name = "SCRIPT_JOB_NAME_712", jobtype = 5, bfmodel = "qizongjiansheng", hp = 12, reqLvl = 50, preJob = 500, reqloot = 20712, silver = 0, defSlot = 3, isElite = 0, eliteTrans = nil, reqmappoint = 935, req = { str = 0, dex = 22, agi = 30, val = 0, pre = 0, wil = 0 }, resCost = { [921]=1, [203]=1 }, base = { str = 0, dex = 10.5, agi = 12, vit = 1.5, per = 6, wil = 0 } },
    [9111] = { jobid = 9111, name = "SCRIPT_JOB_NAME_9111", jobtype = 3, bfmodel = "kuangzhanshi", hp = 20, reqLvl = 50, preJob = 111, reqloot = 21111, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 550, req = { str = 90, dex = 0, agi = 60, val = 0, pre = 0, wil = 0 }, resCost = { [915]=1 }, base = { str = 13, dex = 2.5, agi = 8.875, vit = 5.625, per = 0, wil = 0 } },
    [9112] = { jobid = 9112, name = "SCRIPT_JOB_NAME_9112", jobtype = 3, bfmodel = "jiansheng", hp = 20, reqLvl = 50, preJob = 112, reqloot = 21112, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 363, req = { str = 60, dex = 0, agi = 90, val = 0, pre = 0, wil = 0 }, resCost = { [918]=1 }, base = { str = 9.5, dex = 5.625, agi = 13, vit = 1.875, per = 0, wil = 0 } },
    [9121] = { jobid = 9121, name = "SCRIPT_JOB_NAME_9121", jobtype = 3, bfmodel = "cike", hp = 20, reqLvl = 50, preJob = 121, reqloot = 21121, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,1,0}, reqmappoint = 553, req = { str = 0, dex = 60, agi = 90, val = 0, pre = 0, wil = 0 }, resCost = { [909]=1 }, base = { str = 2.5, dex = 11.375, agi = 13.625, vit = 2.5, per = 0, wil = 0 } },
    [9122] = { jobid = 9122, name = "SCRIPT_JOB_NAME_9122", jobtype = 3, bfmodel = "juedoushi", hp = 20, reqLvl = 50, preJob = 122, reqloot = 21122, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,1,0}, reqmappoint = 155, req = { str = 0, dex = 90, agi = 60, val = 0, pre = 0, wil = 0 }, resCost = { [916]=1 }, base = { str = 5.625, dex = 13, agi = 8.25, vit = 3.125, per = 0, wil = 0 } },
    [9123] = { jobid = 9123, name = "SCRIPT_JOB_NAME_9123", jobtype = 3, bfmodel = "anyedaoke", hp = 20, reqLvl = 50, preJob = 123, reqloot = 21123, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 801, req = { str = 60, dex = 0, agi = 0, val = 0, pre = 90, wil = 0 }, resCost = { [920]=1 }, base = { str = 8.625, dex = 0, agi = 6.25, vit = 2.1875, per = 12.9375, wil = 0 } },
    [9129] = { jobid = 9129, name = "SCRIPT_JOB_NAME_9129", jobtype = 5, bfmodel = "shiren", hp = 20, reqLvl = 50, preJob = 129, reqloot = 21129, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 466, req = { str = 0, dex = 0, agi = 60, val = 0, pre = 90, wil = 0 }, resCost = { [914]=1 }, base = { str = 0, dex = 0, agi = 6.75, vit = 3, per = 15, wil = 5.25 } },
    [9211] = { jobid = 9211, name = "SCRIPT_JOB_NAME_9211", jobtype = 3, bfmodel = "dajianshi", hp = 20, reqLvl = 50, preJob = 211, reqloot = 21211, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 307, req = { str = 75, dex = 75, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 13.2589, dex = 8.0357, agi = 3.3482, vit = 5.3571, per = 0, wil = 0 } },
    [9221] = { jobid = 9221, name = "SCRIPT_JOB_NAME_9221", jobtype = 4, bfmodel = "wangshijinwei", hp = 20, reqLvl = 50, preJob = 221, reqloot = 21221, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,0}, reqmappoint = 255, req = { str = 0, dex = 60, agi = 0, val = 90, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 6.0268, dex = 8.7054, agi = 2.0089, vit = 13.2589, per = 0, wil = 0 } },
    [9222] = { jobid = 9222, name = "SCRIPT_JOB_NAME_9222", jobtype = 4, bfmodel = "shenyingshiwei", hp = 20, reqLvl = 50, preJob = 222, reqloot = 21123, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,0}, reqmappoint = 911, req = { str = 0, dex = 90, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [920]=1 }, base = { str = 4.2339, dex = 11.0081, agi = 6.4718, vit = 8.2863, per = 0, wil = 0 } },
    [9223] = { jobid = 9223, name = "SCRIPT_JOB_NAME_9223", jobtype = 4, bfmodel = "yongshijingying", hp = 20, reqLvl = 50, preJob = 223, reqloot = 21223, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,0}, reqmappoint = 37004, req = { str = 0, dex = 75, agi = 0, val = 75, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 8.25, dex = 10.5, agi = 0.75, vit = 10.5, per = 0, wil = 0 } },
    [9231] = { jobid = 9231, name = "SCRIPT_JOB_NAME_9231", jobtype = 4, bfmodel = "banjiajingying", hp = 20, reqLvl = 50, preJob = 231, reqloot = 21231, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 564, req = { str = 60, dex = 0, agi = 0, val = 90, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 8.7054, dex = 4.6875, agi = 2.0089, vit = 14.5982, per = 0, wil = 0 } },
    [9232] = { jobid = 9232, name = "SCRIPT_JOB_NAME_9232", jobtype = 4, bfmodel = "shengdianqishi", hp = 20, reqLvl = 50, preJob = 232, reqloot = 21232, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,1}, reqmappoint = 569, req = { str = 60, dex = 0, agi = 0, val = 90, pre = 0, wil = 0 }, resCost = { [916]=1 }, base = { str = 8.0357, dex = 3.3482, agi = 2.0089, vit = 11.9196, per = 0, wil = 4.6875 } },
    [9311] = { jobid = 9311, name = "SCRIPT_JOB_NAME_9311", jobtype = 1, bfmodel = "huangjiaqibing", hp = 20, reqLvl = 50, preJob = 311, reqloot = 21311, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,0}, reqmappoint = 155, req = { str = 60, dex = 90, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [901]=1 }, base = { str = 9, dex = 11.25, agi = 3, vit = 6.75, per = 0, wil = 0 } },
    [9312] = { jobid = 9312, name = "SCRIPT_JOB_NAME_9312", jobtype = 1, bfmodel = "luexiqibing", hp = 20, reqLvl = 50, preJob = 312, reqloot = 21312, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 552, req = { str = 60, dex = 0, agi = 90, val = 0, pre = 0, wil = 0 }, resCost = { [917]=1 }, base = { str = 8.25, dex = 4.5, agi = 11.25, vit = 6, per = 0, wil = 0 } },
    [9313] = { jobid = 9313, name = "SCRIPT_JOB_NAME_9313", jobtype = 1, bfmodel = "yiqibing", hp = 20, reqLvl = 50, preJob = 313, reqloot = 21313, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 549, req = { str = 90, dex = 0, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 12.75, dex = 2.25, agi = 3, vit = 12, per = 0, wil = 0 } },
    [9314] = { jobid = 9314, name = "SCRIPT_JOB_NAME_9314", jobtype = 1, bfmodel = "qingqibing_pf", hp = 20, reqLvl = 50, preJob = 314, reqloot = 21314, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 40002, req = { str = 90, dex = 60, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [901]=1 }, base = { str = 10.875, dex = 10.15, agi = 2.9, vit = 5.075, per = 0, wil = 0 } },
    [9321] = { jobid = 9321, name = "SCRIPT_JOB_NAME_9321", jobtype = 1, bfmodel = "zhongjiaqishi", hp = 20, reqLvl = 50, preJob = 321, reqloot = 21321, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 553, req = { str = 90, dex = 0, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 12.75, dex = 4.5, agi = 2.25, vit = 10.5, per = 0, wil = 0 } },
    [9322] = { jobid = 9322, name = "SCRIPT_JOB_NAME_9322", jobtype = 1, bfmodel = "diguoqibing", hp = 20, reqLvl = 50, preJob = 322, reqloot = 21322, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,1}, reqmappoint = 667, req = { str = 0, dex = 90, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [916]=1 }, base = { str = 6.75, dex = 9, agi = 1.5, vit = 7.5, per = 0, wil = 5.25 } },
    [9323] = { jobid = 9323, name = "SCRIPT_JOB_NAME_9323", jobtype = 1, bfmodel = "kongbuqishi", hp = 20, reqLvl = 50, preJob = 323, reqloot = 21323, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 550, req = { str = 90, dex = 0, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [915]=1 }, base = { str = 12, dex = 3, agi = 6, vit = 9, per = 0, wil = 0 } },
    [9324] = { jobid = 9324, name = "SCRIPT_JOB_NAME_9324", jobtype = 1, bfmodel = "tianqiqishi", hp = 20, reqLvl = 50, preJob = 324, reqloot = 21324, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,1}, reqmappoint = 736, req = { str = 0, dex = 0, agi = 0, val = 60, pre = 0, wil = 90 }, resCost = { [916]=1 }, base = { str = 0, dex = 0, agi = 0, vit = 9.75, per = 5.25, wil = 15 } },
    [9411] = { jobid = 9411, name = "SCRIPT_JOB_NAME_9411", jobtype = 2, bfmodel = "changgongshou", hp = 20, reqLvl = 50, preJob = 411, reqloot = 21411, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,1,0}, reqmappoint = 307, req = { str = 60, dex = 90, agi = 0, val = 0, pre = 0, wil = 0 }, resCost = { [913]=1 }, base = { str = 9.75, dex = 12.75, agi = 4.5, vit = 3, per = 0, wil = 0 } },
    [9412] = { jobid = 9412, name = "SCRIPT_JOB_NAME_9412", jobtype = 2, bfmodel = "youxia", hp = 20, reqLvl = 50, preJob = 412, reqloot = 21412, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,1,0}, reqmappoint = 450, req = { str = 0, dex = 90, agi = 60, val = 0, pre = 0, wil = 0 }, resCost = { [914]=1 }, base = { str = 5.25, dex = 12, agi = 9.75, vit = 3, per = 0, wil = 0 } },
    [9413] = { jobid = 9413, name = "SCRIPT_JOB_NAME_9413", jobtype = 2, bfmodel = "conglinlieshou", hp = 20, reqLvl = 50, preJob = 413, reqloot = 21413, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,1,0}, reqmappoint = 470, req = { str = 0, dex = 60, agi = 90, val = 0, pre = 0, wil = 0 }, resCost = { [914]=1 }, base = { str = 6, dex = 10.5, agi = 11.25, vit = 2.25, per = 0, wil = 0 } },
    [9414] = { jobid = 9414, name = "SCRIPT_JOB_NAME_9414", jobtype = 2, bfmodel = "mogongshou", hp = 20, reqLvl = 50, preJob = 414, reqloot = 21414, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 39010, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 90, wil = 60 }, resCost = { [914]=1 }, base = { str = 0, dex = 0, agi = 3, vit = 2.25, per = 14.25, wil = 10.5 } },
    [9421] = { jobid = 9421, name = "SCRIPT_JOB_NAME_9421", jobtype = 2, bfmodel = "dunnushou", hp = 20, reqLvl = 50, preJob = 421, reqloot = 21421, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,0}, reqmappoint = 553, req = { str = 0, dex = 90, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [919]=1 }, base = { str = 6.75, dex = 11.25, agi = 3, vit = 9, per = 0, wil = 0 } },
    [9422] = { jobid = 9422, name = "SCRIPT_JOB_NAME_9422", jobtype = 2, bfmodel = "zhongnushou", hp = 20, reqLvl = 50, preJob = 422, reqloot = 21422, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,0}, reqmappoint = 564, req = { str = 0, dex = 90, agi = 0, val = 60, pre = 0, wil = 0 }, resCost = { [919]=1 }, base = { str = 8.25, dex = 9, agi = 2.25, vit = 10.5, per = 0, wil = 0 } },
    [9511] = { jobid = 9511, name = "SCRIPT_JOB_NAME_9511", jobtype = 5, bfmodel = "gaojiedeluyi", hp = 20, reqLvl = 50, preJob = 511, reqloot = 21511, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,1,0}, reqmappoint = 450, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 90, wil = 60 }, resCost = { [914]=1 }, base = { str = 0, dex = 0, agi = 3.125, vit = 1.875, per = 15.5, wil = 9.5 } },
    [9521] = { jobid = 9521, name = "SCRIPT_JOB_NAME_9521", jobtype = 5, bfmodel = "lianjinshushi", hp = 20, reqLvl = 50, preJob = 521, reqloot = 21521, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,0,1}, reqmappoint = 552, req = { str = 0, dex = 60, agi = 0, val = 0, pre = 0, wil = 90 }, resCost = { [910]=1 }, base = { str = 0, dex = 7.625, agi = 1.875, vit = 3.75, per = 5, wil = 11.75 } },
    [9611] = { jobid = 9611, name = "SCRIPT_JOB_NAME_9611", jobtype = 5, bfmodel = "gaojiemushi", hp = 20, reqLvl = 50, preJob = 611, reqloot = 21611, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,1}, reqmappoint = 564, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 60, wil = 90 }, resCost = { [916]=1 }, base = { str = 0, dex = 0, agi = 1.25, vit = 2.5, per = 10.75, wil = 15.5 } },
    [9612] = { jobid = 9612, name = "SCRIPT_JOB_NAME_9612", jobtype = 4, bfmodel = "zhongjiasenglv", hp = 20, reqLvl = 50, preJob = 612, reqloot = 21612, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,1}, reqmappoint = 564, req = { str = 0, dex = 0, agi = 0, val = 90, pre = 0, wil = 60 }, resCost = { [916]=1 }, base = { str = 3.3482, dex = 2.0089, agi = 2.0089, vit = 11.9196, per = 4.0179, wil = 6.6964 } },
    [9613] = { jobid = 9613, name = "SCRIPT_JOB_NAME_9613", jobtype = 5, bfmodel = "diguomishi", hp = 20, reqLvl = 50, preJob = 613, reqloot = 21613, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,0}, reqmappoint = 901, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 60, wil = 90 }, resCost = { [916]=1 }, base = { str = 0, dex = 0, agi = 0, vit = 3.125, per = 12.9375, wil = 13.9375 } },
    [9614] = { jobid = 9614, name = "SCRIPT_JOB_NAME_9614", jobtype = 5, bfmodel = "shiyueqishi", hp = 20, reqLvl = 50, preJob = 614, reqloot = 21614, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {0,0,1}, reqmappoint = 52012, req = { str = 0, dex = 0, agi = 0, val = 0, pre = 60, wil = 90 }, resCost = { [901]=1 }, base = { str = 0, dex = 0, agi = 2.25, vit = 1.5, per = 14.25, wil = 12 } },
    [9712] = { jobid = 9712, name = "SCRIPT_JOB_NAME_9712", jobtype = 5, bfmodel = "qizongjiansheng", hp = 20, reqLvl = 50, preJob = 712, reqloot = 21712, silver = 0, defSlot = 4, isElite = 1, eliteTrans = {1,1,0}, reqmappoint = 935, req = { str = 0, dex = 60, agi = 90, val = 0, pre = 0, wil = 0 }, resCost = { [921]=1 }, base = { str = 0, dex = 10.5, agi = 12, vit = 1.5, per = 6, wil = 0 } },
}

M.SKILLS = {}
local function registerChain(baseId, count, meta)
    for rank = 1, count do
        local id = baseId + rank - 1
        M.SKILLS[id] = {
            id = id,
            name = "SCRIPT_SKILL_NAME_" .. tostring(id),
            baseId = baseId,
            rank = rank,
            maxRank = count,
            groupID = baseId,                       -- 同链同级，替代原版 loadEnd 派生的 groupID
            nextskill = (rank < count) and (id + 1) or 0,
            ctype = 1,
            type = 0,
            slot = meta.slot,                       -- 客户端原值：位掩码(bit0=内部槽1)
            apcost = 0,
            isap = 0,
            actor_prop_weight = meta.weight or 0,
            skillType = meta.skillType,
            eliteType = meta.eliteType or 0,
            isElite = 0,
            notReplaced = 0,
        }
    end
end
-- 真实链：50204→50205（slot=129, eliteType=1, skillType=1）
registerChain(50204, 2, { slot = 129, eliteType = 1, skillType = 1, weight = 0 })
-- 真实链：50402→50403→50404→50405（slot=129, eliteType=2, skillType=2）
registerChain(50402, 4, { slot = 129, eliteType = 2, skillType = 2, weight = 0 })
-- 真实链：1101..1112 / 1201..1212（slot=120, eliteType=0, skillType=6, actor_prop_weight=1）
registerChain(1101, 12, { slot = 120, eliteType = 0, skillType = 6, weight = 1 })
registerChain(1201, 12, { slot = 120, eliteType = 0, skillType = 6, weight = 1 })

-- 只读查询接口（供测试/文档/其它模块复用）
function M.getJob(jobId)
    local id = tonumber(jobId)
    return id and M.JOBS[id] or nil
end

function M.getSkill(skillId)
    local id = tonumber(skillId)
    return id and M.SKILLS[id] or nil
end

-- 当前职业解锁的技能槽数（内部 1..N）：defSlot+3（精英+2，与客户端 SkillPart:bLockSlot 一致）
function M.unlockSlotCount(jobId)
    local job = M.getJob(jobId)
    if not job then return 0 end
    local n = (tonumber(job.defSlot) or 0) + 3
    if tonumber(job.isElite) == 1 then n = n + 2 end
    return n
end

function M.isEliteJob(jobId)
    local job = M.getJob(jobId)
    return job ~= nil and tonumber(job.isElite) == 1
end

-- 技能槽位数组长度（内部槽 1..N）：普通职业 1..6；精英 defSlot4 + 3 + 2 = 9
-- （客户端 SKILL_TYPE_SLOT 1..9；SkillsSC.slots 1 基下发，见 RunGameState/ThingFactory:SkillsSC）
function M.maxSlotsForJob(jobId)
    if M.isEliteJob(jobId) then return ELITE_MAX_SLOTS end
    return MAX_SLOTS
end

local function roundInt(x)
    return math.floor((tonumber(x) or 0) + 0.5)
end

-- CREATURE_PROP_ELITE_TRANS 数字解包：lock*1000 + str*100 + vit*10 + per
-- （EliteExtraPropSwapWnd.dec:69-79：从个位起依次 values[3]=per, values[2]=vit, values[1]=str）
local function decodeEliteTrans(packed)
    local p = tonumber(packed)
    if not p or p <= 0 then return nil end
    p = math.floor(p)
    local d3 = p % 10; p = math.floor(p / 10)
    local d2 = p % 10; p = math.floor(p / 10)
    local d1 = p % 10
    return d1, d2, d3
end
M.decodeEliteTrans = decodeEliteTrans

local function eliteDigits(job, packed)
    local d1, d2, d3 = decodeEliteTrans(packed)
    if d1 ~= nil then return d1, d2, d3 end
    local dt = type(job) == "table" and job.eliteTrans or nil
    if type(dt) == "table" then
        return tonumber(dt[1]) or 0, tonumber(dt[2]) or 0, tonumber(dt[3]) or 0
    end
    return 0, 0, 0
end

-- 精英额外属性离线加成（依据 String2 UI_ELITE_EXTRA_PROP_DETAIL 文案系数）：
--   力量(0): 物攻 + 力量*0.25；技巧(1): 战斗内溢出转化（离线未建模，0）
--   体质(0): 生命上限 + 体质*0.75；敏捷(1): 战斗内溢出转化（0）
--   感知(0): 法攻/法防各 + 感知*0.2；意志(1): 战斗内溢出转化（0）
-- 非精英恒为零；未设置 CREATURE_PROP_ELITE_TRANS(0) 时按职业 defaultEliteTrans。
function M.eliteBonusFrom(job, packed, str, vit, per)
    if not (type(job) == "table" and tonumber(job.isElite) == 1) then
        return { patk = 0, hp = 0, matk = 0, mdef = 0 }
    end
    local d1, d2, d3 = eliteDigits(job, packed)
    local out = { patk = 0, hp = 0, matk = 0, mdef = 0 }
    str = tonumber(str) or 0
    vit = tonumber(vit) or 0
    per = tonumber(per) or 0
    if d1 == 0 then out.patk = roundInt(str * 0.25) end
    if d2 == 0 then out.hp = roundInt(vit * 0.75) end
    if d3 == 0 then
        out.matk = roundInt(per * 0.2)
        out.mdef = roundInt(per * 0.2)
    end
    return out
end

function M.eliteBonus(job, packed, props)
    props = type(props) == "table" and props or {}
    return M.eliteBonusFrom(job, packed,
        props[P.CREATURE_PROP_STR], props[P.CREATURE_PROP_VIT], props[P.CREATURE_PROP_PER])
end

function M.learnableSkillIds()
    local out = {}
    for _, id in ipairs({ 50204, 50402, 1101, 1201 }) do out[#out + 1] = id end
    return out
end

--------------------------------------------------------------------------------
-- 小工具
--------------------------------------------------------------------------------
local function asInt(v)
    if type(v) ~= "number" then return nil end
    if v ~= v or v == math.huge or v == -math.huge then return nil end
    if v % 1 ~= 0 then return nil end
    return v
end

local function hasBit(mask, bitIndex)
    mask = tonumber(mask) or 0
    local bitValue = 2 ^ ((tonumber(bitIndex) or 0) - 1)
    if bitValue <= 0 then return false end
    return math.floor(mask / bitValue) % 2 == 1
end

local function actorOf(store, uid)
    if type(store) ~= "table" or type(store.actors) ~= "table" then return nil end
    if uid == nil then return nil end
    local a = store.actors[uid]
    if type(a) == "table" then return a end
    for _, v in pairs(store.actors) do
        if type(v) == "table" and tonumber(v.uid) == uid then return v end
    end
    return nil
end

-- 按协议里的 actorId（= props[ACTOR_PROP_ACTORID]，不是 thing uid）查角色；
-- 兼容旧存档/测试里 actorId 与 uid 相同的情况。
local function actorByActorId(store, actorId)
    local id = asInt(actorId)
    if not id or id <= 0 then return nil end
    if type(store) ~= "table" or type(store.actors) ~= "table" then return nil end
    for _, a in pairs(store.actors) do
        if type(a) == "table" then
            local db = type(a.props) == "table" and tonumber(a.props[P.ACTOR_PROP_ACTORID]) or nil
            if db == id then return a end
        end
    end
    local a = store.actors[id]
    if type(a) == "table" then
        local db = type(a.props) == "table" and tonumber(a.props[P.ACTOR_PROP_ACTORID]) or nil
        if db == nil or db == id then return a end
    end
    return nil
end

local function actorDbIdOf(actor)
    local props = type(actor) == "table" and actor.props or nil
    local id = type(props) == "table" and tonumber(props[P.ACTOR_PROP_ACTORID]) or nil
    if not id then id = tonumber(actor and actor.actorId) or tonumber(actor and actor.uid) or 0 end
    return id
end

local function resOf(store, id)
    local r = (type(store) == "table" and type(store.resources) == "table") and store.resources[id] or nil
    if type(r) == "table" then return tonumber(r.value) or 0 end
    return tonumber(r) or 0
end

local function skillsOf(actor)
    if type(actor.skills) == "table" then return actor.skills end
    return {}
end

local function slotValue(actor, internalSlot)
    local slots = actor and actor.slots
    if type(slots) ~= "table" then return 0 end
    local v = tonumber(slots[internalSlot]) or 0
    if v < 0 then v = 0 end
    return math.floor(v)
end

local function findIn(list, target)
    for i, v in ipairs(list or {}) do
        if v == target then return i end
    end
    return nil
end

-- 在已学列表 vs 已装配 slots 中查找技能（只读）
local function isEquipped(actor, skillId)
    if type(actor.slots) ~= "table" then return false end
    local cap = M.maxSlotsForJob(type(actor.props) == "table" and actor.props[P.CREATURE_PROP_OCCUP] or nil)
    for s = 1, cap do
        if (tonumber(actor.slots[s]) or 0) == skillId then return true end
    end
    -- 兼容非连续数字键的存档（含精英槽 7..9）
    for _, v in pairs(actor.slots) do
        if tonumber(v) == skillId then return true end
    end
    return false
end

local function ownsSkill(actor, skillId)
    return findIn(skillsOf(actor), skillId) ~= nil or isEquipped(actor, skillId)
end

local function ownedStageOfGroup(actor, groupID)
    for _, id in ipairs(skillsOf(actor)) do
        local d = M.SKILLS[id]
        if d and d.groupID == groupID then return id end
    end
    if type(actor.slots) == "table" then
        for _, raw in pairs(actor.slots) do
            local id = tonumber(raw) or 0
            if id > 0 then
                local d = M.SKILLS[id]
                if d and d.groupID == groupID then return id end
            end
        end
    end
    return nil
end

-- 仅成功路径调用：补齐 actor.skills / actor.slots 的标准形状
-- 非精英规范到 1..6（保持 v4 存档/测试 6 项数组）；精英规范到 1..9。
local function ensureSkillState(actor)
    if type(actor.skills) ~= "table" then actor.skills = {} end
    if type(actor.slots) ~= "table" then actor.slots = {} end
    local slots = actor.slots
    local cap = M.maxSlotsForJob(type(actor.props) == "table" and actor.props[P.CREATURE_PROP_OCCUP] or nil)
    for i = 1, cap do
        local v = tonumber(slots[i]) or 0
        if v < 0 then v = 0 end
        slots[i] = math.floor(v)
    end
    return actor.skills, slots
end

-- SkillsSC.slots 的线数组：长度随职业（非精英 6、精英 9），从 1 连续到 cap
local function slotsForWire(actor)
    local cap = M.maxSlotsForJob(type(actor.props) == "table" and actor.props[P.CREATURE_PROP_OCCUP] or nil)
    local slots = type(actor.slots) == "table" and actor.slots or {}
    local out = {}
    for i = 1, cap do out[i] = math.floor(tonumber(slots[i]) or 0) end
    for i = 1, cap do if out[i] < 0 then out[i] = 0 end end
    return out
end

local function addLearned(actor, skillId)
    local list = actor.skills
    if findIn(list, skillId) then return false end
    list[#list + 1] = skillId
    return true
end

local function silverOf(store)
    local user = store and store.user
    if type(user) ~= "table" then return 0 end
    local props = user.props
    local v = type(props) == "table" and props[P.USER_PROP_SILVER] or nil
    if type(v) ~= "number" then v = tonumber(user.silver) or 0 end
    return v
end

local function spendSilver(store, cost)
    cost = tonumber(cost) or 0
    if cost <= 0 then return silverOf(store) end
    local user = store.user
    user.props = user.props or {}
    local left = silverOf(store) - cost
    user.props[P.USER_PROP_SILVER] = left
    user.silver = left
    return left
end

local function touch(ctx)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
end

--------------------------------------------------------------------------------
-- 回包构造与推送
--------------------------------------------------------------------------------
local function send(ctx, subID, msg)
    if ctx and ctx.respond then ctx.respond(C.cmd.THING, subID, msg) end
    return msg
end

local function pushBrushProp(ctx, uid, propId, value)
    if not (ctx and ctx.respond and propId) then return nil end
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = tonumber(uid) or 0
    msg.propID = propId
    msg.valueType = 0
    msg.intValue = tonumber(value) or 0
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
    return msg
end

local function pushSilver(ctx, store)
    local user = store and store.user
    if type(user) ~= "table" then return nil end
    return pushBrushProp(ctx, user.uid or 0, P.USER_PROP_SILVER, silverOf(store))
end

-- 资源扣减后的刷新：eResourceRefreshSC(1043) -> ThingFactory:ResourcePartSC(ret,bUpdate=true)
-- entries = { {id=, value=}, ... }；只发变化项（客户端逐项 addRes 并弹 EXPEND_FLOAT_MSG）。
local function pushResourceRefresh(ctx, entries)
    if not (ctx and ctx.respond) or type(entries) ~= "table" or #entries == 0 then return nil end
    local sub = C.pb.Thing.eResourceRefreshSC
    if not sub then return nil end
    local msg = pbwrap.new("ThingMsg_pb", "ResourcePartSC")
    for _, e in ipairs(entries) do
        local item = msg.res:add()
        item.id = tonumber(e.id) or 0
        item.value = tonumber(e.value) or 0
        item.gen = 0
        item.lastYear = 0
        item.curYear = 0
    end
    ctx.respond(C.cmd.THING, sub, msg)
    return msg
end

local function buildSkillsSC(actor)
    local msg = pbwrap.new("ThingMsg_pb", "SkillsSC")
    msg.uid = tonumber(actor.uid) or 0
    pbwrap.fillRepeated(msg, "skills", actor.skills or {})
    pbwrap.fillRepeated(msg, "slots", slotsForWire(actor))
    msg.skillId = tonumber(actor.skillId) or 0
    msg.adSkillId = tonumber(actor.adSkillId) or 0
    return msg
end

local function pushSkills(ctx, actor)
    return send(ctx, C.pb.Thing.eSkillsSC, buildSkillsSC(actor))
end

local function pushActiveSkill(ctx, actor)
    local msg = pbwrap.new("ThingMsg_pb", "ActiveSkillSC")
    msg.uid = tonumber(actor.uid) or 0
    msg.skillId = tonumber(actor.skillId) or 0
    msg.adSkillId = tonumber(actor.adSkillId) or 0
    return send(ctx, C.pb.Thing.eActiveSkillSC, msg)
end

local function buildLearnSC(errCode, uid, skillId)
    local msg = pbwrap.new("ThingMsg_pb", "LearnSkillSC")
    msg.errCode = errCode
    msg.uid = tonumber(uid) or 0
    msg.skillId = tonumber(skillId) or 0
    return msg
end

local function buildUpgradeSC(errCode, uid, skillId)
    local msg = pbwrap.new("ThingMsg_pb", "UpgradeSkillSC")
    msg.errCode = errCode
    msg.uid = tonumber(uid) or 0
    msg.skillId = tonumber(skillId) or 0
    return msg
end

local function buildEquipSC(errCode, uid, slot, skillId, oldSkillId)
    local msg = pbwrap.new("ThingMsg_pb", "EquipSkillSC")
    msg.errCode = errCode
    msg.uid = tonumber(uid) or 0
    msg.slot = tonumber(slot) or 0
    msg.skillId = tonumber(skillId) or 0
    msg.oldSkillId = tonumber(oldSkillId) or 0
    return msg
end

local function buildChangeJobSC(errCode, uid)
    local msg = pbwrap.new("ThingMsg_pb", "ChangeJobSC")
    msg.errCode = errCode
    msg.uid = tonumber(uid) or 0
    return msg
end

--------------------------------------------------------------------------------
-- 转职：ChangeJobCS{uid,newJobId} -> ChangeJobSC{errCode,uid} + 属性刷新
--------------------------------------------------------------------------------
local STAT_PROPS = {
    { key = "str", prop = P.CREATURE_PROP_STR },
    { key = "dex", prop = P.CREATURE_PROP_DEX },
    { key = "agi", prop = P.CREATURE_PROP_AGI },
    { key = "vit", prop = P.CREATURE_PROP_VIT },
    { key = "per", prop = P.CREATURE_PROP_PER },
    { key = "wil", prop = P.CREATURE_PROP_WIL },
}

local function baseStat(job, key)
    return (job and job.base and tonumber(job.base[key])) or 0
end

local function jobCost(job)
    local silver = type(job) == "table" and (tonumber(job.silver) or 0) or 0
    local res = type(job) == "table" and job.resCost or nil
    if type(res) ~= "table" or next(res) == nil then res = nil end
    return silver, res
end

-- 扣减资源（只读校验应在调用前完成）。返回按 id 升序的 { {id=,value=}, ... }
local function spendJobResources(store, resCost)
    local changed = {}
    if type(resCost) ~= "table" then return changed end
    local ids = {}
    for id, need in pairs(resCost) do
        if (tonumber(need) or 0) > 0 then ids[#ids + 1] = tonumber(id) or 0 end
    end
    table.sort(ids)
    store.resources = type(store.resources) == "table" and store.resources or {}
    for _, id in ipairs(ids) do
        local need = tonumber(resCost[id]) or 0
        local left = resOf(store, id) - need
        if left < 0 then left = 0 end
        local cur = store.resources[id]
        local gen, lastYear, curYear = 0, 0, 0
        if type(cur) == "table" then
            gen = tonumber(cur.gen) or 0
            lastYear = tonumber(cur.lastYear) or 0
            curYear = tonumber(cur.curYear) or 0
        end
        store.resources[id] = { value = left, gen = gen, lastYear = lastYear, curYear = curYear }
        changed[#changed + 1] = { id = id, value = left }
    end
    return changed
end

-- 检查转职门槛（只读）。返回 errCode, detail
local function checkJobChange(store, actor, newJob)
    if newJob.starter then return E_OP, "starter is not a transfer target" end
    local curJob = M.getJob(actor.props and actor.props[P.CREATURE_PROP_OCCUP])
    if not curJob then return E_OP, "current job not supported" end
    local curId = tonumber(curJob.jobid)
    if newJob.jobid == curId then return E_OP, "already in this job" end
    if tonumber(newJob.preJob) ~= curId then return E_OP, "preJob mismatch" end
    local props = actor.props or {}
    local lvl = tonumber(props[P.CREATURE_PROP_LVL]) or 0
    if lvl < (tonumber(newJob.reqLvl) or 0) then return E_OP, "level too low" end
    local req = newJob.req or {}
    local function need(key, propId)
        local n = tonumber(req[key]) or 0
        if n > 0 and (tonumber(props[propId]) or 0) < n then return false end
        return true
    end
    if not need("str", P.CREATURE_PROP_STR) then return E_OP, "STR too low" end
    if not need("dex", P.CREATURE_PROP_DEX) then return E_OP, "DEX too low" end
    if not need("agi", P.CREATURE_PROP_AGI) then return E_OP, "AGI too low" end
    if not need("val", P.CREATURE_PROP_VIT) then return E_OP, "VIT too low" end
    if not need("pre", P.CREATURE_PROP_PER) then return E_OP, "PER too low" end
    if not need("wil", P.CREATURE_PROP_WIL) then return E_OP, "WIL too low" end
    local cost, resCost = jobCost(newJob)
    if cost > 0 and silverOf(store) < cost then return E_SILVER, "silver not enough" end
    if resCost and M.RULES.enforceJobResCost ~= false then
        for id, need in pairs(resCost) do
            local n = tonumber(need) or 0
            if n > 0 and resOf(store, id) < n then return E_OP, "resource not enough" end
        end
    end
    return OK, nil
end

function M.changeJobReq(ctx, req)
    local store = ctx and ctx.store
    local uid = asInt(req and req.uid)
    local newId = asInt(req and req.newJobId)
    local respUid = uid or 0
    local actor = (uid and uid > 0) and actorOf(store, uid) or nil
    if not actor then
        send(ctx, C.pb.Thing.eChangeJobSC, buildChangeJobSC(E_NULL, respUid))
        return
    end
    respUid = tonumber(actor.uid) or uid or 0
    local newJob = newId and M.JOBS[newId] or nil
    if not newJob then
        send(ctx, C.pb.Thing.eChangeJobSC, buildChangeJobSC(E_OP, respUid))
        return
    end
    actor.props = actor.props or {}
    local props = actor.props
    local errCode = checkJobChange(store, actor, newJob)
    if errCode ~= OK then
        send(ctx, C.pb.Thing.eChangeJobSC, buildChangeJobSC(errCode, respUid))
        return
    end
    local curJob = M.getJob(props[P.CREATURE_PROP_OCCUP])
    local cost, resCost = jobCost(newJob)

    -- 先算好全部新值（此时尚未写入任何状态）
    local newStats = {}
    for _, def in ipairs(STAT_PROPS) do
        local oldVal = tonumber(props[def.prop]) or 0
        local shifted = oldVal + baseStat(newJob, def.key) - baseStat(curJob, def.key)
        newStats[def.prop] = math.floor(shifted + 0.5)
    end

    -- 精英额外属性：HP_MAX 先按职业系数缩放，再用「旧方向加成→新方向加成」差值修正
    -- （非精英两者恒 0；切入精英时按精英职业 defaultEliteTrans 的体质方向给加成）
    local oldPacked = tonumber(props[P.CREATURE_PROP_ELITE_TRANS]) or 0
    local oldBonus = M.eliteBonus(curJob, oldPacked, props)
    local newBonus = M.eliteBonusFrom(newJob, oldPacked,
        newStats[P.CREATURE_PROP_STR], newStats[P.CREATURE_PROP_VIT], newStats[P.CREATURE_PROP_PER])

    local oldHpMax = tonumber(props[P.CREATURE_PROP_HP_MAX]) or tonumber(props[P.CREATURE_PROP_HP]) or 1
    if oldHpMax <= 0 then oldHpMax = 1 end
    local curHp = tonumber(props[P.CREATURE_PROP_HP]) or oldHpMax
    local oldMul = tonumber(curJob.hp) or 1
    if oldMul <= 0 then oldMul = 1 end
    local newMul = tonumber(newJob.hp) or 1
    if newMul <= 0 then newMul = 1 end
    local newHpMax = math.floor(oldHpMax * newMul / oldMul + 0.5)
        - (tonumber(oldBonus.hp) or 0) + (tonumber(newBonus.hp) or 0)
    if newHpMax < 1 then newHpMax = 1 end
    local newHp = curHp
    if newHp > newHpMax then newHp = newHpMax end
    if newHp < 0 then newHp = 0 end

    -- 提交：扣费（银币 + 高阶/精英职业资源）+ 写入职业/属性/派生属性
    local leftSilver = spendSilver(store, cost)
    local changedRes = spendJobResources(store, resCost)
    local changed = {}
    local function setProp(propId, value)
        props[propId] = value
        changed[#changed + 1] = { propId = propId, value = value }
    end
    setProp(P.CREATURE_PROP_OCCUP, newId)
    for _, def in ipairs(STAT_PROPS) do
        setProp(def.prop, newStats[def.prop])
    end
    setProp(P.CREATURE_PROP_HP_MAX, newHpMax)
    setProp(P.CREATURE_PROP_HP, newHp)

    local str = newStats[P.CREATURE_PROP_STR] or 0
    local dex = newStats[P.CREATURE_PROP_DEX] or 0
    local agi = newStats[P.CREATURE_PROP_AGI] or 0
    local vit = newStats[P.CREATURE_PROP_VIT] or 0
    local wil = newStats[P.CREATURE_PROP_WIL] or 0
    -- 与 logic/thing.lua propsFromTemplate 相同的离线派生公式（模板 atk/matk/pdef/mdef 加成为 0）
    -- + 精英方向加成（非精英为 0，与 v4 数值完全一致）
    setProp(P.CREATURE_PROP_PATK, str * 2 + (tonumber(newBonus.patk) or 0))
    setProp(P.CREATURE_PROP_PDEF, math.floor(vit / 2))
    setProp(P.CREATURE_PROP_MATK, wil * 2 + (tonumber(newBonus.matk) or 0))
    setProp(P.CREATURE_PROP_MDEF, math.floor(wil / 2) + (tonumber(newBonus.mdef) or 0))
    setProp(P.CREATURE_PROP_BATTLE_AGI, agi)
    setProp(P.CREATURE_PROP_WGT_MAX, 1000 + str * 100)
    setProp(P.CREATURE_PROP_PHIT, 100 + dex * 2)
    setProp(P.CREATURE_PROP_MHIT, 100 + wil * 2)

    touch(ctx)
    -- 先回 ChangeJobSC（客户端凭 errCode==OK 触发成功事件），再推每个变化的属性
    send(ctx, C.pb.Thing.eChangeJobSC, buildChangeJobSC(OK, respUid))
    for _, item in ipairs(changed) do
        pushBrushProp(ctx, respUid, item.propId, item.value)
    end
    if cost > 0 then pushSilver(ctx, store) end
    if #changedRes > 0 then pushResourceRefresh(ctx, changedRes) end
    -- 职业变化也会改变技能槽解锁数（defSlot+3；精英再+2），补一帧技能态让角色页/技能窗一致
    pushSkills(ctx, actor)
    -- v6 成就 10013：转职成功后重算主战队中的高级职业角色数（状态派生，不累加转职次数）
    pcall(function() require("logic.achievement").sync(store, ctx) end)
end

--------------------------------------------------------------------------------
-- 技能学习：LearnSkillCS / eLearnSkillSC(1038) -> LearnSkillSC{errCode,uid,skillId}
--------------------------------------------------------------------------------
local function skillMutationTail(ctx, store, actor, cost)
    touch(ctx)
    pushSkills(ctx, actor)
    pushActiveSkill(ctx, actor)
    if (tonumber(cost) or 0) > 0 then pushSilver(ctx, store) end
end

function M.learnSkillReq(ctx, req)
    local store = ctx and ctx.store
    local reqUid = asInt(req and req.uid)
    local reqSkill = asInt(req and req.skillId)
    local respUid = reqUid or 0
    local respSkill = reqSkill or 0
    local actor = (reqUid and reqUid > 0) and actorOf(store, reqUid) or nil
    if not actor then
        send(ctx, C.pb.Thing.eLearnSkillSC, buildLearnSC(E_NULL, respUid, respSkill))
        return
    end
    respUid = tonumber(actor.uid) or respUid
    local def = reqSkill and M.SKILLS[reqSkill] or nil
    if not def or def.rank ~= 1 then
        send(ctx, C.pb.Thing.eLearnSkillSC, buildLearnSC(E_OP, respUid, respSkill))
        return
    end
    -- 同组任意一级已拥有（已学或已装备）都不可重复学习
    if ownedStageOfGroup(actor, def.groupID) then
        send(ctx, C.pb.Thing.eLearnSkillSC, buildLearnSC(E_OP, respUid, respSkill))
        return
    end
    local cost = tonumber(M.RULES.learnSilverCost) or 0
    if cost > 0 and silverOf(store) < cost then
        send(ctx, C.pb.Thing.eLearnSkillSC, buildLearnSC(E_SILVER, respUid, respSkill))
        return
    end
    -- 提交
    ensureSkillState(actor)
    spendSilver(store, cost)
    addLearned(actor, reqSkill)
    send(ctx, C.pb.Thing.eLearnSkillSC, buildLearnSC(OK, respUid, reqSkill))
    skillMutationTail(ctx, store, actor, cost)
end

--------------------------------------------------------------------------------
-- 技能升级：UpgradeSkillCS / eUpgradeSkillSC(1039) -> UpgradeSkillSC{errCode,uid,skillId=旧id}
--------------------------------------------------------------------------------
function M.upgradeSkillReq(ctx, req)
    local store = ctx and ctx.store
    local reqUid = asInt(req and req.uid)
    local reqSkill = asInt(req and req.skillId)
    local respUid = reqUid or 0
    local respSkill = reqSkill or 0
    local actor = (reqUid and reqUid > 0) and actorOf(store, reqUid) or nil
    if not actor then
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_NULL, respUid, respSkill))
        return
    end
    respUid = tonumber(actor.uid) or respUid
    local def = reqSkill and M.SKILLS[reqSkill] or nil
    if not def then
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_OP, respUid, respSkill))
        return
    end
    -- 请求的必须是当前实际拥有的这一级（已学未装或已装配）
    if not ownsSkill(actor, reqSkill) then
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_OP, respUid, respSkill))
        return
    end
    local newId = tonumber(def.nextskill) or 0
    local newDef = newId > 0 and M.SKILLS[newId] or nil
    if not newDef or newDef.groupID ~= def.groupID then
        -- 已是最高级/表内无下一级
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_OP, respUid, respSkill))
        return
    end
    if ownsSkill(actor, newId) then
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_OP, respUid, respSkill))
        return
    end
    local cost = tonumber(M.RULES.upgradeSilverCost) or 0
    if cost > 0 and silverOf(store) < cost then
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_SILVER, respUid, respSkill))
        return
    end

    -- 提交：扣费，把已学列表/槽位里的 oldId 全部替换为 newId（装备中的保持原槽）
    ensureSkillState(actor)
    spendSilver(store, cost)
    local replaced = false
    local skills = actor.skills
    for i = 1, #skills do
        if skills[i] == reqSkill then
            skills[i] = newId
            replaced = true
        end
    end
    local slots = actor.slots
    local cap = M.maxSlotsForJob(type(actor.props) == "table" and actor.props[P.CREATURE_PROP_OCCUP] or nil)
    for s = 1, cap do
        if slots[s] == reqSkill then
            slots[s] = newId
            replaced = true
        end
    end
    -- 理论上 ownsSkill 已保证 replaced；防御性兜底（不把失败写进状态）
    if not replaced then
        -- 回滚扣费与刚做的规范化（极少见：slots 非 1..6 键的异常存档）
        actor.skills = skills
        -- 归还银币
        if cost > 0 then
            local user = store.user
            user.props[P.USER_PROP_SILVER] = silverOf(store) + cost
            user.silver = user.props[P.USER_PROP_SILVER]
        end
        send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(E_OP, respUid, respSkill))
        return
    end
    -- 回显旧 id（客户端据此找 nextskill 刷新 UI/槽），随后推权威 SkillsSC/ActiveSkillSC
    send(ctx, C.pb.Thing.eUpgradeSkillSC, buildUpgradeSC(OK, respUid, reqSkill))
    skillMutationTail(ctx, store, actor, cost)
end

--------------------------------------------------------------------------------
-- 技能装配/卸载：EquipSkillCS(eEquipSkillCSC=1012) -> EquipSkillSC
--------------------------------------------------------------------------------
function M.equipSkillReq(ctx, req)
    local store = ctx and ctx.store
    local reqUid = asInt(req and req.uid)
    local reqSlot = asInt(req and req.slot)        -- 线槽位 0 基
    local reqSkill = asInt(req and req.skillId)    -- 0 = 卸载
    local respUid = reqUid or 0
    local respSlot = reqSlot or 0
    local respSkill = reqSkill or 0
    local function fail(errCode, oldSkillId)
        send(ctx, C.pb.Thing.eEquipSkillCSC,
            buildEquipSC(errCode, respUid, respSlot, respSkill, oldSkillId or 0))
    end
    local actor = (reqUid and reqUid > 0) and actorOf(store, reqUid) or nil
    if not actor then return fail(E_NULL, 0) end
    respUid = tonumber(actor.uid) or respUid
    if reqSlot == nil or reqSkill == nil then return fail(E_OP, 0) end
    actor.props = actor.props or {}
    local job = M.getJob(actor.props[P.CREATURE_PROP_OCCUP])
    local wireMax = M.maxSlotsForJob(actor.props[P.CREATURE_PROP_OCCUP])
    if reqSlot < 0 or reqSlot >= wireMax then return fail(E_OP, 0) end
    local internal = reqSlot + 1
    local old = slotValue(actor, internal)
    local unlocked = M.unlockSlotCount(actor.props[P.CREATURE_PROP_OCCUP])

    -- 槽位 2（内部 2，线 1）保留给职业被动，离线不开放
    if internal == 2 then return fail(E_OP, old) end

    if reqSkill < 0 then return fail(E_OP, old) end

    if reqSkill == 0 then
        -- 卸载：该槽须已解锁且非空
        if internal > unlocked then return fail(E_OP, old) end
        if old <= 0 then return fail(E_OP, 0) end
        ensureSkillState(actor)
        actor.slots[internal] = 0
        addLearned(actor, old)
        touch(ctx)
        send(ctx, C.pb.Thing.eEquipSkillCSC, buildEquipSC(OK, respUid, reqSlot, 0, old))
        pushSkills(ctx, actor)
        pushActiveSkill(ctx, actor)
        return
    end

    local def = M.SKILLS[reqSkill]
    if not def then return fail(E_OP, old) end
    -- 当前是否已拥有：已学未装 或 已装在同一个槽（换到别的槽不允许同一技能占两处）
    local inLearned = findIn(skillsOf(actor), reqSkill) ~= nil
    local equippedElsewhere = false
    if type(actor.slots) == "table" then
        for s, raw in pairs(actor.slots) do
            if (tonumber(raw) or 0) == reqSkill then
                if s ~= internal then equippedElsewhere = true end
            end
        end
    end
    if old == reqSkill then return fail(E_OP, old) end           -- 已在目标槽，无操作
    if equippedElsewhere then return fail(E_OP, old) end
    if not inLearned then return fail(E_OP, old) end             -- 未学习/未拥有
    -- 槽位须解锁（defSlot+3）
    if internal > unlocked then return fail(E_OP, old) end
    -- 技能位掩码必须兼容该内部槽
    local mask = tonumber(def.slot) or 0
    if mask ~= 0 and not hasBit(mask, internal) then return fail(E_OP, old) end

    -- 提交
    ensureSkillState(actor)
    local skills = actor.skills
    local idx = findIn(skills, reqSkill)
    if idx then table.remove(skills, idx) end
    if old > 0 then addLearned(actor, old) end
    actor.slots[internal] = reqSkill
    touch(ctx)
    send(ctx, C.pb.Thing.eEquipSkillCSC, buildEquipSC(OK, respUid, reqSlot, reqSkill, old))
    pushSkills(ctx, actor)
    pushActiveSkill(ctx, actor)
end

--------------------------------------------------------------------------------
-- v6：训练所学习方向（ActorSetGrowthPerkCS，协议 1177/1178）
-- 说明：名称叫 GrowthPerk，但客户端实际是「重点培养方向 trend」单选，见文件头。
--------------------------------------------------------------------------------
local function globalCfg(name)
    local v = rawget(_G, name)
    if v ~= nil then return v end
    local ok, mod = pcall(require, "app.cfg." .. name)
    if ok and type(mod) == "table" then return mod end
    ok, mod = pcall(require, "app." .. name)
    if ok and type(mod) == "table" then return mod end
    return nil
end

local function trainingBuildingId()
    local bt = rawget(_G, "BuildingTypeEnum")
    return tonumber(bt and bt.BUILDING_TYPE_TRAINING) or 8
end

local function getTrainLevels()
    local cfg = globalCfg("CastleConfig")
    if type(cfg) ~= "table" then return nil end
    local buildings = nil
    if type(cfg.getBuildings) == "function" then
        local ok, r = pcall(cfg.getBuildings, cfg)
        if ok and type(r) == "table" then buildings = r end
    end
    if not buildings and type(cfg.buildings) == "table" then buildings = cfg.buildings end
    if not buildings and type(cfg.datebase) == "table" then buildings = cfg.datebase end
    local train = type(buildings) == "table" and buildings.train or nil
    if type(train) == "table" and type(train.levels) == "table" then return train.levels end
    return nil
end

local function trainingLevelOf(store)
    local c = type(store) == "table" and store.castle or nil
    local bs = type(c) == "table" and c.buildings or nil
    if type(bs) ~= "table" then return 0 end
    local id = trainingBuildingId()
    local b = bs[id] or bs[tostring(id)]
    local lv = type(b) == "table" and tonumber(b.level or b.lv) or tonumber(b) or 0
    if lv < 0 then lv = 0 end
    return math.floor(lv)
end

-- 当前训练所等级 nursery.subPerkPool；当前等级没有 nursery 配置时退回全等级并集
function M.trendPools(store)
    local levels = getTrainLevels()
    if not levels then return nil end
    local lv = trainingLevelOf(store)
    local cur = levels[lv + 1]
    local pools = type(cur) == "table" and type(cur.nursery) == "table" and cur.nursery.subPerkPool or nil
    if type(pools) == "table" and #pools > 0 then return pools end
    local merged, seen = {}, {}
    for _, lvCfg in ipairs(levels) do
        local nur = type(lvCfg) == "table" and lvCfg.nursery or nil
        for _, pool in ipairs(type(nur) == "table" and type(nur.subPerkPool) == "table" and nur.subPerkPool or {}) do
            local key = tostring(pool and pool.trend)
            if not seen[key] then
                seen[key] = true
                merged[#merged + 1] = pool
            end
        end
    end
    if #merged > 0 then return merged end
    return nil
end

-- 合法 trend 列表（升序）。无 CastleConfig（纯单测/配置未加载）时用 0..4 兜底。
function M.allowedTrends(store)
    local out, seen = {}, {}
    for _, p in ipairs(M.trendPools(store) or {}) do
        local t = tonumber(type(p) == "table" and p.trend or p)
        if t and t >= 0 and t % 1 == 0 and not seen[t] then
            seen[t] = true
            out[#out + 1] = t
        end
    end
    if #out == 0 then
        for _, t in ipairs(M.RULES.trendFallback or { 0, 1, 2, 3, 4 }) do
            t = tonumber(t)
            if t and not seen[t] then
                seen[t] = true
                out[#out + 1] = t
            end
        end
    end
    table.sort(out)
    return out
end

-- 当前角色学习方向（props[ACTOR_PROP_PERK_TREND]，旧档缺字段时回退 actor.perkTrend/0）
function M.actorTrend(actor)
    if type(actor) ~= "table" then return 0 end
    local props = actor.props
    local v = type(props) == "table" and tonumber(props[P.ACTOR_PROP_PERK_TREND]) or nil
    if v == nil then v = tonumber(actor.perkTrend) or 0 end
    if v < 0 or v % 1 ~= 0 then v = 0 end
    return v
end

-- 某方向在 CastleConfig 里的学习特性池（供训练所结算/后续接入筛选使用）
function M.trendPerkPool(store, trend)
    trend = tonumber(trend)
    if trend == nil then return nil end
    local function cp(v)
        if type(v) ~= "table" then return nil end
        local o = {}
        for i = 1, #v do o[i] = v[i] end
        return o
    end
    for _, p in ipairs(M.trendPools(store) or {}) do
        if type(p) == "table" and tonumber(p.trend) == trend then
            return {
                trend = trend,
                name = p.name,
                perks = cp(p.perks),
                manorPerks = cp(p.manorPerks),
                studentPerks = cp(p.studentPerks),
                godPerks = cp(p.godPerks),
            }
        end
    end
    return nil
end

local function inNurseryStudents(store, actor)
    local c = type(store) == "table" and store.castle or nil
    local n = type(c) == "table" and c.nursery or nil
    local list = type(n) == "table" and n.students or nil
    if type(list) ~= "table" then return false end
    local db = actorDbIdOf(actor)
    local uid = tonumber(actor and actor.uid) or 0
    for _, v in ipairs(list) do
        local id = tonumber(v)
        if id and id > 0 and (id == db or id == uid) then return true end
    end
    return false
end

function M.setGrowthPerkReq(ctx, req)
    local store = ctx and ctx.store
    local reqActor = asInt(req and req.actorId)
    local reqTrend = asInt(req and req.perkGroup)

    local function reply(errCode, actorDbId)
        local msg = pbwrap.new("ThingMsg_pb", "ActorSetGrowthPerkSC")
        msg.gameErrCode = errCode
        msg.actorId = tonumber(actorDbId) or 0
        send(ctx, C.pb.Thing.eActorSetGrowthPerkSC, msg)
        return msg
    end

    local actor = actorByActorId(store, reqActor)
    if not actor then
        reply(E_NULL, reqActor or 0)
        return
    end
    local dbId = actorDbIdOf(actor)

    -- 参数 / 配置方向 / 未解锁方向；失败只回错误码 SC，不改存档不推属性
    if reqTrend == nil or reqTrend < 0 then reply(E_OP, dbId); return end
    local allowed = false
    for _, t in ipairs(M.allowedTrends(store)) do
        if t == reqTrend then allowed = true; break end
    end
    if not allowed then
        print(string.format("[GROWTH] trend rejected actor=%s trend=%s (not in subPerkPool)", tostring(dbId), tostring(reqTrend)))
        reply(E_OP, dbId)
        return
    end
    -- 客户端 NurseryTrendWnd.dec:74-77：已在训练所学生组里的角色禁改方向（UI 灰）
    if inNurseryStudents(store, actor) then
        print(string.format("[GROWTH] trend rejected actor=%s trend=%s (in nursery students)", tostring(dbId), tostring(reqTrend)))
        reply(E_OP, dbId)
        return
    end

    actor.props = type(actor.props) == "table" and actor.props or {}
    local propVal = tonumber(actor.props[P.ACTOR_PROP_PERK_TREND])
    local curTrend = propVal
    if curTrend == nil then curTrend = tonumber(actor.perkTrend) or 0 end

    if curTrend == reqTrend then
        -- 幂等：客户端只在 curTrend ~= 当前值时才发；重复请求回 OK 不改状态。
        -- 旧档只有 actor.perkTrend 镜像、props 缺 182 时补一次属性帧。
        if propVal ~= reqTrend then
            actor.props[P.ACTOR_PROP_PERK_TREND] = reqTrend
            actor.perkTrend = reqTrend
            touch(ctx)
            pushBrushProp(ctx, actor.uid, P.ACTOR_PROP_PERK_TREND, reqTrend)
        end
        reply(OK, dbId)
        return
    end

    actor.props[P.ACTOR_PROP_PERK_TREND] = reqTrend
    actor.perkTrend = reqTrend
    touch(ctx)
    -- 顺序：先推属性（actor.props[182] 更新），再回 SC —— 客户端收到
    -- ActorSetGrowthPerkSC(OK) 才派发 UPDATE_ACTOR_GROWTH_PERK(actorId)，
    -- 其消费者立刻读 actor:getProp(ACTOR_PROP_PERK_TREND)。
    pushBrushProp(ctx, actor.uid, P.ACTOR_PROP_PERK_TREND, reqTrend)
    reply(OK, dbId)
    print(string.format("[GROWTH] trend actor=%s %s->%s", tostring(dbId), tostring(curTrend), tostring(reqTrend)))
end

--------------------------------------------------------------------------------
-- v6：精英额外属性方向（ActorSetEliteTransCS，协议 1179；无回包 SC）
--------------------------------------------------------------------------------
local function applyEliteTrans(store, actor, job, newPack)
    local props = actor.props
    local oldPack = tonumber(props[P.CREATURE_PROP_ELITE_TRANS]) or 0
    local str = tonumber(props[P.CREATURE_PROP_STR]) or 0
    local dex = tonumber(props[P.CREATURE_PROP_DEX]) or 0
    local agi = tonumber(props[P.CREATURE_PROP_AGI]) or 0
    local vit = tonumber(props[P.CREATURE_PROP_VIT]) or 0
    local wil = tonumber(props[P.CREATURE_PROP_WIL]) or 0
    local per = tonumber(props[P.CREATURE_PROP_PER]) or 0
    local oldBonus = M.eliteBonusFrom(job, oldPack, str, vit, per)
    local newBonus = M.eliteBonusFrom(job, newPack, str, vit, per)

    local changed = {}
    local function put(propId, value)
        value = tonumber(value) or 0
        if (tonumber(props[propId]) or 0) ~= value then
            props[propId] = value
            changed[#changed + 1] = { propId = propId, value = value }
        end
    end

    put(P.CREATURE_PROP_ELITE_TRANS, newPack)
    actor.eliteTrans = newPack

    -- 生命上限：旧方向加成 -> 新方向加成差值（非体质方向为 0）
    local oldHpMax = tonumber(props[P.CREATURE_PROP_HP_MAX]) or tonumber(props[P.CREATURE_PROP_HP]) or 1
    if oldHpMax <= 0 then oldHpMax = 1 end
    local newHpMax = oldHpMax - (tonumber(oldBonus.hp) or 0) + (tonumber(newBonus.hp) or 0)
    if newHpMax < 1 then newHpMax = 1 end
    put(P.CREATURE_PROP_HP_MAX, newHpMax)
    local hp = tonumber(props[P.CREATURE_PROP_HP]) or newHpMax
    if hp > newHpMax then put(P.CREATURE_PROP_HP, newHpMax) end

    -- 与转职相同的基准 + 新方向加成（幂等，不累加漂移）
    put(P.CREATURE_PROP_PATK, str * 2 + (tonumber(newBonus.patk) or 0))
    put(P.CREATURE_PROP_PDEF, math.floor(vit / 2))
    put(P.CREATURE_PROP_MATK, wil * 2 + (tonumber(newBonus.matk) or 0))
    put(P.CREATURE_PROP_MDEF, math.floor(wil / 2) + (tonumber(newBonus.mdef) or 0))
    put(P.CREATURE_PROP_BATTLE_AGI, agi)
    put(P.CREATURE_PROP_WGT_MAX, 1000 + str * 100)
    put(P.CREATURE_PROP_PHIT, 100 + dex * 2)
    put(P.CREATURE_PROP_MHIT, 100 + wil * 2)
    return changed
end

function M.setEliteTransReq(ctx, req)
    local store = ctx and ctx.store
    local actor = actorByActorId(store, req and req.actorId)
    if not actor then return end
    actor.props = type(actor.props) == "table" and actor.props or {}
    local job = M.getJob(actor.props[P.CREATURE_PROP_OCCUP])
    if not job or tonumber(job.isElite) ~= 1 then return end   -- 仅精英职业（actor:isElite）

    local lock = asInt(req and req.lock)
    local s = asInt(req and req.str)
    local v = asInt(req and req.vit)
    local p = asInt(req and req.per)
    -- 协议无错误回包：参数非法静默忽略（不改状态、不推帧）
    if not (lock == 1 or lock == 2) then return end
    if not (s == 0 or s == 1) or not (v == 0 or v == 1) or not (p == 0 or p == 1) then return end

    local newPack = lock * 1000 + s * 100 + v * 10 + p
    local oldPack = tonumber(actor.props[P.CREATURE_PROP_ELITE_TRANS]) or 0
    if newPack == oldPack then return end                    -- 幂等：无变化无帧

    local changed = applyEliteTrans(store, actor, job, newPack)
    if #changed == 0 then return end
    touch(ctx)
    for _, item in ipairs(changed) do
        pushBrushProp(ctx, actor.uid, item.propId, item.value)
    end
    print(string.format("[GROWTH] eliteTrans actor=%s occu=%s pack=%s->%s frames=%d",
        tostring(actorDbIdOf(actor)), tostring(job.jobid), tostring(oldPack), tostring(newPack), #changed))
end

--------------------------------------------------------------------------------
-- 集成辅助：高阶/精英转职所需资源清单 + 离线种子（供 Lead 在 login/thing 调用）
-- 注意：客户端 ChangeJobPromptWnd 的确定按钮由 UIRewardHelper.checkCostEnough 控制，
-- 缺资源时按钮是灰的、请求根本发不出来；只靠服务端放宽校验不够，必须把资源发到
-- ResourcePart（store.resources + ResourcePartSC/RefreshSC）。
--------------------------------------------------------------------------------
function M.jobCostResourceIds()
    local seen, out = {}, {}
    for _, job in pairs(M.JOBS) do
        if type(job) == "table" and type(job.resCost) == "table" then
            for id, n in pairs(job.resCost) do
                local rid = tonumber(id)
                if rid and (tonumber(n) or 0) > 0 and not seen[rid] then
                    seen[rid] = true
                    out[#out + 1] = rid
                end
            end
        end
    end
    table.sort(out)
    return out
end

-- 把 store.resources 中上述资源补到至少 amount（只增不减；返回补过的 {id,value} 列表）
function M.seedJobResources(store, amount)
    amount = tonumber(amount) or 999
    local changed = {}
    if type(store) ~= "table" then return changed end
    store.resources = type(store.resources) == "table" and store.resources or {}
    for _, id in ipairs(M.jobCostResourceIds()) do
        local cur = resOf(store, id)
        if cur < amount then
            local old = store.resources[id]
            local gen, lastYear, curYear = 0, 0, 0
            if type(old) == "table" then
                gen = tonumber(old.gen) or 0
                lastYear = tonumber(old.lastYear) or 0
                curYear = tonumber(old.curYear) or 0
            end
            store.resources[id] = { value = amount, gen = gen, lastYear = lastYear, curYear = curYear }
            changed[#changed + 1] = { id = id, value = amount }
        end
    end
    return changed
end

--------------------------------------------------------------------------------
-- 路由导出（init.lua 的 modules 列表负责合并；不修改 init.lua）
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.THING, C.pb.Thing.eChangeJobCS, M.changeJobReq,
      "转职 ChangeJobCS{uid,newJobId} -> ChangeJobSC{errCode,uid} + 属性 ThingBrushPropMsgSC + SkillsSC" },
    { C.cmd.THING, C.pb.Thing.eLearnSkillSC, M.learnSkillReq,
      "技能学习（入站同 sub 1038，客户端补丁后 LearnSkillCS 字段对齐）-> LearnSkillSC + SkillsSC + ActiveSkillSC" },
    { C.cmd.THING, C.pb.Thing.eUpgradeSkillSC, M.upgradeSkillReq,
      "技能升级（入站同 sub 1039）-> UpgradeSkillSC{skillId=旧id} + SkillsSC + ActiveSkillSC" },
    { C.cmd.THING, C.pb.Thing.eEquipSkillCSC, M.equipSkillReq,
      "技能装配/卸载 EquipSkillCS(1012 入站) -> EquipSkillSC{errCode,uid,slot,skillId,oldSkillId} + SkillsSC + ActiveSkillSC" },
}

-- v6 新增路由单独导出：旧 logic-growth.lua 断言 M.ROUTES 恰为 4 条且 1177/1179 未注册
-- （不能改旧测试），故不并入 M.ROUTES。Lead 集成时把下面两条并入 init.lua 路由
-- （或让 init.lua 的合并循环同时读取 mod.ROUTES_V6；详见 文档/v6/growth-elite.md）。
M.ROUTES_V6 = {
    { C.cmd.THING, C.pb.Thing.eActorSetGrowthPerkCS, M.setGrowthPerkReq,
      "训练所学习方向 ActorSetGrowthPerkCS{actorId,perkGroup} -> ActorSetGrowthPerkSC{gameErrCode,actorId} + ThingBrushPropMsgSC(prop 182)" },
    { C.cmd.THING, C.pb.Thing.eActorSetEliteTransCS, M.setEliteTransReq,
      "精英额外属性方向 ActorSetEliteTransCS{actorId,lock,str,vit,per}（无回包 SC）-> ThingBrushPropMsgSC(prop 44 + 精英派生属性)" },
}

-- 供登录补发（logic/login.lua 的 flushPendingGroups，Lead 集成项）判断某角色是否
-- 需要补 SkillsSC：不能只看 #actor.skills，因为技能全部装配后 skills 为空、slots 非空。
function M.needsSkillsFlush(actor)
    if type(actor) ~= "table" then return false end
    if type(actor.skills) == "table" and #actor.skills > 0 then return true end
    if type(actor.slots) == "table" then
        for _, v in pairs(actor.slots) do
            if (tonumber(v) or 0) > 0 then return true end
        end
    end
    if (tonumber(actor.skillId) or 0) > 0 or (tonumber(actor.adSkillId) or 0) > 0 then return true end
    return false
end

return M
