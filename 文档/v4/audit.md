# v4 只读审计：Package 崩溃根因、客户端玩法入口与协议差集

> 审计角色：audit-dev（只读，不实现业务代码）。  
> 代码快照：2026-12-16 02:19–02:29（Asia/Shanghai），以当时磁盘上的 `服务端/logic/*.lua` 为准；Lead、family-dev、shop-dev 正在并行修改，**数字和行号是快照值，施工前以文件现状复核**。  
> 客户端源码根 `C = E:\手游解包\诸神\诸神皇冠_反汇编\decrypted\assets\src\app`；服务端根 `S = E:\手游解包\诸神\离线改造\服务端\logic`。下文 `C/...:行`、`S/...:行` 均指这两个根。  
> 产物仅本报告；提取脚本和中间数据放在 `离线改造/临时/audit/`（`extract.py`、`enums.json`、`sends.json`、`v4_fields.txt`），未改参考树、未改业务代码、未操作模拟器。

## 0. 先给结论

1. **崩溃是“没初始化 PackagePart 就派发 PackageAddItemSC”**，不是 ActorPartSC 的 `equipments=nil`。旧登录/补发链跳过 `PackageSC`，却发送了 `PackageAddItemSC`；`PackagePart` 的包内处理函数在 `package.luac:60` 解引用尚未建立的 `equipments_` 抛错。最小修复是**每个进入游戏会话在首个 PackageAddItemSC 前必发一帧 PackageSC**；Lead 已写入的补发顺序（先 CreateGoodsSC 建物品实体，再统一 PackageSC，不再提前单发 PackageAddItemSC）方向正确，本轮只读，未替 Lead 做真机验收。
2. **训练所三页已经实现，不再是“空壳撤遮罩”**。学校/历练/传授均已有 `castle.lua` 状态、回包、时间结算；但仍是离线自定规则 + 缺少若干硬校验，不能视作原版完整复刻。真正未施工的大块是：装备穿脱、装备强化/改造/附魔、转职/技能升级、婚配、成就/称号、家族场景与契约、邮件、商城打开协议、好友/邮件社交等。
3. **登录静态路由 46 条声明、45 个唯一 `(cmd,sub)`**（提取器把重复声明也计入）。以 `GameController` 的直接 `sendMessage(GlobalMsgDef_pb.e..., XMsg_pb.e...CS/CSC)` 为口径，能证实 **145 个唯一未注册的有效 CS**（另有 1 个 `3005/0 eSubmitTaskCS` 是客户端死函数：引用了不存在的 PB 消息，不能按有效请求统计）。完整差集见 §3；优先级见 §4。
4. 当前最划算的顺序：**邮件真实收发 > 普通装备穿脱 > 锻造/强化基础闭环 > 转职与技能 > 婚配分阶段 > 成就/称号 > 商城协议完善与真实发货 > 改造洗练/附魔 > 家族 > 世界活动玩法**。每项的字段与现状见 §3、§4。

---

## 1. 【最高优先】PackagePart `equipments_` nil 崩溃

### 1.1 现象与直接触发

- 真机 logcat 原文：`OFFLINE| listener(dataarrive) 抛错: [string "app/thing/part/package.luac"]:60: attempt to index field 'equipments_' (a nil value)`；随后心跳正常。心跳正常只说明 LocalSocket 没死，不说明背包初始化成功。
- 崩溃发生于**服务端下发的 `PackageAddItemSC` 被客户端分发到 PackagePart 处理函数时**，错误位置在 `C/thing/part/package.luac:60` 所代表的运行时包内函数（源码树对应的明文是 `C/thing/part/package.dec`）。`equipments_` 是 PackagePart 初始化时创建的装备容器；该字段为 nil 表示 `init` 没跑，而不是某个装备字段为空。
- 客户端注册/消费证据：
  - `C/net/RunGameState.dec` 的 thingMsg/背包消息表接收 `ePackageSC`、`ePackageAddItemSC`、`ePackageRemoveItemSC`；这类业务帧只在 **RunGameState** 注册，登录响应期间的 `LoginGameState` 不消费。
  - `C/net/thingfactory.dec` 对 `ePackageSC` 的处理调用 `PackagePart:init` 并吃 `ret.items`；这一帧才是 `equipments_/items_` 等容器的建表点，单有 `CreateGoodsSC` 或后续 AddItem 都不行。
  - 协议字段（`离线改造/测试/logic-pb-schema.json` → ThingMsg_pb；`C/net/pb_lua/ThingMsg_pb.dec`）：`PackageSC{items: repeated int32, illusionList: repeated IllusionData}`；`PackageAddItemSC{items: repeated ?}`；`PackageRemoveItemSC{items}`；`CreateGoodsSC{uid, goodsId, num, params[], heirLoom, uuid, affixes[], illusionId, godId, ornamentSkill[], endTimes}`。

### 1.2 根因归属：排除两个误判

| 候选 | 是否根因 | 证据 |
|---|---|---|
| `CreateActorMsgSC` / AddActorSC 内缺 `equipments` 字段 | 否 | PackagePart 是 **user 组件** `GameApp.user_:getCom(ComponentID.PACKET)`，不是 Actor 的成员；角色创建字段走 `creatureProps/actorProps`，不会初始化用户背包。 |
| `ActorPartSC op=ADD` 的 actor 里 `equipments=nil` | 否 | `S/thing.lua:405-430 buildActorMsgSC` 根本不构造装备；ActorPartSC 仅负责附魔式组件/追加入口，`ActorPartSC{uids}` 不会给用户建立 `equipments_`。 |
| 登录批次缺 `PackageSC`，而旧补发先发了 `PackageAddItemSC` | **是** | 登录期间只被 LoginGameState 消费的帧会被丢；旧版本把 `PackageAddItemSC` 与 `CreateGoodsSC` 放同一批补发，跳过专门的 `PackageSC`。`PackagePart:init` 从未被调用。 |
| “缺某类装备消息”（装备/饰品/时装子消息） | 否，至少不是首崩原因 | 空包也必须初始化。即使没有装备，首帧 `PackageSC{items=[]}` 仍是必须；有装备时全量 uid 一样装进这一帧。 |

归因链：**登录/进游戏阶段路由错位 + 旧补发链缺少 PackageSC → PackagePart:init 未执行 → AddItem 对 equipments_ 解引用 nil**。不是 item 数据错误；因此补装备字段、调整 ActorPartSC 或往 PackageAddItemSC 里塞伪造字段都解不了根因。

### 1.3 最小正确修复（只读核对 Lead 现有改动）

改动点只在 `S/login.lua`，无需改 protobuf、无需改客户端、无需伪造 `equipments`：

- 代码现状（快照）：`S/login.lua:326-364` 从 `store.things` 过滤 `kind=="goods"` 且 uid 非零，按 uid 排序；仅从 `battle.buildGoodsFrames` 结果中挑出 `CreateGoodsSC` 作实体创建帧，**显式过滤掉提前的 `ePackageAddItemSC`**；随后不论有没有道具都追加一帧 `ePackageSC`，`items` 为全部 goods uid；日志 `[ACTORDBG] 进游戏后补发背包 PackageSC，道具 N 件`。  
- 逻辑判定：该修法是**充分且最小**的。关键不变量：① `CreateGoodsSC` 在 `PackageSC` 之前，物品实体存在；② `PackageSC` 是权威全量容器清单，只发一次；③ 任意 `PackageAddItemSC`（买货、战斗掉落、任务奖励）严格晚于本会话的 `PackageSC`；④ 空背包仍发 `PackageSC`；⑤ 首登/新角色自动进游戏也走同一补发，不只旧存档。
- 仍需复核的一点：`S/login.lua:326-385` 的补发由心跳 `flushPendingGroups` 驱动；确认所有“发进游戏批次”的分支（`actorUid==0` 自动建号、已有角色、`createRoleReq` 成功）都设置 `p.goodsPending=true` 或显式初始化 Package，且心跳补发早于任何其他模块可能发出的 AddItem。当前 `flushPendingGroups` 在一轮里先组 goods 帧，后组佣兵/任务，顺序合理；若新增婚配/商店，勿把 AddItem 插到本段之前。

推荐的新会话帧序（关键前缀）：

```text
LoginGameState 阶段：CreateUserSC → GetDescentSC(若需) → [其他点击前初始 Part] → LoginGameRet(errCode=1, actorUid=0)
RunGameState 阶段（心跳 flush，同批保持顺序）：
  CreateActorSC*（全部角色；家族成员随后各自 Descent Part）
  ActorPartSC(op=ADD, uids=全部角色)
  SkillsSC*（有技能者）
  CreateActorGroupSC*（组 0/4/自定义/训练所 1/2/3；errCode=eErrOK=1）
  CastlePartSC → PrestigePartSC
  CreateGoodsSC*（每个库存物品实体）
  PackageSC(items=全部 goods uid, 含空表)  ← 必须到这里 PackagePart 才可用
  MercenaryPartSC → 其他新 Part（婚配/工作技能/成就等）
  此后才允许：PackageAddItemSC / PackageRemoveItemSC / EquipmentSC / Update*SC
  最后任务 SyncTaskDetailSC/同步帧；世界时间推进在 LoginGameRet 前已补结算
```

已有测试只覆盖 Lua 逻辑时，要补一个**帧序回归**：首帧 goods 非空、空背包、二次登录、新角色四条路径都断言“存在且唯一 PackageSC，且其索引 < 所有 PackageAddItemSC 索引”。真机以 §5 的 logcat 为最终证据。

### 1.4 修复后直接恢复/影响的界面

PackagePart 可用后，以下路径不再首帧炸包：`C/windows/main/MainWnd.dec` 内主界面选择角色与穿装的 `EditEquipWnd.dec`/`QuickChangeEquipWnd.dec`/`TeamActorPackageView.dec`；包包/道具格子；装备对比 `EquipCompareView`；强化/改造/拆解/升品界面读取 `getAllEquips/getEquipByID/getEquipNumByID`；道具打造/附魔列表；婚配定情信物与角色物品筛选。注意：**Package 崩溃修好只使“能读包”**；穿脱仍缺 `EquipmentCS`，强化等仍缺 `WorkSkillMsg` 路由，见 §3，不要把后续“点了没反应”误判为包又坏了。

---

## 2. 客户端主要玩法入口全景

标记：✅=有真实服务端逻辑/可产生状态变化（不等于我本轮真机验收）；◐=部分实现、只读/简化/占位；❌=未注册或仅空壳；协议号均来自 `C/net/pb_lua/*Msg_pb.dec` 的 `enums.json` 提取与 `C/net/GameController.dec`。

| 窗口/玩法 | 客户端请求入口（cmd/sub；发送点） | 快照时服务端状态 | 缺口/客户端还需要什么、顺序与证据 |
|---|---|---|---|
| 登录、建角、心跳 | 2000/GetServerListReq；3000/eLoginGameReq、eRoleNameReq、eDescentReq、eCreateRoleReq、eHeartBeat | ✅ `login.lua`；`S/init.lua:236-248` | Package 初始化见 §1；Descent 部件帧领在 LoginGameRet 前；`S/login.lua:453-580`。 |
| 酒馆招募/解雇/生育相关旧接口 | 3004 eRecruitOpenCS/eRecruitSelectCS/eMakeChildCS/eLaidOffActorCS (`S/recruit.lua:478-481`) | ✅ 路由存在；`recruit.lua` 484 行，机制文档 `文档/v3/recruit.md` | 招募、选角、解雇已有专门实现；`eMakeChildCS` 是原版婚配生子接口，离线只能当简化生育逻辑，不能等同完整婚配。本轮不重审内部数值。 |
| 婚姻/媒婆/相亲/婚礼/后代 | 3008：GetMatchMakerInfoCS(1020)、MatchmakerRecommendCS(1001)、BatchRecommend(2021)、BatchUnlock(2023)、UnlockMateInfoCS(1003)、SendLoveLetterCS(1005)、ChooseWeddingGiftCS(1011)、SubmitDatingActorCS(1008)、TeachSelectMateCS(1013)；另 BanquetEscapeMarriageCS(2007)、UpdateHoldMateCS(2009)、BuyHoldNumCS(2013)、RemoveHoldMateCS(2015)、SendLoveLetterToHoldMateCS(2017) 全缺 | ❌ 无 MarryMsg 路由；无媒婆 Part、推荐/情书/回信/婚礼/定情状态 | 典型链路：`MarryWnd.dec:197`→GetMatchMakerInfoCS；`MarryMatchWnd.dec:774`/`MarryPrestigeWnd.dec:165`→RecommendCS；`MarryMatchWnd.dec:714,736`→UnlockMateInfoCS；`MarryBatchMatchWnd.dec:225`→BatchUnlockCS、`:250/266/288`→SendLoveLetterCS；`WeddingWnd.dec:206`→ChooseWeddingGiftCS；`MarryActWnd.dec:246`→SubmitDatingActorCS；`HeroMaryyWnd.dec:132`→TeachSelectMateCS。服务端需处理并回同名 SC/ReplyLoveLetterSC/GotChildSC，且更新 Actor 的 marryStatus、配偶/子女、推送可看见的状态；只有开局一条“媒婆”回包不能真玩。 |
| 家族/氏族（Clan 3010） | 3010 全族：CreateClanCS(1000)、GetBasicInfoCS(0)、RandomLastNameCS(1006)、RenameChildCS(1205)、RetainActorCS(1207)、JoinTeamCS(1209)、ChangeToHeirloomCS(1301)、TransformHeirloomCS(1303)、RankIncHeirloomCS(1305)、ChangeHeirloomNameCS(1401)、ChangeClanNameCS(1403)、CleanHeirloomCS(1501) 等 19 个 | ❌ `ClanMsg` 无任何路由，无 clanPart/clan 状态 | 客户端窗口 `C/windows/family/*`、`CreateFamliyWnd.dec`、`FamilyTreeWnd.dec`、`HeirloomCreateWnd.dec`；`GameController` 发送点 1285–1435。需要族谱/成员/族长/继承权/传家宝模型；工作量大。现有离线“家族成员”只是 `thing.lua:460-547 ensureFamily` 注入角色，不等于此系统。 |
| 城市普通商店/杂货购买 | 3007/1000 eShopBugCSC → ShopBuySC，`GameController.dec:816-825` | ◐ `S/trade.lua:1-142 shopBuyReq` | 仅按 `req.itemId` 查 `ShopConfig` 扣水晶/银币，不校验商店、库存、数量上下限，不扣材料；回 `ShopBuySC` 只声称 `goods=[GOODS]`，不写 `store.things`、不发 CreateGoodsSC/AddItem。**不产生真实发货**（现有注释“购买→刷新”不能证明入库，审计按代码判定）。商店改造是 shop-dev 范围，字段应以 `ShopBuyCS{shopId,itemId,num,uid}`、`ShopBuySC{itemId,goods[],uid}`、商品与背包耦合为准。 |
| 每日/活动/遗物商店 | 3007/1001 eShopOpenCS → ShopOpenSC；各列表 ShopListSC、刷新 ShopRefresh | ❌ 无路由/无 SC | `C/windows/activity/ActivityWnd.dec:398,433,711,714,786` 发 ShopOpenCS；`ShopOpenCS` handler 只在 RunGameState；`ShopOpenSC{errCode,shopId,type,items[]ShopItem,day}`、`ShopListSC{shopId,type,items[]}`。一般商店打开按钮不在 `GameController` 的统一函数里时，仍可能由窗口封装发送，施工前需按具体窗口复核全部 CS；至少上述活动发点实证缺失。 |
| 头衔商店/穿戴 | 3007/1005 eBuyTitleCSC；3001/1160 eSetTitleCS；推 SYNTITLESC | ❌ 无路由、无 TitlePart 逻辑 | `TitleChoiceWnd.dec:36`→`TitleBuySureWnd.dec:124` 发 `BuyTitleCS{actorUid,title}`；回 `BuyTitleSC{errCode,actorUid,title}` 后应持久改 Actor title/titleId、扣费，再刷属性/名字板。`SetTitleCS{titleId}` 负责已拥有称号装备。 |
| 转职/技能 | 3001/1040 eChangeJobCS；3001/1130 eLearnSkillCS?实际 `LearnSkillCS`；`UpgradeSkillCS`；已有 `EquipSkillCS` 也缺；另成长天赋 ActorSetGrowthPerkCS(1177)/精英传代 ActorSetEliteTransCS(1179) | ❌ 均未注册 | `GameController.dec:372-392`：`ChangeJobCS{uid,newJobId}`→回 `ChangeJobSC{errCode,uid}` 并更职业/外观/职业属性；`ChangeJobPromptWnd.dec:143,147` 触发。`EditSkillWnd.dec:688,692` 发 Upgrade/Learn；`EquipSkillCS{uid,slot(0基),skillId}`→`EquipSkillSC{errCode,uid,slot,skillId,oldSkillId}`。需 SkillsSC/ActiveSkillSC/ThingBrushPropMsgSC 配合。 |
| 理发/外观部件 | 7001/1001 eBarberUnlockDescentCSC、7001/1002 eBarberSetDescentCSC；BarberPartSC(7001/1000) 初始化推送 | ❌ 未注册/未推 Part | `GameController.dec:1557-1571`；`BarberWnd.dec:382`→SetBarberDescentCS；`BarberSelectActorWnd.dec` 选人。请求 `SetBarberDescentCS{actorDBId,desent[]}`、`UnlockBarberDescentCS{desent}`；回同名 SC 并推更新 Descent/Actor，配合扣费。 |
| 城堡/建筑升级 | 3009/1000 eCastleOpenCS、3009/1002 eCastleSetNameCSC、3009/1004 eCastleLevelUpCS、3009/1003 eCastleLeaveCS | ◐/✅ `S/castle.lua`；`S/init.lua:302-308` | 已真实扣资源、即时升一级，回 `eCastleRefreshSC(1001)`+银币 BrushProp+ResourcePartSC；但功能门槛几乎未在服务端验证，仅等级数字（见 §4A）。 |
| 训练所：学校 | 3009/1005 OpenNurseryCSC、1006 SetTeacherCSC、1007 SetRunCSC、1012 SetStudentsCSC | ✅（离线简化）`S/castle.lua:449-456,910-958,1113-1173` | 收名单/开学/时间结算，回 OpenNurserySC/UpdateNurserySC（同号或通知）；当前无收费校验、无真实年龄/职业门槛、无“要点培养”独立效果；详见 §4A。 |
| 训练所：历练 | 3009/10013 OpenPracticeCSC、1008 SetCSC、1009 ReturnCSC、1010 TakeCSC、1011 SetOutCSC | ✅（离线简化）`S/castle.lua:463-480,772-906,1120-1277` | 状态 INIT0→SETOUT1→RETURN2→HOME3→领取清槽。发 UpdatePracticeSC/OpenPracticeSC；时间由 `world.advanceTime` 调 `castle.onTimeAdvanced`。缺成本实际扣除、合法性/占用/受伤等校验；离线自定产出。 |
| 训练所：传授 | 3009/1015 OpenLearnSkillCSC、1014 SetLearnSkillCSC；后续推送 LearnSkillSC(3001/1038)+SkillsSC(3001/1011) | ✅（离线简化）`S/castle.lua:483-496,727-745,962-993,1127-1130,1286-1313` | 有槽与到期技能升级；缺教学技能资格、收费、技能配置真值校验、槽位互斥，且回收/取消逻辑较粗。 |
| 城堡其他子功能 | 3009/1042 CastleTakeEquipmentCollectLootCS；3009/1062 CastleAlchemyCS；3009/1064 TrialBattleCS | ❌ | 客户端 `GameController.dec:1909-1926,2465`；战利品图鉴领取、炼金、试炼均缺。图书馆 `library` 仅零值占位。 |
| 编队/角色页队伍 | 3001/1020 CreateActorGroupCSC、1021 DeleteActorGroupCSC；删/改亦同 1020 | ✅ `S/thing.lua:315-403`、`login.lua:234-288` | 已持久化 `store.actorGroups`、回令 `errCode=1`。注意 `GameController:UpdateActorGroupCS` 与编辑队伍都用 CreateActorGroupCS，不能当成另一条协议。 |
| 佣兵团改名/换旗/解锁 | 7000/1000 eSetMercenaryCSC、7000/1001 eUnLockMercenaryCSC；Part 7000/1000 MercenaryPartSC | ◐/✅ `S/mercenary.lua`；`init.lua:295-298` | 改名/旗标写用户属性并回 SetMercenarySC、三帧 BrushProp；解锁为简化回复，无真实付费验证。 |
| 排行榜 | 4000/1005 eReqGetRankList → 1006 GetRankListSC；ServerTime 4000/3001 | ◐ `S/social.lua:117-148` | 有协议及自己构造的一条名次，`totalNum=1`；不是真实多用户榜，跨服等版本交互无。可接受作离线占位，无需优先。 |
| 邮件/告示 | 4000/1001 eMailList、1002 ReadMail、1003 TakeMail、1008 DeleteMail、1012 MsgBoxReadCS、S→C NewMailSC/UnReadMailSC/MsgBoxPartSC/MsgBoxSC | ❌/◐ | `S/social.lua:159-168` 只回空 `MailListSC{newMail=0,page}`；无持久邮件/领取/删除/已读，收件箱一开是空。`GameController.dec:1189-1215`；`MailWnd.dec:146,602,609`。见 §4 第一优先。 |
| 背包/装备穿脱/道具打造 | PackageSC(3001/1027)、CreateGoodsSC(1019)、PackageAddItemSC(1028)、Remove(1029)；EquipmentCS(3001/1017)→EquipmentSC(1016)；制作/配方 WorkSkillMsg 3011 | ◐ 仅包初始化；穿脱/制作未注册 | 初始化修复后空包可读；穿脱 `EditEquipWnd.dec:799,812`、`HeroFashionWnd.dec:562,568,592`→EquipmentCS；装备强化列表依赖穿在角色上的装备，故穿脱先于强化。道具打造另属 3011 WorkSkill 的配方/制造段，当前无。 |
| 装备强化/改造/洗练升品/附魔 | 3011 eWorkSkillMsg 共 21 个 CS（具体列表 §3） | ❌ `init.lua` 模块列表仅 recruit/task；无 workskill/equipment 模块 | `EquipFortifyWnd.dec:404`→WorkSkillFortifyCS；`EquipReformPunchWnd.dec:118,158,251,279`→Fortify/Reform/ReformWash/Com；`EquipFormulaWnd.dec:132,145`→Formula/Unlock；`EquipDischantSureWnd.dec:81,84`→Dischant；附魔见 `GameController.dec:1752-1810`。回包不仅文本，还要同步背包装备属性与资源，否则气泡成功但数值不变。 |
| 大地图点击/移动/休息/时间 | 3003 eMapClickPointCS、eMoveCSC；3001/1065 eRestCSC | ✅ `S/world.lua`、`init.lua:258-264`；时间结算 `world.advanceTime/catchUp` | 点击移动/休息推进月并推 user 属性和资源；跨年 economy；离线资源种子。仍缺 LeaveCiytCS 3003/1003、扫荡/神塔等（§3）。 |
| 任务/主线/悬赏/通行证 | TaskMsg 3005：Accept/Abort/ListAvailable/GetMedal/SetUseMedal/Refresh；S→C SubmitTaskSC/SyncTaskDetailSC；另 3012 Commission、3013 GamePass 全缺 | ✅/◐ Task 已有 `S/task.lua`+`init.lua:254,341,1059`；Commission/GamePass ❌ | Task 按 `文档/v3/task-mainline.md` 两槽位、自动推进、领奖依赖 TaskRewardWnd 与 loot；无 `SubmitTaskCS` 协议，客户端同名函数是死代码。悬赏委托 3012/1000、1003 与通行证 3013 未注册。 |
| 战斗/扫荡/竞技/神塔/活动 BOSS | 3002 BattlePrepareCS、BattleSkipCS 已注册；1001 ActionCS、1002 TurnEndCS、1012 RetreatCS、1022 ForceWinCS 未注册；3003 SweepCS/GODTOWER/ SoloArena/ActivityBoss 等未注册 | ◐ `S/battle.lua` 有准备、跳过/自动结算/掉落 | 当前路线是快速跳过战斗；不能由“缺 ActionCS”直接断言普通战斗必卡死（可能被本地自动流程绕过），但手动操作、撤退、强制胜利、扫荡/竞技等未接。掉落入 things 后依赖 Package 刷新。 |
| 成就/称号图鉴 | 7002/1000 AchievementPartSC（S→C），1001 TakeCSC、1002 StartCSC、1003 UpdateSC；3001/1160 SetTitleCS | ❌ 无路由/无 Part 初始化 | `AchievementWnd.dec:330,341` 发领奖/开始；`GameController.dec:1575-1587`。需 Part 在进游戏后先初始化，再处理 Start/Take 并推 UpdateSC；纯回成功而不更新 `achievement.goals/targets` 会空窗或崩。 |
| 养成杂项：喂食/收获/换名/退休/天赋/可选箱/威望/镜像 | 3001 多条 + Thing 属性；Map 时装神像/神塔，GodBlood 等 | ❌/◐ | 喂食 Harvest/SubmitFood/PrestoredFood 部分旧数据，`ChangeCaption`、`ActorChangeName`、`ActorApplyForRetire`、`ActorSetGrowthPerk`、`ExchangeExpBattleTimes`、`ChoiceOptionalBox`、PrestigeDonate/Redeem 均未实现。地图 `world` 的点击/移动可用不代表这些活动可玩。 |

---

## 3. 与现有 ROUTES 的差集

### 3.1 口径

- 对 `S/init.lua:234-335` 与 `S/recruit.lua:478-481`、`S/task.lua:1058-1064` 提取路由，与 `C/net/GameController.dec` 中 `sendMessage(GlobalMsgDef_pb.eXMsg, XMsg_pb.e...CS/CSC, request)` 的枚举名归一化（去 `e`、统一大小写）、sub 值取 `enums.json` 和 `测试/logic-pb-schema.json` 做差。口径修正：只筛以 `CS` 结尾会漏掉 `BuyTitleCSC`、`WorkSkillDischantCSC`、`WorkSkillComCSC` 三个合法请求，本报告已手工补入；也不能对全树 `sendMessage` 宽匹配，否则会把 RunGameState/窗口转发的 SC 算入。`sends.json` 有 284 条记录（含非同口径/重复），最终 **145 个唯一有效、未匹配**。服务端仅 `task.lua` 和 `recruit.lua` 的 `M.ROUTES` 被动态合入；其他新文件若未加入 `S/init.lua:341 modules` 即使存在路由也不生效。
- 已注册的 45 个唯一键（分组）：Login 2000 登录/服务器列表；Game 3000 登录、随机名、血统、建角、心跳；Thing 3001 rest、create/delete group、任务无关；Map 3003 MoveCSC/MapClick；Battle 3002 Prepare/Skip；Trade 3007 ShopBugCSC；Social 4000 榜单/MailList/ServerTime；Mercenary 7000 Set/UnLock；Castle 3009 Open/SetName/LevelUp/Leave + 学校4 + 历练5 + 传授2；Recruit 3004 四接口；Task 3005 六接口。**枚举存在不等于路由实现，以下未列在已注册集合里的都未接。**
- 边界：① 仅能证实“枚举值 + GameController 直接发送函数”的 CS；窗口内自行 `sendMessage` 的请求可能漏检，故是保守下界。② 同一枚举名存在于多个 module（如 CastleMsg 中的重名）不可仅按名字跨模块匹配；本表已按 cnum+sub+名字。③ `3005/0 eSubmitTaskCS` 的发送函数引用了不存在的 `SubmitTaskCS`，剔除。④ 部分客户端不发服务端仍应主动推的 SC（AchievementPartSC、BarberPartSC、WorkSkillPartSC、MailListSC 等）不在 CS 差集里，但同样是施工必需。

### 3.2 未注册请求全表（cmd/sub 枚举）

| cmd | 模块/主题 | 未注册 CS（sub + 枚举名） |
|---:|---|---|
| 3001 | Thing 角色/装备/成长 | `0` LearnSkillCS、UpgradeSkillCS；`1017` EquipmentCS；`1040` ChangeJobCS；`1046` StoryFinishCS；`1051` SubmitFoodCS；`1054` HarvestFinishedCS；`1055` PrestoredFoodCS；`1076` ShowDialigFinishCS；`1077` ChangeCaptionCS；`1100` TeachLogCS；`1140` DrugActorCS；`1150` SynBossBattleBlackListCS；`1152` OpenBossBattleBlackListCS；`1160` SetTitleCS；`1170` SynAgeCS；`1171` ActorChangeNameCS；`1173` ActorApplyForRetireCS；`1175` RetireAllActorsOutOfTeamCS；`1177` ActorSetGrowthPerkCS；`1179` ActorSetEliteTransCS；`1181` IllusionCS；`1185` ExchangeExpBattleTimesCS；`1191` ChoiceOptionalBoxCS；`1211` PrestigeDonateCS；`1213` PrestigeRedeemCS；`1215` PrestigeRedeemMateCS；`1217` PrestigeMateChioceCS；`1219` PrestigeRewardCS |
| 3002 | Battle 手动战斗 | `1001` BattleActionCS、`1002` BattleTurnEndCS、`1012` BattleRetreatCS、`1022` BattleForceWinCS |
| 3003 | Map 世界玩法 | `1003` LeaveCiytCS；`1131` SweepCS；`1134` TakeSweepMetalCS；`1150` OrnamentBindCS；`1153` OrnamentActivateCS；`1154` OrnamentBreakthroughCS；`1156` OrnamentChangeSkillSlotCS；`1171` GodTowerPrepareCS；`1173` GodTowerJoinCS；`1174` GodTowerResetCS；`1176` GodTowerLevelEffectCS；`1179` GodTowerBlessEffectCS；`1202` DialogTriggerFinishCS；`1210` UserChoiceLineCS；`1214` DefendAttackCS；`1220` SoloArenaMatchCS；`1223` SoloArenaStartCS；`1230` ActivityBossAttackCS；`1231` GetActivityBossInfoCS；`1240` ActReturnReqInviteInfoCS；`1242` ActReturnSummitTaskCS；`1243` ActReturnBindInviteCS；`1246` ActReturnSubmitResCS；`1251` DecodeBossAcceptTaskCS；`1252` DecodeBossSubmitTaskCS |
| 3007 | Trade 商店/称号 | `1001` ShopOpenCS；`1005` BuyTitleCSC |
| 3008 | Marry 婚姻全族 | `1001` MatchmakerRecommendCS、`1003` UnlockMateInfoCS、`1005` SendLoveLetterCS、`1008` SubmitDatingActorCS、`1011` ChooseWeddingGiftCS、`1013` TeachSelectMateCS、`1020` GetMatchMakerInfoCS、`2007` BanquetEscapeMarriageCS、`2009` UpdateHoldMateCS、`2013` BuyHoldNumCS、`2015` RemoveHoldMateCS、`2017` SendLoveLetterToHoldMateCS、`2021` MatchmakerBatchRecommendCS、`2023` MatchmakerBatchUnlockCS |
| 3009 | Castle 其余设施 | `1042` CastleTakeEquipmentCollectLootCS、`1062` CastleAlchemyCS、`1064` TrialBattleCS |
| 3010 | Clan 家族全族 | `0` GetBasicInfoCS；`1000` CreateClanCS；`1004` GetClanRelationshipCS；`1006` RandomLastNameCS；`1103` GetActorRelationshipCS；`1205` RenameChildCS；`1207` RetainActorCS；`1209` JoinTeamCS；`1301` ChangeToHeirloomCS；`1303` TransformHeirloomCS；`1305` RankIncHeirloomCS；`1401` ChangeHeirloomNameCS；`1403` ChangeClanNameCS；`1406` ExpelActorCS；`1408` AddClanSlotCS；`1501` CleanHeirloomCS；`1503` ClanCombineCS；`1505` ClanDissolvedCS |
| 3011 | WorkSkill 锻造/改造/附魔 | `1001` WorkSkillFormulaCS、`1002` FortifyCS、`1003` ReformCS、`1004` ReformWashCS、`1006` ReformClearCS、`1013` FormulaUnlockCS、`1015` WorkSkillDischantCS（枚举常量名 `eWorkSkillDischantCSC`）、`1016` WorkSkillComCS（`eWorkSkillComCSC`）、`1018` EnchantmentCompoundCS、`1020` EquipEnchantmentCS、`1022` SyncEnchantmentCS、`1025` RandomEnchantmentDebugCS、`1026` UpdateEnchantmentLockCS、`1028` DecomposeEnchantmentCS、`1131` RemoveEnchantmentCS。另有 `EquipReformWashWnd` 等可能发送的 ReformRemoveCS(1005)/ReformRemoveSC(1009) 在发送器口径可能要复核，结构见 schema。 |
| 3012 | Commission 悬赏委托 | `1000` ListAvailableCommissionCS、`1003` OperatTaskCS |
| 3013 | GamePass 通行证 | `1002` GamePassBuyLevelCS、`1004` GamePassGetRewardCS、`1006` GamePassSubmitTaskCS、`1008` GamePassTaskListCS |
| 3014 | MapUnlock 地图解锁活动 | `1000` MapUnlockOpenCS、`1002` MapUnlockSubmitTaskCS、`1008` TriggerAttackTimesCS、`1010` MapUnlockInfoCS |
| 3015 | Manor 庄园 | `1000` ManorOpenCS、`1002` ManorBuildUpgradeCS、`1007` ManorSpecialProductChangeCS、`1009` ManorBuildTPCS、`1012` OpenFormulationBuildingCS、`1014` SetFormulationCS |
| 3016 | Beauty 选美 | `1000` BeautyContestOpenCS、`1003` BeautyVoteCS、`1006` BeautySignUpCS、`1008` BeautyGetRewardsCS、`1020` UserSubmitResultCS |
| 3018 | Chat | `1001` ChatDialogEndCS |
| 3019 | GodBlood 神血 | `1001` SetAutoConsecrateCS、`1003` SetConsecrateLevelCS、`1008` ExchangeGodPowerCS、`1009` GodPowerPretreatmentCS、`1011` GodPowerInjectCS、`1013` AddGodPerkCS |
| 4000 | Social 额外 | `1012` MsgBoxReadCS、`1014` RecordCS、`1002?` 约会信箱是 Marry 不是 Social；活动翻牌 `2002` ActivitySelectLootCS、`2004` GetActivityStatusCS、`2007` ActivityFlopCS、`2009` ActivityRefreshFlopCS、`2011` ActivityFastFlopCS |

> 统计：上表 145 项（3001=29、3002=4、3003=25、3007=2、3008=14、3009=3、3010=18、3011=15、3012=2、3013=4、3014=4、3015=6、3016=5、3018=1、3019=6、4000=7；为 GameController 直接发送函数的去重口径；若客户端其它窗口自行发送请求，则以实际抓包补全）。

### 3.3 已注册却“回包漂亮、玩法不生效”的占位/半成品

1. **邮件列表**（`social.mailListReq`）：恒空数组，已读/领取/删除均不可用。
2. **普通购买**（`trade.shopBuyReq`）：回 ShopBuySC 的 goods 是“宣称发货”，不改 store.things，不推实体/装包帧；不能作为新商店可用的底座直接复用，应由 shop-dev 建统一发放入口 `grantGoods` 后重写。
3. **排行榜**：只造自己一条，非真榜；对单机可接受，不算阻塞。
4. **训练所**：不空壳，但缺等级门槛/收费/资格的真实校验，规则为自定，见 §4A。
5. **城堡升级**：直接按 buildcost 扣费增级，不做“前置建筑/角色/任务/世界时间解锁”检查；未实现任何对应玩法（如建了媒婆仍无婚姻）。
6. **成就/称号/理发/婚配/工作技能**：不是占位，是**整套缺失**；需新增 Part 初始化，不要只写单个回包。

### 3.4 按“能真玩起来的收益 / 工作量”排序的前 10 个下一步施工项

| 排名 | 施工项（建议独占文件） | 为什么先做 / 工作量 | 具体协议字段、客户端期望与服务端动作 |
|---:|---|---|---|
| 1 | **邮件真实收发闭环**（新 `logic/mail.lua` 或扩展 social.lua，注意 social 有他人改则拆文件） | 收益高（主界面入口可见、可做系统奖励统一发件箱），工作量低–中。先于婚姻奖励等复杂掉落。 | `4000/1001 MailListCS{id,page}`→`MailListSC{mails[]Mail,newMail,page}`；`Mail{id,status,entity:MAILENTITY,sendTime}`，`MailEntity{receiver,receiverName,sender,senderName,title,content,loots[],rewards[]RewardEntity}`。`4000/1002 ReadMailCS{id}`→`ReadMailSC{errCode,id}`（标已读，回 NewMailSC/UnReadMailSC 供红点）；`4000/1003 TakeMailCS{reserve,id[]}`→`TakeMailSC{errCode,id[]}`（事务去重奖励、实物走统一背包 AddItem/Remove、银币/资源走 BrushProp 与资源刷新、标领取）；`4000/1008 DeleteMailCS`→`DeleteMailSC`。空附件入职欢迎邮件即可验证。MsBox 另议。 |
| 2 | **装备穿脱 EquipmentCS**（新 `logic/equipment.lua` 或并入 Lead 的 actor 模块，先落候选） | 收益高（角色变强直接可见），工作量中等；是强化界面的前置。 | 收 `3001/1017 EquipmentCS{uid(角色),equipment(goodsUID),loc(0基槽),owner}`。校验物品属主/可装备槽/角色；取旧装备、换下回包；持久更新角色装备与物品位置/归属（细则以客户端 EquipmentSC 消费代码为准，需交实现者补读 `RunGameState:EquipmentSC`/`EquipPart`）。回 `3001/1016 EquipmentSC{uid,equipments[]}`，并按客户端语义补 `PackageRemoveItemSC/PackageAddItemSC` 或 `CreateGoodsSC`/题 attr 刷新；确保库存/重量/属性展示更新。 |
| 3 | **装备强化基础闭环：图纸→强化→拆解**（新 `logic/workskill.lua`；先完全实现 Fortify/Formula/Dischant，改造洗练第二批） | 核心成长，工作量中–大。先做不改词条、只加等级/属性的最小闭环，避免一上来做随机洗练。 | 初始化主动推 `3011/1000 WorkSkillPartSC{formulas[]}`（否则界面拿不到已学公式；登录补发顺序在 Package 后）。`3011/1001 WorkSkillFormulaCS{id}`→`3011/1012 WorkSkillFormulaSC{errCode,id,equipUid}`；`3011/1013 FormulaUnlockCS{id}`→`1014 FormulaUnlockSC{errCode,id}`。强化 `3011/1002 FortifyCS{equipUid,actorId}`→`1011 FortifySC{errCode,equipUid,actorId}`；拆解 `3011/1015 WorkSkillDischantCS{equip}`→同 sub 1015，返回 `WorkSkillDischantSC{errCode,equip,res[],resNum[]}`；合成 `3011/1016 WorkSkillComCS{equip}`→同 sub 1016，返回 `WorkSkillComSC{errCode,equip,res[],resNum[]}`。拆解/合成的客户端 handler 键分别为 `eWorkSkillDischantCSC`/`eWorkSkillComCSC`（`C/net/RunGameState.dec:2694-2737`），errCode 判 `eErrOK=1`。成功后必须更新/重推该装备 Goods 强化等级属性、库存移除、银币/材料资源帧；广播 `UpdateAllGoodsReformSC` 仅在确需全量重算时。成本/成功率要建独立表，不能回成功不改数值。 |
| 4 | **转职与技能升级/装配**（新 `logic/growth.lua` 或 `profession.lua`） | 收益高（战斗数值/外观/策略变化），工作量中等；比完整装备附魔更可控。 | `3001/1040 ChangeJobCS{uid,newJobId}`→`1041 ChangeJobSC{errCode,uid}`；成功后改 `CREATURE_PROP_OCCUP`、重算派生属性、发 `ActorPartSC`/角色属性 BrushProp/外观更新与必要 `SkillsSC`。`3001/eLearnSkillCS`（注意枚举实际为 1130? 不，`ThingMsg_pb`显示 eLearnSkillCS 对应服务端 `eLearnSkillSC=1038`；客户端发送枚举请取 `enums.json`，发送器在 Controller:372）`{uid,skillId}`→`1038 LearnSkillSC{errCode,uid,skillId}`；`UpgradeSkillCS{uid,skillId}`→`UpgradeSkillSC{errCode,uid,skillId}`；`EquipSkillCS{uid,slot=0基,skillId}`→`EquipSkillSC{errCode,uid,slot,skillId,oldSkillId}`，随后 `SkillsSC{uid,skills[],slots[],skillId,adSkillId}`（现有 `S/castle.lua:727-745` 可复用构造）。 |
| 5 | **婚配最小闭环（媒婆推荐→解锁→情书→婚礼/定情→获得孩子）**（新 `logic/marry.lua`，family-dev 可能在做，先对齐所有权） | 收益最高但工作量大；拆阶段交付，先跑通一对。 | 初始化/进窗 `1020 GetMatchMakerInfoCS{userId}`→`1021 GetMatchMakerInfoSC{leftMateCount,waitLetterCount}`；`1001 MatchmakerRecommendCS{actorUid,prestigeType}`→`1002 MatchmakerRecommendSC{errCode,errDescription,actorUid,status,info:MateInfo,curWaitNum,maxWaitNum,leftMateNum}`；选目标 `1003 UnlockMateInfoCS{actorUid,dec[]MateDescription{type,id}}`→`1004 UnlockMateInfoSC{errCode,errDescription,actorUid}`；`1005 SendLoveLetterCS{actorUid,mateId}`→`1006 SendLoveLetterSC{errCode,errDescription,actorUid,mateId,refused}`；结果 S→C `ReplyLoveLetterSC{errCode,errDescription,wedding[]WeddingInfo}`；`1011 ChooseWeddingGiftCS{actorUid,giftType}`→`1012 ChooseWeddingGiftSC{errCode,errDescription,actorUid}`；`GotChildSC{actorUid,mateActorUid,childUid}`；孩子出生后实际 CreateActorMsgSC+Descent/Actor 刷新再推此通知。批量入口 `2021/2023` 可映射同一状态机。`MarryStatus` 枚举0未娶/1相亲中/2媒婆中/3逃婚/4选礼/5等待回信/7已婚/8怀孕等需贯穿 Actor marryStatus、配偶字段、界面刷新。先把资源/角色 ID 合法性校验和存档写清楚，避免只回 errOK 页面仍空。 |
| 6 | **成就与称号展示/领取**（新 `logic/achievement.lua`、`title.lua` 或合并） | 中等收益（目标感/属性/名字板），工作量中；依赖定义目标表与通知。 | 进游戏推 `7002/1000 AchievementPartSC{achievement: AchievementPartDBEntity}`，内部 `goals:[]KeyValue,curGoal,curGoalMonth,curTargets[]AchievementTarget{id,status,value,targetValue},goalPoint,finishedGoals[]`。`1002 AchievementStartCS{goal}`→`StartSC{goal,errCode}`；`1001 AchievementTakeCS{goal}`→`TakeSC{goal}` 并实际发奖/更新目标，`UpdateSC` 推进目标值。称号 `3007/1005 BuyTitleCSC{actorUid,title}`→`BuyTitleSC{errCode,actorUid,title}` + 扣费/入库；`3001/1160 SetTitleCS{titleId}`→推 `SynTitleSC{titles[]}` 并改 Actor title/titleId。无图鉴配置时只做少量硬编码或读客户端配置。 |
| 7 | **商城真实协议与真实发货**（shop-dev 当前工作，审阅合并） | 收益高、工作量中；确保不把占位回复上线。 | `ShopOpenCS{shopId}`→`ShopOpenSC{errCode,shopId,type,items[]ShopItem,day}`/`ShopListSC{shopId,type,items}`；`ShopBuyCS{shopId,itemId,num,uid}` 校验商品所在店/次数/库存/货币/材料/角色背包空间，扣费，生成 goods 实体（CreateGoodsSC）+PackageAddItemSC（在 PackageSC 后）+相应 EquipPart 或属性 Brush/资源 Part；事务失败不改余额。覆盖银币/水晶/资源/装备购买与领取，具体客户端 ShopItem/ShopGoods 字段由 shop-dev 对齐 schema。 |
| 8 | **装备改造/洗练/附魔**（续 workskill.lua，三期） | 中收益、复杂度高；依赖第2、3项稳定装备模型与随机配置。 | 改造 `1003 ReformCS{equipUid,actorId,groupId}`→`1007 ReformSC{errCode,equipUid,actorId,loc}`；`1004 ReformWashCS{equipUid,actorId,loc,isDouble}`→`1008 ReformWashSC{errCode,equipUid,actorId,loc,reform}`（新词条要随 Goods 更新帧回传）；`1006 ReformClearCS{equipUid,actorId}`→`WorkSkillReformClearSC{errCode,equipUid,actorId}`。附魔：`1018 EnchantmentCompoundCS{userId,enchantmentUid[],uid,affixId,noLock}`→`1019 EnchantmentCompoundSC{errCode,enchantmentUid[]}`；`1020 EquipEnchantmentCS`→`1021 EquipEnchantmentSC`；`1022 SyncEnchantmentCS`→`1023`（及单件同步推送）；锁定/分解/移除用 `1026/1028/1131`。没有词条表与随机规则前不要做假回包。 |
| 9 | **父子/家族族谱与继承简版**（新 `logic/clan.lua`，可与 family-dev 协调） | 中高收益（长线模拟核心），工作量大；先只做查看族谱/改名/退休/继承一人，不做合并解散。 | 3010 见全表；优先 `GetBasicInfoCS{clanId}`、`GetClanRelationshipCS`、`GetActorRelationshipCS`、`RenameChildCS{actorId,name}`、`RetainActorCS{actorId,retireNow,silverRetire}`、`JoinTeamCS{actorId}`、`CreateClanCS{creatorUid,flagId,clanLastName,mainClanID}`；每个 SC 字段需从对应 pb schema 读取（本轮只读取核心族表）。服务端需真正保存氏族成员、世代、亲子/配偶关系、传家宝 uid 转换($equip)并同步 ActorProps/Equipment。建议先做“查看+退休/入队”收益，不先铺满 19 条。 |
| 10 | **委托悬赏/其余地图活动**（新 `logic/commission.lua` 或 `logic/activity.lua`） | 中收益，工作量中–高；优先级低于上面，但比继续堆空壳训练角色有用。 | 委托先接 `3012/1000 ListAvailableCommissionCS{userId}`→同号 SC（枚举 `eListAvailableTaskSC` 等需按 Commission_pb 读），`3012/1003 OperatTaskCS{taskId,operat}`→结果 SC，可复用 task 主线的任务模板/奖励发放入口。扫荡 `3003/1131 SweepCS{types,params}`、`1134 TakeSweepMetalCS` 需先有稳定战斗/关卡配置；神塔/竞技/活动 BOSS 最后做。 |

排序理由：1、2、3、4 是**投入产出最高且能明显改变面板数值/装备循环**的主干，且 3/4 可复用现有 task/time/thing 的持久化和通知；5 体量最大但与玩法期待最匹配，应尽早单独排期且切小步；6、7 是中等工作量的可见内容；8 依赖装备模型，放到 2/3 之后；9/10 大且外围。若 Lead 只做一轮，优先 1+2+3 的 Formula/Fortify 版本。

---

## 4. 专项

### 4A. `castle.lua`：现状、缺口、配置与功能门槛

#### 4A.1 现存完整度（勿再按旧注释当空壳）

- 路由：`S/init.lua:302-333` 11 条训练子路由，`S/castle.lua:390-402 SID` 与客户端 `CastlelMsg_pb` 数值一致（学校 1005/1006/1007/1012；历练 1008/1009/1010/1011/10013；传授 1014/1015）。请求与回包同 subID；`ctx.respond(cmd,sub,msg)`。真机验收记录见 `文档/v3/integration.md:41-58`（v3 真机 1 级训练所学校设教师、历练出发、12 月后返回途中、完成领奖）；**6/8/9 级门槛只做单测未真机**（同文档 §4）。
- 持久化 `store.castle`：`nursery{teachers,students,running,startTime,endTime,lastDone}`；`practice[1..3]{teacher,student,status,startTime,endTime,returnTime,region,strategy,budget,initialEndTime,month,events,reward}`；`learns[1..3]{teacher,student,skillId,lvl,startTime,endTime}`。组 `1/2/3/17` 的角色占用通过挑人/编队推送维护（`castle.lua:1072-1111 trainGroupSpecs/pushTrainGroups`）。
- 时间结算钩子：`S/world.lua:403` `advanceTime` → 对 dynamic 模块调 `onTimeAdvanced`（世界 442-443）；`S/castle.lua:1000-1046` 汇总历练/学校/传授到期；休息 `world.restReq` 推进 1 月；登录 `world.catchUp` 补离线期间；到期会推 UpdatePracticeSC/UpdateNurserySC/UpdateLearnSkillSC，学技能推 LearnSkillSC+SkillsSC，奖励 BrushProp。会话结束 `castle.leaveReq` 仅静默结算。
- 状态机历练：`INIT=0 →(SetOutCS) SETOUT=1 →(时间到 endTime) RETURN=2(returnTime=endTime+1) →(再+1月或领取/召回) HOME=3 →(TakeCS 领取奖励) reset INITH0`。`settlePractice` 814-835；`takePracticeReq` 1220-1237：仅 st≥RETURN 才 `grantPractice`，未出发的草稿只清槽。`returnPracticeReq` 1199-1216：出发中提前召回到期结束但不直接发奖（转 RETURN/HOME），草稿直接清。

#### 4A.2 现有实现缺口（供 Lead 继续硬化）

1. **服务端功能门槛缺失**：客户端仅按训练所等级隐藏/锁定子功能（学校要点培养、历练 2/3 队、传授等在 2/5/6/7/8/9 级解锁，具体以客户端 `NurseryCtrl/PracticeView/TeachSkillCtrl/CastleConfig` 为准），`open*/set*` 未检查训练所等级、建筑是否已建；改包可绕过。建筑建造前置（如必须先有城堡/相应主城等级）也未验。
2. **行为/费用校验不足**：`setOutPracticeReq` 不扣银币/粮食/鱼也不校验余额，不校验 teacher/student 存在/年龄/等级差/是否同组/是否受伤；`setNurseryRunReq` `nurseryCost=0` 固定且 `setNurseryReq` 只存数组，无真实维护费/教师资格；`setLearnSkillReq` 只按 `learnedLevel` 累加，不验教师资格与技能归属槽合法性，学生可能乱学。`levelUpReq` 对不存在的正 building 返回 price nil 且 before0 仍进入“免费”分支直到把等级设1甚至无 buildcost 行的建筑；建议白名单校验并读建筑配置。
3. **规则是自定非原版**：`S/castle.lua:535-559 DEFAULT_RULES`：历练 12 月、最大 60、学校 12、传授 6；经验每月 30、银币40、激进 strategy==2 +25%、区域每级 +5% 封顶 +50%、每6月砂岩1、学校学员每月15经验/每6月+1主属性、教师每月5经验、传授每6月 skillId+lvl+1、maxSkillLvl10。原版服务端产出表未在解包，数值不可宣称复刻；`rules()` 对配置读取（`CastleConfig`/`database.train`）字段可能取不到而落 DEFAULT；若要调参集中此表并落测试。
4. **结算精度**：教师/学生加成与失败、受伤、随机事件未实现；`practiceMul` 非原版；学校是批处理到期一次结算非逐月成长；技能等级按“skillId+lvl+1 连号”假设，需与真实技能配置对齐。属性成长按 actor DBID 取模轮转（`gainStat` 666-673）是确定性简化。
5. **其它城堡玩法全缺**：战利品装备图鉴领取 3009/1042、炼金 1062、试炼 1064 未接；媒婆建筑建立仅是 level，而 3008 全缺；佣兵/铁匠等已建建筑没有各自闭环。图书馆只填全零 `library`（`fillLibrary` 137-143），不推进图鉴/收集奖励。

#### 4A.3 建筑升级价格与配置出处

- 客户端显示价格来源：`CastleLevelUpWnd.dec:192-193` 读 `CastleConfig:getCastleLevel(cfg.lvlup).rewards`；从 L→L+1 的 lvlup 在 `levels[L+1]`。服务端已把客户端 `castle.lua` + `loot.lua` 生成为 `S/buildcost.lua`：`M.BUILDING[type][当前等级]=战利品组 id`，`M.cost(type,level)` 返回 `{silver,res{资源id=数量}}`（`buildcost.lua:122-141`）。资源 14=砂岩、15=木材、24=金刚、101=花钢岩，其他高练截止资源如 102/215/216 不在初始种子，会卡进阶。
- 已生成价表覆盖：1 城堡 `[0]=免费,[1..23]=36001..36023`（如 L1→2 银480+砂岩24+木材12；更高至银204000等）；3 铁匠 `[0..12]=33000..33012`（其中 33012 配置缺行为免费）；4 市场 `[0..12]=33201..33212`；5 图书馆 `[1..3]=33601..33603`（建立免费）；6 媒婆 `[0..12]=33100..33112`；8 训练所 `[0..11]=33300..33311`；9 神殿 `[0..12]=33401..33412`；13 炼金 `[0..11]=33500..33511`。**2 佣兵、7 医院（配置 key 空，不发）、10 家族、12 庄园、14 工坊以及 13 以上上限** 无生成价行，`buildcost.cost` 返回 nil，不能仅凭此表当完整建筑系统。默认存档 `DEFAULT_LEVELS`（`castle.lua:79-85`）：城堡3、铁匠1、市场1、佣兵1、图书馆1，其余0，故训练所需真机自己造。
- 施工者若要复刻门槛，直接把客户端 `CastleConfig` levels 的 `needCastleLv`/等级解锁规则抽成表放在 `buildcost.lua` 同源生成器，禁止在路由里写散落魔数；保持当前“回 CastleRefreshSC(1001) 单栋 + 扣费帧”结构。

### 4B. social / mercenary / 世界探索 的剩余占位

- **social**：`getServerTimeReq` 用真实墙钟 `os.date` 可用；`getRankListReq` 仅单机自造一名，字段版本 `version/userid/rankType/rank/value/items.totalNum` 对齐；邮件见上。`MsgBox`（系统消息/公告）需要 `MsgBoxPartSC{msgs[]MSG}` 初始化、`MsgBoxSC` 增量、`MsgBoxReadCS` 清零未读；`RecordCS{types,param}` 轨迹/分享等缺失；活动翻牌/选奖/活动状态全缺（不是社交核心，可后置）。
- **mercenary**：`buildPartSC` 只发配置可选旗帜列表，`setMercenaryReq` 改名换旗真实持久化+同步三属性，`unlockMercenaryReq` 是付费解锁的简化占位（无收费凭证校验）；佣兵团任务/等级/增益/成员面板不因有改名而完整，客户端更多业务若依赖独立模块（`C/windows/mercenary/*`、`MercenaryWnd.dec`）需另查其是否只读现有 User/Part；当前没有更多 MercenaryMsg 枚举可直接接，属于消费展示而非协议孤岛。
- **世界探索**：已有地图点点击、移动耗时/银币直达/月次数、休息推进时间与资源、城市任务/战斗自动结算；缺“离城 LeaveCiytCS”如打开城市后关闭可能只是本地状态，但若其他地图交互依赖服务端确认需真机；缺扫荡/消耗扫荡材料、神塔 prepare/join/reset/effect、神像 Ornament 四接口、竞技场、活动 BOSS/回归邀请、探索/奇遇 hellip 等。这些依赖缺失的配置或复杂战斗，不建议 v4 第一轮碰。可选小补丁：把 `world.moveReq` 对未知 mapPoint/负银/余额不足等错误码回显验证；战斗若真机跳过正常，不要为“缺 ActionCS”重复造整回合服务端，先录实际发出的帧确认。
- **角色长期模拟缺口**（虽非 social）：年龄只随 USER_PROP_TIME 计算展示，没有原版衰老/死亡/退休/继承的事件链；离线 `ensureFamily` 注入固定 10 人。若后续做完整家族/婚姻，必须接入时间结算处理年龄、状态、配偶死亡与后代；否则婚姻只能静态演示。

---

## 5. 真机验收建议（不操作模拟器；供 Lead/QA 执行）

> 遵守当前分工：真机由 Lead 管理；以下 adb 命令是只读日志/截图/建议点击，不包含我实际执行。坐标采用 v3 `文档/v3/integration.md` 已验证的 720×1280，版本/分辨率变化需取新截图。清存档或安装 APK 会改变状态，仅在明确授权窗口执行并先备份；不要由审计子代理做。

### 5.1 崩溃修复专项（最高优先）

1. 记录安装包/时间，抓当前日志：`adb -s emulator-5554 logcat -d -t 200000 | Select-String "OFFLINE|recv|ACTORDBG|GROUPB|RESDBG|Package"`。确认崩溃恰在某个 `recv ... cmd=3001 sub=1028` 之后而非随机。
2. 装机后杀进程重启（或测试用备份存档），清 logcat 后启动。**期望**：`[ACTORDBG]` 角色补发日志后出现 `[ACTORDBG] 进游戏后补发背包 PackageSC，道具 N 件`，且**没有** `attempt to index field 'equipments_'`；主界面不闪退；进角色/装备页，背包、已穿装备和物品数正常显示。空背包/有物品/带初始装备三种存档都要验，新角色自动进游戏也验。
3. 二次业务验证：访问婚配/商店等新入口后，任意“添加物品”日志/画面出现在 PackageSC 之后；若仍报 nil，先抓服务端实际帧序/路由游戏阶段，不要往 Actor 上补伪字段。

### 5.2 已实现/待合并功能逐项验收

| 功能 | 点击/操作路径或触发 | 期望服务端日志/回帧 | 画面/持久化确认 |
|---|---|---|---|
| 登录与角色 | 冷启动进主界面；点队伍/佣兵团 | `CreateUserSC→…→PackageSC→LoginGameRet`；`[ACTORDBG]` 角色10/补发组；佣兵团长有头像 | 队伍六格有头像姓名；杀进程重开仍一致（读 `/data/data/com.lms.knight/files/save/offline_save.json` 仅只读拉取可辅助）。 |
| 城堡/训练所 | v3 integration §3：地图城堡→训练所造价与建造；学校教师+选人；历练教官+学生→出发→休息推进→领奖；传授到期 | `[CASTLEDBG] LevelUp building=8 0->1 ...`、`nursery done`、`practice out/settle/home/reward`、`learn done`；`recv 3009/1005/1006/1011/1010` 等；资源扣/增、银币 BrushProp | 1 级只验基本教师/学员；6/8/9 级门槛未真机，若要验需构造合法资源存档并升到对应等级；传授 6 个月验证技能列表+1。 |
| 背包/装备读 | 进装备页、筛选武器/防具/饰品/时装、切换角色 | PackageSC 初始化一次；无 OFFLINE listener exception | 各槽已拥有与穿在角色身上的装备可见，可读属性。**注意**：只读正常≠穿脱可用。 |
| 移动/时间/休息/任务 | 地图点目的地移动；沙漏休息；任务栏接/交自动推进 | `[RESTDBG]` worldTime 增加；资源/银币属性变化；`[TASKDBG] mainline advance...`；3009训练到期与任务同拍推进 | 月/年显示更新、资源增长、任务阶段与目标推进领取；离线 catchUp 后不倒退。 |
| 招募/解雇/改名换旗 | 酒馆招募/解雇、佣兵团改名/旗帜保存 | recruit/setMercenary 回帧；USER_PROP_LEAGUENAME/LEAGUEFLAG/EMBLEM_FLAG BrushProp | 角色列表数量/新角色实际存在；退出重进名字与旗帜保存。 |

### 5.3 新增婚配/商店（family-dev、shop-dev 合并后）

**通用验证法**：入口点击前 `adb logcat -c`；每步点后 `logcat -d -t 200` 查实际 `send/recv cmd=sub`，并截图对比数值。不要只看弹 toast，必须看存档/回包/列表与刷新。

- **婚配**：从城堡/媒婆入口进入：应发 `3008/1020 GetMatchMakerInfoCS` 并收同 SC；点角色“媒婆推荐”发 `3008/1001` 收 1002（info 有完整 MateInfo、errCode=eErrOK，非空壳）；解锁/查看发 1003 收 1004；送情书发 1005 收 1006/1010 等；再选礼物/确认，角色 `marryStatus` 从0到婚姻状态，队伍/家族/角色详情配偶与婚礼文案更新；时间/生育触发 `GotChildSC`，新人实体 CreateActorSC 出现在角色列表且重进存档仍在。批量/相亲节可后验。异常路径（无媒婆/资金不足/重复求婚）提示错误但不崩。
- **商店**：普通店打开/购买前记录银币/水晶/资源数值和背包数量；点购买后抓 `3007/1000 ShopBuyCS` 收 ShopBuySC，核对扣费精确一次、若为装备/道具则背包数量+1且实体/包帧刷新、可在背包/角色穿戴页找到同一 uid；数量超限/余额不足/未知商店/重复重放不得负余额或凭空发货。活动/每日店需 `3007/1001 ShopOpenCS→1004 ShopOpenSC`，重开列表、刷新时间/限购从服务端返回；杀进程重进物品、货币、限购持久化一致。若收到 `ShopBuySC` 但背包没变，即当前 trade.lua 占位的典型假成功，不能验收。
- **日志证据归档**：建议 QA 保存到 `离线改造/打包/qa/v4_*` 的只是日志/截图，记录 APK 哈希/时间；本次报告不创建该目录或改真机。核心验收字段：`errCode=1(eErrOK)`、正确 sub、刷新帧顺序、存档差异、崩溃计数零。

---

## 6. 交接备注

- 本报告 §3.2 是施工清单；§3.4 是建议顺序，不改变各 owner 的文件所有权。Lead 后续修改 `S/init.lua:341 modules`、Package 补发或新增模块后请复跑 `临时/audit/extract.py` 重算未注册表，避免已做项重复施工。
- 协议字段真值优先顺序：`测试/logic-pb-schema.json`（本次导出 PB 定义）≈客户端 `C/net/pb_lua/*Msg_pb.dec` 实际字段 > 客户端 handler 读取源码 > 旧文档；本报告中的 `errCode` 成功值一律 `ErrCodeDef_pb.eErrOK=1`，不要写0。
- 未由本轮完成：任何业务实现、真机安装/点击、修改 ROUTES、对婚配/成就/装备数值与客户端完整交互的逐一真机验证；报告把“已有代码路径”和“真机已验证”严格分开。
