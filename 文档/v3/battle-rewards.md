# 战斗结算真实奖励（battle.lua v2）

范围：`服务端/logic/battle.lua`、`测试/logic-battle.lua`。未改其它文件。

## 1. 结算协议（客户端源码依据）

客户端明文源码根：`诸神/新包_2.1.36.87091/decrypted/assets/src/app/`。

- **BattleResultSC**（`BattleMsg_pb`，cmd 3002 / sub 1010）
  - 字段：`[1] win`、`[2] triggerId`、`[3] rewards repeated Reward{type,reward1,reward2}`、`[5] mvps repeated Mvp{actorUId,mvpFlg,killCount,exp,realAddExp}`。
  - 读取：`battle/BattleManager.luac:292-363` `BattleResultSC(ret)`：
    - `bWin = (ret.win == TEAM.ALLY)`（`TEAM.ALLY = 0`）。
    - `rewards` → `{type=v.type, num=v.reward1, id=v.reward2}`（310-313）。
    - `mvps` → `{uid=v.actorUId, exp=v.realAddExp, mvpFlg=v.mvpFlg}`（332-342）。
- **REWARD_TYPE**（`base/global.luac:1084-1106`）：EXP=1、SILVER=2、CRYSTAL=3、GOODS=4、RESOUCE=5、PRESTIGE=6、LOOTGROUP=9、ENCHANTMENT=13…
- **结算窗奖励列表** `windows/battle/BattleResultRewardWnd.luac:121-134`：
  - `type==1(EXP)` / `type==22(CUSTOMIZE)` 跳过；其余 `UIRewardHelper.createRewardItemN(v.type, v.id, v.num)`；GOODS 走 `EquipmentConfig:get(id)`。
  - 这意味着 **SILVER 的 id 不用填**（`num=reward1` 即数量），**GOODS 需要 `id=reward2`、`num=reward1`**。
- **参战角色经验与升级** `windows/battle/BattleResultWnd.luac`：
  - `updateItemExpEffect`（244-316）：`curExp = actor:getProp(ACTOR_PROP_EXP)`、`curlevel = getProp(CREATURE_PROP_LVL)`、`levelInfo = LevelUpConfig:get(curlevel)`；旧经验 `exp = curExp - addExp`，为负时按 `LevelUpConfig:get(level).exp` 逐级回退。
  - `onLevelUp`（339）：`if GameApp.curBattle_ or body.isSweep then lvupActors_.insert(body)`。BattleEndSC 先销毁 `curBattle_`，所以升级帧必须 **`isSweep=true`**，否则被丢弃。
  - `showLevelUPDetail`（345-508）：直接索引 `detail.props[CREATURE_PROP_LVL/HP_MAX/STR/DEX/AGI/VIT/PER/WIL].oldVal/newVal`，**8 个 propId 缺一个就 nil 索引崩溃**。
- **升级详情帧 ActorLvlPropIncreasedSC**（ThingMsg_pb，sub 1033）：
  - `net/RunGameState.luac:1161-1184`：`props` → `{propId, oldVal, newVal=v.newVla}`（注意 protobuf 字段名拼写就是 `newVla`），`isSweep` 透传，派发 `ACTOR_LEVLE_PROPINCREASE`。
  - 帧字段（`logic-pb-schema.json`）：`uid(1)` `props(2, repeated LvlProp)` `skillProps(3)` `isSweep(4)`；`LvlProp{propId=1, oldVal=2, newVla=3}`。
- **属性编号**（ThingPropID）：`HP_MAX=4, LVL=5, STR=9, DEX=10, AGI=11, VIT=12, PER=13, WIL=14, ACTOR_PROP_EXP=134, USER_PROP_SILVER=251, USER_PROP_CRYSTAL=252`（以 const.lua 枚举为准）。
- **掉落道具入包**：
  - `CreateGoodsSC`（ThingMsg_pb，sub 1019）：`thing/thingfactory.luac:391-432`，`required` 字段 `uid / goodsId / num / params`；`GoodsType.EQUIP=1`，走 `EquipmentConfig`。
  - `PackageAddItemSC`（sub 1028）：`thingfactory.luac:652-660`，`items` repeated uid → `packagePart:addItem(goods)`。
  - `RunGameState.luac:76/84` 注册 `eCreateGoods=1019`、`ePackageAddItemSC=1028`。
- **银币/水晶刷属性**：`ThingBrushPropsMsgSC`（sub 1067），uid 必须是 `user.uid`（填角色 uid 会静默 return，见 `thingfactory.luac:311-335`）。
- **收尾**：`BattleResultWnd:onClose` → `BattleSkipCS`；`battle.lua skipReq` 清 `store.battle` 并回 `BattleEndSC{resvered=1,isEnd=1}`。

## 2. 实现（battle.lua）

### 2.1 帧顺序（心跳 tick 一次发出）
1. 每个参战角色：`ThingBrushPropsMsgSC{uid=actor, propID={ACTOR_PROP_EXP, CREATURE_PROP_LVL}, intValue={newExp,newLvl}}`
2. 若升级：`ActorLvlPropIncreasedSC{uid, isSweep=true, props=8项}`（LVL 用 old→new；HP_MAX/STR/DEX/AGI/VIT/PER/WIL old=new=当前值）
3. 掉落入档后：`CreateGoodsSC` × N + `PackageAddItemSC{items}`
4. `BattleEndSC{resvered=0,isEnd=1}`
5. `BattleResultSC{win, triggerId, rewards, mvps}`
6. `ThingBrushPropsMsgSC{uid=user.uid, propID={SILVER(,CRYSTAL)}, intValue={silver(,crystal)}}`（排最后）

### 2.2 奖励规则（配置优先 + 保底，可复现）
`M.computeRewards(sess, trigger)`：
- 银币 = `max(DEFAULT_SILVER=200, LootConfig(trigger.explore_reward) 里 type=2 合计, 怪物行 silver × 只数, param 怪 silver 合计)`
- 经验 = `max(DEFAULT_EXP=60, 怪物行 exp × 只数, param 怪 exp 合计)`
- 水晶 = `LootConfig` type=3 合计（入 `user.crystal`）
- 掉落 = `LootConfig` type=4(GOODS)：每项 `{goodsId=id, num}`，入 `store.things[allocUid] = {uid, kind="goods", goodsId, count, params={}}`
- 其他 loot 类型（资源 5 / 声望 6 / 嵌套组 9 / 附魔 13 等）只进 `rewards` 供结算窗展示，**不入账**（保守，见 §4）
- 无配置时：银币 200 / 经验 60 / 无掉落（旧测试断言不变）

经验与升级 `M.addActorExp(actor, addExp)`：按 `LevelUpConfig[level].exp` 逐级扣，缺下一级配置视为满级并把余经验封顶在 need（不越界）。

### 2.3 幂等 / 失败
- `sess.rewarded` 置位 + `store.battle = nil` 双保险；`prepareReq` 增加 `if sess.endPending then return nil end`，重复 PrepareCS 不会重开。
- `sess.win == false`：`r.win=1(TEAM.ENEMY)`，rewards/mvps 为空，不发任何属性/升级/掉落帧、不入账、不入包；仍发 `BattleEndSC` + `BattleResultSC` 走完结算窗。
- 结算末尾 `ctx.store_dirty()`；日志 `[BATTLEDBG] reward win=... trigger=... silver=... exp=... crystal=... items=... levelups=... actors=...`。

### 2.4 导出供其它逻辑复用
`M.lootRewards(groupId)`、`M.computeRewards(sess, trigger)`、`M.participants(sess)`、`M.addActorExp(actor, addExp)`、`M.buildGoodsFrames(things)`、`M.cfgGet(name, id)`。

## 3. 测试
`测试/logic-battle.lua` 新增 F–J：
- F 奖励规则（配置优先 + 保底 + `addActorExp` 升级）
- G 胜利发奖入档（银币 1000→1300、水晶 10→11、角色 1→4 级余 5 经验、掉落 2302000×2 入 `store.things`、8 项升级帧、结算帧字段、brush 帧顺序与 uid、`store_dirty`）
- H 幂等（清空后 tick= nil；`rewarded` 残留会话 tick = nil；数值不变）
- I 失败（`win=false` 无 rewards/mvps/无帧/无入账）
- J 收尾（`BattleSkipCS` → `BattleEndSC{resvered=1,isEnd=1}`、`store.battle=nil`、不重复发奖）

结果：`logic-run.ps1 -Filter logic-battle` → **166 项断言全部 PASS**；全量 → **15 脚本 ALL PASS**。

## 4. 遗留风险 / 需 Lead 决策
1. **登录重放掉落**：`login.lua` 目前不重放 `store.things`。本会话入包的道具在下次登录后客户端背包里看不到（存档有），除非 login 侧在登录后调用 `battle.buildGoodsFrames(...)` 或 `PackageSC` 重放 `store.things`。需 Lead 在 login 范围补（我未改 login.lua）。
2. **道具结构**：`store.things[uid] = {uid, kind="goods", goodsId, count, params={}}` 是保守结构；`thing.lua`/`trade.lua` 目前没有现成的「发包入包」函数可复用。若后续背包/商店模块定了统一结构，应以那边为准并同步 `buildGoodsFrames`。
3. **战斗胜利判定**：离线自动判胜，默认 `win=true`；`sess.win=false` 仅由外部置位触发失败路径（目前没有真实失败流程）。
4. **Loot 嵌套/资源类**：type=5/6/9/13 仅展示不入账，避免猜错货币/资源结构；如需入账需补对应的 part 推送帧。
5. **满级经验封顶**：`addActorExp` 在无下一级配置时把余经验封顶在 need；若线上 LevelUpConfig 最大 150 级，满级后经验值不再增长，符合保守策略。
6. **配置来源**：纯 Lua 单测无客户端配置，走 `rawget(_G, name)` + `pcall`（`TriggersConfig/MonsterConfig/LootConfig/LevelUpConfig`）；真机全局配置名若有差异需核对 `cfgGet`。
7. **MVP 标记**：`mvpFlg` 现在统一 0（不做 MVP 评选）；若客户端窗口对 MVP 有强展示需求再补。
8. **未改共享文件**：本轮未改 `login.lua/init.lua/thing.lua/store.lua/world.lua`；`文档/v3/battle-rewards.md` 即本文件。
