#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
build_dev_apk.py —— 生成"瘦身开发包"，用于**快速迭代验证**（Lead 维护）

背景：完整包 926MB，每次改动都重打一遍太慢（要复制 ~800MB 图片资源）。
开发包只保留「启动到主界面」必需的部分，体积约 100-250MB，可以秒级重打。

保留：
  - 除以下排除项外的全部条目（AndroidManifest.xml / classes.dex / resources.arsc /
    lib/** / META-INF 之外的全部 · 以及 assets/src 明文脚本、assets/res/ui、assets/res/cfg …）
排除（体积大头，且不影响启动到主界面）：
  - assets/res/images/**      (~597MB  立绘/场景图)
  - assets/res/audio/**       (~96MB   音乐音效)
  - assets/res/video/**       (~20MB   过场动画)
  - assets/lngen/res/**       (~18MB   英文语言资源)
  - assets/lngtw/res/**       (~18MB   繁中语言资源)
  - assets/res/project.manifest, assets/res/version.manifest  (热更新清单，必须删)
  - META-INF/CERT.*, META-INF/MANIFEST.MF, META-INF/*.SF       (重签会重新生成)

引擎侧具体行为约定：
  · 脚本树来自 stage 目录（已换成明文 Lua + 已注入离线 boot 钩子）
  · 包内路径 `assets/...` 直接对应 stage 根，因为 stage 根就是 assets/

用法：
    python build_dev_apk.py [--out 输出.apk] [--stage 自定义stage目录]
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import time
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PROJECT = os.path.dirname(ROOT)

_APK_NEW = os.path.join(PROJECT, "新包_2.1.36.87091", "base.apk")
SRC_APK = _APK_NEW if os.path.isfile(_APK_NEW) else os.path.join(PROJECT, "诸神皇冠_2.1.36.83375.apk")
DEFAULT_STAGE = os.path.join(HERE, "stage")
KEYSTORE = os.path.join(HERE, "offline.keystore")
KS_PASS = os.environ.get("ZS_KS_PASS", "offline123")     # 仅测试签名用的占位口令，可自行覆盖
KS_ALIAS = os.environ.get("ZS_KS_ALIAS", "offline")

# 排除规则：相对 APK 根的路径前缀 / 精确名
EXCLUDE_PREFIXES = (
    # ⚠️ 2026-12-07 实证：删掉 res/images/** 后，**全新安装（无 data 目录）**首次启动
    #    会在登录场景建树时崩：`Warning: cc.Node:addChild argument 2 is invalid native
    #    object(nullptr)` → Layout::addChild(nullptr) → SIGSEGV(GLTThread)。
    #    全量包（带 images）同一台机器同一版本是正常进主界面的，所以缺的是某张
    #    res/images 里的贴图（精灵创建失败 → nil 被 addChild → 原生空指针）。
    #    迭代期必须保留 images；用 --strip-images 显式开启瘦身（已知会崩，仅供排查）。
    # "assets/res/images/",
    "assets/res/audio/",
    "assets/res/video/",
    "assets/lngen/res/",
    "assets/lngtw/res/",
)
# ⚠️ 排除前缀里的**白名单**：路径以这些结尾/等于的条目必须保留。
#    empty.png 是 UIHelper:change2EditBox（UIHelper.dec）写死的 EditBox 背景：
#        ccui.EditBox:create(size, 'images/unit_avatar/empty.png')
#    少了它 → Scale9Sprite 为 null → 原生空指针崩溃（真机实测 SIGSEGV）：
#        cocos2d::ui::EditBox::initWithSizeAndBackgroundSprite(...) +200
#    这是**瘦身开发包**独有的坑，正式包保留全部图片，不受影响。
KEEP_EXACT = (
    "assets/res/images/unit_avatar/empty.png",
)
# ⚠️ 必须**保留** assets/res/project.manifest 与 version.manifest！
#    理由（真机实证）：GameApp:loadBase（GameApp.dec:137-140）用
#        if isFileExist("project.manifest") then IS_PUBLISH = true end
#    而 loadJson（packages/moon/Global.dec:45-51）只有在 IS_PUBLISH 时才走
#        System.loadZipJson(file)   ← 原生，含 bnqstXXX 解密
#    否则走 getStringFromFile → 拿到密文 → cjson 解析失败：
#        "Expected value but found invalid token at character 1"
#    删掉 manifest 会把整条启动链打断。联网检查改由 Offline:boot() 摘掉。
EXCLUDE_EXACT = (
    "META-INF/MANIFEST.MF",
)
EXCLUDE_METAINF_RE = re.compile(r"^META-INF/.*\.(SF|RSA|DSA)$", re.IGNORECASE)


def log(m):
    print(m, flush=True)


def find_java_tools():
    """寻找 keytool / apksigner / zipalign。"""
    keytool = None
    for c in (
        r"C:\Program Files\Microsoft\jdk-25.0.2.10-hotspot\bin\keytool.exe",
        os.path.join(os.environ.get("JAVA_HOME", ""), "bin", "keytool.exe"),
    ):
        if c and os.path.isfile(c):
            keytool = c
            break
    if keytool is None:
        keytool = shutil.which("keytool")

    apksigner = shutil.which("apksigner")
    zipalign = shutil.which("zipalign")

    # 在常见 Android SDK 位置找 build-tools
    for base in (
        os.path.join(os.environ.get("LOCALAPPDATA", ""), "Android", "Sdk", "build-tools"),
        r"C:\Android\Sdk\build-tools",
        r"D:\Android\Sdk\build-tools",
    ):
        if not os.path.isdir(base):
            continue
        for ver in sorted(os.listdir(base), reverse=True):
            d = os.path.join(base, ver)
            a = os.path.join(d, "apksigner.bat")
            z = os.path.join(d, "zipalign.exe")
            if apksigner is None and os.path.isfile(a):
                apksigner = a
            if zipalign is None and os.path.isfile(z):
                zipalign = z
    return keytool, apksigner, zipalign


def repack(stage, out_apk):
    """流式重建 APK：原包逐条拷贝，Lua 用 stage 的明文版，排除掉体积大头。"""
    if not os.path.isfile(SRC_APK):
        raise SystemExit("找不到源 APK: %s" % SRC_APK)

    luac_replaced = 0
    kept = 0
    skipped = 0
    total_in = 0

    with zipfile.ZipFile(SRC_APK, "r") as zin, \
         zipfile.ZipFile(out_apk, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as zout:

        for info in zin.infolist():
            name = info.filename
            total_in += 1

            if name in EXCLUDE_EXACT or EXCLUDE_METAINF_RE.match(name):
                skipped += 1
                continue
            if any(name.startswith(p) for p in EXCLUDE_PREFIXES) and name not in KEEP_EXACT:
                skipped += 1
                continue

            data = None
            if name.endswith(".luac"):
                rel = name[len("assets/"):] if name.startswith("assets/") else name
                staged = os.path.join(stage, rel.replace("/", os.sep))
                if os.path.isfile(staged):
                    with open(staged, "rb") as f:
                        data = f.read()
                    luac_replaced += 1

            if data is None:
                data = zin.read(name)

            # resources.arsc 必须 STORED
            ct = zipfile.ZIP_STORED if name == "resources.arsc" else zipfile.ZIP_DEFLATED
            zi = zipfile.ZipInfo(name, date_time=info.date_time)
            zi.compress_type = ct
            zi.external_attr = info.external_attr
            zi.internal_attr = info.internal_attr
            zi.create_system = info.create_system
            zout.writestr(zi, data)
            kept += 1

        # 补齐 stage 里新增、原包没有的文件（离线服务端模块）
        existing = set(zin.namelist())
        added = 0
        for dirpath, _d, files in os.walk(stage):
            for fn in files:
                full = os.path.join(dirpath, fn)
                rel = os.path.relpath(full, stage).replace(os.sep, "/")
                apk_name = "assets/" + rel
                if apk_name in existing:
                    continue
                with open(full, "rb") as f:
                    data = f.read()
                zi = zipfile.ZipInfo(apk_name, date_time=time.localtime()[:6])
                zi.compress_type = zipfile.ZIP_DEFLATED
                zout.writestr(zi, data)
                added += 1

    log("      原包条目 %d → 保留 %d，排除 %d" % (total_in, kept, skipped))
    log("      Lua 明文替换 %d 个（期望 1013）" % luac_replaced)
    log("      新增离线模块 %d 个" % added)
    return luac_replaced, added


JAVA_CANDIDATES = (
    r"C:\Program Files\Microsoft\jdk-25.0.2.10-hotspot\bin\java.exe",
    r"C:\Program Files (x86)\Common Files\Oracle\Java\java8path\java.exe",
)
UBER_SIGNER = os.path.join(HERE, "tools", "uber-apk-signer-1.3.0.jar")


def find_java():
    for c in JAVA_CANDIDATES:
        if os.path.isfile(c):
            return c
    return shutil.which("java")


def sign(apk_path):
    """优先用 uber-apk-signer（自带 zipalign，v1+v2+v3），否则退回 apksigner。"""
    java = find_java()
    keytool, apksigner, zipalign = find_java_tools()
    log("      java      : %s" % java)
    log("      apksigner : %s" % apksigner)
    log("      zipalign  : %s" % zipalign)

    if not os.path.isfile(KEYSTORE):
        if not keytool:
            raise SystemExit("找不到 keytool，无法生成签名密钥")
        log("      生成调试 keystore ...")
        subprocess.run([
            keytool, "-genkeypair", "-v",
            "-keystore", KEYSTORE,
            "-alias", KS_ALIAS,
            "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000",
            "-storepass", KS_PASS, "-keypass", KS_PASS,
            "-dname", "CN=Offline, OU=Dev, O=Offline, L=CN, ST=CN, C=CN",
        ], check=True)

    # 首选 uber-apk-signer：一条命令完成 zipalign + 签名 + 校验
    if java and os.path.isfile(UBER_SIGNER):
        log("      使用 uber-apk-signer 签名（自带 zipalign，v1+v2+v3）...")
        r = subprocess.run([
            java, "-jar", UBER_SIGNER, "-a", apk_path,
            "--ks", KEYSTORE, "--ksAlias", KS_ALIAS,
            "--ksPass", KS_PASS, "--ksKeyPass", KS_PASS,
            "--allowResign", "--overwrite",
        ], capture_output=True, text=True)
        out = (r.stdout or "") + (r.stderr or "")
        ok = "signature verified" in out or "Successfully processed" in out
        for line in out.splitlines():
            if ("zipalign" in line or "sign success" in line or "signature verified" in line
                    or "Error" in line or "error" in line):
                log("        " + line.strip())
        if ok:
            log("      签名完成")
            return True
        log("      [警告] uber-apk-signer 未确认成功")
        return False

    # 退路：apksigner + zipalign
    if zipalign and os.path.isfile(zipalign):
        aligned = apk_path + ".aligned"
        subprocess.run([zipalign, "-f", "-p", "4", apk_path, aligned], check=True)
        os.replace(aligned, apk_path)
        log("      zipalign  完成")
    if not apksigner:
        log("      [警告] 没有 apksigner 也没有 uber-apk-signer，无法签名。")
        return False
    subprocess.run([
        apksigner, "sign",
        "--ks", KEYSTORE, "--ks-pass", "pass:" + KS_PASS,
        "--key-pass", "pass:" + KS_PASS, "--ks-key-alias", KS_ALIAS,
        apk_path,
    ], check=True)
    log("      签名完成")
    return True


def patch_client(stage):
    """离线版对客户端 Lua 的最小必要改动（幂等，重复构建不会叠加）。

    1) MapWnd:initData 末尾把视野定位到当前点。
       线上数据是「先开地图、后收到 MapPointsSC」，所以客户端不需要主动居中；
       离线把地图点放在登录阶段一次性下发，窗口打开时据点已经在了，
       不主动居中就会全部留在屏幕外（表现为「地图空白 / 只看到底图上的地名」）。
    """
    import io

    p = os.path.join(stage, "src", "app", "windows", "map", "MapWnd.luac")
    if not os.path.isfile(p):
        log("WARN 跳过客户端 patch（找不到 MapWnd.luac）: %s" % p)
        return 0

    # OFFLINE_CENTER_ENV=0 可关闭开图居中补丁（排查触摸问题用）
    import os as _os
    if _os.environ.get("OFFLINE_CENTER_ENV", "1") == "0":
        log("SKIP 开图居中补丁（OFFLINE_CENTER_ENV=0）")
        return 0

    s = io.open(p, encoding="utf-8").read()
    if "OFFLINE_PATCH_CENTER" in s:
        return 0

    anchor = "    self.pointView_:initData()\n"
    if anchor not in s:
        log("WARN 跳过客户端 patch（MapWnd 锚点不存在）")
        return 0

    inject = (anchor +
              "\n    -- OFFLINE_PATCH_CENTER：离线数据先到，开图时必须主动居中\n"
              "    -- ① 先主动发一次心跳：登录批次里的 MapPointsSC 往往早于 MapPart 就绪，\n"
              "    --    服务端在「LoginGameReq 之外的下一帧游戏请求」补发，这里把补发帧催出来。\n"
              "    if GameApp.controller_ and GameApp.controller_.HeartBeat then\n"
              "        pcall(function() GameApp.controller_:HeartBeat(0) end)\n"
              "    end\n"
              "    -- ② 只排一次定时器（20 tick × 0.2s），自己结束后 unschedule；\n"
              "    --    【踩过的坑】scheduleScriptFunc 的第三个参数 false 表示「不暂停」，\n"
              "    --    不是「只跑一次」。递归再排会指数爆炸（实测 try 冲到 130+ 还在涨）。\n"
              "    local wnd = self\n"
              "    local ticks = 0\n"
              "    local sched = cc.Director:getInstance():getScheduler()\n"
              "    local entry\n"
              "    entry = sched:scheduleScriptFunc(function()\n"
              "        ticks = ticks + 1\n"
              "        local mp = GameApp.user_:getCom(ComponentID.MapPart)\n"
              "        local npt = 0\n"
              "        for _ in pairs((mp and mp:getAllPoints()) or {}) do npt = npt + 1 end\n"
              "        pcall(function() MapWndNavigator.moveToCurrPoint(wnd, true) end)\n"
              "        if ticks == 1 then\n"
              "            -- PTDBG：把每个据点的按钮世界坐标打出来，换算成手机像素用\n"
              "            --   screen_x = world_x * 2, screen_y = (1280 - world_y) * 2（720x1280 设计分辨率）\n"
              "            local pv = wnd.pointView_\n"
              "            local shown = 0\n"
              "            for pid, _ in pairs((mp and mp:getAllPoints()) or {}) do\n"
              "                local cfg = MapConfig:getPoint(USER_CUR_MAPID, pid)\n"
              "                if cfg then\n"
              "                    local btn = pv:getTriggerChildByResId(cfg)\n"
              "                    if btn and btn.getParent then\n"
              "                        local bx, by = btn:getPosition()\n"
              "                        local wp = btn:getParent():convertToWorldSpace(cc.p(bx, by))\n"
              "                        local wx, wy = wp.x, wp.y\n"
              "                        print(string.format('PTDBG id=%s res=%s w=%.0f,%.0f screen=%.0f,%.0f',\n"
              "                            tostring(pid), tostring(cfg.resID), wx, wy, wx * 2, (1280 - wy) * 2)\n"
              "                            .. string.format(' ctype=%s', tostring((mp:getMapPointInfo(USER_CUR_MAPID, pid) or {}).triggerId)))\n"
              "                        shown = shown + 1\n"
              "                        if shown >= 40 then break end\n"
              "                    end\n"
              "                end\n"
              "            end\n"
              "        end\n"
            "        if ticks == 1 or npt == 0 or ticks % 5 == 0 then\n"
              "            print(string.format('MAPCENTER tick=%d curPoint=%s npt=%d', ticks,\n"
              "                tostring(mp and mp:getCurPointID()), npt))\n"
              "        end\n"
              "        if npt > 0 or ticks >= 20 then\n"
              "            pcall(function() sched:unscheduleScriptEntry(entry) end)\n"
              "        end\n"
              "    end, 0.2, false)\n")
    s = s.replace(anchor, inject, 1)
    io.open(p, "w", encoding="utf-8", newline="\n").write(s)
    log("patch : MapWnd 开图居中当前点")
    return 1


def patch_map_touch(stage):
    """把地图据点层提到 MapWnd 触摸层之上（离线必需）。

    【问题】2.1.36 的 MapWndBinder.createUI 先建据点（content_ 的 mapTop），
        后建 touchLayer_（cc.Layer + onTouch(fn, true, true)，swallow=true），
        MapWndNavigator.onTouch 在 began 直接 return true。
        结果：据点按钮永远收不到点击（真机实测点任何据点都无 3006/1000 包，
        而同窗口的休息/邮件按钮正常）。
    【修法】把 content_ 下的 mapTop 节点卸下再挂回去 —— 同一父节点下后添加的在上，
        触摸分发按相反顺序命中，据点按钮就先于 touchLayer_ 拿到点击。
    【踩过的坑】wnd.pointView_ 是纯 Lua 表（MapPointsView 实例），不是节点，
        在它身上 :retain / :setLocalZOrder 都是 nil（两次实测报错）。
    """
    import io as _io

    p = os.path.join(stage, "src", "app", "windows", "map", "MapWndBinder.luac")
    if not os.path.isfile(p):
        log("WARN 跳过地图触摸补丁（找不到 MapWndBinder.luac）")
        return 0

    s = _io.open(p, encoding="utf-8").read()
    if "OFFLINE_PATCH_MAPTOUCH" in s:
        return 0

    anchor = "    end , true, true)\n"
    if anchor not in s:
        log("WARN 跳过地图触摸补丁（触摸层锚点不存在）")
        return 0

    inject = (anchor +
              "\n    -- OFFLINE_PATCH_MAPTOUCH：据点层必须压在 touchLayer_ 之上，否则点击全被吞\n"
              "    do\n"
              "        local mapTopNode = wnd.content_ and wnd.content_:getChildByName('mapTop')\n"
              "        if mapTopNode then\n"
              "            mapTopNode:removeFromParent()\n"
              "            mapTopNode:addTo(wnd.content_)\n"
              "            print('OFFLINE| 据点层已重挂到触摸层之上')\n"
              "        else\n"
              "            print('OFFLINE| WARN 没找到 mapTop，触摸补丁未生效')\n"
              "        end\n"
              "    end\n")
    s = s.replace(anchor, inject, 1)
    _io.open(p, "w", encoding="utf-8", newline="\n").write(s)
    log("patch : MapWndBinder 据点层重挂到触摸层之上")
    return 1


def patch_city_debug(stage):
    """临时调试：把城市建筑按钮的世界坐标/命中框打出来（排 CityWnd 里点不动的问题）。"""
    import io as _io

    p = os.path.join(stage, "src", "app", "windows", "city", "CityWnd.luac")
    if not os.path.isfile(p):
        log("WARN 跳过城市调试补丁（找不到 CityWnd.luac）")
        return 0
    s = _io.open(p, encoding="utf-8").read()
    if "OFFLINE_CITYDBG" in s:
        return 0
    anchor2 = "function CityWnd:onBuilding(type,info)\n"
    if anchor2 in s and "OFFLINE_CITYDBG_ONBUILD" not in s:
        s = s.replace(anchor2, anchor2 +
            "    -- OFFLINE_CITYDBG_ONBUILD：确认按钮回调到底有没有被触发\n"
            "    print(string.format('CITYDBG onBuilding type=%s city=%s', tostring(type), tostring(self.cityID_)))\n", 1)
    anchor = "                item:setVisible(self:isShowBuilding(build.id, curEntry))\n"
    if anchor not in s:
        log("WARN 跳过城市调试补丁（锚点不存在）")
        return 0
    inject = (anchor +
              "                -- OFFLINE_CITYDBG：排查城市建筑按钮点不动\n"
              "                do\n"
              "                    local b = item:getChildByName('button')\n"
              "                    if b and b.addTouchEventListener then\n"
              "                        -- 探针：先确认这个按钮到底收不收得到触摸事件\n"
              "                        b:addTouchEventListener(function(sender, evt)\n"
              "                            print(string.format('BTNTOUCH %s evt=%s', tostring(build.id), tostring(evt)))\n"
              "                        end)\n"
              "                    end\n"
              "                    if b then\n"
              "                        pcall(function()\n"
              "                            local pa = b:getParent():convertToWorldSpace(cc.p(b:getPosition()))\n"
              "                            local sz = b:getContentSize()\n"
              "                            print(string.format('CITYDBG build=%s scr=%.0f,%.0f size=%.0fx%.0f vis=%s',\n"
              "                                tostring(build.id), pa.x * 2, (1280 - pa.y) * 2,\n"
              "                                sz.width, sz.height, tostring(item:isVisible())))\n"
              "                        end)\n"
              "                    end\n"
              "                end\n")
    s = s.replace(anchor, inject, 1)
    _io.open(p, "w", encoding="utf-8", newline="\n").write(s)
    log("patch : CityWnd 建筑按钮坐标调试")
    return 1


def patch_city_click(stage):
    """城市建筑按钮兜底命中层。

    【问题】CityWnd 的建筑列表 `buildings_` 是 ScrollView，实测其子按钮（武器商店等）
        点击事件完全不触发：AB 两套坐标都点不到，onBuilding 也不打印；
        同窗口的 closeBtn_ 点击正常。
    【修法】在 CityWnd 顶层加一个透明 Layer + registerScriptTouchHandler，
        自己把触点换算进 buildings_ 坐标做矩形命中，命中就直接调 self:onBuilding(name)。
        不命中返回 false，不影响其它控件（关闭按钮照旧工作）。
    """
    import io as _io

    p = os.path.join(stage, "src", "app", "windows", "city", "CityWnd.luac")
    if not os.path.isfile(p):
        log("WARN 跳过城市点击补丁（找不到 CityWnd.luac）")
        return 0
    s = _io.open(p, encoding="utf-8").read()
    if "OFFLINE_CITYCLICK" in s:
        return 0
    anchor = "    ACTION_EVENT_DISPATCHER:sendEvent(EventID.WINDOWS_SHOW,self.id_)\n"
    if anchor not in s:
        log("WARN 跳过城市点击补丁（锚点不存在）")
        return 0
    inject = (anchor +
              "    -- OFFLINE_CITYCLICK：ScrollView 吞点击，兜底做矩形命中\n"
              "    if not self.offlineTouch_ and self.buildings_ then\n"
              "        local layer = cc.Layer:create()\n"
              "        local function hitTest(x, y)\n"
              "            local kids = self.buildings_:getChildren()\n"
              "            for i = 1, #kids do\n"
              "                local item = kids[i]\n"
              "                local btn = item.getChildByName and item:getChildByName('button')\n"
              "                if btn and item:isVisible() then\n"
              "                    local lp = btn:getParent():convertToNodeSpace(cc.p(x, y))\n"
              "                    local bb = btn:getBoundingBox()\n"
              "                    if cc.rectContainsPoint(bb, lp) then\n"
              "                        return item:getName()\n"
              "                    end\n"
              "                end\n"
              "            end\n"
              "            return nil\n"
              "        end\n"
              "        local function onTouch(event, x, y)\n"
              "            if event ~= 'ended' then return false end\n"
              "            -- CITYCLICKDBG：把触点和每个按钮的框都打出来\n"
              "            do\n"
              "                local kids = self.buildings_:getChildren()\n"
              "                for i = 1, #kids do\n"
              "                    local item = kids[i]\n"
              "                    local btn = item.getChildByName and item:getChildByName('button')\n"
              "                    if btn then\n"
              "                        local lp = btn:getParent():convertToNodeSpace(cc.p(x, y))\n"
              "                        local bb = btn:getBoundingBox()\n"
              "                        print(string.format('CITYCLICKDBG %s touch=%.0f,%.0f lp=%.0f,%.0f bb=%.0f,%.0f,%.0fx%.0f vis=%s',\n"
              "                            tostring(item:getName()), x, y, lp.x, lp.y,\n"
              "                            bb.x, bb.y, bb.width, bb.height, tostring(item:isVisible())))\n"
              "                    end\n"
              "                end\n"
              "            end\n"
              "            local name = hitTest(x, y)\n"
              "            if name then\n"
              "                print('CITYCLICK onBuilding ' .. tostring(name))\n"
              "                self:onBuilding(name, self.cityInfo_ and self.cityInfo_[name] or nil)\n"
              "                return true\n"
              "            end\n"
              "            return false\n"
              "        end\n"
              "        layer:registerScriptTouchHandler(onTouch, false, -200, false)\n"
              "        layer:setTouchEnabled(true)\n"
              "        if self.panel_ and self.panel_.addChild then\n"
              "            self.panel_:addChild(layer, 999)\n"
              "        else\n"
              "            print('CITYCLICK WARN 没有 panel_，兜底层未挂载')\n"
              "        end\n"
              "        self.offlineTouch_ = layer\n"
              "    end\n"
              "    -- OFFLINE_CITYPOS：布局完成后再打真实世界坐标（addChild 当时是旧位置）\n"
              "    do\n"
              "        local wnd = self\n"
              "        local sched = cc.Director:getInstance():getScheduler()\n"
              "        sched:scheduleScriptFunc(function()\n"
              "            local kids = wnd.buildings_ and wnd.buildings_:getChildren() or {}\n"
              "            for i = 1, #kids do\n"
              "                local item = kids[i]\n"
              "                local btn = item.getChildByName and item:getChildByName('button')\n"
              "                if btn then\n"
              "                    local pa = btn:getParent():convertToWorldSpace(cc.p(btn:getPosition()))\n"
              "                    local sz = btn:getContentSize()\n"
              "                    print(string.format('CITYPOS %s scr=%.0f,%.0f size=%.0fx%.0f', tostring(item:getName()),\n"
              "                        pa.x * 2, (1280 - pa.y) * 2, sz.width, sz.height))\n"
              "                end\n"
              "            end\n"
              "        end, 0.5, false)\n"
              "    end\n")
    s = s.replace(anchor, inject, 1)
    _io.open(p, "w", encoding="utf-8", newline="\n").write(s)
    log("patch : CityWnd 顶层矩形命中层")
    return 1



def patch_shop_debug(stage):
    import io as _io
    """临时：打印 ShopEquipList 里 equipInfo 的真实内容，定位货架 NULL 的原因。"""
    path = os.path.join(stage, 'src/app/windows/city/ShopEquipList.luac')
    if not os.path.isfile(path):
        log('      [warn] 找不到 ShopEquipList.luac，跳过商店调试')
        return
    src = _io.open(path, encoding='utf-8').read()
    if src is None:
        log('      [warn] 找不到 ShopEquipList.luac，跳过商店调试')
        return
    anchor = "    local equipInfo = EquipmentConfig:get(info.goodsid)\n"
    if anchor not in src:
        log('      [warn] ShopEquipList 锚点未命中')
        return
    if 'SHOPDBG' in src:
        return
    inject = anchor + (
        "    do\n"
        "        local t = type(equipInfo)\n"
        "        local nm = 'nil'\n"
        "        if t == 'table' then nm = tostring(equipInfo.name) end\n"
        "        print('SHOPDBG goodsid=' .. tostring(info.goodsid) .. ' prize=' .. tostring(info.prize)\n"
        "            .. ' equipType=' .. t .. ' name=' .. nm)\n"
        "    end\n"
    )
    _io.open(path, 'w', encoding='utf-8', newline='\n').write(src.replace(anchor, inject, 1))
    log('      ShopEquipList: 已注入 SHOPDBG')


def patch_battle_debug(stage):
    """临时：定位「进入战斗」点不动 —— 打印 onBattle 的提前返回点与 callback 是否存在。"""
    import io as _io
    path = os.path.join(stage, 'src/app/windows/map/BattleInformWnd.luac')
    if not os.path.isfile(path):
        log('      [warn] 找不到 BattleInformWnd.luac，跳过战斗调试')
        return
    src = _io.open(path, encoding='utf-8').read()
    if 'BATTLEDBG' in src:
        return
    a1 = "function M:onBattle()\n"
    if a1 not in src:
        log('      [warn] BattleInformWnd:onBattle 锚点未命中')
        return
    inject = (a1 +
        "    do\n"
        "        local tp = GameApp.user_:getCom(ComponentID.TaskPart)\n"
        "        local dp = GameApp.user_:getCom(ComponentID.DataPart)\n"
        "        print('BATTLEDBG onBattle cb=' .. tostring(self.data_ and self.data_.callback ~= nil)\n"
        "            .. ' isEndTask2=' .. tostring(tp and tp:isEndTask2())\n"
        "            .. ' stamina=' .. tostring(dp and dp:getValue(DataPropID.DATA_DAILY_LEFT_MONTH_U_D))\n"
        "            .. ' canBuy=' .. tostring(self:canBuyExpMultiple()))\n"
        "    end\n")
    src = src.replace(a1, inject, 1)
    a2 = "function M:onClickMapPoint(mapPoint, isGray, closeWaitWnd)\n"
    p2 = os.path.join(stage, 'src/app/windows/map/MapPointsView.luac')
    s2 = _io.open(p2, encoding='utf-8').read()
    if a2 in s2 and 'BATTLEDBG' not in s2:
        inj2 = (a2 +
            "    do\n"
            "        local mp = GameApp.user_:getCom(ComponentID.MapPart)\n"
            "        print('BATTLEDBG onClickMapPoint id=' .. tostring(mapPoint.id)\n"
            "            .. ' cur=' .. tostring(mp:getCurPointID())\n"
            "            .. ' canMove=' .. tostring(mp:canMove(mapPoint, isGray)))\n"
            "    end\n")
        s2 = s2.replace(a2, inj2, 1)
        _io.open(p2, 'w', encoding='utf-8', newline='\n').write(s2)
        log('      MapPointsView: 已注入 BATTLEDBG')
    _io.open(path, 'w', encoding='utf-8', newline='\n').write(src)
    log('      BattleInformWnd: 已注入 BATTLEDBG')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(HERE, "dev", "诸神皇冠_开发包.apk"))
    ap.add_argument("--stage", default=DEFAULT_STAGE)
    ap.add_argument("--no-sign", action="store_true")
    ap.add_argument("--no-stage", action="store_true",
                    help="跳过 build_stage.py 同步（默认先同步，否则改了客户端补丁不会进包）")
    args = ap.parse_args()

    if not args.no_stage:
        import subprocess
        log("== 先同步 stage（客户端补丁 → stage） ==")
        r = subprocess.run([sys.executable, os.path.join(HERE, "build_stage.py")],
                           capture_output=True, text=True, encoding="utf-8", errors="replace")
        for line in (r.stdout or "").splitlines()[-6:]:
            log("  " + line)
        if r.returncode != 0:
            log((r.stderr or "")[-800:])
            raise SystemExit("build_stage.py 失败，终止构建")

    if not os.path.isdir(args.stage):
        raise SystemExit("stage 不存在，先跑 build_stage.py: %s" % args.stage)

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    if os.path.isfile(args.out):
        os.remove(args.out)

    log("== 构建瘦身开发包 ==")
    log("源包 : %s" % SRC_APK)
    log("stage: %s" % args.stage)
    log("输出 : %s" % args.out)
    log("")

    t0 = time.time()
    patch_client(args.stage)
    patch_map_touch(args.stage)
    patch_shop_debug(args.stage)
    patch_battle_debug(args.stage)
    # patch_city_debug / patch_city_click 已停用：
    #   实测城市按钮原生点击正常，之前的「点不动」是坐标换算错误导致的误判；
    #   兜底层 swallow=false 会与原生 click 同时触发，造成重复开窗。
    #   需要排查触摸时再临时打开。
    luac, added = repack(args.stage, args.out)
    log("      重建耗时 %.1fs，未签名大小 %.1f MB"
        % (time.time() - t0, os.path.getsize(args.out) / 1048576.0))

    ok = True
    if not args.no_sign:
        ok = sign(args.out)

    log("")
    log("== 完成 ==")
    log("APK   : %s" % args.out)
    log("大小  : %.1f MB" % (os.path.getsize(args.out) / 1048576.0))
    log("签名  : %s" % ("OK" if ok else "未签名/失败"))
    log("Lua   : %d 个已换明文" % luac)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
