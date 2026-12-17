-- ============================================================================
--  offline/Offline.lua  ——  离线化挂接入口（Lead 维护）
-- ============================================================================
--  作用：把客户端的联网 socket 换成进程内离线服务端，实现完全离线运行。
--
--  挂接方式：在 loader/Loader.dec 的 `Loader:onEnterGame()` 开头插入一行
--      pcall(function() require("offline.Offline"):install() end)
--  该行在 `require("app.GameApp"):init(...)` 之前执行 —— 见 Loader.dec:434-449。
--
--  之所以只替换 Controller.connect 一个方法：客户端所有网络入口都汇聚到这里
--  （controller.dec:31 `Controller:connect`），替换它即可零侵入地拦截全部联网行为，
--  不必改动 GameController / RunGameState / app.cfg 等任何业务文件，
--  也完全不触碰原生 SOCKET_SERVICE。
--
--  ⚠️ 时序陷阱（真机实测踩到过，务必理解）
--  --------------------------------------------------------------------------
--  注入点 **早于** Controller 类被定义。Controller 类在
--  `require("app.net.controller")` 时创建，而这一句在 GameApp:init 的链路里
--  （GameApp.dec:153），即注入点之后。
--  所以 install() 第一次拿不到 Controller，必须"稍后重试"。
--
--  但"稍后重试"有两种实现，差别是致命的：
--    · 有 Cocos 调度器时 → 排到下一帧重试，正确。
--    · 无调度器时若退化成"立即执行" → 重试会在**同一个调用栈里同步跑完**，
--      600 次重试在一帧内烧光，而 GameApp:init 根本没机会推进到 require controller。
--      真机日志实证：`重试 600 次仍未拿到 Controller，放弃挂接`。
--
--  因此本文件采取双保险，且**不再依赖调度器**：
--    ① 若 install 时 Controller 已就绪 → 立即安装。
--    ② 否则包装 `GameApp.loadGame`（controller_ 创建之后调用）与
--       `GameApp.setNetStateHandle`（每次网络状态切换都会调用，且必定在
--       controller_ 存在之后）。这两处任一触发即完成安装。
--  这样即使调度器不可用，挂接也一定会发生；调度器只用于响应投递。
--
--  注意：本文件所在目录会被复制到 APK 的 `assets/src/offline/`，
--  因此 require 名字是 "offline.Offline"。
-- ============================================================================

local Offline = {}

Offline.installed_ = false
Offline.schedulerAvailable_ = nil

-- 诊断开关：打开后把服务端收发帧打印出来，便于定位消息缺失
Offline.debug_ = false

-- ---------------------------------------------------------------------------
-- 离线账号预设
--
-- 客户端登录页（app/windows/LoginWnd.dec:97-98）会读
--     UserDefault:getStringForKey('username') / ('passwd')
-- 自动填充并触发一次自动登录。纯联网版里这两个值来自玩家上号的记忆；
-- 单机版没有玩家也不该让玩家填，故在最早时机写入固定账号，
-- 让「同意协议 → 自动登录 → 建角色 → 主界面」一步到位。
--
-- 为什么写在这里而不是改 LoginWnd：离线的所有改动都必须收敛在 offline 模块内，
-- 业务流程文件保持原样，日后换版本重打补丁时才不会互相打架。
-- ---------------------------------------------------------------------------
Offline.account_ = "offline"
Offline.passwd_ = "offline"

function Offline:seedAccount()
    local ok, err = pcall(function()
        local ud = cc.UserDefault:getInstance()
        if ud == nil then
            return false, "UserDefault 不可用"
        end
        local name = ud:getStringForKey('username', "")
        if name == nil or name == "" then
            ud:setStringForKey('username', self.account_)
            print("OFFLINE| 已写入默认离线账号: " .. self.account_)
        else
            print("OFFLINE| 沿用已有账号: " .. tostring(name))
        end
        local pass = ud:getStringForKey('passwd', "")
        if pass == nil or pass == "" then
            ud:setStringForKey('passwd', self.passwd_)
        end
        -- LoginWnd.dec:96 只有 savepasswd 为真时才会把账号密码回填到输入框
        if not ud:getBoolForKey('savepasswd') then
            ud:setBoolForKey('savepasswd', true)
            print("OFFLINE| 已开启 savepasswd（登录页回填）")
        end
        -- 隐私协议：不置这个 key，LoginWnd 启动就会弹 UserProtocolWnd 全屏模态框
        -- （LoginWnd.dec:368-398 checkPrivacy / UserDefault KEY_PRIVACY = "IS_AGREEN_USER_PROTOCOL"）。
        -- 该模态框出现后 Client 的触摸层会被大量 setVisible 反复摘挂，
        -- 真机实测会踩到 packages/moon/Window.luac:636 touchLayer_ 为 nil 的引擎级异常，
        -- 此后输入彻底无响应（截图逐帧相同、back 键无效）。离线版直接在启动前写 true。
        if not ud:getBoolForKey('IS_AGREEN_USER_PROTOCOL') then
            ud:setBoolForKey('IS_AGREEN_USER_PROTOCOL', true)
            print("OFFLINE| 已置 privacy=true（跳过用户协议/隐私政策模态框）")
        end
        if ud.flush then
            ud:flush()
        end
        return true
    end)
    if not ok then
        print("OFFLINE| 写入默认账号失败: " .. tostring(err))
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- 日志辅助
-- ---------------------------------------------------------------------------
-- 这些日志会经 cocos2d::log 落到 logcat（tag 通常是 "cocos2d-x debug info"），
-- 用 `adb logcat | grep OFFLINE` 即可观察离线化的启动链路。
-- 注意：**不要**同时调 FileSystem:logErr —— 那会把每条日志再包一层写成
--   "ERROR platform: ... \r\n {OFFLINE| ...}END"
-- 落到错误日志文件里，既刷屏又会让人误以为是真错误（早期版本就是自己坑自己）。
local function log(msg)
    print("OFFLINE| " .. tostring(msg))
end

Offline.log = log

-- ---------------------------------------------------------------------------
-- 模块定位
-- ---------------------------------------------------------------------------
-- 客户端原生层设置的 package.path 具体形态无法从 Lua 侧静态确认（在 C++ 里），
-- 因此这里不猜测，而是直接给出候选路径逐个尝试，并把探测结果打出来。
local CANDIDATE_PATHS = {
    "offline.Server",      -- 常规：package.path 含 src/?.lua 或 src/?/?.lua
    "src.offline.Server",  -- 若 package.path 含 ?/?.lua 且根为 assets/
}

local function tryRequireAny(names)
    local errors = {}
    for _, name in ipairs(names) do
        local ok, mod = pcall(require, name)
        if ok and mod ~= nil then
            return mod, name
        end
        errors[#errors + 1] = name .. " -> " .. tostring(mod)
    end
    return nil, table.concat(errors, " | ")
end

local function loadServer()
    local mod, err = tryRequireAny(CANDIDATE_PATHS)
    if mod then
        return mod
    end
    error("无法加载离线服务端模块，尝试过: " .. tostring(err))
end

Offline.loadServer = loadServer

-- ---------------------------------------------------------------------------
-- 定时器适配
--
-- ⚠️ 致命坑（proto-dev 查实，客户端自身写法为证）：
--   `Scheduler:scheduleScriptFunc(fn, interval, paused)` 是**重复**调度，不是一次性！
--   interval=0 即**每帧重复执行**。要"延迟一帧执行一次"必须在回调里
--   `unscheduleScriptEntry(handle)` 自我注销 —— 客户端全代码库 40+ 处一致这么做，
--   例如 app/base/coroutine.dec:19-31（`timer = scheduleScriptFunc(action,0,false)`
--   且在 action 开头 `if timer ~= nil then unscheduleScriptEntry(timer) end`）。
--   若忘记注销：每个响应/每次重试都留下一个**永久每帧回调**，
--   定时器数量逐帧累积 → 指数级爆炸卡死，且每帧假报 SOCK_DATAARRIVE
--   → getArriveData() 返回 nil → BaseState:onDataArrive(nil) 报错刷屏。
--
-- 返回 (ran, scheduled)：
--   scheduled = true  → fn 已排到下一帧（真异步，且只执行一次）
--   scheduled = false → 没有调度器，已同步执行 fn（调用方必须知道这点！）
-- ---------------------------------------------------------------------------
local function scheduleNextFrame(fn)
    local ok, director = pcall(function()
        return cc.Director:getInstance()
    end)
    if ok and director and director.getScheduler then
        local sched = director.getScheduler(director)
        if sched and sched.scheduleScriptFunc then
            local handle = nil
            local once = function()
                -- ★ 一次性语义的关键：先注销自己，再执行
                if handle ~= nil then
                    pcall(function() sched:unscheduleScriptEntry(handle) end)
                    handle = nil
                end
                fn()
            end
            local okSched = pcall(function()
                handle = sched:scheduleScriptFunc(once, 0, false)
            end)
            if not okSched or handle == nil then
                -- 某些版本签名不同，再试一次两参形式
                local okSched2 = pcall(function()
                    handle = sched:scheduleScriptFunc(once, 0)
                end)
                if not okSched2 or handle == nil then
                    handle = nil
                end
            end
            if handle ~= nil then
                Offline.schedulerAvailable_ = true
                return true, true
            end
        end
    end
    -- 没有调度器：同步执行，并**明确告知调用方**
    Offline.schedulerAvailable_ = false
    fn()
    return true, false
end

Offline.scheduleNextFrame = scheduleNextFrame

-- ---------------------------------------------------------------------------
-- 替换 Controller.connect
-- ---------------------------------------------------------------------------
local function installConnect()
    -- Controller 是全局类，定义在 app/net/controller.dec
    if not Controller then
        return false, "Controller 未加载（app.net.controller 尚未 require）"
    end

    if Controller.offlinePatched_ then
        return true
    end

    -- 保存原实现，便于排查问题或回退
    Controller.originalConnect_ = Controller.connect

    --- 离线版 connect：不建立任何真实网络连接，改为创建进程内虚拟 socket。
    --- 签名与原版完全一致：connect(url, port, encodeSend, decodeRecv)
    function Controller:connect(url, port, encodeSend, decodeRecv)
        -- 第一条连接一定是登录服，第二条是游戏服
        if not self.offlineRole_ then
            self.offlineRole_ = "login"
        else
            self.offlineRole_ = "game"
        end
        local role = self.offlineRole_

        if self.sock ~= nil then
            pcall(function() self.sock:close() end)
            self.sock = nil
        end

        local ok, sockOrErr = pcall(function()
            local Server = loadServer()
            return Server.newSocket(role, self)
        end)

        if not ok or sockOrErr == nil then
            log("newSocket 失败: " .. tostring(sockOrErr))
            return nil
        end

        self.sock = sockOrErr
        self.server_ = sockOrErr

        -- 与原版一致：注册事件监听后发起连接
        self.sock:addListener(function(eventType, sock)
            self:onSocketEvent(eventType, sock)
        end)
        self.sock:connect(url, port)

        return self.sock
    end

    Controller.offlinePatched_ = true
    return true
end

-- ---------------------------------------------------------------------------
-- 惰性钩子：Controller 还没就绪时，包装 GameApp 的两个入口，等它一就绪立刻装
-- ---------------------------------------------------------------------------
local function installHooks()
    if not GameApp then
        return false, "GameApp 尚未加载"
    end

    local function tryNow(where)
        if Offline.installed_ then return end
        if Controller then
            local ok = Offline:install()
            if ok then
                log("已通过 " .. where .. " 完成挂接")
                Offline:startAutoLogin(30)
            end
        end
    end

    -- 钩子 1：loadGame —— controller_ 创建之后立即调用（GameApp.dec:840-864）
    if not GameApp.offlineLoadGameHooked_ and GameApp.loadGame then
        local origLoadGame = GameApp.loadGame
        GameApp.loadGame = function(self, ...)
            tryNow("GameApp.loadGame")
            return origLoadGame(self, ...)
        end
        GameApp.offlineLoadGameHooked_ = true
    end

    -- 钩子 2：setNetStateHandle —— 每次网络状态切换都会走，且必定在 controller_ 存在之后
    -- （GameApp.dec:978-984）。这是最可靠的兜底：客户端要用网络就一定经过它。
    if not GameApp.offlineNetStateHooked_ and GameApp.setNetStateHandle then
        local origSetNetState = GameApp.setNetStateHandle
        GameApp.setNetStateHandle = function(self, state, handle)
            tryNow("GameApp.setNetStateHandle")
            return origSetNetState(self, state, handle)
        end
        GameApp.offlineNetStateHooked_ = true
    end

    return true
end

Offline.installHooks = installHooks

-- ---------------------------------------------------------------------------
-- 临时诊断（定位 Actor 实例缺 setName/getPhotoRetain）
-- ---------------------------------------------------------------------------
Offline.diagDone_ = false

function Offline:diagnoseClassChain()
    if self.diagDone_ then return end
    self.diagDone_ = true
    local function info(tag, tbl)
        if type(tbl) ~= "table" then
            print("OFFLINE| diag " .. tag .. " = " .. tostring(tbl))
            return
        end
        print(string.format(
            "OFFLINE| diag %s cname=%s setName=%s addCom=%s photo=%s super=%s supers=%s create=%s",
            tag, tostring(tbl.__cname), tostring(tbl.setName), tostring(tbl.addCom),
            tostring(tbl.getPhotoRetain), tostring(tbl.super),
            tbl.__supers and ("#" .. tostring(#tbl.__supers)) or "nil",
            tostring(tbl.create)))
    end
    print("OFFLINE| diag _G.Thing=" .. tostring(rawget(_G, "Thing")) ..
          " _G.Actor=" .. tostring(rawget(_G, "Actor")))
    local okT, T = pcall(require, "app.thing.thing")
    print("OFFLINE| diag require thing ok=" .. tostring(okT) .. " val=" .. tostring(T))
    if okT then info("Thing", T) end
    local okC, C = pcall(require, "app.thing.creature")
    print("OFFLINE| diag require creature ok=" .. tostring(okC) .. " val=" .. tostring(C))
    if okC then info("Creature", C) end
    local okA, A = pcall(require, "app.thing.actor")
    print("OFFLINE| diag require actor ok=" .. tostring(okA) .. " val=" .. tostring(A))
    if okA then info("Actor", A) end
    -- ⚠️ 曾经在这里 pcall(Actor.create) 探针，真机直接 SIGSEGV：
    --    Actor 实例会去建带资源/纹理的节点，此时渲染树尚未就绪，
    --    GLThread 里 null 解引用（logcat: signal 11 SEGV_MAPERR fault addr 0x0）。
    --    想查看类结构只能用 fields 打印，绝不能在 install 期真实实例化 Thing。
    local TT = rawget(_G, "ThingFactory")
    print("OFFLINE| diag ThingFactory=" .. tostring(TT) ..
          " createActor=" .. tostring(TT and TT.createActor))
end

-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- 自动登录（单机版的"进入游戏"）
--
-- 为什么不点 UI：登录按钮 → checkPrivacy/checkForceVersion → 空输入提示 →
--   PROMPT_MESSAGE → NoticeWnd + WaitAnimateWnd 的显隐时序在离线下被打乱，
--   真机实测会踩到
--     packages/moon/Window.luac:636: attempt to index field 'touchLayer_' (a nil value)
--   之后整块 UI 触摸层不再回收，游戏就"卡在登录页"。
-- 既然离线版没有"选服/排队/版本校验"这些联网概念，正确做法是**跳过登录 UI**，
-- 直接按 LoginWnd:onLogin 的三行等价流程发起登录：
--     Account.name/passwd 赋值 → GameApp:setNetStateHandle(LoginState, LoginReq)
-- 这样既避开崩溃路径，也让单机版开局零输入。
-- ---------------------------------------------------------------------------
Offline.autoLoginCountdown_ = 0
Offline.autoLoginTries_ = 0
Offline.autoLoginStarted_ = false

function Offline:tryAutoLogin()
    if self.loggedIn_ then
        return true
    end
    if GameApp == nil or GameApp.controller_ == nil then
        return false, "GameApp/Controller 未就绪"
    end
    if type(Account) ~= "table" then
        return false, "Account 未就绪"
    end
    if type(CONNECTS) ~= "table" or CONNECTS.LoginState == nil then
        return false, "CONNECTS.LoginState 未就绪"
    end
    if self.debug_ then
        self:diagnoseClassChain()
    end
    local ok, err = pcall(function()
        Account.name = self.account_        Account.passwd = self.passwd_
        Account.platform = nil
        Account.loginPlatform = nil
        GameApp:setNetStateHandle(CONNECTS.LoginState, function()
            GameApp.controller_:LoginReq()
        end)
    end)
    if not ok then
        return false, tostring(err)
    end
    self.loggedIn_ = true
    return true
end

function Offline:startAutoLogin(delayFrames)
    if self.autoLoginStarted_ then
        return true
    end
    self.autoLoginStarted_ = true
    self.autoLoginCountdown_ = delayFrames or 30

    local function tick()
        self.autoLoginCountdown_ = (self.autoLoginCountdown_ or 0) - 1
        if self.autoLoginCountdown_ > 0 then
            local _, sched = scheduleNextFrame(tick)
            if not sched then
                return
            end
            return
        end
        local ok, err = self:tryAutoLogin()
        if ok then
            log("已自动发起登录（账号 " .. tostring(self.account_) .. "，跳过登录 UI）")
            return
        end
        self.autoLoginTries_ = self.autoLoginTries_ + 1
        if self.autoLoginTries_ <= 12 then
            log("自动登录暂不可用（" .. tostring(err) .. "），10 帧后重试")
            self.autoLoginCountdown_ = 10
            scheduleNextFrame(tick)
        else
            log("自动登录放弃: " .. tostring(err))
        end
    end

    local _, sched = scheduleNextFrame(tick)
    if not sched then
        log("调度器不可用，自动登录改为同步尝试")
        return self:tryAutoLogin()
    end
    return true
end

-- 登录页离线补丁
-- ---------------------------------------------------------------------------
-- 离线成品里三条 LoginWnd 逻辑必须关掉，否则会留下关不掉的全屏模态层
-- （真机实测：弹层出现后点击全失效，back 键也无效）：
--   ① onNotice            —— EventID.NOTICE_MESSAGE，去拉线上公告（离线必失败）
--   ② checkForceVersion   —— 读 veriosn.txt 比对强更（离线无意义）
--   ③ hasByfen            —— 检测安装包内 byfen 目录（提示"安装包存在异常"）
-- 建角色界面同理由服务端 autoCreateRole 直接跳过（见 服务端/logic/const.lua）。
function Offline:patchLoginUi()
    if self.loginUiPatched_ then
        return true
    end
    local ok, W = pcall(require, "app.windows.LoginWnd")
    if not ok or type(W) ~= "table" then
        return false
    end
    self.loginUiPatched_ = true
    local function noop() end
    if type(W.onNotice) == "function" then
        W.onNotice = noop
    end
    if type(W.checkForceVersion) == "function" then
        W.checkForceVersion = function() return false end
    end
    if type(W.hasByfen) == "function" then
        W.hasByfen = function() return false end
    end
    log("LoginWnd 离线补丁已应用（去公告/强更/包体检测）")
    return true
end

-- 安装
-- ---------------------------------------------------------------------------
local function installOnce()
    local ok, err = installConnect()
    if not ok then
        return false, err
    end
    -- 预加载服务端（就绪则执行 init）
    local okSrv, srvErr = pcall(function()
        local Server = loadServer()
        if Server.init then Server.init() end
    end)
    if not okSrv then
        log("服务端初始化失败（继续，等真正用到时再暴露）: " .. tostring(srvErr))
    end
    Offline.installed_ = true
    Offline:patchLoginUi()
    Offline:patchMapPointsView()
    pcall(function() Offline:installCmdChannel() end)
    pcall(function() Offline:patchMapClick() end)
    return true
end

-- ---------------------------------------------------------------------------
-- 运行时状态诊断（真机定位用；Offline.debug_ 为真时每 3 秒打印 6 次）
--
-- 为什么需要：LoginGameRet 的处理函数在
--   app/net/RunGameState.luac:752 `if not GameApp.user_ then 提示 sock_connect_error; return end`
-- 这里静默返回时**屏幕上没有任何变化**（登录页仍在、无报错日志），
-- 只能靠进程内读全局状态区分三种情形：
--   ① user_ 为 nil        → CreateUserSC 没被 ThingFactory 消化
--   ② user_ 存在但仍停登录页 → WindowManager 隐藏被 action 队列卡住 / ROLE_CREATE 未触发
--   ③ 已进 MainWnd         → 截图时机太早
-- ---------------------------------------------------------------------------
function Offline:diagTick(tag)
    pcall(function() Offline:patchWndTrace() end)
    local out = { "OFFLINE| DIAG[" .. tag .. "]" }
    local okApp, GameApp = pcall(function() return require("app.GameApp") end)
    if okApp and type(GameApp) == "table" then
        out[#out + 1] = "user_=" .. tostring(GameApp.user_)
        out[#out + 1] = "bEnterGame=" .. tostring(GameApp.bEnterGame)
        out[#out + 1] = "createRoleUID=" .. tostring(GameApp.createRoleUID)
        local tt = GameApp.thingTable_
        local cnt = "?"
        if tt and type(tt.things_) == "table" then
            cnt = 0
            for _ in pairs(tt.things_) do cnt = cnt + 1 end
        end
        out[#out + 1] = "things=" .. tostring(cnt)
        out[#out + 1] = "state=" .. tostring(GameApp.state)
    else
        out[#out + 1] = "GameApp=ERR(" .. tostring(GameApp) .. ")"
    end
    if WindowManager and WindowID then
        local wnds = WindowManager.wnds_
        local function vis(name)
            local id = WindowID[name]
            local w = (wnds and id) and wnds[id] or nil
            if not w then return name .. "=nil" end
            local ok, v = pcall(function() return w:isVisible() end)
            return name .. "=" .. (ok and tostring(v) or "ERR")
        end
        out[#out + 1] = vis("LoginWnd")
        out[#out + 1] = vis("MainWnd")
        out[#out + 1] = vis("CreateRoleWnd")
        out[#out + 1] = "wndActions=" ..
            tostring(WindowManager.wndActions and #WindowManager.wndActions or "?")
        out[#out + 1] = "runningTimer_=" .. tostring(WindowManager.runningTimer_)
    else
        out[#out + 1] = "WindowManager=nil"
    end
    print(table.concat(out, " "))
end

--- 强制"进游戏后收起登录页"
---
--- 现象（新版 2.1.36.87091 真机）：LoginGameRet 已成功（GameApp.bEnterGame=true、
--- MainWnd 已 setVisible(true)、心跳正常），但 LoginWnd(101) 的 isVisible() 始终为 true，
--- 屏幕停在登录页。3 秒间隔的状态采样显示两个窗口同时可见、wndActions=0、无待执行动作，
--- 说明不是"隐藏动作被队列卡住"，而是**登录页在主界面之后又被显示了一次**
--- （调用点发生在登录完成的同一帧，早于任何外部钩子能观察到的时刻）。
---
--- 离线版根本不需要登录页，因此这里做最终收口：只要已经进入游戏，就把登录页收掉。
--- 这不是绕过逻辑，而是把"离线无登录"这一事实同步到窗口层。
function Offline:enforceLoginHidden()
    if self.enforceStarted_ then return end
    self.enforceStarted_ = true
    if not (WindowManager and WindowID and WindowID.LoginWnd) then
        return
    end
    local ticks = 0
    local function step()
        ticks = ticks + 1
        local GameAppRef = package.loaded and package.loaded["app.GameApp"]
        if GameAppRef and GameAppRef.bEnterGame then
            local id = WindowID.LoginWnd
            local wnd = WindowManager.wnds_ and WindowManager.wnds_[id]
            if wnd then
                local ok, vis = pcall(function() return wnd:isVisible() end)
                if ok and vis then
                    pcall(function() WindowManager:setWndVisible(id, false) end)
                    print("OFFLINE| 已强制收起登录页（离线版无登录界面） tick=" .. ticks)
                end
            end
        end
        if ticks >= 60 and self.enforceHandle_ ~= nil then
            local ok, director = pcall(function() return cc.Director:getInstance() end)
            if ok and director then
                local ok2, sched = pcall(function() return director:getScheduler() end)
                if ok2 and sched then
                    pcall(function() sched:unscheduleScriptEntry(self.enforceHandle_) end)
                end
            end
            self.enforceHandle_ = nil
        end
    end
    local ok, director = pcall(function() return cc.Director:getInstance() end)
    if not (ok and director) then return end
    local ok2, sched = pcall(function() return director:getScheduler() end)
    if not (ok2 and sched) then return end
    local ok3, handle = pcall(function() return sched:scheduleScriptFunc(step, 0.5, false) end)
    if ok3 then
        self.enforceHandle_ = handle
        print("OFFLINE| 登录页收口定时器已启动（每 0.5s）")
    end
end

--- 给 WindowManager.setWndVisible 装观察钩子，记录"谁在什么位置把窗口显示/隐藏"
--- 用途：LoginGameRet 成功后登录页仍然可见，必须定位是哪一个调用点又把它显示出来
function Offline:patchWndTrace()
    if self.wndTraced_ then return true end
    if not (WindowManager and WindowManager.setWndVisible) then return false end
    local orig = WindowManager.setWndVisible
    if orig == self.wndTraceWrapper_ then return true end
    local wrapper = function(manager, id, visible, baction)
        local info = debug.getinfo(2, "Sl")
        local src = info and (info.short_src or info.source) or "?"
        local line = info and info.currentline or -1
        print(string.format("OFFLINE| setWndVisible id=%s v=%s action=%s <- %s:%s",
            tostring(id), tostring(visible), tostring(baction), tostring(src), tostring(line)))
        return orig(manager, id, visible, baction)
    end
    WindowManager.setWndVisible = wrapper
    self.wndTraceWrapper_ = wrapper
    self.wndTraced_ = true
    print("OFFLINE| WindowManager.setWndVisible 已装观察钩子")
    return true
end

--- 每 3 秒一次、共 6 次的状态采样（一次性注册，重复调用只生效一次）
function Offline:startDiag()
    if self.diagStarted_ then return end
    if not self.debug_ then return end
    local ok, director = pcall(function() return cc.Director:getInstance() end)
    if not (ok and director and director.getScheduler) then
        -- 没有调度器：退化为在下一个 socket 收包时打一次
        self.diagFallback_ = true
        return
    end
    -- 注意：cocos 绑定的 getScheduler() 不接受参数，
    --       director:getScheduler(director) 会报 "wrong number of arguments: 1, was expecting 0"
    local okS, sched = pcall(function() return director:getScheduler() end)
    if not (okS and sched) then
        self.diagFallback_ = true
        return
    end
    local handle, ticks = nil, 0
    local function step()
        ticks = ticks + 1
        pcall(function() Offline:diagTick("t+" .. (ticks * 3) .. "s") end)
        if ticks >= 6 and handle ~= nil then
            pcall(function() sched:unscheduleScriptEntry(handle) end)
            handle = nil
        end
    end
    local okSched = pcall(function() handle = sched:scheduleScriptFunc(step, 3, false) end)
    if okSched and handle ~= nil then
        self.diagStarted_ = true
        print("OFFLINE| 诊断采样已启动（3s × 6）")
    end
end

-- ---------------------------------------------------------------------------
-- 地图据点点击不响应的现场取证：把每个 pointView 的世界坐标/尺寸/触摸开关打出来
-- 现象：地图上能看到「和风港/帕斯特利斯」图标，点上去没有任何 TX（3008 不发），
--       但同一窗口左上齿轮、右上邮件都能点开 —— 说明 MapWnd 自身触摸是好的，
--       只有 triggers_ 里的 point 按钮没吃到事件。这里逐点核对 transform。
-- 抓取 MapPointsView 实例（地图据点点击问题取证用）
function Offline:patchMapPointsView()
    if self.mpvPatched_ then return true end
    local ok, MPV = pcall(require, "app.windows.map.MapPointsView")
    if not ok or type(MPV) ~= "table" then return false end
    local orig = MPV.create
    if type(orig) ~= "function" then return false end
    MPV.create = function(...)
        local inst = orig(...)
        Offline._mpv = inst
        print("MAPDUMP MapPointsView 实例已捕获")
        pcall(function() Offline:patchMapClick() end)
        return inst
    end
    self.mpvPatched_ = true
    return true
end

function Offline:dumpMapPoints(tag)
    local function walk(winKey, w)
        local pv = w.pointView_ or (w.points_ and w)
        if not pv then return false end
        local pts = pv.points_ or w.points_
        if not pts then return false end
        local n = 0
        for _ in pairs(pts) do n = n + 1 end
        print(string.format("MAPDUMP[%s] key=%s n=%d touchLayer=%s", tostring(tag), tostring(winKey), n,
            tostring(w.touchLayer_ and w.touchLayer_.isTouchEnabled and w.touchLayer_:isTouchEnabled())))
        for id, p in pairs(pts) do
            local v = p.view_
            local btn = v and v:getChildByName("point")
            local wx, wy, szw, szh = -1, -1, -1, -1
            if v and v.getParent then
                local par = v:getParent()
                local px, py = v:getPosition()
                wx, wy = par:convertToWorldSpace(cc.p(px, py))
            end
            if btn then local sz = btn:getContentSize(); szw, szh = sz.width, sz.height end
            print(string.format("MAPDUMP[%s]   p%s w=%.0f,%.0f sz=%.0f,%.0f vis=%s te=%s z=%d",
                tostring(tag), tostring(id), wx, wy, szw, szh,
                tostring(v and v.isVisible and v:isVisible()),
                tostring(btn and btn.isTouchEnabled and btn:isTouchEnabled()),
                btn and btn:getLocalZOrder() or -999))
        end
        return true
    end
    pcall(function()
        local found = false
        local inst = Offline._mpv
        if inst and inst.points_ then
            local n = 0
            for _ in pairs(inst.points_) do n = n + 1 end
            print("MAPDUMP[" .. tostring(tag) .. "] MPV n=" .. n)
            local cnt = 0
            for id, p in pairs(inst.points_) do
                cnt = cnt + 1
                if cnt <= 4 or id == 101 or id == 102 or id == 103 or id == 100 then
                    local okp, perr = pcall(function()
                        local v = p and p.view_
                        local btn = v and v:getChildByName("point")
                        local wx, wy, szw, szh = -1, -1, -1, -1
                        if v and v.getParent then
                            local par = v:getParent()
                            local px, py = v:getPosition()
                            local wp = par:convertToWorldSpace(cc.p(px, py))
                            wx, wy = wp.x, wp.y
                        end
                        if btn then local sz = btn:getContentSize(); szw, szh = sz.width, sz.height end
                        print(string.format("MAPDUMP[%s]   p%s w=%.0f,%.0f sz=%.0f,%.0f vis=%s te=%s cls=%s",
                            tostring(tag), tostring(id), wx, wy, szw, szh,
                            tostring(v and v.isVisible and v:isVisible()),
                            tostring(btn and btn.isTouchEnabled and btn:isTouchEnabled()),
                            tostring(p and p.__cname)))
                    end)
                    if not okp then print("MAPDUMP pt " .. tostring(id) .. " ERR " .. tostring(perr)) end
                end
            end
            found = true
        end
        for k, w in pairs(WindowManager.wnds_ or {}) do
            if walk(k, w) then found = true end
        end
        if not found and WindowManager.getWnd and WindowID.MapWnd then
            local ok, w = pcall(function() return WindowManager:getWnd(WindowID.MapWnd) end)
            if ok and w then walk("getWnd(MapWnd)", w) end
        end
        if not found then print("MAPDUMP[" .. tostring(tag) .. "] 没有任何窗口持有 pointView_") end
    end)
end

-- 直接调用据点点击回调，验证「事件分发被吞」还是「回调本身不通」
function Offline:probeClickPoint(id)
    local inst = Offline._mpv
    if not (inst and inst.points_) then print("PROBE 无 MapPointsView"); return end
    local pv = inst.points_[id]
    if not pv then print("PROBE 无据点 " .. tostring(id)); return end
    local btn = pv.view_ and pv.view_:getChildByName("point")
    pcall(function()
        local mapPart = GameApp.user_:getCom(ComponentID.MapPart)
        local info = mapPart:getMapPointInfo(USER_CUR_MAPID, id)
        print(string.format("PROBE map=%s info=%s curPoint=%s limit=%s",
            tostring(USER_CUR_MAPID), tostring(info and info.id), tostring(mapPart:getCurPointID()),
            tostring(GameApp.user_:getCom(ComponentID.StoryPart):getLimitStory())))
        if info then
            local can = mapPart:canMove(info)
            print("PROBE canMove=" .. tostring(can))
        end
        local cfg = TriggersConfig:get(mapPart:getMapPointInfo(USER_CUR_MAPID, id) and mapPart:getMapPointInfo(USER_CUR_MAPID, id).triggerId or 0)
        print("PROBE trigger=" .. tostring(cfg and cfg.type) .. " name=" .. tostring(cfg and cfg.name))
    end)
    local ok, err = pcall(function() pv:onClick(btn) end)
    print("PROBE click " .. tostring(id) .. " ok=" .. tostring(ok) .. " err=" .. tostring(err))
    pcall(function()
        local ctrl = GameApp.controller_
        if ctrl and ctrl.MovMapPointCS and not ctrl._probeWrapped then
            ctrl._probeWrapped = true
            local orig = ctrl.MovMapPointCS
            ctrl.MovMapPointCS = function(self2, mp, ...)
                print("PROBE MovMapPointCS 被调用 point=" .. tostring(mp and mp.id))
                return orig(self2, mp, ...)
            end
        end
        local ctrl2 = GameApp.controller_
        if ctrl2.ClickMapCS and not ctrl2._clickWrapped then
            ctrl2._clickWrapped = true
            local oc = ctrl2.ClickMapCS
            ctrl2.ClickMapCS = function(self3, mp)
                local mpPart = GameApp.user_:getCom(ComponentID.MapPart)
                print("PROBE ClickMapCS 进入 mp=" .. tostring(mp and mp.id) .. " trig=" .. tostring(mp and mp.triggerId)
                    .. " canClick=" .. tostring(mpPart:canClick(mp)))
                print("PROBE sock=" .. tostring(self3.sock) .. " hasSend="
                    .. tostring(self3.sock and self3.sock.send))
                if ctrl2.sendMessage and not ctrl2._smWrapped then
                    ctrl2._smWrapped = true
                    local osm = ctrl2.sendMessage
                    ctrl2.sendMessage = function(self4, cmd, sub, req)
                        print("PROBE sendMessage cmd=" .. tostring(cmd) .. " sub=" .. tostring(sub)
                            .. " req=" .. tostring(req and req.__cname))
                        return osm(self4, cmd, sub, req)
                    end
                end
                pcall(function()
                    print("PROBE pb ClickMapCS=" .. tostring(MapMsg_pb and type(MapMsg_pb.ClickMapCS))
                        .. " sub=" .. tostring(MapMsg_pb and MapMsg_pb.eMapClickPointCS)
                        .. " eMapMsg=" .. tostring(GlobalMsgDef_pb and GlobalMsgDef_pb.eMapMsg))
                    local req = MapMsg_pb and MapMsg_pb.ClickMapCS and MapMsg_pb.ClickMapCS()
                    print("PROBE req=" .. tostring(req))
                    if req then
                        req.mapPoint = mp.id
                        req.triggerId = mp.triggerId
                        local ok2, e2 = pcall(function()
                            self3:sendMessage(GlobalMsgDef_pb.eMapMsg, MapMsg_pb.eMapClickPointCS, req)
                        end)
                        print("PROBE 手工 send ok=" .. tostring(ok2) .. " err=" .. tostring(e2))
                    end
                end)
                local r = oc(self3, mp)
                print("PROBE ClickMapCS 返回")
                return r
            end
        end
        local info2 = GameApp.user_:getCom(ComponentID.MapPart):getMapPointInfo(USER_CUR_MAPID, id)
        local inst2 = Offline._mpv
        local siege = inst2:onSiege(info2)
        print("PROBE onSiege=" .. tostring(siege))
        inst2:onClickMapPoint(info2)
        print("PROBE onClickMapPoint 返回")
    end)
end

function Offline:startMapDump()
    if self.mapDumpStarted_ then return end
    self.mapDumpStarted_ = true
    local okS, sched = pcall(function() return cc.Director:getInstance():getScheduler() end)
    if not (okS and sched) then
        print("MAPDUMP 调度器不可用")
        return
    end
    local handle, ticks = nil, 0
    local function step()
        ticks = ticks + 1
        pcall(function() Offline:dumpMapPoints("t" .. (ticks * 6) .. "s") end)
        if ticks == 3 and not Offline._probed then
            Offline._probed = true
            pcall(function() Offline:probeClickPoint(100) end)
        end
        if ticks >= 10 and handle ~= nil then
            pcall(function() sched:unscheduleScriptEntry(handle) end)
            handle = nil
        end
    end
    pcall(function() handle = sched:scheduleScriptFunc(step, 6, false) end)
    print("MAPDUMP 采样已启动（6s × 10）")
end

-- ---------------------------------------------------------------------------
-- 命令通道（真机调试用）：每秒读一次 <writablePath>/offline_cmd.txt，
-- 读到就删掉并执行单行命令。方便 adb 直接驱动客户端，不必依赖点击命中。
--   click <pointId>            → Offline:probeClickPoint(pointId)（走 MapPointsView:onClick）
--   clickmap <pointId> <trig>  → 直接调 GameApp.controller_:ClickMapCS{id,triggerId}
--   points                     → dumpMapPoints("cmd")
--   enter                      → 打印当前窗口/地图状态
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- 地图据点点击补丁（真机必需）
--
-- 【现象】MapWnd 的 touchLayer_（cc.Layer + onTouch(fn,true,true)）在 began 就
--   return true，全屏吞掉触摸；据点 PointView 的按钮永远收不到 began。
--   实测：点任何据点都没有 3003/1000 包，而 MapPointsView:onClickMapPoint 手工调用
--   完全正常（先 MovMapPointCS，再 ClickMapCS）。
-- 【修法】在 MapPointsView 实例建好后，给 mapTop 节点挂一个自己的 onTouch：
--   began 时做命中测试（命中才吞事件并记住点 id），ended 时调
--   MapPointsView:onClickMapPoint —— 与原生点击走同一条逻辑。
--   【踩坑】不能用 cc.EventListenerTouchOneByOne:create()（本工程未导出该类，
--   真机会直接 ASSERT FAILED: Invalid EventListenerTouchOneByOne! 整包崩在启动期）。
-- ---------------------------------------------------------------------------
-- 把「可能是 cc.p / 可能是多返回值 / 可能是 userdata」的坐标统一成两个数。
-- 踩坑：本工程的 getPosition()/convertToNodeSpace() 在 Lua 侧返回的是 **两个数值**
--   （x, y），不是 cc.p 表。写成 `local vp = v:getPosition(); vp.x` 会直接报
--   `attempt to index local 'vp' (a number value)`（真机 Offline.luac:893）。
local function toXY(a, b)
    if type(a) == "number" then
        return a, (type(b) == "number") and b or 0
    end
    if a == nil then return nil, nil end
    local x = a.x or (a.getX and a:getX())
    local y = a.y or (a.getY and a:getY())
    if type(x) == "number" and type(y) == "number" then return x, y end
    return nil, nil
end

function Offline:hitMapPoint(loc, node)
    local inst = Offline._mpv
    local pts = inst and inst.points_
    if not pts or not loc then return nil end
    local lx, ly = toXY(loc)
    if not lx then return nil end
    if node and node.convertToNodeSpace then
        -- pcall 只能带回第一个返回值，所以先塞进表再取
        local out = {}
        local ok = pcall(function()
            local a, b = node:convertToNodeSpace(cc.p(lx, ly))
            local xx, yy = toXY(a, b)
            out[1], out[2] = xx, yy
        end)
        if ok and type(out[1]) == "number" then
            lx, ly = out[1], out[2]
        end
    end
    local best, bestR2 = nil, math.huge
    for _, p in pairs(pts) do
        local v = p and p.view_
        if v and v.getPosition and v.getContentSize then
            local vx, vy = toXY(v:getPosition())
            if vx then
                local cs = v:getContentSize()
                local r = math.max(cs.width or 0, cs.height or 0) * 0.5
                if r <= 0 then r = 60 end
                local dx, dy = lx - vx, ly - vy
                local d2 = dx * dx + dy * dy
                if d2 <= r * r and d2 < bestR2 then
                    best, bestR2 = p, d2
                end
            end
        end
    end
    return best
end

function Offline:attachMapTouch(inst)
    if self.mapTouchNode_ then return true end
    local pts = inst and inst.points_
    if not pts then return false end
    local layer
    for _, p in pairs(pts) do
        local v = p and p.view_
        if v and v.getParent then
            layer = v:getParent()
            break
        end
    end
    if not layer then
        print("OFFLINE| WARN 地图点击补丁未应用: 找不到据点父节点")
        return false
    end
    -- mapTop 是普通 cc.Node，本工程只给 cc.Layer 扩展了 onTouch；
    -- 于是自己造一层覆盖全图的 cc.Layer 挂在 mapTop 上做命中测试。
    local host = layer
    if not layer.onTouch then
        local okL, tl = pcall(function() return cc.Layer:create() end)
        if not (okL and tl) then
            print("OFFLINE| WARN 地图点击补丁未应用: cc.Layer 创建失败")
            return false
        end
        local cs = layer.getContentSize and layer:getContentSize() or nil
        if cs and cs.width and cs.width > 0 then
            tl:setContentSize(cc.size(cs.width, cs.height))
        end
        tl:addTo(layer)
        host = tl
    end

    local pending = nil
    host:onTouch(function(ev)
        local name = ev.name
        if name == "began" then
            pending = nil
            local loc = cc.p(ev.x, ev.y)
            local okh, hit = pcall(function() return Offline:hitMapPoint(loc, host) end)
            if not okh then
                print("OFFLINE| hitMapPoint 抛错: " .. tostring(hit))
                hit = nil
            end
            if hit then
                pending = hit.id
                return true
            end
            return false
        elseif name == "ended" then
            local id = pending
            pending = nil
            if id then
                pcall(function()
                    local mapPart = GameApp.user_:getCom(ComponentID.MapPart)
                    local info = mapPart:getMapPointInfo(USER_CUR_MAPID, id)
                    print(string.format("OFFLINE| 地图点命中 p%s trig=%s", tostring(id),
                        tostring(info and info.triggerId)))
                    if info then inst:onClickMapPoint(info) end
                end)
                return true
            end
        elseif name == "cancelled" then
            pending = nil
        end
        return false
    end, false, false)

    self.mapTouchNode_ = host
    print("OFFLINE| 地图据点点击补丁已应用（mapTop onTouch 命中测试）")
    -- 触点装好时 Controller 一定已就绪，顺手把去重锁装上（install() 早期可能还拿不到它）
    pcall(function() self:patchClickLock() end)
    return true
end

-- MapPointsView 的 points_ 是 openCitySC 之后才填的，create 那一刻还是空表；
-- 所以用 1s 重试把 mapTop 的 onTouch 挂上去（成功即停）。
function Offline:startMapTouchRetry()
    if self.mapTouchRetry_ then return end
    self.mapTouchRetry_ = true
    local okS, sched = pcall(function() return cc.Director:getInstance():getScheduler() end)
    if not (okS and sched) then return end
    local handle, tries = nil, 0
    local function step()
        tries = tries + 1
        if self.mapTouchNode_ or tries > 120 then
            if handle ~= nil then pcall(function() sched:unscheduleScriptEntry(handle) end) end
            handle = nil
            return
        end
        pcall(function() Offline:patchMapClick() end)
    end
    pcall(function() handle = sched:scheduleScriptFunc(step, 1, false) end)
end

function Offline:patchMapClick()
    if self.mapTouchNode_ then return true end
    return self:attachMapTouch(Offline._mpv)
end

function Offline:installCmdChannel()
    if self.cmdChannel_ then return true end
    local okS, sched = pcall(function() return cc.Director:getInstance():getScheduler() end)
    if not (okS and sched) then
        print("CMD| 调度器不可用，命令通道未启动")
        return false
    end
    local okFU, fu = pcall(function() return cc.FileUtils:getInstance() end)
    if not (okFU and fu) then
        print("CMD| FileUtils 不可用，命令通道未启动")
        return false
    end
    local dir = fu:getWritablePath()
    local path = dir .. "offline_cmd.txt"
    self.cmdChannel_ = true
    self.cmdPath_ = path
    print("CMD| 命令通道已启动，投递文件: " .. tostring(path))

    local function dispatch(line)
        -- 逃生命令：`lua <代码>` —— 用 loadstring 现场求值，便于真机调试
        -- （事件分发里被 pcall 吞掉的错误只能这样挖出来）
        if string.sub(line, 1, 4) == "lua " then
            local code = string.sub(line, 5)
            -- Lua 5.4 起 loadstring 已被移除（只剩 load）；本工程引擎是 5.4，
            -- 真机实测 "attempt to call global 'loadstring' (a nil value)"。
            local loader = rawget(_G, "loadstring") or rawget(_G, "load")
            local f, perr = loader(code)
            if not f then
                print("CMD| lua 语法错误: " .. tostring(perr))
                return
            end
            local okl, ret = pcall(f)
            print("CMD| lua ok=" .. tostring(okl) .. " ret=" .. tostring(ret))
            return
        end
        local cmd, a, b = string.match(line, "^(%S+)%s*(%S*)%s*(%S*)")
        if cmd == "click" then
            Offline:probeClickPoint(tonumber(a) or 0)
        elseif cmd == "clickmap" then
            pcall(function()
                GameApp.controller_:ClickMapCS({ id = tonumber(a) or 0, triggerId = tonumber(b) or 0 })
            end)
            print("CMD| clickmap " .. tostring(a) .. " " .. tostring(b))
        elseif cmd == "points" then
            Offline:dumpMapPoints("cmd")
        elseif cmd == "city" then
            pcall(function()
                local ids = {}
                local cfg = rawget(_G, "CityConfig")
                if cfg and cfg.data_ then
                    for id in pairs(cfg.data_) do ids[#ids + 1] = id end
                elseif cfg and cfg.rows_ then
                    for id in pairs(cfg.rows_) do ids[#ids + 1] = id end
                end
                table.sort(ids)
                print("CMD| CityConfig n=" .. #ids .. " ids=" ..
                    table.concat(ids, ",", 1, math.min(#ids, 60)))
                for _, id in ipairs({ 100, 101, 102, 103, 114, tonumber(a) or -1 }) do
                    local ok, row = pcall(function() return cfg:get(id) end)
                    if ok and type(row) == "table" then
                        print(string.format("CMD| city %s name=%s isCapital=%s type=%s",
                            tostring(id), tostring(row.name), tostring(row.isCapital), tostring(row.type)))
                    else
                        print("CMD| city " .. tostring(id) .. " MISSING")
                    end
                end
            end)
        elseif cmd == "res" then
            pcall(function()
                local d = cc.Director:getInstance()
                local vs = d:getVisibleSize()
                local vo = d:getVisibleOrigin()
                local fw, fh = -1, -1
                local okv, gl = pcall(function() return d:getOpenGLView() end)
                if okv and gl then
                    local fs = gl:getFrameSize()
                    fw, fh = fs.width, fs.height
                end
                print(string.format("CMD| visible=%.0fx%.0f origin=%.0f,%.0f frame=%.0fx%.0f",
                    vs.width, vs.height, vo.x or 0, vo.y or 0, fw, fh))
            end)
        elseif cmd == "keys" then
            local inst = Offline._mpv
            if inst then
                local ks = {}
                for k, v in pairs(inst) do
                    ks[#ks + 1] = tostring(k) .. "=" .. type(v)
                end
                table.sort(ks)
                print("CMD| MPV keys: " .. table.concat(ks, " "))
                local v0 = inst.points_
                for id, p in pairs(v0 or {}) do
                    print("CMD| point " .. tostring(id) .. " keys=" .. tostring(table.concat((function()
                        local t = {}
                        for k, v in pairs(p) do t[#t + 1] = tostring(k) .. ":" .. type(v) end
                        table.sort(t); return t
                    end)(), " ")))
                    break
                end
            end
        elseif cmd == "enter" then
            Offline:diagTick("cmd")
        else
            print("CMD| 未知命令: " .. tostring(line))
        end
    end

    local function step()
        local ok, content = pcall(function() return fu:getStringFromFile(path) end)
        if ok and type(content) == "string" and #content > 0 then
            pcall(function() fu:removeFile(path) end)
            print("CMD| 收到命令: " .. content)
            for line in string.gmatch(content, "[^\r\n]+") do
                local okD, errD = pcall(dispatch, line)
                if not okD then print("CMD| 执行失败: " .. tostring(errD)) end
            end
        end
    end
    local okH, h = pcall(function() return sched:scheduleScriptFunc(step, 1, false) end)
    self.cmdHandle_ = (okH and h) or nil
    return okH
end

function Offline:install()
    if self.installed_ then
        return true
    end

    -- boot() 时若 UserDefault 尚未就绪，这里再补一次
    self:seedAccount()

    -- 路径 ①：Controller 已就绪 → 直接装
    local ok, err = installOnce()
    if ok then
        log("离线服务端挂接完成（进程内模式，无网络）")
        self.installHooks()   -- 仍然装钩子，便于回退与诊断
        self:startAutoLogin(30)
        pcall(function() self:startDiag() end)   -- 诊断失败绝不能影响挂接
        -- 地图探针已停用（PROBE/MAPDUMP 会额外发包、污染日志）
        pcall(function() self:patchMapPointsView() end)
        pcall(function() self:startMapTouchRetry() end)
        pcall(function() self:patchClickLock() end)
        pcall(function() self:patchProtoDefaults() end)
        pcall(function() self:patchGroupCompat() end)
        pcall(function() self:patchBattleAllyCompat() end)
        pcall(function() self:patchMarryPopCompat() end)
        pcall(function() self:patchBattleResultGuard() end)
        pcall(function() self:patchLoadingWatchdog() end)
        pcall(function() self:patchBattleSkipClose() end)
        pcall(function() self:enforceLoginHidden() end)
        return true
    end

    -- 路径 ②：Controller 未就绪 → 装惰性钩子，等 GameApp 推进到它
    local okHook, hookErr = installHooks()
    if not okHook then
        -- 连 GameApp 都还没有：只能靠调度器重试，但要限制次数，且必须真异步
        log("首次挂接未成功（" .. tostring(err) .. "），且 " .. tostring(hookErr)
            .. "，改用有限次异步重试")
        self.retry_ = (self.retry_ or 0) + 1
        if self.retry_ > 120 then
            log("重试 120 次仍未成功，放弃: " .. tostring(err))
            return false
        end
        local _, scheduled = scheduleNextFrame(function() Offline:install() end)
        if not scheduled then
            -- 没有调度器 ⇒ 同步重试会在一帧内烧光，毫无意义。明确失败，不再假装。
            log("调度器不可用且 GameApp/Controller 都未就绪，无法安全重试 —— 放弃挂接")
            return false
        end
        return false
    end

    log("Controller 尚未就绪（" .. tostring(err) .. "），已装惰性钩子："
        .. "将在 GameApp.loadGame / setNetStateHandle 触发时完成挂接")
    return true
end

-- ---------------------------------------------------------------------------
-- 协议默认值兜底（patchProtoDefaults）
--
-- 【问题】服务端每个 SC 都带 errCode（0=成功），客户端 163 个 handler 的第一行
--   几乎都是 `if ret.errCode ~= ErrCodeDef_pb.eErrOK then ... return end`。
--   实测本包 protobuf 解码把「值为 0 的标量」当成没出现 → ret.errCode 是 nil，
--   于是 `nil ~= 0` 为真，直接走进错误分支；CreateActorGroupSC 更狠，错误分支里
--   还拼字符串 `'CreateActorGroupSC:'..ret.errCode` → 崩在 RunGameState.luac:1102，
--   同一批到的后续帧也一起被丢。
--
-- 【对策】接管 RunGameState.handle：照原逻辑 ParseFromString 后，先把 errCode
--   补成 0（没有该字段的消息赋值会抛错，pcall 吃掉），再调原 handler。
--   只动派发外壳，不碰任何业务 handler。
-- ---------------------------------------------------------------------------
function Offline:patchProtoDefaults()
    local okReq, cls = pcall(function() return require("app.net.RunGameState") end)
    if not (okReq and cls) then
        log("RunGameState 不可用，跳过协议默认值兜底")
        return false
    end
    if cls.__offlineProtoDefaults then return true end

    local orig = cls.handle
    cls.handle = function(self, cmdID, subID, arrData)
        local bySub = self.msg_ and self.msg_[cmdID]
        local handler = bySub and bySub[subID]
        if not handler then
            -- 没有登记的消息交回原实现（它会返回 false / 打日志）
            return orig and orig(self, cmdID, subID, arrData) or false
        end
        handler.ret:ParseFromString(arrData)
        if handler.ret.errCode == nil then
            -- 成功码是 1（ErrCodeDef_pb.eErrOK），不是 0
            local okv = (ErrCodeDef_pb and ErrCodeDef_pb.eErrOK) or 1
            pcall(function() handler.ret.errCode = okv end)
        end
        if handler.ret.errDescription == nil then
            pcall(function() handler.ret.errDescription = "" end)
        end
        handler.fun(self, handler.ret)
        return true
    end
    cls.__offlineProtoDefaults = true
    log("协议默认值兜底已应用（errCode/errDescription 补 0）")
    return true
end

-- ---------------------------------------------------------------------------
-- 编队消息兼容（patchGroupCompat）
--
-- 【实测】本包 protobuf 解码会在标量为默认值（0/""）时**把字段整个丢掉**：
--   服务端明明写了 `groupId = 0`（wire 上是 18 00），客户端解出来仍是 nil。
--   而 ThingFactory:CreateActorGroupSC 用 `ret.groupId == SINGLE_ARENA_GROUP_ID`
--   分流，nil 两边都不等 → addGroup(name, nil, ids) → 两个 elseif 都不命中 →
--   编队永远建不起来（真机表现：actorGroups_ 恒为空 → 商店货架空、角色页无队伍）。
--   同理 DeleteActorGroupSC 也会拿 nil 去删。
--
-- 【对策】只包住这两个入站处理函数，把缺失字段补成协议默认值再交给原实现。
-- ---------------------------------------------------------------------------
function Offline:patchGroupCompat()
    local ok = pcall(function()
        if type(ThingFactory) ~= "table" then require("app.thing.thingfactory") end
    end)
    if not (ok and type(ThingFactory) == "table") then
        log("ThingFactory 不可用，跳过编队兼容补丁")
        return false
    end
    if ThingFactory.__offlineGroupCompat then return true end

    local function fillRet(ret)
        if type(ret) ~= "table" then return ret end
        if ret.errCode == nil then
            ret.errCode = (ErrCodeDef_pb and ErrCodeDef_pb.eErrOK) or 1
        end
        if ret.groupId == nil then ret.groupId = 0 end
        if ret.name == nil then ret.name = "" end
        if ret.actorIds == nil then ret.actorIds = {} end
        return ret
    end

    local origCreate = ThingFactory.CreateActorGroupSC
    if origCreate then
        ThingFactory.CreateActorGroupSC = function(self, ret)
            ret = fillRet(ret)
            log(string.format("GROUPSC groupId=%s name=%s ids=%d actorPart=%s",
                tostring(ret and ret.groupId), tostring(ret and ret.name),
                (ret and ret.actorIds) and #ret.actorIds or -1,
                tostring(GameApp and GameApp.user_ and GameApp.user_:getCom(ComponentID.ACTORPART) ~= nil)))
            return origCreate(self, ret)
        end
    end
    local origDelete = ThingFactory.DeleteActorGroupSC
    if origDelete then
        ThingFactory.DeleteActorGroupSC = function(self, ret)
            return origDelete(self, fillRet(ret))
        end
    end
    ThingFactory.__offlineGroupCompat = true
    log("编队消息兼容已应用（groupId/actorIds 缺失补默认值）")
    return true
end

-- ---------------------------------------------------------------------------
-- 战斗角色 Player 兼容（patchBattleAllyCompat）
--
-- 【真机实测】离线登录只推 CreateActorMsgSC，ThingFactory:createActor 用
-- Actor:create()（createView=nil）⇒ 登录角色 self.view_=nil，一进战斗
-- LevelLoader:createLogicObjects → Creature:toMap 就崩在 creature.luac:104。
-- 真实服务器的每场 CreatePlayerMsgSC 应建出 Player（带 view/Avatar/Hud）。
--
-- 本补丁只包 ThingFactory:createPlayer：若同 uid 已有「无 view」的 Actor，
-- 先从 thingTable_ 摘掉，再让原函数走 Player:create() 重建；已有 Player/有 view
-- 的角色完全不动。只在收到 CreatePlayerMsgSC（=战斗开始）时触发，不在 install
-- 期实例化 Thing（install 期建带纹理节点曾导致 SIGSEGV，见 diagThings 注释）。
-- ---------------------------------------------------------------------------
function Offline:patchBattleAllyCompat()
    local ok = pcall(function()
        if type(ThingFactory) ~= "table" then require("app.thing.thingfactory") end
    end)
    if not (ok and type(ThingFactory) == "table") then
        log("ThingFactory 不可用，跳过战斗角色兼容补丁")
        return false
    end
    if ThingFactory.__offlineBattleAllyCompat then return true end
    local origCreatePlayer = ThingFactory.createPlayer
    if type(origCreatePlayer) ~= "function" then return false end
    ThingFactory.createPlayer = function(self, ret)
        local existing = type(ret) == "table" and GameApp and GameApp.thingTable_
            and GameApp.thingTable_:getThing(ret.uid) or nil
        if existing and existing.view_ == nil then
            GameApp.thingTable_:removeThing(existing)
            log("战斗角色升级为 Player（无 view Actor 重建）uid=" .. tostring(ret.uid))
        end
        return origCreatePlayer(self, ret)
    end
    ThingFactory.__offlineBattleAllyCompat = true
    log("战斗角色 Player 兼容补丁已应用（CreatePlayerMsgSC 重建无 view Actor）")
    return true
end

-- ---------------------------------------------------------------------------
-- 婚配弹窗兼容（patchMarryPopCompat）
--
-- 【真机实测】RunGameState:ReplyLoveLetterSC（RunGameState.luac:1920-1928）
-- 成功后只 addMsg(POP_MSG_REPLY_LOVELETTER, ret)，没有传 bPop=true；离线版没有
-- 在线服务器后续的时间/休息/地图推送来触发 PopQueue:pop()，所以 LoveLetterWnd
-- 永远不出现，相亲 → 婚礼 → 怀孕链路断在这里。
-- GotChildNoticeSC 原本就 addMsg(..., true)，无需改；这里只补求爱信回包，
-- 按原 addMsg(...,true) 的语义 sortMsg()+pop()，不改消息内容/不改婚配业务。
-- ---------------------------------------------------------------------------
function Offline:patchMarryPopCompat()
    local okReq, cls = pcall(function() return require("app.net.RunGameState") end)
    if not (okReq and cls and type(cls.ReplyLoveLetterSC) == "function") then
        log("RunGameState.ReplyLoveLetterSC 不可用，跳过婚配弹窗兼容补丁")
        return false
    end
    if cls.__offlineMarryPopCompat then return true end
    local origReply = cls.ReplyLoveLetterSC
    cls.ReplyLoveLetterSC = function(self, ret)
        local result = origReply(self, ret)
        if type(ret) == "table" and ret.errCode == ErrCodeDef_pb.eErrOK
                and GameApp and GameApp.popQueue_ then
            GameApp.popQueue_:sortMsg()
            GameApp.popQueue_:pop()
            log("婚配弹窗已触发（ReplyLoveLetterSC → PopQueue:pop）")
        end
        return result
    end
    cls.__offlineMarryPopCompat = true
    log("婚配弹窗兼容补丁已应用（求爱信回包立即 sort/pop）")
    return true
end

-- ---------------------------------------------------------------------------
-- 点击去重锁（patchClickLock）
--
-- 【问题】地图上有两套触点处理并存：
--   ① 我们挂的 mapTop 覆盖层（attachMapTouch）—— 命中测试准，能报出真实据点 id；
--   ② 客户端自带的监听（MapPointsView 的 point 按钮 / 老逻辑）—— 命中不准。
--   一次点击两边都跑：我们先发 MovMapPointCS(114)，
--   紧接着客户端自己又发了一次 ClickMapCS(100/100090)（= 站在 100 号点原地进城），
--   服务端就回了 OpenCiytSC{cityID=100}，于是点布克城弹出的是荒塔村。
--   （真机日志 CLICKDBG req.mapPoint=100 req.triggerId=100090，而 MovMapPointCS 是 114）
--
-- 【对策】发移动请求时记一把 0.5 秒的锁（目标点 + 过期时间）；
--   锁未过期期间，凡是 mapPoint 与锁目标不同的 ClickMapCS 一律丢弃并打日志。
--   同一目标的 ClickMapCS 放行（那正是"走到城里 → 进城"的正常第二步）。
-- ---------------------------------------------------------------------------
local CLICK_LOCK_SECONDS = 0.5


-- ---------------------------------------------------------------------------
-- 战斗结算窗口防护（patchBattleResultGuard）
--
-- 【问题】BattleResultWnd:updateActorItem 用 thingTable_:getThing(data.uid) 取角色
--   （windows/battle/BattleResultWnd.dec:150-151），取不到就直接 `actor:xxx` 崩：
--       BattleResultArrWnd.luac:151: attempt to index local 'actor' (a nil value)
--   崩点在 BATTLE_RESULT 事件回调里 ⇒ 战利品窗口的 onClose 抛错、窗口关不掉，
--   整个界面卡死（实测点「确定」无任何反应，也没有任何网络包发出）。
--
-- 【对策】在 setResult 里把 thingTable_ 里不存在的 uid 从 actors 表里摘掉。
--   结算奖励/经验仍以服务端数据为准，这里只是不让 UI 崩。
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- UILoadingWnd 看门狗（patchLoadingWatchdog）
--
-- 【问题】UILoadingWnd:createUI 给自己铺了一个满屏黑底 layout，并且注册了
--   setSwallowTouches(true) 的触摸监听（windows/UILoadingWnd.dec:27-40）——
--   只要它 visible，全屏点击都被吞掉。而它有两条"显示后必须有人关"的路径：
--     ① battle/BattleManager.dec:84 开战显示 → :154 加载完关闭
--     ② base/ActorPhotoCache.dec:138 拉头像显示 → :168 全部拉完关闭
--   离线包没有图片服务器，② 会永远等不到下载完成 ⇒ 加载圈常驻 ⇒ 战斗结算窗的
--   「确定」怎么点都没反应（实测：UI 在、点位也对，就是没有任何点击事件）。
--
-- 【对策】每 60 帧检查一次：UILoadingWnd 连续可见超过 5 秒且当前没有战斗在加载，
--   就直接关掉它。只关"转圈遮罩"，不碰任何业务窗口。
-- ---------------------------------------------------------------------------
-- ---------------------------------------------------------------------------
-- 结算窗关闭（patchBattleSkipClose）
--
-- 【问题】BattleResultWnd:onClose()（windows/battle/BattleResultWnd.dec:73-86）在
--   非扫荡分支里**只发 BattleSkipCS、不隐藏自己**：它指望服务器回 BattleEndSC 后
--   由别处把窗口收掉。真机实测 endBattle() 只销毁战斗场景 + 显示 MainWnd，
--   BattleResultWnd 一直浮在最上层挡住地图（点哪里都没反应）。
--
-- 【对策】在 onClose 之后补一刀：直接把自己（以及战利品小窗）藏起来。
--   服务端 skipReq 仍会回 BattleEndSC，两条路互不冲突。
-- ---------------------------------------------------------------------------
function Offline:patchBattleSkipClose()
    local okReq, cls = pcall(function() return require("app.windows.battle.BattleResultWnd") end)
    if not (okReq and type(cls) == "table" and cls.onClose) then
        log("BattleResultWnd 不可用，跳过结算窗关闭补丁")
        return false
    end
    if cls.__offlineSkipClose then return true end
    local origClose = cls.onClose
    cls.onClose = function(self, ...)
        local r = origClose(self, ...)
        pcall(function()
            WindowManager:setWndVisible(WindowID.BattleResultWnd, false)
        end)
        pcall(function()
            WindowManager:setWndVisible(WindowID.BattleResultRewardWnd, false)
        end)
        return r
    end
    cls.__offlineSkipClose = true
    print("OFFLINE| 结算窗关闭补丁已应用")
    return true
end

function Offline:patchLoadingWatchdog()
    if self.loadingWatch_ then return true end
    -- 全局 scheduler 在 boot 早期可能还没建好；退回 Director 自己的调度器
    local sch = scheduler
    if not sch then
        local okD, d = pcall(function() return cc.Director:getInstance() end)
        if okD and d and d.getScheduler then
            local okS, ds = pcall(function() return d:getScheduler() end)
            if okS and ds and ds.scheduleScriptFunc then sch = ds end
        end
    end
    if not sch then
        log("调度器不可用，跳过加载遮罩看门狗")
        return false
    end
    local ticks = 0
    local self_ = self
    self.loadingWatch_ = sch:scheduleScriptFunc(function()
        local ok, err = pcall(function()
            ticks = ticks + 1
            local w = WindowManager and WindowManager.wnds_ and WindowManager.wnds_[WindowID.UILoadingWnd]
            if not (w and w.isVisible and w:isVisible()) then
                self_.loadingTicks_ = 0
                return
            end
            -- 战斗正在加载（curBattle_ 存在但还没 start）时不动它
            local battle = GameApp and GameApp.curBattle_
            local loadingBattle = battle and battle.level_ == false
            if loadingBattle then
                self_.loadingTicks_ = 0
                return
            end
            self_.loadingTicks_ = (self_.loadingTicks_ or 0) + 1
            if self_.loadingTicks_ >= 5 then
                WindowManager:setWndVisible(WindowID.UILoadingWnd, false)
                print("OFFLINE| 加载遮罩卡死已清理（离线无图片服务器）")
                self_.loadingTicks_ = 0
            end
        end)
        if not ok then print("OFFLINE| 看门狗异常: " .. tostring(err)) end
    end, 1, false)
    print("OFFLINE| 加载遮罩看门狗已启动")
    return true
end

function Offline:patchBattleResultGuard()
    local okReq, cls = pcall(function() return require("app.windows.battle.BattleResultWnd") end)
    if not (okReq and type(cls) == "table" and cls.setResult) then
        log("BattleResultWnd 不可用，跳过结算窗口防护")
        return false
    end
    if cls.__offlineGuard then return true end

    local origSetResult = cls.setResult
    cls.setResult = function(self, data, isMopping)
        if type(data) == "table" and type(data.actors) == "table" then
            local tt = GameApp and GameApp.thingTable_
            local dropped = {}
            for uid in pairs(data.actors) do
                local thing = tt and tt.getThing and tt:getThing(uid) or nil
                if not thing then
                    dropped[#dropped + 1] = tostring(uid)
                    data.actors[uid] = nil
                end
            end
            if #dropped > 0 then
                print("OFFLINE| 结算忽略不存在的角色 uid=" .. table.concat(dropped, ","))
            end
        end
        return origSetResult(self, data, isMopping)
    end
    cls.__offlineGuard = true
    print("OFFLINE| 战斗结算窗口防护已应用")
    return true
end

function Offline:patchClickLock()
    local ctrl = GameApp and GameApp.controller_
    if not ctrl then return false end
    if ctrl._offlineClickLock then return true end

    -- 帧号优先，拿不到就按 os.clock 估算（60fps），保证锁一定有时基
    local now = function()
        local okD, d = pcall(function() return cc.Director:getInstance() end)
        if okD and d and d.getTotalFrames then
            local okF, f = pcall(function() return d:getTotalFrames() end)
            if okF and type(f) == "number" then return f end
        end
        return math.floor(os.clock() * 60)
    end
    local state = { id = nil, expireFrame = 0 }
    ctrl._offlineClickLock = state

    if ctrl.MovMapPointCS then
        local origMov = ctrl.MovMapPointCS
        ctrl.MovMapPointCS = function(self, mp, ...)
            if mp and mp.id then
                state.id = mp.id
                -- 30 帧 ≈ 0.5 秒（60fps）；掉帧时也够覆盖同一次点击的重复派发
                state.expireFrame = now() + 30
            end
            return origMov(self, mp, ...)
        end
    end

    if ctrl.ClickMapCS then
        local origClick = ctrl.ClickMapCS
        ctrl.ClickMapCS = function(self, mp)
            local id = mp and mp.id
            if state.id and id and id ~= state.id and now() <= state.expireFrame then
                -- 【不能直接丢弃】丢掉的请求客户端永远等不到回包，它的请求状态机会卡死，
                -- 后面真正的 ClickMapCS(114) 就再也发不出来了（实测点布克城完全没有回包）。
                -- 正确做法是把这次"命中错误"的点击改写成本次点击的目标点。
                local fixed = nil
                pcall(function()
                    local mapPart = GameApp.user_:getCom(ComponentID.MapPart)
                    fixed = mapPart:getMapPointInfo(USER_CUR_MAPID, state.id)
                end)
                print(string.format(
                    "OFFLINE| 修正重复地图点击 ClickMapCS(%s) → %s", tostring(id), tostring(state.id)))
                local target = fixed or { id = state.id, triggerId = mp and mp.triggerId or 0 }
                state.id = nil      -- 只改写一次，避免后续点击被反复劫持
                return origClick(self, target)
            end
            if state.id and id == state.id then
                state.id = nil          -- 正常第二步：销锁，后续点击不再受限
            end
            return origClick(self, mp)
        end
    end

    print("OFFLINE| 地图点击去重锁已应用")
    return true
end

-- ---------------------------------------------------------------------------
-- 早期 boot（从 main.dec 调用，必须早于 PreLoader:start）
--
-- 解决两个"必须在很早期处理"的问题：
--
-- 【问题 1】热更新会尝试联网
--   PreLoader:start（PreLoader.dec:14-19）里若 `isFileExist("project.manifest")` 为真，
--   就 `cc.AssetsManagerEx:create(...)`，随后 Loader:start 走 `if self.am_ then
--   self:checkUpdate()`（Loader.dec:232-236）→ **联网**去 cdn.r-test.lmswzl.com 拉清单。
--   离线必失败，且失败后进入重试倒计时循环，永远进不了游戏。
--
-- 【问题 2】project.manifest 一旦存在就会把 IS_PUBLISH 置真 —— 这是**必需的**
--   GameApp:loadBase（GameApp.dec:137-140）：
--       if isFileExist("project.manifest") then IS_PUBLISH = true end
--   而 loadJson（packages/moon/Global.dec:45-51）在 IS_PUBLISH 时走
--       System.loadZipJson(file)   ← 原生函数，会做 bnqstXXX 解密
--   否则走
--       cc.FileUtils:getStringFromFile(file)   ← 拿到的是**密文**
--   真机实证：删掉 manifest 后 `assets/res/cfg/assets.json` 是 `bnqstXXX` 密文，
--   getStringFromFile 读回来直接 cjson 解析失败：
--       Expected value but found invalid token at character 1
--       （loader/Utils.luac:73 ← moon/AssetManager.luac:17 ← moon/init.luac:70
--         ← app/GameApp.luac:142 loadBase）
--   ⇒ **所以 manifest 必须保留**，删掉反而会把整条启动链打断。
--
-- 结论：保留 manifest（让 IS_PUBLISH 为真、走原生解密读取），
--       只把「联网检查更新」这一步摘掉，直接进游戏。
-- ---------------------------------------------------------------------------
function Offline:boot()
    if self.booted_ then
        return true
    end
    self.booted_ = true

    -- 最早时机写默认离线账号：登录页创建时会读 UserDefault 自动填充
    self:seedAccount()

    -- 说明：热更新的摘除**已在构建期完成**（build_stage.py 直接改 Loader.luac 里
    -- `if self.am_ then self:checkUpdate() else self:onEnterGame() end`
    -- 这个分支，改成无条件 onEnterGame）。
    --
    -- 为什么不在运行时挂钩子（真机三轮实测的结论）：
    --   · boot() 注入点在 main.dec，此时 PreLoader / Loader 都还不是全局
    --   · Loader 是 main → PreLoader:load → require("loader.Loader") 才加载的
    --   · Loader.luac 文件末尾就执行 `InitTask:start(fun)`，而 InitTask 是
    --     该文件内的 **local**，外部完全够不到 —— 因此没有任何"Loader 就绪后、
    --     checkUpdate 之前"的运行时时机可供抢占。
    --   ⇒ 构建期改源码是唯一可靠做法。
    --
    -- 这里只做环境自检，便于 logcat 确认离线链路已就位。
    local cached = package.loaded and package.loaded["project.manifest"]
    print("OFFLINE| boot: 热更新已在构建期摘除（project.manifest 保留，IS_PUBLISH 将为 true）")
    if cached ~= nil then
        print("OFFLINE| boot: 注意 project.manifest 已被 require 缓存（异常）")
    end
    return true
end

return Offline
