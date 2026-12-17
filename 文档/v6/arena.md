# v6 新模块：城市竞技场（`logic/arena.lua`）

> 目标：让城市里的「竞技场」建筑从完全无回包变成可玩：开窗看到真实等级列表 → 选等级/声望 → 扣银币报名 → 离线 3 回合战斗 → 发银币/声望/资源奖励并持久化。
> 只读客户端依据：`诸神皇冠_反汇编/decrypted/assets/src/app/**`（旧包）与 `新包_2.1.36.87091/decrypted/assets/src/app/**`（新包，协议与界面逻辑一致，仅 `ThingPropID` 数值不同；本模块全部用 `logic/const.lua` 的符号表，不写死属性号）。
> 新增/修改文件（仅这三处）：
> - `服务端/logic/arena.lua`（新建）
> - `测试/logic-arena.lua`（新建，265 条断言）
> - `文档/v6/arena.md`（本文件）

---

## 1. 协议依据（客户端文件:行号）

### 1.1 进入竞技场（cmd=3003 `eMapMsg`，sub=1004 `eEnterArenaCSC`）

| 环节 | 证据 |
|---|---|
| 城市建筑点击 | `events/CityHandler.dec:136-138` `onArena(cityID)` → `GameApp.controller_:EnterArenaCS(cityID)` |
| 发包 | `net/GameController.dec:978-982` `EnterArenaCS{cityID}` → `(eMapMsg, eEnterArenaCSC)`；`net/pb_lua/MapMsg_pb.dec:5239` `eEnterArenaCSC = 1004` |
| 注册回包 | `net/RunGameState.dec:197` `mapMsg[MapMsg_pb.eEnterArenaCSC] = {ret=EnterArenaSC(), fun=self.EnterArenaSC}` |
| 开窗条件 | `net/RunGameState.dec:1664-1669`：`if ret.open == 1 and ret.over == 0 then LEAVE_MAP_CITY; ArenaWnd:init(ret)` |
| 窗口初始化 | `windows/festival/ArenaWnd.dec:62-94`：`CityConfig:get(ret.cityID)` 为 nil 直接 return；`getCurEntry(cityCfg.arena)` 用 `startMonth <= USER_PROP_TIME` 且（`endMonth` 为 nil/-1 或 `time < endMonth`）选赛季 `id`；`ArenaConfig:get(arenaID)` 为 nil 直接 return；遍历 `arenaCfg.levels` 生成等级列表 |
| 等级条目字段 | `ArenaWnd.dec:96-127` 读 `levels[i].silver / name / rank / levelStr / rewardPrestigeStr / rewardSilverStr`；`:139-144` 读 `levels[level].des`，并用 `USER_PROP_SILVER >= cfg.silver` 置灰按钮 |
| 消息字段 | `MapMsg_pb.dec:1063-1155`：`EnterArenaSC{cityID=1, open=2, battle=3, prestige=4, over=5, level=6, lastPrestige=7}` 全部 REQUIRED int32（必须 7 个全填） |

### 1.2 参战（cmd=3003，sub=1005 `eJoinArenaCSC`）

| 环节 | 证据 |
|---|---|
| 本地预检 | `ArenaWnd.dec:152-159`：`DataPart:getValue(DataPropID.DATA_DAILY_LEFT_MONTH_U_D=31) <= 0` → 弹 `stamina_not_enough`，**不发包**（`thing/DataPropID.dec:23`） |
| 声望选择 | `ArenaWnd.dec:160-183`：`cfg.prestiges` 为空 → `ArenaFestivalWnd` 关闭回调 `JoinArenaCS(cityID, -1, level)`；否则 `ArenaPrestigeWnd`（`windows/festival/ArenaPrestigeWnd.dec:58-102`，每项要求 `PrestigePart:getLevel(cfg.prestige) >= cfg.prestigeLvl`）→ `ArenaJionSureWnd`（`windows/festival/ArenaJionSureWnd.dec:47-67`，展示 `cfg.silver / cfg.month / #cfg.battles`）→ `JoinArenaCS(cityID, prestigeID, level)` |
| 发包 | `net/GameController.dec:984-990`：`request.level = level - 1`（**0 基下标**！）、`request.prestige = prestige`；发 `(eMapMsg, eJoinArenaCSC)` 并先发 `EventID.UI_WAITING`；`MapMsg_pb.dec:5255` `eJoinArenaCSC = 1005` |
| 注册回包 | `RunGameState.dec:205`；处理器 `:1744-1749`：**只在 errCode ~= eErrOK 时 `printMsg` 并清等待；成功分支不做事** |
| 消息字段 | `MapMsg_pb.dec:1157-1215`：`JoinArenaCS{cityID=1, prestige=2, level=3}`、`JoinArenaSC{cityID=1, errCode=2}` 全 REQUIRED |

### 1.3 参战成功后的真实客户端链路（为什么不能只回 JoinArenaSC）

`JoinArenaCS` 发出后客户端挂着 `UI_WAITING` 遮罩，真正清遮罩的是 **`BattleInitSC`**（`RunGameState.dec:1462-1466` → `BattleManager.initBattle` + 发 `UI_WAITING` + 隐藏 `ArenaNextWaitWnd`）。完整链路：

```
JoinArenaSC{errCode=eErrOK}
  → CreateMonsterMsgSC × N                     (thingfactory.dec:222-256 只吃 uid/name/两个属性数组)
  → ThingBrushPropsMsgSC{uid=ally, propID[], intValue[]}   (给 ally 补 BATTLE_PROP_TILEX/TEAM... 站位)
  → BattleInitSC{levelid, triggerId}           (RunGameState.dec:1462 → BattleManager.initBattle :81-103)
  → BattlePrepareSC{creatures={ally}, finished=1}   (locs 为空 ⇒ BattleAssistPrepareState:needPut()=false,
                                                   battle/battleassiststate_prepare.dec:20-26,66-75
                                                   ⇒ 客户端自动回 BattlePrepareCS{creatures})
  → [客户端发 BattlePrepareCS] → init.lua 既有路由 battle.prepareReq
  → BattleStartSC{levelid, allys={ally}, enemys={...}}   (BattleManager.startBattle :116-157)
  → 心跳：BattleEndSC{isEnd=0} + BattleResultSC(只在最终回合) 或 下一回合 BattleInitSC...
       BattleEndSC isEnd=0 → endBattle + 弹 ArenaNextWaitWnd (RunGameState.dec:1500-1508)
       下一回合 BattleInitSC → 隐藏 ArenaNextWaitWnd (RunGameState.dec:1465)
  → 最后一回合：BattleEndSC{isEnd=1} + BattleResultSC{win, triggerId, rewards, mvps, battleIndex}
       → BattleManager.BattleResultSC (:288-350) → BATTLE_RESULT_REWARD → BattleResultRewardWnd
         (battleIndex+1 显示连胜，windows/battle/BattleResultRewardWnd.dec:94-99)
       → 关窗 → BATTLE_RESULT → BattleResultWnd → 关窗发 BattleSkipCS (BattleResultWnd.dec:83-89)
       → battle.skipReq 回 BattleEndSC{resvered=1,isEnd=1} 收尾（与现有离线战斗一致）
```

`BattleResultSC` 处理器 `BattleManager.dec:291-293` 会 `TriggersConfig:get(triggerId)` 并读 `trigger.is_mainline`，所以 `triggerId` 必须用配置里的真实值（2000201 等，triggers.luac 中 `type=6, is_mainline=0`）。`win` 语义：`ret.win == TEAM.ALLY(0)` 为胜（`base/global.dec:958-963`）。

### 1.4 配置数据（`打包/stage/src/app/cfg/data/*.luac` 内嵌 zip 明文）

- `city.luac`：带 `arena` 字段的城市只有 **307、551、569**（`arena = {{id=1, startMonth=1, endMonth=-1, festType=4}}`）；`maps.luac` 中三个点均存在（`point=307/551/569, type=0`）。
- `arena.luac`：`ArenaConfig[1].levels` 共 3 级：
  | 等级 | silver | battles 回合数 | prestiges | loots |
  |---|---|---|---|---|
  | 1 | 50 | 3（trigger 2000201/2/3，lvl {20,24}/{23,27}/{26,30}） | 无（客户端固定发 -1） | `prestige=-1 → 52001` |
  | 2 | 100 | 3（2000403/4/5，lvl {36,40}/{40,44}/{43,47}） | `-1, 1..6`（`prestigeLvl=2`） | `-1→54003`，`1→54013` … `6→54063` |
  | 3 | 200 | 3（2000605/6/7，lvl {60,64}/{63,67}/{66,70}） | `-1, 1..6`（`prestigeLvl=3`） | `-1→56005` … `6→56065` |
- `triggers.luac`：竞技场 trigger（2000201 等）`type=6`、`param1=202011`（`levels.luac` → `arena2011.json`）、`is_mainline=0`、`param` 为空、`monsterDeck=10022` 等。
- `loot.luac`（`LootConfig:get(loot_group_id)`，`cfg/allconfigs.dec:1318-1344`）：竞技场 loot 组含 `type=2 SILVER`、`type=6 PRESTIGE`（`param1`=数值、`param2`=声望 id 1..6）、少数 `type=5 RESOUCE`（如 56005 的 id=86）。`prestige=-1` 的 loot 给 1..6 各一份；选中某声望的 loot 把等量声望集中给该 id（如 54003 六项各 12 vs 54013 单 id 72）。
- `prestige.luac`：声望 id 1..6 的等级门槛 `lv1=0, lv2=3200, lv3=12000, lv4=100000, lv5=800000, lv6=5000000`。

---

## 2. 实现行为

### 2.1 `EnterArenaCS{cityID}` → `EnterArenaSC`

1. 校验 `cityID` 在 `CityConfig` 存在，且按当前 `store.user.worldTime`（与客户端 `USER_PROP_TIME` 同源）能在 `city.arena` 选到当季条目，且 `ArenaConfig:get(arenaID).levels` 非空。
2. 任一不满足：回 `EnterArenaSC{cityID=请求值, open=0, over=1, battle=..., prestige=..., level=..., lastPrestige=...}`（**不假装 open=1**；客户端收到后不开窗）。
3. 满足：`open=1, over=0`；若赛季 key（`arenaID:startMonth`）变化则归档 `lastPrestige = points`、清空本赛季 `points/level/active`；记录 `lastCityID`；回显 `battle=今日已战次数`、`prestige=赛季积分`、`level=已通关最高等级`、`lastPrestige=上赛季积分`。
   - 说明：当前客户端版本 `RunGameState:EnterArenaSC` / `ArenaWnd:init` 只读 `open/over/cityID`；`battle/prestige/level/lastPrestige` 的语义为**纯推断**（按字段名与本模块存档口径填写），不伪造客户端字段。

### 2.2 `JoinArenaCS{cityID, prestige, level}` 校验顺序（失败一律回 `JoinArenaSC{cityID, errCode}`，不扣次数不扣钱、不发任何战斗/刷属性帧）

| 顺序 | 校验 | 失败 errCode |
|---|---|---|
| 1 | 城市存在且当季有赛季/等级配置（`resolveSeason`） | `eErrNullObject`(4) |
| 2 | `levelIndex = req.level + 1` 落在 `levels[1..#levels]` 且该级 `battles` 非空 | `eErrNullObject`(4) / `eOperationWrong`(12) |
| 3 | 声望：该级 `prestiges` 为空时只接受 `-1`；非空时必须命中列表中的 `prestige`；`prestige>0` 且 `prestigeLvl>0` 时玩家该声望等级须达标 | `eInvalidNum`(2) / `eErrPrestigeLevelInsufficient`(41) |
| 4 | 进行中会话：同参数 → 幂等补发；不同参数 → 拒绝 | `eOperationWrong`(12) |
| 5 | 阵容：`store.actors` 至少 1 个非 `kind=="descent"` 的角色 | `eIneligible`(13) |
| 6 | 体力门：`store.datas[31]`（`DATA_DAILY_LEFT_MONTH_U_D`）> 0（与客户端 `ArenaWnd:onSure` 同口径；离线不消耗 31） | `eIneligible`(13) |
| 7 | 每日参战次数：`store.arena.daily.count < M.DAILY_LIMIT(3)` | `eIneligible`(13) |
| 8 | 银币：`user.props[USER_PROP_SILVER]`（缺省回落 `user.silver`）≥ `levels[level].silver` | `eErrNotEnoughSilver`(21) |

成功：
1. 扣银币：同步 `user.props[P.USER_PROP_SILVER]` 与 `user.silver`，推 `ThingBrushPropMsgSC{uid=user.uid, propID=USER_PROP_SILVER, valueType=0, intValue=扣后余额}`（`ThingMsg` 1005 `eBrushPropSC`）。
   - **注意属性号不写死**：旧包 `ThingPropID.USER_PROP_SILVER=245`，新包 2.1.36 为 `251`；本模块统一用 `C.prop.USER_PROP_SILVER`（真机取客户端全局表，单测取反汇编树）。
2. `daily.count+1`、`stats.runs+1`，写 `lastCityID/lastLevel/lastPrestigeId`，建 `arena.active`（含 `battles` 配置快照与 `totalRounds=#battles`）。
3. 回 `JoinArenaSC{cityID, eErrOK}` → 银币刷属性帧 → 第 1 回合战斗帧（`CreatePlayerMsgSC(ally)`、`CreateMonsterMsgSC × 3`、`ThingBrushPropsMsgSC(ally)`、`BattleInitSC{levelid=trigger.param1, triggerId}`、`BattlePrepareSC{creatures={ally}, finished=1}`）。`CreatePlayerMsgSC` 每回合都推：上一回合 `Battle:destroy()` 会把我方从 thingTable 清掉，不补则下一回合 `BattlePrepareSC` 取不到生物、客户端不发 `BattlePrepareCS`（真机实测第二场卡死的根因）。
4. 建 `store.battle = {kind="arena", round=1, totalRounds, triggerId, levelId, ally, monsters, monsterIds, participants, endPending=false}`，后续 `BattlePrepareCS` 由 init.lua 既有路由 `battle.prepareReq` 处理（发 `BattleStartSC` 并挂 `endPending`）。

### 2.3 回合推进（心跳）

`logic/arena.lua` 在 `require` 时给 `logic.battle.tick` 包一层（带 `__arenaWrapped` 幂等标记）：只有 `store.battle.kind == "arena"` 走 `M.arenaTick(ctx)`，其它原样调用原 `battle.tick`。`init.lua:480-500` 心跳是 `require("logic.battle").tick(ctx)` 动态取函数，所以包装生效，**无需改 init.lua/battle.lua**。

每个心跳（`store.battle.endPending` 为真时）：
1. 掷胜负（见 §3）；胜则按 `active.prestige` 选本回合 loot（`battles[round].loots` 中 `prestige == 选中值` 的行，缺省回 `prestige=-1` 行），发奖并累计到 `active.rewards`。
2. **胜且还有下一回合**：推 `BattleEndSC{isEnd=0}`（弹 `ArenaNextWaitWnd`）+ 下一回合 `CreatePlayerMsgSC/CreateMonsterMsgSC/BrushProps/BattleInitSC/BattlePrepareSC` + 本回合奖励刷新帧；`active.round+1`、新 `store.battle`（`endPending=false`）。客户端回 `BattlePrepareCS` 后进入下一回合。
3. **最后一回合或失败**：推 `BattleEndSC{isEnd=1}` + `BattleResultSC{win, triggerId, rewards=累计奖励, mvps=参战角色, battleIndex=连胜-1}` + 刷新帧；清 `arena.active` 与 `store.battle`，记录 `lastBattleTrigger`；通关最高级时 `arena.level = max(level, levelIndex)`；失败 `stats.loses+1`、无奖励。
4. 同一会话 `sess.rewarded` 防重复结算；结算后 `store.battle=nil`，后续心跳不再出帧。

### 2.4 奖励发放与刷新帧

| 奖励类型 | 处理 | 客户端刷新帧 |
|---|---|---|
| `type=2 SILVER`（或 `type=5, id=0`） | 累加 `user.props[USER_PROP_SILVER]` + `user.silver` | `ThingBrushPropMsgSC{propID=USER_PROP_SILVER}`（1005） |
| `type=6 PRESTIGE`（`param1=值, param2=声望id`） | 写 `store.task.prestige[id] = max(旧覆盖, 种子值) + 值`（与 `part.lua`/`task.lua` 的 `PrestigePartSC` 同源） | `PrestigeRefreshSC`（1050，`task.buildPrestigePartSC`，升级时客户端自己弹提示/飘字） |
| `type=5 RESOUCE`（`param1=值, param2=资源id≠0`） | 累加 `store.resources[id].value` | `ResourceRefreshSC`（1043，`part.resourceEntries/buildResourcePartSC`） |
| 其它类型 | 只进 `BattleResultSC.rewards` 展示（当前竞技场配置未出现） | — |
| 每回合胜利 | `store.datas[104]`（`DATA_TOTAL_WIN_ARENA_U_D`）+1 | `DataRefreshSC`（1070） |
| 每回合胜利 | `achievement.recordEvent(store, "t10031", 1, 轻量ctx)`（贵族竞技场胜场） | 有 `ctx.respond` 时由 achievement 自行推 `AchievementUpdateSC`（心跳路径无 respond，只落库） |

`BattleResultSC.rewards` 是本次参战累计合并后的条目（同 `type:id` 合并 `num`），银币/声望/资源都能被 `BattleResultRewardWnd` 用 `UIRewardHelper.createRewardItemN(type,id,num)` 正确展示。

---

## 3. 离线规则 / 纯推断（客户端无明确配置，文档标注）

| 项 | 规则 | 依据/说明 |
|---|---|---|
| 每日参战上限 | `M.DAILY_LIMIT = 3` | 客户端 `DataPropID` 没有竞技场专属每日字段；`ArenaWnd:onSure` 只校验 `DATA_DAILY_LEFT_MONTH_U_D(31) > 0`。次数存 `store.arena.daily`，**换月（`worldTime` 变化）重置**（同 `recruit.lua` 的每日口径） |
| 体力 | 只做 `datas[31] > 0` 门禁，**不扣 31** | 31 是「每日可推进的游戏内月份」，被地图移动/休息共用；竞技场配置 `month=0`；离线版世界时间本来也不扣 31 |
| 胜率 | `rate = 0.5 + (我方平均等级 - 敌方等级) × 0.05`，夹在 `0.10 ~ 0.95` | 我方等级取 `sess.participants`（客户端 `BattlePrepareCS.creatures` 采信值）的 `CREATURE_PROP_LVL` 均值；敌方等级在 `battle.lvl[1..2]` 均匀随机。随机数用存档内 LCG（`store.arena.rngState`），`M.setSeed(store, seed)` 可注入种子 |
| 敌方单位 | 从 `MonstersConfig` 过滤：`lvl ∈ battle.lvl`、`model == JobConfig[occu].bfmodel`、`mainhand=0`、`hp=0`、`isWall=0`，按 id 升序缓存，随机起点取 3 个 | 配置只给了 `monsterDeck`（服务端私有表，离线无此表）；上述过滤避免客户端 `Monster:initConfig` / `EquipmentConfig:get(mainhand)` / 模型缺失崩溃。是**离线替身**，不冒充原版怪物组 |
| 竞技场积分 `points` | 每赢一回合 +1（`EnterArenaSC.prestige` 回显） | 客户端无积分协议/配置；`lastPrestige` = 上赛季归档积分或当前积分 |
| `arena.level` | 通关某级后提升到该级（1 基） | `EnterArenaSC.level` 回显；不做挑战前置解锁（客户端列表也不锁） |
| `battleIndex` | 最终结算时 = 本次连胜数 - 1 | `BattleResultRewardWnd.dec:94-99` 显示 `battleIndex+1` 连胜 |
| 角色经验 | 不发放（`mvps[].exp=0, realAddExp=0`） | 竞技场 loot 无经验；`BattleResultWnd` 按 `mvps` 显示角色，仅需 uid 有效 |

---

## 4. 存档结构（向后兼容：缺失字段 `M.ensure` 全部补默认）

```lua
store.arena = {
  seasonKey = "1:1",       -- arenaID:startMonth（当前赛季标识）
  seasonId = 1, seasonStart = 1,
  points = 0,              -- 本赛季竞技场积分
  lastPrestige = 0,        -- 上赛季积分（换赛季时归档；结算时也更新为当前 points）
  level = 0,               -- 本赛季已通关最高等级（1 基）
  lastCityID = 0, lastLevel = 0, lastPrestigeId = -1,
  daily = { day = <worldTime>, count = 0 },
  rngState = 0,            -- LCG 状态（可注入种子）
  stats = { wins = 0, loses = 0, runs = 0 },
  active = nil | {         -- 进行中的一次参战（断线/重放可幂等续推）
    cityID, arenaID, levelIndex, prestige, round, totalRounds,
    wins, cost, startedDay,
    battles = { {triggerId, monsterDeck, lvl, atk, def, loots}, ... }, -- 配置快照
    rewards = { {type, num, id}, ... },   -- 本次已发放累计（结算窗展示）
  },
}
store.battle = { kind = "arena", round, totalRounds, triggerId, levelId, ally,
                 monsters = {uid...}, monsterIds = {...}, participants = {uid...},
                 endPending = bool, rewarded = bool }   -- 复用 battle.prepareReq 会话结构
```

- 所有改动最终都落在 `store`（JSON 可序列化，无循环引用），`ctx.store_dirty` 在参战成功与每次心跳结算后调用；`router.dispatch` 的「回帧即脏」也会兜底。
- 旧档没有 `store.arena` 时按默认值建立；`store.task.prestige` 缺失时仅在发声望奖励时创建。
- 跨赛季（`seasonKey` 变化）：`lastPrestige = points`，`points/level` 清零，`active` 与 `kind=="arena"` 的 `store.battle` 作废。

---

## 5. 已知限制 / 风险

1. **JoinArenaSC 失败时客户端没有可见提示**：`RunGameState.dec:1744-1749` 失败分支只有 `printMsg` + 清 `UI_WAITING`；而 `ArenaWnd:onSure` 已先隐藏窗口。因此「每日 3 次用尽」/「声望等级不足」在真机上表现为窗口关闭、无弹窗（银币不足在 `ArenaWnd:onItem` 已被按钮置灰挡住）。若要可见提示需客户端补丁，或由 Lead 决定调整 `M.DAILY_LIMIT`。
2. **依赖包装 `battle.tick`**：不改 `battle.lua`/`init.lua`，在 `arena.lua` require 时包装 `logic.battle.tick`（只拦 `kind=="arena"`）。若将来 Lead 改成在 init.lua 里缓存 `battle.tick` 函数引用（而非动态取），包装会失效；请保持 `require("logic.battle").tick(ctx)` 调用方式。
3. **客户端异常被 LocalSocket pcall 吞掉**：与现有 `battle.lua` 相同，最终 `BattleSkipCS` 回的 `BattleEndSC{isEnd=1}` 会让客户端 `BattleManager.endBattle` 在 `curBattle_==nil` 时抛错（`server.lua` 的 `pcall(self.listener_, ...)` 接住），不影响已完成的结算/界面恢复。
4. **断线/杀进程残留会话**：若在 `BattlePrepareCS` 之后、心跳结算之前杀进程，`store.battle{kind="arena", endPending=true}` 会留在存档；下次登录第一拍心跳会按现有 `battle.lua` 同样机制补发结算帧（可能弹结算窗）。与现有普通战斗的限制相同；彻底解决需在登录/心跳层清理 `store.battle`（Lead 可在 `login.lua` 登录响应时把 `kind=="arena"` 的 `store.battle`/`store.arena.active` 清掉，见 §6）。
5. **敌方替身**：原版 `monsterDeck` 是服务端私有表，离线用 `MonstersConfig` 过滤出的 3 个合法行代替；不影响胜负/奖励（服务端权威判定）。
6. **胜率/次数/积分/敌方数量均为离线规则**（见 §3），客户端无对应配置可抄；数值都集中在 `arena.lua` 顶部常量（`DAILY_LIMIT/ENEMY_COUNT/BASE_WIN_RATE/LVL_WIN_STEP/MIN_WIN_RATE/MAX_WIN_RATE`），便于 Lead 调整。
7. **未实现**：在线 PVP 匹配、竞技场排行、赛季结算发奖（`lastPrestige` 仅归档积分）、AncientArena / SoloArena（不同协议/模块，不在本任务范围）。
8. **战斗渲染警告（Lead 真机复测）**：接入 `CreatePlayerMsgSC` 后连续两场均可完整结算，但客户端仍会打印 `SkeletonRenderer.luac:33 invalid cobj addChild`、`descent.luac:36 ipairs(nil)`、`Renderer.luac:24 invalid cobj removeFromParentAndCleanup` 等 pcall 吞掉的渲染警告；不影响 `BattlePrepareCS→BattleStartSC→心跳结算→BattleResultSC` 与奖励/界面恢复。属于客户端战斗表现层遗留，未在本批继续深修。

---

## 6. 给 Lead 的集成清单

1. **合并路由**：`服务端/logic/init.lua` 的 `modules` 列表加入 `"logic.arena"`（顺序放哪都行；建议追加在末尾）。合并后自动注册 2 条路由：
   - `(C.cmd.MAP=3003, eEnterArenaCSC=1004)` → `arena.enterArenaReq`
   - `(C.cmd.MAP=3003, eJoinArenaCSC=1005)` → `arena.joinArenaReq`
   - `CMD_MODULE` **已登记** `[C.cmd.MAP] = { mod="MapMsg_pb", tbl=C.pb.Map }`，**无需新增 cmd 模块**。
2. **CLASS_OVERRIDE（建议补，不补也能跑）**：`MapMsg_pb` 的枚举名 `eEnterArenaCSC/eJoinArenaCSC` 去掉 `e` 后是 `EnterArenaCSC/JoinArenaCSC`，与消息类 `EnterArenaCS/JoinArenaCS` 对不上，`parseRequest` 返回 nil。本模块 handler 有 `ctx.raw` 自解码兜底（测试 §I 已验证），但建议在 `init.lua CLASS_OVERRIDE.MapMsg_pb` 补：
   ```lua
   eEnterArenaCSC = "EnterArenaCS",
   eJoinArenaCSC  = "JoinArenaCS",
   ```
   补完后 `测试/logic-arena.lua` 第 I 节第一条断言（`Logic.requestClassName(...) == nil`）会变为非 nil → 请把该条断言改成 `== "EnterArenaCS"` 或直接删除该条（其余断言不受影响）。
3. **登录 / 心跳**：
   - 心跳无需改动（`init.lua` 已在 `isHeart` 里调 `battle.tick(ctx)`，arena 的包装会自动接管）。
   - 可选加固（推荐）：在 `login.lua` 构建登录响应时清掉残留的竞技场会话，避免杀进程后首拍心跳补发结算帧：
     ```lua
     if type(store.battle) == "table" and store.battle.kind == "arena" then store.battle = nil end
     if type(store.arena) == "table" and store.arena.active ~= nil then store.arena.active = nil end
     ```
     若不清，行为与现有普通战斗残留一致（见 §5.4）。
4. **不需要**改 `battle.lua` / `part.lua` / `thing.lua` / `const.lua` / `store.lua`；本模块只读调用 `battle` 暴露的 `_creatureProps/_battleProps/MON_UID_BASE/ENEMY_TILES/ALLY_TILE/allyUid/levelIdOf/participants`。
5. **验收建议（真机）**：进入城市 307/551/569（地图点 307/551/569）→ 点竞技场 → 应弹 `ArenaWnd` 且列出 3 个等级（银币 50/100/200、奖励描述来自客户端 `ArenaConfig`）→ 选 1 级点报名 → 银币减少 50、进入战斗（敌方 3 个替身怪）→ 心跳后弹下一回合 → 3 回合后弹结算窗（连胜 3、奖励银币 120 + 声望 1..6 各 +12）→ 关窗回主界面；声望页签对应声望数值增加；再点竞技场/重登后次数与积分保持。

---

## 7. 测试

- 命令：`powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter arena`
- 结果：`PASS logic-arena.lua`，**273 条断言全部通过**（覆盖：路由导出、开窗成功/无配置城市/赛季未到/不存在城市、参战成功扣费+次数+战斗起始帧+JSON 存档往返、3 回合连战（`BattlePrepareCS→BattleStartSC→心跳 isEnd=0→下一回合→最终 ResultSC`）、每回合 `CreatePlayerMsgSC` 重建我方实体、奖励只发一次、声望/资源/DataPart/成就刷新、失败回合立即收尾、银币恰好花光后发奖不被 `ensureUser` 50000 兜底污染、10 类错误分支（银币不足/银币为 0/次数用尽/非法等级/非法城市/赛季未开/体力 0/无阵容/声望门槛/非法声望）、声望门槛满足与选中 loot 行、level 3 资源奖励、幂等重放/进行中冲突、赛季切换归档与跨月重置、随机种子可注入与等级影响胜率、无 CLASS_OVERRIDE 时 raw 解码兜底）。
- 全量：`测试/logic-run.ps1` → **ALL PASS: 35 script(s)**（含并行期间其他子代理新增的 alchemy/services/workskill/achievement-hooks 等脚本；跑全量时曾遇到 `logic-v6-achievement-hooks.lua` 在并行写入中瞬时失败，其负责人修好后复跑全绿，与本模块无关）。

## 8. Lead 集成与真机验收状态（2026-12-17）

- 已完成：`init.lua modules` 加入 `"logic.arena"`；`CLASS_OVERRIDE.MapMsg_pb` 补 `eEnterArenaCSC/eJoinArenaCSC`；登录清理残留 `store.battle.kind=="arena"` 与 `store.arena.active`；测试 §I 同步为「已登记 + 强制 raw 兜底」。
- 已完成：每回合 `CreatePlayerMsgSC` 重建我方实体（见 §2/§5.8），修复连续战斗卡死。
- MuMu 真机：进入城市 307 → `ArenaWnd` 显示 3 档（50/100/200 银币）→ 1 档参战扣 50 → 3 只替身怪 → 客户端自动 `BattlePrepareCS` → 心跳连胜 3 回合 → `BattleResultSC`/胜利窗（3 连胜、银币 +200、声望奖励）→ 连续第二场同样完整结算。
- 当前 APK：1,054,223,194 字节，SHA256 `9b1f5b105acd616579babc2379cc3e69f963c9ff0f70cdf59eea8b6b4626b445`。
