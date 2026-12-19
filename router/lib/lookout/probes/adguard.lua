-- probes/adguard: AdGuard Home's HTTP API, shared by dns_adguard and adblock_adguard (not a
-- probe itself: no detect/new, so caps.select never picks it). lookout changes AdGuard's settings
-- only when it installed AdGuard itself (cfg.adguard_managed, adguard_setup.lua); an AdGuard Home
-- somebody set up is read-only (owner's decision, plan 8.5 and 18.1 #5).
--
-- Where: cfg.adguard_url (UCI `dns.adguard_url`, default http://127.0.0.1:3000), basic auth
-- with cfg.adguard_user and the password in cfg.adguard_pass_file (default
-- /etc/lookout/adguard.pass, mode 600). The request goes through sys.http (a socket, never a
-- command line), so the password is not visible in the process list.
--
-- API used (AdGuard Home's openapi/openapi.yaml, v0.107):
--   GET /control/status            { running, dns_port, dns_addresses, protection_enabled, version, ... }
--   GET /control/querylog/config   { enabled, interval, anonymize_client_ip, ... } (older: /control/querylog_info)
--   GET /control/querylog?limit=N[&older_than=T]   { data: [ entry, ... ] newest first, oldest }
--   GET /control/filtering/status  { enabled, interval, filters: [ { enabled, rules_count, last_updated, ... } ], user_rules: [] }
-- A querylog entry: { time, client, question = { name, type, class }, answer = [ { type, value, ttl } ],
--   status (NOERROR | NXDOMAIN | SERVFAIL ...), reason (NotFilteredNotFound | FilteredBlackList | ...),
--   cached, upstream, elapsedMs, ... }
--
-- Public:
--   conf(cfg) -> { url, user, pass }
--   get(cfg, path) -> table | nil, why      why: refused | auth | http_<status> | bad_json
--   send(cfg, method, path, body[, timeout]) -> body text | nil, why     (JSON body)
--   status(cfg) -> /control/status (cached 5 s) | nil, why
--   querylog_config(cfg) -> { enabled, anonymize_client_ip, interval } | nil, why
--   parse_time(s) -> Unix seconds (with fraction) | nil     RFC 3339 with any offset
--   events(entry, ts) -> list of dns_p:poll() events for one querylog entry (pure)
--   filtering(st) -> { on, count, updated, allow = {}, lists = { name } } from /control/filtering/status (pure)
--   blocked(reason) -> true when the reason is a filtering one
local sys = require "lookout.sys"
local json = sys.json

local M = { DEFAULT_URL = "http://127.0.0.1:3000", PASS_FILE = "/etc/lookout/adguard.pass" }

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function M.b64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local q = { math.floor(n / 262144) % 64, math.floor(n / 4096) % 64, math.floor(n / 64) % 64, n % 64 }
    out[#out + 1] = B64:sub(q[1] + 1, q[1] + 1) .. B64:sub(q[2] + 1, q[2] + 1)
                    .. (b and B64:sub(q[3] + 1, q[3] + 1) or "=") .. (c and B64:sub(q[4] + 1, q[4] + 1) or "=")
  end
  return table.concat(out)
end

local pass_cache = {}
local function read_pass(path)
  local st = sys.stat(path)
  if st and st.ino and st.size and pass_cache.path == path
     and pass_cache.mt == st.mtime and pass_cache.sz == st.size and pass_cache.ino == st.ino then
    return pass_cache.val
  end
  local raw = sys.readf(path)
  local val = raw and raw:gsub("[\r\n]+$", "") or nil
  if st and st.ino and st.size then
    pass_cache.path, pass_cache.mt, pass_cache.sz, pass_cache.ino, pass_cache.val = path, st.mtime, st.size, st.ino, val
  else
    pass_cache.path = nil
  end
  return val
end

local auth_cache = {}
local function auth_header(user, pass)
  if not user then return nil end
  local p = pass or ""
  if auth_cache.u == user and auth_cache.p == p then return auth_cache.h end
  local h = "Basic " .. M.b64(user .. ":" .. p)
  auth_cache.u, auth_cache.p, auth_cache.h = user, p, h
  return h
end

function M.conf(cfg)
  cfg = cfg or {}
  local url = (cfg.adguard_url and cfg.adguard_url ~= "") and cfg.adguard_url or M.DEFAULT_URL
  local pfile = (cfg.adguard_pass_file and cfg.adguard_pass_file ~= "") and cfg.adguard_pass_file or M.PASS_FILE
  local pass = read_pass(pfile)
  return { url = (url:gsub("/+$", "")), user = (cfg.adguard_user and cfg.adguard_user ~= "") and cfg.adguard_user or nil,
           pass = pass }
end

function M.get(cfg, path)
  local c = M.conf(cfg)
  local h = {}
  local auth = auth_header(c.user, c.pass)
  if auth then h.Authorization = auth end
  local status, body = sys.http(c.url .. path, { headers = h, timeout = 3 })
  if not status then return nil, body or "refused" end
  if status == 401 or status == 403 then return nil, "auth" end
  if status ~= 200 then return nil, "http_" .. tostring(status) end
  local ok, v = pcall(json.parse, body or "")
  if not ok or type(v) ~= "table" then return nil, "bad_json" end
  return v
end

function M.send(cfg, method, path, body, timeout)
  local c = M.conf(cfg)
  local h = { ["Content-Type"] = "application/json" }
  local auth = auth_header(c.user, c.pass)
  if auth then h.Authorization = auth end
  local status, out = sys.http(c.url .. path, { method = method, headers = h, body = json.stringify(body or {}), timeout = timeout or 5 })
  if not status then return nil, out or "refused" end
  if status == 401 or status == 403 then return nil, "auth" end
  if status ~= 200 then return nil, "http_" .. tostring(status) end
  return out or ""
end

local cache = {}
function M.status(cfg)
  local c = cache.status
  if c and sys.now() - c.at < 5 and c.url == M.conf(cfg).url then return c.v, c.why end
  local v, why = M.get(cfg, "/control/status")
  cache.status = { at = sys.now(), v = v, why = why, url = M.conf(cfg).url }
  return v, why
end
function M.reset() cache = {}; pass_cache = {}; auth_cache = {} end

function M.querylog_config(cfg)
  local v, why = M.get(cfg, "/control/querylog/config")
  if not v and why ~= "auth" and why ~= "refused" then v, why = M.get(cfg, "/control/querylog_info") end
  return v, why
end

-- days since 1970-01-01 for a civil date (proleptic Gregorian; H. Hinnant's algorithm)
local function days(y, m, d)
  y = m <= 2 and y - 1 or y
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (m + (m > 2 and -3 or 9)) + 2) / 5) + d - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  return era * 146097 + doe - 719468
end
function M.parse_time(s)
  if type(s) ~= "string" then return nil end
  local y, mo, d, h, mi, se, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
  if not y then return nil end
  local frac = rest:match("^%.(%d+)") or ""
  local t = days(tonumber(y), tonumber(mo), tonumber(d)) * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(se)
  if frac ~= "" then t = t + tonumber("0." .. frac:sub(1, 9)) end
  local sign, oh, om = rest:match("([%+%-])(%d%d):?(%d%d)$")
  if sign then local off = tonumber(oh) * 3600 + tonumber(om) * 60; t = sign == "+" and t - off or t + off end
  return t
end

function M.blocked(reason) return type(reason) == "string" and reason:sub(1, 8) == "Filtered" end

-- one querylog entry -> the events dnsmasq would have logged for it, in the same order:
-- query, then blocked | failed | forwarded + answers. Answers carry the question's name (an
-- AdGuard answer record has no owner name; dnsstate maps the address to the name asked for).
function M.events(e, ts)
  local q = type(e.question) == "table" and e.question or {}
  local name = type(q.name) == "string" and q.name:lower():gsub("%.$", "") or nil
  if not name or name == "" then return {} end
  local client = type(e.client) == "string" and e.client ~= "" and e.client or nil
  local out = { { ts = ts, kind = "query", client = client, name = name, qtype = q.type } }
  local cached = e.cached == true
  if M.blocked(e.reason) then
    out[2] = { ts = ts, kind = "blocked", name = name, value = "0.0.0.0", client = client }
  elseif e.status == "SERVFAIL" or e.status == "REFUSED" or e.reason == "NotFilteredError" then
    out[2] = { ts = ts, kind = "failed", name = name, value = e.status or "SERVFAIL", cached = cached }
  else
    if not cached and type(e.upstream) == "string" and e.upstream ~= "" then out[#out + 1] = { ts = ts, kind = "forwarded" } end
    local first = true
    for _, a in ipairs(type(e.answer) == "table" and e.answer or {}) do
      if (a.type == "A" or a.type == "AAAA") and type(a.value) == "string" then
        out[#out + 1] = { ts = ts, kind = "answer", name = name, value = a.value, cached = first and cached or nil }
        first = false
      end
    end
  end
  return out
end

-- /control/filtering/status -> ad block status (count = rules in enabled lists; updated = the
-- newest list update; allow = the domains of @@||domain^ user rules)
function M.filtering(st)
  st = type(st) == "table" and st or {}
  local count, updated, lists, urls = 0, nil, {}, {}
  for _, f in ipairs(type(st.filters) == "table" and st.filters or {}) do
    if f.enabled ~= false then
      count = count + (tonumber(f.rules_count) or 0)
      if type(f.name) == "string" and f.name ~= "" then lists[#lists + 1] = f.name end
      if type(f.url) == "string" then urls[f.url] = true end
      local u = M.parse_time(f.last_updated)
      if u and (not updated or u > updated) then updated = u end
    end
  end
  local allow = {}
  for _, r in ipairs(type(st.user_rules) == "table" and st.user_rules or {}) do
    local d = type(r) == "string" and r:match("^@@||([%w%.%-_]+)%^?$")
    if d then allow[#allow + 1] = d:lower() end
  end
  return { on = st.enabled ~= false, count = count, updated = updated and math.floor(updated) or nil, allow = allow, lists = lists, urls = urls }
end

return M
