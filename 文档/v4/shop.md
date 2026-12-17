# v4 商店 / 背包 / 装备 / 丹药（shop-dev 交付文档）

> 范围：城市商店（装备店 / 资源·丹药店）、背包物品实例、装备穿戴/替换/卸下与属性刷新、炼金丹药使用与状态续期、离线存档与重登补发。
> 负责人：shop-dev。只写了 `logic/shopcfg.lua`、`logic/inventory.lua`、`logic/trade.lua`、`测试/logic-shop-inventory.lua`、本文档，以及 `临时/shop/probe_*.lua` 分析脚本。**未改** `init.lua` / `login.lua` / `const.lua` / `thing.lua` / `part.lua` / `recruit.lua` / 参考树 / 打包产物。

---

## 0. 改动文件清单

| 文件 | 状态 | 作用 |
|---|---|---|
| `服务端/logic/shopcfg.lua` | 新增 | 商店/背包模块私有常量（REWARD_TYPE 等）、`ShopConfig/ResouceConfig/EquipmentConfig` 安全取值、`fullRuntime()` 判定、银币/水晶读写（props 245/247 为准并同步 user.silver/crystal）、`ShopBuySC`/`ThingBrushPropMsgSC` 回包助手、商店限购状态 `store.shops`、实例 uid 分配 `newThingUid` |
| `服务端/logic/inventory.lua` | 新增 | `equipmentReq`（EquipmentCS 1017 → EquipmentSC 1016 + 属性帧 1005）、`drugActorReq`（DrugActorCS 1140 → RemoveStatusSC?/AddStatusSC 1013/ResourceRefreshSC 1043/DrugActorSC 1141）、`buildLoginFrames(store)` 重登补发、`recalcActor/emitBrush/buildEquipmentSC/buildAddStatusSC/equipRowOfThing/slotOfRow/findStatus` 等可测函数、`M.ROUTES` 两条 |
| `服务端/logic/trade.lua` | 修改（增强） | 在原「只购买」基础上升级：① `shopOpenReq`（ShopOpenCS 1001 → **ShopOpenSC 1004**，列表来自真 `ShopConfig`）；② `shopBuyReq` 完整配置路径：装备购买（`type=0`）建 `store.things` 实例并回 `ShopBuySC` + 货币帧 + `CreateGoodsSC` + `PackageAddItemSC`，资源/丹药购买（`type=1`）扣款累加 `store.resources` 并回 `ResourceRefreshSC`；③ 余额不足/未知商品/非法数量/商店不匹配/限购/不支持类型 → 空 `goods` 的 `ShopBuySC`，不扣款不建实例；④ 保留无 `ShopConfig` 时的 `legacyBuy` 兼容旧单测。**本轮修复两处 bug**：打开商店回包 subID 曾误用 1001（客户端只注册 1004，会丢包）；`shopOpenReq/shopBuyReq` 用 `st.bought[tostring(id)]` 数字键取值而 `shopcfg` 用字母前缀键 `"i"..id` 存储，导致限购永不触发、`isbuy` 恒 0 |
| `测试/logic-shop-inventory.lua` | 新增 | 379 项断言：打开商店 / 买装备（银币价、水晶价）/ 限购与跨天 / 余额不足 / 非法请求 / 买资源丹药 / 穿戴·替换·卸下·幂等·拒绝 / 属性差值 / 职业限制 / 丹药·续期·耗尽 / 存档往返 / 重登补发与重登后操作 |
| `文档/v4/shop.md` | 新增 | 本文档 |
| `临时/shop/probe_cfg.lua`、`probe_jobs.lua`、`probe_jobs2.lua` | 新增分析脚本 | 对 `临时/shop/cfgdata/*.lua` 真实解包配置做字段形状与行数统计 |

---

## 1. 协议清单

### 1.1 请求 → 响应（服务端实现）

| 方向 | cmdID | 请求 subID | 回包 subID | 服务端处理 | 说明 |
|---|---|---|---|---|---|
| C→S | 3007 Trade | `eShopOpenCS=1001` | — | `trade.shopOpenReq` | `ShopOpenCS{shopId}`，城市杂货铺/市场等由 `CityHandler` 调 `GameController:ShopOpenCS(shopId)` |
| S→C | 3007 Trade | — | **`eShopOpenSC=1004`** | 同上 | `ShopOpenSC{errCode,shopId,type,items=[{itemId,num,prize,isbuy,leftTime}],day}`；客户端 `RunGameState.dec` 只注册 1004 回调，**1001 是请求号不能用于回包** |
| C→S | 3007 Trade | `eShopBugCSC=1000`（请求实际字段名，历史拼写） | — | `trade.shopBuyReq` | `ShopBuyCS{shopId,itemId,num,uid}`；`itemId` = `ShopConfig` 行 id，`num`：装备=1，资源=份数，`uid`：装备店=选中角色 uid |
| S→C | 3007 Trade | — | `eShopBugCSC=1000` | 同上 | `ShopBuySC{itemId,uid,goods=[{type,id,count,uid?}]}` |
| C→S | 3001 Thing | `eEquipmentCS=1017` | — | `inventory.equipmentReq` | `EquipmentCS{uid=角色uid,equipment=装备实例uid,loc=槽位-1(0基；卸下为-1),owner}`。`GameController:EquipmentCS` 内部 `request.loc = loc - 1` |
| S→C | 3001 Thing | — | `eEquipmentSC=1016` | 同上 | `EquipmentSC{uid=角色uid,equipments=[槽位1..8 的装备实例uid，空槽=0]}`（稠密整表快照）；无 errCode，拒绝时不改状态回当前快照 |
| S→C | 3001 Thing | — | `eBrushPropSC=1005` | 同上 | `ThingBrushPropMsgSC{uid=角色uid,propID,valueType=0,intValue}`，每个发生变化的属性一条；`25=CREATURE_PROP_PATK`，`26=CREATURE_PROP_PDEF` |
| C→S | 3001 Thing | `eDrugActorCS=1140` | — | `inventory.drugActorReq` | `DrugActorCS{actorId,resourceId,num}`（界面限 1..20） |
| S→C | 3001 Thing | — | `eDrugActorSC=1141` | 同上 | `DrugActorSC{errCode,actorId}`；失败也回，errCode：`1=eErrOK`，`2=eInvalidNum`（数量非法/库存不足），`17=eErrException`（非丹药资源 perkId=0），`6666=eErrUnknown`（角色或资源不存在） |
| S→C | 3001 Thing | — | `eRemoveStatusSC=1015` | 同上（仅续期） | `RemoveStatusSC{uid=actorId,id=旧状态实例id}` |
| S→C | 3001 Thing | — | `eAddStatusSC=1013` | 同上 | `AddStatusSC{uid,statusInfo={statusId=perkId,creator,turns=0,id,gotMonth,gotFrom=0}}` |
| S→C | 3001 Thing | — | `eResourceRefreshSC=1043` | 同上 / `trade.shopBuyReq` 资源购买 | 复用 `part.buildResourcePartSC(part.resourceEntries(store))` |
| S→C | 3001 Thing | — | `eCreateGoodsSC=1019` | `trade.shopBuyReq` 装备购买 | `CreateGoodsSC{uid=新实例uid,goodsId=EquipmentConfig.id,num=1}`（客户端 `GoodsFactory:CreateGoods` 建实体） |
| S→C | 3001 Thing | — | `ePackageAddItemSC=1028` | 同上 | `PackageAddItemSC{items=[新实例uid]}`（必须在 CreateGoodsSC 之后、且客户端已收过 PackageSC 初始化） |

> 回包 subID 运行时从 `C.pb.Trade/C.pb.Thing` 取，缺失时回落数值常量；测试用 mock pb 验证数值正确（1004/1000/1016/1005/1019/1028/1013/1015/1043/1141）。

### 1.2 已反查但本轮**未实现**的客户端可达协议（后续扩展参考）

- `ThingMsg`：装备强化/洗练/重铸（`eUpdateAllGoodsReformSC`、`eUpgradeSkillSC` 等）、`eThingRelease`（出售/分解方向）、`eChoiceOptionalBoxCS`、`eCreateHeirloomSC`、`eIllusionCS`（幻化）等。
- `TradeMsg`：`eShopRefresh=1003`（`ShopListRefreshSC`，客户端期望 `ret=ShopListSC` 结构）、`eBuyTitleCSC=1005`、`eShopListSC=1002`。公会/声望/竞技场等特殊商店走 `SpecialShopConfig` 与 `PrestigeShop` 系列协议（非本轮范围）。
- 打造/合成（Compose）、炼金制作（非丹药直接服用）未反查实现。
- 本轮只做了商店 `ShopConfig.type=0`（装备）与 `type=1`（资源/丹药）；`type 2..7`（SKU/LOOTGROUP 等，见 §5 统计）返回空 `goods` 的 `ShopBuySC`（`[TRADEDBG] 购买拒绝 ... 暂不支持的商品类型`）。

---

## 2. 客户端帧顺序依据（文件:行）

### 2.1 商店打开
- 请求发出：`app/net/GameController.dec` `ShopOpenCS(shopId)` → `(eTradeMsg, eShopOpenCS=1001)`。
- 回包注册：`app/net/RunGameState.dec` trade 消息表 `tradeMsg[TradeMsg_pb.eShopOpenSC(1004)] = {ret=ShopOpenSC, fun=RunGameState:ShopOpenSC}`（`RunGameState.dec:2007-2069`）：`errCode~=eErrOK` 直接 return；成功按 `type` 打开：`RESOUCE_SHOP_TYPE.VARIETY_SHOP=1 → ShopResBuyWnd:initData(body)`，`MARKET_SHOP=3 → initData(body,true)`。
- 窗口消费字段：`windows/ShopResBuyWnd.dec` `loadTopList` 用 `ShopConfig:get(v.id)`（`v.id` 即 `ShopOpenSC.items[i].itemId`）再查 `ResouceConfig:get(shopItemCfg.goodsid)`；`updateBtnStatus` 要求 `listData_[id].num > 0`、银币 ≥ `prize` 等；`ShopResBuySureWnd.dec:153` 发 `ShopBuyCS(shopID, id, itemNum)`（`itemNum` 是资源份数）。
- 装备店/武器店是本地窗口（`CityHandler onWeaponShop/onArmorShop → UI_OPEN_SHOP_WND`），列表来自 `ShopConfig:getShopList(shopId)`；`windows/city/ShopWnd.dec:417` 发 `ShopBuyCS(shopID, shopInfo.id, 1, 角色uid)`。

### 2.2 购买回包处理
- `app/net/RunGameState.dec:2114-2138` `RunGameState:ShopBuySC(ret)`：`#ret.goods<1` 直接 return（所以失败回空 `goods`，客户端无弹窗不报错）。
- 若 `ShopConfig:get(ret.itemId).type == SHOP_ITEM_TYPE.GOODS(0)` 且 `ret.uid > 0` → `ObtainEquipWnd:init(ret)`（`windows/notice/ObtainEquipWnd.dec:48-82`）：`ret.uid` 是选中的角色 uid，`goods[1].uid` 是新装备实例 uid，`goods[1].id` 是装备定义 id；点确定发 `EquipmentCS(角色uid, 装备实例uid, slot)`。
- 否则按 `goods[i].type/id/count` 合成奖励列表给 `ShopResGainSucWnd`（`REWARD_TYPE.RESOUCE=5` 显示资源）。所以装备回包 `goods={type=4,id=EquipmentConfig.id,count=1,uid=实例uid}` 且 `ShopBuySC.uid>0`；资源回包 `goods={type=5,id=resouceId,count=num}`。

### 2.3 装备帧
- 写入：`windows/notice/ObtainEquipWnd.dec` onSure → `EquipmentCS(角色uid, 装备uid, equip:getSlot())`；`windows/edit/EditEquipWnd.dec` 卸下 → `EquipmentCS(角色uid, 装备uid, 0)`。
- 编码：`app/net/GameController.dec:317-325`：`request.loc = loc - 1`；即线上 `loc=0` 穿戴主手（槽位 1），卸下线上 `loc=-1` → 本模块 `loc>=0` 穿戴到槽位 `loc+1`，`loc<0` 卸下。
- 槽位定义：`app/base/global.dec` `EquipSlot`：`MAINHAND=1 OFFHAND=2 HEAD=3 BODY=4 SHOES=5 ORNAMENT=6 FASHION_HEAD=7 FASHION_BODY=8`；槽位由 `ConstConfig:getEquipType(type).slot` 决定（`app/thing/actor.dec` `Actor:canWearEquip`）。
- 回包应用：`app/thing/thingfactory.dec:364-390` `EquipmentSC`：`for i,v in ipairs(ret.equipments) do local equip=GetThing(v); if equip then equipPart:addEquip(i,equip) else equipPart:removeEquip(i) end end` → 必须按下标=槽位号返回 1..8 稠密切片（空槽 0，不能有 nil 洞）；替换同槽时客户端 `addEquip` 会先移除旧装备。
- 属性刷新：`app/thing/thingfactory.dec:277-310` `ThingBrushPropMsgSC{uid,propID,valueType=0,intValue}` 调 `thing:setProp(propID,value,true)` 刷新面板。本模块发 `uid=角色uid`；顺序为 `EquipmentSC` → 每条变化属性一条 `ThingBrushPropMsgSC`。
- 属性映射：`EquipmentConfig.atk → CREATURE_PROP_PATK(25)`、`pdef → CREATURE_PROP_PDEF(26)` 按已穿戴实例求和后与上次 `equipBonus` 做差值，只发变化项；卸下/替换/重登都用差值精确回退。`str`（需求力量）、`wgt`（重量）、`hitrate/blockrate/blockdef`（系数/概率）不是平加属性，未映射。
- 职业限制：`app/thing/actor.dec:407-440` `canWearWeapon` 用 `JobConfig:get(occ).weapontypes[type]`、`canWearArmor` 用 `armortype` 精确等于装备 `armor`、`canWearFashion` 用 `info.job`。**真表核对发现**：解包的 `jobs.lua` 110 行里 `weapontypes` 全部为空表（0 个非空），若照搬客户端会拒绝所有武器；因此服务端改为「`weapontypes` 非空映射且不含该类型才拒；`armortype` 与 `row.armor` 都为正数且不同才拒」，空/0 一律放行。客户端 UI 自身仍会先拦截不合规按钮。

### 2.4 丹药
- `windows/castle/alchemy/AlchemyPillWnd.dec:98-127`：读 `ResouceConfig:get(resourceId).perkId/perkGroup/duration`，数量取 `ResourcePart:getResValue(id)`，已服状态 `statusPart:getStatusById(perkId)`，剩余月份 = `status.gotMonth - user_:getProp(USER_PROP_TIME)`；`AlchemyUsePillSureWnd.dec:53-58` 发 `DrugActorCS{actorId,resourceId,num}`；`AlchemyPillWnd.dec:170-182` 收 `DrugActorSC{errCode,actorId}` 后整表刷新 → 状态帧、资源刷新帧必须在 `DrugActorSC` 之前。
- `app/thing/status.dec:122-174` `StatusPart:addStatus`：`data.id` 是状态实例 id，`data.statusId` 是 `StatusConfig` 键；同 id 重复 `addStatus` 直接 return。
- 续期同种效果：先 `RemoveStatusSC{uid,id=旧实例id}`，再 `AddStatusSC` 新实例；新 `gotMonth = max(当前月份, 旧 gotMonth) + duration * num`（首次 = 当前月份 + duration*num）。当前月份取 `user.props[USER_PROP_TIME=248]`，缺失回落 `user.worldTime`。
- 资源刷新复用 `part.resourceEntries(store)` + `part.buildResourcePartSC(res)`（`part.lua:343/76`）。

### 2.5 登录补发与 PackagePart 崩溃（`equipments_` nil）的职责划分
- 崩溃现象：`app/thing/part/package.luac:60 attempt to index field 'equipments_' (a nil value)` —— 客户端 `PackagePart` 的 `items_/equipments_/illusions_` 只在 `PackagePart:init()` 里创建，而 `init()` 只在 `ThingFactory:PackageSC`（`ePackageSC=1027`）被调用；`CreateGoodsSC` 只调用 `GoodsFactory` 建实体，`PackageAddItemSC` 若先于 `PackageSC` 到达就会在 nil 上索引。
- 现 `login.flushPendingGroups`（`login.lua:330-368`）已按此修正：先 `CreateGoodsSC`（过滤掉 `buildGoodsFrames` 里的 `PackageAddItemSC`），再**无条件**发一帧 `PackageSC{items=全部 goods uid}`（空包也发）完成 `PackagePart:init()` 与物品装载。**登录期不再需要也不应该发 `PackageAddItemSC`**。
- 在线购买时客户端早已完成 `PackageSC` 初始化，故 `trade.shopBuyReq` 在线路径顺序为 `ShopBuySC` → 货币 `ThingBrushPropMsgSC` → `CreateGoodsSC` → `PackageAddItemSC`（新 uid 先建实体再入包）。
- 装备栏与丹药状态依赖 `PackagePart` 与 `StatusPart` 就绪：`inventory.buildLoginFrames(store)` 产生的 `EquipmentSC(1016)` / `AddStatusSC(1013)` 必须在 `PackageSC` 帧**之后**追加到同一补发批次（见 §4 精确片段）。
- `CreateGoodsSC` 字段名用 `goodsId`（不是 `goodsID`）；`EleCreateGoods` 没有 SC 变体，枚举是 `eCreateGoods=1019`。

---

## 3. store 存档字段

全部为纯 Lua 表，可由 `data/store.lua` 的编码/保存与 `restoreNumericKeys` 还原（`logic-shop-inventory.lua` 第 8 节用 encode→decode→restoreNumericKeys 实测往返）。

| 字段 | 结构 | 说明 |
|---|---|---|
| `store.things[uid]` | `{ uid=number, goodsId=number, count=1, kind="goods" }` | 背包装备实例；`uid` 由 `shopcfg.newThingUid` 分配（扫 things/actors 最大 uid 与 `nextThingUid`/100000 取 max+1）；`goodsId` 是 `EquipmentConfig` 主键（`EquipmentConfig:get(goodsId)`）；`login.lua:337-341` 的补发扫描条件 `kind==nil or kind=="goods"` 与之一致 |
| `store.nextThingUid` / `store.nextUid.thing` | number | 实例 uid 水位 |
| `store.actors[actorUid].equip` | `{ [槽位1..8] = 装备实例uid }` | 角色装备栏；仅保存已穿戴槽位；空槽 nil，回包时补 0 稠密 |
| `store.actors[actorUid].equipBonus` | `{ [25]=atk合计, [26]=pdef合计 }` | 上次已计入 `actor.props` 的装备加成；用于精确差值/回退，重登后也靠它计算卸下差值 |
| `store.actors[actorUid].props[25]/[26]` | number | 角色面板属性（已含装备加成）；属性帧 `intValue` 与之同步 |
| `store.actors[actorUid].statuses` | 数组 `{ {statusId=perkId, creator=actorUid, turns=0, id=状态实例id, gotMonth=到期月份, gotFrom=0}, ... }` | 丹药状态列表；同 `statusId` 只保留一条（续期替换旧实例） |
| `store.nextStatusId` | number | 状态实例 id 水位（扫所有角色状态取 max+1） |
| `store.resources[resourceId]` | `{ value=数量, gen=0, lastYear=0, curYear=0 }`（兼容纯数字） | 资源/丹药库存；购买 `type=1` 累加，使用丹药扣减；`ResourceRefreshSC` 由 `part.resourceEntries` 读取 |
| `store.shops["s"..shopId]` | `{ day=user.worldTime, bought={ ["i"..itemId]=当日已购份数 } }` | 商店当日限购/库存计数；`day` 变化自动清零 `bought`；键带字母前缀防 JSON 数字键丢失（数值键在数组/对象往返中不可靠） |
| `store.user.props[245]` / `[247]` | number | 银币 / 水晶（`USER_PROP_SILVER/CRYSTAL`）；`shopcfg.getSilver/setSilver/getCrystal/setCrystal` 为唯一读写口，并同步 `user.silver/crystal` |
| `store.user.props[248]` | number | `USER_PROP_TIME` 当前月份，丹药 `gotMonth` 基准 |
| `store.user.worldTime` | number | 商店 `day`/跨天重置基准（资金刷新帧 `uid=store.user.uid`） |

---

## 4. Lead 集成精确步骤

### 4.1 `服务端/logic/init.lua`（唯一必改处：模块列表加一行）

`modules` 列表当前在 `init.lua:364-367`：

```lua
    local modules = {
        "logic.marriage", "logic.social", "logic.recruit", "logic.task",
        "logic.growth", "logic.achievement", "logic.trade",
    }
```

改为（在 `"logic.trade"` 后加 `"logic.inventory"`）：

```lua
    local modules = {
        "logic.marriage", "logic.social", "logic.recruit", "logic.task",
        "logic.growth", "logic.achievement", "logic.trade", "logic.inventory",
    }
```

说明：
- `logic.trade` 已在列表中：日志 `[ROUTES] 已合并 logic.trade 路由 1 条` 表明 `trade.ROUTES` 中新增的 `3007/1001` 打开商店路由已自动并入；`3007/1000` 与旧表重复被跳过（旧表 handler 即 `trade.shopBuyReq`，增强后的购买路径已生效，`logic-trade.lua` 164 项旧断言全过）。
- 加入 `logic.inventory` 后，合并日志应出现 `[ROUTES] 已合并 logic.inventory 路由 2 条`，即注册：
  - `{ C.cmd.THING(3001), 1017, inventory.equipmentReq, ... }`
  - `{ C.cmd.THING(3001), 1140, inventory.drugActorReq, ... }`
- 不需要改 `const.lua`（`shopcfg.lua` 自带 REWARD_TYPE 常量；`C.prop` 已有 245/247/248/25/26）；不需要改 `thing.lua` / `part.lua` / `recruit.lua`；不需要在 `init.lua` 里新增 `CMD_MODULE`/`CLASS_OVERRIDE`。

### 4.2 `服务端/logic/login.lua`（仅 `flushPendingGroups` 内加补发钩子）

在 `login.lua` 的 `if p.goodsPending then ... end` 块内、`print("[ACTORDBG] 进游戏后补发背包 PackageSC ...")`（当前第 367 行）之后、`end`（第 368 行）之前插入：

```lua
        -- 【v4 商店/装备/丹药】PackageSC 已初始化 PackagePart，再补发装备栏与已服丹药状态
        local okInv, inv = pcall(require, "logic.inventory")
        if okInv and type(inv) == "table" and type(inv.buildLoginFrames) == "function" then
            local okF, iframes = pcall(inv.buildLoginFrames, store)
            if okF and type(iframes) == "table" then
                for _, f in ipairs(iframes) do
                    frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
                end
                print("[ACTORDBG] 进游戏后补发装备/丹药帧 " .. #iframes .. " 帧")
            else
                print("[ACTORDBG] inventory.buildLoginFrames 失败: " .. tostring(iframes))
            end
        end
```

说明：
- 必须在 `PackageSC` 同批次之后（`EquipmentSC` 的 `equipManager_:addEquip` 依赖 `PackagePart` 已 `init()`；装备实例实体已在同批前面的 `CreateGoodsSC` 建好）。
- `buildLoginFrames` 返回 `{ {cmdID=3001, subID=1016|1013, msg=..., desc=...}, ... }`：先所有「有装备」角色的 `EquipmentSC`（actor uid 升序），再所有「有状态」角色的 `AddStatusSC`（状态 id 升序）；无装备无状态的角色不发帧，空存档 0 帧。
- 其它文件无需改动。

---

## 5. 真实配置核对（`临时/shop/cfgdata/*.lua` 实读，供真机/后续类型参考）

| 配置 | 实测 |
|---|---|
| `equipments.lua` | 3708 行，34 种 `type`；`atk` 范围 0..361，`pdef` 0..148；`str/wgt/hitrate/blockrate/blockdef/armor/type/isVirtual` 字段存在 |
| `const.lua` | `equipments` 段 37 条，每条 `{type, loc, slot, isShield}`，例如 type 9→slot 1、21→slot 1、11→slot 1（与 `ConstConfig:getEquipType(type).slot` 一致；`inventory.slotOfRow` 优先取它，缺配置时回退静态表 1..60→1、61..66→2、71→3、72→4、73→5、74→6、91→7、92/95→8） |
| `jobs.lua` | 110 行；`armortype` 取值 0..4；`weapontypes` **全部为空表/缺失**（非空数 = 0）→ `jobAllows` 对空表放行武器，防误拒；职业行还有 `jobid/weapon...` 等字段 |
| `resources.lua` | 390 行；含 `perkId` 的丹药 10 条（如 9007/9009/9006/9008 `perkGroup=1 duration=3`，9010 `perkGroup=2 perkId=9011`），字段名为 `resourcesID/resourcesName/des`（不是 `id/name`），本模块只依赖 `perkId/perkGroup/duration` 均存在 |
| `shop.lua` | 15996 行；`type` 分布：`0: 295`（装备）、`1: 4382`（资源）、`2: 10822`、`3: 139`、`4: 196`、`5: 145`、`6: 1`、`7: 16`。本轮实现 type 0 与 1；其余类型优雅拒绝 |

> 注：早前草稿曾把 `type=0/1` 行数记反，以上为本次直接加载真实 cfgdata 的统计结果。

---

## 6. 功能矩阵 / 限制

| 能力 | 状态 | 行为要点 |
|---|---|---|
| 打开资源/材料商店 `ShopOpenCS→ShopOpenSC` | ✅ | 回包 subID 1004；过滤 `goodsid=0` 或配置缺失的占位行；`num` 为当日剩余库存（限购行 `max_num-当日已购`，否则 `max_num` 或 9999）；`prize` 实际单价（`crystal_prize1>0` 优先）；`isbuy` 限购行当日已购>0 为 1；`day` 世界时间 |
| 买装备（银币价 / 水晶价） | ✅ | 校验商品存在、装备配置存在、数量=1、限购、余额；扣款（props 245 或 247）；`store.things` 建实例；回包+帧顺序 `ShopBuySC → 货币帧 → CreateGoodsSC → PackageAddItemSC` |
| 买资源/丹药（银币价 / 水晶价） | ✅ | 校验商品/资源配置/整数数量>0/库存/限购/余额；扣款；`store.resources[id].value += num`；`ShopBuySC{goods={type=5,id=resouceId,count=num}} → 货币帧 → ResourceRefreshSC` |
| 余额不足 / 未知商品 / 非法数量 / 商店不匹配 / 配置缺失 / 超限购 | ✅ | 只回空 `goods` 的 `ShopBuySC`（客户端静默返回），零副作用 |
| 限购与跨天重置 | ✅ | `store.shops["s"..shopId]`；`worldTime` 变化清空当日 `bought`，列表库存恢复 |
| 穿戴装备 | ✅ | 校验实例存在、非虚拟、槽位匹配、职业（宽松，真表安全）、未被其他角色穿戴；写 `actor.equip[slot]`；重算差值；回 `EquipmentSC` 快照 + 变化属性帧 |
| 替换（同槽换装备） | ✅ | 槽位直接替换；按新旧加成差值更新属性（不重复累加） |
| 卸下装备 | ✅ | 客户端 `loc=0 → 线上 -1`；按差值回退属性；未穿戴重复卸下幂等只回快照 |
| 重复穿戴同一件 / 同槽 | ✅ | 幂等：只回 `EquipmentSC`，不重复加属性 |
| 非法穿戴（未知角色/实例/虚拟/槽位错/他人物品/职业不符） | ✅ | 状态不变，回当前快照；未知角色不回帧仅日志 |
| 丹药使用（首次） | ✅ | 扣 `store.resources[resourceId].value`；新增状态 `gotMonth=当前+perkId.duration*num`；帧顺序 `AddStatusSC → ResourceRefreshSC → DrugActorSC` |
| 丹药续期（同 perkId） | ✅ | 旧实例移除帧 `RemoveStatusSC{uid,id}` → 新 `AddStatusSC`（`gotMonth=max(现在,旧到期)+duration*num`，新实例 id）→ `ResourceRefreshSC → DrugActorSC` |
| 丹药非法（未知角色/资源/非丹药/数量非 1..20 整数/库存不足） | ✅ | 只回 `DrugActorSC{errCode,actorId}`，不扣资源不改状态；续期后耗尽再服同理 |
| 存档与重登 | ✅（需 Lead 加 §4.2 钩子） | JSON 编码往返保留 things/equip/equipBonus/props/statuses/resources/shops；重登补发 EquipmentSC/AddStatusSC；重登后卸下/续期以存档数据为基准正确 |
| 多角色互斥 | 部分 | 同一装备实例不能同时被两个角色穿戴（后请求者拒绝）；**不支持** `EquipmentCS.owner` 的角色间直接转移（客户端先卸下再穿上即可） |
| 其它商品类型 `type=2..7`、特殊商店（声望/竞技场/公会/SKU） | ❌ 未实现 | 优雅拒绝（空 goods）；打开资源商店仅在 type 1/3 有窗口；`SpecialShopConfig` 未接 |
| 强化/洗练/幻化/出售/分解/打造/合成 | ❌ 未实现 | 本轮优先主线「买→进包→穿戴→属性→卸下→丹药消耗」；协议名见 §1.2 |
| 装备二级属性 | 限制 | 仅 `atk→PATK(25)`、`pdef→PDEF(26)`；`hitrate/blockrate/blockdef/str/wgt/armor/skill/rank` 等未写入角色属性；耐久/强化等级/词缀不建模 |
| 时装槽 7/8 | 限制 | 服务端不校验 `info.job`（客户端 `canWearFashion` 先拦）；属性加成仍按 atk/pdef 累加 |
| 旧存档 | 说明 | 旧存档中已有的 `store.things`（kind 缺失或 "goods"）会被现有登录 `PackageSC` 补发；不会有预设装备栏/状态，首次穿戴/服用后写入存档 |
| 虚拟装备 `isVirtual>0` | ✅ 拒绝穿戴 | 实例不存在/配置缺失/虚拟均拒绝 |

---

## 7. 测试命令与结果

LuaJIT：本机安装 LuaJIT 2.1 并加入 PATH（或设置 `ZS_LUAJIT`），runner 自动探测。

新单测（被 runner 自动发现，文件名 `logic-shop-inventory.lua`）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File E:\手游解包\诸神\离线改造\测试\logic-run.ps1 -Filter shop-inventory
# 结果：PASS  379 项断言全部通过 ; PASS logic-shop-inventory.lua (exit=0) ; ALL PASS: 1 script(s)
```

全量回归（25 个脚本，含原 `logic-trade.lua`、`logic-store.lua`、`logic-login-package.lua`、`logic-v4-wire.lua`、`logic-integration-router.lua`）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File E:\手游解包\诸神\离线改造\测试\logic-run.ps1
# 结果：ALL PASS: 25 script(s)
```

覆盖节（`logic-shop-inventory.lua`）：
1. `ROUTES 导出`：trade 含 3007/1000、3007/1001（且未把回包 1004 注册为请求）；inventory 含 3001/1017、3001/1140 共 2 条。
2. `打开商店 ShopOpenCS`：shop 11 回包 subID=1004≠1001、errCode=1、type=1、4 条有效行（过滤占位/缺配置）、字段 itemId/num/prize/isbuy/leftTime；shop 21 type=0 五行首行 prize=500 num=2、水晶价 30；未知商店 errCode=6666 空列表。
3. `购买装备`：帧序列 `3007:1000,3001:1005,3001:1019,3001:1028`；ShopBuySC 字段（type=4,id=1100100,count=1,uid=新实例）；货币帧 propID=245 值 4500；CreateGoodsSC/PackageAddItemSC 与实例；银币 5000→4500、水晶不变、背包 +1、已购=1。
4. `装备限购/跨天重置`：第二件成功银 4000；第三件拒绝不扣款不建实例；列表售罄 num=0 isbuy=1；`worldTime 100→101` 库存恢复 2/isbuy=0，可再买扣至 3500 共 3 件。
5. `余额不足/水晶价/非法请求`：银币不足、水晶不足均单帧空 goods 零副作用；水晶购买 100→70 propID=247 值 70、goods.id=7200100；8 种非法请求（未知商品/num 0、-1、2、1.5/商店不匹配/装备配置缺失/goodsid=0）逐条单帧空 goods 且余额与背包不变。
6. `购买资源/丹药`：银币 5000→4970、1601 数量 2、ResourceRefreshSC 值 2；超限购（2+8>9）拒绝；买满 9 份再扣 105→4865、售罄 num=0 isbuy=1；银币不足拒绝；水晶 100→90 propID=247 值 90、1801 数量 2；5 种非法资源请求全部空 goods 无副作用。
7. `装备穿戴/卸下/替换`（用商店买到的 6 件实例）：未知角色不回帧；未知实例/空栏快照 8 个 0；槽位不匹配拒绝；穿主手剑 10+3=13（propID=25）；穿护甲 5+12=17（propID=26）；穿盾/戒指仅快照；重复穿戴幂等不叠加；剑放副手拒；替换主手 13→18；他人已穿拒绝且回 A2 空快照；卸未穿戴幂等；卸主手回 10；卸盾仅快照；卸甲 17→5；卸戒指全 0；equipUid=0 拒绝；虚拟装备拒绝。
8. `丹药使用`：备货与扣款；未知角色 6666、未知资源 6666、非丹药(perkId=0) 17 且不扣；num 0/21/1.5/-2 → 2；数量不足 → 2；首次服 1601×2 帧序 `1013,1043,1141`、statusId=30001、gotMonth=10+6*2=22、资源 3→1；续期服 1601×1 帧序 `1015,1013,1043,1141`、RemoveStatus id=旧实例、新实例 id 不同 gotMonth=22+6=28、资源 1→0、同 perkId 状态仍 1 条；耗尽再服只回 DrugActorSC(err=2) 状态不变；异种 1801×2 gotMonth=10+12*2=34、A1 两条状态；A2 服 1602×1 statusId=30002 gotMonth=13、A2 1 条状态。
9. `存档往返+重登补发`：encode→decode→restoreNumericKeys 后 things[uid]、equip[1]/[4]、props[25]=18/[26]=17、equipBonus 8/12、银币 47500、水晶 70、限购计数保留；`buildLoginFrames` 仅 1 条 EquipmentSC(1016) uid=A1，equipments=`atk8,0,0,armor,0,0,0,0`；重登后卸主手回 10、卸甲回 5；丹药 store 往返后 resources 1601/1801 余量 0 不丢、props[248]=10、A1 两条/A2 一条状态；`buildLoginFrames` 3 条 AddStatusSC（A1 30001 gotMonth=28、A1 30003 gotMonth=34、A2 30002 gotMonth=13）；重登后新购 1601 再服，续期 gotMonth=max(10,28)+6=34。
10. `职业穿戴限制（真表形状）`：注入假 `ConstConfig.getEquipType` 与 `JobConfig.get`：occ=2(armortype=2) 穿 armor=1 护甲拒绝；occ=4(weapontypes={[12]=true}) 穿 type=11 剑拒绝；occ=1(armortype=1, weapontypes 空表) 穿剑/护甲均允许；卸下不受限。

> 另：`logic-trade.lua`（旧购买路径回归）、`logic-store.lua`、`logic-login-package.lua`、`logic-v4-wire.lua` 等其余 24 个脚本全部 PASS（25/25）。

---

## 8. 真机验证步骤（Lead / 真机执行；本代理未操作真机）

1. 按 §4 改 `init.lua`（`modules` 加 `"logic.inventory"`）与 `login.lua`（PackageSC 后补发），打包安装。
2. 启动日志确认：`[ROUTES] 已合并 logic.inventory 路由 2 条`、`[ROUTES] 已合并 logic.trade 路由 1 条`、`[ROUTES] 跳过重复路由 logic.trade 3007/1000`；进游戏后有 `[ACTORDBG] 进游戏后补发背包 PackageSC` 与 `[ACTORDBG] 进游戏后补发装备/丹药帧 N 帧`（老存档无装备/状态时 N=0 不发帧）。
3. 杂货铺/市场：点开商店，确认窗口加载出商品与价格（非空非 0）；服务端日志 `[TRADEDBG] 打开商店 shop=<id> type=<t> 商品行=<n> day=<d> err=1`。若窗口不弹：先查回包 subID 是否 1004（`RunGameState` 只注册 1004），再查商店 `shopId` 是否在 `ShopConfig` 有行、行 `type` 是否为 1（杂货铺）/3（市场）。
4. 购买丹药（如资源 9007 等 `perkId>0` 的炼金丹药所在商店）：日志 `[TRADEDBG] 购买资源 shop=... goods=... num=...`；资源栏数量增加、银币/水晶减少；`ShopResGainSucWnd` 显示奖励。
5. 购买装备（武器店/防具店）：日志 `[TRADEDBG] 购买装备 shop=... item=... goods=... 新uid=... 角色=...`；弹 `ObtainEquipWnd` 选角色确定；背包出现该装备（客户端未报 `PackageAddItem`/`equipments_` 错误）。
6. 装备栏穿戴：点装备→穿戴；日志 `[INVDBG] 穿戴装备 角色=... 装备=... goodsId=... 槽位=1(MAINHAND)` 且 `属性变化=N 项`；角色面板攻击/防御数值上升（如 +atk/+pdef）。替换另一把武器看差值而非叠加；卸下看日志 `[INVDBG] 卸下装备 ...` 与面板回落；重复点同一件/卸空槽应幂等无属性飘动。
7. 丹药使用：炼金/背包使用丹药，选 1..20 数量；日志 `[INVDBG] 使用丹药成功 角色=... 资源=...`；资源数量扣减、角色状态栏出现对应状态/剩余月份；同种再服月份延长（日志先 Remove 后 Add）；库存耗尽或数量非法时窗口提示失败且资源不扣。
8. 保存重登（杀进程重开离线服读档）：背包装备仍在、已穿戴装备仍在装备栏且属性保持（日志补发 EquipmentSC/AddStatusSC）；重登后再卸下装备属性正确回退；重登后再服同种丹药月份在上次到期基础上延长。
9. 回归观察客户端日志：不应再出现 `app/thing/part/package.luac:60 attempt to index field 'equipments_' (a nil value)`；如仍有，检查是否某处提前发送了 `PackageAddItemSC` 或 `EquipmentSC` 早于 `PackageSC`（本模块在线购买走 `PackageAddItemSC` 仅在已进游戏后客户端已完成 init 的场景）。

---

## 9. 未完成 / 未知项（交接）

1. **未在真机执行**：全部结论来自客户端 `.dec` 反汇编、真实配置表与 LuaJIT 单测；真机可能还有 UI 层校验（如装备按钮职业/等级/前置条件、商店开放条件）与本服务端字段假设不同，需按 §8 观察日志定位。
2. **属性影响战斗的深度未知**：当前只写 `ActorPart.props[25]/[26]` 并刷 `ThingBrushPropMsgSC`，客户端面板会变；若战斗结算/武器伤害另读 `EquipPart` 的 `weaponStr_` 或 `Thing:getProp` 其它属性（如 `hitrate/blockrate/blockdef/str/wgt`），需后续补充映射与刷帧；未验证。
3. **丹药 `duration` 单位**：真实丹药 `duration=3` 按「月份」写入 `gotMonth`（与 `AlchemyPillWnd` 的 `gotMonth - USER_PROP_TIME` 解释一致）；若客户端实际把 `gotMonth` 当别的单位（如年/回合）需按真机状态栏显示校正。`USER_PROP_TIME` 是否随游戏内时间推进由 Lead 的时间模块负责。
4. **续期 `RemoveStatusSC` 的 `id` 语义**：取旧状态实例 `id`（`StatusPart:addStatus` 以 `data.id` 去重）；若客户端 `StatusPart:removeStatus` 实际按别的键（如 `statusId`），需真机确认。测试已验证 store 层行为。
5. **未接商品类型 2..7、特殊商店、强化/出售/打造/合成/幻化/转移**（§1.2、§6）。
6. **`login.lua` 钩子尚未由 Lead 合入**（本轮边界禁止改 login.lua）；未合入时在线穿戴/丹药与购买可用，但**重登后已穿装备与丹药状态不会补发**（存档仍在，客户端需收到 `EquipmentSC`/`AddStatusSC` 才显示）；已给精确片段 §4.2。
7. `shopOpenReq` 对装备店 `type=0` 也会返回列表（`ShopResBuyWnd` 不消费 type=0；装备店本来走本地 `ShopWnd` 用 `ShopConfig:getShopList`，无需 `ShopOpenCS`）。
