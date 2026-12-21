-- analytics/geoprobe: placing servers (where an address really answers from), measured from
-- the router while someone has the map open: ping, reverse DNS, and probe.lua for CDN
-- headers. Results live in insights.q.pr (prefix -> entry) and <run>/geoprobe.txt.
-- Public:
--   init(L)                constants and tables on insights.q
--   hintsinit()            geohints.txt (fibre-distance floors, IATA codes)
--   place(pf, reg, owner)  -> cc, how            prload() prsave(path)
--   probe(t)               every tick; paces itself (one server per 5 s)
--   decide(e, t) prdone(t, out) rdnshint(name) hdrhint(headers) iata(code) ok(cc, ms) awsreg(r)
local sys = require "lookout.sys"
local I = require "lookout.analytics.insights"
local readf, writef = sys.readf, sys.writef
-- geo.lua requires this module, so it is looked up when first needed
local function G() return require "lookout.analytics.geo" end

local M = {}
local cfg, BASE, RUN, DATA, ONESHOT, insq
function M.init(L)
  cfg = L.cfg; BASE, RUN, DATA, ONESHOT = cfg.base, cfg.run_dir, cfg.data_dir, cfg.oneshot
  insq = I.q
  -- Placing servers. The registry country in geo.bin is where a network registered an address
  -- block, which for global CDNs says nothing about where the server is (Google's blocks read
  -- Canada, Cloudflare's France, yet both answer from Delhi in 5 ms). So each destination /24
  -- (IPv4) or /48 (IPv6) is measured from here, one small job every 5 s, busiest first, and only
  -- while someone has the map page open (api.lua touches RUN/mapview), so nothing runs unseen:
  --   ping x3 (the minimum counts), reverse DNS once a week, and where ping can't settle it a
  --   bare HTTP request to the address (probe.lua): TCP connect time, plus the site code that Cloudflare
  --   (CF-RAY ...-DEL), CloudFront (X-Amz-Cf-Pop) and Fastly (X-Served-By) put in headers.
  -- Light in fibre covers about 100 km per ms of round trip, so a reply after m ms rules out
  -- every country farther than m x 100 km (geohints.txt "F"). Rules, strongest first:
  --   1. a site code from headers or the host name, if physically possible
  --   2. m < 35 ms: home (a neighbour only if registered there and not a global CDN)
  --   3. registry country, if physically possible and the owner isn't a global CDN
  --   4. else unplaced: "?N" nearby, unconfirmed (m < 90); "?A" abroad, country unknown
  -- No reply at all: registry for ordinary networks, "?U" for CDNs. Not measured yet: registry
  -- for ordinary networks, "?M" for CDNs. Approach after RIPE IPmap, CBG and HLOC.
  insq.home, insq.pr, insq.pb, insq.npb, insq.cq = cfg.home_cc or "--", {}, {}, 0, {}
  insq.cdn = { Google = 1, Cloudflare = 1, Akamai = 1, Fastly = 1, Meta = 1, Apple = 1, Edgio = 1, CDN77 = 1, Bunny = 1 }
  insq.hdr = { Cloudflare = 1, Amazon = 1, Fastly = 1 }
  insq.near = { NP = 1, PK = 1, BD = 1, BT = 1 }
  insq.awsr = { ["us-east"] = "US", ["us-west"] = "US", ["ap-south"] = "IN", ["ap-southeast-1"] = "SG", ["ap-southeast-2"] = "AU",
    ["ap-southeast-3"] = "ID", ["ap-southeast-5"] = "MY", ["ap-northeast-1"] = "JP", ["ap-northeast-2"] = "KR", ["ap-northeast-3"] = "JP",
    ["ap-east"] = "HK", ["eu-west-1"] = "IE", ["eu-west-2"] = "GB", ["eu-west-3"] = "FR", ["eu-central-1"] = "DE", ["eu-central-2"] = "CH",
    ["eu-north"] = "SE", ["eu-south-1"] = "IT", ["eu-south-2"] = "ES", ["me-south"] = "BH", ["me-central"] = "AE", ["ca-central"] = "CA",
    ["sa-east"] = "BR", ["af-south"] = "ZA", ["il-central"] = "IL" }
end
function M.hintsinit()
  local s = readf(BASE .. "/geohints.txt") or ""
  local f, a = s:match("^F ([^\n]*)\nA ([^\n]*)")
  if not f then return end
  local fl = {}; for cc, v in f:gmatch("(%u%u)(%d+)") do fl[cc] = tonumber(v) / 10 end
  insq.floor, insq.iata = fl, " " .. a
end
function M.iata(c)   -- "del" -> "IN"
  c = c and c:upper(); if not c or #c ~= 3 then return nil end
  local i = insq.iata:find(" " .. c, 1, true); return i and insq.iata:sub(i + 4, i + 5) or nil
end
function M.ok(cc, m) local f = insq.floor[cc]; return f ~= nil and (not m or f <= m) end
function M.awsreg(r) return insq.awsr[r] or insq.awsr[(r:gsub("%-%d+$", ""))] end
function M.rdnshint(n)
  if not n or n == "" then return nil end
  n = n:lower()
  local c = n:match("^%a%a(%a%a%a)%a%-in%-f%d+%.1e100%.net$") or n:match("^(%a%a%a)%d+s%d+%-in%-f%d+%.1e100%.net$")
    or n:match("%-(%a%a%a)%d+%.fbcdn%.net$") or n:match("%-(%a%a%a)%d+%.facebook%.com$")
    or n:match("%-(%a%a%a)%d%d%d%-.*%.nflxvideo%.net$") or n:match("%.(%a%a%a)%d+%-?%w*%.r%.cloudfront%.net$")
  if c then local cc = M.iata(c); if cc then return cc, c:upper() end end
  local r = n:match("%.([a-z]+%-[a-z]+%-%d)%.compute%.amazonaws%.com$") or (n:match("%.compute%-1%.amazonaws%.com$") and "us-east-1")
  if r then local cc = M.awsreg(r); if cc then return cc, r end end
  local a = n:match("^(%a%a)%a%a%a?%d*%-.*%.aaplimg%.com$")
  if a and insq.floor[a:upper()] then return a:upper(), a:upper() end
end
function M.hdrhint(h)
  h = h:lower()
  local c = h:match("\ncf%-ray:%s*%x+%-(%a%a%a)") or h:match("\nx%-amz%-cf%-pop:%s*(%a%a%a)")
  if not c then local l = h:match("\nx%-served%-by:([^\r\n]*)"); c = l and l:match("%-(%a%a%a)%s*$") end
  local cc = c and M.iata(c); if cc then return cc, c:upper() end
end
function M.decide(e, t)
  local i, c, m = e.m, e.tc
  if i and c then m = c > 1.5 * i + 15 and c or math.min(i, c) else m = i or c end
  e.mm = m
  local cdn, reg = insq.cdn[e.og], e.reg
  local hcc, hsrc = e.hcc, "hdr"; if not hcc then hcc, hsrc = e.rcc, "rdns" end
  local cc, src
  if hcc and M.ok(hcc, m) then cc, src = hcc, hsrc
  elseif m then
    if m < 35 then
      if insq.near[reg] and M.ok(reg, m) and not cdn then cc, src = reg, "regl" else cc, src = insq.home, "lat" end
    elseif m >= 90 and reg == insq.home then cc, src = "?A", "lat"
    elseif not cdn and reg ~= "--" and M.ok(reg, m) then cc, src = reg, "regl"
    else cc, src = m >= 90 and "?A" or "?N", "lat" end
  elseif not cdn and reg ~= "--" then cc, src = reg, "reg"
  else cc, src = "?U", "none" end
  e.cc, e.src = cc, src
  local ttl
  if not m then ttl = math.min(21600, 1800 * 2 ^ math.min(4, math.max(0, (e.fail or 1) - 1)))
  elseif src == "hdr" or (cdn and cc ~= insq.home) or m >= 35 and m < 90 then ttl = 3600
  elseif m < 20 then ttl = 86400 else ttl = 21600 end
  e.exp = t + ttl
end
function M.place(pf, reg, og)
  local e = insq.pr[pf]
  if e and e.cc then return e.cc, e.src end
  if insq.cdn[og] or reg == "--" then return "?M", "wait" end
  return reg, "reg"
end
function M.prdone(t, o)
  local e = insq.pr[o:match("^K (%S+)") or ""]; if not e then return end
  local p = o:match("\nP (%S+)")
  if p then e.m = tonumber(p); e.pt = t; e.fail = e.m and 0 or (e.fail or 0) + 1 end
  local r = o:match("\nR (%S+)")
  if r then e.rd = r ~= "-" and r or ""; e.rt = t; e.rcc, e.rcode = M.rdnshint(e.rd) end
  if o:find("\nTC ", 1, true) then
    local tc; for w in o:gmatch("\nTC ([%d%.]+)") do local v = tonumber(w); if v and v > 0 then tc = math.min(tc or 1e9, v * 1000) end end
    e.tc, e.ct, e.ph = tc and math.floor(tc * 10 + .5) / 10, t, nil
    e.hcc, e.hcode = M.hdrhint(o)
  elseif p then
    local m = e.m   -- ping can't settle it: ask the server itself (rate-limited)
    if not m or (insq.hdr[e.og] and m >= 20) or (m >= 35 and m < 90) then e.ph = "c" end
  end
  M.decide(e, t)
end
function M.prsave(path)
  local l, n = {}, 0
  for k, e in pairs(insq.pr) do if e.pt then n = n + 1; l[n] = { e.pt, table.concat({ k, e.ip, e.m or "", e.tc or "", e.hcc or "", e.hcode or "", e.rd or "",
    math.floor(e.pt), math.floor(e.rt or 0), math.floor(e.exp or 0), e.fail or 0 }, "|"), k } end end
  if n > 3000 then table.sort(l, function(a, b) return a[1] > b[1] end); for x = 3001, n do insq.pr[l[x][3]] = nil; l[x] = nil end end
  local out = {}; for x = 1, #l do out[x] = l[x][2] end
  writef(path, table.concat(out, "\n"))
end
function M.prload()
  local s = readf(RUN .. "/geoprobe.txt") or readf(DATA .. "/geoprobe.txt") or ""
  local now = sys.time()
  for line in s:gmatch("[^\n]+") do
    local k, ip, m, tc, hcc, hcode, rd, pt, rt, exp, fail = line:match("^([^|]+)|([^|]+)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|(%d+)|(%d+)|(%d+)|(%d+)$")
    if k then
      local reg, og = G().where(ip)
      if reg then
        local e = { ip = ip, reg = reg, og = og, m = tonumber(m), tc = tonumber(tc), hcc = hcc ~= "" and hcc or nil, hcode = hcode ~= "" and hcode or nil,
          rd = rd, pt = tonumber(pt), rt = tonumber(rt), fail = tonumber(fail) }
        e.rcc, e.rcode = M.rdnshint(rd); M.decide(e, now); e.exp = tonumber(exp); insq.pr[k] = e
      end
    end
  end
  sys.remove(RUN .. "/geoprobe.txt")
end
function M.probe(t)
  if ONESHOT or not insq.floor or not insq.geo then return end
  local o = readf(RUN .. "/probe.out")
  if o then sys.remove(RUN .. "/probe.out"); insq.job = nil; M.prdone(t, o) end
  local j = insq.job
  if j and t - j.t > 40 then   -- never finished: back off this one
    local e = insq.pr[j.k]; if e then e.ph = nil; e.pt = e.pt or t; e.fail = (e.fail or 0) + 1; M.decide(e, t) end
    insq.job = nil
  end
  if t - (insq.prsr or 0) >= 300 then insq.prsr = t; M.prsave(RUN .. "/geoprobe.txt") end
  if t - (insq.prsd or t) >= require("lookout.store").every(21600) then insq.prsd = t; M.prsave(DATA .. "/geoprobe.txt") end; insq.prsd = insq.prsd or t
  local mv = sys.stat(RUN .. "/mapview")
  if not mv or sys.time() - mv.mtime > 90 then insq.pqon = nil; return end   -- nobody is looking at the map
  local cq = insq.cq; for x = #cq, 1, -1 do if t - cq[x] > 60 then table.remove(cq, x) end end
  local cok = #cq < 4
  if insq.npb == 0 then return end   -- just started: wait for the first scan to fill the list
  -- work list: servers used in the last 30 minutes that are unmeasured, stale or half-done
  local best, bv, todo, done = nil, nil, 0, 0
  for k, pb in pairs(insq.pb) do
    if t - (pb[3] or 0) <= 1800 then
      local e, pr = insq.pr[k]
      if not e or not e.pt then pr = 2 elseif e.ph == "c" then pr = cok and 3 or 0 elseif t >= (e.exp or 0) then pr = 1 end
      if pr then todo = todo + 1 else done = done + 1 end
      if pr and pr > 0 then local v = pr * 1e15 + pb[2]; if not bv or v > bv then best, bv = k, v end end
    end
  end
  if insq.job then todo = math.max(todo, 1) end
  if t - (insq.pqat or 0) >= 4 or (todo == 0) ~= (insq.pqtodo == 0) then
    insq.pqat, insq.pqtodo = t, todo
    if not insq.pqon and todo > 0 then insq.pqon = { t0 = math.floor(t) } end
    writef(RUN .. "/probe.json", string.format('{"todo":%d,"done":%d,"t":%d,"t0":%d}', todo, done, math.floor(t), (insq.pqon or {}).t0 or 0))
  end
  if insq.job or t - (insq.jobat or 0) < 5 or not best then return end
  local e = insq.pr[best]
  if not e then
    local ip = insq.pb[best][1]; local reg, og = G().where(ip); if not reg then insq.pb[best] = nil; insq.npb = insq.npb - 1; return end
    e = { ip = ip, reg = reg, og = og }; insq.pr[best] = e
  end
  local ip = e.ip; local v6 = ip:find(":", 1, true)
  if not (ip:match("^%d+%.%d+%.%d+%.%d+$") or ip:match("^[%x:]+$")) then insq.pr[best] = nil; return end
  local cmd = { "echo 'K " .. best .. "'" }
  if e.ph == "c" then
    cq[#cq + 1] = t
    cmd[#cmd + 1] = "lua " .. BASE .. "/probe.lua " .. ip .. " 2>/dev/null"
  else
    cmd[#cmd + 1] = "m=$(" .. (v6 and "ping6" or "ping") .. " -c 3 -W 1 " .. ip .. " 2>/dev/null | sed -n 's/.*= \\([0-9.]*\\)\\/.*/\\1/p'); echo \"P ${m:--}\""
    if not e.rt or t - e.rt > 604800 then
      cmd[#cmd + 1] = "n=$(nslookup " .. ip .. " 2>/dev/null | sed -n 's/.*name = \\([^ ]*\\).*/\\1/p' | head -n 1); echo \"R ${n:--}\""
    end
  end
  insq.job, insq.jobat = { k = best, t = t }, t
  sys.exec("(" .. table.concat(cmd, "; ") .. ") > " .. RUN .. "/probe.tmp 2>/dev/null; mv " .. RUN .. "/probe.tmp " .. RUN .. "/probe.out &")
end

return M
