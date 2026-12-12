-- sandbox: a stand-in for lib/lookout/sys.lua for the remote-access tests. Every absolute path
-- lives under a temporary root ($FAKE_ROOT), commands run for real with the fakes from
-- tests/fixtures/remote/ first on PATH, and time is virtual:
--
--   local SB = require "sandbox"
--   local sb = SB.new(T, { pm = "apk" | "opkg" | nil, mem_mb = 512, tun = true, vpn = true | "installed" })
--                            vpn: the per-device VPN's fakes (tests/fixtures/vpn): an nftables
--                            router (fw4) whose network service is the fake ubus, a guest zone;
--                            "installed": WireGuard is there already
--   sb.E                     remote/common env (run dir = <root>/tmp/lookout, a real path, so
--                            spool.lua, which uses the real sys, sees the same files)
--   sb:fake(name, value)     write a behaviour switch (tests/fixtures/remote/README.md)
--   sb:pump(n) / sb:until_(pred, n)   resume the background jobs (each sleep is a yield)
--   sb:api(name, method, q, body)     /api/remote/<name> through remote/api.lua and the command
--                            module; while it waits for the collector, the "collector"
--                            (spool.process) runs here
--   sb:close()               stop the fakes, delete the root
--
-- Background jobs (remote-job.lua) are not started as processes: the exec is caught and the job
-- runs in a coroutine (jobs.run), so a test can act (sign in, change a fake) between its steps.
local nixio = require "nixio"
local fs = require "nixio.fs"
local jsonc = require "luci.jsonc"
local M = {}

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function M.b64(s)
  return ((s:gsub(".", function(x) local r, b = "", x:byte(); for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and "1" or "0") end; return r end) .. "0000")
    :gsub("%d%d%d?%d?%d?%d?", function(x) if #x < 6 then return "" end; local c = 0; for i = 1, 6 do c = c + (x:sub(i, i) == "1" and 2 ^ (6 - i) or 0) end; return B64:sub(c + 1, c + 1) end)
    .. ({ "", "==", "=" })[#s % 3 + 1])
end
-- a well-formed tunnel token made of fixture values (not a credential)
M.TOKEN = M.b64('{"a":"fixture0123456789abcdef0123","t":"00000000-0000-0000-0000-000000000000","s":"Zml4dHVyZS1ub3QtYS1yZWFsLXNlY3JldA=="}')

local MAPPED = { etc = true, usr = true, tmp = true, var = true, srv = true, overlay = true, run = true, proc = true, dev = true, www = true, lib = true, bin = true, sbin = true, sys = true }

function M.new(T, o)
  o = o or {}
  local sb = { T = T, root = T.tmpdir(), jobs = {}, clock = os.time(), calls = {} }
  local root = sb.root
  sb.repo = T.ROOT
  sb.fx = T.ROOT .. "/tests/fixtures/remote"
  sb.run = root .. "/tmp/lookout"

  local function map(p)
    if type(p) ~= "string" or p:sub(1, 1) ~= "/" then return p end
    if p:sub(1, #root) == root then return p end
    if p:match("^/proc/%d") or p:match("^/proc/self") or p == "/dev/urandom" or p == "/dev/null" then return p end
    local top = p:match("^/([^/]+)")
    if MAPPED[top] then return root .. p end
    return p
  end
  sb.map = map
  local PATH = table.concat({ sb.fx .. "/sandbox-bin", root .. "/usr/sbin", root .. "/usr/bin", root .. "/sbin", root .. "/bin", "/usr/sbin", "/usr/bin", "/sbin", "/bin" }, ":")
  local ENV = "FAKE_ROOT='" .. root .. "' FAKE_RUN='" .. sb.run .. "' FAKE_REPO='" .. sb.repo .. "' PATH='" .. PATH .. "' "
  local function rewrite(c)
    if c:match("^uci ") then return c end   -- option values (paths) are stored as written
    return ((" " .. c):gsub("([%s'\"=:%(])(/[%w%._%-/]*)", function(pre, p)
      if p:sub(1, #root) == root or p:sub(1, #sb.repo) == sb.repo then return pre .. p end
      return pre .. map(p)
    end)):sub(2)
  end
  sb.rewrite = rewrite

  local function popen(c) local f = io.popen(ENV .. "sh -c '" .. c:gsub("'", "'\\''") .. "'"); local d = f:read("*a") or ""; f:close(); return d end

  local S = { json = { parse = jsonc.parse, stringify = jsonc.stringify }, replay = false }
  sb.sys = S
  function S.getenv(k) return os.getenv(k) end
  function S.time() return math.floor(sb.clock) end
  function S.now() return sb.clock end
  function S.date(f, t) return os.date(f, t or S.time()) end
  function S.open(p, m) return io.open(map(p), m) end
  function S.readf(p) local f = io.open(map(p), "rb"); if not f then return nil end; local d = f:read("*a"); f:close(); return d end
  function S.read_checked(p)
    local f, _, errno = io.open(map(p), "rb")
    if not f then return nil, errno == 2 and "missing" or "unreadable" end
    local d = f:read("*a"); f:close()
    if not d then return nil, "unreadable" end
    return d
  end
  function S.exists_checked(p)
    local f, _, errno = io.open(map(p), "rb")
    if not f then return false, errno == 2 and "missing" or "unreadable" end
    local b = f:read(1); f:close()
    if b == nil then local st = fs.stat(map(p)); if st and st.type == "dir" then return false, "unreadable" end end
    return true
  end
  function S.writef(p, d)
    local q = map(p)
    os.execute("mkdir -p '" .. q:match("^(.*)/") .. "'")
    local f = io.open(q .. ".tmp", "wb"); if not f then return false end
    f:write(d); f:close(); return os.rename(q .. ".tmp", q)
  end
  function S.exists(p) local f = io.open(map(p), "r"); if f then f:close(); return true end; return false end
  function S.lstat(p) return fs.lstat(map(p)) end
  function S.stat(p) return fs.stat(map(p)) end
  function S.remove(p) return os.remove(map(p)) end
  function S.rename(a, b) return os.rename(map(a), map(b)) end
  function S.ls(d) local out = {}; local it = fs.dir(map(d)); if not it then return out end; for n in it do if n:sub(1, 1) ~= "." then out[#out + 1] = n end end; table.sort(out); return out end
  function S.loadjson(p, def) local ok, v = pcall(jsonc.parse, S.readf(p) or ""); if ok and type(v) == "table" then return v end; return def end
  function S.loadjson_checked(p)
    local raw, why = S.read_checked(p)
    if why == "missing" then return {} end
    if not raw then return nil, "storage_read" end
    if raw:match("^%s*$") then return {} end
    local ok, v = pcall(jsonc.parse, raw)
    if not ok or type(v) ~= "table" then return nil, "storage_read" end
    return v
  end
  function S.statvfs(p)
    if sb.free_kb then return { free = sb.free_kb * 1024, total = sb.free_kb * 2048, used = 0 } end
    local st = fs.statvfs(map(p)); if not st then return nil end
    local fr = st.frsize or st.bsize or 0
    return { total = st.blocks * fr, used = (st.blocks - st.bfree) * fr, free = st.bavail * fr }
  end
  function S.sh(c) local r = rewrite(c); sb.calls[#sb.calls + 1] = r; return popen(r .. " 2>/dev/null") end
  function S.run(c) local r = rewrite(c); sb.calls[#sb.calls + 1] = r; return popen(r) end
  function S.exec(c)
    local id = c:match("remote%-job%.lua' ([%w%-]+)")
    if id then sb:spawn(id); return true end
    local r = rewrite(c); sb.calls[#sb.calls + 1] = r
    local ok = os.execute(ENV .. "sh -c '" .. r:gsub("'", "'\\''") .. "'")
    return ok
  end
  function S.mkdir(...) for _, d in ipairs({ ... }) do os.execute("mkdir -p '" .. map(d) .. "'") end; return true end
  function S.uci_show(cfg) return S.sh("uci -q show " .. cfg) end
  function S.kill(pid, sig) return nixio.kill(pid, sig) end
  function S.getpid() return nixio.getpid() end
  function S.sleep(s)
    sb.clock = sb.clock + (s or 0)
    if coroutine.running() then coroutine.yield("sleep")
    elseif sb.idle then sb.idle() end
  end

  -- the router: lookout's shipped config, the LAN, memory, a TUN device, init scripts
  for _, d in ipairs({ "/etc/config", "/etc/init.d", "/etc/lookout", "/usr/bin", "/usr/sbin", "/bin", "/proc", "/dev/net", "/var/fake", "/tmp/lookout/cmd", "/tmp/lookout/cmd-done", "/tmp/lookout/remote/private" }) do os.execute("mkdir -p '" .. root .. d .. "'") end
  os.execute("cp '" .. T.ROOT .. "/packaging/openwrt/lookout/files/lookout.config' '" .. root .. "/etc/config/lookout'")
  T.writef(root .. "/etc/config/dropbear", "config dropbear 'main'\n\toption PasswordAuth 'on'\n\toption Port '22'\n")
  T.writef(root .. "/etc/config/firewall", "config zone 'lan'\n\toption name 'lan'\n\tlist network 'lan'\n\toption input 'ACCEPT'\n\nconfig zone 'wan'\n\toption name 'wan'\n\tlist network 'wan'\n")
  local mem = (o.mem_mb or 512) * 1024
  T.writef(root .. "/proc/meminfo", string.format("MemTotal:       %d kB\nMemFree:        %d kB\nMemAvailable:   %d kB\n", mem, mem / 2, mem / 2))
  if o.tun ~= false then T.writef(root .. "/dev/net/tun", "") end
  local pm = o.pm == nil and "apk" or o.pm
  if pm == "apk" then os.execute("ln -s '" .. sb.fx .. "/bin/apk' '" .. root .. "/usr/bin/apk'") end
  if pm == "opkg" then os.execute("ln -s '" .. sb.fx .. "/bin/opkg' '" .. root .. "/bin/opkg'"); os.execute("mkdir -p '" .. root .. "/var/opkg-lists'") end
  for _, n in ipairs({ "curl", "uclient-fetch" }) do os.execute("ln -s '" .. sb.fx .. "/bin/" .. n .. "' '" .. root .. "/usr/bin/" .. n .. "'") end
  for _, n in ipairs({ "firewall", "lookout" }) do os.execute("ln -s '" .. sb.fx .. "/init/recorder' '" .. root .. "/etc/init.d/" .. n .. "'") end
  os.execute("cp '" .. sb.fx .. "/init/lookout-tunnel' '" .. root .. "/etc/init.d/lookout-tunnel'")

  if o.vpn then
    local vx = T.ROOT .. "/tests/fixtures/vpn"
    os.execute("mkdir -p '" .. root .. "/sys/class/net' '" .. root .. "/usr/lib/fakepkg' '" .. root .. "/sbin' && : > '" .. root .. "/sbin/fw4'")
    os.execute("ln -s '" .. vx .. "/bin/ubus' '" .. root .. "/usr/bin/ubus'; ln -s '" .. vx .. "/bin/nft' '" .. root .. "/usr/sbin/nft'")
    os.execute("ln -s '" .. vx .. "/init/network' '" .. root .. "/etc/init.d/network'")
    T.writef(root .. "/etc/config/network", "config interface 'lan'\n\toption device 'br-lan'\n\toption proto 'static'\n\nconfig interface 'wan'\n\toption device 'wan'\n\toption proto 'dhcp'\n")
    T.writef(root .. "/etc/config/firewall", "config zone 'lan'\n\toption name 'lan'\n\tlist network 'lan'\n\toption input 'ACCEPT'\n\n"
      .. "config zone 'wan'\n\toption name 'wan'\n\tlist network 'wan'\n\toption masq '1'\n\n"
      .. "config zone 'guest'\n\toption name 'guest'\n\tlist network 'guest'\n\n"
      .. "config forwarding\n\toption src 'lan'\n\toption dest 'wan'\n\nconfig forwarding\n\toption src 'guest'\n\toption dest 'wan'\n")
    if o.vpn == "installed" then
      os.execute("cp '" .. vx .. "/bin/wg' '" .. root .. "/usr/bin/wg' && mkdir -p '" .. root .. "/sys/module/wireguard' '" .. root .. "/var/fake' && "
        .. ": > '" .. root .. "/usr/lib/fakepkg/wireguard-tools' && : > '" .. root .. "/usr/lib/fakepkg/kmod-wireguard' && : > '" .. root .. "/var/fake/proto-wg'")
    end
  end

  local C = require "lookout.remote.common"
  sb.cfg = { base = T.ROOT .. "/router", run_dir = sb.run, data_dir = root .. "/srv/lookout", lan = "br-lan" }
  function sb:env() self.E = C.env({ sys = S, cfg = self.cfg, base = self.cfg.base, run = self.run }); return self.E end
  sb:env()
  if o.listen then os.execute("cd '" .. root .. "' && FAKE_ROOT='" .. root .. "' PATH='" .. PATH .. "' uci -q delete lookout.server.listen; FAKE_ROOT='" .. root .. "' PATH='" .. PATH .. "' uci -q add_list lookout.server.listen='" .. o.listen .. "'; FAKE_ROOT='" .. root .. "' PATH='" .. PATH .. "' uci -q commit lookout") ; sb:env() end
  return setmetatable(sb, { __index = M })
end

function M:fake(name, value) self.T.writef(self.root .. "/var/fake/" .. name, tostring(value)) end
function M:fakef(name) return self.T.readf(self.root .. "/var/fake/" .. name) end
function M:uci(args) return (self.sys.sh("uci -q " .. args):gsub("%s+$", "")) end

function M:spawn(id)
  local JOBS = require "lookout.remote.jobs"
  local E = self.E
  local co = coroutine.create(function() return JOBS.run(E, id) end)
  self.jobs[#self.jobs + 1] = { id = id, co = co }
end

local function nap() nixio.nanosleep(0, 60e6) end
-- resume every live job once (n rounds), with a short real pause for the fake processes
function M:pump(n)
  for _ = 1, n or 1 do
    nap()
    for _, j in ipairs(self.jobs) do
      if coroutine.status(j.co) == "suspended" then
        local ok, err = coroutine.resume(j.co)
        if not ok then j.err = err; error("job " .. j.id .. ": " .. tostring(err), 0) end
      end
    end
  end
end
function M:busy() for _, j in ipairs(self.jobs) do if coroutine.status(j.co) ~= "dead" then return true end end; return false end
-- pump until pred() is true (or every job ended); returns pred()'s value
function M:until_(pred, n)
  for _ = 1, n or 400 do
    local v = pred()
    if v then return v end
    if not self:busy() then return pred() end
    self:pump(1)
  end
  return pred()
end
function M:job(id) return require("lookout.remote.jobs").store(self.E):read(id) end
function M:finish(id, n) return self:until_(function() local j = self:job(id); return j and j.done and j end, n) end

-- the collector: spool requests through remote/handlers.lua
function M:collector()
  require("lookout.spool").process(self.run, self:H())
end

function M:H() if not self.R then self.R = require("lookout.remote.handlers").new({ sys = self.sys, cfg = self.cfg, base = self.cfg.base, run = self.run }) end; return self.R.handlers end
-- start a job through a spool handler, run it to the end; returns the job file
function M:run_job(action, args, id, n)
  local r, why = self:H()[action](args, { id = id })
  if not r then return nil, why end
  return self:finish(id, n)
end
function M:status(kind, job) self:env(); return require("lookout.remote." .. kind).status(self.E, job) end
function M:ps() return self.T.sh("ps w 2>/dev/null; cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\\0' ' '") end

function M:api(name, method, q, body)
  local RA = require "lookout.remote.api"
  self.idle = function() self:collector() end
  local ctx = { sys = self.sys, cfg = self.cfg, base = self.cfg.base, run = self.run }
  -- the command module as api.lua builds it: queued for the collector, or (tarball) run in the request
  ctx.commands = require("lookout.commands").new({ run = self.run, sys = self.sys, root = self.spool == false, ctx = ctx })
  local req = { name = name, method = method or "GET", q = function(k) return (q or {})[k] end, body = body or {} }
  local res = RA.handle(req, ctx)
  self.idle = nil
  return tonumber(res.status:match("^(%d+)")), res.json
end

function M:close()
  -- the fakes this sandbox started (tailscaled, cloudflared, a waiting `tailscale up`) all run
  -- from under the root; pidof-based status would see a leftover daemon in the next test
  os.execute("for p in $(pidof tailscaled cloudflared) $(ps w | grep '" .. self.root .. "' | grep -v grep | awk '{print $1}'); do kill -9 $p 2>/dev/null; done; " ..
    "i=0; while [ $i -lt 3 ] && pidof tailscaled cloudflared >/dev/null; do sleep 1; i=$((i + 1)); done")
  os.execute("rm -rf '" .. self.root .. "'")
end

return M
