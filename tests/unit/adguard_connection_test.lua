-- Real command validation and JSON; only the router's storage and API are simulated.
local T = ...
local sys = require "lookout.sys"
local C = require "lookout.adguard_connection"
local CMD = require "lookout.commands"
local http = require "lookout.adguard_http"
local file = "/etc/lookout/adguard-connection.json"
local action = "adguard_connection"
local function clean(a) return CMD.validate(action, {connection=a}) end
local link = {action="connect", url="http://localhost:8888/", user="example", password="private-pass"}

T.test("adguard_connection: only a loopback connection may omit authentication", function()
  T.ok(CMD.spec(action).queue); T.eq(CMD.spec(action).background, "adguard")
  T.eq(assert(clean(link)).connection.url, "http://127.0.0.1:8888")
  T.ok(clean({action="connect",url=link.url,user="",password=""}))
  for _,a in ipairs({{}, {action="disconnect",url=link.url}, {action="delete"},
    {action="connect",url=link.url,user="a:b",password="x"}, {action="connect",url=link.url,user="",password="x"},
    {action="connect",url="https://dns.lan",user="",password=""}, {action="connect",url=link.url,user="x",password="y\r"},
    {action="connect",url=link.url,user="foo",password=string.rep("a",513)}, {action="connect",url=link.url,user="foo"}}) do
    T.eq(select(2,clean(a)),"adguard_invalid")
  end
end)
T.test("adguard_connection: only suggest the local web binding, not DNS or profiling ports", function()
  T.eq(C.local_url("http:\n  pprof:\n    address: 127.0.0.1:9999\n  address: '0.0.0.0:8081' # comment\ndns:\n  port: 53"), "http://127.0.0.1:8081")
  T.same({C.local_url("http:\n  address: \'[::]:3000\'")}, {[2]="adguard_binding",[3]="http://127.0.0.1:3000"})
  T.eq(C.local_url("bind_port: 8081"), "http://127.0.0.1:8081")
  T.eq(C.local_url("bind_host: 127.0.0.1\nbind_port: 80"), "http://127.0.0.1:80")
  for _,yaml in ipairs({"dns:\n  address: 127.0.0.1:53", "http:\n  address: 192.168.1.1:3000", "http:\n  address: xyz:82", "bind_host: 192.168.1.2\nbind_port: 84"}) do T.eq(C.local_url(yaml),nil) end
end)

local function rig(fn)
  local ctx = {run="/run",cfg={}}
  local auth = ctx.run .. "/cmd-done/private/adguard-auth"
  local x = {requests=0, writes=0}
  local old = {get=http.get}
  local function stub(k,v) old[k]=sys[k]; sys[k]=v end
  stub("readf",function(p) if p == "/etc/config/lookout" then return "config lookout" end end)
  stub("time",function() return x.clock or 1000 end)
  stub("lstat",function(p)
    if p=="/etc/lookout/adguard-install.pending" then return nil end
    if p=="/etc/lookout" then
      if x.missing then return nil end
      return {type="dir",uid=0,modestr=x.dir_mode or "rwxr-x---"}
    end
    T.eq(p,file)
    if x.file then return {type="reg",uid=0,size=#x.file,modestr=x.mode or "rw-------"} end
  end)
  stub("loadjson",function(p)
    if p==auth then return x.auth and sys.json.parse(x.auth) or {} end
    T.eq(p,file); return sys.json.parse(x.file)
  end)
  stub("exists",function(p) return p=="/etc/lookout/adguard.pass" and x.legacy or p==file and x.file~=nil or p=="/etc/init.d/adguardhome" and x.installed or false end)
  stub("run",function() return "" end)
  stub("exec",function(cmd)
    T.eq(cmd,"umask 027 && mkdir /etc/lookout")
    x.created=true; x.missing=false
    return 0
  end)
  stub("writef_private",function(p,s)
    if p==auth then x.auth=s; return true end
    T.eq(p,file); x.writes=x.writes+1
    if x.full then return false end
    x.file=s; return true
  end)
  stub("remove",function(p) if p==auth then x.auth=nil; return true end; T.eq(p,file); x.file=nil; return true end)
  http.get=function(_,a,path)
    x.requests=x.requests+1
    x.last=a
    if x.crash then error(a.password) end
    if x.wait then return nil, "adguard_wait" end
    if x.fail then return nil, "adguard_auth" end
    if path=="/control/status" then return {running=true,dns_port=53,protection_enabled=false,version="v0.107.60"} end
    T.eq(path,"/control/filtering/status")
    if x.bad then return {} end
    return {enabled=true,filters={{enabled=true,rules_count=51,url="secret-url"},{enabled=false,rules_count=11}},user_rules={"secret-rule"}}
  end
  local function run(a)
    local out=CMD.run(C.handlers(ctx)[action], assert(clean(a or {action="status"})))
    local body=sys.json.stringify(out)
    T.ok(not body:find("secret") and not body:find("private%-pass") and not body:find("example"))
    return out.result, out.error
  end
  local ok,err=pcall(fn,x,run,ctx.cfg)
  http.get=old.get; old.get=nil; for k,v in pairs(old) do sys[k]=v end
  if not ok then error(err,0) end
end
T.test("adguard_connection: discovery is not permission to manage an installation",function()
  rig(function(x,run,cfg)
    x.fail=true; T.eq(run().state,"absent") -- an unrelated HTTP auth challenge
    x.legacy=true; T.same(run(),{ok=true,state="interrupted",retry=false}); x.legacy=false
    x.installed=true; T.same(run(),{ok=true,state="detected"}); T.eq(x.requests,2)
    cfg.adguard_managed=true; T.eq(run().state,"managed"); T.eq(select(2,run(link)),"adguard_unsupported")
    cfg.adguard_managed=nil; cfg.topology="ap"; T.eq(run().state,"unsupported"); T.eq(select(2,run(link)),"adguard_unsupported")
    T.eq(x.writes,0); T.eq(x.requests,2)
  end)
end)
T.test("adguard_connection: an installed service with an empty address needs a verified default",function()
  rig(function(x,run,cfg)
    x.installed=true
    cfg.adguard_url=""
    local url="http://127.0.0.1:3000"
    T.same(run(),{ok=true,state="detected",url=url})
    T.same(x.last,{url=url,user="",password=""})
    x.fail=true
    T.same(run(),{ok=true,state="detected"})
    T.eq(x.writes,0)
  end)
end)
T.test("adguard_connection: create a restricted directory but never take over an unsafe one",function()
  rig(function(x,run)
    x.dir_mode="rwxrwxrwx"
    T.eq(select(2,run(link)),"adguard_storage"); T.eq(x.created,nil); T.eq(x.writes,0)
    x.missing=true; x.dir_mode=nil
    T.eq(run(link).state,"connected"); T.eq(x.created,true); T.eq(x.writes,1)
  end)
end)
T.test("adguard_connection: verify both resources before replacing a saved connection, forget only the link",function()
  rig(function(x,run,cfg)
    local view=run(link)
    T.same(view,{ok=true,url="http://127.0.0.1:8888",state="connected",version="v0.107.60",protection=false,filtering=true,lists=1,rules=51})
    T.eq(x.writes,1); T.eq(x.requests,2); T.same(run(),view); T.same(cfg,{})
    local original=x.file
    x.fail=true; T.eq(select(2,run(link)),"adguard_auth"); T.eq(run().state,"unavailable")
    x.fail=false; x.bad=true; T.eq(select(2,run(link)),"adguard_invalid"); T.eq(x.writes,1)
    x.bad=false; x.full=true; T.eq(select(2,run(link)),"adguard_storage"); T.eq(x.file,original)
    x.crash=true; T.eq(select(2,run(link)),"adguard_internal"); x.crash=false
    x.mode="rw-r--r--"; T.eq(run().reason,"adguard_storage")
    x.installed=true; T.eq(run({action="disconnect"}).state,"detected"); T.eq(x.file,nil); T.same(cfg,{})
  end)
end)
T.test("adguard_connection: stop using rejected credentials across jobs and pause repeated sign-ins",function()
  rig(function(x,run)
    local view=run(link)
    x.fail=true
    T.eq(run().reason,"adguard_auth")
    local count=x.requests
    for _=1,6 do T.eq(run().reason,"adguard_auth") end
    T.eq(x.requests,count)
    T.eq(select(2,run(link)),"adguard_auth")
    T.eq(select(2,run(link)),"adguard_wait")
    T.eq(select(2,run(link)),"adguard_wait")
    T.eq(run().reason,"adguard_wait")
    T.eq(x.requests,count+2)
    T.ok(not x.auth:find("private",1,true))
    x.clock=2000; x.fail=false
    T.eq(run().reason,"adguard_auth")
    T.same(run(link),view); T.eq(x.auth,nil); T.same(run(),view)
  end)
end)

T.test("adguard_connection: server throttling expires without entering credentials again",function()
  rig(function(x,run)
    local view=run(link)
    x.wait=true; T.eq(run().reason,"adguard_wait")
    x.wait=false; T.eq(run().reason,"adguard_wait")
    x.clock=2000; T.same(run(),view)
  end)
end)

T.test("adguard_connection: changing addresses does not reset failed sign-ins",function()
  rig(function(x,run)
    x.fail=true
    local other={action="connect",url="http://localhost:8000",user="",password=""}
    for i=1,3 do
      local expected=i==3 and "adguard_wait" or "adguard_auth"
      T.eq(select(2,run(link)),expected)
      T.eq(select(2,run(other)),expected)
    end
    T.eq(select(2,run(link)),"adguard_wait")
    T.eq(x.requests,6)
  end)
end)

T.test("adguard_connection: standalone installs keep both IDs and refuse incomplete replacements",function()
  local base=T.tmpdir()
  local data=base.."/data"
  sys.mkdir(data,base.."/cmd-done/private")
  T.writef(base.."/lookout.conf","config lookout 'main'\n")
  local cfg={base=base,data_dir=data}
  local ident=require "lookout.ident"
  local oldStat,oldAsk,oldRead=sys.stat,sys.ask,sys.readf
  sys.stat=function(p) if p~="/etc/lookout" then return oldStat(p) end end
  sys.readf=function(p) if p~="/etc/config/lookout" then return oldRead(p) end end
  local incomplete=false
  sys.ask=function(_,_,req)
    local body='{"running":true,"dns_port":53,"protection_enabled":true,"version":"v1"}'
    if req:find("/filtering/") then body=incomplete and '{"enabled":true,"interval":24}' or '{"enabled":true,"filters":[]}' end
    return "HTTP/1.0 200 OK\r\n\r\n"..body
  end
  local ok,err=pcall(function()
    local rid,nid=ident.router_id(cfg),ident.node_id(cfg)
    local function run(a)
      local h=C.handlers({run=base,cfg={base=base,data_dir=base.."/history"}})[action]
      return h(assert(clean(a)))
    end
    T.eq(run(link).state,"connected")
    local path=data.."/adguard-connection.json"
    T.eq(sys.lstat(path).modestr,"rw-------")
    local original=sys.readf(path)
    incomplete=true
    T.eq(select(2,run({action="connect",url="http://localhost:8889",user="",password=""})),"adguard_invalid")
    T.eq(sys.readf(path),original)
    T.eq(ident.router_id({data_dir=data}),rid); T.eq(ident.node_id(cfg),nid)
    run({action="disconnect"}); T.eq(sys.lstat(path),nil)
    T.eq(ident.router_id({data_dir=data}),rid); T.eq(ident.node_id(cfg),nid)
  end)
  sys.stat,sys.ask,sys.readf=oldStat,oldAsk,oldRead
  os.execute("rm -rf "..base)
  if not ok then error(err,0) end
end)

T.test("adguard_connection: the authenticated API always queues a private request",function()
  local base=T.tmpdir()
  local run=base.."/run"
  sys.mkdir(run.."/cmd",base.."/data")
  T.writef(base.."/lookout.conf", "config lookout 'main'\n option profile 'generic'\n option run_dir '"..run.."'\n")
  T.writef(base.."/data/key","testkey\n")
  local serve=assert(loadfile(T.ROOT.."/router/api.lua"))("module",{base=base,wait=0})
  local key
  local req={method="POST",route="x",body=link,length=1,ctype="application/json",
    cookie=function() return key end,q=function(k) if k=="op" then return action end end}
  T.match(serve(req).status,"^401")
  key="testkey"
  local r=serve(req)
  T.match(r.status,"^202")
  T.eq(sys.lstat(run.."/cmd/"..r.json.queued..".json").modestr,"rw-------")
  local reqs=require("lookout.spool").take(run)
  T.eq(#reqs,1); T.eq(reqs[1].args.connection.password,link.password)
  os.execute("rm -rf "..base)
end)
T.test("adguard_connection: private spool, lock contention and failed handoff never run inline",function()
  local spool=require "lookout.spool"
  local run=T.tmpdir(); sys.mkdir(run.."/cmd",run.."/cmd-done/private")
  local function submit()
    local id=assert(spool.submit(run,action,{connection=link}))
    T.eq(sys.lstat(run.."/cmd/"..id..".json").modestr,"rw-------")
    return id
  end
  local start=spool.starter({run=run,base="/unused"})
  local lock=run.."/cmd-done/private/adguard.lock"
  local n=0
  local function take() spool.process(run,{[action]=function() n=n+1 end},{start=start}) end
  T.writef(lock,"start x"); local id=submit(); take(); T.eq(spool.result(run,id).error,"adguard_busy")
  sys.remove(lock); id=submit(); local write=sys.writef_private; sys.writef_private=function() return false end
  local ok,err=pcall(take); sys.writef_private=write; assert(ok,err)
  T.eq(spool.result(run,id).error,"adguard_storage"); T.eq(n,0)
  local store=require("lookout.jobs").store({sys=sys,dir=run.."/cmd-done"})
  for _,owner in ipairs({"start other", "pid 42", ""}) do
    id=spool.newid()
    assert(store:put_secret(id,{action=action,lock="adguard"}))
    T.writef(lock,owner)
    T.eq(spool.claim(run,id),nil)
    T.eq(spool.result(run,id).error,"adguard_busy")
    T.eq(sys.readf(lock),owner)
  end
  os.execute("rm -rf "..run)
end)
