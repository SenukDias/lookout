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

local M = { DOMAIN = "net", SRC = "proc" }

function M.netdev()
  local t = {}
  for line in (readf("/proc/net/dev") or ""):gmatch("[^\n]+") do
    local ifn, rest = line:match("^%s*([%w%._%-]+):%s*(.*)$")
    if ifn then
      local f = {}; for n in rest:gmatch("%d+") do f[#f + 1] = tonumber(n) end
      t[ifn] = { rx = f[1] or 0, tx = f[9] or 0, rxp = f[2], txp = f[10] }
    end
  end
  return t
end

function M.parse_ifconfig(o)
  if not o or o == "" then return {} end
  return { ip4 = o:match("inet%s+addr:(%S+)") or o:match("inet%s+([%d.]+)"),
           peer = o:match("P%-t%-P:(%S+)") or o:match("destination%s+([%d.]+)"),
           mask = o:match("Mask:(%S+)") or o:match("netmask%s+(%S+)"),
           up = o:match("%f[%w]UP%f[%W]") ~= nil }
end
local function valid_if(s) return type(s) == "string" and s:match("^[%w%._%-@]+$") ~= nil end
function M.peer(ifname) if not valid_if(ifname) then return nil end; return M.parse_ifconfig(sh("ifconfig " .. ifname)).peer end
function M.addr(ifname) if not valid_if(ifname) then return nil end; return M.parse_ifconfig(sh("ifconfig " .. ifname)).ip4 end
function M.addr_of(ifname)
  if not valid_if(ifname) then return nil end
  local i = M.parse_ifconfig(sh("ifconfig " .. ifname))
  if i.ip4 then return i.ip4, i.mask end
  return sh("ip -4 addr show dev " .. ifname):match("inet (%d+%.%d+%.%d+%.%d+)/(%d+)")
end

function M.cidr(ip, bits)
  local o = {}
  for n in (ip or ""):gmatch("%d+") do o[#o + 1] = tonumber(n) end
  bits = tonumber(bits)
  if #o ~= 4 or not bits or bits < 0 or bits > 32 then return nil end
  local out = {}
  for i = 1, 4 do
    local keep = math.max(0, math.min(8, bits - (i - 1) * 8))
    local block = 2 ^ (8 - keep)
    out[i] = math.floor(o[i] / block) * block
  end
  return table.concat(out, ".") .. "/" .. bits
end

function M.ping(host)
  local o = sh("ping -c 1 -W 1 " .. host)
  return tonumber(o:match("time=([%d%.]+)"))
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
  local out = {}
  for ifn, c in pairs(M.netdev()) do out[ifn] = { rx_bytes = c.rx, tx_bytes = c.tx, rx_packets = c.rxp, tx_packets = c.txp } end
  return out
end

function P:topology()
  local cfg = self.cfg
  local wan
  if cfg.wan then
    local i = M.parse_ifconfig(sh("ifconfig " .. cfg.wan))
    wan = { ifname = cfg.wan, l3_ifname = cfg.wan, up = i.up, ip4 = i.ip4, peer = i.peer, dns = {} }
  end
  local segs = {}
  if cfg.lan then
    segs[1] = { id = "lan", ifname = cfg.lan, role = "lan", ip4 = cfg.lan_ip, cidr4 = M.cidr(cfg.lan_ip, cfg.lan_mask), prefixes6 = {} }
    -- access point: the LAN bridge's forwarding table says which port each device is behind
    -- (hosts_fdb), and so which port leads to the main router. Its members, from the kernel.
    -- Only asked for on an access point: a router's reading stays as it was.
    if cfg.topology == "ap" and cfg.lan:match("^[%w%._%-]+$") then
      local m = {}
      for n in sh("ls /sys/class/net/" .. cfg.lan .. "/brif"):gmatch("%S+") do m[#m + 1] = n end
      if #m > 0 then table.sort(m); segs[1].bridge, segs[1].members = true, m end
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
