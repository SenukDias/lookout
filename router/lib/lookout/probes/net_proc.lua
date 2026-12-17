-- probes/net_proc: interface counters (/proc/net/dev), the WAN address and peer (ifconfig),
-- and ping. Phase 5 adds net_ubus next to it.
-- Probe interface (plan section 4):
--   net_p:topology()  -> { wan = { ifname, l3_ifname, phys_ifname, proto, up, since, ip4, ip6, prefix6,
--                                  gateway, peer, dns = {} },
--                          segments = { { id, ifname, role, ip4, cidr4, prefixes6 = {} } },
--                          mode = "router" | "ap", why, uplink = { ifname, ip4, gateway } (ap) }
--   net_p:counters()  -> { [ifname] = { rx_bytes, tx_bytes, rx_packets, tx_packets } }
--   net_p:ping(host)  -> round trip in ms, or nil   (not in section 4; the latency figures)
-- Interface names come from cfg (wan, lan, lan_ip, lan_mask); this probe discovers nothing.
-- Plain functions (parsers, pinned by tests):
--   netdev()        -> { [ifname] = { rx, tx, rxp, txp } }   bytes / packets, from /proc/net/dev
--   peer(ifname)    -> point-to-point peer (PPP: the ISP's gateway), or nil
--   addr(ifname)    -> IPv4 address of the interface, or nil
--   addr_of(ifname) -> IPv4 address and mask, with an iproute2 fallback
--   parse_ifconfig(text) -> { ip4, peer, mask, up }
--   cidr(ip, bits)  -> "a.b.c.0/bits"
--   ping(host)      -> round trip in ms, or nil
local sys = require "lookout.sys"
local uci = require "lookout.uci"
local readf, sh = sys.readf, sys.sh
local sfind, smatch, ssub, sgmatch = string.find, string.match, string.sub, string.gmatch
local max, min, floor = math.max, math.min, math.floor
local tconcat, tsort = table.concat, table.sort
local tonumber, type, setmetatable = tonumber, type, setmetatable

local M = { DOMAIN = "net", SRC = "proc" }

local NETDEV_PAT = "^[ \t]*([%w%._%-]+):[ \t]*(%d+)[ \t]+(%d+)[ \t]+%d+[ \t]+%d+[ \t]+%d+[ \t]+%d+[ \t]+%d+[ \t]+%d+[ \t]+(%d+)[ \t]+(%d+)"

local function parse_netdev(text, raw)
  local t = {}
  if not text or text == "" then return t end
  local col = sfind(text, ":", 1, true)
  if not col then return t end
  local len, pos = #text, 1
  while pos <= len do
    local nl = sfind(text, "\n", pos, true)
    local lend = nl and (nl - 1) or len
    if col < pos then
      col = sfind(text, ":", pos, true)
      if not col then break end
    end
    if col <= lend then
      local ifn, rx, rxp, tx, txp = smatch(text, NETDEV_PAT, pos)
      if ifn then
        rx, rxp, tx, txp = tonumber(rx) or 0, tonumber(rxp), tonumber(tx) or 0, tonumber(txp)
        if raw then
          t[ifn] = { rx = rx, tx = tx, rxp = rxp, txp = txp }
        else
          t[ifn] = { rx_bytes = rx, tx_bytes = tx, rx_packets = rxp, tx_packets = txp }
        end
      else
        ifn = smatch(text, "^[ \t]*([%w%._%-]+):", pos)
        if ifn then
          local rx0, rxp0, tx0, txp0
          local i = 0
          for n in sgmatch(ssub(text, col + 1, lend), "%d+") do
            i = i + 1
            if i == 1 then rx0 = tonumber(n)
            elseif i == 2 then rxp0 = tonumber(n)
            elseif i == 9 then tx0 = tonumber(n)
            elseif i == 10 then txp0 = tonumber(n); break end
          end
          if raw then
            t[ifn] = { rx = rx0 or 0, tx = tx0 or 0, rxp = rxp0, txp = txp0 }
          else
            t[ifn] = { rx_bytes = rx0 or 0, tx_bytes = tx0 or 0, rx_packets = rxp0, tx_packets = txp0 }
          end
        end
      end
    end
    if not nl then break end
    pos = nl + 1
  end
  return t
end

function M.netdev()
  return parse_netdev(readf("/proc/net/dev"), true)
end

function M.parse_ifconfig(o)
  if not o or o == "" then return {} end
  return { ip4 = smatch(o, "inet%s+addr:(%S+)") or smatch(o, "inet%s+([%d.]+)"),
           peer = smatch(o, "P%-t%-P:(%S+)") or smatch(o, "destination%s+([%d.]+)"),
           mask = smatch(o, "Mask:(%S+)") or smatch(o, "netmask%s+(%S+)"),
           up = smatch(o, "%f[%w]UP%f[%W]") ~= nil }
end
local function valid_if(s) return type(s) == "string" and smatch(s, "^[%w%._%-@]+$") ~= nil end

-- Zero-fork live interface lookup via nixio.getifaddrs() (~13.5 us C syscall vs ~10 ms fork+exec ifconfig).
-- Used only when sys.replay == false (live mode); replay fixtures and mocked tests stay on sh("ifconfig ...").
local function ifaddr_live(ifname)
  if sys.replay ~= false then return nil end
  local getifaddrs = sys.getifaddrs
  if not getifaddrs then
    local nx = package.loaded.nixio
    getifaddrs = nx and nx.getifaddrs
  end
  if type(getifaddrs) ~= "function" then return nil end
  local list = getifaddrs()
  if type(list) ~= "table" then return nil end
  local res
  for i = 1, #list do
    local a = list[i]
    if a.name == ifname then
      local fl = a.flags
      local is_up = (fl and fl.up) == true
      if a.family == "inet" then
        return {
          ip4 = a.addr,
          mask = a.netmask,
          peer = (fl and fl.pointopoint) and a.dstaddr or nil,
          up = is_up,
        }
      elseif not res then
        res = { up = is_up }
      elseif is_up then
        res.up = true
      end
    end
  end
  return res or { up = false }
end

function M.peer(ifname)
  if not valid_if(ifname) then return nil end
  local i = ifaddr_live(ifname) or M.parse_ifconfig(sh("ifconfig " .. ifname))
  return i.peer
end
function M.addr(ifname)
  if not valid_if(ifname) then return nil end
  local i = ifaddr_live(ifname) or M.parse_ifconfig(sh("ifconfig " .. ifname))
  return i.ip4
end
function M.addr_of(ifname)
  if not valid_if(ifname) then return nil end
  local i = ifaddr_live(ifname)
  if i then
    if i.ip4 then return i.ip4, i.mask end
    return nil
  end
  i = M.parse_ifconfig(sh("ifconfig " .. ifname))
  if i.ip4 then return i.ip4, i.mask end
  return smatch(sh("ip -4 addr show dev " .. ifname), "inet (%d+%.%d+%.%d+%.%d+)/(%d+)")
end

function M.cidr(ip, bits)
  local o = {}
  for n in sgmatch(ip or "", "%d+") do o[#o + 1] = tonumber(n) end
  bits = tonumber(bits)
  if #o ~= 4 or not bits or bits < 0 or bits > 32 then return nil end
  local out = {}
  for i = 1, 4 do
    local keep = max(0, min(8, bits - (i - 1) * 8))
    local block = 2 ^ (8 - keep)
    out[i] = floor(o[i] / block) * block
  end
  return tconcat(out, ".") .. "/" .. bits
end

function M.ping(host)
  local o = sh("ping -c 1 -W 1 " .. host)
  return tonumber(smatch(o, "time=([%d%.]+)"))
end

------------------------------------------------------------------ probe interface
local P = {}
P.__index = P

function M.detect()
  if not readf("/proc/net/dev") then return 0, "no_proc_net_dev" end
  return 10, "proc"
end

function M.new(ctx) return setmetatable({ cfg = ctx.cfg }, P) end

function P:counters()
  return parse_netdev(readf("/proc/net/dev"), false)
end

function P:topology()
  local cfg = self.cfg
  local wan
  if cfg.wan then
    local i = ifaddr_live(cfg.wan) or M.parse_ifconfig(sh("ifconfig " .. cfg.wan))
    wan = { ifname = cfg.wan, l3_ifname = cfg.wan, up = i.up, ip4 = i.ip4, peer = i.peer, dns = {} }
  end
  local segs = {}
  if cfg.lan then
    segs[1] = { id = "lan", ifname = cfg.lan, role = "lan", ip4 = cfg.lan_ip, cidr4 = M.cidr(cfg.lan_ip, cfg.lan_mask), prefixes6 = {} }
    -- access point: the LAN bridge's forwarding table says which port each device is behind
    -- (hosts_fdb), and so which port leads to the main router. Its members, from the kernel.
    -- Only asked for on an access point: a router's reading stays as it was.
    if cfg.topology == "ap" and cfg.lan:match("^[%w%._%-]+$") then
      local m
      if sys.replay == false and sys.ls then
        m = sys.ls("/sys/class/net/" .. cfg.lan .. "/brif")
      else
        m = {}
        for n in sh("ls /sys/class/net/" .. cfg.lan .. "/brif"):gmatch("%S+") do m[#m + 1] = n end
      end
      if #m > 0 then tsort(m); segs[1].bridge, segs[1].members = true, m end
    end
  end
  local t = { wan = wan, segments = segs, mode = "router" }
  -- access point (config.lua decides: the default route leaves through the LAN bridge)
  if cfg.topology == "ap" then
    -- the main router's address: the default route as it is now (an access point that started
    -- first learns it later), else what the settings found or were given
    local r = uci.parse_proc_route(readf("/proc/net/route"))
    local gw = (r and r.ifname == cfg.lan and r.gateway) or cfg.gateway
    t.mode, t.why = "ap", gw and "via_lan" or "no_wan"
    -- its own address as it is now (asked every half minute): the one the settings loaded
    -- with may be the old one after the main router was replaced, and lookoutd starts over
    -- when the two differ
    local now = sys.time()
    if not self.own_t or now - self.own_t >= 30 then
      self.own_t = now
      local ip = cfg.lan:match("^[%w%._%-]+$") and M.addr_of(cfg.lan) or nil
      self.own_ip = ip or self.own_ip
    end
    if cfg.uplink then t.uplink = { ifname = cfg.uplink, l3_ifname = cfg.uplink, up = true, ip4 = self.own_ip or cfg.lan_ip, gateway = gw, dns = {} } end
  end
  return t
end

function P:ping(host) return M.ping(host) end

return M
