--------------------------------------------------------------------------------
-- social.lua —— 社交模块（eSocialMsg = 4000）：排行榜 / 邮件 / 服务器时间
--
-- 【为什么要有这个模块】
--   真机 merc4.png：佣兵团窗口「排行榜」页发完 GetRankListCS 就一直转圈
--   —— 服务端没有 4000 的路由，客户端等不到 eGetRankListRet(1006)。
--
-- 【客户端链路（已核对）】
--   net/GameController.dec  GetRankListCS(rankType, userid)
--     → sendMessage(eSocialMsg, eReqGetRankList, GetRankListCS{version,userid,rankType})
--   net/RunGameState.dec:353  socialMsg[eGetRankListRet] = {ret = GetRankListSC(), fun = self.GetRankListSC}
--   net/RunGameState.dec:2154 GetRankListSC(ret) → 派发 EventID.GETRANKLISTSC(ret)
--   windows/main/MercenaryWnd.dec:585-599
--     local data = self.rankListData_[rankType]
--     if not data then GameApp.controller_:GetRankListCS(rankType, 0) ... return end
--     -- 收到回包后 data.rankType = ret.rankType；self.rankListData_[data.rankType] = data
--   ⇒ 回包必须带 **rankType**，且 items 里每条的 name/userid/value 是 required，
--     缺一个 protobuf 解码就整帧失败（客户端表现为继续转圈）。
--
-- 【离线版语义】
--   单机没有别的玩家 ⇒ 榜单里只有自己一条，rank=1、totalNum=1。
--   数值按榜类型取存档里的对应字段，取不到就是 0（客户端画 0 不会崩）。
--
-- 【命名对不上，必须 CLASS_OVERRIDE】
--   SocialMsg_pb: eReqGetRankList = 1005  <->  类名 GetRankListCS
--   去掉 e 得到 "ReqGetRankList"，模块里不存在 → parseRequest 返回 nil，
--   handler 拿到 req=nil（已按 nil 安全写，但 rankType 就会变 0）。
--   见 logic/init.lua 的 CLASS_OVERRIDE.SocialMsg_pb。
--
--   邮件同理：请求枚举叫 eMailList(1001)，类名却是 MailListCS（同名无 CS 后缀的类不存在）。
--------------------------------------------------------------------------------

local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"

local S = C.pb.Social
local P = C.prop

--------------------------------------------------------------------------------
-- 榜单类型常量
--
-- 客户端 app/base/global.dec:1264-1284 的 RankingType：
--   RANKING_TYPE_PRESTIGE = 0   RANKING_TYPE_LIFE = 1
--   RANKING_TYPE_POWER    = 3   RANKING_TYPE_RICH = 4
-- 真机进程里 RankingType 是全局表，优先读它；单测环境没有就回落字面值
-- （这里回落是唯一允许写数字的地方：它不是协议号，且被客户端同源值钉住）。
--------------------------------------------------------------------------------
local function rankEnum(name, fallback)
    local t = rawget(_G, "RankingType")
    if type(t) == "table" and t[name] ~= nil then return t[name] end
    return fallback
end

local RANK = {
    PRESTIGE           = rankEnum("RANKING_TYPE_PRESTIGE",           0),
    LIFE               = rankEnum("RANKING_TYPE_LIFE",               1),
    POWER              = rankEnum("RANKING_TYPE_POWER",              3),
    RICH               = rankEnum("RANKING_TYPE_RICH",               4),
    -- 周榜：佣兵团窗口「排行榜」默认停在 WEEK_RICH(12)，真机实测首发就是 12，
    -- 不映射就会一直显示 0（tab 名叫「财富获取」）。
    WEEK_FORTRESS      = rankEnum("RANKING_TYPE_WEEK_FORTRESS",       2),
    WEEK_RICH          = rankEnum("RANKING_TYPE_WEEK_RICH",          12),
    WEEK_PRESTIGE      = rankEnum("RANKING_TYPE_WEEK_PRESTIGE",      13),
    WEEK_RICH_CONSUME  = rankEnum("RANKING_TYPE_WEEK_RICH_CONSUME",  14),
    ARTIFACT           = rankEnum("RANKING_TYPE_ARTIFACT",           54),
}

--------------------------------------------------------------------------------
-- 存档取数
--------------------------------------------------------------------------------
local function userName(store)
    local u = store and store.user
    -- 榜单行显示的是**佣兵团名**（窗口底部自己的那一行也是），不是账号名。
    -- 真机踩过：存档里 leagueName 为 nil 时回落 user.name，榜上出现 "player"。
    local n = u and u.leagueName
    if type(n) == "string" and n ~= "" then return n end
    return C.OFFLINE.leagueName
end

local function userProps(store)
    return (store and store.user and store.user.props) or {}
end

local function leagueFlag(store)
    return userProps(store)[P.USER_PROP_LEAGUEFLAG] or 1
end

local function emblemFlag(store)
    return userProps(store)[P.USER_PROP_EMBLEMFLAG or P.USER_PROP_EMBLEM_FLAG] or 0
end

-- 榜单数值：没有对应存档字段就回 0（客户端画 0 安全）
local function rankValue(store, rankType)
    local u = (store and store.user) or {}
    local v = 0
    if rankType == RANK.PRESTIGE or rankType == RANK.WEEK_PRESTIGE then
        v = tonumber(u.prestige) or 0
    elseif rankType == RANK.RICH or rankType == RANK.WEEK_RICH
        or rankType == RANK.WEEK_RICH_CONSUME or rankType == RANK.WEEK_FORTRESS then
        -- 周榜「财富获取 / 消费 / 要塞」在单机里都只有银币这一个来源，
        -- 全填 0 会让整页看起来没生效（真机 merc5 里右列都是 0）。
        v = tonumber(u.silver) or 0
    elseif rankType == RANK.LIFE then
        v = tonumber(u.worldTime) or 0
    elseif rankType == RANK.POWER then
        v = tonumber(u.power) or 0
    end
    if v < 0 then v = 0 end
    return math.floor(v)
end

--------------------------------------------------------------------------------
-- eReqGetRankList(1005) → eGetRankListRet(1006)
--------------------------------------------------------------------------------
function M.buildRankListSC(store, req)
    local msg = pbwrap.new("SocialMsg_pb", "GetRankListSC")

    local rankType = (req and req.rankType) or 0
    local uid = (req and req.userid) or 0
    if uid == nil or uid == 0 then
        uid = (store and store.account and store.account.userId) or 0
    end
    local value = rankValue(store, rankType)

    msg.version  = (req and req.version) or 0
    msg.userid   = uid
    msg.rankType = rankType
    msg.rank     = 1          -- 只有自己，恒居第一
    msg.value    = value
    msg.totalNum = 1

    local it = msg.items:add()
    it.userid     = uid
    it.value      = value
    it.name       = userName(store)  -- required
    it.rank       = 1
    it.leagueFlag = leagueFlag(store)
    it.emblemFlag = emblemFlag(store)
    return msg
end

function M.getRankListReq(ctx, req)
    local store = ctx.store
    local msg = M.buildRankListSC(store, req)
    ctx.respond(C.cmd.SOCIAL, S.eGetRankListRet, msg)
    print(string.format("[SOCIALDBG] GetRankList type=%s value=%d", tostring(msg.rankType), msg.value))
    return nil
end

--------------------------------------------------------------------------------
-- 邮件（4000）：MailList 1001 / ReadMail 1002 / TakeMail 1003 / DeleteMail 1008
--              下发：MailListSC 1001 / NewMailSC 1007 / UnReadMailSC 1009
--
-- 持久化：store.mail = { seeded=true, nextId=N, items={ {id,status,sendTime,entity={...}}, ... } }
--   items 始终是稠密数组（1..n），JSON 往返后仍是数组；业务代码按 id 查找。
--
-- 客户端语义（已核对 MailWnd.dec / RunGameState.dec / GameController.dec）：
--   * 打开邮件窗发 MailListCS(id=2147483647, page=0)；
--     page=0 表示「下一页/旧邮件」，游标 id = 当前最小 id，取 id 更小的邮件；
--     page=1 表示「上一页/新邮件」，游标 id = 当前最大 id，取 id 更大的邮件。
--   * 回包 MailListSC.newMail 不是未读数，而是「该方向还有更多邮件」的分页标志
--     （MailWnd.dec:156-160：page==0 → hasPreMail_=newMail；否则 hasLastMail_=newMail）。
--   * Mail.status：0 未读 / 1 已读(READ) / 2 已领取(TAKE)（global.dec:1394-1402）。
--   * 有附件 = entity.loots 或 entity.rewards 非空（MailWnd.dec:174-182）。
--   * 只有 rewards 中 REWARD_TYPE.SILVER(2) / CRYSTAL(3) 会被真实发放；
--     带其它奖励类型（含 loots）的邮件领取时整体拒绝（eOperationWrong），不假发奖。
--   * 未读红点只认服务端主动推的 UnReadMailSC{status=0|1}（MapWnd.dec:517/1174）；
--     客户端不会自己请求未读数，本模块在已读/领取/删除/首次种信后主动推送。
--------------------------------------------------------------------------------
local Err = C.pb.Err
local OK  = Err.eErrOK
local E_INVALID = Err.eInvalidNum        -- 2：id 非法/为空
local E_OPWRONG = Err.eOperationWrong    -- 12：邮件不存在、无附件、附件未领取不可删、奖励类型不支持

local MAIL = {
    MAX_ID      = 2147483647,  -- int32 上限（客户端首帧游标）
    PAGE_SIZE   = 10,          -- 每页条数（原版值未确认，离线自定）
    MAX_PAGE_REQ = 1000,       -- 单次请求 id 上限，防止恶意批量撑爆帧
    MAX_NUM     = 2000000000,  -- 银币/水晶单个奖励上限（避免 int32 溢出）
    STATUS = { UNREAD = 0, READ = 1, TAKE = 2 },
    REWARD = { SILVER = 2, CRYSTAL = 3 },   -- global.dec:1061-1085 REWARD_TYPE
}

-- 把任意值规整成合法邮件 id（0 表示非法）。protobuf int32 负数、NaN、小数一律视为非法。
local function toId(v)
    local n = tonumber(v)
    if not n then return 0 end
    if n ~= n or n == math.huge or n == -math.huge then return 0 end
    n = math.floor(n)
    if n <= 0 or n > MAIL.MAX_ID then return 0 end
    return n
end

local function ensureMail(store)
    if type(store.mail) ~= "table" then
        store.mail = { seeded = false, nextId = 1, items = {} }
    end
    local mm = store.mail
    if type(mm.items) ~= "table" then mm.items = {} end
    if type(mm.nextId) ~= "number" or mm.nextId < 1 then mm.nextId = 1 end
    return mm
end

local function findMail(mm, id)
    for _, m in ipairs(mm.items) do
        if (tonumber(m.id) or 0) == id then return m end
    end
    return nil
end

local function countUnread(mm)
    local n = 0
    for _, m in ipairs(mm.items) do
        if (tonumber(m.status) or 0) == MAIL.STATUS.UNREAD then n = n + 1 end
    end
    return n
end

local function receiverInfo(store)
    local u = (store and store.user) or {}
    local uid = 0
    if type(store.account) == "table" then uid = toId(store.account.userId) end
    if uid == 0 then uid = toId(u.uid) end
    local name = u.leagueName
    if type(name) ~= "string" or name == "" then name = C.OFFLINE.leagueName end
    return uid, name
end

-- 往 store.mail 里追加一封邮件（只改内存，调用方负责落盘/发帧）。返回 mail 对象。
-- def = { sender, senderName, title, content, loots={}, rewards={ {rewardType,id,count} }, sendTime?, status? }
function M.appendMail(store, def)
    local mm = ensureMail(store)
    local id = math.max(math.floor(tonumber(mm.nextId) or 1), 1)
    for _, m in ipairs(mm.items) do
        local mid = tonumber(m.id) or 0
        if mid >= id then id = mid + 1 end
    end
    local uid, uname = receiverInfo(store)
    local rewards = {}
    for _, r in ipairs((def and def.rewards) or {}) do
        rewards[#rewards + 1] = {
            rewardType = math.floor(tonumber(r.rewardType or r.type) or 0),
            id = math.floor(tonumber(r.id) or 0),
            count = math.floor(tonumber(r.count or r.num) or 0),
        }
    end
    local loots = {}
    for _, v in ipairs((def and def.loots) or {}) do
        local n = math.floor(tonumber(v) or 0)
        if n ~= 0 then loots[#loots + 1] = n end
    end
    local mail = {
        id = id,
        status = (def and tonumber(def.status)) or MAIL.STATUS.UNREAD,
        sendTime = (def and def.sendTime) or os.date("%Y-%m-%d %H:%M:%S", os.time()),
        entity = {
            receiver = uid,
            receiverName = (def and def.receiverName) or uname,
            sender = math.floor(tonumber(def and def.sender) or 0),
            senderName = (def and def.senderName) or "系统",
            title = (def and def.title) or "",
            content = (def and def.content) or "",
            loots = loots,
            rewards = rewards,
        },
    }
    mm.items[#mm.items + 1] = mail
    mm.nextId = id + 1
    return mail
end

-- 首次打开邮件时种入系统邮件；只种一次（mm.seeded）。返回本次新种入的封数。
-- 老存档若已有 items 但没有 seeded 标记，视为已种过，不重复发奖。
function M.ensureSeed(store)
    if type(store) ~= "table" then return 0 end
    local mm = ensureMail(store)
    if mm.seeded == true then return 0 end
    if #mm.items > 0 then mm.seeded = true return 0 end
    local before = #mm.items
    M.appendMail(store, {
        sender = 0,
        senderName = "诸神皇冠运营团",
        title = "欢迎来到诸神皇冠",
        content = "领主大人，欢迎回到这片大陆！\n离线版已为您准备好专属邮箱：系统赠送的奖励会寄到这里，打开邮件后点击「领取」即可入账。\n愿您的佣兵团名扬四方。",
    })
    M.appendMail(store, {
        sender = 0,
        senderName = "诸神皇冠运营团",
        title = "离线启程礼",
        content = "为庆祝您的佣兵团踏上征途，特奉上银币 1000 枚，请查收。\n（附件请点击下方「领取」按钮入账，每封邮件只能领取一次。）",
        rewards = { { rewardType = MAIL.REWARD.SILVER, id = 0, count = 1000 } },
    })
    mm.seeded = true
    return #mm.items - before
end

local function fillMail(pm, m)
    local ent = m.entity or {}
    pm.id = tonumber(m.id) or 0
    pm.status = tonumber(m.status) or 0
    pm.sendTime = tostring(m.sendTime or "")
    -- 非 repeated 的嵌套消息只能取 getter 后逐字段赋值（见 pbwrap 注释）
    local e = pm.entity
    e.receiver = tonumber(ent.receiver) or 0
    e.receiverName = tostring(ent.receiverName or "")
    e.sender = tonumber(ent.sender) or 0
    e.senderName = tostring(ent.senderName or "")
    e.title = tostring(ent.title or "")
    e.content = tostring(ent.content or "")
    local loots = {}
    for _, v in ipairs(ent.loots or {}) do loots[#loots + 1] = math.floor(tonumber(v) or 0) end
    pbwrap.fillRepeated(e, "loots", loots)
    for _, r in ipairs(ent.rewards or {}) do
        local rr = e.rewards:add()
        rr.rewardType = math.floor(tonumber(r.rewardType or r.type) or 0)
        rr.id = math.floor(tonumber(r.id) or 0)
        rr.count = math.floor(tonumber(r.count or r.num) or 0)
    end
end

-- 分页查询（纯函数，便于单测）。返回 MailListSC, hasMore。
function M.buildMailListSC(store, req)
    local mm = ensureMail(type(store) == "table" and store or {})
    M.ensureSeed(store)
    local cur = toId(req and req.id)
    local rawPage = math.floor(tonumber(req and req.page) or 0)
    -- 方向只认 0（旧邮件）/1（新邮件）；其余值按 0 方向保底，但 page 原样回显
    -- （旧单测用 page=3 验证回显；真实客户端只发 0/1）。
    local page = (rawPage == 1) and 1 or 0

    local sel = {}
    if page == 1 then
        -- 上一页（更新）：id 比游标大的邮件，从游标往新方向取最近的 PAGE_SIZE 条
        if cur > 0 then
            for _, m in ipairs(mm.items) do
                if (tonumber(m.id) or 0) > cur then sel[#sel + 1] = m end
            end
            table.sort(sel, function(a, b) return (a.id or 0) < (b.id or 0) end)
        end
    else
        -- 下一页（更旧）：id 比游标小的邮件，从游标往旧方向取最近的 PAGE_SIZE 条
        -- 首次请求 id=INT32_MAX → 全部真实 id 都小于游标 = 最新一页；id=0 同样按首页处理。
        if cur == 0 then cur = MAIL.MAX_ID end
        for _, m in ipairs(mm.items) do
            if (tonumber(m.id) or 0) < cur then sel[#sel + 1] = m end
        end
        table.sort(sel, function(a, b) return (a.id or 0) > (b.id or 0) end)
    end
    local hasMore = #sel > MAIL.PAGE_SIZE

    local msg = pbwrap.new("SocialMsg_pb", "MailListSC")
    for i = 1, math.min(MAIL.PAGE_SIZE, #sel) do
        local pm = msg.mails:add()
        fillMail(pm, sel[i])
    end
    msg.newMail = hasMore and 1 or 0
    msg.page = rawPage
    return msg, hasMore
end

function M.mailListReq(ctx, req)
    local store = (ctx and type(ctx.store) == "table") and ctx.store or {}
    local created = M.ensureSeed(store)
    local msg, hasMore = M.buildMailListSC(store, req)
    ctx.respond(C.cmd.SOCIAL, S.eMailList, msg)
    if hasMore then
        print(string.format("[MAILDBG] MailList page=%s mails=%d more=1 unread=%d",
            tostring(msg.page), #msg.mails, countUnread(ensureMail(store))))
    end
    if created > 0 and store.mail then
        -- 种入后把「有未读」同步给地图红点（UnReadMailSC 只改红点，不触发 MailWnd 重新拉列表）
        M.pushUnread(ctx, store)
    end
    return nil
end

-- 未读状态帧（纯构造）。status：1=存在未读 0=没有未读（RunGameState.dec:2235-2241）。
function M.buildUnreadSC(store)
    local msg = pbwrap.new("SocialMsg_pb", "UnReadMailSC")
    -- 纯只读：不调用 ensureMail（否则会给尚无 store.mail 的存档凭空建空表）。
    local mm = (type(store) == "table") and store.mail or nil
    msg.status = (type(mm) == "table" and countUnread(mm) > 0) and 1 or 0
    return msg
end

-- 主动下发 UnReadMailSC 更新红点；返回当前 status。
function M.pushUnread(ctx, store)
    if not (ctx and ctx.respond and type(store) == "table") then return nil end
    local msg = M.buildUnreadSC(store)
    ctx.respond(C.cmd.SOCIAL, S.eUnReadMail, msg)
    return msg.status
end

-- 供 Lead 在登录后补发（RunGameState 才注册 eUnReadMail）：只读统计，不种信、不改存档。
function M.loginFrames(store)
    if type(store) ~= "table" then return {} end
    return { { cmdID = C.cmd.SOCIAL, subID = S.eUnReadMail, msg = M.buildUnreadSC(store) } }
end

local function respondRead(ctx, code, id)
    local sc = pbwrap.new("SocialMsg_pb", "ReadMailSC")
    sc.errCode = code
    sc.id = id
    ctx.respond(C.cmd.SOCIAL, S.eReadMail, sc)
end

-- 4000/1002 ReadMailCS{id} → ReadMailSC{errCode,id}
--   合法 id：标已读(READ)并落盘；已领取(TAKE)保持不变（重复读幂等）。
--   非法/不存在 id：回 eInvalidNum(2) 或 eOperationWrong(12)，不动任何状态。
function M.readMailReq(ctx, req)
    local store = (ctx and type(ctx.store) == "table") and ctx.store or nil
    local id = toId(req and req.id)
    -- 非法数值 id（缺失/0/负数/越界）→ eInvalidNum(2)；格式合法但不存在的 id → eOperationWrong(12)。
    if not store or id <= 0 then respondRead(ctx, E_INVALID, id) return nil end
    local mm = ensureMail(store)
    M.ensureSeed(store)
    local mail = findMail(mm, id)
    if not mail then respondRead(ctx, E_OPWRONG, id) return nil end
    local changed = false
    if (tonumber(mail.status) or 0) == MAIL.STATUS.UNREAD then
        mail.status = MAIL.STATUS.READ
        changed = true
    end
    respondRead(ctx, OK, id)
    if changed then
        M.pushUnread(ctx, store)
        if ctx.store_dirty then ctx.store_dirty() end
    end
    return nil
end

local function respondTake(ctx, code, ids)
    local sc = pbwrap.new("SocialMsg_pb", "TakeMailSC")
    sc.errCode = code
    pbwrap.fillRepeated(sc, "id", ids or {})
    ctx.respond(C.cmd.SOCIAL, S.eTakeMail, sc)
end

-- 校验单封邮件的附件是否全部可发放。返回 silver, crystal；不可发放返回 nil, 原因。
-- 只支持 rewards 中的 SILVER(2)/CRYSTAL(3)；loots 或其它类型一律拒绝，不假发。
local function calcRewards(m)
    local ent = m.entity or {}
    if #(ent.loots or {}) > 0 then return nil, "loots_not_supported" end
    local rewards = ent.rewards or {}
    if #rewards == 0 then return nil, "no_reward" end
    local silver, crystal = 0, 0
    for _, r in ipairs(rewards) do
        local ty = math.floor(tonumber(r.rewardType or r.type) or -1)
        local cnt = tonumber(r.count or r.num) or -1
        if cnt <= 0 or cnt ~= math.floor(cnt) or cnt > MAIL.MAX_NUM then
            return nil, "bad_count"
        end
        if ty == MAIL.REWARD.SILVER then
            silver = silver + cnt
        elseif ty == MAIL.REWARD.CRYSTAL then
            crystal = crystal + cnt
        else
            return nil, "unsupported_type_" .. tostring(ty)
        end
    end
    return silver, crystal
end

-- 4000/1003 TakeMailCS{reserve,id[]} → TakeMailSC{errCode,id[]}
--   语义：整批事务——先校验全部 id 与附件，任何一封不合法/类型不支持 → 整批失败、零发放、状态不变。
--   幂等：已领取(TAKE)的邮件跳过发奖；若整批都已领取 → 回 OK + 原 id 列表，不再加钱/发帧。
--   成功后：加 store.user.silver/crystal → ThingBrushPropsMsgSC{uid=user.uid} → TakeMailSC → UnReadMailSC。
function M.takeMailReq(ctx, req)
    local store = (ctx and type(ctx.store) == "table") and ctx.store or nil
    local rawIds = (req and req.id) or {}
    local requested = {}
    for _, v in ipairs(rawIds) do requested[#requested + 1] = toId(v) end
    if not store or #requested == 0 or #requested > MAIL.MAX_PAGE_REQ then
        respondTake(ctx, E_INVALID, requested)
        return nil
    end
    local mm = ensureMail(store)
    M.ensureSeed(store)

    local seen, echoIds, plan = {}, {}, {}
    local totalSilver, totalCrystal = 0, 0
    for _, id in ipairs(requested) do
        if id <= 0 then
            respondTake(ctx, E_INVALID, requested)
            return nil
        end
        if not seen[id] then
            seen[id] = true
            echoIds[#echoIds + 1] = id
            local m = findMail(mm, id)
            if not m then
                respondTake(ctx, E_OPWRONG, requested)
                return nil
            end
            if (tonumber(m.status) or 0) ~= MAIL.STATUS.TAKE then
                local silver, crystal = calcRewards(m)
                if not silver then
                    print(string.format("[MAILDBG] TakeMail reject id=%d reason=%s", id, tostring(crystal)))
                    respondTake(ctx, E_OPWRONG, requested)
                    return nil
                end
                totalSilver = totalSilver + silver
                totalCrystal = totalCrystal + crystal
                plan[#plan + 1] = m
            end
        end
    end

    -- 整批都已领取：幂等成功，不加钱不发帧（客户端 onMailTakeRet 仍按回显 id 标 TAKE）。
    if #plan == 0 then
        respondTake(ctx, OK, echoIds)
        return nil
    end

    -- 入账前做上限校验（失败则整批不落地）。ensureUser 会补齐 uid/props。
    local okT, thing = pcall(require, "logic.thing")
    local user
    if okT and type(thing) == "table" and type(thing.ensureUser) == "function" then
        local okU, u = pcall(thing.ensureUser, store)
        if okU then user = u end
    end
    if not user then
        if type(store.user) ~= "table" then respondTake(ctx, E_OPWRONG, requested) return nil end
        user = store.user
        user.props = user.props or {}
    end
    local curSilver, curCrystal = tonumber(user.silver) or 0, tonumber(user.crystal) or 0
    if curSilver + totalSilver > MAIL.MAX_NUM or curCrystal + totalCrystal > MAIL.MAX_NUM then
        respondTake(ctx, E_OPWRONG, requested)
        return nil
    end

    -- —— 校验全部通过：以下为提交阶段（Lua 单线程 + 无 yield，天然原子） ——
    for _, m in ipairs(plan) do m.status = MAIL.STATUS.TAKE end
    local propIds, vals = {}, {}
    if totalSilver > 0 then
        user.silver = curSilver + totalSilver
        user.props[P.USER_PROP_SILVER] = user.silver
        propIds[#propIds + 1] = P.USER_PROP_SILVER
        vals[#vals + 1] = user.silver
    end
    if totalCrystal > 0 then
        user.crystal = curCrystal + totalCrystal
        user.props[P.USER_PROP_CRYSTAL] = user.crystal
        propIds[#propIds + 1] = P.USER_PROP_CRYSTAL
        vals[#vals + 1] = user.crystal
    end

    respondTake(ctx, OK, echoIds)

    -- 资源刷新帧：uid 必须是 user.uid（ThingBrushProps 用 uid 找 User 实体，填错静默失败）；
    -- 客户端 ThingBrushPropsMsgSC → ThingBrushProps → setProp(USER_PROP_SILVER) 触发银币飘字与顶栏刷新。
    if #propIds > 0 then
        local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
        brush.uid = tonumber(user.uid) or 0
        pbwrap.fillRepeated(brush, "propID", propIds)
        pbwrap.fillRepeated(brush, "intValue", vals)
        ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropsSC, brush)
    end
    M.pushUnread(ctx, store)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[MAILDBG] TakeMail ok ids=%d silver+%d crystal+%d silverNow=%d",
        #echoIds, totalSilver, totalCrystal, tonumber(user.silver) or 0))
    return nil
end

local function respondDelete(ctx, code, ids)
    local sc = pbwrap.new("SocialMsg_pb", "DeleteMailSC")
    sc.errCode = code
    pbwrap.fillRepeated(sc, "id", ids or {})
    ctx.respond(C.cmd.SOCIAL, S.eDeleteMail, sc)
end

-- 4000/1008 DeleteMailCS{reserve,id[]} → DeleteMailSC{errCode,id[]}
--   客户端「删除已读」只发：带附件且已领取(TAKE) 或 无附件且已读(READ) 的邮件（MailWnd.dec:549-558）。
--   服务端按同一规则校验；未领取的附件邮件 / 未读邮件 / 不存在的 id → 整批拒绝 eOperationWrong，不删任何一封。
--   成功后：从 store.mail.items 真删除（保持稠密数组）→ DeleteMailSC → UnReadMailSC → 落盘。
function M.deleteMailReq(ctx, req)
    local store = (ctx and type(ctx.store) == "table") and ctx.store or nil
    local rawIds = (req and req.id) or {}
    local requested = {}
    for _, v in ipairs(rawIds) do requested[#requested + 1] = toId(v) end
    if not store or #requested == 0 or #requested > MAIL.MAX_PAGE_REQ then
        respondDelete(ctx, E_INVALID, requested)
        return nil
    end
    local mm = ensureMail(store)
    M.ensureSeed(store)

    local seen, uniq, del = {}, {}, {}
    for _, id in ipairs(requested) do
        if id <= 0 then respondDelete(ctx, E_INVALID, requested) return nil end
        if not seen[id] then
            seen[id] = true
            uniq[#uniq + 1] = id
            local m = findMail(mm, id)
            if not m then respondDelete(ctx, E_OPWRONG, requested) return nil end
            local ent = m.entity or {}
            local hasAttach = (#(ent.rewards or {}) > 0) or (#(ent.loots or {}) > 0)
            local status = tonumber(m.status) or 0
            if hasAttach then
                if status ~= MAIL.STATUS.TAKE then
                    respondDelete(ctx, E_OPWRONG, requested)
                    return nil
                end
            else
                if status ~= MAIL.STATUS.READ and status ~= MAIL.STATUS.TAKE then
                    respondDelete(ctx, E_OPWRONG, requested)
                    return nil
                end
            end
            del[id] = true
        end
    end

    local rest = {}
    for _, m in ipairs(mm.items) do
        if not del[tonumber(m.id) or 0] then rest[#rest + 1] = m end
    end
    mm.items = rest

    respondDelete(ctx, OK, uniq)
    M.pushUnread(ctx, store)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[MAILDBG] DeleteMail ok ids=%d left=%d", #uniq, #mm.items))
    return nil
end

M.MAIL = MAIL

--------------------------------------------------------------------------------
-- 新路由列表：与 init.lua 既有的 eMailList(1001) 同键的条目会被其去重逻辑跳过，
-- 其余三条（Read/Take/Delete）由 Lead 在 init.lua 的 modules 表加入 "logic.social"
-- 后自动合并；此表不依赖 init.lua 立即生效，单测也可直接遍历。
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.SOCIAL, S.eMailList,   M.mailListReq,   "邮件列表 -> MailListSC（游标分页，首次打开种入系统邮件）" },
    { C.cmd.SOCIAL, S.eReadMail,   M.readMailReq,   "读信 -> ReadMailSC(errCode,id) + UnReadMailSC" },
    { C.cmd.SOCIAL, S.eTakeMail,   M.takeMailReq,   "领附件 -> TakeMailSC + ThingBrushPropsMsgSC(银币/水晶) + UnReadMailSC" },
    { C.cmd.SOCIAL, S.eDeleteMail, M.deleteMailReq, "删信 -> DeleteMailSC + UnReadMailSC（已领取/无附件已读才可删）" },
}

--------------------------------------------------------------------------------
-- eGetServerTimeCS(3001) → eGetServerTimeSC(3002)
--
-- 消费方：windows/activity/ActivityWnd.dec:109/118、windows/mapTask/MapTaskWnd.dec:130
-- 都是 showUI 时发一次（客户端侧 UI_WAITING 也会等这一帧）。
-- serverTime 是 required string，格式按客户端 os.date 习惯给本地时间。
--------------------------------------------------------------------------------
function M.buildServerTimeSC()
    local msg = pbwrap.new("SocialMsg_pb", "GetServerTimeSC")
    local t = os.time()
    msg.serverTime = os.date("%Y-%m-%d %H:%M:%S", t)
    return msg
end

function M.getServerTimeReq(ctx, req)
    ctx.respond(C.cmd.SOCIAL, S.eGetServerTimeSC, M.buildServerTimeSC())
    return nil
end

M.RANK = RANK

return M
