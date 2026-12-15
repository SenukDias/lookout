-- actions: the dashboard's write actions, one implementation for both ways they run (plan section 10).
--
--   * Tarball installs (and a package with server.user root): api.lua is root and calls these
--     handlers itself, in the request.
--   * Package installs: api.lua runs as the unprivileged user `lookout`. It only queues a request
--     in the command spool (spool.lua, which checks the action against its fixed list and every
--     argument against its kind); the root collector (lookoutd.lua) runs the same handler on its
--     next cycle and api.lua reads the outcome back.
--
-- Which of the two runs it is commands.lua's business: this module declares the actions
-- (COMMANDS, with their argument kinds) and their handlers. Arguments arrive already validated
-- (commands.validate) on either path. No argument reaches a shell except values of fixed shapes
-- (a MAC, an IPv4 address inside the LAN or another network the router serves, fixed words); the
-- interface names in command lines come from the router's own config and topology. A handler
-- returns the API's answer body.
--
--   COMMANDS, KINDS           the dashboard's actions and argument kinds (commands.lua)
--   handlers(ctx) / new(ctx) -> handlers      ctx = { cfg, base, data, run, scriptenv, probe }
--     cfg        the effective config (lan, lan4, run_dir, data_dir, base)
--     base/data/run  directories (default from cfg)
--     scriptenv  prefix for helper scripts (lookoutd's SCRIPTENV)
--     probe(domain) -> the probe object the collector chose for "fw", "wifi", "adblock"
--                (default: runtime.lua rt:probe, which reads <run>/doctor.json as api.lua does)
--     fw, wifi, adblock   probe objects, used instead of probe(domain) when given
--   handlers[action](args) -> answer body | nil, error
--
-- Handlers that change names, blocks or the ad blocker write <run>/reload, so lookoutd re-reads
-- them at the end of the cycle (its existing reload()).
local sys = require "lookout.sys"
local M = {}

-- argument kinds of the dashboard's actions (commands.lua has the shared ones: mac, ip4, bool, num)
M.KINDS = {}
local K = M.KINDS
function K.name(v)   -- a device name; empty clears it (no control chars, <, > or ")
  if v == nil then v = "" end
  if type(v) ~= "string" and type(v) ~= "number" then return nil, "name" end
  return (tostring(v):gsub("[%c<>\"]", ""):sub(1, 40))
end
-- The browser rasterizes into a 48 x 48 PNG. Check the signature, IHDR dimensions
-- and base64 envelope without decoding user images on the router. The URL-safe
-- alphabet avoids expanding slashes when the spool serializes the request.
function K.device_icon(v)
  if v == "" then return v end
  if type(v) ~= "string" or #v < 80 or #v > 13312 or #v % 4 ~= 0
    or not v:match("^iVBORw0KGgoAAAANSUhEUgAAADAAAAAw[%w_%-]+=?=?$") then
    return nil, "device_icon"
  end
  return v
end
function M.read_rooms(data)
  local w, why = sys.loadjson_checked(data .. "/wifi.json")
  if not w then return nil, why end
  if w.rooms ~= nil and type(w.rooms) ~= "table" then return nil, "storage_read" end
  if w.rooms == nil then w.rooms = {} end
  return w
end
local device_types = { auto = true, pc = true, laptop = true, phone = true, tablet = true, tv = true,
  light = true, camera = true, speaker = true, plug = true, climate = true, console = true,
  printer = true, server = true, gw = true, iot = true, wearable = true, vacuum = true, appliance = true,
  media = true, hub = true, sensor = true, lock = true, network = true, storage = true, board = true,
  vehicle = true, energy = true, audio = true, reader = true }
function K.device_type(v)
  if not device_types[v] then return nil, "device_type" end
  return v
end
function K.room(v)   -- a Wi-Fi coverage room name
  local n = tostring(v or ""):gsub("[%c<>\"]", ""):gsub("^%s+", ""):gsub("%s+$", ""):sub(1, 32)
  if n == "" then return nil, "room" end
  return n
end
function K.domain(v)
  local d = type(v) == "string" and v:lower():gsub("^%s+", ""):gsub("%s+$", "") or ""
  if #d > 253 or not d:match("^[a-z0-9][a-z0-9%.%-_]*$") then return nil, "domain" end
  return d
end
function K.band(v)
  v = tostring(v or "")
  if v == "2.4" or v == "5" or v == "6" then return v end
  return nil, "band"
end
-- another lookout's id (peers.lua): 16 to 32 hex digits
function K.peer_id(v)
  if type(v) ~= "string" or #v < 16 or #v > 32 or not v:match("^%x+$") then return nil, "id" end
  return v:lower()
end
-- the link of another lookout's row as the page showed it (peers.url's shape: http://<IPv4>:<port><path>)
function K.peer_url(v)
  if type(v) ~= "string" or #v > 96 or not v:match("^http://[%d%.]+:%d+/[%w%-%._~/]*$") then return nil, "url" end
  return v
end
-- an access point's name (nodes.lua check_name: the rules of another lookout's name, peers.text_ok,
-- 48 bytes), without the quote the settings file cannot hold
function K.ap_name(v)
  local n = require("lookout.nodes").check_name(v)
  if not n or n:find("'", 1, true) then return nil, "name" end
  return n
end
-- how an access point shares its devices: its ubus API (a read-only sign-in), or lookout on it (a feeder)
function K.ap_via(v)
  if v == "ubus" or v == "lookout" then return v end
  return nil, "via"
end
-- a port number
function K.ap_port(v)
  v = tonumber(v)
  if not v or v < 1 or v > 65535 or v ~= math.floor(v) then return nil, "port" end
  return v
end
-- the pairing code an access point takes from the main router: the token's SHA-256, 64 hex digits
function K.feed_code(v)
  if type(v) ~= "string" then return nil, "code" end
  v = v:gsub("%s", ""):lower()
  if not require("lookout.feeder").code_ok(v) then return nil, "code" end
  return v
end
-- an access point's entry (nodes.lua: 8 hex digits)
function K.ap_id(v)
  if type(v) ~= "string" or not v:match("^%x%x%x%x%x%x%x%x$") then return nil, "id" end
  return v:lower()
end
function K.dns_provider(v)
  if type(v) == "string" and (v == "google" or v == "cloudflare" or v == "isp") then return v end
  return nil, "provider"
end
-- Settings switches: { per_device_domains = true } (config.FEATURES: name -> Lua type)
function K.features(v)
  if type(v) ~= "table" then return nil, "features" end
  local F, o, n = require("lookout.config").FEATURES, {}, 0
  for k, x in pairs(v) do
    if type(k) ~= "string" or not F[k] then return nil, "unknown feature " .. tostring(k):gsub("[^%w_]", ""):sub(1, 40) end
    if type(x) ~= F[k] then return nil, k .. " must be a " .. F[k] end
    o[k] = x; n = n + 1
  end
  if n == 0 then return nil, "no feature given" end
  return o
end

-- plan section 10: block, unblock, kick, capture, ad block on/off/update/allow, rename, settings.
-- A trailing "?" makes an argument optional; arguments not listed are dropped.
M.COMMANDS = {
  block = { args = { mac = "mac" } },
  unblock = { args = { mac = "mac" } },
  kick = { args = { mac = "mac" } },
  rename = { args = { mac = "mac", icon = "device_icon?", name = "name?", device_type = "device_type?" } },
  device_privacy = { args = { mac = "mac", enabled = "bool" }, queue = true },
  erase_history = { args = { mac = "mac" }, queue = true },
  reset_all = { args = {}, queue = true },
  capture = { args = { mac = "mac", ip = "ip4?" } },   -- no ip: a device with IPv6 addresses only
  adblock = { args = { on = "bool" } },
  adblock_update = { args = {} },
  adblock_allow = { args = { domain = "domain", allow = "bool?" } },
  adblock_deny = { args = { domain = "domain", block = "bool?" } },
  -- the data map's location table (Map page): `lookout geo update` in its own process (a 5 MB
  -- download, checked against the published checksum); the page waits for the outcome
  geo_update = { args = {}, queue = true, background = "geo_update" },
  -- the Ad blocker card: AdGuard Home from the firmware's package feed in place of the built-in
  -- list, and back (adguard_setup.lua; a package install and a DNS switch: its own process), and
  -- the sign-in to AdGuard's page lookout made for it
  adguard_install = { args = {}, queue = true, background = "adguard" },
  adguard_remove = { args = {}, queue = true, background = "adguard" },
  adguard_login = { args = {} },
  adguard_drop_list = { args = {} },
  dns_provider = { args = { provider = "dns_provider" } },
  -- Settings › Updates "Check now": `lookout update check` (update.lua) in its own process; the
  -- page waits for the answer, the same document as op=update
  update_check = { args = {}, queue = true, background = "update" },
  -- "Update now": installs the version the last check found (update_install.lua). Takes no
  -- arguments, so it can only install the published latest; starts the runner and returns
  update_install = { args = {}, queue = true },
  wifi_save = { args = { room = "room", band = "band?", sig = "num?", link = "num?", rt = "num?", dev = "mac?", only = "bool?", node = "ap_id?" } },
  wifi_del = { args = { room = "room" } },
  reload = { args = {} },
  features = { args = { set = "features" } },
  -- Settings › Other lookouts: the owner confirms a box (its id at that address, url: its row's
  -- link; replace: the address that id is confirmed at now, to move it) or removes it from the
  -- header menu
  peer_confirm = { args = { id = "peer_id", addr = "ip4", on = "bool", url = "peer_url?", replace = "ip4?" } },
  -- Settings › Access points (nodes.lua): name a device as an access point (its MAC, else the
  -- address the owner typed), rename one, or take it off the list
  ap_add = { args = { name = "ap_name", mac = "mac?", addr = "ip4?" } },
  ap_rename = { args = { id = "ap_id", name = "ap_name" } },
  -- (the Access points page's Change address: the address it is asked at, for one that moved)
  ap_addr = { args = { id = "ap_id", addr = "ip4" } },
  ap_remove = { args = { id = "ap_id" } },
  -- ... and let one share its station list (apfeed.lua, aps.lua): make its read-only sign-in (the
  -- password hash takes seconds of pure Lua on a slow router: always in its own process, never
  -- in the request), check it, or stop it
  ap_setup = { args = { id = "ap_id", renew = "bool?" }, queue = true, background = "ap_setup" },
  ap_check = { args = { id = "ap_id", via = "ap_via?", port = "ap_port?" } },
  -- (Add, before it offers a way: what the box at that address runs; a few seconds of waiting on
  -- the network at most, so in its own process)
  ap_probe = { args = { addr = "ip4" }, queue = true, background = "ap_probe" },
  ap_unlink = { args = { id = "ap_id" } },
  -- ... or install lookout on it (feeder.lua there, feedc.lua here): a 128-bit token for it, kept
  -- here, and the command that pairs it with the token's hash; Check with via 'lookout' starts it
  ap_pair = { args = { id = "ap_id", renew = "bool?" } },
  -- on an access point that runs lookout with its dashboard: share its devices with the main
  -- router (the code its Settings › Access points shows), or stop
  feed_pair = { args = { code = "feed_code" } },
  feed_unpair = { args = {} },
}

local ADGUARD = "the ad blocker is managed by AdGuard Home"
-- an access point routes nothing: a block or an ad blocker set here would do nothing (the
-- dashboard hides both; this is for whoever calls the API directly). Unblocking still works, so
-- blocks from its time as a router can be cleared.
local AP_MODE = "this is an access point: the main router does that"
M.UPDATE_S = 50   -- two small downloads, each with its own 30 s limit
M.GEO_S = 50   -- the page waits about 60 s for a queued command

function M.new(ctx)
  local cfg = ctx.cfg or {}
  local BASE = ctx.base or cfg.base or "."
  local DATA = ctx.data or cfg.data_dir or (BASE .. "/data")
  local RUN = ctx.run or cfg.run_dir or "/tmp/lookout"
  local json = sys.json
  local lazy
  local function probe(dom)
    if ctx[dom] then return ctx[dom] end
    if ctx.probe then local p = ctx.probe(dom); if p then return p end end
    lazy = lazy or require("lookout.runtime").open(BASE, { cfg = cfg })
    return lazy:probe(dom)
  end
  local function loadjson(p) return sys.loadjson(p, {}) end
  local function touch() sys.writef(RUN .. "/reload", "1") end

  local H = {}

  local function ap() return cfg.topology == "ap" end

  -- the device's addresses now, from the neighbour tables (IPv4 /proc/net/arp, IPv6 `ip -6 neigh`;
  -- link-local left out: it never leaves the LAN), so a block also ends what it has open. Only for a
  -- firewall probe that can delete connections (fw_nft flush; each address checked there again).
  local function addrs(mac)
    local l = {}
    for line in (sys.readf("/proc/net/arp") or ""):gmatch("[^\n]+") do
      local ip, m = line:match("^(%d+%.%d+%.%d+%.%d+)%s+%S+%s+%S+%s+(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
      if ip and m:lower() == mac then l[#l + 1] = ip end
    end
    for line in (sys.sh("ip -6 neigh show") or ""):gmatch("[^\n]+") do
      local ip, m = line:match("^(%x[%x:]*) .-lladdr (%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
      if ip and m:lower() == mac and not ip:lower():match("^fe[89ab]") then l[#l + 1] = ip end
    end
    return l
  end

  function H.block(a)
    if ap() then return nil, AP_MODE end
    local b, why = sys.loadjson_checked(DATA .. "/blocked.json"); if not b then return nil, why end
    local had = b[a.mac]
    b[a.mac] = true
    if not sys.writef(DATA .. "/blocked.json", json.stringify(b)) then return nil, "storage_write" end
    local ok, err = pcall(function()
      local fw = probe("fw")
      fw:block(a.mac, fw.flush and addrs(a.mac) or nil)
    end)
    if not ok then
      b[a.mac] = had
      sys.writef(DATA .. "/blocked.json", json.stringify(b))
      error(err)
    end
    -- kick it off Wi-Fi so flows already in the hardware fast path are dropped too
    pcall(function() probe("wifi"):kick(a.mac) end)
    touch()
    return { ok = true, blocked = true }
  end

  function H.unblock(a)
    local b, why = sys.loadjson_checked(DATA .. "/blocked.json"); if not b then return nil, why end
    local had = b[a.mac]
    b[a.mac] = nil
    if not sys.writef(DATA .. "/blocked.json", json.stringify(b)) then return nil, "storage_write" end
    local ok, err = pcall(function() probe("fw"):unblock(a.mac) end)
    if not ok then
      b[a.mac] = had
      sys.writef(DATA .. "/blocked.json", json.stringify(b))
      error(err)
    end
    touch()
    return { ok = true, blocked = false }
  end

  function H.kick(a) probe("wifi"):kick(a.mac); return { ok = true, kicked = true } end
  function H.device_privacy(a) return require("lookout.analytics.privacy").set(ctx.collector, a.mac, a.enabled) end
  function H.erase_history(a) return require("lookout.analytics.privacy").erase(ctx.collector, a.mac) end
  function H.reset_all() return require("lookout.analytics.privacy").erase_all(ctx.collector) end

  function H.rename(a)
    local names, why = sys.loadjson_checked(DATA .. "/names.json"); if not names then return nil, why end
    local name = a.name or ""
    if name == "" then names[a.mac] = nil else names[a.mac] = name end
    -- Keep plain MAC keys readable by older releases. Save all edits in one write.
    if a.device_type then names["type:" .. a.mac] = a.device_type ~= "auto" and a.device_type or nil end
    if a.icon ~= nil then
      names["icon:" .. a.mac] = a.icon ~= "" and a.icon or nil
      if a.icon ~= "" then
        local bytes = 0
        for k, v in pairs(names) do
          if type(k) == "string" and k:match("^icon:") and type(v) == "string" then bytes = bytes + #v end
        end
        if bytes > 256 * 1024 then return nil, "icons_full" end
      end
    end
    if not sys.writef(DATA .. "/names.json", json.stringify(names)) then return nil, "storage_write" end
    touch()
    return { ok = true, name = name }
  end

  -- the networks a router on stock firmware serves (lans.lua, from the net probe's topology); nil
  -- on the vendor path (one LAN) and on an access point
  local function nets()
    if ap() or not cfg.lan then return nil end
    local ok, net = pcall(probe, "net")
    if not ok or type(net) ~= "table" or not net.read_topology then return nil end
    local ok2, t = pcall(net.topology, net)
    return ok2 and type(t) == "table" and require("lookout.lans").list(t.segments, cfg.lan) or nil
  end

  -- 30 s of the device's traffic into <run>/cap-<mac>.pcap (op=pcap serves it). On the LAN's
  -- device for an address inside the LAN; on another network the router serves, that network's
  -- device; a device with IPv6 addresses only (no ip) by its MAC, on the network it was seen on.
  function H.capture(a)
    local dev, filter
    if a.ip then
      -- every network: the one whose subnet holds the address most closely (a guest 10.5.0.0/24
      -- inside a main LAN of 10.0.0.0/8 is the guest's); else the main LAN as before
      local g = require("lookout.lans").find(nets(), a.ip)
      if g then dev = g.ifname
      elseif require("lookout.config").in_lan(cfg, a.ip) then dev = cfg.lan
      else return nil, "ip" end
      filter = "host " .. a.ip
    else
      local ns = nets()
      if not ns then return nil, "ip" end
      local okh, hp = pcall(probe, "hosts")
      local okn, l = pcall(function() return hp:neighbours({ family = 6 }) end)
      for _, n in ipairs(okh and okn and type(l) == "table" and l or {}) do
        if n.mac == a.mac and ns.byif[n.ifname] then dev = n.ifname; break end
      end
      if not dev then return nil, "ip" end
      filter = "ether host " .. a.mac
    end
    if not dev or not tostring(dev):match("^[%w%.%-_@]+$") then return nil, "no_lan" end
    local id = a.mac:gsub(":", "")
    local f = RUN .. "/cap-" .. id .. ".pcap"
    sys.exec("rm -f " .. RUN .. "/cap-*.pcap; (tcpdump -i " .. dev .. " -s 256 -c 30000 -U -w " .. f .. " " .. filter ..
               " >/dev/null 2>&1 & P=$!; sleep 30; kill $P 2>/dev/null) </dev/null >/dev/null 2>&1 &")
    return { ok = true, ready_in = 31, file = "cap-" .. id .. ".pcap" }
  end

  function H.adblock(a)
    if ap() then return nil, AP_MODE end
    local ab = probe("adblock")
    if ab.read_only then return nil, ADGUARD end
    local ok, why = ab:set(a.on)
    if ok == nil and why then return nil, why end
    touch()
    return { ok = true, on = a.on }
  end

  function H.adblock_update()
    if ap() then return nil, AP_MODE end
    local ab = probe("adblock")
    if ab.read_only then return nil, ADGUARD end
    ab:update()
    return { ok = true }
  end

  function H.geo_update()
    local out = sys.run_for("LOOKOUT_BASE='" .. BASE .. "' lua '" .. BASE .. "/cli.lua' geo update 2>&1", M.GEO_S) or ""
    if out:match("saved") or out:match("verified") then touch(); return { ok = true } end
    -- the CLI's own advice (--sha256, --no-verify) is for a person at the shell, not for the page
    if out:match("no checksum") then return nil, "geo_unpublished" end
    return nil, "geo_failed"
  end

  -- what "Update now" needs: the environment, and the last check (op=update in api.lua reads the same)
  local function update_env()
    local CONFIG = require "lookout.config"
    local P = cfg.P or (type(cfg.profile) == "string" and CONFIG.profile(cfg.profile)) or nil
    return require("lookout.remote.common").env({ sys = sys, cfg = cfg, base = BASE, run = RUN }),
           { doc = sys.loadjson(RUN .. "/update.json", nil), finds = P and P.installer_finds, setup_done = CONFIG.setup_complete(cfg) }
  end
  function H.update_check()
    local env = "LOOKOUT_BASE='" .. BASE .. "' "
    for _, k in ipairs({ "LOOKOUT_UPDATE_SITE", "LOOKOUT_UPDATE_RAW" }) do   -- (tests)
      local v = sys.getenv(k); if v and v:match("^https?://[%w%.%-:/]+$") then env = env .. k .. "='" .. v .. "' " end
    end
    local out = sys.run_for(env .. "lua '" .. BASE .. "/cli.lua' update check --json 2>/dev/null", M.UPDATE_S) or ""
    local ok, doc = pcall(json.parse, out)
    if not ok or type(doc) ~= "table" or not doc.v then return nil, "update_failed" end
    -- the page takes this answer in place of op=update's, so it carries "install" too: without it
    -- the dialog hid Update now until the page next read op=update
    local ok2, inst = pcall(function() local E, o = update_env(); return require("lookout.update_install").view(E, o) end)
    if ok2 then doc.install = inst end
    return doc
  end

  function H.update_install()
    local E, o = update_env()
    local id, why = require("lookout.update_install").start(E, o)
    -- why: dev | no_update | setup | kind | running | spawn (the page words each)
    if not id then return nil, "update_" .. tostring(why) end
    return { ok = true, id = id }
  end

  function H.adguard_install()
    if ap() then return nil, AP_MODE end
    local r, why, detail = require("lookout.adguard_setup").install({ cfg = cfg, base = BASE, data = DATA, run = RUN })
    if not r then return nil, "adguard_" .. tostring(why), detail end
    return r
  end
  function H.adguard_remove()
    local r, why = require("lookout.adguard_setup").remove({ cfg = cfg, base = BASE, data = DATA, run = RUN })
    if not r then return nil, "adguard_" .. tostring(why) end
    return r
  end
  function H.adguard_drop_list()
    local r, why = require("lookout.adguard_setup").drop_extra(cfg)
    if not r then return nil, "adguard_" .. tostring(why) end
    return r
  end
  function H.adguard_login()
    local r, why = require("lookout.adguard_setup").login(cfg)
    if not r then return nil, "adguard_" .. tostring(why) end
    return r
  end
  function H.dns_provider(a)
    if ap() then return nil, AP_MODE end
    local r, why = require("lookout.dns_provider").apply({ cfg = cfg, base = BASE, data = DATA, run = RUN }, a.provider)
    if not r then return nil, why or "dns_write" end
    touch()
    return r
  end

  function H.adblock_allow(a)
    if ap() then return nil, AP_MODE end
    local ab = probe("adblock")
    if ab.read_only then return nil, ADGUARD end
    local ok, why = ab:allow(a.domain, a.allow ~= false)
    if not ok then return nil, why or "domain" end
    return { ok = true, allowed = a.allow ~= false }
  end

  function H.adblock_deny(a)
    if ap() then return nil, AP_MODE end
    local ab = probe("adblock")
    if ab.read_only then return nil, ADGUARD end
    if not ab.deny then return nil, "unsupported" end
    local ok, why = ab:deny(a.domain, a.block ~= false)
    if not ok then return nil, why or "domain" end
    return { ok = true, blocked = a.block ~= false }
  end

  -- Wi-Fi coverage rooms (www/wifi.js)
  local function save_rooms(W)
    if not sys.writef(DATA .. "/wifi.json", json.stringify(W)) then return nil, "storage_write" end
    return W
  end
  local function find(W, n) for i, r in ipairs(W.rooms) do if r.n == n then return i end end end
  function H.wifi_save(a)
    local W, why = M.read_rooms(DATA); if not W then return nil, why end
    if not a.only and (not a.band or not a.sig or a.sig < -100 or a.sig > -10) then return nil, "reading" end
    local i = find(W, a.room)
    if not i then
      if #W.rooms >= 16 then return nil, "16 rooms at most" end
      W.rooms[#W.rooms + 1] = { n = a.room, r = {} }; i = #W.rooms
    end
    local r = W.rooms[i]; if type(r.r) ~= "table" then r.r = {} end
    if not a.only then
      r.r[a.band] = { sig = math.floor(a.sig + .5), link = a.link and math.floor(a.link) or nil,
                      rt = a.rt and math.floor(a.rt * 10 + .5) / 10 or nil, dev = a.dev, t = sys.time(), node = a.node }   -- (node: measured by that access point)
    end
    return save_rooms(W)
  end
  function H.wifi_del(a)
    local W, why = M.read_rooms(DATA); if not W then return nil, why end
    local i = find(W, a.room); if i then table.remove(W.rooms, i); return save_rooms(W) end
    return W
  end

  -- Settings switches (config.FEATURES), written to UCI or lookout.conf
  function H.features(a)
    local CONFIG = require "lookout.config"
    local done = {}
    for k, v in pairs(a.set) do
      local ok, err = CONFIG.set_feature(BASE, k, v)
      if not ok then return nil, err end
      done[k] = v
    end
    touch()
    return { ok = true, features = done }
  end

  function H.reload() touch(); return { ok = true } end

  -- Other lookouts (peers.lua): on, this id at this address is the owner's box and goes in the
  -- header menu. Only an entry the collector lists (or turned away from a full list) at that
  -- moment, <run>/peers.found.json, and with the port and path the page's row showed (`url`):
  -- "gone" otherwise (the row has since left, or now answers with another port or path). One
  -- address an id: an id confirmed at another address moves only when `replace` names that
  -- address ("moved" otherwise: the page says "use this address instead of ..."). Off: removed
  -- (only while it is still at that address). The collector is the one writer of
  -- <data>/peers.json: this leaves the change in <run> (peers.request) and touches <run>/reload,
  -- and the collector applies it at the end of its cycle, checked again against what it lists
  -- then. The answer says it was taken (queued); the next state shows it.
  function H.peer_confirm(a)
    local P = require "lookout.peers"
    if not P.private(a.addr) then return nil, "addr" end
    local hello = sys.loadjson(RUN .. "/hello.json", nil)
    local nets = type(hello) == "table" and type(hello.nets) == "table" and hello.nets or nil
    local c = P.read_confirmed(DATA .. "/peers.json", nets)
    local r = { id = a.id, addr = a.addr, on = a.on }
    if a.on then
      if not a.url then return nil, "url" end
      local at = P.found(sys.loadjson(RUN .. "/peers.found.json", nil), sys.age(RUN .. "/peers.found.json"), a.id, a.addr)
      if not at or P.url(a.addr, at.port, at.path) ~= a.url then return nil, "gone" end
      local old = c[a.id]
      if old and old.addr ~= a.addr and a.replace ~= old.addr then return nil, "moved" end
      if not old then
        local n = 0; for _ in pairs(c) do n = n + 1 end
        if n >= P.MAX_CONFIRMED then return nil, "full" end
      end
      r.port, r.path, r.replace = at.port, at.path, a.replace
    end
    local ok, err = P.request(RUN, r)
    if not ok then return nil, err end
    touch()
    return { ok = true, id = a.id, addr = a.addr, confirmed = a.on, queued = true }
  end

  -- Access points (nodes.lua): one `config ap` section each, written here (the collector reads
  -- them at its next reload, and writes only the MAC it latches for one added by address).
  -- Identity is the MAC; an address is kept with it as where it was (the router looks it up again
  -- each round; a static address with no lease is still found after a reboot). A typed address
  -- alone gets the MAC the neighbour table holds for it now, when it holds one. With a MAC, an
  -- address that fails the checks is left out rather than refused. Refused: no MAC and no address
  -- ("need"), a group or empty MAC ("mac"), a typed address outside the private networks or not a
  -- host's address on this LAN ("addr"), this box's own ("self"), a blocked device ("blocked":
  -- it would leave Blocked devices with no Unblock), one already listed by its MAC or its address
  -- ("exists"), more than nodes.MAX ("full"); an id not listed ("gone").
  local AP_ORDER = { "id", "name", "mac", "address", "source", "user", "port" }
  local function ap_sections()
    local S = require "lookout.settings"
    local st = S.load(BASE)
    return S, st, S.sections(st, "ap")
  end
  local function ap_find(secs, id) for _, s in ipairs(secs) do if type(s.o.id) == "string" and s.o.id:lower() == id then return s end end end
  local function ap_id(secs)
    local raw = ((sys.readf("/proc/sys/kernel/random/uuid") or ""):gsub("[^%x]", "")):lower()
    for i = 1, 8 do
      local id = raw:sub(i * 2 - 1, i * 2 + 6)
      if #id < 8 then id = string.format("%08x", (math.floor(sys.now() * 1000) + i * 7919) % 4294967296) end
      if not ap_find(secs, id) then return id end
    end
  end
  -- (each under the settings lock the collector takes to write a latched MAC: nodes.locked)
  local function locked(fn) return require("lookout.nodes").locked(RUN, fn) end
  local function add(a, mac, addr)
    local N = require "lookout.nodes"
    local S, st, secs = ap_sections()
    local listed = N.read_aps(secs)
    for _, x in ipairs(listed) do
      -- the same box: its MAC, or (one of the two known only by an address) its address
      if (mac and x.mac == mac) or (addr and x.address == addr and not (mac and x.mac)) then return nil, "exists" end
    end
    -- (the entries the collector reads: a hand-made duplicate or broken one does not take a place)
    if #listed >= N.MAX then return nil, "full" end
    local id = ap_id(secs)
    if not id then return nil, "busy" end
    S.put(st, "ap_" .. id, "ap", { id = id, name = a.name, mac = mac, address = addr, source = "none" }, nil, AP_ORDER)
    local ok, err = S.commit(st)
    if not ok then return nil, err end
    touch()
    return { ok = true, id = id, name = a.name }
  end
  function H.ap_add(a)
    local N = require "lookout.nodes"
    if not a.mac and not a.addr then return nil, "need" end
    local mac = a.mac and N.mac_ok(a.mac)
    if a.mac and not mac then return nil, "mac" end
    local addr
    if a.addr then
      local why; addr, why = N.lan_ok(a.addr, cfg.lan_ip, cfg.lan_mask)
      if not addr and not mac then return nil, why end
    end
    mac = mac or (addr and N.arp_mac(addr, ctx.arp))
    if mac and loadjson(DATA .. "/blocked.json")[mac] then return nil, "blocked" end
    return locked(function() return add(a, mac, addr) end)
  end
  function H.ap_rename(a)
    return locked(function()
      local S, st, secs = ap_sections()
      local s = ap_find(secs, a.id)
      if not s then return nil, "gone" end
      -- (an option edited by hand into something the file cannot hold, a quote or a line break, is
      -- left out rather than refused: the rename still works)
      local o = {}
      for k, v in pairs(s.o) do if type(k) == "string" and k:match("^[%w_]+$") and type(v) == "string" and not v:find("['\r\n]") then o[k] = v end end
      o.id, o.name = a.id, a.name
      local put = pcall(S.put, st, "ap_" .. a.id, "ap", o, s.key, AP_ORDER)
      if not put then return nil, "busy" end
      local ok, err = S.commit(st)
      if not ok then return nil, err end
      touch()
      return { ok = true, id = a.id, name = a.name }
    end)
  end
  -- the address an access point is asked at (one that moved): a home network address, not
  -- another one's; its MAC stays, so the neighbour table can still follow it
  function H.ap_addr(a)
    local addr, why = require("lookout.nodes").lan_ok(a.addr, cfg.lan_ip, cfg.lan_mask)
    if not addr then return nil, why end
    return locked(function()
      local S, st, secs = ap_sections()
      local s = ap_find(secs, a.id)
      if not s then return nil, "gone" end
      for _, x in ipairs(secs) do
        if x ~= s and x.o.address == addr then return nil, "exists" end
      end
      local o = {}
      for k, v in pairs(s.o) do if type(k) == "string" and k:match("^[%w_]+$") and type(v) == "string" and not v:find("['\r\n]") then o[k] = v end end
      o.id, o.address = a.id, addr
      local put = pcall(S.put, st, "ap_" .. a.id, "ap", o, s.key, AP_ORDER)
      if not put then return nil, "busy" end
      local ok, err = S.commit(st)
      if not ok then return nil, err end
      touch()
      return { ok = true, id = a.id, addr = addr }
    end)
  end
  -- an access point's sign-in (apfeed.lua): the password in <pass_dir>/ap-<id>.pass, root's
  -- alone (ap-poll.lua reads nothing else); the page shows the command with its hash only
  local PASS = ctx.pass_dir or cfg.ap_pass_dir or "/etc/lookout"
  local function pass_file(id) return PASS .. "/ap-" .. id .. ".pass" end
  -- lookout's pairing token for it (a feeder): a secret of its own, never the sign-in's password
  local function token_file(id) return PASS .. "/ap-" .. id .. ".token" end
  -- the SSH link (aplink.lua): the setup command's one-time secret until the box proves it, then
  -- the box's pinned key
  local function pair_file(id) return PASS .. "/ap-" .. id .. ".pair" end
  local function hostkey_file(id) return PASS .. "/ap-" .. id .. ".hostkey" end
  local function ssh_made(id) return sys.stat(pair_file(id)) ~= nil or sys.stat(hostkey_file(id)) ~= nil end
  local function had_signin(s, id) return s.o.source == "ubus" or s.o.source == "lookout" or sys.stat(pass_file(id)) ~= nil or sys.stat(token_file(id)) ~= nil or ssh_made(id) end
  -- the line that takes the sharing off the access point: lookout's own (a feeder), else the SSH
  -- link's (which also takes an older password sign-in off), else the sign-in
  local function removal_for(s, id)
    if s.o.source == "lookout" then return require("lookout.feedc").removal_command({ ssh = s.o.transport == "ssh" or (id and ssh_made(id)) }) end
    if s.o.transport == "ssh" or (id and ssh_made(id)) then return require("lookout.aplink").removal_command() end
    return require("lookout.aps").removal_command()
  end
  -- this router's SSH key for the access points (made once; dropbear's format, root's alone) and
  -- its public half, when this router has dropbear's client: nil means the password sign-in over
  -- HTTP is the only way (ctx.ssh = false in tests; { dbclient, keygen } paths otherwise)
  local function ssh_pub()
    local L = require "lookout.aplink"
    if ctx.ssh == false then return nil end
    local o = type(ctx.ssh) == "table" and ctx.ssh or {}
    local dbc, kg = o.dbclient or L.DBCLIENT, o.keygen or L.KEYGEN
    if not sys.stat(dbc) or not sys.stat(kg) then return nil end
    if not L.client_ok(sys.run("'" .. dbc:gsub("'", "") .. "' -V 2>&1")) then return nil end
    local key = PASS .. "/" .. L.KEY
    if not sys.stat(PASS) then sys.exec("umask 077; mkdir -p '" .. PASS:gsub("'", "") .. "'") end
    if not sys.stat(key) then sys.exec("umask 077; " .. kg .. " -t ed25519 -f '" .. key:gsub("'", "") .. "' >/dev/null 2>&1") end
    local pub = (sys.sh(kg .. " -y -f '" .. key:gsub("'", "") .. "' 2>/dev/null") or ""):match("\n?(ssh%-ed25519 [%w%+/=]+)")
    return L.pubkey_ok(pub) and pub or nil
  end
  local function random_hex()
    local f = io.open("/dev/urandom", "rb")
    local r = f and f:read(16); if f then f:close() end
    if not r or #r ~= 16 then return nil end
    return (r:gsub(".", function(ch) return string.format("%02x", ch:byte()) end))
  end
  local function forget(id)
    local A = require "lookout.aps"
    A.forget(id, RUN, PASS)
    sys.remove(RUN .. "/ap/" .. id .. ".check")
  end
  function H.ap_remove(a)
    return locked(function()
      local S, st, secs = ap_sections()
      local s = ap_find(secs, a.id)
      if not s then return nil, "gone" end
      local signin = had_signin(s, a.id)
      local removal = signin and removal_for(s, a.id) or nil
      S.delete(st, s.key)
      local ok, err = S.commit(st)
      if not ok then return nil, err end
      -- its sign-in goes with it: the password, the session and what it said last
      forget(a.id)
      touch()
      return { ok = true, id = a.id, removed = true, removal = removal }
    end)
  end

  -- Show which devices are on it: a read-only sign-in for this access point (128 random bits;
  -- the hash for the command). Runs in command-job.lua (spec.background). The settings are not
  -- touched: the owner runs the command on the access point, then Check (ap_check) starts the polls.
  -- Over SSH when this router has dropbear's client (aplink.lua): this router's key and a one-time
  -- secret go in the command; the secret stays (<pass_dir>/ap-<id>.pair, root's alone) until the
  -- box proves it, so the command shown again keeps working. renew (Connect again, after the box's
  -- key changed): the pinned key goes and a new secret is made. -> { command, transport = "ssh" }
  -- Else the read-only password sign-in over HTTP below (transport = "http").
  function H.ap_setup(a)
    if ap() then return nil, AP_MODE end
    local A = require "lookout.aps"
    local secs = select(3, ap_sections())
    local s = ap_find(secs, a.id)
    if not s then return nil, "gone" end
    if not require("lookout.nodes").mac_ok(s.o.mac) then return nil, "mac" end
    local pub = ssh_pub()
    if pub then
      local L = require "lookout.aplink"
      local had = not a.renew and sys.readf(pair_file(a.id))
      had = had and had:match("^(%x+)%s*$")
      local secret = L.secret_ok(had) and had or random_hex()
      if not secret then return nil, "no random source" end
      if secret ~= had or a.renew then
        local ok, why2 = locked(function()
          if not ap_find(select(3, ap_sections()), a.id) then return nil, "gone" end
          if not sys.writef_private(pair_file(a.id), secret .. "\n") then return nil, "write" end
          if a.renew then sys.remove(hostkey_file(a.id)) end
          return true
        end)
        if not ok then return nil, why2 end
      end
      local cmd = L.setup_command({ pub = pub, secret = secret })
      if not cmd then return nil, "failed" end
      return { ok = true, id = a.id, command = cmd, transport = "ssh", renewed = a.renew and true or nil }
    end
    local user = (s.o.user and s.o.user:match("^[a-z][a-z0-9_]*$") and s.o.user ~= "root") and s.o.user or A.USER
    -- (the password, once made, is kept: the command shown again sets the same one, so showing it
    -- never breaks a sign-in that works, and running it after a firmware upgrade mends one)
    local had = sys.readf(pass_file(a.id))
    had = had and had:match("^(%x+)%s*$")
    local c, why = A.credentials(had)
    if not c then return nil, why end
    local cmd = A.setup_command({ hash = c.hash, user = user })
    if not cmd then return nil, "failed" end
    if c.password ~= had then
      -- (under the lock, the section looked up again: a Remove that ran meanwhile has deleted it,
      -- and a password written now would outlive it)
      local ok, why2 = locked(function()
        if not ap_find(select(3, ap_sections()), a.id) then return nil, "gone" end
        if not sys.stat(PASS) then sys.exec("umask 077; mkdir -p '" .. PASS:gsub("'", "") .. "'") end
        if not sys.writef_private(pass_file(a.id), c.password .. "\n") then return nil, "write" end
        -- (a session made with another password: the next poll signs in again)
        sys.remove(RUN .. "/ap/" .. a.id .. ".session")
        return true
      end)
      if not ok then return nil, why2 end
    end
    -- (no SSH client here any more: a link made before goes, so Check moves it to the password)
    if ssh_made(a.id) then
      local ok, why2 = locked(function() sys.remove(pair_file(a.id)); sys.remove(hostkey_file(a.id)); return true end)
      if not ok then return nil, why2 end
    end
    return { ok = true, id = a.id, user = user, command = cmd, transport = "http" }
  end

  -- Check: from now on the router asks it for its station list (source 'ubus'), and at once
  -- (<run>/ap/<id>.check); the page reads the outcome from nodes[] (last_poll, state)
  -- via: "ubus" (the default for one that shares none yet) or "lookout" (paired with ap_pair); a
  -- change of method keeps the node (its id), so no device is listed twice: only the poll's cursor
  -- or session goes
  -- SSH: transport 'ssh', its port 22 unless one is given, once the box's key is pinned (the
  -- password and session then go: the setup command took the password sign-in off the box), or
  -- for one with a secret made and no password or token to read it by meanwhile. A box that still
  -- has those stays on HTTP until it proves the secret (ap-poll.lua tries the link beside it), so
  -- showing the command never breaks a sign-in that works.
  function H.ap_check(a)
    if ap() then return nil, AP_MODE end
    if not sys.stat(pass_file(a.id)) and not sys.stat(token_file(a.id)) and not ssh_made(a.id) then return nil, "setup" end
    return locked(function()
      local S, st, secs = ap_sections()
      local s = ap_find(secs, a.id)
      if not s then return nil, "gone" end
      if not require("lookout.nodes").mac_ok(s.o.mac) then return nil, "mac" end
      local via = a.via or (s.o.source == "lookout" and "lookout" or "ubus")
      local want = via == "lookout" and "lookout" or "ubus"
      local pinned = sys.stat(hostkey_file(a.id)) ~= nil
      local http = sys.stat(want == "lookout" and token_file(a.id) or pass_file(a.id)) ~= nil
      local ssh = pinned or (ssh_made(a.id) and not http)
      -- (its secret must be there: the sign-in's password, the SSH link's, or the pairing token)
      if not ssh and not http then return nil, "setup" end
      local tr = ssh and "ssh" or nil
      if s.o.source ~= want or (a.port and tostring(a.port) ~= s.o.port) or s.o.transport ~= tr then
        local o = {}
        for k, v in pairs(s.o) do if type(k) == "string" and k:match("^[%w_]+$") and type(v) == "string" and not v:find("['\r\n]") then o[k] = v end end
        local was = o.source
        o.id, o.source = a.id, want
        local port = tonumber(o.port)
        port = port and port >= 1 and port <= 65535 and port == math.floor(port) and port or nil
        local was_tr = o.transport
        if want == "lookout" then
          o.user, o.transport = nil, tr
          o.port = tostring(a.port or (was == "lookout" and was_tr == tr and port) or (ssh and 22 or 8080))
        elseif ssh then
          o.user, o.transport = nil, "ssh"
          o.port = tostring(a.port or (was == "ubus" and was_tr == "ssh" and port) or 22)
        else
          o.transport = nil
          o.user = (o.user and o.user:match("^[a-z][a-z0-9_]*$") and o.user ~= "root") and o.user or "lookout"
          o.port = tostring(a.port or (was == "ubus" and was_tr ~= "ssh" and port) or 80)
        end
        local put = pcall(S.put, st, "ap_" .. a.id, "ap", o, s.key, AP_ORDER)
        if not put then return nil, "busy" end
        local ok, err = S.commit(st)
        if not ok then return nil, err end
        if was ~= want or was_tr ~= o.transport then sys.remove(RUN .. "/ap/" .. a.id .. ".session"); sys.remove(RUN .. "/ap/" .. a.id .. ".cursor") end
        -- (over SSH now: the password is of no use, and the box no longer accepts it)
        if pinned then sys.remove(pass_file(a.id)) end
      end
      sys.mkdir(RUN .. "/ap")
      sys.writef(RUN .. "/ap/" .. a.id .. ".check", "1")
      touch()
      return { ok = true, id = a.id, asked = sys.time() }
    end)
  end

  -- What a box runs, asked before the Add dialog offers a way to connect it: one unsigned
  -- `list hostapd.*` at http://<addr>/ubus (aps.lua classify_probe: OpenWrt's JSON-RPC answers
  -- even without a session), and when that is not it, its front page (LuCI's, without the ubus
  -- plugin) or whether it takes connections on 443 only. Nothing is signed, no redirect is
  -- followed, every read is capped. -> { ok, runs }
  --   runs: "openwrt" (its device list can be read) | "luci" (OpenWrt, no device list over the
  --   web) | "https" (its web page is HTTPS only) | "other" (a web page, not OpenWrt's) | "none"
  --   (no web page: nothing to tell)
  function H.ap_probe(a)
    if ap() then return nil, AP_MODE end
    local addr, why = require("lookout.nodes").lan_ok(a.addr, cfg.lan_ip, cfg.lan_mask)
    if not addr then return nil, why end
    local A, ask = require "lookout.aps", ctx.ask or sys.ask
    local function http(text)
      local raw, err = ask(addr, 80, text, { wait = 2, max = 16384 })
      if not raw then return { err = err } end
      return A.http_response(raw) or { status = 0 }
    end
    local st = A.classify_probe(http(A.http_request(addr, 80, A.probe_body())))
    if st == "ubus" then return { ok = true, runs = "openwrt" } end
    if st == "https_only" then return { ok = true, runs = "https" } end
    if st == "down" then
      return { ok = true, runs = ask(addr, 443, nil, { wait = 2 }) and "https" or "none" }
    end
    -- a web page, not the JSON-RPC: LuCI's front page or its redirect says OpenWrt
    local r = http("GET / HTTP/1.0\r\nHost: " .. addr .. "\r\nUser-Agent: lookout\r\nConnection: close\r\n\r\n")
    local loc, body = (r.location or ""):lower(), (r.body or ""):sub(1, 8192):lower()
    if r.status and r.status >= 300 and r.status < 400 and loc:match("^https:") then return { ok = true, runs = "https" } end
    if loc:find("cgi-bin/luci", 1, true) or body:find("cgi-bin/luci", 1, true) or body:find("luci", 1, true) or body:find("openwrt", 1, true) then
      return { ok = true, runs = "luci" }
    end
    return { ok = true, runs = "other" }
  end

  -- Stop showing which devices are on it: back to a ping only; the password, session and last
  -- answer go; the answer carries the command that takes the sign-in off the access point
  function H.ap_unlink(a)
    return locked(function()
      local S, st, secs = ap_sections()
      local s = ap_find(secs, a.id)
      if not s then return nil, "gone" end
      local removal = removal_for(s, a.id)
      if s.o.source == "ubus" or s.o.source == "lookout" then
        local o = {}
        for k, v in pairs(s.o) do if type(k) == "string" and k:match("^[%w_]+$") and type(v) == "string" and not v:find("['\r\n]") then o[k] = v end end
        o.id, o.source, o.user, o.port, o.transport = a.id, "none", nil, nil, nil
        local put = pcall(S.put, st, "ap_" .. a.id, "ap", o, s.key, AP_ORDER)
        if not put then return nil, "busy" end
        local ok, err = S.commit(st)
        if not ok then return nil, err end
      end
      forget(a.id)
      touch()
      return { ok = true, id = a.id, removal = removal }
    end)
  end

  -- Install lookout on it: a 128-bit token, kept here (<pass_dir>/ap-<id>.token, root's alone, the
  -- file ap-poll.lua reads for it); the access point is given only its SHA-256 (`code`), in the
  -- command. Its own secret: never the device-list sign-in's password (which stays valid on the
  -- access point, and must not go over plain HTTP as a bearer). A token already there is kept, so
  -- the command shown again never breaks a pairing that works; renew (Connect again) makes a new
  -- one, and the old one stops working at once. Refused (`cannot_host`; the page says why from the
  -- same specs in nodes[]: model.js apCanHost) when its last known specs (<run>/ap/<id>.specs,
  -- apfeed.lua) say lookout does not fit on it (aps.can_host); with none known the command checks
  -- on the box before it downloads anything. Cheap: no job.
  function H.ap_pair(a)
    if ap() then return nil, AP_MODE end
    local s = ap_find(select(3, ap_sections()), a.id)
    if not s then return nil, "gone" end
    if not require("lookout.nodes").mac_ok(s.o.mac) then return nil, "mac" end
    local sp = sys.loadjson(RUN .. "/ap/" .. a.id .. ".specs", nil)
    local fit = require("lookout.aps").can_host(type(sp) == "table" and sp or nil)
    if fit.ok == false then return nil, "cannot_host" end
    local had = not a.renew and sys.readf(token_file(a.id))
    had = had and had:match("^(%x+)%s*$")
    local tok = had and #had == 32 and had:lower() or nil
    if not tok then
      local f = io.open("/dev/urandom", "rb")
      local r = f and f:read(16); if f then f:close() end
      if not r or #r ~= 16 then return nil, "no random source" end
      tok = r:gsub(".", function(ch) return string.format("%02x", ch:byte()) end)
      local ok, why = locked(function()
        if not ap_find(select(3, ap_sections()), a.id) then return nil, "gone" end
        if not sys.stat(PASS) then sys.exec("umask 077; mkdir -p '" .. PASS:gsub("'", "") .. "'") end
        if not sys.writef_private(token_file(a.id), tok .. "\n") then return nil, "write" end
        return true
      end)
      if not ok then return nil, why end
    end
    local code = require("lookout.sync.sha256").hex(tok)
    local ver = (sys.readf(BASE .. "/VERSION") or ""):match("^%s*(%d+%.%d+%.%d+)")
    -- (and the SSH link, when this router has dropbear's client: the feed is then read over SSH)
    local link
    local pub = ssh_pub()
    if pub then
      local had2 = not a.renew and sys.readf(pair_file(a.id))
      had2 = had2 and had2:match("^(%x+)%s*$")
      local secret = require("lookout.aplink").secret_ok(had2) and had2 or random_hex()
      if not secret then return nil, "no random source" end
      if secret ~= had2 or a.renew then
        local ok, why = locked(function()
          if not ap_find(select(3, ap_sections()), a.id) then return nil, "gone" end
          if not sys.writef_private(pair_file(a.id), secret .. "\n") then return nil, "write" end
          if a.renew then sys.remove(hostkey_file(a.id)) end
          return true
        end)
        if not ok then return nil, why end
      end
      link = { pub = pub, secret = secret }
    elseif ssh_made(a.id) then
      -- (no SSH client here any more: the feed goes back to HTTP with the token)
      local ok, why = locked(function() sys.remove(pair_file(a.id)); sys.remove(hostkey_file(a.id)); return true end)
      if not ok then return nil, why end
    end
    local cmd = require("lookout.feedc").setup_command({ code = code, version = ver, link = link })
    if not cmd then return nil, "failed" end
    return { ok = true, id = a.id, code = code, command = cmd, renewed = a.renew and true or nil, transport = link and "ssh" or "http" }
  end

  -- on an access point that runs lookout with its dashboard: share its devices with the main router
  -- (the code is the hash of the main router's token: this box keeps only that), or stop
  local FD = function() return require "lookout.feeder" end
  local function web_group()
    return require("lookout.settings").load(BASE).src == "uci" and ("\n" .. (sys.readf("/etc/group") or "")):find("\nlookout:", 1, true) and "lookout" or nil
  end
  function H.feed_pair(a)
    if not ap() then return nil, "router_mode" end
    local ok, why = FD().store(FD().hash_path(cfg), a.code, web_group())
    if not ok then return nil, why end
    touch()
    return { ok = true, paired = true }
  end
  function H.feed_unpair()
    sys.remove(FD().hash_path(cfg))
    touch()
    return { ok = true, paired = false }
  end

  return H
end

M.handlers = M.new

return M
