-- sync/levels: what each privacy level lets leave the router (plan 17.5; docs/cloud-sync.md is the
-- reference). Filtering happens in the queue, before a sink sees a row, and a sink only ever
-- serialises what filter() returned.
--
--   totals   router counters (router table), router events (events whose mac is "router",
--            with MAC and IP addresses masked in the text), finished days reduced to
--            network-wide figures (ping, online minutes, WAN bytes, outages, app time summed
--            over devices). No MAC, IP, device name, host name or domain.
--   devices  also the device list (devices: MAC, name, host name, IP), per-device traffic and
--            signal (traffic), every event, per-device day figures (days[].dev). No domain,
--            destination or server location (dns, flows, days[].geo stay home).
--   full     also every DNS lookup (dns) and connection (flows) per device and the day's
--            server locations: everything the cloud tables hold. Only with per-device site
--            lists switched on (the dns rows exist only then).
--
-- Public:
--   LEVELS = { "totals", "devices", "full" }, RANK, ALIAS (aggregate -> totals)
--   norm(level) -> level | nil
--   COLS[table] = "a,b,c"; TABLES (the per-table rule)
--   allowed(level, perdom) -> true | nil, why
--   table_ok(level, tbl) -> bool
--   rows(level, tbl, rows) -> rows (the same table at full; filtered copies below)
--   day(level, record) -> record (the day JSON reduced for the level)
--   removed(level, tbl) -> { col = true }   columns a reader sees struck out in the preview
--   scrub(text) -> text with MAC and IP addresses masked
local M = {}

M.LEVELS = { "totals", "devices", "full" }
M.RANK = { totals = 1, devices = 2, full = 3 }
M.ALIAS = { aggregate = "totals", total = "totals", device = "devices" }
M.LABEL = { totals = "Totals only", devices = "Per device", full = "Per device and sites" }

function M.norm(l)
  l = type(l) == "string" and l:lower() or nil
  l = l and (M.ALIAS[l] or l)
  return M.RANK[l] and l or nil
end

-- column lists, as the cloud tables have them (layout 1; layout 2 appends router)
M.COLS = { dns = "ts,mac,ip,domain,app", flows = "ts,mac,ip,dst,proto,port,bytes", traffic = "ts,mac,down,up,sig",
           events = "ts,mac,kind,text", router = "ts,wan_rx,wan_tx,cpu,mem,conns,clients", devices = "mac,name,host,ip,first_seen,last_seen",
           days = "day,v,j,ts" }
M.COLS_N = { dns = 5, flows = 7, traffic = 5, events = 4, router = 7, devices = 6, days = 4 }
-- the lowest level each table is sent at
M.TABLES = { router = "totals", events = "totals", days = "totals", devices = "devices", traffic = "devices", dns = "full", flows = "full" }
M.NOTE = { events = { totals = "Router events only" }, days = { totals = "Whole-home figures only", devices = "Without server locations" } }

function M.allowed(level, perdom)
  local l = M.norm(level)
  if not l then return nil, "Choose Totals only, Per device, or Per device and sites." end
  if l == "full" and not perdom then return nil, "Per device and sites needs per-device site lists. Turn them on in Settings first." end
  return true
end

function M.table_ok(level, tbl)
  local need = M.TABLES[tbl]
  return need ~= nil and M.RANK[level] >= M.RANK[need]
end

local function hexmac(s) return s:gsub("%x%x[:%-]%x%x[:%-]%x%x[:%-]%x%x[:%-]%x%x[:%-]%x%x", "<mac>") end
function M.scrub(text)
  if type(text) ~= "string" then return text end
  local t = hexmac(text)
  t = t:gsub("%d+%.%d+%.%d+%.%d+", "<ip>")
  -- IPv6: two or more groups of hex joined by colons (after the MACs are gone)
  -- (a clock time such as 14:02:33 has neither "::" nor a hex letter and is kept)
  t = t:gsub("%x*:%x*:[%x:]+", function(m) return (m:find("::", 1, true) or m:find("%a")) and "<ip>" or m end)
  return t
end

-- rows are array-only tables { v1, v2, ... } in COLS order (r.n optional for older callers)
function M.rows(level, tbl, rows)
  if not M.table_ok(level, tbl) then return {} end
  if level == "full" or tbl ~= "events" or M.RANK[level] >= M.RANK.devices then return rows end
  -- totals: router events only, addresses masked
  local out = {}
  for _, r in ipairs(rows) do
    if r[2] == "router" then out[#out + 1] = { r[1], r[2], r[3], M.scrub(r[4]) } end
  end
  return out
end

function M.removed(level, tbl)
  if not M.table_ok(level, tbl) then
    local all = {}
    for c in (M.COLS[tbl] or ""):gmatch("[^,]+") do all[c] = true end
    return all
  end
  return {}
end

local NET = { "p", "pn", "pl", "i", "ia", "rx", "tx", "out" }
-- a finished day (insights record + out) reduced for the level; the same table at full
function M.day(level, d)
  if level == "full" or type(d) ~= "table" then return d end
  local o = {}
  for _, k in ipairs(NET) do o[k] = d[k] end
  local apps = {}
  for _, v in pairs(type(d.dev) == "table" and d.dev or {}) do
    for app, s in pairs(type(v) == "table" and type(v.s) == "table" and v.s or {}) do apps[app] = (apps[app] or 0) + (tonumber(s) or 0) end
  end
  if next(apps) then o.apps = apps end
  if level == "devices" and type(d.dev) == "table" then
    o.dev = {}
    for mac, v in pairs(d.dev) do
      local rec = {}
      for k, value in pairs(v) do
        if k ~= "flw" and k ~= "dom" and k ~= "dom2" and k ~= "dst2" and k ~= "ab2" then rec[k] = value end
      end
      o.dev[mac] = rec
    end
  end
  return o
end

return M
