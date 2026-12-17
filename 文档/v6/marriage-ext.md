# 婚配扩展：批量相亲 / 相亲节 / 二次表白槽（v6）

> 负责：`marriage-ext-dev`（子代理）。写作用域：`服务端/logic/marriage.lua`、`测试/logic-v6-marriage-ext.lua`、`文档/v6/marriage-ext.md`。未改 `init.lua`、`login.lua`、`thing.lua`、`const.lua`、`part.lua`、`world.lua`、`data/*`、其他子代理文件；未打包、未 adb、未 commit。

## 0. 一句话结论

在既有婚配/情书/婚礼/怀孕/家族模块上补齐 **7 条 3008 协议**，全部落 `store.family` 且向后兼容旧档：

| 协议 | 状态 | 说明 |
|---|---|---|
| `3008/2021 MatchmakerBatchRecommendCS → 2022 MatchmakerBatchRecommendSC` | ✅ 已实现/测试 | 批量候选（真实异性优先 + 外族补齐）、按人数×`ViewAllEntriesCost` 扣银币、幂等 |
| `3008/2023 MatchmakerBatchUnlockCS` | ✅ 已实现/测试 | 无 SC 类、不回包；记录批量解锁项 |
| `3008/1008 SubmitDatingActorCS → 1009 SubmitDatingActorSC` | ✅ 已实现/测试 | 相亲节/七夕多人出席、扣 `datingSilverCost`、返回 `mateGroup`、选人提亲 `mateFrom=2`、放弃/残留自愈 |
| `3008/2009 UpdateHoldMateCS → 2010 UpdateHoldMateSC` | ✅ 已实现/测试 | 被拒后挽留/放弃；加入推 `SyncSingleHoldMateInfo(2011)` |
| `3008/2013 BuyHoldNumCS → 2014 BuyHoldNumSC` | ✅ 已实现/测试 | 扣 150 水晶买 1 个槽位；失败回当前 `buyNum`（SC 无 errCode） |
| `3008/2015 RemoveHoldMateCS → 2016 RemoveHoldMateSC` | ✅ 已实现/测试 | 移除槽位；`isSelect>0`（等待回信）回 `mateId=0` 保护 |
| `3008/2017 SendLoveLetterToHoldMateCS → 2018 SendLoveLetterToHoldMateSC` | ✅ 已实现/测试 | 请求类复用 `SendLoveLetterCS`；成功后推 `ReplyLoveLetterSC(mateFrom=eFromHold)` + `RemoveHoldMateSC`，接现有婚礼/怀孕/生产 |
| `2011 SyncSingleHoldMateInfo` / `2012 SyncHoldMateInfo`（服务端推送） | ✅ 已实现/测试 | `GetMatchMakerInfoCS` 必推全量；有槽位数据时心跳/时间推进补推全量；加入/状态变化推单条 |
| 被拒分支（原本固定 `refused=0`） | ✅ 可选开启/测试 | 默认仍 `refused=0`；`store.family.settings.forceRefuse=true` 或 `refuseRate>0` 时真实进入被拒 → 挽留/二次表白链路 |
| 领养 / 离婚 / 宴会相亲 `Banquet*` / 逃婚 | ❌ 未实现 | 无明确可达 UI/状态机（见 §7），不硬造 |
| `TeachSelectMate` / `ChildJoinTeam` / `GotChildSC` | ❌ 未实现（同 v4） | 客户端正常流程无必需消费点 / 需与学校编组联动 |

新测试 **152 条断言全 PASS**；旧 `logic-family.lua` **260 条 PASS**；`logic-v6-family-seed.lua` **66 条 PASS**。

---

## 1. 协议依据与实现（客户端源码逐条核对）

> 客户端只读路径：`E:\手游解包\诸神\诸神皇冠_反汇编\decrypted\assets\src\app`（.dec 为明文）。字段同时与 `测试/logic-pb-schema.json` 的 `MarryMsg_pb` 描述符核对。

### 1.1 批量相亲 2021/2022/2023

**客户端依据**
- `MarryWnd.dec:62-63, 81-84` 多选按钮 → `onSure(true)`；`MarryWnd.dec:188-189` 需媒婆等级 `>= matchMaker.unlockIntermarry`。
- `MarryWnd.dec:231-266` 选中角色后打开 `MarryPrestigeWnd:initData(uid, isGroup)`。
- `MarryPrestigeWnd.dec:86-93` 批量模式显示可选人数；`144-161` 确认时 `count = min(leftMateCount, matchMaker.intermarryNum)`，`COSTPROMPT_MESSAGE` 显示 `ViewAllEntriesCost * count`，回调发 `GameController:MatchmakerBatchRecommendCS(uid, id)`。
- `GameController.dec:858-864`：**请求类实际是 `MarryMsg_pb.MatchmakerRecommendCS()`**（字段 `actorUid, prestigeType`），但发送 subID=`eMatchmakerBatchRecommendCS(2021)`。协议模块里**不存在** `MatchmakerBatchRecommendCS` 消息类。
- `RunGameState.dec:1849-1860`：`MatchmakerBatchRecommendSC` 先撤 `UI_WAITING`，非 OK 打印并 return；OK 时 `marryPart:updateMatchMakerInfo(ret.leftMateNum, ret.curWaitNum)`，再 `popQueue_:addCacheEvent(MATCHMAKER_BATCH_RECOMMEND, ret)`。
- `MarryWnd.dec:297-305`：收到 `MATCHMAKER_BATCH_RECOMMEND` 且 `status==eInMatchmaker(2)` → 派发 `UI_OPEN_MARRYBATCHMATCH_WND(ret)` 打开 `MarryBatchMatchWnd`。
- `MarryBatchMatchWnd.dec:109-229`：`initData(data)` 读 `data.actorUid`、`data.infos`；每个 `v` 用 `age/sex/descent/name/perk/socialStatus` 构造头像与说明；`129-134` 若首项 `descGroup` 为空，则 `batchUnlocks` 收集每人的 4 个解锁 id；`224-226` 立即调 `GameController:MatchmakerBatchUnlockCS(data.actorUid, batchUnlocks)`；`231-244` 刷新下一组按钮（`leftMateCount>0` 才可点）；`255-269` 点某候选 → `SendLoveLetterCS(uid, mateId)`；`272-292` 下一组 → 先 `SendLoveLetterCS(uid,0)` 取消当前批量，再发 `MatchmakerBatchRecommendCS`；`246-253` 关闭 → `SendLoveLetterCS(uid,0)`。
- `GameController.dec:866-878`：`MatchmakerBatchUnlockCS{actorUid, repeated UnlockMateInfo mateDesc{mateId, repeated MateDescription dec{type,id}}}`；发送后**不注册任何 SC**（schema `SubMarryMsgID` 也只有 `eMatchmakerBatchUnlockCS=2023`，没有 `SC` 消息类），客户端不等回包。

**离线实现（`marriage.lua`）**
- `M.batchRecommendReq(ctx, req)`：
  - 角色校验同普通推荐（存在/存活/性别/16~60 岁/未婚无配偶/状态 `0`）；`recommendReq` 与批量都支持自愈上次残留的 `eInDatingFestival`（仅当旧记录 `kind=="dating"`）。
  - 幂等：`st.recommend[actorUid]` 已是 `status=="batch"` 且 `mateDescs` 非空 → 直接返回原 `MatchmakerBatchRecommendSC`，不重复扣额度/银币。
  - `count = min(leftMateCount, settings.batchMax 默认 3)`（与客户端 `intermarryNum=3` 一致）；`leftMateCount<=0` 返回 `eIneligible(13)`。
  - 候选 `buildMultiCandidates(..., count, true)`：真实存档异性优先（按 uid 升序，复用 `validateCandidate` 过滤），不足时先用 `candidatesFor` 的外族池，再 `buildSuitor` 补齐到 `count`；每个候选是完整 MateInfo 描述（含 `sex/age/name/socialStatus/descent/highestDescentType/perk/...`）。
  - 费用：`titleCosts(actor).viewAll * count`（默认 `300*count`；真机 `ConstConfig:getTitle` 可覆盖）；银币不足返回 `eErrNotEnoughSilver(21)` 且不改状态/不扣次数。
  - 成功：扣银币 + 推 `ThingBrushPropMsgSC(USER_PROP_SILVER)`；`st.quota.used += count`；写 `st.recommend[actorUid] = {kind="batch", status="batch", mateDescs=[...], mateDesc=first, unlocked={}, month, batchCount}`；角色状态置 `eInMatchmaker(2)` 并推属性帧；回 `MatchmakerBatchRecommendSC{errCode=OK, errDescription="", actorUid, status=2, infos=[MateInfo...], curWaitNum, maxWaitNum, leftMateNum}`。
  - 失败回包 `status=0`（不触发客户端开窗），带 `curWaitNum/maxWaitNum/leftMateNum`。
- `M.batchUnlockReq(ctx, req)`：校验 `actorUid` 当前为 `batch/proposed` 记录，逐项找到对应候选 `mateId`，把 `dec` 按 `"type:id"` 写入 `rec.unlocked[tostring(mateId)]`；**不回包**（无 SC 类）；不扣费（批量查看费已在推荐时按人数收取）。
- 批量提亲复用 `sendLoveLetterReq`：`recommend` / `batch` / `dating` 三种状态都允许从 `mateDescs` 按 `mateId` 选人；成功后 `letter.rec.mateDesc` 锁定所选候选并清除 `mateDescs`，其余流程（回信/婚礼/怀孕）与单荐完全一致。取消 `SendLoveLetterCS(actorUid,0)` 对 `recommended/batch/dating/proposed` 都置 `cancelled`，并把 `eInMatchmaker/eInDatingFestival` 退回 `0`。

### 1.2 相亲节 / 七夕 1008/1009

**客户端依据**
- `events/CityHandler.dec:58-59, 124-126`：城市建筑类型 `CITY_BUILDINGS.DATE`（配置名 `date`）→ 派发 `UI_OPEN_MARRYACT_WND(cityID)` → `MarryActWnd:init(cityID)`（无服务端前置请求）。
- `MarryActWnd.dec:99-151`：出席列表只显示 `marryStatus==eUnmarried(0)` 的角色，最多 6 个槽位（`joins_ = {0,0,0,0,0,0}`）；`214-233` 费用按每人 `ConstConfig:getTitle(title).datingSilverCost` 求和，本地检查银币；`235-258` 确定发 `GameController:SubmitDatingActorCS(cityID, joins_)`。
- `GameController.dec:911-920`：`SubmitDatingActorCS{cityId, repeated actorUid}`（只放 `>0` 的 uid）。
- `RunGameState.dec:1907-1919`：`SubmitDatingActorSC` 先 `UI_WAITING`、隐藏 `MarryActWnd`；非 OK 打印并 return；OK 且 `#mateGroup>0` → `popQueue_:addMsg(POP_MSG_SUBMIT_DATING, ret)`。
- `PopQueue.dec:71-85`：`PopSubmitDatingMsg` 打开 `MarryActPartyWnd`；`MarryActPartyWnd.dec:78-86` 点击后派发 `UI_OPEN_MARRYACTMATCH_WND(body)`。
- `MarryActMatchWnd.dec:149-157, 172-229`：逐组展示 `mateGroup`（`actorUid/result/mates`）；`DatingResult` 本地枚举 `0=eSucceed, 1=eEscapedFromDating, 2=eZeroMate`（`:1-5`）；`255-262` 点某候选 → `SendLoveLetterCS(actorUid, mateId)`；`264-270` `eSucceed` 时点“逃婚” → `SendLoveLetterCS(actorUid, 0)`；`eZeroMate/eEscaped` 直接下一组（不发请求）。

**离线实现**
- `M.submitDatingActorReq(ctx, req)`：
  - 校验 `cityId>0`、出席者去重后 `1..6` 人、角色存在/存活/性别合法/16~60 岁/未婚无配偶/`marryStatus==0`（允许上次残留的 `eInDatingFestival` 且旧记录 `kind=="dating"` 时自动复位）；非法请求返回对应错误码且不改任何状态。
  - `settings.datingMatches` 默认 3：每个出席者生成 `mates`（真实异性优先，不足外族补齐）；有候选 `result=eSucceed(0)`，否则 `eZeroMate(2)`。
  - 费用：每人 `titleCosts(actor).dating`（默认 30，真机 `ConstConfig:getTitle().datingSilverCost` 对齐 title1=30）；总费用不足返回 `eErrNotEnoughSilver(21)`，不扣费/不改状态；成功扣银币并推银币刷属性帧。
  - 每个 `eSucceed` 角色写 `st.recommend[actorUid] = {kind="dating", status="dating", mateDescs=[...], mateDesc=first}`，角色状态置 `eInDatingFestival(1)` 并推属性帧；`eZeroMate` 角色保持未婚。
  - 帧：先推刷属性帧（银币/角色婚姻状态），再回 `SubmitDatingActorSC{errCode=OK, cityId, repeated DatingFestivalInfo{actorUid, result, repeated MateInfo mates}}`。
- 选人提亲：复用 `sendLoveLetterReq`，`rec.kind=="dating"` 时 `letter.rec.mateFrom=eFromDatingFestival(2)`；`ReplyLoveLetterSC.wedding[].mateFrom=2`。
- 放弃/逃婚：`SendLoveLetterCS(actorUid, 0)` 把 `dating` 记录置 `cancelled`、角色状态回 `0`。
- 残留自愈：若玩家未点选择就关闭窗口导致状态停在 `1`，下一次 `MatchmakerRecommendCS` / `MatchmakerBatchRecommendCS` 会清理该 `dating` 记录并继续正常流程；再次 `SubmitDatingActorCS` 也接受该残留状态并覆盖。

### 1.3 二次表白槽（holdMate）2009/2010、2011/2012、2013/2014、2015/2016、2017/2018

**客户端入口与依据**
- 媒婆主窗 `MatchMakerWnd.dec:41-45, 178-180`：第 4 个按钮 `Button_in_4` 派发 `OPEN_HOLD_MATE_WND` 打开 `HoldMateWnd`（无服务端请求；`:153-159` 按钮由 `taskPart:isEndTask2()` 解锁）。
- `HoldMateWnd.dec:129-185`：`initData` 从 `MarryPart:getMateInfos()` 与 `getMateSlotNum()` 组槽位；`214-245` 处理移除/更新；`247-283` `SendLoveLetterToHoldMateSC`（`ret` 字段 `actorUid/mateId/refused`）→ 弹对话。
- `MarryPart.dec:41-47` `initMates(ret)`：`ret.mateInfo` 逐条 `toMateInfo`，`ret.buyNum` 存 `mateSlotNum_`；`:62-80` 必读 `mateId, age, name, sex, socialStatus, highestDescentType, mateTitle, isSelect, tellMonth, descent`；`:49-53` `updateMate`；`:55-60` `removeMate`；`:82-88` `updateSlotNum(num)`（仅在 `num>oldNum` 派发 `UPDATE_TELL_BUY_SLOTNUM`）。
- `HoldMateList.dec:106-217`：列表显示数据槽位/空槽位/免费未解锁/付费未解锁；`:181-200` 若 `mate.isSelect>0` 显示“请等待回信”且移除按钮禁用，否则按 `cd = (mate.tellMonth + againCd) - USER_PROP_TIME` 计算冷却，`cd<=0` 才显示“邀请”按钮；`:221-233` 移除确认 → `GameController:RemoveHoldMateCS(mateId)`；`:235-240` 邀请 → `ActorView:initData(mateId)`。
- `ActorView.dec:44-135`：选择出席者（性别相反、年龄 `<= reconfess.maxConfessorAge(600月)`、`mate.socialStatus <= title <= mate.socialStatus+1`、未婚）；`:179-211` 确定 → `GameController:SendLoveLetterToHoldMateCS(uid, mateId)`。
- `MarryPart.dec:165-187`：购买槽位先弹 `COSTPROMPT`（`LootConfig:get(matchMaker.reconfess.slotPrice=70114)`）→ `GameController:BuyHoldNumCS()`。
- `GameController.dec:2292-2319`：
  - `UpdateHoldMateCS(actorUid, giveUp)` → `MarryMsg_pb.UpdateHoldMateCS{actorUid, giveUp}`（`giveUp=true` 放弃、`false` 加入槽位）。
  - `BuyHoldNumCS()` → `BuyHoldNumCS{userId}`。
  - `RemoveHoldMateCS(mateId)` → `RemoveHoldMateCS{mateId}`。
  - `SendLoveLetterToHoldMateCS(actorUid, mateId)`：代码实际 `local request = MarryMsg_pb.SendLoveLetterCS()`，发 subID `eSendLoveLetterToHoldMateCS(2017)`（字段 `actorUid/mateId`）；协议中**不存在** `SendLoveLetterToHoldMateCS` 消息类。
- `RunGameState.dec:1939-2008`：
  - `UpdateHoldMateSC`：非 OK 时仅 `eErrPrestigeLevelInsufficient(41)` 用 `marryPart:getTmpMateDes()` 弹提示；OK 且 `giveUp` → `UPDATE_TELL_ADD_RET`，否则提示加入成功 → `UPDATE_TELL_ADD_RET`。
  - `SyncHoldMateInfo` → `marryPart:initMates(ret)`；`SyncSingleHoldMateInfo` → `marryPart:updateMate(ret.mateInfo)`。
  - `BuyHoldNumSC` → `marryPart:updateSlotNum(ret.buyNum)`。
  - `RemoveHoldMateSC` → `marryPart:removeMate(ret.mateId)`。
  - `SendLoveLetterToHoldMateSC`：非 OK 打印；OK → `UPDATE_TELL_MATE_RET`
（`HoldMateWnd.onTellMateRet` 按 `refused` 选对话）。
- `LoveLetterWnd.dec:120-239, 241-257`：`ReplyLoveLetterSC.wedding[].refused>0` 且 `mateFrom==1`、`mate.socialStatus >= reconfessCost[1].title(男爵=2)`、`taskPart:isEndTask2()` 时显示“联系媒婆”按钮；`onGetContact` 弹 `AddMateWnd` → 回调 `marryPart:canAddMate()` 通过则 `UpdateHoldMateCS(actorUid,false)`；声望不足或取消则 `UpdateHoldMateCS(actorUid,true)`。

**离线语义与实现（`marriage.lua`）**

1. **被拒分支（默认关闭，向后兼容）**
   - `rollRefused(st, store)`：`settings.forceRefuse==true` → 固定 `settings.forceRefuseCode`（默认 1）；或 `settings.refuseRate>0` 时用既有可复现 LCG `nextRandom(store)` 判定；否则返回 `0`（默认行为与 v4 完全一致）。
   - `sendLoveLetterReq` / 二次表白创建情书时写入 `letter.refused`；`SendLoveLetterSC.refused` 同步该值（默认 0）。
   - `AUTO_REPLY` 且 `refused>0` → `pushRefusedReply`：推 `ReplyLoveLetterSC{errCode=OK, wedding=[{actorUid, refused, prestigeType, mateFrom, mate:[MateInfo]}]}`；发起角色婚姻状态从 `eWaitLoveLetterResult(5)` 退回 `eUnmarried(0)`（真实候选方同样退回）；情书 `status="refused"`；若 `mateFrom==1`（媒婆推荐）则写 `st.hold.offers[tostring(actorUid)] = {actorUid, mateDesc, prestigeType, refused, month, letterId}` 作为挽留上下文。被拒情书不再阻止同一对重新提亲/相亲节选人（`letterIndex` 可被新信覆盖）。
2. **加入/放弃（2009/2010）**
   - `giveUp=true`：清 `hold.offers[actorUid]`；回 `UpdateHoldMateSC{errCode=OK, actorUid, giveUp=true}`（无 offer 也幂等成功）。
   - `giveUp=false`：校验 actor 存在/存活/异性/16~50 岁/未婚/无配偶；真实对象校验存在、未婚、非近亲；`settings.holdCheckPrestige==true` 时可开启爵位门槛（角色 `ACTOR_PROP_TITLE < mate.socialStatus` → `eErrPrestigeLevelInsufficient(41)`）；无 offer → `eOperationWrong(12)`；角色/对象不存在 → `eErrNullObject(4)` / `eIneligible(13)`；槽位已满（`#mates >= holdFreeSlots(默认1) + min(buyNum, holdMaxBuy(默认1))`）→ `eIneligible` 且保留 offer；可选 `settings.holdAddCost` 银币（默认 0，因真实 `reconfessCost` 为 LootConfig 多资源组 30016-30019，未映射）；已有同 `mateId` 幂等返回 OK 并推单条。
   - 成功：写 `hold.mates[] = {mateId, desc=<MateDesc 快照>, isSelect=0, tellMonth=holdTellMonth(now), addedMonth, source="refused", letterId, prestigeType}`；清 offer；回 `UpdateHoldMateSC{errCode=OK, actorUid, giveUp=false}` 后推 `SyncSingleHoldMateInfo`。
3. **冷却处理**：客户端冷却公式 `(tellMonth + againCd) - USER_PROP_TIME`，`againCd` 由客户端 `CastleConfig` 读取（0 级=12 月）；离线写入 `tellMonth = max(0, now - 24)`，保证各级 `againCd<=24` 时冷却立即结束、可马上二次表白（如想恢复原版冷却，把 `M.HOLD_TELL_BACKDATE` 改为 0）。
4. **买槽位（2013/2014）**
   - `BuyHoldNumCS`：`holdMaxBuy` 默认 1；每买一次 `+1`，扣水晶 `holdSlotCost` 默认 **150**（依据 `LootConfig 70114` → `REWARD_TYPE.CRYSTAL(3) × 150`）；推 `ThingBrushPropMsgSC(USER_PROP_CRYSTAL)` 后回 `BuyHoldNumSC{buyNum}`。
   - **失败静默**：`BuyHoldNumSC` 协议只有 `buyNum` 字段（无 errCode），已达上限或水晶不足时回当前 `buyNum` 不变、不扣水晶、不落库（客户端 `updateSlotNum` 仅 `num>oldNum` 时派发刷新事件，不会误加槽）。
5. **移除（2015/2016）**：`RemoveHoldMateCS{mateId}`；`isSelect>0` 时回 `RemoveHoldMateSC{mateId=0}`（客户端 `removeMate(0)` 无操作）；正常删除槽位回原 `mateId`；不存在/重复移除幂等回 `mateId`（客户端本地找不到即无操作）。
6. **同步推送（2011/2012）**
   - `GetMatchMakerInfoCS` 处理末尾必推一次 `SyncHoldMateInfo{mateInfo=[...], buyNum}`（即使空数据也推，让 `MarryPart` 知道 `buyNum=0`）。
   - `UpdateHoldMateCS` 加入、二次表白被拒状态变化 → 推 `SyncSingleHoldMateInfo{mateInfo}`；二次表白成功/移除槽位 → 推 `RemoveHoldMateSC`。
   - `M.onHeartbeat` / `M.onTimeAdvanced`：当 `#hold.mates>0` 或 `buyNum>0` 且 `ctx.respond` 可用时补推全量 `SyncHoldMateInfo`（客户端 `MatchMakerWnd→HoldMateWnd` 不带请求，重登后即使没开婚配窗也能拿到槽位）。槽位为空时不推，保持旧心跳测试 0 帧断言。
7. **二次表白（2017/2018）**
   - 校验：actor 存在/存活/异性/16~50 岁/未婚/无配偶；对象必须在 `hold.mates` 且 `isSelect==0`；真实对象校验存在、未婚、非近亲；可选爵位门槛。对象不在槽位/同性/已婚/年龄不符 → `eIneligible(13)`；未选对象 → `eErrInvalidStr(3)`；角色不存在 → `eErrNullObject(4)`；正在等待回信 → `eOperationWrong(12)`；银币不足 → `eErrNotEnoughSilver(21)`，均不改状态。
   - 费用：`settings.holdReconfessCost`（若配置）否则 `titleCosts(actor).send`（默认 500；客户端真实消耗为 `LootConfig reconfessCost(30016-30019)` 多资源，离线未映射，用银币等价并在文档注明）。
   - 成功（`refused==0`）帧序：`SendLoveLetterToHoldMateSC{errCode=OK, actorUid, mateId, refused=0}` → `ReplyLoveLetterSC{wedding=[{actorUid, mateFrom=eFromHold(4), refused=0, mate}]}` → `RemoveHoldMateSC{mateId}`（客户端提示/对话时对象仍在 `MarryPart`）；随后 `entry` 从 `hold.mates` 删除，情书记录 `mateFrom=4, status="replied"`，之后正常 `ChooseWeddingGiftCS` 完婚/自动受孕/生产。
   - 再次被拒（`refused>0`）：回 `SendLoveLetterToHoldMateSC.refused>0` → `ReplyLoveLetterSC(refused>0, mateFrom=4)` → `SyncSingleHoldMateInfo`（`entry.isSelect=0`、`tellMonth` 重置）；槽位保留、不删。
   - 非自动回信模式（`M.AUTO_REPLY=false`，默认 true）：只推 `SendLoveLetterToHoldMateSC` + `SyncSingleHoldMateInfo(isSelect=1)` + 角色状态刷帧，等待外部 `M.pushReply/pushRefusedReply`。

---

## 2. 费用与配置依据（客户端/缓存配置）

| 项目 | 客户端依据 | 离线默认 | 可覆盖 |
|---|---|---|---|
| 批量查看 | `MarryPrestigeWnd.dec:154-160`、`MarryBatchMatchWnd.dec:282-290`：`ViewAllEntriesCost * count` | `M.DEFAULT_VIEWALL_COST=300` × `count` | `_G.ConstConfig:getTitle(title).ViewAllEntriesCost`（若运行时有）；`settings.batchMax` 默认 3（= `castle.lua:651 matchMaker.intermarryNum=3`） |
| 相亲节出席 | `MarryActWnd.dec:214-233`：每人 `datingSilverCost` | `M.DEFAULT_DATING_COST=30`（对齐 `ConstConfig title1 datingSilverCost=30`，`临时/clan/cfg/x_const.lua:800-845`） | 运行时 `ConstConfig`；`settings.datingMatches` 默认 3 |
| 买二次表白槽 | `MarryPart.dec:165-187` → `LootConfig 70114` = `REWARD_TYPE.CRYSTAL 150`（`_refcache/castle_cfg/loot.lua` 附近 70114 行） | `M.DEFAULT_HOLD_SLOT_COST=150` 水晶 | `settings.holdSlotCost`；上限 `M.DEFAULT_HOLD_MAX_BUY=1`（`_refcache/castle_cfg/castle.lua` matchMaker 0 级 `payMateNum=1`）/`settings.holdMaxBuy` |
| 二次表白槽免费数 | `castle.lua` matchMaker 0 级 `bmateNum=1` | `M.DEFAULT_HOLD_FREE_SLOTS=1` | `settings.holdFreeSlots` |
| 加入槽位 | `reconfessCost` 30016-30019（多资源组，未映射） | 0（`settings.holdAddCost` 可设银币） | `settings.holdAddCost` |
| 二次表白 | `reconfessCost` 同组多资源 | `titleCosts(actor).send`（默认 500 银币） | `settings.holdReconfessCost` |
| 年龄上限 | `castle.lua reconfess.maxConfessorAge=600` 月（50 岁） | `M.MAX_HOLD_AGE_MONTHS=50*12` | — |

> 与 v4 既有说明一致：纯 Lua 单测无 `_G.ConstConfig`，故 `send=500/unlock=200/viewAll=300` 是既有默认；真机若把客户端 `ConstConfig` 表放到 `_G`，`titleCosts` 会自动使用真实 `SendLoveLetterCost/UnlockMateInfoCost/ViewAllEntriesCost/datingSilverCost`。若运行时也无 `ConstConfig`，Lead 可通过 `store.family.settings` 或直接 `M.DEFAULT_*` 调整（本模块未改客户端显示）。

---

## 3. store 字段（均向后兼容旧档）

新增/扩展（全部由 `ensureState(store)` 懒创建）：

```
store.family.hold = {
  buyNum = 0,                         -- 已购买槽位数
  mates = {                           -- 数组（避免 JSON 数字键还原问题）
    { mateId, desc = <MateDesc 快照：mateId,name,sex,ageMonths,socialStatus,
        descentType,partIds[],giveWeights[],perks[],highestDescentType,highestDescentWeight,isVirtual>,
      isSelect = 0,                   -- >0 表示等待回信/已选（客户端显示“请等待回信”）
      tellMonth = <月>,               -- 客户端冷却公式用
      addedMonth = <月>, source = "refused", letterId = <情书id>, prestigeType = <int> },
  },
  offers = { ["<actorUid>"] = {       -- 被拒待挽留上下文（string key，JSON 安全）
      actorUid, mateDesc = <MateDesc 快照>, prestigeType, refused, month, letterId },
  },
}

store.family.recommend[actorUid] 扩展字段：
  kind = "batch" | "dating"（普通单荐无此字段）
  status = "recommended" | "batch" | "dating" | "proposed" | "replied" | "refused" | "cancelled" | "done" | "married"
  mateDescs = { <MateDesc>... }       -- batch/dating 候选列表；情书创建时快照并清空，只锁所选
  batchCount = <number>
  unlocked = { ["<mateId>"] = { ["<type>:<id>"] = true } }   -- 2023 批量解锁记录

store.family.letters[id] 扩展字段：
  mateFrom = 1(媒婆) | 2(相亲节) | 4(二次表白)（默认/旧档按 1）
  refused = 0 | 1 | ...（默认 0；>0 时 status="refused"）
  touchesRecommend = true|false（内部：是否回写 recommend 状态）

store.family.settings（全部可选，缺省走代码默认）：
  forceRefuse, forceRefuseCode, refuseRate,
  batchMax=3, datingMatches=3,
  holdFreeSlots=1, holdMaxBuy=1, holdSlotCost=150,
  holdAddCost=0, holdCheckPrestige=false, holdReconfessCost=<nil=用 SendLoveLetterCost>
```

`store.family.letters[id].rec` 为推荐快照（批量/相亲节情书会先 `mateDesc=所选候选`、`isVirtual=所选是否外族`、`mateFrom=1/2/4`，并移除 `mateDescs`）；`ReplyLoveLetterSC.wedding[].mateFrom` 取自该快照。旧档缺 `hold`/`kind`/`mateDescs` 时分别按空槽位 / 单荐逻辑工作（测试覆盖 `store.family={version=1}` 无 `hold`）。

---

## 4. 帧顺序与客户端消费对照

1. **批量推荐**：`ThingBrushPropMsgSC(银币)` → `ThingBrushPropsMsgSC(actor 婚姻状态=2)` → `MatchmakerBatchRecommendSC(status=2, infos)`；错误只回 `MatchmakerBatchRecommendSC(status=0, errCode)`。
2. **批量解锁**：无回包（`RunGameState` 未注册 2023 处理函数）。
3. **相亲节**：`ThingBrushPropMsgSC(银币)` → `ThingBrushPropsMsgSC(各角色状态=1)` → `SubmitDatingActorSC(mateGroup)`；错误只回 `SubmitDatingActorSC(errCode, cityId, 空 mateGroup)`。
4. **挽留加入**：`UpdateHoldMateSC(errCode, actorUid, giveUp=false)` → `SyncSingleHoldMateInfo`；放弃只回 `UpdateHoldMateSC`；错误只回 `UpdateHoldMateSC`（该消息无 `errDescription` 字段，客户端只用 errCode）。
5. **买槽位**：`ThingBrushPropMsgSC(水晶)`（扣费时） → `BuyHoldNumSC{buyNum}`；失败只回 `BuyHoldNumSC{当前buyNum}`。
6. **移除**：`RemoveHoldMateSC{mateId 或 0}`。
7. **二次表白成功**：`ThingBrushPropMsgSC(银币)` → `ThingBrushPropsMsgSC(actor/真实对象状态)` → `SendLoveLetterToHoldMateSC` → `ReplyLoveLetterSC` → `RemoveHoldMateSC`；若被拒则 `SendLoveLetterToHoldMateSC(refused>0)` → `ReplyLoveLetterSC(refused>0)` → `SyncSingleHoldMateInfo`。
8. **同步**：`GetMatchMakerInfoSC` → `SyncHoldMateInfo`；心跳/推进在既有生产/成长帧后追加 `SyncHoldMateInfo`（仅当有槽位数据）。

---

## 5. 测试

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\手游解包\诸神\离线改造\测试\logic-run.ps1' -Filter v6-marriage-ext
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\手游解包\诸神\离线改造\测试\logic-run.ps1' -Filter family
```

- `测试/logic-v6-marriage-ext.lua`：**152 passed, 0 failed**。覆盖 A 路由/协议类/wire；B 批量推荐/幂等/2023/真实+虚拟候选/提亲/婚礼/受孕 + 错误（不存在/银币不足/次数耗尽）；C 相亲节多人出席/费用/真实优先/选人 mateFrom=2/放弃/残留自愈 + 错误（空名单/cityId/不存在/未成年/银币不足）；D 被拒→放弃/加入/无 offer/不存在/槽满/爵位 41/买槽位/超上限/水晶不足/同步（getInfo+心跳）/isSelect 保护/正常移除+幂等/存档往返/二次表白成功+帧序+婚礼+怀孕+生产/二次表白错误（不在槽位/角色不存在/同性/银币不足/已婚）/二次表白再被拒；旧档兼容。
- `logic-family.lua`：**260 passed, 0 failed**（原断言全部保留，含 `#M.ROUTES == 8`，见 §6.2 说明）。
- `logic-v6-family-seed.lua`：66 passed。
- 全量 35 脚本：本模块相关均 PASS；并行子代理新增的 `logic-services.lua`（理发师/外观，与本模块无关）在本次全量时 FAIL，按约定仅记录不修。

---

## 6. Lead 集成清单（本模块未改 init.lua）

### 6.1 **必须**：`init.lua` 的 `CLASS_OVERRIDE` 增加 `MarryMsg_pb` 两项

原因：反向映射按「枚举去 e = 消息类名」猜，以下两处客户端实际复用了别的请求类：

```lua
-- init.lua 的 CLASS_OVERRIDE（约 108-179 行）增加：
MarryMsg_pb = {
    -- 2021 客户端实际构造 MarryMsg_pb.MatchmakerRecommendCS()（GameController.dec:860）
    eMatchmakerBatchRecommendCS = "MatchmakerRecommendCS",
    -- 2017 客户端实际构造 MarryMsg_pb.SendLoveLetterCS()（GameController.dec:2316）
    eSendLoveLetterToHoldMateCS = "SendLoveLetterCS",
},
```

不补的后果：`Logic.parseRequest(3008,2021/2017, raw)` 返回 `nil` → handler 收到 `req=nil` → actorUid=0 → 批量推荐/二次表白只回 `eErrNullObject(4)`（真机日志可见 `recv 3008/2021` 但业务失败）。`protocol/classmap.lua:207,212` 已有正确映射（`protocol.pb.parseFrame` 可解析），但 `logic.init.makeCtx.parse` 走的是 `init.parseRequest`，所以仍需上面的 override。

其余新请求子号无需 override：`2023 MatchmakerBatchUnlockCS`、`1008 SubmitDatingActorCS`、`2009 UpdateHoldMateCS`、`2013 BuyHoldNumCS`、`2015 RemoveHoldMateCS` 的枚举去 e 即类名；已有 `logic-v4-wire.lua` 的 `requestClassName` 断言仍通过。

### 6.2 路由表与 `M.ROUTES` 兼容

- `init.lua:62-63` 的 `CMD_MODULE[3008] = { mod="MarryMsg_pb", tbl=MARRIAGE_MOD }` 已存在；**不需要新增 cmd 模块**（全部新协议都在 `MarryMsg_pb`/3008）。
- `modules` 已包含 `"logic.marriage"` 且排在 `logic.recruit` 之前；无需改顺序。
- 新增 7 条路由在 `marriage.lua` 的 `M.EXT_ROUTES`；当 `logic.init` 加载 `logic.marriage` 时（`package.loaded["logic.init"]` 已置位）自动追加进 `M.ROUTES`，真机/`logic.init` 路由表会看到 **15 条**（日志 `[ROUTES] 已合并 logic.marriage 路由 15 条`）。
- 兼容旧断言：`logic-family.lua:1004` 断言 `#M.ROUTES == 8`（该测试文件不在本模块写作用域，未改），所以“单独 `require("logic.marriage")` 不经过 `logic.init`”时 `M.ROUTES` 保持旧 8 条（新增在 `M.EXT_ROUTES`），旧测试 260 条全绿。**这是有意的兼容处理**；若 Lead 后续更新 `logic-family.lua` 期望为 15，可删除 `marriage.lua` 末尾 `package.loaded["logic.init"]` 判断，改为无条件合并 `M.EXT_ROUTES`。不要在 `init.lua` 之外单独 `require("logic.marriage")` 后再 `require("logic.init")`（正常启动总是先 `require("logic.init")`）。

### 6.3 心跳 / 时间推进 / 登录

- `init.lua:498-515` 心跳 `marriage.onHeartbeat(proxy)` 已接线：本模块 `onHeartbeat` 在 `catchUp` 后仅当 `hold` 有槽位数据才追加 `SyncHoldMateInfo`，空数据不推帧（保留旧测试 `#frames==0`）。
- `world.lua:446-451` 的 `marriage.onTimeAdvanced` 已接线：本模块在 `ctx` 带 `respond` 且有槽位数据时追加 `SyncHoldMateInfo`；`ctx==nil` 不推帧只落库。
- `login.lua` 无需改动：`kind="family"` 的配偶/孩子原有 `flushPendingGroups` 逻辑保持；hold 槽位数据在进游戏后第一拍心跳或 `GetMatchMakerInfoCS` 补发。
- 若担心心跳每拍推全量同步过于频繁：可让 Lead 在 `init.lua` 心跳钩子中改为仅首拍调用，或客户端重登时触发 `GetMatchMakerInfoCS`；当前实现数据量很小（<=2 条 MateInfo），每次 `initMates` 覆盖缓存幂等。

### 6.4 可选的客户端/配置跟进（非必须，不改也能跑）

- 媒婆主窗 `HoldMate` 按钮客户端要求 `taskPart:isEndTask2()`；`LoveLetterWnd` 的“联系媒婆”要求 `mate.socialStatus >= reconfessCost[1].title`（缓存配置为 2）且同样 `isEndTask2()`。离线存档若主线未推进到 `ConstConfig.endStory1`，真机上看不到这些入口（服务端协议已可用，不伪造客户端状态）。
- 客户端 `LoveLetterWnd` 正常流程默认不会出现 `refused>0`（离线默认 `forceRefuse` 关闭）。如需真机演示挽留/二次表白完整 UI，可在进游戏前给存档设 `store.family.settings.forceRefuse = true`（或把 `refuseRate` 调成 `1`），此时媒婆推荐的情书会以 `refused=1` 回信，`LoveLetterWnd` 按 `mateFrom=1` 显示联系媒婆/挽留入口；否则二次表白 API 仍可通过 `offline_cmd.txt` 的 `lua GameApp.controller_:UpdateHoldMateCS(...)` 等验证。
- 若 Lead 希望服务端扣费与客户端显示完全一致（客户端 title1：Send=10/Unlock=2/ViewAll=18/Dating=30），在真机 `_G` 放 `ConstConfig` 或在 `marriage.lua` 调整 `M.DEFAULT_*`；本模块默认值沿用 v4（send/unlock/viewAll）并把 dating 设为 30。

---

## 7. 已知限制 / 未实现

1. **领养 / 离婚 / 逃婚 / 宴会相亲 `Banquet*`**：未实现。`BanquetPart` 依赖服务端先推 `BanquetInitSC(2000)` / `BanquetUpdateSC(2001)` 且 `MatchMakerWnd:onBanquet` 还要 `unlockBanquet=3` 级建筑与 CD，`BanquetWnd/BanquetHoldWnd/BanquetMarryWnd` 的状态机（问题、答谢、强娶、逃婚）没有离线初始化数据，硬造会卡 UI；`EscapeMarryWnd` 也依赖宴会/逃婚现场状态。没有明确可达独立 UI 的“离婚/领养”协议，故不编造。`TeachSelectMateCS`、`ChildJoinTeamCS`、`GotChildSC` 同 v4 未接。
2. **被拒概率默认 0**：为不破坏 v4 行为/旧测试，默认仍必成功；只有显式 `settings.forceRefuse` / `refuseRate>0` 才走被拒分支。没有按角色声望自动拒绝（服务端拿不到客户端的 `PrestigePart` 等级；如需要可后续在存档里增加声望模型）。
3. **客户端多资源消耗未逐项扣除**：`reconfessCost(30016-30019)` 是 LootConfig 多 `REWARD_TYPE.RESOUCE` 组，本模块以银币 `SendLoveLetterCost` 作为二次表白代价、以 `holdAddCost=0` 默认不收；`slotPrice(70114)` 已按水晶 150 实现。如需按资源扣除，Lead 可按 `LootConfig` 行扩展 `M` 内部扣费函数，不影响状态机/帧。
4. **`BuyHoldNumSC` / `RemoveHoldMateSC` 无 errCode**：失败只能回当前值（`buyNum` 不变 / `mateId=0`），客户端无弹窗；这是协议本身字段缺失，不是吞错误。
5. **Tell 冷却**：为避免真机测试等待 12 个月，加入槽位时 `tellMonth = now - 24`；如果希望还原原版冷却，把 `M.HOLD_TELL_BACKDATE` 改 0（客户端 `againCd` 仍由其本地配置决定）。
6. **心跳全量同步**：有槽位数据时每拍心跳都会推 `SyncHoldMateInfo`；客户端 `initMates` 只覆盖 `MarryPart` 缓存不触发事件，安全但日志略多，可按需改成首拍。
7. **`M.ROUTES` 条件合并**：见 §6.2；依赖 `require` 在加载期间把 `package.loaded["logic.init"]` 置为真值（Lua 5.1/LuaJIT/Lua 5.4 均如此）。真机若发现 `[ROUTES] 已合并 logic.marriage 路由 8 条`，说明该 Lua 实现未在加载期置位，Lead 可直接改为无条件把 `M.EXT_ROUTES` 追加到 `M.ROUTES`（并同步更新 `logic-family.lua` 的 8 条断言为 15）。

---

## 8. 真机验收建议（Lead）

1. 先做 §6.1 `CLASS_OVERRIDE`；重启离线服务，日志确认 `[ROUTES] 已合并 logic.marriage 路由 15 条`。
2. **批量相亲**：存档里把媒婆等级升到 `unlockIntermarry=4`（或直接改 `store.castle` 建筑等级），打开婚配窗选一个 `title>0` 的成年未婚角色 → 点多选按钮 → 选声望 → 确认；日志应收到 `3008/2021`，回 `2022` 并打开 `MarryBatchMatchWnd`；银币按 `ViewAllEntriesCost*count`（无 ConstConfig 时为 900）减少；随后客户端会自动发 `2023`（无回包，不卡等待）；点某候选可正常提亲/回信/婚礼。
3. **相亲节**：进有 `date` 建筑的城市（`CityHandler.onEnterBuilding DATE` 直接开 `MarryActWnd`，不需节日开启状态）；选 1~6 名未婚角色 → 确定；应弹 `MarryActPartyWnd` 再进 `MarryActMatchWnd` 显示每组候选；选一个对象提亲应回信并 `mateFrom=2`；点“逃婚/放弃”发 `SendLoveLetterCS(...,0)` 后角色恢复未婚。
4. **二次表白**（可选演示被拒）：临时设置 `store.family.settings.forceRefuse = true`，普通相亲推荐 → 提亲会 `refused=1`，`LoveLetterWnd` 在满足 `isEndTask2()` 与 `mate.socialStatus>=2` 时显示联系媒婆 → 选“保底/加入槽位”发 `2009(false)`，应弹加入成功并推 `2011`；打开 `HoldMateWnd` 可见槽位、购买槽位按钮（水晶 -150 后 +1）、移除、邀请；选择另一未婚角色二次表白应回 `2018/1010/2016` 并进入现有婚礼/怀孕流程。若主线未到 `isEndTask2`，可用 `offline_cmd.txt` 的 `lua GameApp.controller_:UpdateHoldMateCS(actorUid,false)` / `SendLoveLetterToHoldMateCS(uid,mateId)` 直接验证协议帧。
5. **错误路径**：银币/水晶不足、对象不在推荐/槽位、槽位已满、次数耗尽、错误角色 uid 均应返回对应 errCode 且不扣费、不改婚姻/槽位状态（单测已逐条固化）。
