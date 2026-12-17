# v6 · 装备强化 / 打造 / 改造 / 分解 / 附魔（WorkSkillMsg 3011）实现说明

> 模块：`服务端/logic/workskill.lua`  单测：`测试/logic-workskill.lua`（199 断言）
> 协议模块：`WorkSkillMsg_pb`，cmdID = `GlobalMsgDef_pb.eWorkSkillMsg` = **3011**
> 客户端依据目录：`诸神皇冠_反汇编/decrypted/assets/src/app`（下文行号均指 `.dec/.luac` 明文）。

## 0. 总览

| # | 协议（请求 subID → 回包 subID） | 状态 | 说明 |
|---|---|---|---|
| 1 | `WorkSkillFortifyCS` 1002 → `WorkSkillFortifySC` 1011 | ✅ | 成功换装备 ID（`nextid`），失败 `eErrForityFailed(19)` 仍扣消耗 |
| 2 | `WorkSkillReformCS` 1003 → `WorkSkillReformSC` 1007 | ✅ | 按 `groupid` 加权随机写入改造槽 `params[0..2]` |
| 3 | `WorkSkillReformWashCS` 1004 → `WorkSkillReformWashSC` 1008 | ✅ | 消耗改造行 `needRes` + REFORMNUM 次数或资源 98；先发 `RemodelingSC(1017)` |
| 4 | `WorkSkillReformClearCS` 1006 → `WorkSkillReformClearSC` 1010 | ✅ | 回炉：清改造 + 还原原始 ID，返还 `disres` |
| 5 | `WorkSkillComCS` 1016 → `WorkSkillComSC` 1016（同 subID） | ✅ | 返还：同回炉，`comLoot` 缺失时回落 `disres` |
| 6 | `WorkSkillDischantCS` 1015 → `WorkSkillDischantSC` 1015（同 subID） | ✅ | 删除装备、发 `PackageRemoveItemSC`、产出资源/银币、`split` 装备入包 |
| 7 | `WorkSkillFormulaCS` 1001 → `WorkSkillFormulaSC` 1012 | ✅ | 需已解锁 + 铁匠铺等级 + `needRes`，产出装备入包，记成就 `t20021` |
| 8 | `WorkSkillFormulaUnlockCS` 1013 → `WorkSkillFormulaUnlockSC` 1014 | ✅ | 幂等；消耗 `unlockNeed`（`unlockres=0` 为银币），写 `store.formulas` |
| 9 | `WorkSkillEnchantmentCompoundCS` 1018 → `WorkSkillEnchantmentCompoundSC` 1019 | ⚠️ 部分 | 3 的倍数合成；先 `SyncEnchantmentSC` 再回结果；升级规则为近似（见 §9） |
| 10 | `WorkSkillEquipEnchantmentCS` 1020 → `WorkSkillEquipEnchantmentSC` 1021 | ✅ | 校验词条槽位兼容、替换旧符文、写 `equip.affixes`，先 `CreateGoodsSC`+同步 |
| 11 | `WorkSkillSyncEnchantmentCS` 1022 → `WorkSkillSyncEnchantmentSC` 1023 | ✅ | 全量同步（`isTail=false`） |
| 12 | `WorkSkillRandomEnchantmentDebugCS` 1025 → `eWorkSkillSyncSingleEnchantmentSC` 1024 | ⚠️ 部分 | 仅调试用生成单符文（按 `AffixesConfig.randomGroup` 选 1 级词条） |
| 13 | `WorkSkillUpdateEnchantmentLockCS` 1026 → `WorkSkillUpdateEnchantmentLockSC` 1027 | ✅ | 切换 `isLocked`，回包 `lock` 为新状态 |
| 14 | `WorkSkillDecomposeEnchantmentCS` 1028 → `WorkSkillDecomposeEnchantmentSC` 1029 | ✅ | 锁定/已镶嵌/未知整单拒绝；返还 `rare.removeLoot` 奖励 |
| 15 | `WorkSkillRemoveEnchantmentCS` 1131（无专属回包） | ✅ | 消耗 `rare.removeLoot`，清 `affixes`、符文退回库存，用 `EquipEnchantmentSC(1021)` 触发刷新 |
| — | `WorkSkillReformRemoveCS` 1005 / `eWorkSkillReformRemoveSC` 1009 | ❌ 未实现 | 客户端 `GameController` 无发送点（客户端无发送入口；清除改造/强化由 Clear/Com 覆盖） |
| — | `WorkSkillPartSC` 1000 | ✅（补发） | 登录后补发已解锁配方；见 §8 |
| — | `WorkSkillReformUpdateRemodelingSC` 1017 | ✅（服务端主动） | 洗练保底进度增量，先于 WashSC 发出 |

> 注：客户端 15 条发送点全部在 `Service/GameController` 对应段（1438–1502、1751–1810）已在 ROUTES 中登记。
> `RunGameState.dec:401-420` 注册了全部回包消费函数。

## 1. 客户端依据（文件:行号）

- **发送封装**：`net/GameController.dec:1438-1502`（强化/打造/解锁/改造/洗练/回炉/分解/返还）、`:1751-1810`（附魔系列）。
- **回包分发**：`net/RunGameState.dec:401-420`；消费函数 `:2597-2765`、`:3589-3650`。
- **强化**：`windows/castle/EquipFortifyWnd.dec:392-428`、`EquipReformPunchWnd.dec:124-142`、`EquipFortifySureWnd.dec:76-145`；装备 ID 链在 `FortifyConfig:get(id).nextid`，配置解析 `cfg/allconfigs.dec:111-160`。
- **改造**：`EquipReformPunchWnd.dec:145-229`、`EquipReformWnd.dec:171-200`、`EquipTreeView.dec:84-152`、`EquipTreeRow.dec:140-220`、`thing/goods.dec:245-460`（`getReformGroupList` / `getReformExcludeGroups` / `getGoodSlotNum`）。
- **洗练**：`EquipReformPunchWnd.dec:231-273,369-381`、`EquipSlotWashView.dec:41-55`、`EquipReformWashSureWnd.dec:76-230`、`EquipReformAutoWashWnd.dec:100-140`；保底配置 `ConstConfig.reformGuarantee`（`allconfigs.dec:2150-2165` + 配置数据 `slot=2/3,maxExp=600/800`）；进度槽位 `GoodsSlot.SLOT2=4/SLOT3=5`（`base/global.dec:1322-1333`）。
- **回炉/返还**：`EquipReformRecastSureWnd.dec:100-190`（返还汇总 `disres`）、`EquipReformComSureWnd.dec:50-180`、`RunGameState.dec:2673-2761`。
- **分解**：`EquipDischantWnd.dec:112-160,284-318`、`EquipDischantSureWnd.dec:60-100`、`RunGameState.dec:2694-2732`；`DischantConfig` 解析 `cfg/allconfigs.dec:167-202`。
- **打造/解锁**：`EquipFormulaWnd.dec:124-168,260-326,412-417`、`EquipFormulaSureWnd.dec:115-128`、`cfg/allconfigs.dec:185-250`；`WorkSkillPart` 在 `thing/part/workSkillPart.dec:1-25`。
- **附魔**：`thing/part/EnchantPart.dec:1-96`、`windows/enchant/EquipEnchantWnd.dec:90-100,280-309`、`EquipEnchantChoiceWnd.dec:60-200,210-235`、`EquipEnchantSureWnd.dec:60-116`、`EnchantDetachSureWnd.dec:60-160`、`EnchantDischantWnd.dec:280-400`、`EnchantSynthesisSureWnd.dec:80-275`、`EnchantSynthesisWnd.dec:100-340`、`EnchantSynthesisResultWnd.dec:60-75`、`windows/debug/DebugEnchantWnd.dec:60-90`、`base/UIEquipHelper.dec:1654-1760`。
- **CreateGoodsSC 原地刷新**：`thing/thingfactory.dec:392-432`（`setID/setParams/setAffixes`）；`params` 0 基映射 `:410`；`affixes` `:415-421`。
- **资源/货币帧**：`ThingBrushPropMsgSC` → `thingfactory.dec:277-310`；`ResourceRefreshSC` 走 `part.buildResourcePartSC`。
- **错误码**：`ErrCodeDef_pb.dec`（`eErrOK=1`、`eInvalidNum=2`、`eOperationWrong=12`、`eIneligible=13`、`eErrForityFailed=19`、`eErrNotEnoughSilver=21`、`eErrUnknown=6666`）。

## 2. 请求/回包字段（全部取自 `logic-pb-schema.json`）

| 消息 | 字段 |
|---|---|
| `WorkSkillFortifyCS` | `equipUid:int32, actorId:int32` |
| `WorkSkillFortifySC` | `errCode:enum(REQ), equipUid:int32(REQ), actorId:int32(REQ)` |
| `WorkSkillReformCS` | `equipUid, actorId, groupId` |
| `WorkSkillReformSC` | `errCode(REQ), equipUid, actorId, loc` |
| `WorkSkillReformWashCS` | `equipUid, actorId, loc, isDouble` |
| `WorkSkillReformWashSC` | `errCode(REQ), equipUid, actorId, loc, reform` |
| `WorkSkillReformClearCS` | `equipUid, actorId` |
| `WorkSkillReformClearSC` | `errCode(REQ), equipUid, actorId` |
| `WorkSkillReformUpdateRemodelingSC` | `RemodelingAddValue:int32` |
| `WorkSkillDischantCS` / `WorkSkillComCS` | `equip:int32` |
| `WorkSkillDischantSC` / `WorkSkillComSC` | `errCode, equip, res:repeated int32, resNum:repeated int32` |
| `WorkSkillFormulaCS` | `id` |
| `WorkSkillFormulaSC` | `errCode(REQ), id, equipUid` |
| `WorkSkillFormulaUnlockCS` | `id` |
| `WorkSkillFormulaUnlockSC` | `errCode(REQ), id` |
| `WorkSkillPartSC` | `formulas:repeated int32` |
| `WorkSkillSyncEnchantmentCS` | `userId` |
| `WorkSkillSyncEnchantmentSC` | `info:repeated EnchantmentInfo, isTail:bool` |
| `EnchantmentInfo` | `uid, level, affixed:repeated int32, equipUUID:int64, isLocked:bool` |
| `WorkSkillUpdateEnchantmentLockCS` | `uid:repeated int32, reserve` |
| `WorkSkillUpdateEnchantmentLockSC` | `uid:repeated int32, lock:bool` |
| `WorkSkillDecomposeEnchantmentCS` | `uid:repeated int32, reserve` |
| `WorkSkillDecomposeEnchantmentSC` | `errCode, uid:repeated, res:repeated, resNum:repeated` |
| `WorkSkillEquipEnchantmentCS` | `enchantmentUid, equipUid` |
| `WorkSkillEquipEnchantmentSC` | `errCode` |
| `WorkSkillRemoveEnchantmentCS` | `equipUid` |
| `WorkSkillEnchantmentCompoundCS` | `userId, enchantmentUid:repeated, uid:int64, affixId:int64, noLock:bool` |
| `WorkSkillEnchantmentCompoundSC` | `errCode, enchantmentUid:repeated` |
| `WorkSkillRandomEnchantmentCS`（请求类；枚举名 `eWorkSkillRandomEnchantmentDebugCS`） | `groupId` |
| `ThingMsg_pb.CreateGoodsSC` | `uid(REQ), goodsId(REQ), num(REQ), params:repeated, heirLoom, uuid, affixes:repeated, illusionId, godId, ornamentSkill:repeated, endTimes` |
| `ThingMsg_pb.PackageAddItemSC` / `PackageRemoveItemSC` | `items:repeated int32` |

## 3. 存档结构（向后兼容旧档；缺字段用默认值）

```lua
store.things[uid] = {
  uid, goodsId, itemId?, count, kind = "goods",
  params  = { [0]=reform1, [1]=reform2, [2]=reform3,   -- GoodsSlot.REFORM0..REFORMMAX
              [3]=newFlag, [4]=progressSlot1, [5]=progressSlot2,
              [9]=reformNum },                         -- 0 基键，JSON 往返由 restoreNumericKeys 还原
  affixes = { affixId, ... },                          -- 已附魔词条（≤3）
}
store.formulas       = { formulaId, ... }              -- 已解锁打造配方
store.enchantments   = { [uid] = { uid, level, affixed = {...},
                                   equipUid = 0|装备实例uid, isLocked = bool } }
store.nextEnchantUid = number
```

- 旧档无 `params/affixes/formulas/enchantments` 时全部按空表/0 处理，不需要迁移。
- 所有写操作成功后调用 `ctx.store_dirty()`（若存在）。
- 修改装备一律补发 `CreateGoodsSC`（同 uid，携带稠密 `params[0..9]` + `affixes`），客户端已存在实体时原地更新（`thingfactory.dec:392-432`）。

## 4. 规则与限制

### 4.1 消耗与错误码
- 消耗统一在**执行前整单校验**，不足则返回错误且**不扣不产出**：
  - 银币不足 → `eErrNotEnoughSilver(21)`；
  - 材料（资源）不足 → `eInvalidNum(2)`；资源 id `0` 表示银币（`ResouceConfig[0].silver=1`，`EquipFormulaWnd.dec:306-308`）。
- 成功/失败后按差值发 `ThingBrushPropMsgSC`（银币/水晶）+ `ResourceRefreshSC`。
- 随机源可注入：`workskill.setRandom(fn)`（默认 `math.random`），用于强化成功率、改造加权、洗练加权、分解小数额外+1、符文合成升级。

### 4.2 强化
- 校验：装备存在 → `FortifyConfig:get(goodsId)` 存在且 `nextid>0` → `reformrank` 个前置改造槽已填 → `heirloomrank`（`thing.heirloomRank` 或非传家宝 rank==2 需传家宝）。
- 消耗：`res1..res8/num1..num8`（`num=0` 截止）；**失败也消耗**（`eErrForityFailed=19`，客户端放行该码并弹失败窗）。
- 成功：`goodsId=nextid`，`CreateGoodsSC` 刷新；`pro` 单位 1,000,000（`pro>=1000000` 必成）。
- 成就：新强化等级 ≥3 记 `t20012`；≥6 记 `t20042`（`achievement.lua:75`）。

### 4.3 改造
- 空槽取 `params[0..2]` 第一个 ≤0；`slot >= EquipmentConfig.slotnum` 拒绝。
- 候选严格镜像 `Equip:getReformGroupList`（`goods.dec:306-357`）：`equipgroup=装备groupid`、`lvl=min(slot+1,2)`、`exgroupid` 由前序槽位决定、排除已用同 lvl 的 `groupid`、`abandon==0`、`groupid` 必须等于请求 `groupId`。
- 候选内按 `pro` 加权随机；消耗取候选行 `needRes`；校验 `smithlvl <= 铁匠铺等级`（`logic.castle.getLevel(store, 3)`）。
- 结果写 `params[slot]`，回包 `loc=slot`；填满 slot 1 时记成就 `t20022`。

### 4.4 洗练
- 仅当 `params[loc] > 0` 且该行 `rank < 5`；`loc` 限 0..2。
- 消耗：改造行 `needRes` + 当 `params[9](REFORMNUM) <= 0` 时资源 `98 × 1`；`REFORMNUM > 0` 时改为扣 1 次。
- 保底（仅 `loc>=1`）：`ConstConfig:getReformGuarantee(loc)` 的 `maxExp`（缺配置默认 600/800）；每次进度 `+100`（`REFORMNUM<=0` 时）+ `isDouble>0` 再 `+100`，写 `params[4]`/`params[5]`；进度已满则本次**保证结果 rank ≥ 当前 rank** 并清零。
- 有进度增量时先发 `WorkSkillReformUpdateRemodelingSC{RemodelingAddValue=增量}`，再发 `CreateGoodsSC`，最后回 `WorkSkillReformWashSC{reform=新行id}`（顺序满足窗口 `reformUpdateValue_` 读取）。
- 结果在候选内按 `pro` 加权随机（可升可降，同客户端提示语义）。

### 4.5 回炉 / 返还
- 无改造且已是原始 ID → `eOperationWrong(12)`。
- 返还汇总：每个改造槽行的 `disres1..4/disnum1..4` + `FortifyConfig:getByNextID` 链上每行的 `disres`（镜像 `EquipReformRecastSureWnd.dec:150-165`）。
- 返还模式（Com）：若 `ConstConfig.reformCompensation` 开启且 `reformCfg.comLoot` 有 `LootConfig` 奖励则用 `comLoot`，否则回落 `disres`（当前配置无 `comLoot` 字段，实际等同回炉；客户端也因 `reformCompensation=false` 隐藏返还按钮）。
- 清空 `params[0,1,2,4,5,9]=0`，`goodsId=FortifyConfig:getRawID(cur)`，发 `CreateGoodsSC`；Com 额外回 `res/resNum`（资源 id 0=银币）。

### 4.6 分解装备
- 需 `DischantConfig:get(goodsId)` 存在；**已穿戴**（任一 actor.equip 含该 uid）拒绝（`EquipDischantWnd.dec:128-138`）。
- 产出按行 `res/num`：`math.floor(num)` 必得 + 小数位按 `rng() < frac` 额外 +1（适配 0.25/0.75 等配置），id 0 进银币。
- 删除 `store.things[uid]` 并 `PackageRemoveItemSC`；`count>1` 时仅减 1 并刷新实体。
- `split>0` 且 `EquipmentConfig[split]` 存在：新建该装备（新 uid）并 `CreateGoodsSC` + `PackageAddItemSC`（客户端只负责展示，`RunGameState.dec:2719-2728`）。

### 4.7 打造 / 解锁
- 打造：`FormulaConfig[id]` + `EquipmentConfig[id]` 存在、已在 `store.formulas`、`smithylvl <= 铁匠铺等级`、`needRes` 足够；建新实例并 `CreateGoodsSC` + `PackageAddItemSC`，回 `equipUid`；记 `t20021`。
- 解锁：已解锁时直接返回 OK（幂等，不重复扣）；否则消耗 `unlockres/unlocknum`（`unlockres=0` 为银币；`num=-1` 的特殊配方不扣），写入 `store.formulas`。

### 4.8 附魔
- 稀有度：`count = #affixed（有效词条数）`，`total = Σ AffixesConfig.values[count]`；`ConstConfig:getEnchantRare(count,total)`（缺配置时内置同阈值表 777/1484/2026/2522）。
- 槽位兼容：镜像 `UIEquipHelper.getEnchantCommonEquipSlots`（所有词条 `equipments` 均含目标槽位才算兼容）；不兼容返回 `eIneligible(13)`。
- 镶嵌：符文 `equipUid>0` 拒绝；同装备旧符文 `equipUid` 归 0；写 `thing.affixes=符文词条`；帧序 `CreateGoodsSC → SyncEnchantmentSC → EquipEnchantmentSC(OK)`（客户端收 SC 后触发 `EQUIP_ENCHANT_RESULT`）。
- 卸下：消耗 `rare.removeLoot` 奖励（type 2→银币、type 5→资源）；清 `affixes`、符文 `equipUid=0`；帧序 `CreateGoodsSC → SyncEnchantmentSC → EquipEnchantmentSC(OK)`（无专属回包，复用该 SC 触发窗口刷新）。
- 锁定：逐条切换 `isLocked`；回 `uid=生效列表, lock=新状态`。
- 分解符文：整单校验（重复/不存在→`2`，锁定/已镶嵌→`12`），返还各符文 `rare.removeLoot` 奖励；`res/resNum` 中银币以 `id=0` 表示。
- 合成：数量必须为 3 的倍数；任意已镶嵌/锁定/未知整单拒绝；`uid+affixId` 锁词条时校验归属并在有配置时扣 `lockedLoot`/`maxMixLock`。每组 3 个取总价值最高者为底，词条按 `EnchantLevelUpConfig[等级].lvUpPro/10000` 概率 `getNextAffixe` 升一级（缺配置默认 100%）；新符文入库存。**必须先发 `SyncEnchantmentSC` 再回 `CompoundSC`**（结果窗从 `EnchantPart` 按 uid 取新符文）。
- 调试随机：按 `AffixesConfig.randomGroup/compatibleRandomGroup` 命中 `groupId` 的 1 级词条随机取 1 条生成符文，回 `eWorkSkillSyncSingleEnchantmentSC(1024)`（客户端 `WorkSkillSyncSingleEnchantmentSC` 消息类不存在，`RunGameState.dec:417` 用 `WorkSkillSyncEnchantmentSC` 解析）。

## 5. 未实现 / 已知限制

1. `WorkSkillReformRemoveCS(1005)` / `eWorkSkillReformRemoveSC(1009)`：客户端 `GameController` 无发送入口，未做路由。
2. `EnchantMixConfig` 在 `allconfigs.dec` 中未注册（解包只有 `cfg/data/enchantMix` 数据），合成升级/词条合并规则为近似实现（见 §4.8），仅保证输入 3N 消耗、产物合法且可持久化。
3. `RandomEnchantmentDebugCS` 仅供 `DebugEnchantWnd`（调试窗），产物规则简化。
4. 配方解锁的 `prestige/prestigeLvl` 声望等级门槛**未校验**（仅依赖客户端按钮置灰）；`unlockNeed` 中 `num=-1` 的特殊配方按 0 消耗）。
5. 传家宝只识别 `thing.heirloomRank`；`logic` 层尚无完整传家宝实体模型（`heirloom` 创建在别的模块），普通装备仅按 `EquipmentConfig.rank==2 && heirloomrank>1` 拒绝强化。
6. `thing.ensureResources` 会对 `startResources`（14/15/24/101/3/18）在数量 ≤0 时重新垫底到 9999（`thing.lua:118-140`，Lead 代码）。这意味着这些资源的消耗在落到 0 后会在下一次 `ensureUser` 时被重置，属于既有共享行为，本模块不修改共享文件；测试里「材料不足」用未垫底资源或银币验证。
7. 分解/返还的 `res/resNum` 只表达资源与银币（id=0）；`LootConfig` 中水晶/道具类奖励会真实入账/入包但不会出现在客户端的资源获得窗。

## 6. 解锁成就埋点

`pcall(require, "logic.achievement").recordEvent(store, event, 1, ctx)`：
- `t20021` 打造装备次数（`WorkSkillFormulaCS` 成功）
- `t20012` +3 及以上装备件数（强化后等级 ≥3）
- `t20042` +6 装备件数（强化后等级 ≥6）
- `t20022` 双改造属性装备件数（改造成功写入第 2 个槽 `slot==1`）

## 7. 测试

`测试/logic-workskill.lua`（假配置全部注入 `_G`，结束后清理）覆盖：
强化成功/概率失败/前置改造/银币不足/材料不足/未知装备/无配置/req=nil；打造未解锁/解锁幂等/未知/银币不足/成功入包+成就；改造成功/非法组/材料不足/槽满/铁匠铺等级/前置 exgroupid 不匹配/双槽成就；洗练成功/REFORMNUM 抵扣/isDouble/进度/不足/满品阶/保底不掉阶/空槽；回炉返还与幂等；返还 Com；分解成功/小数概率/split/已穿戴/无配置/不存在；附魔同步/调试随机/锁定切换/分解（锁定/未知/正常）/镶嵌（槽位不兼容/成功/重复）/卸下（成功/未附魔/材料不足）/合成（成功/数量非法/锁定符文/锁词条消耗/锁词条非法）/帧序；登录补发帧；存档 JSON 往返。

命令：`powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1" -Filter workskill` → `logic-workskill: PASS=199 FAIL=0`。

## 8. 给 Lead 的集成清单

### 8.1 `服务端/logic/init.lua`
1. `CMD_MODULE` 增加（否则 `parseRequest` 找不到类名，handler 收到 `req=nil`）：
   ```lua
   [C.pb.Global.eWorkSkillMsg or 3011] = { mod = "WorkSkillMsg_pb", tbl = pbwrap.mod("WorkSkillMsg_pb") },
   ```
2. `CLASS_OVERRIDE` 增加（枚举名去 e 与类名不一致的 3 条；其余 12 条按约定自动匹配）：
   ```lua
   WorkSkillMsg_pb = {
       eWorkSkillDischantCSC            = "WorkSkillDischantCS",
       eWorkSkillComCSC                 = "WorkSkillComCS",
       eWorkSkillRandomEnchantmentDebugCS = "WorkSkillRandomEnchantmentCS",
   },
   ```
   已核对：`eWorkSkillFortifyCS→WorkSkillFortifyCS`、`eWorkSkillFormulaCS→WorkSkillFormulaCS`、`eWorkSkillFormulaUnlockCS→WorkSkillFormulaUnlockCS`、`eWorkSkillReformCS→WorkSkillReformCS`、`eWorkSkillReformWashCS→WorkSkillReformWashCS`、`eWorkSkillReformClearCS→WorkSkillReformClearCS`、`eWorkSkillEnchantmentCompoundCS→WorkSkillEnchantmentCompoundCS`、`eWorkSkillEquipEnchantmentCS→WorkSkillEquipEnchantmentCS`、`eWorkSkillSyncEnchantmentCS→WorkSkillSyncEnchantmentCS`、`eWorkSkillUpdateEnchantmentLockCS→WorkSkillUpdateEnchantmentLockCS`、`eWorkSkillDecomposeEnchantmentCS→WorkSkillDecomposeEnchantmentCS`、`eWorkSkillRemoveEnchantmentCS→WorkSkillRemoveEnchantmentCS`。
   `eWorkSkillRandomEnchantmentDebugCS=1025` 对应请求消息类 `WorkSkillRandomEnchantmentCS`；`eWorkSkillSyncSingleEnchantmentSC(1024)` 回包复用 `WorkSkillSyncEnchantmentSC` 类（无独立类）。
3. 模块列表 `modules` 增加 `"logic.workskill"`（`M.ROUTES` 共 15 条，cmdID 均取自 `GlobalMsgDef_pb.eWorkSkillMsg`，无需改逻辑）。

### 8.2 `服务端/logic/login.lua`（`flushPendingGroups`）
在 `goodsPending` 分支里 `inventory.buildLoginFrames` 之后追加：
```lua
local okWS, wsMod = pcall(require, "logic.workskill")
if okWS and type(wsMod) == "table" and type(wsMod.buildLoginFrames) == "function" then
    local okF, wf = pcall(wsMod.buildLoginFrames, store)
    if okF and type(wf) == "table" then
        for _, f in ipairs(wf) do frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg } end
    end
end
```
`buildLoginFrames(store)` 返回（顺序即契约）：
1. `WorkSkillPartSC{formulas[]}`（3011/1000）
2. 带 `params`/`affixes` 的修正版 `CreateGoodsSC`（3001/1019；覆盖 `battle.buildGoodsFrames` 不带 params 的实体）——**只有存在 params/affixes 的装备才发**
3. `WorkSkillSyncEnchantmentSC{info[], isTail=false}`（3011/1023，仅当有符文时）
> 必须排在 `PackageSC`（PackagePart:init）之后；`CreateGoodsSC` 对已存在 uid 是原地更新，不会重复入包。

### 8.3 其它
- 不需要新增 pb 模块（`WorkSkillMsg_pb` 已在客户端 `net/pb_lua` 中）。
- 无共享文件改动；未改 `const.lua`（cmdID/subID 直接在 `workskill.lua` 内按 pb 常量取，Lead 如需可在 const 增补 `M.cmd.WORKSKILL`/`M.pb.WorkSkill`，非必需）。
- 建议回归：全量 `logic-run.ps1` 需 ALL PASS（本次提交时并行窗口内 `logic-services.lua` 等兄弟脚本尚在写入，全量结果以 Lead 最终跑为准；`logic-workskill.lua` 单独与过滤运行均 PASS=199 FAIL=0）。
