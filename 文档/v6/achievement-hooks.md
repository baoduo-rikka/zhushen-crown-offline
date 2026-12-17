# v6 成就系统业务事件埋点（achievement hooks）

> 负责：achievement-hooks-dev（首轮）；Lead 于 2026-12-17 补完 `growth.lua`/`marriage.lua` 两项收尾。首轮作用域：`服务端/logic/achievement.lua`、`task.lua`、`trade.lua`、`castle.lua`、`battle.lua`（仅加埋点/派生刷新，不改业务规则）；新增 `测试/logic-v6-achievement-hooks.lua` 与本文档。

## 0. 一句话结论

成就真实定义核对完毕：`GOALS` 20 项 / 60 个目标 ID 与客户端 `goal.luac` 对应，其中 `40023/40043` 的阈值与派生口径按真实 `targetLib.num=1` 修正。已在 **任务完成（按真实 `stars` 盾数 4/5/7/8）**、**启航节资源兑换成功**、**建筑升级派生**、**历练出发**、**战斗胜利后的派生等级** 接入埋点/派生刷新；`recordEvent` 在活跃目标进度真实变化时补推 `AchievementUpdateSC(7002/1003)`。Lead 收尾又完成 **10013 主战队高级职业人数派生** 与 **完婚 t40012/t40022**。未实现的打造/强化/神器/传家宝/炼金/神像/竞技场/诸神试炼等目标保持 0，不伪造进度。新测试 142 条断言全 PASS，既有 `logic-achievement` 557 项全 PASS。

## 1. 真实目标定义核对（`achievement.lua` vs 客户端 `goal.luac`）

依据：`新包_2.1.36.87091/decrypted/assets/src/app/cfg/data/goal.luac` 的 `goal`/`targetLib`，中文文案在 `String1.luac`（`SCRIPTS_GOAL_GARGET_DES_<targetId>`）。`GOALS` 形如 `{目标ID, 分类, 时限月, 奖励组, {{明细目标ID, 展示阈值, 评估key}}}`。

- 真实目标 ID：20 个成就 `1001..1005/2001..2005/3001..3005/4001..4005`；60 个明细目标 ID 与 `targetLib` 全部命中（无缺/无多）。
- 阈值：`type=19` 的明细目标 `targetLib.num` 与 `GOALS` 展示阈值逐项一致：
  - `10011=15`（4盾+任务）、`10021=20`（5盾+）、`10041=30`（7盾+）、`10051=40`（8盾+）
  - `20021=3`（打造3次装备）、`30012=2`（参加2次启航节）、`30013=2`（商会任务2次）、`30022=6`（游历6次）、`40012=5`、`40022=25`、`40013=1`、`40032=5`、`40052=8` 等。
- **已修正的两处口径错误**（`achievement.lua:94,96,208-219,239-240`）：`40023`、`40043` 的 `targetLib` 为 `type=19,num=1`，文案是「任意结婚对象的爵位达到伯爵/公爵」，不是「拥有 N 名伯爵/公爵」（`40032=5`、`40052=8` 才是人数）。原实现用 `titleAtLeast3/4` 且阈值 3/4 会误要求 3 个伯爵/4 个公爵。现改为 `spouseTitleAtLeast3/4`：只统计 `actor.spouseUid` 指向真实配偶且配偶 `ACTOR_PROP_TITLE(155) >= 3/4` 的角色数，阈值 1；`titleAtLeast3/4` 仍保留给 `40032/40052`。
- **保留的数据不一致（未改）**：`20041` 客户端 `targetLib.num=10`，但中文文案写「拥有12个至少4级改造属性」，`GOALS` 继续用 12（与用户可见文案一致）；该目标依赖未实现的改造属性系统，保持 0。其余 `type=1/2/3/...` 派生目标沿用既有 key（等级/建筑/爵位/声望）。
- `RECORD_EVENTS`（`achievement.lua:324-336`）60 个明细目标 ID 齐全；文案为离线归纳，与 `String` 真实文案含义一致（本次已按真实目标名补齐核对，未改 ID）。
- `recordEvent` 规则（`achievement.lua:297`）：只接受真实明细目标 ID（数字或 `"tNNNNN"`）；`nil` 增量视为 1；`0/负数/小数/NaN/inf/非数字` 全部拒绝且不改状态；不做内置去重，**幂等由调用方真实状态机保证**（见 §3）。计数器不封顶，`refresh` 展示值封顶在 `targetValue`。

## 2. 达标判定与 `AchievementUpdateSC` 推送

- `refresh`（`achievement.lua:350`）：仅有 `status==1` 的活跃目标会被重算；三明细全达标时 `1→2`、清 `curGoal`、追加 `finishedGoals`；奖励仍必须由 Take 显式领取（未改）。
- 客户端：`RunGameState.luac:452` 把 `1003` 绑定到 `AchievementPartSC` 结构，`RunGameState.luac:3343-3351` 的 `AchievementUpdateSC` 仅调用 `AchievementPart:update(ret)`（整包覆盖），不打开窗口、不依赖成就窗已打开，任意时机收到都安全；`AchievementWnd` 只在打开/操作时重绘，所以推送不是必须，但能让缓存即时更新。
- 实现：`achievement.lua:250-294` 增加 `activeSnapshot`（当前活跃目标/curTargets/finishedGoals 快照）、`pushUpdate`、`M.sync(store, ctx)`；`recordEvent` 在 `refresh` 前后比较快照，只有**活跃目标可观测进度/状态真的变化**且 `ctx.respond` 可用时才追加一条 `7002/1003`，并设 `synced=true`。无活跃目标、未传 `ctx` 时只落库不出帧（避免每拍心跳/每个业务响应多推）。业务模块调用 `recordEvent` 时只传 `{respond=ctx.respond}` 轻量 proxy，不重复触发 `store_dirty`；持久化依赖各模块原有 `store_dirty` / router 的「回帧即脏」。
- 已接线推送点：`recordEvent`（外部钩子）、`sync`（建筑升级/战斗结算）、`buyTitleReq`（`achievement.lua:696,712`，购买爵位使外交派生目标变化时在业务帧末尾补推）。

## 3. 各模块埋点清单

| 目标 ID（真实） | 真实定义 | 触发点（文件:行） | 幂等/去重 | 说明 |
|---|---|---|---|---|
| `t10011`（阈值15） | 完成15个4盾及以上任务 | `task.lua:616` `recordTaskDoneAchievement`，由 `completeTask`（`:677`）与 `completeMainlineTask`（`:774`）在写入 `t.finished` 后调用 | 入口 `if t.finished[taskId] then return false`；一次完成只调一次 | 按 `TaskConfig.stars`（客户端 `TaskWnd.luac:307-336` 以 `stars` 画难度盾）判定：`stars>=4` 记；3盾及以下不记；主线行 `stars=0` 不记 |
| `t10021`（20） | 完成20个5盾及以上任务 | 同上 | 同上 | `stars>=5` 时与 `t10011` 同时累计（「及以上」累计口径） |
| `t10041`（30） | 完成30个7盾及以上任务 | 同上 | 同上 | `stars>=7` |
| `t10051`（40） | 完成40个8盾及以上任务 | 同上 | 同上 | `stars>=8` |
| `t30012`（2） | 参加2次启航节（进行交易） | `trade.lua:524-533` 的 `shopBuyReq` `kind==2` 兑换成功分支（扣料/产出/回包均完成后） | 每次真实成功兑换请求被完整执行一次才记 1；失败(`fail`) 分支提前 return 不记；普通装备/资源购买不计 | 依据：`global.luac:1143` `SINGLEDAY_SHOP=2`（注释交易节）+ `ShopOpenSC.type=2` 分窗 `RunGameState.luac:2074` + 配置 `SCRIPT_CONST_CITYBUILDINGS_SINGLEDAYSHOP="启航节"`；`trade.lua` 的 type=2 行即 SINGLEDAY_SHOP 资源兑换 |
| `t30022`（6） | 进行6次游历 | `castle.lua:1283-1302` 的 `setOutPracticeReq` 成功出发后 | 记录变更前 `d.status`，只有 `prevStatus ~= SETOUT` 且教师/学生至少一人 >0 才记 1；重复/调整已外出槽、召回、时间结算、空队伍不记 | 依据：游历 = 训练所历练（`SCRIPT_STATUS_DES_16021` 等「游历事件」即 practice events，`castle.lua` 注释与客户端页面一致）；在「出发」状态迁移时计数 |
| 派生：`20011/20031/30011/30021/30031/30041/30042/30051` 等 | 铁匠铺/市场/训练所/神殿/城堡/炼金工坊等级、≥9级建筑数 | `castle.lua:363-372` `levelUpReq` 成功升级后调 `achievement.sync(store,ctx)`；`achievement.lua:234-245` 的 `measure` 直接读 `store.castle.buildings` | 纯派生、无计数器；失败/到顶分支提前 return | 不再需要为建筑升级写计数器 |
| 派生：`10023/10043/10053`（队伍最高等级）等 | 队伍有成员 ≥60/80/100 级 | `battle.lua:765-782` `tick` 胜利奖励（经验/升级/银币/掉落）入档后调 `achievement.sync(store,nil)`；若变化追加一帧 `7002/1003` 到返回帧数组 | `tick` 本身 `sess.rewarded`+清 `store.battle` 幂等；失败(`win==false`)不调用 | 普通战斗胜利没有对应真实成就目标；4/5/7/8盾任务次数不在这里记，避免与任务完成路径重复 |
| 派生：`40013`（爵位购买1次）、`40032/40052`（伯爵/公爵人数）、`40023/40043`（配偶爵位） | 爵位相关 | `achievement.lua:652` `buyTitleReq` 成功路径已有 `refresh`，本次加快照比较，必要时推 `UpdateSC` | 购买校验已拒绝重复/越级/余额不足 | `titlePurchases/titleAtLeast*/spouseTitleAtLeast*` 均由真实 `store.titles`/`store.actors` 派生 |
| 派生：`10013`（主战队 6 个高级职业） | 队伍中三阶/精英职阶角色数 | `achievement.lua measure("advancedJobActors")`；`growth.changeJobReq` 成功后 `achievement.sync` | 纯状态派生，不写 `t10013` 计数器；换队/退队后重算自然减少 | 离线口径：主出战组 `groupId=0` 中 `growth.JOBS[jobId].defSlot>=3`；候补组不计入 |
| `t40012`（帮助团员结婚5次）、`t40022`（城堡主厅联姻25次） | 真实完婚次数 | `marriage.chooseWeddingGiftReq` 成功分支 `giftSc(E_OK)` 后、`dirty(ctx)` 前 | `doneLetter` 幂等分支提前返回；只在首次状态迁移成功时各记 1 | 离线只有这一条婚礼流程，二者同源同计；真机已验证各 +1 |

### 3.1 核对后**不改/不埋**的模块与目标（透明说明，不伪造）

- `inventory.lua`：仅实现装备穿戴/卸下/替换（`EquipmentCS`）与丹药使用（`DrugActorCS`），**没有强化/改造/附魔/神器系统**；真实目标 `t20012(+3装备)`、`t20042(+6装备)`、`t20022(双改造属性)`、`t20032/20041/20052(改造属性等级/数量)`、`t20043/20053(神器)` 均无对应真实状态，保持 0。穿戴装备本身不对应任何真实明细目标，故 `inventory.lua` 未加钩子。
- `trade.lua` 装备购买（`kind==0`）与普通资源购买（`kind==1`）不是「打造」；真实目标 `t20021 打造3次装备`（`type19 param112`）对应铁匠铺/工坊打造系统（`workskill/workshop` 未实现），保持 0；没有把购买冒充打造。
- `battle.lua` 普通胜利不记 `t10031`（贵族竞技场，`arena.lua` 未实现）；`t10032/10042`（要塞勋章）、`t10033/10052`（诸神试炼）、`t10012/10022`（同时占领城堡）、`t30013`（商会任务，`TaskConfig` 无可靠「商会」字段可分类）、`t30023`（重点培育，客户端重点培育槽协议未实现）、`t30032/30033`（神像/拜祭）、`t30043`（10级神像）、`t30052/30053`（炼金）、`t40011/40033/40041/40042/40051/40053`（声望等级/血统百分比，声望与血统系统缺失可靠阈值）保持 0。
- `t40012/t40022` 已在 Lead 收尾接入（见 §4）；`10013` 已改为队伍状态派生，不再保持 0。

## 4. Lead 收尾（2026-12-17 已完成）

- **growth.lua / 10013**：`achievement.measure` 新增 `advancedJobActors`，按主出战组 `groupId=0` 中 `growth.JOBS[jobId].defSlot>=3` 的角色数派生；`M.changeJobReq` 真正成功、`pushSkills(ctx, actor)` 之后调用 `achievement.sync(store, ctx)`。不写 `t10013` 计数器，换队/退队/转职均重算当前状态。
- **marriage.lua / t40012+t40022**：`M.chooseWeddingGiftReq` 成功完婚分支 `giftSc(E_OK, "")` 后、`dirty(ctx)` 前各 `recordEvent +1`；上方 `doneLetter` 幂等分支直接返回，不会重复计数。`40023/40043` 仍由 `spouseTitleAtLeast3/4` 自动派生；生产/自动受孕无对应真实目标，不记。
- **真机验证**：MuMu 完成一次真实婚礼后 `t40012=1/t40022=1`，进程重载后保持；测试 `logic-v6-family-seed` 增加「重放婚礼不重复计数」断言。
- 可选后续：`arena`/`alchemy`/`temple` 的 `t10031/t30052/t30032` 等按对应真实成功点补 `recordEvent` 或 `measure`。

## 5. 局限与风险

1. 离线事件口径为透明归纳：真实目标 ID/阈值/奖励为客户端配置，但「什么算一次 4 盾任务完成」「一次兑换=一次启航节参与」「一次出发=一次游历」是离线规则，不保证与原联网服埋点逐事件一致。
2. `UpdateSC` 推送只更新客户端 `AchievementPart` 缓存，客户端 `AchievementWnd` 不监听该帧重绘已打开窗口（源码 `AchievementWnd.luac` 仅在打开/Start/Take 时刷新）；重开窗口即可看到最新进度。若真机希望开窗中实时刷新需客户端补丁，本轮未动客户端。
3. 未实现玩法目标永远显示 0 进度（见 §3.1）；`20041` 的 `targetLib.num=10` 与文案 12 冲突按文案 12 保留。
4. 战斗胜利钩子只做派生刷新，不直接累计盾数任务；若未来 `task.tick` 未接到心跳，任务完成会延迟到打开任务栏/调用 tick，此时 `t10011` 等也随任务完成才累计（属于任务系统既有集成缺口，`init.lua` 不在本任务写域）。
5. `recordEvent` 自身不提供全局事件去重键；调用方必须在真实状态迁移成功后调用一次（已在 §3 逐点保证）。

## 6. 测试与验证

- 新增：`测试/logic-v6-achievement-hooks.lua`（142 条断言），覆盖：
  - A 真实目标定义/阈值、修正后的 `40023/40043` 配偶爵位派生；
  - B `recordEvent` 非法增量拒绝、活跃目标进度/达标推 `UpdateSC`、编码解码（`AchievementPartSC` 20 项/curTargets）、Take 只发一次、`Store.encode/decode` 往返保持；
  - C `completeTask` 按真实 `stars` 3/4/5/7/8 盾累计（及以上累计）、重复/失败/主线 `stars=0` 不记、活跃目标经任务完成达标并推帧、Take 一次；
  - D 启航节兑换失败不计、成功计 `t30012`、普通装备购买不计、goal 3001 端到端达标推送；
  - E 建筑升级派生目标达标/失败不推、`sync` 帧可编码；历练出发 `t30022` 首次计 1、重复调整不记、召回/时间结算不记、再次出发 +1、空队伍不记；
  - F 战斗胜利升级使 `10023` 达标并追加 `UpdateSC`、普通胜利不伪造盾数、重复 tick 幂等、失败战斗不推不改；
  - G `10013` 主战队高级职业人数派生：候补组不计、退队减少、转回二阶减少、不写事件计数器。
- 回归命令与结果（本机 PowerShell + LuaJIT）：
  - `logic-run.ps1 -Filter v6-achievement` → `logic-v6-achievement-hooks.lua: PASS 142`，`ALL PASS: 1 script(s)`。
  - `logic-run.ps1 -Filter achievement` → `logic-achievement: 557 passed, 0 failed` + hooks 142 PASS。
  - `logic-run.ps1 -Filter v6-family` → `logic-v6-family-seed: PASS 71`（含完婚成就与重放幂等）。
  - 全量 `logic-run.ps1` → **ALL PASS: 35 script(s)**。
