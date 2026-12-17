# v6 城堡炼金：配方提交、真实扣料、按配置概率逐批产出

> 模块：`服务端/logic/alchemy.lua`（新建；仅导出 `M.ROUTES` 与 `M.ensureAlchemistGroup` 辅助）
> 单测：`测试/logic-alchemy.lua`（223 项断言，走完整 handler 路径）
> 未修改任何共享文件（init/login/thing/const/part/trade/inventory/castle/achievement 均只读）。

## 1. 协议依据（客户端反汇编明文）

| 项 | 结论 | 证据 |
|---|---|---|
| cmdID | `eCastleMsg = 3009` | `GlobalMsgDef_pb`；`logic/const.lua: C.cmd.CASTLE` |
| 请求 subID | `eCastleAlchemyCS = 1062` | `CastlelMsg_pb.dec:1778`；schema `CastlelMsg_pb.subids` |
| 请求消息 | `CastleAlchemyCS{ id int32=1, num int32=2, times int32=3 }` | `CastlelMsg_pb.dec:1619-1649`；`logic-pb-schema.json` |
| 客户端发送 | `GameController:CastleAlchemyCS(id, num, times)` → `id=配方id, num=itemNum_, times=batchNum_` | `net/GameController.dec:1903-1910`；`windows/castle/alchemy/AlchemyCostWnd.dec:230-233` |
| 回包 subID | `eCastleAlchemySC = 1063` | `CastlelMsg_pb.dec:1779`；`RunGameState.dec:346` 注册 `castleMsg[eCastleAlchemySC]` |
| 回包消息 | `CastleAlchemySC{ result repeated int32=1, id int32=2, num int32=3 }` | `CastlelMsg_pb.dec:1656-1686`；`logic-pb-schema.json` |
| 回包消费 | `RunGameState.dec:3482-3492`：清 `UI_WAITING`；`#result==1 and result[1]>=0` → `AlchemyResultWnd`；`#result>1` → `AlchemyResultsWnd`；空表/单负数不弹窗 | `net/RunGameState.dec:3482-3492` |
| result 语义 | **每批一个整数：`0`=失败，非 0（本模块用 `1`）=成功**；结果窗按 `LootConfig.failedOutput/output` 展示，产物数量 ×`ret.num`，文案失败/成功 | `windows/castle/alchemy/AlchemyResultWnd.dec:43-68`；`AlchemyResultsWnd.dec:75-123` |
| 拒绝通道 | 客户端显式要求 `result[1] >= 0` 才开单结果窗 ⇒ **单元素负数=服务端拒绝（不弹窗、不扣料）** | `RunGameState.dec:3486`；本模块定义 `M.ERR`：-1 未知配方 / -2 未解锁 / -3 参数非法 / -4 材料不足 / -5 炼金队伍人数不足 / -6 未支持配置类型 / -7 配置缺失 |

请求类解析：`init.lua` 反向约定 `eCastleAlchemyCS` 去掉 `e` 即类名 `CastleAlchemyCS`（`CastlelMsg_pb.dec:1733` 存在同名类），**无需 CLASS_OVERRIDE**；cmd 3009 已在 `init.lua CMD_MODULE` 登记为 `CastlelMsg_pb / C.pb.Castle`。

## 2. 真实配置（解密 `assets/src/app/cfg/data/*.dec`，zip 内明文 lua）

- **建筑与解锁**：`CastleConfig:getBuilding(13)` → `buildings.alchemy`（`allconfigs.dec:2547-2570`，`BuildingTypeEnum.BUILDING_TYPE_ALCHEMY=13`，`global.dec:1178`）。
  - `logBase = 600`，12 档 `levels`；`levels[建筑等级+1]` 给出当前等级的 `basePro`（百万分比等级概率加成）与已解锁 `recipe` 列表：
    - 建筑 lv0 → `levels[1]` 无配方；
    - lv1 → `levels[2]` `basePro=0`，`recipe={10001}`；
    - lv2 → `levels[3]` `basePro=100000`，`recipe={10001}`；
    - lv3 → `levels[4]` `recipe={10002,11001,12001,17001}`；之后逐级扩到 `10005/11005/.../90095/18101..18113`。
  - 客户端 `AlchemyRoomWnd.dec:104-163` 同时展示下一级配方并上锁（`:186-199` `buildingLv >= needLv`），服务端按当前等级 `levels[建筑Lv+1].recipe` 严格校验。
- **配方**：`RecipeConfig:get(id)`（`recipe.lua`，共 89 行）。字段：`clientType/actorNum/baseCost/basePro/extraCost/extraPro/output/failedOutput/canBatch`。
  - 真实数值例：`10001`: actorNum=1, baseCost=301001, basePro=360000, extraCost=310001, extraPro=500000, output=300001, failedOutput=320001, canBatch=0。
  - `canBatch=1` 的配方（`18101..18111`、`15100`、`16100`）：`baseCost=0`、`basePro=1000000`、`extraPro=0`、`failedOutput=0`；界面隐藏批次栏（`AlchemyCostWnd.dec:85-95`），`times` 恒 1，`num` 上限由 `extraCost` 材料实时计算（`:115-130`）。
- **消耗/产出组**：`LootConfig:get(groupId)`（`allconfigs.dec:1318-1350` 由 `ltN_type/ltN_param1(num)/ltN_param2(id)` 解析为 `rewards`）。
  - 真实炼金配置里 725 条奖励为 `type=5`（资源）、8 条为 `type=17`（可选箱 `1701026`，产出 18104..18111）；消耗全为 `type=5` 资源（`87/88/89`、`24/107/110/123`、`113/115/106/125` 等）。
  - 例：`301001` = 资源 87×1；`310001` = 24×18 + 107×27 + 110×45 + 123×4；`300001` = 资源 98×1；`320001` = 24×4 + 107×6 + 110×11 + 123×1（失败回料）。
  - `REWARD_TYPE`（`global.dec:1061`）：2 银币 / 3 水晶 / 4 装备 / 5 资源 / 17 可选箱。
- **可选箱**：`OptionalBoxConfig:get(17, 1701026)`（`allconfigs.dec:5160-5190`）→ `loot={63020,63021,63026,63029,63030,63031,63032,63033}`，每组产出 1 个资源（453/455/456/454/458/452/451/457）。

## 3. 行为规则（与客户端公式一致）

1. **解锁校验**：`RecipeConfig` 有行；`store.castle.buildings[13].level` 存在且 `CastleConfig.alchemy.levels[lv+1].recipe` 包含该配方 id。
2. **参数校验**：`num`、`times` 必须是整数；`num>=1`；`times>=1`。
   - `canBatch==1`：`times` 必须为 `1`；
   - 其余：`times<=10`（`AlchemyCostWnd.dec:81` 批次上限 10）；
   - `num <= maxItemNum`：`canBatch==1` 取 `max(1, min floor(资源/每组数量))`（`extraCost` type5 奖励）；否则取 `ceil((1/basePro_ - 1)/extraPro_) + 1`（与 `AlchemyCostWnd.dec:112-114` 一致，`10001` lv1 时 max=5）。
3. **炼金队伍**：`ActorGroupID.ALCHEMY_GROUP_ID=13`（`global.dec:1729`），`store.actorGroups[13].actors` 中能对应到真实角色的正成员数 ≥ `recipe.actorNum`（真实配方 1 或 2；`AlchemyRoomWnd.dec:200-207,278-284`）。
4. **成功率**（`AlchemyCostWnd.dec:97-131,200-203`）：
   - `baseRate = basePro/1e6`，`levelBonus = levels[lv+1].basePro/1e6`，
   - `alchemistBonus = ln(groupCount+1)/ln(logBase)`（`logBase` 缺省 600），
   - `artifactRate = store.datas[129]/1e6`（`DataPropID.DATA_ALCHEMY_ADD_RATE_U_D=129`，离线无神器时为 0），
   - `basePro_ = baseRate*(1+levelBonus+alchemistBonus+artifactRate)`，`extraPro_ = extraPro/1e6`，
   - 单批成功率 `p = clamp(basePro_*(1+(num-1)*extraPro_), 0, 1)`；`p>=1` 必成功，`p<=0` 必失败。
5. **消耗**：`baseCost` 组 ×`times` + `extraCost` 组 ×`num×times`（同 type+id 合并累计），全部足够才**原子扣除**；任一不足/配置缺失/类型不支持 → 拒绝且零改动、不推进 rng。支持消耗类型：2 银币、3 水晶、5 资源（资源 id 0=银币、4=水晶，其余 `store.resources[id]`）。
6. **逐批判定**：每批独立掷骰（Park-Miller LCG，见 §4）；`result[i]=1/0`。
7. **产出**：
   - 成功批：`output` 组 rewards ×`num`；失败批：`failedOutput` 组（若 >0）×`num`（与结果窗 `v.num * data.num` 展示一致）；
   - 资源 `type=5` → 累加 `store.resources[id].value`（0/4 走银币/水晶），随 `ResourceRefreshSC` 刷新；银币/水晶有变化时再推 `ThingBrushPropMsgSC{uid, propID=245/247, valueType=0, intValue}`；
   - 装备 `type=4` → 分配新 `store.things[uid]={uid,goodsId,count=1,kind="goods"}`，推 `CreateGoodsSC(1019)` + `PackageAddItemSC(1028)`（同 `trade.lua:310-326`）；
   - **离线规则**：`type=17` 可选箱自动开箱——按持久化 rng 从 `box.loot` 选 1 组发放（原版需玩家另开选箱界面）。
8. **非法请求**：回 `CastleAlchemySC{result={负码}, id, num}`（客户端不弹窗），不扣料、不发奖、不推进 rng、不标脏、不发刷新帧。
9. **成就钩子**（`pcall`）：成功后 `achievement.recordEvent(store,"t30052", 成功批数, ctx)`；`t30053` 按角色中 occ 521/9521 人数与已计数的差额补记（历史最大值语义）。目标均真实存在于 `achievement.lua RECORD_EVENTS/GOALS`。
10. **帧顺序**（已受理）：`CastleAlchemySC` → 银币/水晶 `ThingBrushPropMsgSC`（有变化时）→ `ResourceRefreshSC` → `CreateGoodsSC`+`PackageAddItemSC`（有装备产出时）；最后 `ctx.store_dirty()`。

## 4. 存档结构（向后兼容）

```lua
store.alchemy = {
  version  = 1,
  rngState = 1..2147483646, -- Park-Miller LCG：s = (s * 16807) % 2147483647
  total    = 累计提交批数,
  success  = 累计成功批数,
}
```
- 旧档无 `store.alchemy` 时 `M.ensure` 自动补默认种子 `20261217`（不抛错）；`encode/decode` 往返保持。
- 扣料/发奖直接落在既有 `store.resources` / `user.props` / `store.things` 字段，无新增并行账本（丹药产出为资源 id 9003..9009，由 `inventory.drugActorReq` 消费）。
- 测试可 `M.setRngState(store, seed)` 注入种子；重复请求无客户端请求 ID，幂等性=每次重新校验材料，材料不足即拒绝，不会重复发奖。

## 5. 已知限制与离线注意

- 客户端 `AlchemyRoomWnd` 只允许职业 `521/9521`（炼金术士）加入炼金队伍；离线默认角色池与该子集 `growth.lua` 职业链里**没有**炼金术士，真机需 Lead 做种子/集成（见 §6），否则界面能进但「确定」按钮灰（`groupNum < actorNum`）。服务端不会伪造队伍。
- 原版 `DATA_PERK_ALCHEMY_ADD_RATE_U(132)` 特性加成在 `AlchemyCostWnd` 的基础概率公式里并未使用（仅 `AlchemyRoomWnd` 显示），服务端公式与 `AlchemyCostWnd` 一致、未计 132。
- 真实配置里没有 type=4 装备产出的炼金配方；type=4/银币/水晶路径用合成夹具测试覆盖，便于未来配置扩展。
- 可选箱随机选项依赖 rngState，同一存档结果可复现；不是原版「玩家手动选箱」。
- `recordEvent` 内部会 `ctx.store_dirty()`，因此一次成功请求可能多次标脏（幂等落盘，无副作用）。

## 6. 给 Lead 的集成清单

1. **路由**：`init.lua` 的 `modules` 列表加入 `"logic.alchemy"`（`M.ROUTES` 自动合并 1 条：`3009/1062 → alchemy.alchemyReq`）。无需改 `CMD_MODULE`/`CLASS_OVERRIDE`。
2. **真机可玩性种子（建议，均由 Lead 决定）**：
   - **炼金队伍**：可选项 A 在登录初始化（如 `login.flushPendingGroups` 或 `buildLoginFrames`）调用 `require("logic.alchemy").ensureAlchemistGroup(store, 1)`：会给 `store.actorGroups[13]` 补入现有角色（优先 521/9521），组包仍走 `thing.buildActorGroupSCFromStore`/现有补发逻辑；可选 B 给职业链补 521 转职或种子 1 个 occ=521 的角色。注意需要让客户端登录后收到 group 13 的 `CreateActorGroupSC`（现有 `flushPendingGroups` 只补发部分组，请核对是否遍历 `store.actorGroups` 全部组）。
   - **炼金材料**：`const.lua OFFLINE.startResources` 建议补垫底（离线无采药/炼金原料产出链），最小可见配方 `10001` 需要 `87/88/89` 与 `24/107/110/123` 等；按文档示例可补 `[87]=9999,[88]=9999,[89]=9999,[24]=9999,[107]=9999,[110]=9999,[123]=9999,[113]=9999,[115]=9999,[106]=9999,[125]=9999`（会覆盖现有 `24=9999` 保持不变；不影响其他模块已用 id）。实际配方消耗的完整 id 可查 `recipe.lua/loot.lua`。
   - **建筑**：`castle.lua` 已有 `BUILDING_TYPE_ALCHEMY=13` 的建造/升级（`castle.lua` 建筑表与 buildcost 33500..33511），本模块只读 `store.castle.buildings[13].level`，无需改。
3. **登录补发**：无新增补发帧；资源/银币/物品走后端存储，客户端登录已有 `ResourcePartSC`/`CreateGoodsSC` 补发逻辑（`login.flushPendingGroups`）。若玩家走 `AlchemyRoomWnd` 编队保存，现有 `CreateActorGroupCS(1020)` 已由 `thing.lua` 处理并落 `store.actorGroups`。
4. **验收**：真机选择 lvl≥1 工坊配方提交 → 材料减少、结果窗出现（成功/失败文案正确）、资源栏/顶栏刷新；材料不足/未解锁/伪造配方/超批次不得扣料；重启存档一致；成就界面 `t30052` 计数增长（离线 `3005` 目标组）。

> **Lead 集成状态（2026-12-17）**：路由/登录炼金队伍/条件材料种子均已接入；另在 `login.lua` 补炼金工坊(13) Lv1 登录种子（仅补缺失），解决默认离线档未建工坊导致配方永远「建筑等级未解锁」。MuMu 真机 `CastleAlchemyCS(10001,1,1)` 已成功返回 `CastleAlchemySC(1063)`（本批 result=0，真实扣料/刷新，无客户端异常）。

## 7. 测试

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1" -Filter alchemy
```
`测试/logic-alchemy.lua`：223 项断言，覆盖协议路由/编解码、单批成功扣料产出与帧、注入种子命中成功/失败边界、多批次+多份投入成本/结果/回料精确、num 上限与 100% 饱和、canBatch 批次数/材料上限、可选箱自动开箱、未知/未解锁/参数/人数/材料/配置缺失/不支持类型全部拒绝且零改动、全失败 + 重放不重复发奖、银币 brush 帧、装备产物帧、存档往返与旧档兼容、ensureAlchemistGroup 辅助。
