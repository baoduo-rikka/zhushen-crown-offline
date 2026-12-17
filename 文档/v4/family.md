# 婚配、生育、血统继承与家族关系（v4 / 离线单机）

负责人：`family-dev`（子代理）。本模块只通过 `M.ROUTES` 与约定的时间/心跳钩子暴露能力；未修改 `init.lua`、`login.lua`、`const.lua`、`recruit.lua`、`world.lua`、`castle.lua` 或客户端/参考树。

## 1. 交付文件

| 文件 | 说明 |
|---|---|
| `E:\手游解包\诸神\离线改造\服务端\logic\marriage.lua` | 新建；婚配/情书/婚礼/怀孕生产/遗传/家族关系/改名；导出 `M.ROUTES`、`M.onTimeAdvanced`、`M.onHeartbeat`、`M.catchUp`、`M.onLogin`、`M.deliverPending`、`M.inherit`、`M.breed` 等 |
| `E:\手游解包\诸神\离线改造\测试\logic-family.lua` | 新建；LuaJIT 单测 260 项断言全 PASS |
| `E:\手游解包\诸神\离线改造\文档\v4\family.md` | 本文档 |

## 2. 协议表（来自客户端 decrypted + `logic-pb-schema.json`，非猜测）

全局模块号（`GlobalMsgDef_pb.dec`）：`eRecruitMsg=3004`、`eMarryMsg=3008`、`eClanMsg=3010`。错误码（`ErrCodeDef_pb.dec`）：`eErrOK=1`、`eErrInvalidStr=3`、`eErrNullObject=4`、`eOperationWrong=12`、`eIneligible=13`、`eErrNotEnoughSilver=21`、`eErrDuplicateChildName=40`、`eErrPrestigeLevelInsufficient=41`、`eErrUnknown=6666`。

### 2.1 已接线、实际可达的婚配/家族协议

| cmdID / subID | 方向 | 请求 → 响应 / 推送字段 | 客户端依据 | 离线处理 |
|---|---|---|---|---|
| 3008 / 1020 → 1021 | C→S→C | `GetMatchMakerInfoCS{userId=1}` → `GetMatchMakerInfoSC{leftMateCount=1,waitLetterCount=2}` | `GameController:GetMatchMakerInfoCS`；`MarryWnd.dec:196-198` 打开窗调用，`217-224` 读 `MarryPart` 计数 | 返回本月剩余推荐次数与未回信情书数 |
| 3008 / 1001 → 1002 | C→S→C | `MatchmakerRecommendCS{actorUid=1,prestigeType=2}` → `MatchmakerRecommendSC{errCode=1,errDescription=2,actorUid=3,status=4,info=5 MateInfo,curWaitNum=6,maxWaitNum=7,leftMateNum=8}` | `GameController:MatchmakerRecommendCS`；`MarryPrestigeWnd.dec:163-166`；`MarryWnd.dec:287-295` 仅 errCode=OK 且 status=`eInMatchmaker(2)` 开 `MarryMatchWnd` | 消耗 1 次额度；(真实角色优先/外族兜底) 填充 `MateInfo`，角色状态置 2 |
| 3008 / 1003 → 1004 | C→S→C | `UnlockMateInfoCS{actorUid=1,dec=2 repeated MateDescription{type=1,id=2}}` → `UnlockMateInfoSC{errCode=1,errDescription=2,actorUid=3}` | `GameController:UnlockMateInfoCS`；`MarryMatchWnd.dec:679-690,702-745` 成功派发 `UNLOCKMATEINFO_BACK` 后只在本地解锁 | 校验推荐/去重；扣 `UnlockMateInfoCost`（默认 200 银币），重复已解锁项不扣费 |
| 3008 / 1005 → 1006 | C→S→C | `SendLoveLetterCS{actorUid=1,mateId=2}` → `SendLoveLetterSC{errCode=1,errDescription=2,actorUid=3,mateId=4,refused=5}` | `GameController:SendLoveLetterCS`；`MarryMatchWnd.dec:753-765` 正式提亲；`747-749` 关闭候选窗会发 `mateId=0` | `mateId=0` 取消推荐免费；`mateId>0` 校验当前推荐/异性/年龄/状态/近亲，扣 `SendLoveLetterCost`（默认 500 银币），建情书；幂等 |
| 3008 / 1010（仅 SC 推送） | S→C | `ReplyLoveLetterSC{errCode=1,errDescription=2,wedding=3 repeated WeddingInfo{actorUid=1,mate=2 MateInfo,refused=3,prestigeType=4,mateFrom=5}}` | `GameController:RenameChild...` 无；`RunGameState.dec:1880-1885` 收到成功 addMsg(`POP_MSG_REPLY_LOVELETTER`)；`PopQueue.dec:91-107` 派发 `UI_OPEN_LOVELETTER_WND`；`LoveLetterWnd.dec:120-165,241-257` refused=0 可点入 `WeddingWnd` | 情书成功后**立即**在同请求中推 `ReplyLoveLetterSC`（默认 `M.AUTO_REPLY=true`），`refused=0` |
| 3008 / 1011 → 1012 | C→S→C | `ChooseWeddingGiftCS{actorUid=1,giftType=2}` → `ChooseWeddingGiftSC{errCode=1,errDescription=2,actorUid=3}` | `GameController:ChooseWeddingGiftCS`；`WeddingWnd.dec:193-211` 选择 venue 发 `gift_rank`；`LoveLetterWnd.dec:57-58,112` 成功事件 `CHOOSEWEDDINGGIFT_BACK` 驱动婚礼场景 | 校验待办情书/档次>0/银币；扣婚礼费；创建/绑定真实配偶；父7/母8；自动受孕；重复同一档次幂等 |
| 3004 / 1004 → 1005 | C→S→C | `MakeChildCS{maleUid=1,femaleUid=2}` → `MakeChildSC{errCode=1,errDescription=2,childUid=3}` | **客户端正常 UI 没有可达入口**：`GameController:MakeChildCS` 仅被 `NoticeMakingBabiesWnd.dec:167-170` 调用，而该窗口在 `DebugWnd.dec:81` 被注释、`RunGameState.dec:1630` 的 `MakeChildSC` 处理被注释；全库无其它调用 | 作为兼容 RPC 实现；校验合法夫妻/性别/年龄/近亲；创建/复用孕期并返回 `childUid=0`（实际孩子 id 在出生通知） |
| 3010 / 1103 → 1104 | C→S→C | `GetActorRelationshipCS{actorId=1}` → `GetActorRelationshipSC{errCode=1,errDescription=2,data=3 Relationship}`；`Relationship{selfActorDbId=1,fatherActorDbId=2,fatherIsMate=3,motherActorDbId=4,motherIsMate=5,mateActorDbId=6,mateIsMate=7,childrenDbIds=8 repeated}` | `GameController:GetActorRelationshipCS`；`FamilyPanel.dec:200-236` 用 `actorPart:getActorByDbID` 解析父/母/配偶/后代；`CreatureDetailsWnd.dec:309` | 查询任意已存在 actor（主角/配偶/孩子）返回父母、配偶、子女 dbId；查无返回 `eErrNullObject` |
| 3010 / 1201（仅 SC 推送） | S→C | `GotChildNoticeSC{fatherDbId=1,motherDbId=2,childrenDbId=3 repeated}` | `RunGameState.dec:374,2344` → `POP_MSG_GOTCHILD`；`NoticeGotChildWnd.dec:158-238` 用父母/孩子 id 从 ThingTable/ActorPart 取模型显示，并读血统/特质 | 孩子 actor 帧送达后推送；触发 `NoticeGotChildWnd` 命名/神血/关注界面 |
| 3010 / 1205 → 1206 | C→S→C | `RenameChildCS{childDbId=1,name=2 optional,addGodPower=3 optional}` → `RenameChildSC{errCode=1,errDescription=2,childDbId=3,name=4 optional}` | `NoticeGotChildWnd.dec:338-343` 收到后设文本并关闭窗口；`354-355` 随机名按钮发空 name；`372-413` 确定改名 | 仅允许亲生子女；空名生成不重名随机名；>24 字节拒绝；查重返回 40；成功写 `actor.name` 与 `props[PROP_NAME]` |

> 注：`CMD_MODULE[3008].mod = "MarryMsg_pb"`，`[3010].mod = "ClanMsg_pb"`；`RecruitMsg_pb` 已登记。请求类名均为枚举去 `e` 后的名字，**无需新增 `CLASS_OVERRIDE`**。`ThingMsg_pb` 的推送类 `CreateActorMsgSC` 对服务端是 `Thing.buildActorMsgSC` 产物，不是请求解析路径，也不需 override。

### 2.2 已查清但本期未实现/不硬造的可选协议（加分项留后）

| 协议 | 依据 | 状态/原因 |
|---|---|---|
| 3008/1008 `SubmitDatingActorCS` → 1009 `SubmitDatingActorSC{errCode,errDescription,cityId,mateGroup repeated DatingFestivalInfo{actorUid,result,mates}}` | 七夕/情人节活动窗；`MarryMsg_pb` | 未接路由；主流程可由相亲覆盖。协议字段已核清，可在时间允许时接 `FestivalPart` |
| 3008/2021 `MatchmakerBatchRecommendCS` → 2022 `MatchmakerBatchRecommendSC`、2023 `MatchmakerBatchUnlockCS` | `MarryPrestigeWnd.dec:144-161` 批量推荐；客户端先本地确认扣 `ViewAllEntriesCost*count` | 未实现；批量响应结构未进一步核对字段，不猜 |
| 3008/2009 `UpdateHoldMateCS`、2013 `BuyHoldNumCS`、2015 `RemoveHoldMateCS`、2017 `SendLoveLetterToHoldMateCS`；2011/2012 `Sync*HoldMateInfo` | `LoveLetterWnd.dec:195-229` 二次表白槽；`GameController:UpdateHoldMateCS` 等 | 未接；离线回信固定成功 `refused=0`，不会进入“被拒后加入备选/二次表白”分支；无 holdMate 数据来源 |
| 3008/2000-2007 宴会相亲 `Banquet*`、`BanquetEscapeMarriageCS`、`EscapeMarryWnd` 逃离婚姻 | `MarryWnd.dec:253-262` 逃婚打开 `EscapeMarryWnd`；`GameController:BanquetEscapeMarriageCS` | 未接；依赖宴会状态机/BanquetPart，没有离线宴会初始化帧，硬造会卡 UI |
| 3008/1013 `TeachSelectMateCS`、1018 `ChildJoinTeamCS`、1015 `GotChildSC`（枚举） | `MarryMsg_pb` | 未接；`GotChildSC` 客户端无消费点；孩子加入队伍/任教需与学校/编队模块联动 |
| 3006/城堡学校等间接生育入口 | `NoticeMakingBabiesWnd` 仅在 Debug 里被注释 | 客户端正常 UI 不可达，见上表 MakeChildCS |

## 3. 枚举与消息类（已核对）

- `MarryStatus`：`eUnmarried=0, eInDatingFestival=1, eInMatchmaker=2, eEscapeMarriage=3, eWaitChooseWeddingGift=4, eWaitLoveLetterResult=5, eWaitLoveLetterResultF=6, eMarried=7, ePregnant=8, eLactation=9, eWaitLoveLetterResultFP=10, eInBanquet=11, eMateDeath=12`。
- `MateFrom`：`eFromMatchmaker=1`（本模块只用1）。
- `SEX`：`FEMALE=0, MALE=1`（`app/base/global.dec`）；`ActorCareerStatus`：`BORN=1, UNDERAGE=2, WAIT_JOIN=4, LAID_OFF=8, ... DEAD=11`。
- `MarryMsg_pb.MateInfo` 字段：`mateId=1, age=2(月), name=3, socialStatus=4, descent=5 repeated int32, highestDescentType=6, perk=7 repeated int32, descGroup=8 repeated MateDescription, actorXmlId=9 optional, mateTitle=10 optional, isSoulMate=11 optional bool, descentPerk=12 repeated int32, highestDescentWeight=13 optional, nobleDescentWeight=14 optional, isSelect=15 optional, tellMonth=16 optional, sex=17 optional`。
  - `Spouse:initDescent()`（`MarryMatchWnd.dec:45-72`）读 `data.descent` 列表并用 `DescentConfig:get(v).give_weights` 计算率；`Spouse:initPool()` 读 `age/socialStatus/perk/sex`；因此这 6 个字段必须填，本模块全部填。
  - `descGroup` 本模块留空容器：客户端成功解锁后仅靠本地 `curUnlock_/allUnlocks_` 调 `unlockSpouseInfo`，不回传/依赖已解锁缓存；若真机出现该字段必填问题，优先按 `MATE_INFO_TYPE={FACE=1,NAME=2,AGE=3,TITLE=4,DESCENT=5,DESCENTPART=6,PERK=7,OTHER=8}` 补合法条目。
- 血统部件 `ThingMsg_pb.GetDescentSC{uid, partIds{descents[]{partId,giveWeights}}}`；客户端 `ThingFactory:GetDescentSC` 只取每个 `partId` 填入 `DescentPart.partIDs_`。`back_actor` 的 `actor.descent` 同时持久化 `descentType/partIds/giveWeights` 及离线扩展 `inheritedFrom/geneSources/mutationSlots/weightMutationSlots`。

## 4. 客户端帧顺序依据（文件:行）

1. **打开婚配窗计数**：`MarryWnd:showUI → initData()`（`MarryWnd.dec:14,166-198`）发 `GetMatchMakerInfoCS`。本模块回 `GetMatchMakerInfoSC`（cmd 3008 / sub 1021）。
2. **推荐**：`MarryPrestigeWnd:onSure`（`MarryPrestigeWnd.dec:137-168`）单荐先发 `MatchmakerRecommendCS` 再发 `GetMatchMakerInfoCS`；`MarryWnd:onEvent` 收到 `MATCHMAKER_RECOMMEND`，仅 `status==eInMatchmaker` 时发 `UI_OPEN_MARRYMATCH_WND` 打开 `MarryMatchWnd:init(body)`（`MarryWnd.dec:287-295`）；`MarryMatchWnd:init` 直接读 `body.actorUid` 和 `body.info` 构造 `Spouse`（`MarryMatchWnd.dec:538-549,601-617`）。因此推荐失败时 errCode!=OK 且不要带 status=2。
3. **解锁**：`MarryMatchWnd:unlockSpouseInfo` 等收到 `UNLOCKMATEINFO_BACK`（`MarryMatchWnd.dec:522-527,679-690`）；`RunGameState:UnlockMateInfoSC` 仅 errCode==OK 派发该事件，详情用本地请求项；所以 SC 只需 `errCode/errDescription/actorUid`。
4. **提亲→回信**：
   - `SendLoveLetterCS` 由 `MarryMatchWnd:onSure` 的确认框回调发出（`MarryMatchWnd.dec:753-765`）；`onClose` 发 `mateId=0`（`747-749`）。
   - `RunGameState:SendLoveLetterSC`（`RunGameState.dec:1873-1877`）**无论 errCode 是什么**都 `UI_WAITING` 然后派发 `SENDLOVELETTER_BACK`（清等待层、关候选窗）；`MarryMatchWnd:onEvent`（`528-532`）据此关窗。
   - `RunGameState:ReplyLoveLetterSC`（`RunGameState.dec:1880-1885`）若 errCode!=OK 仅 `UI_WAITING`+打印；成功才 `popQueue_:addMsg(POP_MSG_REPLY_LOVELETTER,ret)`（**成功路径不会自己再清等待层**）。
   - 因此本模块顺序：`SendLoveLetterSC(OK)` → `ThingBrushPropsMsgSC(状态)` → `ReplyLoveLetterSC(OK)`；先回明文损耗 SC 清掉模式2等待遮罩，再推情书弹窗，避免成功推 `ReplyLoveLetterSC` 后遗留 `UI_WAITING` 卡屏。`PopQueue:PopReplyLoveLetterMsg:ctor` 调 `marryPart:uniqueLetterMates(data)` 按 `wedding` 去重；`onPop` 派发 `UI_OPEN_LOVELETTER_WND`；`LoveLetterWnd:nextLetter` 遍历 `couples`（`LoveLetterWnd.dec:78-110`）。
5. **婚礼**：`LoveLetterWnd:onClickBlack` 在 `refused==0` 时打开 `WeddingWnd`（`LoveLetterWnd.dec:241-257`）；`WeddingWnd:showActor/showMate` 用 `couple.actorUid` 和完整 `mate`（`age/name/descGroup/perk/descent/highestDescentType/socialStatus`等）显示；选 venue 后 `ChooseWeddingGiftCS`（`WeddingWnd.dec:193-211`）。本模块成功回 `ChooseWeddingGiftSC`，`LoveLetterWnd:onEvent` 收到 `CHOOSEWEDDINGGIFT_BACK` 切婚礼场景（`LoveLetterWnd.dec:57-58,112-115`）。
6. **外族配偶成为真实角色**：若虚拟候选，`ChooseWeddingGiftReq` 先落 `Thing.createActor(kind="family")`，推 `eCreateActorSC(CreateActorMsgSC)` → `eGetDescentCSC(GetDescentSC)` → `eActorPartSC(ADD)`，再回 `ChooseWeddingGiftSC`，然后父/母状态刷帧（`ThingBrushPropsMsgSC`）。依据：`logic/descent.lua:6-16,192-198` 与 `login.lua:159-189`（family actor 登录时按同样三帧补发，否则头像/外观/ThingTable 缺失）。真实存档候选本来就在 `ActorPart`，只需刷状态帧。
7. **出生通知**：`RunGameState:GotChildNoticeSC`→`addMsg(POP_MSG_GOTCHILD)`（`RunGameState.dec:374,2344`）；`NoticeGotChildWnd:setData` 从 `actorPart:getActorByDbID(fatherDbId/motherDbId/childrenDbId)` 取模型，并读 `DESCENT/PERK/CREATURE_PROP_*`（`NoticeGotChildWnd.dec:158-238`）。所以出生必须先发 `CreateActorMsgSC` → `GetDescentSC` → `ActorPartSC(op=ADD)` 让新孩子进入 ThingTable/ActorPart，**最后**发 `GotChildNoticeSC`。登录/重连期间错过的出生帧，由 `M.deliverPending` 在 `catchUp/onHeartbeat/GetMatchMakerInfoCS` 补发一次。
8. **改名**：`NoticeGotChildWnd:onSure/onRandom` 发 `RenameChildCS`（`372-413,354-355`）；`RenameChildSC` 收到非空 name 会写入输入框并关闭窗口（`338-343`），空名会触发客户端继续等或保持；本模块空请求自动给非空随机名。

## 5. 离线规则（均可测试）

### 5.1 角色资格与候选

- 发起角色必须：是 `store.actors` 中的真实角色；存活（排除职业状态 `DIE_YOUNG=3, LAID_OFF=8, LAID_OFF_CLAN=9, DISCARD=10, DEAD=11`）；性别为 `0/1`；年龄 `ageMonths = worldTime - props[ACTOR_PROP_BORN_MONTH]` 在 `[16岁=192月, 60岁=720月]`；`props[ACTOR_PROP_MARRY_STATUS]==0` 且 `spouseUid==0`。
- 候选过滤：与发起人**异性**、存活、16~60 岁、婚姻状态0、spouseUid0、非近亲。
- **真实存档角色优先**：按 uid 升序取 `store.actors` 中所有合格真实角色（含 `kind="role"`/普通角色）。第一个由 `MatchmakerRecommendSC.info` 返回；`M.getCandidates(store,uid)` 可拿全列表（测试/真机调试用）。
- **兜底外族候选**：仅当没有任何合格真实异性（例如存档只有男性/全部已婚/全部未成年），才生成 3 名虚拟外族候选（`mateId = 900000000 + 序号`，18~27岁，属性/血统部件合法、1~2条特质，socialStatus 1~3）。虚拟候选存在 `store.family.suitors[mateId]`，**提亲阶段不写入 `store.actors`**；婚礼 `ChooseWeddingGiftCS` 成功才落成真实 `kind="family"` 配偶并推三帧。
- **近亲判定** `M.isCloseKin(store,a,b)`：自己；直系血亲（不限代数，沿 `fatherUid/motherUid`）；共享父或母的兄弟姐妹；双方 `ancestorsWithin(depth≤3)` 有共同祖先（叔伯姑姨舅与侄甥、堂/表兄弟姐妹、曾祖内共同祖先均拒绝）。`validateCandidate` 在推荐过滤、提亲、完婚、MakeChild 各节点都复验，防止篡改请求绕过 UI。
- **客户端标题过滤注意**：`MarryWnd:initData` 左列表只显示 `not actor:isMarried()` 且 `0 < ACTOR_PROP_TITLE <= titleMax` 的自家角色（`MarryWnd.dec:173-183`）。本模块不改主角称号；真机请选择已有称号的角色，或由 Lead 在合适时机把候选人 `ACTOR_PROP_TITLE` 设为 1（属于既有存档/客户端门槛，不在本模块越权修改）。

### 5.2 次数、情书、婚礼与费用

- **配对额度**：每个世界月 `maxMatches=3`（`store.family.settings.maxMatches` 可覆盖）；`GetMatchMakerInfoSC.leftMateCount = max - used`，新月份自动清零。`RecommendCS` 每次新推荐消耗1；同一角色推荐进行中重复请求幂等不扣。取消（`SendLoveLetterCS mateId=0`）不返还本月额度。
- `waitLetterCount`：服务器尚未回信的情书数；离线默认立即回信，故通常为0（真机 UI 显示 `0/dateNum` 正常）。若把 `M.AUTO_REPLY=false`，则保留 `proposed` 状态计入等待数，需外部再调 `M.pushReply`。
- **费用**：运行时优先用 `ConstConfig:getTitle(actor.props[ACTOR_PROP_TITLE])` 的 `SendLoveLetterCost/UnlockMateInfoCost/ViewAllEntriesCost`；取不到时默认 `send=500, unlock=200, viewAll=300`。婚礼档次费：默认 `giftType<=1` 免费，`giftType>=2` 为 `(giftType-1)*500`；可用 `store.family.settings.giftCosts = {[2]=..., [3]=...}` 精确覆盖（真机若要与 `WeddingGift/LootConfig` 一致，Lead 可在 `M.giftCost` 或 settings 对接，不影响流程）。
- 扣费改 `user.silver` 与 `user.props[USER_PROP_SILVER]` 两处，并推 `ThingBrushPropMsgSC{uid=user.uid,propID=USER_PROP_SILVER,intValue=余款}`。银币不足一律 `eErrNotEnoughSilver(21)` 且不改状态、不扣款、不建情书/孕期/婚姻。
- **推荐状态机**：`unmarried(0)` → 推荐 `inMatchmaker(2)` → 情书成功/回信 `waitChooseWeddingGift(4)` → 完婚：父亲 `married(7)`、母亲 `pregnant(8)` → 生产后母亲 `lactation(9)`。每一步都推 `ThingBrushPropsMsgSC` 更新客户端婚姻属性。
- **情书幂等**：以 `actorUid:mateId` 建 `letterIndex`；重复 `SendLoveLetterCS` 返回原 `SendLoveLetterSC`，不再扣费、不重复推 `ReplyLoveLetterSC`、不新增情书/配偶。`ReplyLoveLetterSC` 的 `WeddingInfo.mate` 为完整 `MateInfo`，`refused=0`、`mateFrom=eFromMatchmaker(1)`、`prestigeType` 保留推荐所选。
- **婚礼幂等**：同一 actor 完婚后重复 `ChooseWeddingGiftCS` 同档次返回 `errCode=OK` 不重复扣费/受孕/结婚；不同档次返回 `eOperationWrong(12)`；未回信/未推荐直接办婚礼返回 `eIneligible(13)`；完婚后已有配偶被拒。
- **自动受孕**：因原客户端 `NoticeMakingBabiesWnd` 不可达，婚礼成功即创建一条 `active` 孕期（`conceivedMonth=now, dueMonth=now+gestationMonths`，默认 `3` 月，可在 `store.family.settings.gestationMonths` 改，写成 9 即原版十月怀胎的9个月口径）。母亲状态置 `ePregnant(8)`。
- **MakeChildCS 兼容**：校验存在/一名男性(1)+一名女性(0)/16~50岁（`MAX_PARENT_AGE_MONTHS=600`）/存活/互为配偶/非近亲/女方无其他活跃孕期；成功新建孕期或同父重复请求幂等返回 OK；`childUid=0` 表示已受孕，实际孩子 id 在出生时通过通知/查询获得。`RecruitMsg_pb.MakeChildSC` 仍由本模块回，旧 `recruit.makeChildReq` 保留给旧单测直接调用；路由层必须把 `logic.marriage` 放在 `logic.recruit` 前面去重（见 §6）。

### 5.3 怀孕推进与生产

- 公开钩子：
  - `M.onTimeAdvanced(store, oldTime, newTime, ctx)`：世界月推进回调；`ctx` 可为 nil（只落库，不推帧，标记 `preg.delivered=false`）。
  - `M.onHeartbeat(store, ctx)` / `M.catchUp(store, ctx)`：心跳/重连补结算。
  - `M.onLogin(store, ctx)`：语义同 `catchUp`，便于登录/首帧后调用。
  - `M.deliverPending(ctx, store)`：只补发已出生未送达的 `CreateActorMsgSC → GetDescentSC → ActorPartSC(ADD) → GotChildNoticeSC`。
- 到月（`dueMonth <= now` 且 `status=="active"`）：创建孩子 actor（`kind="family"`，`bornMonth=dueMonth`）、挂父母关系、父亲 `children`/母亲 `children` 追加、母亲状态 `eLactation(9)`；孕期 `status="delivered"`、`childUid`、`delivered` 标记；重复调用不会二次生产/二次推送。若 `ctx` 存在立即推出生四帧和母亲状态帧；若 `ctx==nil` 则落库待补发。
- 年龄增长：每次时间推进刷新所有 actor 的 `props[ACTOR_PROP_APPEARANCE_AGE]=floor((now-born)/12)` 与 `actor.age`（有变化才推 `ThingBrushPropsMsgSC`）；孩子职业状态为 `BORN(1)`，满16岁（192月）自动转 `WAIT_JOIN(4)` 并推属性帧。客户端自行用 `USER_PROP_TIME` 与 `BORN_MONTH` 算年龄显示，故不依赖每帧重发角色。
- 当前 Lead 已在 `world.lua:446-451` 接入 `M.onTimeAdvanced`（本次读取所见）；心跳 `init.lua` 尚未接 `M.onHeartbeat`，见 §6.3。

### 5.4 血统、属性、特质遗传（`M.inherit(father,mother,rng,opts)` / `M.breed`）

可注入确定性 `rng()`，全部规则在单测中固定验证；`M.breed` 不传 rng 时用 `store.family.rngState` 的 LCG 持久化序列。

1. **属性**：六维 `str/dex/agi/vit/per/wil` 分别
   `child = clamp( floor( ((父+母)/2) * U[0.90,1.10] + 0.5 ) + int[-2,+2], 1, 999 )`。
   `HP_MAX = 40 + vit*6`；`HP=HP_MAX`；派生 `PATK=str*2, PDEF=floor(vit/2), MATK=wil*2, MDEF=floor(wil/2), BATTLE_AGI=agi, WGT_MAX=1000+str*100, PHIT=100+dex*2, MHIT=100+wil*2`，并填入模板所需基础 Prop（`OCCUP=99` 等），与 `recruit.lua` 新角色口径一致。
2. **性别**：`rng()*10000 < father.props[ACTOR_PROP_BORN_MALE_RATE]`（默认5000）→ 男(1)，否则女(0)；率被夹到 0..10000。
3. **血统部件 `descent.partIds/giveWeights`**：取父母双方 `descent.partIds` 与对应权重（缺失用 `Descent.DEFAULT_PARTS` 模板补全），按基因位重组：
   - 有 ≥2 个位时：**第1位强制父源、第2位强制母源，且这两位不参与变异**，确保孩子一定携带父母双方血统外观特征。
   - 其余位：每位 50% 取父/母同位置等位；若触发 `M.MUTATION_RATE=0.05`，从“父母等位池中不同于当前且尚未出现的 part_id”里随机替换一个（没有替代则保留原位），记入 `geneSources="mutated"`、`mutationSlots`。
   - 权重：继承源基因的 `giveWeights`；每位以 `M.WEIGHT_MUTATION_RATE=0.10` 触发权重扰动（乘 `U[0.80,1.20]`，若四舍五入未变则 ±500，最低0），记入 `weightMutatedSlots`。
   - `descentType`：父母双方类型以 50% 概率随机继承；`inheritedFrom={fatherUid,motherUid}`、`geneSources[]`、`mutationSlots[]`、`weightMutatedSlots[]` 持久化。
4. **特质**：父/母 `actor.perks/perk/traits` 并集去重；每条以 `M.TRAIT_INHERIT_RATE=0.60` 继承，最多4条；若父母有特质但随机一条未中，**保底继承父母第一条特质**（避免孩子无家族特质）；另有 `M.TRAIT_MUTATION_RATE=0.05` 概率从离线池 `{101..108}` 新增一条**父母都没有**的特质并标 `traitMutated=true`。可注入 `traitInheritRate=0/1` 等测试。
5. **职业资质**：父/母 `qualifications/qualification/jobs` 并集去重，每条以 `M.QUALIFICATION_INHERIT_RATE=0.70` 继承。
6. **元数据**：孩子 `actor.genetics = {method="mendelian-blend-v1", fatherUid,motherUid,parentStats,statDetails,statRule,maleRate,inheritance={fromFather,fromMother,total,corePaternalSlot,coreMaternalSlot,mutatedSlots,mutatedCount,weightMutatedSlots,weightMutatedCount,traitMutated},inheritedPerks,inheritedQualifications,mutationRate,weightMutationRate}`；`actor.perks`、`actor.qualifications`、`actor.generation=父+1`、`actor.descent` 同步落库。
7. **说明**：特质/资质目前为离线数据字段，不伪造客户端未知的永久 PropID；客户端 `NoticeGotChildWnd` 的完整特性/职业面板若需要配置表内真实 `PerkConfig.statusID`/技能ID，Lead 可在 `M.TRAIT_POOL` 与父母 `perks/qualifications` 映射到真实配置（规则不动）。

### 5.5 家族关系与改名

- 每个新孩子/外族配偶/真实配偶写统一关系字段：`actor.spouseUid`、`actor.fatherUid`、`actor.motherUid`、`actor.children[]`（双向）。`GetActorRelationshipSC.data` 直接由这些字段构造；`fatherIsMate/motherIsMate/mateIsMate` 填 false。
- 改名只允许 `isFamilyChild`：存在父/母且父母互为配偶、自己在父亲 `children` 中；空名随机，去重，>24字节返回 `eErrInvalidStr(3)`，重名返回 `eErrDuplicateChildName(40)`，非亲生返回 `eIneligible(13)`，不存在 `eErrNullObject(4)`。成功更新 `actor.name` 与 `props[PROP_NAME]`，存档持久化；客户端角色列表名称若是缓存旧值，重登/重新进角色页即从服务端新名字重建（`RenameChildSC` 已即时更新弹窗）。

## 6. Lead 集成清单（精确 `init.lua` 片段；子代理未改共享文件）

> 说明：子代理最后一次读取时 `init.lua:343` 已出现 `"logic.marriage"` 在 modules 列表首位，但 `CMD_MODULE` 尚无 3008/3010，且未接心跳；请以下面片段核对最终版本。

### 6.1 `CMD_MODULE`（`logic/init.lua` 的局部表，追加两项）

```lua
    -- 婚配/相亲/情书/婚礼（3008）：MarryMsg_pb
    [3008] = { mod = "MarryMsg_pb", tbl = pbwrap.mod("MarryMsg_pb") },
    -- 家族关系/孩子通知/改名（3010）：ClanMsg_pb
    [3010] = { mod = "ClanMsg_pb", tbl = pbwrap.mod("ClanMsg_pb") },
```

（`pbwrap` 是 `init.lua` 顶部已 require 的局部变量；也可在 `const.lua` 增加 `C.cmd.MARRY`/`C.cmd.CLAN` 后用 `C.cmd.MARRY/C.cmd.CLAN`，本模块自身不依赖这两个新增字段。）

### 6.2 `CLASS_OVERRIDE`

**无需新增条目。** 本模块接线的请求类名都是枚举去 `e` 即得：
`GetMatchMakerInfoCS`(3008/1020)、`MatchmakerRecommendCS`(1001)、`UnlockMateInfoCS`(1003)、`SendLoveLetterCS`(1005)、`ChooseWeddingGiftCS`(1011)、`MakeChildCS`(3004/1004)、`GetActorRelationshipCS`(3010/1103)、`RenameChildCS`(3010/1205) 均在对应 `*_pb` 模块存在同名类。已由 `logic-family.lua` §8 断言。

### 6.3 `ROUTES` 与模块顺序

`logic/marriage.lua` 末尾导出 8 条 `M.ROUTES`（handler 为函数，可直接合并）：

```lua
-- 实际由 require("logic.marriage").ROUTES 自动取得；无需手抄表项：
-- 3008/1020 getInfoReq, 3008/1001 recommendReq, 3008/1003 unlockReq,
-- 3008/1005 sendLoveLetterReq, 3008/1011 chooseWeddingGiftReq,
-- 3004/1004 makeChildReq, 3010/1103 getRelationshipReq, 3010/1205 renameChildReq
```

`init.lua` 的 `modules` 列表必须把 `logic.marriage` 放在 `logic.recruit` **之前**（当前已是）：

```lua
local modules = { "logic.marriage", "logic.social", "logic.recruit", "logic.task" }
```

原因：`logic.recruit` 仍导出旧的 `{3004, 1004, M.makeChildReq, "离线版不开放生育"}`；`init.lua:341-364` 的 `seen` 去重按模块顺序先到先得。把 marriage 放前面，则 `logic.marriage` 的 `MakeChildCS` 路由先进入总表，旧 recruit 路由被 `[ROUTES] 跳过重复路由` 跳过；`logic-recruit.lua` 旧单测直接调用 `recruit.makeChildReq` 仍能看到旧行为，不会冲突。**不要**把 recruit 放在前面，否则生育 RPC 仍返回 `eOperationWrong`。

（可选）保留旧 `logic.recruit` 路由同时把 `recruit.lua` 的旧 `makeChildReq` 标为 deprecated 不删除；或 Lead 之后自行调整旧测试。

### 6.4 时间/心跳钩子

**世界月份推进**（已存在，保留并确认 `ctx` 可能为 nil）：

```lua
-- world.lua:446-451 现有接入（本次读取已看到）
local okM, marriage = pcall(require, "logic.marriage")
if okM and type(marriage) == "table" and type(marriage.onTimeAdvanced) == "function" then
    local okAdv = pcall(marriage.onTimeAdvanced, store, old, new, ctx)
    if not okAdv then print("[FAMILYDBG] onTimeAdvanced 失败: " .. tostring(okAdv)) end
end
```

如果最终版本没有这段，请加在 `world.advanceTime` 里 `castle.onTimeAdvanced` 调用之后、`store_dirty` 之前。

**在线心跳**（建议补在 `init.lua:456-470` 的 `if isHeart then ... battle.tick ... end` 内、`wantFlush` 之前）：

```lua
        -- 婚配/生育：心跳补结算到期怀孕，并补发掉线期间错过的出生通知
        local okM2, marriage = pcall(require, "logic.marriage")
        if okM2 and type(marriage) == "table" and type(marriage.onHeartbeat) == "function" then
            local okH = pcall(marriage.onHeartbeat, ctx.store, ctx)
            if not okH then print("[FAMILYDBG] onHeartbeat 失败: " .. tostring(okH)) end
        end
```

注意：`marriage.onHeartbeat(ctx.store, ctx)` 的 `ctx` 需要能 `respond(cmd,sub,msg)`；`init.handleFrame` 的 `ctx` 有 `respond`吗？`router.dispatchFrames` 给 `ctx` 挂载了 `respond` 吗——`makeCtx` 仅提供 `parse/store_dirty`，`router.dispatch` 内会注入 `respond`（若直接调用 handleFrame 期间由 router 设置）。为保守，在心跳钩子中可用 `pcall`，且 `M.onHeartbeat` 内部 `deliverBirth` 仅检查 `ctx and ctx.respond`；若 router 在此阶段未暴露 respond，则不会推帧但会落库并保留 `delivered=false`，下一次婚配请求 `GetMatchMakerInfoCS` 带 `respond` 时会补发。若 Lead 的 router ctx 使用不同字段，请把 `ctx.respond` 代理成 router 的帧收集函数，或改在 `router.postHook` 中统一调用 `marriage.onHeartbeat(ctx.store, ctx)`。

**登录/重连**：`login.lua` 的 `flushPendingGroups` 已会把 `kind="family"` 的配偶/孩子按 `CreateActorMsgSC→GetDescentSC→ActorPartSC` 补发（`login.lua:159-189`）；无需在登录响应前调用本模块（避免早于 RunGameState 丢帧）。掉线时到月未送达的出生通知，会在下一拍 `onHeartbeat` 或玩家打开婚配界面触发 `GetMatchMakerInfoCS` 的 `catchUp` 时补发 `GotChildNoticeSC`。

### 6.5 建议为 `const.lua`（可选，不必须）

若希望路由/日志引用常量而非字面量，可后续追加 `M.pb.Marry = pbwrap.mod("MarryMsg_pb")`、`M.pb.Clan = pbwrap.mod("ClanMsg_pb")`、`M.cmd.MARRY = 3008`、`M.cmd.CLAN = 3010`、`M.cmd.RECRUIT` 已存在。本模块动态读取 `C.pb.Global.eMarryMsg/eClanMsg` 与 `pbwrap.mod`，不改也可运行（已单测）。

## 7. store 字段（存档 JSON 兼容）

新增顶层 `store.family`（`store_mod.encode/decode` JSON 可往返；解码后用 `Store.load` 或 `store_mod.restoreNumericKeys` 恢复数字键，单测模拟同路径）：

```
store.family = {
  version = 1,
  rngState = <整数 LCG 种子>,
  settings = {
    gestationMonths = 3,          -- 孕期月数；可在存档或初始化前覆盖为任意整数 >=0
    maxMatches = 3,               -- 每个世界月推荐次数
    giftCosts = { [2]=..., ... }  -- 可选，覆盖默认婚礼档次费用
  },
  quota = { month = <世界月>, used = 0, max = 3 },
  repliedCount = <已回信情书累计数>,
  nextIds = { suitor = 0, letter = 0, pregnancy = 0 },
  suitors = { [900000001] = {
      mateId, name, sex, ageMonths, socialStatus, stats{str..wil}, perks{},
      descent{descentType,partIds[],giveWeights[]}, createdAt, source="offline_fallback",
      actorUid = 0 或落成后的真实 uid
  } },
  suitorPools = { [actorUid] = { suitorIds... } },
  recommend = { [actorUid] = {
      actorUid, mateDesc {mateId,isVirtual,name,sex,ageMonths,socialStatus,descentType,partIds[],giveWeights[],perks[],highestDescentType,highestDescentWeight},
      isVirtual, prestigeType, status = "recommended"|"proposed"|"replied"|"cancelled"|"done", month, unlocked = { ["type:id"]=true }
  } },
  letters = { [id] = {
      id, actorUid, mateId, mateFrom=1, refused=0,
      status = "proposed"|"replied"|"married",
      month, replyMonth, rec = <推荐快照>, giftType, marriedMonth, pregnancyId, replied=true
  } },
  letterOrder = { id1, id2, ... },
  letterIndex = { ["actorUid:mateId"] = id },
  pregnancies = { {
      id, fatherUid, motherUid, conceivedMonth, dueMonth, gestationMonths,
      status = "active"|"delivered"|"failed", delivered = true|false,
      childUid, deliveredMonth, error
  } }
}
```

`store.actors[uid]` 新增/使用字段（既有字段保留）：

```
actor.spouseUid, actor.fatherUid, actor.motherUid, actor.children = { childUid... }
actor.perks = { perkId... }, actor.qualifications = { qualId... }
actor.generation = <代数>, actor.bornMonth = <月>, actor.marryStatus
actor.kind = "family"            -- 新孩子/外族配偶：触发 login.flushPendingGroups 登录补发
actor.descent = { descentType, partIds[], giveWeights[],
                  inheritedFrom={fatherUid,motherUid}, geneSources[], mutationSlots[], weightMutatedSlots[], traitMutated }
actor.genetics = { ... }         -- 见 §5.4
actor.props[ACTOR_PROP_MARRY_STATUS], actor.props[ACTOR_PROP_CAREER_STATUS],
actor.props[ACTOR_PROP_BORN_MONTH], actor.props[ACTOR_PROP_APPEARANCE_AGE],
actor.props[CREATURE_PROP_SEX], actor.props[ACTOR_PROP_TITLE], 六维与派生战斗属性
actor.props[PROP_NAME] = 名字（改名时同步）
```

兼容旧存档：首次调用任意 handler / 时间钩子 `ensureState(store)` 懒创建 `store.family`；旧角色无 `spouseUid/fatherUid/...` 时按 0/空处理；`actorOf` 同时支持数字键与 JSON 字符串键。旧存档已有 11 个角色无需迁移全部；若旧角色 `descent.partIds` 缺失，首次被推荐/生育时走 `Descent.ensureActorDescent` 补默认模板。`store.actors` 中旧角色字段 `kind` 若为 `role/descent` 保持不动，本模块只给新建的扩展角色设 `kind="family"`。

## 8. 功能矩阵

| 功能 | 状态 | 证据/说明 |
|---|---|---|
| 婚配窗计数 GetMatchMakerInfo | ✅ 已实现/单测 | `MarryWnd.dec:196-198`；§1 测试左次数3→2、wait0 |
| 相亲推荐 MatchmakerRecommend（真实存档异性优先） | ✅ | `MarryWnd.dec:287-295`；§1 选真实角色“艾琳”；候选过滤 §3 |
| 无真实异性→外族候选→完婚成真实配偶 | ✅ | §4：3名候选、性别/年龄、完婚推 Create/GetDescent/ActorPart |
| 解锁相亲情报/扣费/去重 | ✅ | §1/§3：200银币、不足21、重复不扣 |
| 提亲/情书 SendLoveLetterCS/SC + 扣费 | ✅ | §1：500银币、不足21、返回字段完整、重复幂等 |
| 情书回信/婚礼邀请 ReplyLoveLetterSC 推送 | ✅（离线秒回） | §1/#1；`PopQueue.dec:91-107`、`LoveLetterWnd.dec:241-257` |
| 选择婚礼档次/婚礼扣费/完婚绑定 | ✅ | §1/#4；银不足21、同档幂等、异档拒绝；真实/外族配偶均绑定 |
| 怀孕→月份推进/心跳→生产 | ✅ | §1/#5/#7、§5：due=now+3、未到不生、到月生子只一次、延迟送达补发一次 |
| 新角色加入 ActorPart/GetDescent/CreateActorMsgSC/通知帧正确 | ✅ | §1 帧序断言；`NoticeGotChildWnd.dec:158-238`、`login.lua:159-189` |
| 血统继承 partId/giveWeights 双方特征+变异/权重扰动 | ✅ | §1 孩子含父母双方、§2 固定 rng 验证核心位、变异、权重 |
| 六维遗传合理浮动/边界夹取/HP派生 | ✅ | §1 范围断言、§2 rng0/0.5/0.999及1/999夹取 |
| 特质/职业资质继承+新特质突变保底 | ✅ | §2；默认配置 §1 至少1特质/资质 |
| 孩子成长/年龄增长/16岁成年 | ✅ | §1 t=40 months12 appearance1，16岁转WAIT_JOIN并刷帧 |
| 孩子命名/随机名/重名/长度/权限 | ✅ | §1/#3；§6 重载可改名并二次持久化 |
| 家族关系查询（父/母/配偶/子女） | ✅ | §1/#3/#4/#5/#6；`FamilyPanel.dec:200-236` |
| 存档持久化/重载/重登恢复 | ✅ | §6：encode/decode+restoreNumericKeys；重登继续怀孕→生产；二次重载姓名/关系/血统保持 |
| MakeChildCS 兼容 RPC | ✅（客户端正常 UI 不可达） | §5 合法/非法夫妻/性别/年龄/近亲/幂等/生产；真实可玩走婚礼自动受孕 |
| 领养 | ❌ 未实现 | 未发现可达“领养”协议/窗口；不编造 |
| 情书失败/被拒、备选表白槽、买槽位 | ❌ 未实现 | 已查明 2009-2018 协议字段可用，但离线固定成功、不送不可达请求；见 §2.2 |
| 逃婚/宴会/离婚/解除婚姻 | ❌ 未实现 | 逃婚依赖宴会状态机；未发现直接离婚可达协议；不硬造 |
| 批量相亲/解锁全部 | ❌ 未实现 | 协议号已查清，响应字段未完全核对，本期时间不足 |
| 七夕/约会 SubmitDatingActor | ❌ 未实现 | 协议字段已核清（§2.2），未接活动窗 |
| 真机验证 | ⏳ 待 Lead | 子代理未抢占真机 UI/未重启模拟器；见 §9 |

## 9. 真机验证步骤（Lead）

前置：完成 §6 `CMD_MODULE` 两项、确认 `modules` 顺序、已有世界时间钩子、补心跳钩子；重启离线服务与模拟器由 Lead 负责。建议先跑单测命令 §10。

1. **进入旧存档**：确认 11 个角色加载正常、ActorPart 列表有角色。打开婚配/相亲界面（由城堡/媒婆入口，`MarryWnd`）。预期：不会卡等待层，界面显示“剩余 X 次/回信 0/dateNum”；`GetMatchMakerInfoCS` 返回 `leftMateCount` 递减正常。若左侧角色列表为空，检查候选角色 `ACTOR_PROP_TITLE` 是否 >0 且 ≤ 当前媒婆等级 `titleMax`（客户端硬过滤 `MarryWnd.dec:173-183`）——必要时将合适角色的 title 设为 1 再测。
2. **推荐**：选一个成年未婚自家角色 → 点确定 → `MarryPrestigeWnd` 选一个 prestige → 发 `MatchmakerRecommendCS`。预期：打开 `MarryMatchWnd`，显示推荐对象（若存档有合格异性真实角色应显示其姓名/头像/年龄；若本身全为同性/未成年则显示外族候选）。观察服务端请求解析：`req.actorUid/prestigeType` 非 0（若为0，检查 `CMD_MODULE[3008]` 登记与重启）。
3. **解锁（可选）**：点“换一批/查看下一条”之类触发 `UnlockMateInfoCS`；银币应 -200，界面逐条解锁本地详情。重复点同一项不应再扣费。
4. **提亲**：点确定/提亲，确认弹框 → `SendLoveLetterCS{actorUid,mateId}`。预期：银币 -500（或配置 `ConstTitle.SendLoveLetterCost` 的真实值）；`MarryMatchWnd` 关闭；立即弹出情书结果窗，红字应显示成功（refused=0）；等待遮罩不残留。
5. **婚礼**：在情书成功界面点接受 → 打开 `WeddingWnd`，显示双方头像/姓名。选择婚礼档次（1档免费；若要测扣费可选2档并确保银币≥500），发 `ChooseWeddingGiftCS{actorUid,giftType}`。预期：进婚礼场景并结束；返回角色列表，若为外族候选则新配偶出现在自家角色列表/ActorPart（CreateActorMsgSC→GetDescentSC→ActorPartSC）；主角婚姻属性更新（男方7/女方8，女性角色查看详情可见怀孕标记）。若为真实候选，原角色已在列表中仅状态改变。
6. **怀孕/生产（正常可玩路径）**：进行 3 次世界月份推进（如地图移动/Rest 休息，每次使 `worldTime +1`；若在别的界面使用无 ctx 的推进，掉线期间也可落库）。到第3个月时应该：
   - 若在线请求/心跳钩子带 ctx：收到 `CreateActorMsgSC→GetDescentSC→ActorPartSC(ADD)→GotChildNoticeSC`，客户端自动弹 `NoticeGotChildWnd`，显示父亲/母亲/新生儿头像、血统条与特质。
   - 若心跳钩子未接：推进到月后打开婚配界面（`GetMatchMakerInfoCS` 会 `catchUp` 补发），或移动/任何调用 `M.catchUp(store,ctx)` 的入口；应补弹一次通知。
   - 检查新孩子 uid 出现在自家角色列表；父母 `GetActorRelationshipSC` 返回母亲/父亲/孩子；母亲状态变 `eLactation(9)`。
7. **命名**：在 `NoticeGotChildWnd` 输入名字点确定 → `RenameChildCS/SC` 保存并关窗；随机名按钮也应返回非空随机名并关窗。重名应提示错误（错误码40文案）。
8. **重登/持久化**：等待自动存档或手动触发保存后，重启离线服务并重新进入存档。预期：配偶/孩子仍在角色列表；家庭关系页父母/配偶/子女正确；孩子姓名/血统外观/属性一致；此前孕期若未到月可继续推进，已生产不会重复弹出。
9. **成长**：继续休息/推进世界月，孩子年龄随时间增长；到16岁应从婴儿状态转为可入队（若客户端有年龄/职业状态门槛，观察列表可用性）。
10. **边角**：银币为0时点提亲应弹银币不足且不消耗情书/不改婚姻；客户端重复点/弱网重发同一请求服务端只扣一次（可看服务端日志/存档）。

排查日志建议：本模块不打印冗余日志，但 `init.lua` 会在模块加载时打印 `[ROUTES] 已合并 logic.marriage 路由 8 条` 或跳过提示；若请求 req=nil，优先检查 3008/3010 的 `CMD_MODULE` 与反向类名。`world.lua` 已有 `[FAMILYDBG] onTimeAdvanced 失败` 日志；心跳若加钩子同理会打印 `[FAMILYDBG] onHeartbeat 失败`。

### 9.1 CLIENT / 真机调试命令说明（供 Lead 执行；子代理未执行 adb/未动模拟器）

> 以下为只读日志、单测/冒烟与客户端离线命令通道（`offline_cmd.txt`）的使用说明；`adb` 命令中的设备序列号按当前真机实际情况替换。子代理未执行任何 adb/UI 操作；UI 点击与命令投递由 Lead 执行。客户端自带离线命令通道可调用 `GameApp.controller_` 的婚配方法，但不等于完整 UI 验收，最终仍以真实窗口路径为准。

1. **查看真机离线服务日志（PowerShell + adb，只读）**

```powershell
adb -s emulator-5554 logcat -d -t 3000 |
  Select-String "ROUTES|FAMILYDBG|OFFLINE|recv .*3008|recv .*3010|recv .*3004|recv .*sub=1005|recv .*sub=1011|GOTCHILD"
```

- 启动/加载后应看到 `[ROUTES] 已合并 logic.marriage 路由 8 条` 及 `[ROUTES] 跳过重复路由 logic.recruit 3004/1004`；若没有前者，检查 `modules` 是否包含 `"logic.marriage"`；若没有解析出 `recv 3008/...`，检查 `CMD_MODULE[3008]/[3010]` 是否登记并重启了服务端。
- 真机点击相亲/提亲/婚礼/休息时，在日志里核对客户端发出帧的 cmd/sub 与 §2.1 一致：`3008/1020` 计数、`3008/1001` 推荐、`3008/1003` 解锁、`3008/1005` 情书、`3008/1011` 婚礼；休息推进走 `3001/1065`（`UserRestCSC`）后服务端 `world.advanceTime` → `[FAMILYDBG]` 只在异常时出现。
- 若发生客户端脚本报错，抓 `logcat` 中 `attempt to index`/`lua` 堆栈：重点核对 `Spouse:initPool`/`NoticeGotChildWnd:setData`（见 §11.1）。

2. **仅看某次操作前后的帧（建议每步前清屏或记录时间）**

```powershell
adb -s emulator-5554 logcat -c
# 在模拟器里完成一次“选择角色→推荐→提亲→选婚礼档次”后：
adb -s emulator-5554 logcat -d -t 800 | Select-String "OFFLINE|ROUTES|FAMILYDBG|recv|send"
```

3. **LuaJIT 冒烟（不依赖模拟器，可随时验证模块与回归）**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\手游解包\诸神\离线改造\测试\logic-run.ps1' -Filter family
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\手游解包\诸神\离线改造\测试\logic-run.ps1' -Filter recruit
```

4. **客户端协议依据核对命令（只读参考树，不修改）**

```powershell
# 消息类/枚举权威数值（离线 schema 快照）
python 'E:\手游解包\诸神\离线改造\临时\family\schema_peek.py' MarryMsg_pb SendLoveLetterSC ReplyLoveLetterSC
# 客户端调用入口（decrypted 明文；仅作证据核对）
Select-String -LiteralPath 'E:\手游解包\诸神\诸神皇冠_反汇编\decrypted\assets\src\app\net\GameController.dec' -Pattern 'function GameController:(SendLoveLetterCS|ChooseWeddingGiftCS|GetMatchMakerInfoCS|MakeChildCS)'
```

5. **当前集成快照（2026-12-16 05:13 子代理复查，Lead 已接线）**：`logic/init.lua` 已完成以下接线，子代理未参与修改：
   - `CMD_MODULE` 已登记 3008/3010（`init.lua:19-20,61-63`：`MARRIAGE_MOD = pbwrap.mod("MarryMsg_pb")`、`CLAN_MOD = pbwrap.mod("ClanMsg_pb")`，`[eMarryMsg or 3008]`、`[eClanMsg or 3010]`）。
   - `modules` 首项为 `"logic.marriage"`（`init.lua:367`），排在 `logic.recruit` 之前，旧 recruit 3004/1004 路由被跳过。
   - 心跳已接 `marriage.onHeartbeat`（`init.lua:498-515`）：因 `router.dispatchFrames` 的 `ctx.respond` 不外露，Lead 构造了带 `respond` 的轻量 `proxy`，把补发帧写入 `frames`；仅当 `store.family` 已存在时触发（首次打开婚配/时间推进后建立 `store.family`）。
   - `world.lua:446-451` 已有 `marriage.onTimeAdvanced` 调用。
   - 结论：**服务端动态接入点已全部就绪，可直接进行统一真机验收**；若后续改动上述代码，保留相同语义即可。

### 9.2 CLIENT 命令通道（`offline_cmd.txt` / `lua` 逃逸命令）说明

依据：客户端补丁 [Offline.lua](E:/手游解包/诸神/离线改造/客户端补丁/src/offline/Offline.lua) 第 856、1029-1140 行（`Offline:installCmdChannel`，每秒轮询 `cc.FileUtils:getWritablePath() .. "offline_cmd.txt"`，读到后逐行派发并删文件）；架构文档 §14.4。该通道**已随离线包存在**，不是本模块新增，本模块也未修改客户端补丁。

- **路径**：真机日志启动时会打印 `CMD| 命令通道已启动，投递文件: <writablePath>offline_cmd.txt`；按架构文档为 `/data/user/0/com.lms.knight/files/offline_cmd.txt`（若包名/路径不同以 `logcat` 打印的 `CMD| 命令通道已启动` 为准）。
- **投递单行命令（PowerShell 示例，外层双引号、内层单引号不可省）**：

```powershell
adb -s emulator-5554 shell "echo 'enter' > /data/user/0/com.lms.knight/files/offline_cmd.txt"
```

- **已支持的基础命令**（`Offline.lua:1044-1132`）：`click <pointId>`、`clickmap <pointId> <trig>`、`points`、`city`、`res`、`keys`、`enter`，以及通用逃逸 `lua <Lua代码>`（客户端引擎 Lua 5.4，源码用 `load`/`loadstring` 现场求值并打印 `CMD| lua ok=... ret=...`；语法错误打印 `CMD| lua 语法错误`）。
- **CLIENT 命令验证婚配/家族（在已进入主界面/RunGameState 后使用；每条独立投递，避免双引号/分号转义）**：

```powershell
# 1) 请求婚配窗计数（走真实网络层；打开婚配窗会自动发，这里可主动触发）
adb -s emulator-5554 shell "echo 'lua GameApp.controller_:GetMatchMakerInfoCS()' > /data/user/0/com.lms.knight/files/offline_cmd.txt"
# 2) 打印用户银币
adb -s emulator-5554 shell "echo 'lua print(GameApp.user_:getProp(ThingPropID.USER_PROP_SILVER))' > /data/user/0/com.lms.knight/files/offline_cmd.txt"
# 3) 请求某个角色的家族关系（把 2 换成真实 actor uid；会触发 GetActorRelationshipCS）
adb -s emulator-5554 shell "echo 'lua GameApp.controller_:GetActorRelationshipCS(2)' > /data/user/0/com.lms.knight/files/offline_cmd.txt"
# 4) 兼容 RPC：直接让客户端发 MakeChildCS（把 2/3 换成真实合法夫妻 uid）
adb -s emulator-5554 shell "echo 'lua GameApp.controller_:MakeChildCS(2,3)' > /data/user/0/com.lms.knight/files/offline_cmd.txt"
```

  - 第 4 条只用于验证 `MakeChildCS/SC` 兼容链路：客户端 `RunGameState:MakeChildSC` 处理已被官方注释（`RunGameState.dec:1630`），**不会弹生育窗口**；成功受孕后需推进 3 个世界月（或服务端 `onTimeAdvanced/onHeartbeat`）才会收到 `CreateActorMsgSC/GetDescentSC/ActorPartSC/GotChildNoticeSC` 并弹 `NoticeGotChildWnd`。正常玩家可玩路径仍是婚礼成功后自动受孕，不需要此命令。
  - 复杂 Lua（含单引号/双引号、中文、分号）容易在 adb shell 引号层被截断；排查时优先用上面简单的单方法调用 + `logcat` 的 `CMD| lua ok=...` 输出。不建议用 `lua` 命令直接改存档/绕过协议来替代真机验收。
  - 若希望从 CLIENT 侧看到“手动生育”按钮，需要 Lead 修改客户端补丁恢复 `NoticeMakingBabiesWnd` 入口（或新增自定义按钮调用 `GameApp.controller_:MakeChildCS`）；本模块服务端已兼容，不改客户端。

## 10. 单测命令与结果

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\手游解包\诸神\离线改造\测试\logic-run.ps1' -Filter family
```

- 实际使用 LuaJIT 2.1（`LuaJIT 2.1.1720049189`）。
- 最新结果：**`RESULT logic-family: 260 passed, 0 failed`；`PASS logic-family.lua (exit=0)`；`ALL PASS: 1 script(s)`**。
- 覆盖 8 节：1 正常全流程（推荐/解锁/情书/回信/婚礼/怀孕/出生/成长/关系/改名）；2 遗传规则（均值、上下界、双方 descent、核心位保护、变异/权重、特质/资质、夹取、边界）；3 非法输入（银币不足、未成年/超龄/已婚/性别非法/同性/近亲、未推荐、额度耗尽、gift非法、重复/幂等）；4 虚拟外族候选兜底与角色帧；5 MakeChildCS 合法/非法/重复/生产；6 持久化/重载/重登/二次往返；7 掉线延迟送达/心跳补发一次；8 ROUTES/协议常量/消息类/无需 CLASS_OVERRIDE。
- 未修改旧测试；旧 `logic-recruit.lua` 仍直接调用旧 `recruit.makeChildReq`（不经过路由）所以其旧断言不受本模块影响。Lead 合完 `init.lua` 后建议全量跑 `logic-run.ps1`（会同时验证旧套件）。

## 11. 已知限制/待 Lead 决定

1. **未做真机验证**：子代理仅完成 LuaJIT 单测与静态客户端依据核对；真机上的 `Spouse:initPool`、`PopReplyLoveLetterSC` 弹窗时序、`NoticeGotChildWnd` 对 `descGroup` 空容器与 `perks` 真实配置的容忍度需 Lead 实机确认（见 §9）。若真机报错，最可能点是 `MateInfo.descGroup` 为空或 `perk/qualifications` 使用了离线占位 id；可按 §2.1 注/§5.4.7 用客户端真实配置映射，不改变状态机。
2. **MakeChildCS 冲突**：`init.lua` 必须保持 `logic.marriage` 在 `logic.recruit` 前，否则旧路由抢先，生育 RPC 返回旧错误。已由 Lead 的 modules 列表顺序处理；旧 `recruit.lua` 函数未删。
3. **情书秒回**：原版可能有等待月份/回信队列；离线为保证单机可玩，`M.AUTO_REPLY=true` 在同一请求内回信成功。如需“写情书→次月收回复”，把 `M.AUTO_REPLY=false` 并在 `onTimeAdvanced` 中对自己的情书调 `M.pushReply(ctx,store,letter)`（当前未实现自动延迟投递，仅保留 `pushReply` 公开方法）。
4. **无真实异性时**外族候选 `MateInfo` 来自离线生成模板（部件取 `Descent.DEFAULT_PARTS` 的合法 part_id），不是存档已有角色；这是有意兜底，真实候选永远优先。
5. **婚礼费默认表**可能与客户端 `WeddingGift` 显示的 LootConfig 不一致（服务端扣费以本模块 settings/默认为准；客户端选 venue 前只检查/显示自身配置，不校验服务端，若服务端默认扣费高于客户端显示可能让玩家少银币）。Lead 上线前可按真实 `WeddingGift`/`LootConfig` 调整 `store.family.settings.giftCosts` 或 `M.giftCost`。
6. **可选协议未做**：见 §2.2/§8。领养、逃离婚姻、离婚、批量相亲、备选表白槽未实现，不编造字段。
7. **RNG 可复现**：出生默认 LCG 状态存 `store.family.rngState`，读档后序列延续；若 Lead 希望固定测试种子可在初始化后设 `store.family.rngState`。单测对 `M.inherit` 注入显式 rng，不依赖全局 `math.random`。
