# 邮件系统（eSocialMsg = 4000）

> 范围：离线单机服务端邮件闭环。只改了 `服务端/logic/social.lua`，新增 `测试/logic-mail.lua`、同步更新 `测试/logic-social.lua`，新增本说明。`init.lua` / `login.lua` / `const.lua` / `thing.lua` 的集成改动由 Lead 完成（现状见 §5）。

## 1. 已实现功能

| 路由 | 处理函数 | 行为 |
|---|---|---|
| `4000/1001 MailListCS{id,page}` | `M.mailListReq` → `M.buildMailListSC` | 读取邮件列表。存档尚未种信时自动种入 2 封系统邮件（仅第一次，`store.mail.seeded=true`）；返回 `MailListSC{mails[],newMail,page}`。 |
| `4000/1002 ReadMailCS{id}` | `M.readMailReq` | 合法且未读 → `status=READ(1)`、落盘、推 `UnReadMailSC`；合法已读/已领 → 幂等回 OK 不动状态；缺失/≤0/越界 → `eInvalidNum(2)`；格式合法但不存在 → `eOperationWrong(12)`，均不改状态。 |
| `4000/1003 TakeMailCS{reserve,id[]}` | `M.takeMailReq` | 整批先校验后提交；已领取的 id 跳过发奖（幂等）；全部未领均合法才一次性发奖、标 `TAKE(2)`、落盘；回 `TakeMailSC{errCode,id[]}`，并按需推 `ThingBrushPropsMsgSC` 与 `UnReadMailSC`。 |
| `4000/1008 DeleteMailCS{reserve,id[]}` | `M.deleteMailReq` | 校验整批后从 `store.mail.items` **真删除**并落盘；回 `DeleteMailSC{errCode,id[]}` + `UnReadMailSC`。 |
| 下发 `4000/1007 NewMailSC` | — | 离线版不主动推；`MailListSC.newMail` 承担分页「还有更多」标志。客户端不在线收新邮件。 |
| 下发 `4000/1009 UnReadMailSC{status}` | `M.pushUnread` / `M.buildUnreadSC` / `M.loginFrames` | `status=1` 有未读、`0` 无未读。首次种信、读信变化、领奖、删除后推；登录补发走 `M.loginFrames(store)`（只读，不改存档）。 |

所有新路由都经 `M.ROUTES` 导出；原 `getRankListReq / buildRankListSC`（1005→1006）与 `getServerTimeReq / buildServerTimeSC`（3001→3002）代码和语义未改。

## 2. 存档结构（`store.mail`）

```lua
store.mail = {
  seeded = true,          -- 是否已种过系统邮件
  nextId = 3,             -- 下一封可用 id（单调递增）
  items = {               -- 始终为稠密数组，JSON 往返后仍是数组
    {
      id = 1,
      status = 0,         -- 0 未读 / 1 已读(READ) / 2 已领取(TAKE)
      sendTime = "2026-12-16 03:20:00",  -- os.date("%Y-%m-%d %H:%M:%S")
      entity = {
        receiver = 10001, receiverName = "佣兵团名",
        sender = 0, senderName = "诸神皇冠运营团",
        title = "欢迎来到诸神皇冠", content = "……",
        loots = {},       -- repeated int32
        rewards = { { rewardType = 2, id = 0, count = 1000 } }, -- repeated RewardEntity
      },
    },
  },
}
```

- `MailListSC` 的每条 `Mail` 全部字段都显式赋值（包括 required 的嵌套 `entity`、字符串、`loots`/`rewards` 列表），单独编码可解码。
- 老的已有邮件但没有 `seeded` 标记的存档：视为已种过，标 `seeded=true` 不再补发，也不重复发奖。
- 公开辅助：`M.appendMail(store, def)` 追加一封（仅改内存）；`M.ensureSeed(store)` 首次种信，返回新增封数；`M.buildMailListSC`、`M.buildUnreadSC`、`M.loginFrames` 为纯函数。

## 3. 种子邮件

首次触发（`MailList`，或 Lead 已在登录流程调用 `ensureSeed`）种入 2 封：

1. **欢迎来到诸神皇冠**（id=1，无附件，未读）：发件人「诸神皇冠运营团」，可读、读后可删。
2. **离线启程礼**（id=2，`rewards={{rewardType=2(SILVER), id=0, count=1000}}`，未读）：领取时 `store.user.silver += 1000`，同步 `user.props[USER_PROP_SILVER]`，下发 `ThingBrushPropsMsgSC{uid=user.uid, propID={USER_PROP_SILVER}, intValue={新余额}}`（`ThingMsg_pb`，cmd `C.cmd.THING` / `C.pb.Thing.eBrushPropsSC`），客户端 `ThingBrushProps` 会刷新顶栏银币并飘字。

列表按 id **降序（新→旧）** 返回：首页 `mails[1]` 是启程礼(id=2)，`mails[2]` 是欢迎信(id=1)。客户端 `MailWnd:uniqueData` 会把多页合并后按 id 升序排序展示。删光所有邮件后 `seeded` 仍为 true，不会复活重发。

## 4. 分页 / 领奖 / 删除规则

### 分页（`MailListCS{id,page}`）
- 方向与客户端一致：`page==1` = 往新查（`id > 游标`，升序取近 `PAGE_SIZE=10` 条）；其它值（含 `0`）= 往旧查（`id < 游标`，降序取近 10 条）。`id=0` 视同 `INT32_MAX` 首页；缺失/非法 `id/page` 有保底，不崩溃。
- `MailListSC.newMail` 是「该方向是否还有更多」分页标志（客户端 `MailWnd.dec:156-160`），不是未读数：`hasMore and 1 or 0`。
- `MailListSC.page` 原样回显请求值（旧单测以 `page=3` 验证回显，真实客户端只发 0/1）。
- 每页条数 10 为离线自定值（原版未确认）；`MAX_PAGE_REQ=1000` 为单次请求 id 上限。

### 领奖（`TakeMailCS{reserve,id[]}`）
- 错误码：`ErrCodeDef` 真实枚举 `eErrOK=1`、`eInvalidNum=2`、`eOperationWrong=12`。空列表/超 1000 个/含非正或越界 id/无存档 → `eInvalidNum`，回显规整后 id 列表；不存在的 id → `eOperationWrong`，回显请求列表（去重前）。
- 整批事务：先遍历全部 id 与附件，任何一封不存在、无附件、奖励类型不支持或数量非法 → 整批 `eOperationWrong`，零发放、状态与余额不变。
- 幂等：`status==TAKE` 的 id 跳过；混合「已领取 + 未领取」只发未领取部分；整批均已领取 → 回 `eErrOK` + 去重 id，不加钱、不发资源/未读帧（仅这一帧 TCP 回包），客户端仍按回显标 TAKE。同一请求内重复 id 去重保序只发一次。
- 提交顺序：全部校验（含余额上限 `MAX_NUM=2000000000`，防 int32 溢出）→ 标 `TAKE` → 加 `user.silver/crystal` 与 `user.props[...]` → 发 `TakeMailSC` → 发 `ThingBrushPropsMsgSC` → 发 `UnReadMailSC` → `ctx.store_dirty()` 落盘。Lua 单线程、提交段无 yield/异常路径。
- **仅支持的类型**：`rewards` 中的 `rewardType=2` 银币（SILVER）与 `rewardType=3` 水晶（CRYSTAL），取值来自 `app/base/global.dec` 的 `REWARD_TYPE`；这两类已按现有 `task.lua` 的发钱/推送写法实现。`loots`（物品掉落）与其它 `rewardType` **不支持**：带 loots 或其它类型的邮件领取时整批拒绝 `eOperationWrong`（`[MAILDBG] TakeMail reject ... loots_not_supported / unsupported_type_N`），不假发、不标已领，可读可留。无奖励的纯文本信也拒绝领取（调用方客户端本就不会显示领取按钮）。
- 领奖不清未读以外状态：`TAKE` 同时表示已读；若领取时邮件仍 `UNREAD` 直接置 `TAKE`。

### 删除（`DeleteMailCS{reserve,id[]}`）
- 错误码同上：空/超限/含非法数值 id → `eInvalidNum`；其余整批校验，任意一封不满足 → `eOperationWrong`，整批不删。
- 附件判定：`entity.loots` 或 `entity.rewards` 非空即视为有附件。
  - **有附件**：必须已 `TAKE` 才可删；未领取（未读或仅已读）拒绝，保护未领取附件。
  - **无附件**：须已 `READ` 或 `TAKE`；未读纯文本信拒删（与客户端「删除已读」一致，`MailWnd.dec:549-558`）。
- 成功后按 id 过滤重建稠密数组真删除；回 `DeleteMailSC{errCode=eErrOK,id=去重后id}` → `UnReadMailSC` → `store_dirty()`。重复删同 id 因不存在回 `eOperationWrong`。

## 5. 集成现状 / 需要 Lead 的改动

- `logic/init.lua`（已由 Lead 改好，本次未改该文件）：
  - `CLASS_OVERRIDE.SocialMsg_pb` 已包含 `eMailList="MailListCS"`、`eReadMail="ReadMailCS"`、`eTakeMail="TakeMailCS"`、`eDeleteMail="DeleteMailCS"`（现文件 117–120 行）；`eNewMail`/`eUnReadMail` 为 S→C 保持不登记。
  - 模块列表已包含 `"logic.social"`（现文件 349 行附近），`M.ROUTES` 的 4 条路由全部合并（1001 与既有路由同键被去重，1002/1003/1008 新增）。
- `logic/login.lua`（已由 Lead 接入，本次未改）：登录后补发段先 `pcall(social.ensureSeed, store)` 再 `pcall(social.loginFrames, store)` 把返回帧收集进登录响应（现文件 434–453 行）。`loginFrames` 返回 `{ {cmdID=4000, subID=1009, msg=UnReadMailSC} }`，与 login.lua 期望的 `cmdID/subID/msg` 字段一致；`ensureSeed` 会种信并置 `seeded`，随后 `loginFrames` 纯只读统计，首登即推 `status=1` 红点；老号若在登录时已种信，首次打开邮件不会重复种。若未接入 login.lua，首次打开邮件窗时 `mailListReq` 也会种信并推 `UnReadMailSC`。
- **本模块无需再改 init.lua/login.lua**；若需回退到未集成版本，则 init.lua 需上述 4 条 `CLASS_OVERRIDE` + 模块列表 `"logic.social"` 两项缺一不可（缺类名映射会让 1002/1003/1008 请求解析为 nil）。

## 6. 测试

命令（在 `E:\手游解包\诸神\离线改造\测试` 下）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\logic-run.ps1 -Filter mail
powershell -NoProfile -ExecutionPolicy Bypass -File .\logic-run.ps1 -Filter social
```

结果（2026-12-16，LuaJIT runner）：

- `logic-mail.lua`：**PASS=292 FAIL=0**，exit=0。全部走 `Logic.handleFrame("game", 4000, subID, raw, ctx)` → 路由 → `Logic.parseRequest` → handler → `ctx.respond` → 独立 `pbwrap.decode` 的 wire 级路径。`[MAILTEST] 4000/1002,1003,1008 路由已注册=true/true/true`、`CLASS_OVERRIDE(eReadMail/eTakeMail/eDeleteMail): init.lua 已生效`。
  - 覆盖：首次种子（2 封、中文发件人/标题/正文、时间格式、银币附件、二次打开不重种、老存档不重种、删光不复活、登录 `loginFrames` 不种信）；列表字段完整（id/status/entity.receiver/receiverName/sender/senderName/title/content/loots/rewards/sendTime 及独立解码）；分页（page 0/1/3/越界、id=0、超 INT32、多页游标、newMail 标志）；读信（未读→已读落盘、重复读幂等、TAKE 保持、非法 id 错误码与回显）；领奖（银币 +1000 且 `store.user.silver` 与 `props` 同增并落盘、`ThingBrushPropsMsgSC` 的 uid/propID/intValue、单封重复领取/整批均已领取/同批重复 id/混合已领取+未领取的幂等与只发一次、水晶发放与刷新帧、混合批次含 GOODS 类型/仅 GOODS/loots/负数量/不存在的 id/无附件邮件/空列表/含 id=0 整批拒绝或报错且余额与状态不变）；删除（未领取附件/未读无附件/不存在/非法 id 整批拒绝、已读无附件可删、已领取附件可删、混合删除、真删除内存+重读盘、删光清空、重复删报错）；原子性（失败批不改余额/状态/不落盘）；既有排行榜/时间常量与 `M.ROUTES` 导出。
- `logic-social.lua`：**PASS=28 FAIL=0**，exit=0。已同步到新邮件语义（两封种子、`mails` 降序、`newMail=0`、重复打开不增信、分页保底、`UnReadMailSC` 推送），保留排行榜（RICH 银币 50000、rankType 回显、req=nil 安全）与服务器时间断言；测试开头改用 `store_mod.reset(); newGame(); setCurrent(store)` 避免受上一测试落盘残留影响。
- `luajit -bl social.lua` 语法检查通过。

## 7. 限制与未确认风险

1. **未经真机/模拟器联调**：按分工未操作模拟器；结论来自解包客户端源码与 wire 级单测。客户端具体渲染/点击领取后的 UI 行为仍需真机确认（尤其 `ThingBrushPropsMsgSC` 的银币飘字依赖客户端 `User` 实体存在；离线服务端 `thing.ensureUser` 补齐 uid/props）。
2. **奖励类型仅确认可发银币/水晶**：`REWARD_TYPE.SILVER=2` 来自 `global.dec`；带物品/装备/其它类型的邮件在本实现中整批拒绝领取，不标已领。若原版邮件有 loots 发放，后续需另按物品背包协议实现，当前明确不支持。
3. **分页细节为客户端逆向推断**：每页 10 条、`newMail` 作为 hasMore、`page=0/1` 方向来自 `MailWnd.dec`/`RunGameState.dec` 阅读结论；真实服务器是否另有总数或其它标志未确认，但不影响单机基本收发。
4. **新邮件主动推送**：离线单机没有后台投递；`NewMailSC(1007)` 不主动下发。可通过 `M.appendMail(store, def)` 从其它系统追加，但需调用方自己发列表/未读帧。
5. **错误码语义**：`eInvalidNum=2`、`eOperationWrong=12` 为 `ErrCodeDef_pb` 实枚举；「不存在的 id」「无附件领取」「未领取附件不可删」「类型不支持」共用 `eOperationWrong`，属离线约定。
6. **上限**：单次最多 1000 个 id，单种货币单封奖励与领取后余额上限 20 亿（int32 安全）；超限整批拒绝 `eOperationWrong`。
7. 读信/领奖/删除后依赖 `ctx.store_dirty()` 落盘；现有服务端路由上下文均提供该回调（与其它模块一致），若未来换用无此回调的调用方，内存状态会变更但不会落盘。
