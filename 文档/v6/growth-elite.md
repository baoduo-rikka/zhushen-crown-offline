# 高阶成长：训练所学习方向（ActorSetGrowthPerkCS）+ 精英额外属性方向（ActorSetEliteTransCS）+ 精英职阶

> 负责范围：`服务端/logic/growth.lua`（扩展）、`测试/logic-v6-growth-elite.lua`、`文档/v6/growth-elite.md`。
> 未修改 `init.lua` / `login.lua` / `thing.lua` / `const.lua` / `part.lua` / `data/*` / 其他模块 / 客户端源码或补丁副本。
> 单测：`[logic-v6-growth-elite] pass=115 fail=0`；`logic-growth.lua` 原 560 项仍全 PASS；全量 `logic-run.ps1` 35 script ALL PASS（收尾时兄弟脚本同时在场）。

---

## 0. 先纠正两处「按名字猜会做错」的协议语义

| 任务书/旧笔记叫法 | 客户端真实语义（只读源码为准） |
|---|---|
| `ActorSetGrowthPerkCS(1177)`「成长天赋组/槽位/perk 列表」 | **训练所学校页的「学习方向/倾向 trend」单选**：`NurseryTrendWnd` 里 `perkGroup` 就是 `CastleConfig.train.levels[L].nursery.subPerkPool[].trend`；存档是单值 `ACTOR_PROP_PERK_TREND(182)`，**没有槽位、点数、可选 perk 列表、银币消耗**。 |
| `ActorSetEliteTransCS(1179)`「精英转职」 | **精英「额外属性方向」互换**（`EliteExtraPropSwapWnd`，界面 `ui/jingtongshuxing.csb`）：`lock∈{1,2}` + `str/vit/per∈{0,1}` 写入单值 `CREATURE_PROP_ELITE_TRANS(44)`，**没有回包 SC**。真正的精英职阶转职走既有 `ChangeJobCS` → 目标 jobid `9xxx`（`ChangeJobItem` 把 50 级前置职业条目改写为精英 id 后照常发 `ChangeJobCS`）。 |

因此本次实现为：
1. `1177` 训练所方向设置（真状态 + 属性帧 + `ActorSetGrowthPerkSC`）；
2. `1179` 精英方向设置（真状态 + prop 44 + 精英派生属性重算帧，无假回包）；
3. `ChangeJobCS` 扩展到 **真实 `jobs.lua` 的 73 个 v6 职业**（含 37 个精英 `9xxx` 与它们的前置 50 级职业），按真实 reqloot 校验/扣减银币与 type=5 资源、精英槽位 9 项。

---

## 1. 协议依据（客户端反汇编明文，只读核对）

### 1.1 `ActorSetGrowthPerkCS` 1177 → `ActorSetGrowthPerkSC` 1178

| 项 | 位置 | 内容 |
|---|---|---|
| 请求封装 | `app/net/GameController.dec:2351-2357` | `ActorSetGrowthPerkCS{actorId=1, perkGroup=2}`；`sendMessage(eThingMsg, eActorSetGrowthPerkCS, request)`；调用前发 `UI_WAITING` |
| 枚举/类 | `app/net/pb_lua/ThingMsg_pb.dec:5281-5282,5146-5147` | `eActorSetGrowthPerkCS=1177`、`eActorSetGrowthPerkSC=1178`，类均存在 |
| 回包字段 | `logic-pb-schema.json`（ThingMsg_pb.messages） | `ActorSetGrowthPerkSC{gameErrCode enum REQUIRED=1, actorId int32 OPTIONAL=2}` |
| 客户端消费 | `app/net/RunGameState.dec:139,884-891` | `gameErrCode ~= eErrOK` 则 `printMsg` 返回；成功派发 `EventID.UPDATE_ACTOR_GROWTH_PERK(ret.actorId)` |
| 谁监听 | `app/windows/castle/NurseryStudentCtrl.dec:227-246` | `updateTrendView(actorid)` 用 `actorPart:getActorByDbID(actorid)` 查人 → **actorId 必须是 `ACTOR_PROP_ACTORID`（DB id），不是 thing uid** |
| 界面发起 | `app/windows/castle/school/NurseryTrendWnd.dec:74-103,193-203` | `curTrend = actor:getProp(ACTOR_PROP_PERK_TREND)`；`onSure` 只在 `curTrend_ ~= 当前值` 时发 `ActorSetGrowthPerkCS(actorId, curTrend_)`；角色已在 `NURSERY_STUDENT_GROUP_ID` 时 `banEx=true` 禁改 |
| 选项来源 | `NurseryTrendWnd.dec:84-119`；`cfg/allconfigs.dec:2485-2530` | `CastleConfig:getBuildings().train.levels[trainLevel+1].nursery.subPerkPool`，每项 `{trend=, name=, perks=, manorPerks=, studentPerks=, godPerks=}` |
| 存档属性号 | `app/thing/ThingPropID.dec:201` | `ACTOR_PROP_PERK_TREND = 182 --角色特性学习方向，默认0` |
| DB 字段 | `DbEntity_pb.dec:1413-1414` | `ActorDBEntity.perkTrend = 38`（本模块同时写 `actor.perkTrend` 镜像） |
| 属性刷新 | `app/thing/thingfactory.dec:277-300` | `ThingBrushPropMsgSC{uid,propID,intValue,valueType=0}` → `thing:setProp(propId,newValue,true)` → `THING_PROPCHANGE_EVENT`；`propID=182` 生效 |

**关键时序**：`ActorSetGrowthPerkSC` 不带方向值；客户端在收到 SC(OK) 后才派发事件并**立刻**读 `actor:getProp(182)`，所以服务端必须 **先推 `ThingBrushPropMsgSC(uid,182,trend)`，再回 `ActorSetGrowthPerkSC(OK,actorId)`**（本模块已按此顺序，单测断言帧 1/帧 2）。

### 1.2 `ActorSetEliteTransCS` 1179（单向，无 SC）

| 项 | 位置 | 内容 |
|---|---|---|
| 请求封装 | `app/net/GameController.dec:2379-2387` | `ActorSetEliteTransCS{actorId=1, lock=2, str=3, vit=4, per=5}`；无等待遮罩、无响应处理 |
| 枚举/类 | `ThingMsg_pb.dec:4498-4499,5145,5280` | 只有 `eActorSetEliteTransCS=1179` 与请求类；**全表无 `ActorSetEliteTransSC`**（不编造回包） |
| 界面 | `app/windows/things/EliteExtraPropSwapWnd.dec:1-146` | `initData` 读 prop 44：`>0` 时 `isLocked_=(prop>=2000)`，从个位起 `values[3]=per, values[2]=vit, values[1]=str`；`==0` 时用 `JobConfig:get(occ).defaultEliteTrans`；`onSure` 仅 `actor:isElite()` 才发：`lock = isLocked_ and 2 or 1`，`str/vit/per` 为每组三选一（0/1） |
| 三组选项 | `EliteExtraPropSwapWnd.dec:18-30` | `{str,dex}`→请求字段 `str`；`{vit,agi}`→请求字段 `vit`；`{per,wil}`→请求字段 `per` |
| 入口资格 | `app/windows/creature/PropertyPanel.dec:29-36,102-152` | 仅 `creature:isElite()` 时 extraBtn 可点；`updateExtraPropView` 按 prop 44 着色（0/1 选中的一侧橙色） |
| 属性号 | `ThingPropID.dec:50` | `CREATURE_PROP_ELITE_TRANS = 44 --生物精通属性加成` |
| 消费刷新 | `CreatureDetailsWnd.dec:246-247`、`PropertyPanel` 通过 `THING_PROPCHANGE_EVENT` | `ThingBrushPropMsgSC(uid,44,pack)` 后详情窗 `updateExtraPropView` 重绘 |
| 效果系数 | `cfg/data/String2.dec` 内 `UI_ELITE_EXTRA_PROP_DETAIL` | 力量：物攻 +力量×0.25；体质：生命 +体质×0.75；感知：法攻/法防各 +感知×0.2；技巧/敏捷/意志为战斗内「溢出转化」（见 §5 限制）；另有「剩余负重每 10 转 1 物防」为通用战斗规则，未并入本模块 |

打包规则：`prop44 = lock*1000 + str*100 + vit*10 + per`，`lock=1` 未锁 / `2` 锁定，`str/vit/per ∈ {0,1}`。`0` 表示未设置（按职业 `defaultEliteTrans`）；`1000/2000` 数字部分即 `{0,0,0}`（客户端 `PropertyPanel` 对 1000/2000 特判为 `{0,0,0}`，与解包一致）。

### 1.3 精英职阶转职 = `ChangeJobCS` → 精英 jobid

| 项 | 位置 | 内容 |
|---|---|---|
| 条目改写 | `app/windows/city/ChangeJobItem.dec:205-243` | `getPreJobIdByEliteId(id)`；当角色当前职业的精英前置与条目一致时 `setID(精英id)`；`updateCost` 显示精英条目 `reqloot` |
| 按钮/门槛 | `ChangeJobWnd.dec:567-615`、`ChangeJobPromptWnd.dec:72-150` | `JobConfig:get(精英id)` 的 `reqstr/...` 检查属性；`reqloot` 消耗；确定后发 `ChangeJobCS(uid, 精英id)` |
| 成功窗 | `ChangeJobSucceedWnd.dec:100-113` | `isEliteJob(occu)` 改标题为「职业精通」 |
| 配置来源 | `cfg/data/jobs.dec`（zip 内 `jobs.lua`，110 行） | 精英 `jobid=9xxx`：`isElite=1`、`preJob=三阶职业`、`reqLvl=50`、`req*` 属性门槛、`reqloot=21111..21712`、`defaultEliteTrans`（如 9111=`{0,1,0}`） |
| 消耗来源 | `cfg/data/loot.dec`（zip 内 `loot.lua`） | 每行 `ltN_type/ltN_param1/ltN_param2`；`type=2` 银币（`lt_param1` 数额），`type=5` 资源（`lt_param2`=resourcesID，`lt_param1`=数量） |
| 资源含义 | `cfg/data/resources.dec` + `String1/2` | 900+ 系为材料/凭证（901 皇家圣徽、913 王国勋章、914 翡翠树之种、915 掠夺者之颅、916 佐亚之戒…；20 皮革、22 粗麻布、24 精钢、117 战马…） |

**v6 补入 73 个真实职业**（`growth.lua:190-262`，逐字段来自 `jobs.lua`；排除了无 `reqloot` 的占位行 `jobid=319`/怪物行；原有 10 职业条目保持不动）：
- 三阶 30 级：`120,230,400,410,420,510,610`
- 50 级前置：`111,112,121,122,123,129,211,221,222,223,231,232,311..314,321..324,411..414,421,422,511,521,611..614,712`
- 37 个精英（`isElite=1`）：`9111,9112,9121,9122,9123,9129,9211,9221,9222,9223,9231,9232,9311..9314,9321..9324,9411..9414,9421,9422,9511,9521,9611..9614,9712`

---

## 2. 存档结构（向后兼容旧档）

| 字段 | 含义 | 默认/旧档兼容 |
|---|---|---|
| `actor.props[ACTOR_PROP_PERK_TREND=182]` | 训练所学习方向 trend（int） | 缺失按 `actor.perkTrend`，再缺按 0 |
| `actor.perkTrend` | 同值镜像（对应 `ActorDBEntity.perkTrend` 字段） | 缺失由 props[182] 读 |
| `actor.props[CREATURE_PROP_ELITE_TRANS=44]` | 精英方向打包值 `lock*1000+str*100+vit*10+per` | `0/缺失` = 用职业 `eliteTrans`（= `defaultEliteTrans`） |
| `actor.eliteTrans` | 同值镜像（调试/存档冗余） | 缺失由 props[44] 读 |
| `actor.props[STR/DEX/AGI/VIT/PER/WIL]` | 六维（v4 已有） | 不变 |
| `actor.props[HP/HP_MAX/PATK/...]` | 精英方向加成写入派生属性 | 非精英/未设方向时与 v4 完全一致 |
| `actor.slots` | 长度随职业：非精英 1..6、精英 1..9 | 旧档 6 项数组在非精英下原样保留 |
| `store.resources[id]` | 高阶/精英转职 type=5 资源扣除 | 旧档无该 id 视为 0 |

JSON 往返仍受实现笔记 §7 的「数字键变字符串」影响；测试读取往返存档时对 `props`/`resources` 同时查数字键与字符串键（与旧测试一致）。

---

## 3. 行为规则（均由单测固化）

### 3.1 `growth.setGrowthPerkReq(ctx, req)`（1177）

代码：`growth.lua:1189`；配置助手 `growth.lua:1050-1245`（`M.allowedTrends` / `M.trendPerkPool` / `M.actorTrend`）。

- **actor 解析**：`actorId` 按 `props[ACTOR_PROP_ACTORID]` 查找（回退 uid）；非法/不存在 → `ActorSetGrowthPerkSC{gameErrCode=eErrNullObject, actorId=请求回显或0}`，不改状态。
- **合法方向**：`perkGroup` 必须为整数且 ∈ `M.allowedTrends(store)`：
  - 优先当前训练所建筑等级 `store.castle.buildings[8].level` 对应的 `train.levels[level+1].nursery.subPerkPool[].trend`（建筑 id 8 = `BuildingTypeEnum.BUILDING_TYPE_TRAINING`）；
  - 当前等级无 nursery 时回退「全部等级 subPerkPool 并集」；
  - 无 `CastleConfig`（纯单测/配置未加载）回退 `M.RULES.trendFallback = {0,1,2,3,4}`。
  - 非整数（如 1.5、字符串）或不在集合 → `eOperationWrong`，不推属性、不 dirty。
- **前置**：角色已在 `store.castle.nursery.students`（中线/全量匹配 actorId 或 uid）→ `eOperationWrong`（对应客户端 `banEx` 禁改）。
- **幂等**：`curTrend == perkGroup` → 只回 `OK`，不推属性、不 dirty；若旧档只有 `actor.perkTrend` 而 `props[182]` 缺失，补写并推一帧属性（顺带修正旧档）。
- **成功**：`props[182] = perkGroup; actor.perkTrend = perkGroup; store_dirty()`；帧序：
  1. `ThingBrushPropMsgSC{uid=actor.uid, propID=182, valueType=0, intValue=trend}`
  2. `ActorSetGrowthPerkSC{gameErrCode=eErrOK, actorId=DB actorId}`
- 不消耗银币/资源，无槽位/点数。
- 导出 `M.trendPerkPool(store, trend)` 返回该方向学习特性池（`perks/manorPerks/studentPerks/godPerks` 副本），供后续 castle 训练结算按方向筛选特性；本模块不改 castle.lua。

### 3.2 `growth.setEliteTransReq(ctx, req)`（1179）

代码：`growth.lua:1304-1338`（`applyEliteTrans` 在 `:1259-1302`）。

- **无 SC**：所有失败（actor 不存在、非精英职业、参数非 `lock∈{1,2}` / `str,vit,per∈{0,1}` 或非整数/缺失）**静默忽略**：不改状态、不 dirty、不推帧（协议没有可回的错误码，不编造回包）。
- **幂等**：打包值 `newPack == props[44]`（缺失按 0）→ 直接返回，不推帧不 dirty。
- **成功**：
  - `props[44] = newPack; actor.eliteTrans = newPack`；
  - 重算派生属性（相对旧方向→新方向）：
    - `PATK = STR*2 + (str字段==0 ? round(STR*0.25) : 0)`
    - `MATK = WIL*2 + (per字段==0 ? round(PER*0.2) : 0)`
    - `MDEF = floor(WIL/2) + (per字段==0 ? round(PER*0.2) : 0)`
    - `HP_MAX = 旧HP_MAX - 旧方向体质加成 + 新方向体质加成`，其中体质加成 `= (vit字段==0 ? round(VIT*0.75) : 0)`；`HP` 若超过新 `HP_MAX` 同步钳制
    - `PDEF=floor(VIT/2)`、`BATTLE_AGI=AGI`、`WGT_MAX=1000+STR*100`、`PHIT=100+DEX*2`、`MHIT=100+WIL*2`（与 v4/转职公式一致）
  - 只对**值实际变化**的属性推 `ThingBrushPropMsgSC`（升序固定顺序：44、HP_MAX、HP、PATK、PDEF、MATK、MDEF、BATTLE_AGI、WGT_MAX、PHIT、MHIT），`store_dirty()` 一次；无回包 SC。
- `M.decodeEliteTrans(packed)` 导出解包（`0/负→nil`；`1000→0,0,0`）。

### 3.3 `ChangeJobCS` 扩展（精英/高阶转职）

代码：`growth.lua:747-835`（`checkJobChange` 在 `:714-746`；`jobCost/spendJobResources` 在 `:679-712`）。

- 校验顺序不变：角色存在 → 目标职业在 `M.JOBS` 且非 starter → `preJob == 当前职业` → `LVL >= reqLvl` → 六维门槛 → 银币 `job.silver` → **新增** `job.resCost` 各项（`M.RULES.enforceJobResCost` 默认 true）；任一不足回 `ChangeJobSC{errCode}`，不改状态/不扣任何资源/不 dirty。
  - 银币不足 → `eErrNotEnoughSilver`；资源不足 → `eOperationWrong`（ErrCode 无「道具不足」枚举）。
- 成功扣费：先扣银币（`USER_PROP_SILVER` + `user.silver`），再按资源 id 升序扣 `store.resources[id]`（`{value=left, gen=0, lastYear=0, curYear=0}`）。
- 属性：六维基准平移（`old + newBase - oldBase` 四舍五入）、`HP_MAX` 按职业 `hp` 系数缩放并叠加「旧精英方向→新精英方向」HP 加成差、`HP` 只钳制不回满；派生属性按 §3.2 基座 + 新职业精英加成重算（非精英与 v4 完全一致）。
- 帧序：`ChangeJobSC{OK,uid}` → 变化属性 `ThingBrushPropMsgSC`（含 OCCUP 等）→ 若银币>0 银币 brush → 若扣了资源推 `eResourceRefreshSC(1043)/ResourcePartSC{res=[{id,value,gen,lastYear,curYear}...]}`（升序）→ `SkillsSC`。
- 精英槽位：`M.unlockSlotCount(job)=defSlot+3(+2 if elite)`；精英 `defSlot=4` → 9 槽；`M.maxSlotsForJob(job)` 非精英 6 / 精英 9；`SkillsSC.slots` 线数组长度随职业（精英 9 项）；`slot=2` 仍保留不开放；掩码 `50204/50402 slot=129` 含 bit8，精英可装到线槽 7（内部槽 8）。
- **成本口径**：v4 原有 10 职业维持原实现（只扣 `silver`，忽略 `reqloot` 中 type=5，保持旧测试/旧行为）；v6 新增的高阶/精英职业按完整 reqloot 扣 `silver`(type2) + `resCost`(type5)。

---

## 4. 集成清单（给 Lead）

### 4.1 `init.lua` 路由（必须）

- **现状**：`logic.growth` 已被 `init.lua:366` 的 modules 列表合并，但只读 `mod.ROUTES`；为不破坏旧 `logic-growth.lua`（它硬断言 `#growth.ROUTES == 4` 且 1177/1179 未注册），新路由放在 **`growth.ROUTES_V6`（2 条）**，`M.ROUTES` 保持 4 条。
- **需要 Lead 二选一**：
  1. 修改 `init.lua` 合并循环，除 `mod.ROUTES` 外也遍历 `mod.ROUTES_V6`（推荐，零改动旧 `M.ROUTES`）；或
  2. 更新 `测试/logic-growth.lua` 的 A 段断言（`#ROUTES==4` / 未注册）后，把两条路由手工并入 `growth.ROUTES`。
- 两条路由（均为 `C.cmd.THING`）：
  - `1177 eActorSetGrowthPerkCS → growth.setGrowthPerkReq`
  - `1179 eActorSetEliteTransCS → growth.setEliteTransReq`
- **`CLASS_OVERRIDE`：不需要**。实测 `Logic.requestClassName(3001,1177)=="ActorSetGrowthPerkCS"`、`(3001,1179)=="ActorSetEliteTransCS"`（枚举去掉 `e` 与类名一致）。
- **`CMD_MODULE`：不需要新增**（`C.cmd.THING = eThingMsg = 3001` 已在）。
- 回包帧：`eActorSetGrowthPerkSC(1178)`、`eBrushPropSC(1005)`、`eResourceRefreshSC(1043)`、`eChangeJobSC(1041)`、`eSkillsSC(1011)` 均为既有枚举，可直接经 `ctx.respond(C.cmd.THING, sub, msg)` 发出。

### 4.2 资源种子 / 客户端按钮可点（重要，影响真机可玩性）

- 精英/50 级转职的 `reqloot` 多为 type=5 资源（`915/901/913/914/916/...`、`20/22/24/117/...`），离线初始 `const.OFFLINE.startResources` 没有它们。客户端 `ChangeJobPromptWnd:updateBtnStatus` 用 `UIRewardHelper.checkCostEnough(self.costList_)` 检查 `ResourcePart`，资源为 0 时**确定按钮灰、请求根本不会发出**（服务端放宽校验也救不了 UI）。
- 本模块导出：
  - `growth.jobCostResourceIds()` → 所有 v6 新职业用到的资源 id 升序数组；
  - `growth.seedJobResources(store, amount)` → 只增不减地补到至少 amount，返回 `{ {id,value}, ... }` 变更列表。
- **建议 Lead**：在 `login.lua` 登录初始化 / `thing.lua` 建号（或 `init.lua` 首包前）调 `growth.seedJobResources(store, 999)`；首次登录整包的 `ResourcePartSC` 会在 `emitPartsInit` 里按 `store.resources` 发出，只要在它之前 seed 即可；已有角色补发时推 `eResourceRefreshSC`。不想开放可把 `store.resources` 维持原样，精英功能仅在测试/手动种资源时可用。
- 若只希望「精英可达」而不想全量发放，可自行筛选 `jobCostResourceIds()` 的 900+ 凭证与 0xx 材料。

> **Lead 集成状态（2026-12-17）**：`seedJobResources(store,999)` 已接入登录；另补训练所(8) Lv1 登录种子（仅补缺失），否则默认离线档 `allowedTrends` 会回退到 0..4 且训练所页面不可达。MuMu 真机 `ActorSetGrowthPerkCS(5,0)` 已返回 `ActorSetGrowthPerkSC(1178)`。

### 4.3 客户端补丁 / 界面入口

- **1177/1179 自身无需客户端补丁**：`GameController:ActorSetGrowthPerkCS`/`:ActorSetEliteTransCS` 已存在于原客户端；回包 1178 已有 handler。
- 入口可见性：
  - 1177 在训练所学校页 `NurseryTrendWnd`，客户端要求训练所建筑等级对应 `levels[trainLevel+1].nursery` 存在（默认 `castle.castle` 初始没有训练所，玩家需先建训练所；lv0 时 `NurseryTrendWnd:initData` 对 nil nursery 取字段会报错，这是客户端限制，服务端无法绕过；不要求本模块改 castle）。
  - 1179 在角色面板「额外属性」按钮，`PropertyPanel:initData` 只在 `creature:isElite()`（occup 的 `JobConfig.isElite==1`）时点亮；转职到 `9xxx` 后客户端 `JobConfig:get(9xxx).isElite=1` 即自动可用。无补丁需求。
- 既有 `文档/v4/growth-patch/` 的 `HeroWnd`/`ChangeJobWnd` 补丁（显示转职后角色页刷新）仍由 Lead 决定是否应用；v6 不新增/不修改补丁文件。

### 4.4 登录补发 / 旧档

- `CreateActorMsgSC` 的 `actorProps` 由 `thing.buildActorMsgSC` 以稠密数组发 `131..204`，包含 `182`/`44`；只要存档 props 有值，重登自动带出。旧档缺字段默认 0/用职业默认方向，无需迁移。
- 技能补发：`login.lua` 仍建议改为调用 `growth.needsSkillsFlush(actor)`（已有），它按 `pairs(actor.slots)` 识别精英槽 7..9，不会漏 `slots[8]`。
- 训练所结算接入（可选，Lead/castle 负责人）：在 `castle.lua` 结算学校产出时用 `growth.trendPerkPool(store, growth.actorTrend(actor))` 过滤/加权可学特性池；本模块不修改 castle.lua，离线当前仍按 v3 简化结算。

### 4.5 建议真机验收

1. 切号/新建角色，`store.castle.buildings[8].level` 调到有 nursery 的等级（或让玩家建训练所），在训练所学校页选一方向确定 → 日志 `[GROWTH] trend actor=.. 0->1`，`NurseryStudentCtrl` 右侧「学习方向」文案变化；重启后仍保留。
2. 用 GM/存档把角色置为 30 级对应职业→50 级前置（如 111，满足 req 属性）并 seed 资源 → 转职窗口该条目显示精英职业/消耗，确定后 `[GROWTH] eliteJob` 刷属性且 `OCCUP=9xxx`，角色页职业图标为精英样式、技能页解锁到 9 槽（内部槽 8 可装 50204）。
3. 角色面板点额外属性 → 切三组方向确定 → 面板/详情中橙色侧变化、物攻/法攻/法防/生命上限按方向变化；`EliteExtraPropSwapWnd` 重新打开回显 `lock` 与三组选择（`prop44` 打包正确）；重登保持。
4. 观察 `ThingBrushPropMsgSC` / `ResourcePartSC` 序列；如有异常把 `[GROWTH]` 日志与存档片段交回。

---

## 5. 已知限制 / 明确未做

| 项 | 说明 |
|---|---|
| 技巧/敏捷/意志方向 | 文案是「战斗内溢出暴击/偏斜/法抗转化」，离线战斗不建模溢出公式；本模块只保存方向并保留其不提供面板数值加成的语义；仅力量/体质/感知三组给 `PATK/HP_MAX/MATK/MDEF` 直接加成。 |
| 「剩余负重每 10 转 1 物防」 | 属通用精通规则，不是某方向开关；离线未并入派生公式。 |
| 生命加成口径 | 文案「生命值」按 `HP_MAX` 加上 `round(VIT*0.75)` 处理（HP 只钳制不回满）；若实机期望同时加当前 HP，可在 `applyEliteTrans` 调整。 |
| 训练所特性实际掉落 | `subPerkPool` 的方向→特性池只在客户端筛选展示/本模块提供 `trendPerkPool`；离线 castle 学校结算尚未按方向发特性，需 Lead 在 castle 侧接入。 |
| 训练所等级校验 | 服务端按当前训练所等级 nursery 的 `subPerkPool` 取合法 trend；若真机 `CastleConfig` 结构与解包不同（如 `getBuildings()` 返回空），会退回全等级并集/0..4 兜底（不会因缺配置抛错）。 |
| v4 原 10 职业的 type=5 消耗 | 仍只扣银币（为兼容 `logic-growth.lua` 的 560 项既有断言与旧行为）；新职业按完整 reqloot。 |
| 精英互相切换/降级 | `preJob == 当前职业` 的既有严格规则未放宽：精英 `9xxx` 不能再转其它职业或换另一个精英（客户端同样只把当前条目的精英改写为当前职业；如需降级/互转需另行定义）。 |
| 占位/怪物职业 | `jobs.lua` 中 `jobid=319`（`reqloot=0`、`preJob=0`）和 `<99` 的怪物/NPC 行未收录，目标返回 `eOperationWrong`。 |
| 客户端回包错误码 | 1179 无响应 SC，非法请求只能静默丢弃（已在文档与测试注明）；1177 失败回 `eErrNullObject`/`eOperationWrong`。 |
| 真机/打包/git | 本代理未操作模拟器、未打包、未 git commit；真机 UI 验收需 Lead。 |

---

## 6. 测试

命令：
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1" -Filter v6-growth-elite
powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1" -Filter growth
powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1"
```

实测：
- `logic-v6-growth-elite.lua`：**pass=115 fail=0**（A 协议/路由/编码 15+；B 方向配置/成功/幂等/未解锁/学生禁改/旧档/往返；C 精英转职成功/资源扣减帧/存档/各类拒绝/资源不足/银币不足；D 默认方向加成/切换打包/派生重算/幂等/非法静默/非精英忽略/往返；E 精英槽 8 与 9 项 SkillsSC、非精英仍 6 项；F 真实 `Logic.handleFrameRaw` 入站 1177/1179 编码→解析→handler→回包解码）。
- `logic-growth.lua`：**pass=560 fail=0**（未改旧测试）。
- 全量 `logic-run.ps1`：**ALL PASS: 35 script(s)**（含期间兄弟代理新增的脚本；收尾后如兄弟继续改动以各自结果为准）。

### 6.1 改动文件清单

- `服务端/logic/growth.lua`：文件头 v6 说明；`M.RULES` 增 `eliteMaxSlots/enforceJobResCost/trendFallback`；`M.JOBS` 追加 73 个真实职业（含 `eliteTrans/resCost`）；`isEliteJob/maxSlotsForJob/eliteBonusFrom/eliteBonus/decodeEliteTrans`；槽位上限动态（非精英 6 / 精英 9）与 `SkillsSC` 9 槽；`changeJobReq` 资源费用+精英派生/HP；新增 `setGrowthPerkReq`、`setEliteTransReq`、`allowedTrends/trendPerkPool/actorTrend`、`jobCostResourceIds/seedJobResources`、`M.ROUTES_V6`。
- `测试/logic-v6-growth-elite.lua`（新增）。
- `文档/v6/growth-elite.md`（本文件）。
