-- logic-achievement.lua —— 成就(7002) + 爵位称号(3007/1005,3001/1160) 离线闭环单测
-- 运行：测试/logic-run.ps1 -File logic-achievement.lua  或 luajit 直接运行（不读写真实存档）

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local thing = require "logic.thing"
local ach = require "logic.achievement"

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1 else fail = fail + 1; print("  FAIL: " .. tostring(msg)) end
end
local function eq(actual, expected, msg)
    ok(actual == expected, msg .. " (expected=" .. tostring(expected) .. ", actual=" .. tostring(actual) .. ")")
end
local function newCtx(store)
    local ctx = { role="game", store=store, frames={}, dirty=0 }
    ctx.respond = function(cmdID, subID, msg)
        ctx.frames[#ctx.frames+1] = { cmd=cmdID, sub=subID, msg=msg }
    end
    ctx.parse = function() return nil end
    ctx.store_dirty = function() ctx.dirty = ctx.dirty + 1 end
    return ctx
end
local function last(ctx) return ctx.frames[#ctx.frames] end
local function framesOf(ctx, cmd, sub)
    local out = {}
    for _,f in ipairs(ctx.frames) do if f.cmd==cmd and f.sub==sub then out[#out+1]=f end end
    return out
end
local function encodes(ctx)
    for i,f in ipairs(ctx.frames) do
        local good, out = pcall(pbwrap.encode, f.msg)
        ok(good and type(out)=="string" and #out>0, "frame "..i.." cmd="..tostring(f.cmd).." sub="..tostring(f.sub).." encodes")
        if not good then print("    encode error: "..tostring(out)) end
    end
end
local function roundtrip(store)
    local t = Store.decode(Store.encode(store))
    local function restore(v)
        if type(v) ~= "table" then return v end
        local todo = {}
        for k, x in pairs(v) do
            restore(x)
            if type(k) == "string" and k:match("^%d+$") then todo[#todo+1] = k end
        end
        for _, k in ipairs(todo) do v[tonumber(k)] = v[k]; v[k] = nil end
        return v
    end
    return restore(t)
end
local function snap(store)
    return Store.encode({ achievement=store.achievement, titles=store.titles })
end
local function newStore()
    local s = Store.newGame()
    s.actors = {
        [101] = { uid=101, name="A", props={ [155]=0, [5]=60 } },
        [102] = { uid=102, name="B", props={ [155]=0, [5]=1 } },
    }
    return s
end
local ACH=7002
local function hasKV(msg, key, value)
    for _,kv in ipairs(msg.goals) do if kv.key==key and kv.value==value then return true end end
    return false
end

print("[1] 首次 PartSC / UpdateSC shape 与惰性 ensure")
do
    local s = newStore(); local ctx = newCtx(s)
    local st = ach.ensure(s)
    eq(#st.goals, 20, "all 20 goals materialized")
    eq(st.goals[1].id, 1001, "first goal id")
    eq(st.goals[20].id, 4005, "last goal id")
    eq(st.curGoal, 0, "no active goal initially")
    eq(st.goalPoint, 0, "no points initially")
    eq(#st.curTargets, 0, "no targets initially")
    local sc = ach.buildPartSC(s)
    eq(sc.achievement.curGoal, 0, "required nested achievement")
    eq(#sc.achievement.goals, 20, "20 KeyValue rows")
    ok(hasKV(sc.achievement,1001,0) and hasKV(sc.achievement,4005,0), "goals are real ids with zero status, not claimed")
    local enc = pbwrap.encode(sc); ok(#enc>40, "AchievementPartSC encodes")
    -- onEnter(ctx) 为首个登录惰性推送；不伪造完成
    local ret = ach.onEnter(ctx)
    ok(ret == s.achievement, "onEnter returns state")
    eq(#ctx.frames, 1, "onEnter emits one frame")
    eq(last(ctx).cmd, ACH, "Part cmd 7002")
    eq(last(ctx).sub, 1000, "Part sub 1000")
    eq(last(ctx).msg.achievement.curTargets ~= nil, true, "curTargets present")
    eq(#ctx.frames[1].msg.achievement.finishedGoals, 0, "finishedGoals empty initial")
    encodes(ctx)
    local dirty0=ctx.dirty
    ach.onEnter(ctx); eq(#ctx.frames, 2, "second onEnter re-pushes snapshot only")
    eq(ctx.dirty, dirty0, "snapshot push does not dirty store")
    ok(ach.onEnter(s) == s.achievement, "onEnter(store) safe")
    ok(ach.onEnter(nil) == nil, "onEnter(nil) safe")
end

print("[2] Start 合法 / 非法与首请求先初始化")
do
    local s = newStore(); local ctx = newCtx(s); local st = ach.ensure(s)
    local good, why = ach.achStartReq(ctx, {goal=1002})
    eq(good, false, "goal 1002 locked before prerequisite 1001 finished")
    eq(why, "previous_goal_locked", "lock reason")
    eq(#framesOf(ctx,ACH,1000), 1, "first relevant request lazily sends PartSC init")
    eq(ctx.frames[1].sub, 1000, "PartSC precedes error response")
    eq(st.goals[2].status, 0, "locked goal status unchanged")
    eq(ctx.frames[2].msg.errCode, 2, "StartSC non-OK error code")
    eq(ctx.dirty, 0, "invalid start does not dirty")

    ctx.frames = {}
    local okStart, startWhy = ach.achStartReq(ctx, {goal=1001})
    eq(okStart, true, "goal 1001 legal start")
    eq(startWhy, "active", "still active with zero progress")
    eq(st.goals[1].status, 1, "START status=1")
    eq(st.curGoal, 1001, "curGoal=1001")
    eq(st.curGoalMonth, 25, "curGoalMonth from user.worldTime")
    eq(ctx.dirty, 1, "legal start dirties once")
    eq(#ctx.frames, 2, "StartSC + UpdateSC")
    eq(ctx.frames[1].sub, 1002, "StartSC 1002 primary first")
    eq(ctx.frames[1].msg.goal, 1001, "StartSC goal")
    eq(ctx.frames[1].msg.errCode, 1, "StartSC eErrOK=1")
    eq(ctx.frames[2].sub, 1003, "UpdateSC follows")
    eq(ctx.frames[2].msg.achievement.curGoal, 1001, "Update nested curGoal")
    eq(#ctx.frames[2].msg.achievement.curTargets, 3, "Update has 3 targets")
    local t1=ctx.frames[2].msg.achievement.curTargets[1]
    eq(t1.id,10011,"target1 real id"); eq(t1.value,0,"target1 initial value"); eq(t1.targetValue,15,"target1 real tv")
    eq(t1.status,0,"target1 status")
    encodes(ctx)

    local before = snap(s); local dirty0 = ctx.dirty
    local a, r = ach.achStartReq(ctx,{goal=1001}); eq(a,false,"cannot restart active"); eq(r,"already_active","active reason")
    local b, r2 = ach.achStartReq(ctx,{goal=9999}); eq(b,false,"unknown goal rejected"); eq(r2,"bad_goal","bad goal reason")
    local c, r3 = ach.achStartReq(ctx,nil); eq(c,false,"nil req rejected"); eq(r3,"bad_goal","nil reason")
    eq(last(ctx).msg.errCode,2,"invalid response errCode=2"); eq(#ctx.frames,5,"one StartSC per invalid request")
    eq(snap(s),before,"illegal Starts do not change persisted state"); eq(ctx.dirty,dirty0,"illegal Starts do not dirty")
end

print("[3] 进度真实更新、目标状态机、持久化")
do
    local s=newStore(); local ctx=newCtx(s); local st=ach.ensure(s)
    ach.onEnter(ctx); ctx.frames={}
    ok(ach.achStartReq(ctx,{goal=1001}),"start 1001 for progress")
    eq(ach.recordEvent(s,99999,1),false,"unknown event rejected")
    eq(ach.recordEvent(s,10011,0),false,"zero delta rejected")
    eq(ach.recordEvent(s,"junk",5),false,"non target key rejected")
    eq(ach.recordEvent(s,10011,10),true,"real target event accepted")
    eq(st.curGoal,1001,"still active 10/15"); eq(#st.curTargets,3,"target rows retained")
    eq(st.curTargets[1].value,10,"progress persisted in state"); eq(st.curTargets[1].status,0,"not yet reach 15")
    eq(ach.recordEvent(s,10011,50),true,"over-credit accepted but capped")
    -- M.refresh caps rows; raw counter exists, UI/cursor value must not exceed target
    ach.refresh(s); eq(st.curTargets[1].value,15,"display value capped at targetValue"); eq(st.curTargets[1].status,1,"target1 reached")
    eq(st.goals[1].status,1,"goal still active until all targets")
    ach.recordEvent(s,10012,4)
    -- 10013 派生：主战队先放 5 个高级职业，再补到 6 个
    s.actorGroups = { [0] = { name = "队伍", actors = { 100, 101, 102, 103, 104 } } }
    for uid = 100, 104 do
        s.actors[uid] = { uid = uid, name = "Adv" .. uid, props = { [C.prop.CREATURE_PROP_OCCUP] = 111 } }
    end
    ach.sync(s)
    eq(st.goals[1].status,1,"two of three targets insufficient"); eq(st.curGoal,1001,"still active")
    s.actorGroups[0].actors[6] = 105
    s.actors[105] = { uid = 105, name = "Adv105", props = { [C.prop.CREATURE_PROP_OCCUP] = 111 } }
    ach.sync(s)
    eq(st.goals[1].status,2,"all targets -> FINISHED(status2)")
    eq(st.curGoal,0,"curGoal cleared at finish"); eq(#st.finishedGoals,1,"finishedGoals has one"); eq(st.finishedGoals[1],1001,"finished id")
    eq(st.goalPoint,0,"finish alone grants no points before claim")
    local blob=Store.encode(s)
    local restored=roundtrip(s)
    local rst=ach.ensure(restored)
    eq(rst.goals[1].status,2,"JSON roundtrip keeps FINISHED")
    eq(rst.curGoal,0,"JSON roundtrip curGoal")
    local rs=ach.buildPartSC(restored)
    eq(#rs.achievement.finishedGoals,1,"restored snapshot unclaimed list"); eq(rs.achievement.finishedGoals[1],1001,"unclaimed id persists")
    -- 已完成目标可解锁同类下一个，但不能重复 Start
    local again, why=ach.achStartReq(ctx,{goal=1001}); eq(again,false,"finished cannot restart"); eq(why,"not_available","status guard")
    local nextOk, nextWhy=ach.achStartReq(ctx,{goal=1002}); eq(nextOk,true,"next same-group goal startable after finish"); eq(nextWhy,"active","next active")
    eq(st.finishedGoals[1],1001,"previous unclaimed stays claimable while next active")
    encodes(ctx)
end

print("[4] Take 幂等发奖 / 扣费收敛 / 全帧可编码")
do
    local s=newStore(); local ctx=newCtx(s); local st=ach.ensure(s)
    ach.onEnter(ctx); ctx.frames={}
    ach.achStartReq(ctx,{goal=1001})
    local okTake0,why0=ach.achTakeReq(ctx,{goal=1001})
    eq(okTake0,false,"cannot claim active unfinished"); eq(why0,"not_claimable","reason")
    eq(#framesOf(ctx,ACH,1001),0,"invalid Take never sends TakeSC success frame"); eq(ctx.dirty,1,"invalid take no dirty before valid")
    ach.recordEvent(s,10011,15); ach.recordEvent(s,10012,4)
    -- 10013 改为队伍状态派生：主战队 6 个高级职业
    s.actorGroups = { [0] = { name = "队伍", actors = { 100, 101, 102, 103, 104, 105 } } }
    for uid = 100, 105 do
        s.actors[uid] = { uid = uid, name = "Adv" .. uid, props = { [C.prop.CREATURE_PROP_OCCUP] = 111 } }
    end
    ach.sync(s)
    ctx.frames={}
    local user=s.user; thing.ensureUser(s)
    eq(user.silver,50000,"silver before claim"); eq(user.crystal,500,"crystal before claim")
    local goods0=0; for _ in pairs(s.things or {}) do goods0=goods0+1 end
    local beforeDirty=ctx.dirty
    local okTake=ach.achTakeReq(ctx,{goal=1001})
    eq(okTake,true,"legal Take succeeds")
    eq(ctx.dirty,beforeDirty+1,"Take dirties once")
    eq(st.goals[1].status,3,"RECEIVED status3"); eq(st.goalPoint,10,"one claim adds 10 points"); eq(#st.finishedGoals,0,"unclaimed removed")
    eq(user.silver,53000,"real silver reward +3000"); eq(user.crystal,520,"real crystal reward +20")
    eq(user.props[245],53000,"silver prop updated"); eq(user.props[247],520,"crystal prop updated")
    local goodsN=0; for _ in pairs(s.things or {}) do goodsN=goodsN+1 end
    eq(goodsN,goods0+1,"real goods reward stored once")
    eq(ctx.frames[1].cmd,ACH,"primary first"); eq(ctx.frames[1].sub,1001,"TakeSC primary first"); eq(ctx.frames[1].msg.goal,1001,"TakeSC goal")
    eq(ctx.frames[2].sub,1003,"UpdateSC after TakeSC"); eq(ctx.frames[2].msg.achievement.goalPoint,10,"Update carries new points")
    local brushs=framesOf(ctx,C.cmd.THING,C.pb.Thing.eBrushPropsSC or 1067); eq(#brushs,1,"BrushProps reward currency")
    eq(brushs[1].msg.propID[1],245,"silver prop id in repeated"); eq(brushs[1].msg.propID[2],247,"crystal prop id")
    eq(brushs[1].msg.intValue[1],53000,"brush silver value"); eq(brushs[1].msg.intValue[2],520,"brush crystal value")
    local gcFrames={}
    for _,f in ipairs(ctx.frames) do if f.cmd==C.cmd.THING and f.msg and f.msg.goodsId~=nil then gcFrames[#gcFrames+1]=f end end
    eq(#gcFrames,1,"one CreateGoodsSC reward")
    local gc=gcFrames[1].msg
    eq(gc.goodsId,5,"real loot goods id"); eq(gc.num,1,"real loot goods count")
    local addN=0; for _,f in ipairs(ctx.frames) do if f.cmd==C.cmd.THING and f.msg and f.msg.items~=nil then addN=addN+1 end end
    eq(addN,1,"one PackageAddItemSC")
    encodes(ctx)
    -- 第二次及并发式重放：不再发奖，不再扣任何东西
    local before=snap(s); local money=user.silver; local cry=user.crystal; local dirty=ctx.dirty; local nGoods=goodsN
    ctx.frames={}
    local again, why=ach.achTakeReq(ctx,{goal=1001})
    eq(again,false,"duplicate Take rejected"); eq(why,"not_claimable","already received reason")
    eq(#ctx.frames,1,"duplicate only current snapshot"); eq(ctx.frames[1].sub,1003,"Update only, no fake TakeSC")
    eq(user.silver,money,"no double silver"); eq(user.crystal,cry,"no double crystal"); eq(ctx.dirty,dirty,"no dirty duplicate")
    for _ in pairs(s.things or {}) do nGoods=nGoods-1 end
    eq(nGoods,0,"no duplicate goods")
    eq(snap(s),before,"duplicate Take state identical")
    local invalid, r=ach.achTakeReq(ctx,{goal=9999}); eq(invalid,false,"unknown Take rejected"); eq(r,"not_claimable","invalid take")
    eq(#framesOf(ctx,ACH,1001),0,"invalid takes no success"); encodes(ctx)
    -- 持久化：奖励后的余额/状态保存后再加载，不重置、不再次发奖
    local copy=roundtrip(s); local cst=ach.ensure(copy)
    eq(cst.goals[1].status,3,"claimed state persists"); eq(cst.goalPoint,10,"point persists")
    local cuser=thing.ensureUser(copy); eq(cuser.silver,53000,"rewarded silver persists"); eq(cuser.crystal,520,"rewarded crystal persists")
    local cctx=newCtx(copy); local cok=ach.achTakeReq(cctx,{goal=1001}); eq(cok,false,"after reload still cannot re-claim")
end

print("[5] 全部真实配置与奖励表质量 / SC 编码")
do
    local s=newStore(); local st=ach.ensure(s)
    local seen={}
    for _,row in ipairs(ach.GOALS) do
        ok(not seen[row[1]],"goal id unique "..row[1]); seen[row[1]]=true
        ok(row[2]>=1 and row[2]<=4,"goal type 1..4")
        eq(#row[5],3,"each real goal has 3 targets")
        ok(row[4]>=91001 and row[4]<=94005,"real loot group id")
        ok(ach.REWARDS[row[4]]~=nil,"real reward group present")
        for _,t in ipairs(row[5]) do ok(t[1]>=10000 and t[2]>0 and type(t[3])=="string","target shape "..tostring(t[1])) end
    end
    eq(#ach.GOALS,20,"twenty real config goals")
    local ctx=newCtx(s)
    -- 模拟每类都有值的快照，仅用于保证全部 KeyValue/Target 行可编码
    for i,g in ipairs(st.goals) do g.status=i%4 end
    st.curGoal=4005; st.curGoalMonth=25; st.goalPoint=10
    st.curTargets={{id=40051,status=1,value=3,targetValue=3},{id=40052,status=0,value=1,targetValue=8},{id=40053,status=0,value=99,targetValue=100}}
    st.finishedGoals={1001,2001,3001}
    ctx.respond(ACH,1000,ach.buildPartSC(s))
    ctx.respond(ACH,1003,ach.buildPartSC(s))
    local sc=pbwrap.new("AchievementMsg_pb","AchievementStartSC"); sc.goal=1001; sc.errCode=1; ctx.respond(ACH,1002,sc)
    local tk=pbwrap.new("AchievementMsg_pb","AchievementTakeSC"); tk.goal=1001; ctx.respond(ACH,1001,tk)
    encodes(ctx)
    -- 错误编码也要可序列化：空/未知走真实分支已在前节覆盖

    -- 首请求即为合法 Start 时也先推 PartSC（完整性）
    local s2=newStore(); local c2=newCtx(s2); ach.achStartReq(c2,{goal=1001})
    eq(#c2.frames,3,"unsynced valid Start sends PartSC, StartSC, UpdateSC")
    eq(c2.frames[1].sub,1000,"init first"); eq(c2.frames[2].sub,1002,"then primary"); eq(c2.frames[3].sub,1003,"then update")
    encodes(c2)
end

print("[6] 爵位购买：真实价格、扣费、外观属性与帧顺序")
do
    local s=newStore(); local ctx=newCtx(s);
    local user=thing.ensureUser(s)
    eq(user.silver,50000,"start silver"); eq(user.crystal,500,"start crystal")
    eq(s.resources[1],nil,"no gold mirror initially")
    local okBuy, sc=ach.buyTitleReq(ctx,{actorUid=101,title=1})
    eq(okBuy,true,"buy knight legal")
    eq(sc.errCode,1,"BuyTitleSC eErrOK"); eq(sc.actorUid,101,"echo actorUid"); eq(sc.title,1,"echo title")
    eq(s.actors[101].props[155],1,"ACTOR_PROP_TITLE immediately 1")
    eq(user.silver,49998,"deduct real price 2 from user silver"); eq(user.props[245],49998,"silver prop mirrors")
    eq(s.resources[1].value,49998,"ResourcePart currency mirror deducted")
    eq(s.titles.current,1,"first purchase auto-selected for display")
    eq(ach.TITLE_PRICES[1],2,"real price1"); eq(ach.TITLE_PRICES[2],16,"real price2"); eq(ach.TITLE_PRICES[3],120,"real price3"); eq(ach.TITLE_PRICES[4],1000,"real price4")
    eq(ctx.dirty,1,"purchase dirties once")
    eq(ctx.frames[1].cmd,3007,"primary trade cmd"); eq(ctx.frames[1].sub,1005,"BuyTitleSC sub 1005")
    local actorBrush=framesOf(ctx,C.cmd.THING,C.pb.Thing.eBrushPropSC or 1005)[1]
    ok(actorBrush~=nil,"actor title prop brush sent"); eq(actorBrush.msg.uid,101,"brush actor uid"); eq(actorBrush.msg.propID,155,"brush actor title prop"); eq(actorBrush.msg.intValue,1,"brush new title")
    local silverBrush=framesOf(ctx,C.cmd.THING,C.pb.Thing.eBrushPropsSC or 1067)[1]
    ok(silverBrush~=nil,"topbar silver brush"); eq(silverBrush.msg.intValue[1],49998,"topbar new silver")
    ok(#framesOf(ctx,C.cmd.THING,C.pb.Thing.eResourcePartSC or 1010)>=1,"ResourcePartSC refreshes gold display")
    local syn=framesOf(ctx,C.cmd.THING,C.pb.Thing.eSynTitleSC or 1161)[1]; ok(syn~=nil,"SynTitleSC after purchase"); eq(#syn.msg.titles,1,"one selected title"); eq(syn.msg.titles[1],1,"selected title=1")
    encodes(ctx)

    -- 升到男爵、伯爵、公爵，真实价 16/120/1000；扣款累计 1138
    local before=user.silver
    for _,t in ipairs({2,3,4}) do
        ctx.frames={}
        local okk=ach.buyTitleReq(ctx,{actorUid=101,title=t})
        ok(okk~=false,"upgrade title "..t.." legal")
        eq(s.actors[101].props[155],t,"actor title upgraded "..t)
        encodes(ctx)
    end
    eq(user.silver,before-16-120-1000,"all real prices deducted exactly")
    eq(s.resources[1].value,user.silver,"mirror converges to silver after upgrades")
    eq(s.titles.current,1,"existing display choice is not overwritten by later purchases")
    eq(s.titles.purchases,4,"four purchases recorded")
    local owned={}; for _,e in ipairs(s.titles.owned) do owned[#owned+1]=e.id end
    eq(table.concat(owned,","),"0,1,2,3,4","owned titles persist uniquely sorted")
    local copy=roundtrip(s); ach.ensure(copy)
    eq(copy.titles.purchases,4,"title purchases survive JSON"); eq(copy.titles.current,1,"equipped title survives JSON"); eq(#copy.titles.owned,5,"owned persisted")
    eq(copy.actors[101].props[155],4,"actor noble rank survives JSON")
end

print("[7] 爵位购买非法参数不改状态、不扣费；不足余额拒绝")
do
    local s=newStore(); local ctx=newCtx(s); local user=thing.ensureUser(s)
    ach.buyTitleReq(ctx,{actorUid=101,title=1}); thing.ensureUser(s)
    local before=snap(s); local silver=user.silver; local res=s.resources[1].value; local dirty=ctx.dirty
    local badFrames=0
    local cases={
        {{actorUid=999,title=1},"bad_actor"}, {{title=1},"bad_actor"}, {nil,"bad_actor"},
        {{actorUid=101,title=5},"bad_title"}, {{actorUid=101,title=0},"bad_title"},
        {{actorUid=101,title=2.5},"bad_title"}, {{actorUid=102,title=2},"title_order"},
        {{actorUid=101,title=1},"title_order"},
    }
    for _,v in ipairs(cases) do
        ctx.frames={}
        local okk,why=ach.buyTitleReq(ctx,v[1]); eq(okk,false,"illegal purchase rejected "..tostring(v[1] and v[1].title)); eq(why,v[2],"reason "..tostring(v[2]))
        eq(#ctx.frames,1,"illegal purchase only BuyTitleSC"); ok(ctx.frames[1].msg.errCode~=1,"errCode not OK"); badFrames=badFrames+#ctx.frames; encodes(ctx)
    end
    eq(snap(s),before,"illegal purchases do not change state"); eq(user.silver,silver,"no deduction"); eq(s.resources[1].value,res,"mirror unchanged"); eq(ctx.dirty,dirty,"no dirty")

    -- 第二个演员升男爵价格16：余额/镜像不足（最小一侧不足）不改任何状态
    s.actors[101].props[155]=1
    user.silver=15; user.props[245]=15; s.resources[1].value=15
    ctx.frames={}
    local ok1,why1=ach.buyTitleReq(ctx,{actorUid=101,title=2}); eq(ok1,false,"insufficient rejected"); eq(why1,"not_enough","not enough reason")
    eq(s.actors[101].props[155],1,"rank unchanged on failure"); eq(user.silver,15,"silver unchanged on failure"); eq(s.resources[1].value,15,"mirror unchanged"); eq(ctx.dirty,dirty,"no dirty on failed upgrade")
    -- 镜像被人为改低也不能绕过（双余额校验）
    user.silver=50000; user.props[245]=50000; s.resources[1].value=1
    local ok2,why2=ach.buyTitleReq(ctx,{actorUid=101,title=2}); eq(ok2,false,"mirror shortage rejected"); eq(why2,"not_enough","mirror shortage reason"); eq(user.silver,50000,"silver untouched when mirror short")
    eq(badFrames,8,"eight illegal title requests yielded only eight error frames")
end

print("[8] 称号 SetTitleCS 装备/卸下/非法输入；TitlePart 消费 shape")
do
    local s=newStore(); local ctx=newCtx(s)
    -- 初始无已拥有非零称号
    ctx.frames={}
    local c0=ach.setTitleReq(ctx,{titleId=1}); local st=s.titles; eq(c0,false,"cannot equip unowned title"); eq(#ctx.frames,1,"truth snapshot sent")
    eq(ctx.frames[1].cmd,C.cmd.THING,"Thing cmd"); eq(ctx.frames[1].sub,1161,"SynTitleSC real sub")
    eq(#ctx.frames[1].msg.titles,0,"unowned equip -> still no selected title"); eq(st.current,0,"state unchanged"); eq(ctx.dirty,0,"no dirty")
    ach.buyTitleReq(ctx,{actorUid=101,title=1}); -- owns1,current auto1
    ach.buyTitleReq(ctx,{actorUid=101,title=2}); -- rank2 owns1,2,current still1
    eq(st.current,1,"display still knight after buying baron")
    ctx.frames={}
    local dirtyBefore=ctx.dirty
    local down=ach.setTitleReq(ctx,{titleId=0}); eq(down,true,"unequip title 0"); eq(st.current,0,"current cleared"); eq(ctx.dirty,dirtyBefore+1,"unequip dirties once")
    eq(#ctx.frames[1].msg.titles,0,"SynTitleSC empty array means卸下"); eq(s.actors[101].props[155],2,"noble rank retained after卸下展示称号")
    local dirtyMid=ctx.dirty
    local up=ach.setTitleReq(ctx,{titleId=2}); eq(up,true,"equip owned baron"); eq(st.current,2,"current=2"); eq(ctx.dirty,dirtyMid+1,"equip dirties once")
    eq(ctx.frames[2].msg.titles[1],2,"TitlePart receives first title id"); eq(#ctx.frames[2].msg.titles,1,"single current title array")
    local d=ctx.dirty; ctx.frames={}
    local same=ach.setTitleReq(ctx,{titleId=2}); eq(same,false,"equip same title is idempotent"); eq(st.current,2,"state retained"); eq(ctx.dirty,d,"same title does not dirty")
    eq(ctx.frames[1].msg.titles[1],2,"still returns truth snapshot")
    local before=snap(s); encodes(ctx)
    for _,req in ipairs({{titleId=3},{titleId=4},{titleId=-1},{titleId=1.5},{titleId="x"},{},nil}) do
        ctx.frames={}
        local changed=ach.setTitleReq(ctx,req)
        eq(changed,false,"illegal or unowned equip rejected "..tostring(req and req.titleId))
        eq(snap(s),before,"illegal equip does not modify state")
        eq(ctx.frames[1].msg.titles[1],2,"illegal request sees actual equipped title")
        encodes(ctx)
    end
    eq(st.current,2,"still baron after illegal calls"); eq(s.actors[101].props[155],2,"actor title still baron")
end

print("[9] 路由集成元数据 / 称号无未注册假回包")
do
    eq(#ach.ROUTES,4,"four real client->server routes")
    local expected={{7002,1002},{7002,1001},{3007,1005},{3001,1160}}
    for i,r in ipairs(ach.ROUTES) do
        eq(r[1],expected[i][1],"route cmd "..i); eq(r[2],expected[i][2],"route sub "..i); ok(type(r[3])=="function","handler "..i); ok(type(r[4])=="string","note "..i)
    end
    ok(type(ach.onEnter)=="function","export onEnter integration hook")
    ok(type(ach.recordEvent)=="function","export recordEvent hook")
end

print("[10] 首次心跳落脏 / 进度变化落脏 / 非法增量与恢复")
do
    -- 不预先 ensure：模拟首次登录/首个相关请求，onEnter 必须把物化结果落盘。
    local s=newStore(); local ctx=newCtx(s)
    eq(s.achievement,nil,"fresh store has no achievement before onEnter")
    ach.onEnter(ctx)
    eq(ctx.dirty,1,"first onEnter materializes and dirties exactly once")
    eq(#ctx.frames,1,"first onEnter emits PartSC")
    ach.onEnter(ctx)
    eq(ctx.dirty,1,"repeated onEnter with unchanged persisted state does not dirty")
    local restored=roundtrip(s)
    local rst=ach.ensure(restored)
    eq(#rst.goals,20,"first onEnter snapshot survives JSON without re-ensure")
    eq(rst.synced,true,"synced flag persisted")
    -- 已保存的活跃目标：新事件推进必须显式落脏（调用方传 ctx）。
    ctx.frames={}
    ok(ach.achStartReq(ctx,{goal=1001}),"start for event dirty test")
    local dirty=ctx.dirty
    ok(ach.recordEvent(s,10011,2,ctx),"integer delta with ctx accepted")
    eq(ctx.dirty,dirty+1,"progress event dirties with ctx")
    eq(s.achievement.curTargets[1].value,2,"progress reflects integer delta")
    for _,bad in ipairs({0,-1,1.5,"abc",math.huge,0/0}) do
        eq(ach.recordEvent(s,10011,bad,ctx),false,"invalid delta rejected: "..tostring(bad))
        eq(ctx.dirty,dirty+1,"invalid delta does not dirty: "..tostring(bad))
        eq(s.achievement.curTargets[1].value,2,"invalid delta does not change progress: "..tostring(bad))
    end
    eq(ach.recordEvent(s,10012,nil,ctx),true,"nil delta means one")
    eq(ctx.dirty,dirty+2,"nil delta accepted and dirties")
    eq(s.achievement.curTargets[2].value,1,"nil delta increments by one")
    eq(s.achievement.counters.t10011,2,"raw progress counters saved separately")

    -- 存档里已有待重算的活跃进度，onEnter 将 START→FINISHED 时必须落脏。
    local s2=newStore(); ach.ensure(s2); thing.ensureUser(s2)
    s2.achievement.goals[1].status=1
    s2.achievement.curGoal=1001
    s2.achievement.counters={t10011=15,t10012=4}
    s2.actorGroups = { [0] = { name = "队伍", actors = { 100, 101, 102, 103, 104, 105 } } }
    for uid = 100, 105 do
        s2.actors[uid] = { uid = uid, name = "Adv" .. uid, props = { [C.prop.CREATURE_PROP_OCCUP] = 111 } }
    end
    local c2=newCtx(s2)
    ach.onEnter(c2)
    eq(s2.achievement.goals[1].status,2,"onEnter recomputes achieved active goal to FINISHED")
    eq(c2.dirty,1,"completion discovered onEnter dirties exactly once")
    eq(c2.frames[1].msg.achievement.finishedGoals[1],1001,"recomputed unclaimed list sent to client")
    local d2=c2.dirty; ach.onEnter(c2)
    eq(c2.dirty,d2,"second onEnter after completion is clean")
end

print("[11] 真实 logic.init 路由分发：Start / BuyTitle / SetTitle")
do
    local okInit, Logic = pcall(require,"logic.init")
    ok(okInit and type(Logic)=="table" and type(Logic.handleFrameRaw)=="function","real init loads")
    if okInit and type(Logic)=="table" and type(Logic.handleFrameRaw)=="function" then
        -- 原始 AchievementStartCS 经真实 router 解码 -> handler -> 编码由 pbwrap 完成。
        local s=newStore()
        local req=pbwrap.new("AchievementMsg_pb","AchievementStartCS"); req.goal=1001
        local frames,err=Logic.handleFrameRaw("game",7002,1002,pbwrap.encode(req),{store=s})
        eq(err,nil,"real router StartCS no error")
        ok(type(frames)=="table" and #frames==3,"real router emits PartSC+StartSC+UpdateSC")
        if type(frames)=="table" and #frames==3 then
            eq(frames[1].subID,1000,"router init part first")
            eq(frames[2].subID,1002,"router StartSC second")
            eq(frames[2].msg.errCode,1,"router StartSC errOK")
            eq(frames[3].subID,1003,"router UpdateSC third")
        end

        -- 真实 BuyTitleCS -> Trade BuyTitleSC；然后 Thing SetTitleCS 卸下。
        local s2=newStore()
        local buy=pbwrap.new("TradeMsg_pb","BuyTitleCS"); buy.actorUid=101; buy.title=1
        local bf,be=Logic.handleFrameRaw("game",3007,1005,pbwrap.encode(buy),{store=s2})
        eq(be,nil,"real router BuyTitleCS no error")
        ok(type(bf)=="table" and #bf>=5,"real router BuyTitle emits authoritative frames n="..tostring(type(bf)=="table" and #bf or bf))
        if type(bf)=="table" and #bf>=5 then
            eq(bf[1].subID,1005,"BuyTitleSC primary first"); eq(bf[1].msg.errCode,1,"BuyTitleSC OK")
            eq(s2.actors[101].props[155],1,"real router purchase updates actor prop")
            eq(s2.titles.current,1,"real router purchase updates title cache truth")
        end
        local set=pbwrap.new("ThingMsg_pb","SetTitleCS"); set.titleId=0
        local sf,se=Logic.handleFrameRaw("game",3001,1160,pbwrap.encode(set),{store=s2})
        eq(se,nil,"real router SetTitleCS no error")
        ok(type(sf)=="table" and #sf==1,"real router SetTitle emits SynTitleSC")
        if type(sf)=="table" and #sf==1 then
            eq(sf[1].subID,1161,"router SynTitleSC 1161"); eq(#sf[1].msg.titles,0,"router unequip truth")
            eq(s2.titles.current,0,"real router unequip persisted state")
        end
    end
end

print(string.format("logic-achievement: %d passed, %d failed", pass, fail))
if fail > 0 then os.exit(1) end
