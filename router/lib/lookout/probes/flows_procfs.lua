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
local sfind, smatch, ssub, sbyte = string.find, string.match, string.sub, string.byte
local tonumber, ipairs, setmetatable = tonumber, ipairs, setmetatable

local M = { DOMAIN = "flows", SRC = "procfs", PATH = "/proc/net/nf_conntrack" }

local function parse_uint(s, p)
  local b1, b2, b3, b4, b5, b6, b7, b8 = sbyte(s, p, p + 7)
  if not b1 or b1 < 48 or b1 > 57 then return nil, p end
  local v = b1 - 48
  if not b2 or b2 < 48 or b2 > 57 then return v, p + 1 end
  v = v * 10 + (b2 - 48)
  if not b3 or b3 < 48 or b3 > 57 then return v, p + 2 end
  v = v * 10 + (b3 - 48)
  if not b4 or b4 < 48 or b4 > 57 then return v, p + 3 end
  v = v * 10 + (b4 - 48)
  if not b5 or b5 < 48 or b5 > 57 then return v, p + 4 end
  v = v * 10 + (b5 - 48)
  if not b6 or b6 < 48 or b6 > 57 then return v, p + 5 end
  v = v * 10 + (b6 - 48)
  if not b7 or b7 < 48 or b7 > 57 then return v, p + 6 end
  v = v * 10 + (b7 - 48)
  if not b8 or b8 < 48 or b8 > 57 then return v, p + 7 end
  v = v * 10 + (b8 - 48)
  p = p + 8
  while true do
    local b = sbyte(s, p)
    if not b or b < 48 or b > 57 then return v, p end
    v = v * 10 + (b - 48)
    p = p + 1
  end
end

local function parse_proto(line)
  local b1, b2, b3, b4, b5 = sbyte(line, 1, 5)
  if b1 == 105 and b2 == 112 and b3 == 118 and (b4 == 52 or b4 == 54) and b5 == 32 then
    local b9, b10, b11, b12, b13, b14, b15, b16 = sbyte(line, 9, 16)
    if b9 == 32 then
      if b10 == 50 and b11 == 32 and b15 == 32 then
        if b12 == 116 and b13 == 99 and b14 == 112 then return "tcp" end
        if b12 == 117 and b13 == 100 and b14 == 112 then return "udp" end
      elseif b10 == 49 and b11 == 48 and b12 == 32 and b16 == 32 then
        if b13 == 116 and b14 == 99 and b15 == 112 then return "tcp" end
        if b13 == 117 and b14 == 100 and b15 == 112 then return "udp" end
      end
    end
  end
  return smatch(line, "^%S+%s+%d+%s+(%a+)")
end

function M.parse(line)
  local proto = parse_proto(line)
  local spos = sfind(line, "src=", 1, true)
  if not spos then return proto end
  local src, dst, epos
  local sp1 = sfind(line, " ", spos + 4, true)
  if sp1 and sp1 > spos + 4 then
    local d1, d2, d3, d4 = sbyte(line, sp1 + 1, sp1 + 4)
    if d1 == 100 and d2 == 115 and d3 == 116 and d4 == 61 then
      local sp2 = sfind(line, " ", sp1 + 5, true)
      if sp2 and sp2 > sp1 + 5 then
        src = ssub(line, spos + 4, sp1 - 1)
        dst = ssub(line, sp1 + 5, sp2 - 1)
        epos = sp2
      elseif not sp2 and #line >= sp1 + 5 then
        src = ssub(line, spos + 4, sp1 - 1)
        dst = ssub(line, sp1 + 5)
        epos = #line
      end
    end
  end
  if not src then
    local s2
    s2, epos, src, dst = sfind(line, "src=(%S+) dst=(%S+)", spos)
    if not s2 then return proto end
  end
  local b1, b2
  local b1pos = sfind(line, "bytes=", epos, true)
  if b1pos then
    local p1
    b1, p1 = parse_uint(line, b1pos + 6)
    if b1 then
      local b2pos = sfind(line, "bytes=", p1, true)
      if b2pos then b2 = parse_uint(line, b2pos + 6) end
    end
  end
  local sp, dp
  local sp_pos = sfind(line, "sport=", epos, true)
  if sp_pos then sp = smatch(line, "^(%d+)", sp_pos + 6) end
  local dp_pos = sfind(line, "dport=", epos, true)
  if dp_pos then dp = smatch(line, "^(%d+)", dp_pos + 6) end
  return proto, src, dst, sp, dp, (b1 and b2) and (b1 + b2) or 0
end

function M.each(fn)
  local f = sys.open(M.PATH, "r"); if not f then return nil end
  local n, parse = 0, M.parse
  for line in f:lines() do
    n = n + 1
    local proto, src, dst, sport, dport, bytes = parse(line)
    if src then fn(proto, src, dst, sport, dport, bytes) end
  end
  f:close()
  return n
end

function M.max() return tonumber(readf("/proc/sys/net/netfilter/nf_conntrack_max") or "") or 0 end

-- one conntrack line parsed directly into Lua registers (zero per-line table allocation):
-- returns proto, src, sport, dst, dport, bytes_out, bytes_in, offloaded (or nil when no address pair).
local function parse_line_raw(line)
  local spos
  if sbyte(line, 5) == 32 and sbyte(line, 6) == 32 and sbyte(line, 9) == 32 then
    spos = sfind(line, "src=", 20, true) or sfind(line, "src=", 1, true)
  else
    spos = sfind(line, "src=", 1, true)
  end
  if not spos then return nil end
  local src, dst, sp, dp, b1, b2, epos
  local sp1 = sfind(line, " ", spos + 4, true)
  if sp1 and sp1 > spos + 4 then
    local d1, d2, d3, d4 = sbyte(line, sp1 + 1, sp1 + 4)
    if d1 == 100 and d2 == 115 and d3 == 116 and d4 == 61 then
      local sp2 = sfind(line, " ", sp1 + 5, true)
      if sp2 and sp2 > sp1 + 5 then
        src = ssub(line, spos + 4, sp1 - 1)
        dst = ssub(line, sp1 + 5, sp2 - 1)
        epos = sp2
        local tried_bytes = false
        local s1, s2, s3, s4, s5, s6 = sbyte(line, sp2 + 1, sp2 + 6)
        if s1 == 115 and s2 == 112 and s3 == 111 and s4 == 114 and s5 == 116 and s6 == 61 then
          local p
          sp, p = parse_uint(line, sp2 + 7)
          if sp and sbyte(line, p) == 32 then
            local p1, p2, p3, p4, p5, p6 = sbyte(line, p + 1, p + 6)
            if p1 == 100 and p2 == 112 and p3 == 111 and p4 == 114 and p5 == 116 and p6 == 61 then
              dp, p = parse_uint(line, p + 7)
              if dp then
                epos = p
                -- Fast path: kernel prints ` packets=<N> bytes=<M>` directly after `dport=<P>`
                if sbyte(line, p) == 32 then
                  local k1, k2, k3, k4, k5, k6, k7, k8 = sbyte(line, p + 1, p + 8)
                  if k1 == 112 and k2 == 97 and k3 == 99 and k4 == 107 and k5 == 101 and k6 == 116 and k7 == 115 and k8 == 61 then
                    local pk, pp = parse_uint(line, p + 9)
                    if pk and sbyte(line, pp) == 32 then
                      local y1, y2, y3, y4, y5, y6 = sbyte(line, pp + 1, pp + 6)
                      if y1 == 98 and y2 == 121 and y3 == 116 and y4 == 101 and y5 == 115 and y6 == 61 then
                        tried_bytes = true
                        local bp1, bp2
                        b1, bp1 = parse_uint(line, pp + 7)
                        if b1 then
                          local b2pos = sfind(line, "bytes=", bp1, true)
                          if b2pos then
                            b2, bp2 = parse_uint(line, b2pos + 6)
                            if b2 then epos = bp2 else b1 = nil end
                          else
                            b1 = nil
                          end
                        end
                      end
                    end
                  end
                end
              end
            end
          end
          if not dp then
            local dp_pos = sfind(line, "dport=", epos + 1, true)
            if dp_pos then dp = parse_uint(line, dp_pos + 6) end
          end
        else
          local sp_pos = sfind(line, "sport=", epos + 1, true)
          if sp_pos then sp = parse_uint(line, sp_pos + 6) end
          local dp_pos = sfind(line, "dport=", epos + 1, true)
          if dp_pos then dp = parse_uint(line, dp_pos + 6) end
        end
        if not tried_bytes then
          local b1pos = sfind(line, "bytes=", epos, true)
          if b1pos then
            local bp1, bp2
            b1, bp1 = parse_uint(line, b1pos + 6)
            if b1 then
              local b2pos = sfind(line, "bytes=", bp1, true)
              if b2pos then
                b2, bp2 = parse_uint(line, b2pos + 6)
                if b2 then epos = bp2 else b1 = nil end
              else
                b1 = nil
              end
            end
          end
        end
      elseif not sp2 and #line >= sp1 + 5 then
        src = ssub(line, spos + 4, sp1 - 1)
        dst = ssub(line, sp1 + 5)
        epos = #line
      end
    end
  end
  if not src then
    local s2
    s2, epos, src, dst = sfind(line, "src=(%S+) dst=(%S+)", spos)
    if not s2 then return nil end
    local sp_pos = sfind(line, "sport=", epos + 1, true)
    if sp_pos then sp = parse_uint(line, sp_pos + 6) end
    local dp_pos = sfind(line, "dport=", epos + 1, true)
    if dp_pos then dp = parse_uint(line, dp_pos + 6) end
    local b1pos = sfind(line, "bytes=", epos + 1, true)
    if b1pos then
      local bp1, bp2
      b1, bp1 = parse_uint(line, b1pos + 6)
      if b1 then
        local b2pos = sfind(line, "bytes=", bp1, true)
        if b2pos then
          b2, bp2 = parse_uint(line, b2pos + 6)
          if b2 then epos = bp2 else b1 = nil end
        else
          b1 = nil
        end
      end
    end
  end
  local off = sfind(line, "[OFFLOAD]", b2 and epos or 1, true) ~= nil
  return parse_proto(line), src, sp, dst, dp, b1, b2, off
end

-- one conntrack line as the section 4 record, or nil when it has no address pair.
-- Optional `out` table is overwritten in place (used by P:scan to avoid per-line table churn).
function M.entry(line, out)
  local proto, src, sp, dst, dp, b1, b2, off = parse_line_raw(line)
  if not src then return nil end
  local r = out or {}
  r.proto = proto
  r.src = src
  r.sport = sp
  r.dst = dst
  r.dport = dp
  r.bytes_out = b1
  r.bytes_in = b2
  r.offloaded = off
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

function P:scan_raw(fn)
  local f = sys.open(M.PATH, "r"); if not f then return nil, "conntrack_unreadable" end
  local n = 0
  for line in f:lines() do
    n = n + 1
    local proto, src, sp, dst, dp, b1, b2, off = parse_line_raw(line)
    if src then fn(proto, src, sp, dst, dp, b1, b2, off) end
  end
  f:close()
  return n
end

function P:scan(fn)
  local f = sys.open(M.PATH, "r"); if not f then return nil, "conntrack_unreadable" end
  local n, scratch = 0, {}
  for line in f:lines() do
    n = n + 1
    local proto, src, sp, dst, dp, b1, b2, off = parse_line_raw(line)
    if src then
      scratch.proto, scratch.src, scratch.sport, scratch.dst, scratch.dport, scratch.bytes_out, scratch.bytes_in, scratch.offloaded =
        proto, src, sp, dst, dp, b1, b2, off
      fn(scratch)
    end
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
