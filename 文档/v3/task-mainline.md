# task-mainline —— 任务 / 主线推进 / 章节解锁（eTaskMsg 3005）

> 改动文件（仅这三处，未改任何共享文件 / 客户端源码）：
> - 新建 `服务端/logic/task.lua`
> - 新建 `测试/logic-task.lua`
> - 新建 `文档/v3/task-mainline.md`（本文件）
>
> 测试：`测试/logic-task.lua` **PASS 156 项断言**；全量 **17 个脚本 ALL PASS**。

---

## 1. 客户端协议依据（文件:行号）

客户端源码根：`E:\手游解包\诸神\新包_2.1.36.87091\decrypted\assets\src\app\`（`.luac` 为明文 Lua）。

### 1.1 消息枚举与字段（`net/pb_lua/TaskMsg_pb.luac` 末尾常量 / schema）

| 枚举 | 值 | 方向 | 客户端消费 |
|---|---|---|---|
| `eAcceptTaskCS` | 1000 | C→S | `GameController.luac:775-781` 发 `AcceptTaskCS{taskId REQ, cityId OPT}` |
| `eAcceptTaskSC` | 1001 | S→C | `RunGameState.luac:1804-1811` → errOK 派发 `ACCEPT_TASK_SUC` → `TaskWnd.luac:560-563` 关任务栏+关城市 |
| `eSubmitTaskSC` | 1002 | **仅 S→C** | `RunGameState.luac:1821-1832` → `TaskConfig:get(taskId).lootGroup>0` 时弹 `TaskRewardWnd` |
| `eSyncTaskDetailSC` | 1003 | S→C | `RunGameState.luac:1834-1845` → `TaskPart:refresh(taskData)` |
| `eListAvailableTaskCS` | 1004 | C→S | `GameController.luac:819-825`（`ListAvailableTaskCS{userId REQ, cityId OPT}`） |
| `eListAvailableTaskSC` | 1005 | S→C | `RunGameState.luac:1847-1860` → `EventID.TASK_LIST_REFRESH({cityId,taskIds})` → `TaskWnd.luac:128-136` 开窗 |
| `eAbortTaskCS` | 1006 | C→S | `GameController.luac:783-789`（`AbortTaskCS{taskId REQ, cityId OPT}`） |
| `eAbortTaskSC` | 1007 | S→C | `RunGameState.luac:1813-1819`：成功仅清 waiting，**无 UI 刷新** → 必须补 `SyncTaskDetailSC` |
| `eGetTaskMedalCS` | 1008 | C→S | `GameController.luac:791-796`（`{userId REQ}`） |
| `eGetTaskMedalSC` | 1009 | S→C | `RunGameState.luac:1862-1869`（`{count,leftCount}`） |
| `eSetTaskUseMedalCS` | 1010 | C→S | `GameController.luac:806-811`（`{useMedal}`），**无 SC / 无 handler** |
| `eRefreshTaskCS` | 1011 | C→S | `GameController.luac:799-804`（`{cityId}`） |
| `eRefreshTaskSC` | 1012 | S→C | `RunGameState.luac:1871-1876`（`{crystalRefreshCount}`） |

**关键结论：协议里没有 `SubmitTaskCS` / `eSubmitTaskCS`。**
`GameController.luac:813-817` 的 `SubmitTaskCS` 访问 `TaskMsg_pb.SubmitTaskCS()` 与 `TaskMsg_pb.eSubmitTaskCS`（两者都不存在），且全工程无调用点。所以客户端**不会发提交请求**，`SubmitTaskSC(1002)` 是服务端在任务达成时主动推送的通知帧。

### 1.2 `SyncTaskDetailSC` 的真实语义（**槽位**，不是全量任务列表）

- `RunGameState.luac:1834-1845` 把 `ret.tasks` 逐条转成 `{taskId, taskStatus=status, processData, gotMonth}` 后调用 `taskPart:refresh(taskData)`。
- `thing/part/taskPart.luac:80-87`：`refresh(data)` **只取 `data[1]` 当主线槽 `trunkTask_`、`data[2]` 当支线槽 `branchTask_`**，其余元素被忽略。
- `taskPart.luac:111-132` `updateTask(task,data)`：`TaskConfig:get(data.taskId)`，若配置不存在则销毁并置 nil。
- ⇒ 本模块 `buildSyncTaskDetailSC` **固定下发两条**：
  - `tasks[1]`：主线槽（`type=eTrunk(1)`），空槽填 `taskId=0`、`status=eEmpty(1)`；
  - `tasks[2]`：支线槽（`type=eBranch(2)`），无支线填 `taskId=0`。
  - **不能发 0 条**：否则 `refresh` 里 `data[1]` 为 nil，`updateTask` 索引 `data.taskId` 直接崩。
- `todayMedalCount` → `dataPart:setTaskMedal`；`crystalRefreshCount` → `dataPart:setRefreshTaskCount`（`RunGameState.luac:1842-1843`）。
- 字段：`TaskDetailInfo{taskId REQ, status REQ, cityId REQ, type OPT, gotMonth OPT}`，`TaskStatus{eEmpty=1,eCanTakeOver=2,eInProcess=3,eHasBeenDone=4}`（schema `logic-pb-schema.json` 的 `TaskMsg_pb`）。

### 1.3 城市任务栏交互

- `events/CityHandler.luac:99-101` 点城内「任务」→ `ListAvailableTaskCS()`。
- `TaskWnd.luac:166-246` `refreshData`：把 `taskIDs` 按 `TaskConfig.stars` 降序排，若 `taskPart.branchTask_` 存在则把 `branchTaskID_` 插到第 1 位并显示「放弃」按钮（`TaskWnd.luac:434-443`）；接取按钮在 `branchTaskID_ > 0` 时置灰（`:459`）。
- `TaskWnd.luac:538-558` `acceptTask` → `GameApp.controller_:AcceptTaskCS(taskid, self.cityId_)`。
- `TaskWnd.luac:565-571` `giveUpTask` → `AbortTaskCS(taskid, self.cityId_)`。
- `TaskWnd.luac:593-610` 刷新按钮确认后 → `RefreshTaskCS(cityId)`。

### 1.4 主线/章节解锁（点金工坊）

- `thing/part/taskPart.luac:90-109,134-142`：
  - `isEndTask()` ⇔ `trunkTask_` 存在且 `taskID >= ConstConfig.endTaskID`（配置值 **415004**）；
  - `isEndTask2()` ⇔ `trunkTask_` 存在且 `taskID >= ConstConfig.endStory1`（配置值 **699999**）；
  - `isEndTaskById(id)` ⇔ `trunkTask_` 存在且 `taskID >= id`。
- `windows/castle/CastleWnd.luac:387-488` `updateBuildingStatus` 锁判定顺序：
  1. `castleLevel < info.castleLevel` → 城堡等级锁；
  2. `prestigeType>0` 且 `prestigePart:getLevel(type) < info.prestigeLevel` → **若 `not taskPart:isEndTask2()` 显示「通关主线任务」(`SCRIPT_MANOR_ALCHEMY_UNLOCK_1`)，否则显示声望等级不足**；
  3. `endTaskID>0` 且 `not taskPart:isEndTaskById(endTaskID)` → 同样显示「通关主线任务」；
  4. 否则若 `levels` 且当前 lv=0 → 绿色「可建造」；lv>0 → 可用。
- 点金工坊 = `BuildingTypeEnum.BUILDING_TYPE_ALCHEMY = 13`（`base/global.luac:1184-1199`）。
  `cfg/data/castle.luac` 内嵌 `castle.lua:910-915`：`alchemy = { name="SCRIPT_CASTLE_ALCHEMY_NAME", castleLevel=0, prestigeType=21, prestigeLevel=2, ... }`。
  `prestige.luac [21] = { lv1=0, lv2=3200, ... }`；而 `logic/part.lua:154-161 prestigeSeed(21)` 用 `lv2/4 = 800` → 初始只有 1 级。
  ⇒ 解锁点金工坊需要同时满足：**主线槽 taskId ≥ 699999** + **声望 21 ≥ 3200（2 级）**。
- 另：`castle.lua`（服务端）`DEFAULT_LEVELS` 不含 13（lv0），`buildcost.lua` 有 `[13]` 的 33500.. 造价表；解锁后客户端按钮变绿，玩家走现有 `CastleLevelUpCS` 建即行，**无需改 castle.lua**。
- 其他阈值：`kitchen`（`castle.lua:2422-2426`）`endTaskID=606120`，主线完成后 trunkId=699999 ≥ 606120 也自动满足。

### 1.5 `TaskConfig` 字段事实（`cfg/data/task.luac`，624 行）

- 字段：`taskID, groupID, taskType, taskName, taskDes, taskTarget, stars, needPrestigeType, needPrestige, pro, time, earnestMoney, isUrgent, isUpdated, useTime, triggersID, mapPoint, lootTarget, lootGroup, penalty_Value, penalty_Type, diaryID, bookID, powerReq, powerReqMax, isStoryLine`。
- **没有 `taskNeed` 之类前置字段**。
- `isStoryLine=1` 共 **150 行**：`taskType` 全 0、`triggersID=0`、`time=0`、`lootGroup=0`、无 `needPrestige`，按 `taskID` 升序即链条，最后是哨兵行 `699999`。
- `isStoryLine=0` 共 **474 行**：城市任务栏可接项；其中只有 38 行 `lootGroup>0`（其余奖励组为 0）。
- `world.lua:123-155 tasksForCity` 只返回 `isStoryLine==0` 且同 country 的任务。

---

## 2. 存档模型（`store.task`，旧档缺字段自动补默认）

```lua
store.task = {
  accepted = { [taskId] = { taskId, cityId, gotMonth, status, kind = "branch"|"trunk" } },
  finished = { [taskId] = true },         -- 已完成/已领奖（幂等依据）
  branchId = 0,                           -- 当前支线槽（tasks[2]）
  trunkId  = 0,                           -- 当前主线槽（tasks[1]）
  mainline = {
    inited = true, done = false,
    current = 101001,                     -- 当前主线行 taskID（完成后为 0）
    finished = { [taskId] = true },
  },
  medals = { leftCount = 0 },
  todayMedalCount = 0,
  crystalRefreshCount = 0,
  useMedal = 0,
  lastTrigger = 0,                        -- 待消费的战斗触发 id
  lastSeenBattleTrigger = 0,              -- 已吸收的 store.lastBattleTrigger
  prestige = { [21] = 3200 },             -- 主线完成后声望覆盖（buildPrestigePartSC 套用）
  unlocked = { mainlineDone = true, buildings = { [13] = true } },
  totalFinished = 0,
}
```

- `M.ensure(store)` 首次自动建表并自愈旧档（缺字段补默认、accepted 与槽位不同步时归位）。
- 纯 Lua table，可 JSON 序列化；`data/store.lua` 的 `restoreNumericKeys` 会把字符串数字键转回数字。
- 所有修改后调用 `ctx.store_dirty()`（存在时）。

---

## 3. `logic/task.lua` 行为规则

### 3.1 导出

| 函数 | 说明 |
|---|---|
| `ensure(store)` | 建/修 `store.task` |
| `mainlineRows()` / `mainlineCurrent(store)` | 主线链（按配置表对象缓存） |
| `availableTasks(store, cityId)` | 过滤已接/已完成后前 6 条 |
| `buildListAvailableTaskSC(store, cityId)` | 可接列表 |
| `buildSyncTaskDetailSC(store)` | 两槽位 `SyncTaskDetailSC` |
| `buildPrestigePartSC(store)` | 在 `part.buildPrestigePartSC` 上套用 `store.task.prestige` |
| `loginFrames(store)` | 登录补发帧（当前 1 帧 `SyncTaskDetailSC`） |
| `readyReason(store, taskId, row)` | 完成条件判定 |
| `completeTask(ctx, taskId, opts)` | 支线提交发奖（幂等；返回 ok,err） |
| `completeMainlineTask(ctx, taskId, opts)` | 主线推进 |
| `advanceMainline(ctx, steps)` | 调试/测试：强制推进 N 步主线 |
| `applyUnlocks(ctx, store)` | 写解锁状态 + 推声望/城堡刷新帧 |
| `onBattleWin(store, triggerId)` | 战斗胜利通知（或由 tick 吸收 `store.lastBattleTrigger`） |
| `tick(ctx)` | 吸收战斗触发、自动启动/推进主线、自动提交到期支线（返回变更数） |
| `taskInCity(cityId, taskId)` | 城市归属校验（world.tasksForCity + 同点兜底） |

### 3.2 接取（`eAcceptTaskCS`）

校验顺序（失败回 `AcceptTaskSC{errCode≠OK, errDescription}`，不抛错）：
1. `taskId <= 0` → `eInvalidNum(2)`；
2. `TaskConfig:get(taskId)` 不存在 → `eErrNullObject(4)`；
3. `finished[taskId]` / `accepted[taskId]` / 已在槽位 → `eOperationWrong(12)`；
4. 主线行：必须等于 `mainline.current`，否则 `eIneligible(13)`；已完成主线 → `eOperationWrong`；重复 → `eOperationWrong`；
5. 支线行：已有进行中支线 → `eIneligible`；城市不匹配 → `eIneligible`；`earnestMoney>0` 且银币不足 → `eErrNotEnoughSilver(21)`；
6. 成功：写 `accepted[id] = {gotMonth=worldTime, cityId, status=eInProcess(3), kind}`，支线写 `branchId`，主线写 `trunkId`；回 `AcceptTaskSC(errOK)` + `SyncTaskDetailSC` + `store_dirty`。

> 保守取舍：`needPrestige/needPrestigeType` 未强制（离线声望垫底只有 1 级会卡死任务链，真机配置齐全后可再加）；`earnestMoney` 只校验余额不扣押金。

### 3.3 完成与发奖（无 `SubmitTaskCS`，服务端主动推 `SubmitTaskSC`）

完成条件（任一，`readyReason`）：
1. **战斗触发匹配**：`row.triggersID == lastTrigger`，或 `TriggersConfig:get(lastTrigger).param1 == row.mapPoint`；
   `lastTrigger` 来源：`task.onBattleWin(store, triggerId)` 或 `tick` 吸收 `store.lastBattleTrigger`（`logic/battle.lua:769` 落盘，**无需改 battle.lua**）。
2. **到达目标地图点**：`store.point == row.mapPoint`。
3. **接取后 N 个月**：`worldTime - gotMonth >= M.COMPLETE_MONTHS`（默认 1，可改常量）。

`tick(ctx)` 命中后调用 `completeTask`：
- 发奖来源：`TaskConfig.lootGroup → LootConfig:get(lootGroup).rewards`；
  - `REWARD_TYPE.SILVER(2)` → 银币；`CRYSTAL(3)` → 水晶；
  - `GOODS(4)` → 入 `store.things[uid] = {uid,kind="goods",goodsId,count,params={}}`，复用 `logic.battle.buildGoodsFrames` 发 `CreateGoodsSC × N + PackageAddItemSC`；
  - 配置缺失 / 无可用奖励 → **只发 `M.DEFAULT_REWARD_SILVER = 200` 银币**，日志 `default=true`。
- 银币/水晶入账后发 `ThingBrushPropsMsgSC{uid=user.uid, propID[], intValue[]}`（与 `logic/battle.lua:744-763` 同构）；
- 若 `store.task.useMedal > 0`：`isUsedMedal=1`，银币 ×`ConstConfig.DailyTaskBonus`（默认 4），与 `TaskRewardWnd.luac:85-89` 展示一致；
- 帧顺序：`ThingBrushPropsMsgSC` → `CreateGoodsSC`×N → `PackageAddItemSC` → `SubmitTaskSC{errCode=eErrOK, taskId, isUsedMedal}` → `SyncTaskDetailSC`；
- 清 `accepted`/`branchId`，`finished[taskId]=true`，`store_dirty`；
- **幂等**：`finished[taskId]` 已存在 → `completeTask` 返回 `false`、不发任何帧；重复 `tick` 空转；重复接取回错误码。
- 若 `row == nil`（旧档有 accepted 但配置缺失）不推 `SubmitTaskSC`（避免 `RunGameState.luac:1828-1829` 对 `nil.lootGroup` 崩），只清档。

### 3.4 放弃（`eAbortTaskCS`）

- 未接取 → `AbortTaskSC{eOperationWrong}`；
- 主线 → `eOperationWrong`（不允许放弃主线）；
- 支线成功 → 清 `accepted`/`branchId`，回 `AbortTaskSC(eErrOK)` + `SyncTaskDetailSC`（客户端 Abort 成功无刷新逻辑，必须补）。

### 3.5 主线推进与解锁

- `tick` 首次看到主线配置时：把 `mainline.current`（最小 `isStoryLine=1` 的 taskID）自动放进 `trunk` 槽（接取 + `SyncTaskDetailSC`），客户端 `TaskPart.trunkTask_` 立即有值。
- 满足 3.3 任一条件时推进到下一行（**每次 tick 最多推进 1 行**），新行自动接取，`trunkId` 同步为新行（保证 `isEndTaskById` 单调阈值成立）。
- 最后一条真实主线完成后：`trunkId = ConstConfig.endStory1 (699999)`、`finished[699999]=true`、`mainline.done=true`，回 `SyncTaskDetailSC`（主线槽 699999 / `eHasBeenDone(4)`）；
  同时 `applyUnlocks`：
  - `store.task.unlocked.buildings[13] = true`（点金工坊）；
  - `store.task.prestige[21] = PrestigeConfig:get(21).lv2`（无配置兜底 3200）；
  - 推 `ThingMsg_pb.ePrestigeRefreshSC(1050)`（`PrestigePartSC` 中 id=21=3200 → 2 级）+ `CastlelMsg_pb.eCastleRefreshSC(1001)`（`castle.buildPartSC(store)`，城堡界面收到 `CASTLE_PART_REFRESH` 刷新锁状态）。
- 旧档若 `mainline.done` 但 `trunkId` 未对齐 699999：`tick` 自动修复并补推解锁帧。
- `advanceMainline(ctx, steps)` 供测试/Lead 调试快速推进（忽略条件）。

### 3.6 其它请求

- `eListAvailableTaskCS`：先 `tick`（顺手结算到期任务，先推 `SubmitTaskSC` 等），再回 `ListAvailableTaskSC`（过滤已接/已完成，最多 6 条）+ 两槽位 `SyncTaskDetailSC`。
- `eGetTaskMedalCS` → `GetTaskMedalSC{count=0, leftCount=store.task.medals.leftCount}`。
- `eSetTaskUseMedalCS` → 仅写 `store.task.useMedal`（协议无 SC / 无 handler，不发帧）。
- `eRefreshTaskCS` → `crystalRefreshCount+1`，回 `RefreshTaskSC` + 重发 `ListAvailableTaskSC` + `SyncTaskDetailSC`（不扣水晶、不改任务池，见 §5）。

---

## 4. 给 Lead 的集成清单（需要改共享文件的部分）

> `init.lua:311-339` 已自动合并 `logic.task` 的 `M.ROUTES`（当前日志：`已合并 logic.task 路由 5 条`；`eListAvailableTaskCS` 因与现有 world 路由重复被跳过）。
> **`CLASS_OVERRIDE` 不需要**：`eAcceptTaskCS→AcceptTaskCS`、`eAbortTaskCS→AbortTaskCS`、`eListAvailableTaskCS→ListAvailableTaskCS`、`eGetTaskMedalCS→GetTaskMedalCS`、`eSetTaskUseMedalCS→SetTaskUseMedalCS`、`eRefreshTaskCS→RefreshTaskCS` 去 e 后均命中真实类名（测试已断言 `Logic.requestClassName`）。
> `cmd` 登记已有（`init.lua:37` `[C.cmd.TASK] = { mod="TaskMsg_pb", tbl=C.pb.Task }`），无需改。

### 4.1 **必须**：把 `eListAvailableTaskCS` 路由改指 `task.listAvailableTaskReq`

`init.lua:238-240` 现为 `world.listAvailableTaskReq`，而 `world.buildSyncTaskDetailSC`（`world.lua:281-296`）会把城市可接任务逐条塞进 `SyncTaskDetailSC.tasks` 且 `status=2` → 客户端 `TaskPart:refresh` 会把第 1/2 条城市任务当成 `trunkTask_`/`branchTask_`（status=可接），覆盖/破坏本模块的两槽位语义与 `isEndTask2()` 解锁判断。

改法（二选一）：
```lua
-- init.lua 原第 239 行
{ C.cmd.TASK, C.pb.Task.eListAvailableTaskCS, require("logic.task").listAvailableTaskReq,
  "城市可接任务 -> ListAvailableTaskSC + SyncTaskDetailSC（两槽位）" },
```
或删除该条，让自动合并把 `logic.task` 的 `eListAvailableTaskCS` 路由加进来。`world.lua` 本身不用改。

### 4.2 **必须**：心跳调用 `task.tick(ctx)`（让任务/主线自动推进并推 `SubmitTaskSC`）

当前只有打开任务栏（改指后的 `listAvailableTaskReq`）或测试显式调用才会 `tick`；不接心跳则：
- 支线接取后若无旅行推进时间/不点任务栏，永远不会自动提交；
- 主线不会随游戏进程自动推进/解锁。

在 `init.lua` 的 `handleFrame` 心跳段（`if isHeart then ... battle.tick ...` 之后）或 router 的 `postHook`（`cmdID==GAME and subID==eHeartBeat`）追加：
```lua
local task = require "logic.task"
task.tick(ctx)   -- 内部用 ctx.respond；会吸收 store.lastBattleTrigger
```
`tick` 内部 `ctx.respond` 即可（与 `world.maybeSendMapPoints` 同一通道）。若 `postHook` 里 `ctx.respond` 可用（init.lua:325-331 已这样发 `MapPointsSC`）就直接调；在 `handleFrame` 里则需像 `battle.tick` 一样把返回帧 append 到 `frames`——建议先用 postHook 路线，最少改动。

### 4.3 **必须**（解锁点金工坊 / 重登一致性）：登录补发 `SyncTaskDetailSC` + 声望覆盖

1. `login.lua:222-229` 补发 `PrestigePartSC` 处，把 `require("logic.part").buildPrestigePartSC(store)` 换成 `require("logic.task").buildPrestigePartSC(store)`，否则重登后声望 21 掉回 800（1 级），客户端城堡的 `alchemy` 会从「声望不足」继续锁（`isEndTask2()` 已满足但仍需 lv2）。
2. 在 `login.flushPendingGroups` 末尾 append 任务槽位帧，让 `TaskPart.trunkTask_/branchTask_` 在登录后立刻就绪（否则不打开任务栏直接进城堡时 `trunkTask_` 为 nil，`isEndTask2()` 仍 false，点金工坊依然显示「通关主线任务」）：
```lua
local task = require "logic.task"
for _, f in ipairs(task.loginFrames(store)) do frames[#frames + 1] = f end
```
（`flushPendingGroups` 现有条件 `if not (p.actorGroupsPending or ...)` 早退：可在条件里加 `or store.task ~= nil and (store.task.trunkId or 0) > 0 or store.task ~= nil and (store.task.branchId or 0) > 0`，或无条件在成功登录后追加一次。）
3. 背包道具重放：`login.lua:235-251` 已会把 `store.things` 里 `kind=="goods"` 的记录经 `battle.buildGoodsFrames` 补发，本模块入包结构与之相同，无需额外改（构造 `store.pending.goodsPending=true` 即可在登录后重放；若 login 当前未设置，可按现有逻辑设置）。

### 4.4 不需要改动的部分

- `castle.lua`：无需改。`CastleWnd` 的锁判定完全由客户端的 `TaskPart` + `PrestigePart` 驱动；本模块已完成 `trunkId=699999` 与声望覆盖，并通过 `ePrestigeRefreshSC`/`eCastleRefreshSC` 推送刷新。若城堡窗未开着，下次打开也可见（`CastlePartSC` 已在登录时下发）。
- `world.lua` / `part.lua` / `const.lua` / `thing.lua` / `store.lua`：本模块未改，也不需要改。`castle.buildPartSC`、`battle.buildGoodsFrames`、`part.buildPrestigePartSC` 都是只读 require 复用。

---

## 5. 已知限制 / 遗留风险

1. **主线推进是保守规则**：`TaskConfig` 无前置字段，主线链 = `isStoryLine=1` 按 `taskID` 升序；`tick` 用「1 个月 / 到达 mapPoint / 战斗触发匹配」判定完成并每次推进 1 行。真实原作 150 条主线全部走完需 150 个 tick 月（若靠时间）；离线可玩优先，不还原每条主线演出（对话/教学/剧情）。
2. **点金工坊解锁需要 Lead 改 login 两处**（§4.3）：未改前「同一登录会话内主线完成」可立即在城堡窗看到解锁；**重登后**因 `part.prestigeSeed` 固定 800 会退回「声望不足」锁，且若未补发 `SyncTaskDetailSC` 则 `trunkTask_` 为 nil 回到「通关主线任务」锁。
3. **奖励类型覆盖**：只入账 `REWARD_TYPE` 2 银币 / 3 水晶 / 4 道具；5 资源、6 声望、1 经验、7 角色、9 嵌套组等未处理（与 `battle-rewards.md` 同一保守策略）。`lootGroup=0` 的任务不发奖励窗（客户端 `RunGameState.luac:1829` 只在 `lootGroup>0` 时弹 `TaskRewardWnd`），只加默认银币并刷顶栏。
4. **`SubmitTaskSC` 无 CS 入口**：客户端没有 `SubmitTaskCS`（`GameController.luac:813-817` 是访问 nil 的死代码）；任务提交完全由服务端 `tick` / `completeTask` 驱动。若 Lead 需要「立即提交按钮」，只能自己加客户端补丁或调用服务端 `task.completeTask` 的调试入口。
5. **`eSetTaskUseMedalCS` 仅存值**：协议没有对应 SC，客户端也不会重发 `GetTaskMedalCS`；勋章数量 `leftCount` 恒 0（未实现每日勋章产出/上限），`useMedal>0` 时提交会把银币 ×`ConstConfig.DailyTaskBonus`（默认 4），与 `TaskRewardWnd` 显示倍率一致。
6. **`eRefreshTaskCS` 不扣水晶、不换任务池**：只累加 `crystalRefreshCount` 并重发列表/详情；客户端刷新按钮灰显看 `DataPart:getRefreshTaskCount()`（本模块已同步）。若要「水晶换一批任务」，需再做任务池随机与扣水晶（需要与 `world.tasksForCity` 协同）。
7. **`needPrestige/needPrestigeType` 未强制**；`earnestMoney` 只校验余额不扣押金；`AbortTaskCS` 不返还（未扣）。防改包层面这些是弱约束，离线单机可接受。
8. **`TaskConfig:get(0) == nil` 依赖**：空槽用 `taskId=0` 占位；真机 `LuaBaseConfig:get(0)` 返回 nil（测试 stub 同）。若未来配置出现 `[0]` 行需改占位 id（如 -1 也不行，用配置不存在的 id）。
9. **`store.task.lastTrigger` 单槽**：一次 tick 只消费一个触发 id；同时存在多任务匹配同一触发时只提交当前支线/主线各一个（每 tick 至多推进 1 条支线 + 1 条主线）。
10. **`world.listAvailableTaskReq` 仍留在 init 旧路由**：未改指前，打开任务栏会走 world 旧版 `SyncTaskDetailSC`，会污染两槽位（见 §4.1）——**这是必须处理的集成项**。

---

## 6. 测试结果

- 新增 `测试/logic-task.lua`：**PASS 156 项断言**（`-Filter task`）。
  覆盖：A 协议常量/路由/无 CLASS_OVERRIDE；B 可接列表（排除剧情/异国/已完成）+ 两槽位 Sync；C 接取/重复/不存在/跨城/单槽占用/保证金不足/放弃未接/放弃已接/req=nil；D 时间推进 tick 提交→银币+水晶+道具入包+SubmitTaskSC→幂等→已完成不可再接；E `onBattleWin` 与 `store.lastBattleTrigger` 触发提交；F 主线自动启动→按月推进→到达 mapPoint 完成→699999→解锁 building 13/声望 21=3200 + PrestigePartSC/CastlePartSC 刷新 + `buildPrestigePartSC` 重登覆盖 + `loginFrames`；G 勋章/刷新/无配置安全/非法参数。
- 全量：`powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1` → **ALL PASS: 17 script(s)**（含 `logic-task.lua`，其余 16 个原有脚本全部保持 PASS）。

## 7. 附：本轮新增与未落盘的协作记录

- 写入作用域：`服务端/logic/task.lua`、`测试/logic-task.lua`、`文档/v3/task-mainline.md`；未改任何共享文件或只读参考树。
- 尝试调用 `team_task_list` 查询 `tree-3c9d7049f66d5383 / task-mainline` 返回空列表（本会话未暴露 `timeline_tasks` 工具），任务状态更新需 Lead 侧完成。
