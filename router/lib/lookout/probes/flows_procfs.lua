-- probes/flows_procfs: connections from /proc/net/nf_conntrack.
-- Probe interface (plan section 4):
--   flows_p:scan(fn)     calls fn{ proto, src, sport, dst, dport, bytes_out, bytes_in, offloaded } per
--                        conntrack entry that has an address pair (ports numbers or nil; bytes_out is
--                        the original direction, bytes_in the reply; nil when accounting is off);
--                        returns the number of lines read, or nil, reason
--   flows_p:limits()     -> { count, max }   (nil when unknown)
--   flows_p:offload()    -> { software, hardware, wed }   booleans, nil = unknown
--   flows_p:host_bytes() -> nil, "not_supported"          (flows_nlbwmon, phase 8)
-- Plain functions (parsers, pinned by tests):
--   each(fn)       calls fn(proto, src, dst, sport, dport, bytes) for every entry that has an
--                  address pair (strings as printed, bytes = both directions); returns the number
--                  of lines, or nil when the file can't be read
--   max()          nf_conntrack_max, 0 if unknown
--   parse(line)    -> proto, src, dst, sport, dport, bytes  (src nil when the line has none)
local sys = require "lookout.sys"
local readf = sys.readf

local M = { DOMAIN = "flows", SRC = "procfs", PATH = "/proc/net/nf_conntrack" }

function M.parse(line)
  local proto = line:match("^%S+%s+%d+%s+(%a+)")
  local src, dst = line:match("src=(%S+) dst=(%S+)")
  if not src then return proto end
  local b1, b2 = line:match("bytes=(%d+).-bytes=(%d+)")
  return proto, src, dst, line:match("sport=(%d+)"), line:match("dport=(%d+)"), (tonumber(b1) or 0) + (tonumber(b2) or 0)
end

function M.each(fn)
  local f = sys.open(M.PATH, "r"); if not f then return nil end
  local n = 0
  for line in f:lines() do
    n = n + 1
    local proto, src, dst, sport, dport, bytes = M.parse(line)
    if src then fn(proto, src, dst, sport, dport, bytes) end
  end
  f:close()
  return n
end

function M.max() return tonumber(readf("/proc/sys/net/netfilter/nf_conntrack_max") or "") or 0 end

-- one conntrack line as the section 4 record, or nil when it has no address pair.
-- Optional `out` table is overwritten in place (used by P:scan to avoid per-line table churn).
function M.entry(line, out)
  local _, epos, src, dst = line:find("src=(%S+) dst=(%S+)")
  if not src then return nil end
  local b1, b2
  local _, b1end, b1s = line:find("bytes=(%d+)", epos + 1)
  if b1s then
    local b2s = line:match("bytes=(%d+)", b1end + 1)
    if b2s then b1, b2 = tonumber(b1s), tonumber(b2s) end
  end
  local sp = line:match("sport=(%d+)", epos + 1)
  local dp = line:match("dport=(%d+)", epos + 1)
  local r = out or {}
  r.proto = line:match("^%S+%s+%d+%s+(%a+)")
  r.src = src
  r.sport = sp and tonumber(sp) or nil
  r.dst = dst
  r.dport = dp and tonumber(dp) or nil
  r.bytes_out = b1
  r.bytes_in = b2
  r.offloaded = line:find("OFFLOAD]", epos + 1, true) ~= nil
  return r
end

------------------------------------------------------------------ probe interface
local P = {}
P.__index = P

function M.detect()
  local f = sys.open(M.PATH, "r")
  if not f then return 0, "conntrack_unreadable" end
  f:close()
  return 10, "procfs"
end

function M.new(ctx) return setmetatable({ cfg = ctx.cfg }, P) end

function P:scan(fn)
  local f = sys.open(M.PATH, "r"); if not f then return nil, "conntrack_unreadable" end
  local n, scratch = 0, {}
  for line in f:lines() do
    n = n + 1
    local e = M.entry(line, scratch)
    if e then fn(e) end
  end
  f:close()
  return n
end

function P:limits()
  local max = M.max()
  return { count = tonumber(readf("/proc/sys/net/netfilter/nf_conntrack_count") or ""), max = max > 0 and max or nil }
end

-- fw4 offload settings (UCI) and the MediaTek WED switch; nil where it can't be told
function P:offload()
  local o = { software = nil, hardware = nil, wed = nil }
  local u = sys.uci_show("firewall")
  if u ~= "" then
    o.software = u:match("%.flow_offloading='1'") ~= nil
    o.hardware = u:match("%.flow_offloading_hw='1'") ~= nil
  end
  for _, mod in ipairs({ "mt7915e", "mt7996e" }) do
    local w = readf("/sys/module/" .. mod .. "/parameters/wed_enable")
    if w and w:match("^%s*[Y1]") then o.wed = true; break end
    if w and w:match("^%s*[N0]") then o.wed = false end
  end
  if self.cfg.quirks and self.cfg.quirks.flow_bytes == false and o.hardware == nil then o.hardware = true end
  return o
end

function P:host_bytes() return nil, "not_supported" end

return M
