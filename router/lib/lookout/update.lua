-- update: is a newer lookout out, and what changed in it (the header's "Update available",
-- Settings › Updates, `lookout update`).
--
-- The router asks the project's download site, the one install.sh uses (never GitHub's API:
-- dev-notes "Release downloads"): <SITE>/latest/VERSION, else the dist branch's VERSION; then,
-- only when that is newer than this install, the release's CHANGELOG.md (<SITE>/v<latest>/, else
-- the dist branch's when it holds that release). The changelog sections are the GitHub release
-- notes (dev/release.sh cuts NOTES.md from it). Nothing is sent but two plain GETs: no version,
-- no id, no query string. The result is <run>/update.json; the API serves view() of it.
--
--   ver(s) -> { major, minor, patch } | nil      "0.9.8", "v0.9.8" and the package's "0.9.8-r1"
--   cmp(a, b) -> -1 | 0 | 1 | nil                nil when either is not a version ("dev")
--   parse(text, current, latest) -> releases, more
--       the changelog's releases newer than current, up to latest, newest first: { version,
--       title?, intro?, sections = { { h?, p?, items = { text } } }, more? } (more: items left
--       out). Caps: RELEASES releases (more: the count left out), ITEMS items each, CHARS
--       characters an item; MAX_NOTES bytes read. Markdown links become their text; "### Development"
--       sections are left out (for whoever builds lookout, not for whoever runs it).
--   check(o) -> doc    o = { get = fn(url) -> text | nil, current, now, prev = doc?, site?, raw? }
--   due(doc, now, first) -> bool    first: when the first check after start is due
--   first_delay(n) -> seconds       FIRST_MIN..FIRST_MAX, from n (clock + pid: routers that start
--                                   together after a power cut don't all ask at once)
--   adopt(doc, current) -> doc, changed   at start: the notes of the releases this install now
--                                         runs move to doc.was (what changed in the update)
--   view(doc, current, { auto, base, finds }) -> the API's document (docs/schema.md, op=update)
--   command(base, finds) -> the command that updates the install in base (finds: the profile's
--                           installer_finds)
--   failed(o, why) -> doc            a check that could not start (no download program)
local M = {}

M.REPO = "rvcool5/Lookout-Mxv"
M.API = "https://api.github.com/repos/rvcool5/Lookout-Mxv/releases/latest"
M.SITE = M.API
M.RAW = "https://github.com/rvcool5/Lookout-Mxv/releases/latest"
M.LINK = "https://github.com/rvcool5/Lookout-Mxv/releases"
M.COMMAND = "wget -O /tmp/lookout-mxv.ipk https://github.com/rvcool5/Lookout-Mxv/releases/latest/download/lookout-mxv_1.0.5-vr1_all.ipk && opkg install /tmp/lookout-mxv.ipk"
M.MAX_NOTES = 262144
M.RELEASES, M.ITEMS, M.CHARS = 6, 12, 400
M.FIRST_MIN, M.FIRST_MAX = 600, 1200   -- 10 to 20 minutes after the collector starts
M.EVERY, M.RETRY = 21600, 3600          -- then every 6 hours; an hour after a failure
M.SANE = 1700000000                     -- a clock before this (no NTP yet) never checks

function M.ver(s)
  local a, b, c, d = tostring(s or ""):match("^%s*v?(%d+)%.(%d+)%.(%d+)%.?(%d*)")
  if not a then return nil end
  return { tonumber(a), tonumber(b), tonumber(c), tonumber(d) or 0 }
end

function M.cmp(a, b)
  local x, y = M.ver(a), M.ver(b)
  if not x or not y then return nil end
  for i = 1, 4 do
    if x[i] ~= y[i] then return x[i] < y[i] and -1 or 1 end
  end
  return 0
end
local function newer(a, b) local c = M.cmp(a, b); return c ~= nil and c > 0 end

local function short(v)
  local a, b, c, d = tostring(v or ""):match("^%s*v?(%d+)%.(%d+)%.(%d+)%.?(%d*)")
  if not a then return nil end
  return d ~= "" and (a .. "." .. b .. "." .. c .. "." .. d) or (a .. "." .. b .. "." .. c)
end

-- one line of text: links as their text, spaces collapsed, cut at CHARS (on a character boundary)
local function clean(s)
  s = s:gsub("%[([^%]]*)%]%([^%)]*%)", "%1"):gsub("%s+", " "):gsub("^ ", ""):gsub(" $", "")
  if #s > M.CHARS then
    s = s:sub(1, M.CHARS - 3):gsub("[\192-\255][\128-\191]*$", ""):gsub(" ?$", "") .. "…"
  end
  return s
end

function M.parse(text, current, latest)
  text = tostring(text or ""):sub(1, M.MAX_NOTES)
  local out, more = {}, 0
  local r, sec, buf, kind
  local function flush()
    if not buf then return end
    local s = clean(table.concat(buf, " ")); buf = nil
    if s == "" or not r or not sec or sec.skip then return end
    if kind == "li" then
      r.n = r.n + 1
      if r.n > M.ITEMS then r.more = (r.more or 0) + 1; return end
      sec.items[#sec.items + 1] = s
    elseif not sec.h and #sec.items == 0 and not r.intro then r.intro = s
    elseif sec.h and #sec.items == 0 and not sec.p and not sec.capped then sec.p = s end
  end
  local function close()
    flush()
    if not r then return end
    local keep = {}
    for _, x in ipairs(r.sections) do
      if not x.skip and (#x.items > 0 or (x.p and not x.capped)) then keep[#keep + 1] = { h = x.h, p = x.p, items = x.items } end
    end
    r.sections, r.n = keep, nil
    if #out < M.RELEASES then out[#out + 1] = r else more = more + 1 end
    r, sec = nil, nil
  end
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line = line:gsub("\r$", "")
    local v, title = line:match("^## v?(%d+%.%d+%.%d+%.?%d*):?%s*(.-)%s*$")
    if v then
      close()
      if (not current or newer(v, current)) and (not latest or not newer(v, latest)) then
        sec = { items = {} }
        r = { version = v, title = title ~= "" and clean(title) or nil, sections = { sec }, n = 0 }
      end
    elseif line:match("^##%s") or line:match("^#%s") then
      close()
    elseif r then
      local h = line:match("^###%s+(.-)%s*$")
      local li = line:match("^%s?[%-%*]%s+(.*)$")
      if h then
        flush()
        -- capped: it starts after the item cap, so it is left out (its items count in more)
        sec = { h = clean(h), items = {}, skip = h:lower() == "development", capped = r.n >= M.ITEMS }
        r.sections[#r.sections + 1] = sec
      elseif li then
        flush(); buf, kind = { li }, "li"
      elseif line:match("^%s*$") then
        flush()
      elseif buf and (kind == "li" and line:match("^%s%s") or kind == "p") then
        buf[#buf + 1] = line
      else
        flush(); buf, kind = { line }, "p"
      end
    end
  end
  close()
  return out, more
end

-- the version file's one line, or nil (a captive portal's page, an error page)
local function version_of(text)
  return type(text) == "string" and #text < 64 and text:match("^%s*v?(%d+%.%d+%.%d+%.?%d*)%s*$") or nil
end

local function parse_json(text)
  local ok, jc = pcall(require, "luci.jsonc")
  if ok and jc and jc.parse then return jc.parse(text or "") end
  local ok2, sys = pcall(require, "lookout.sys")
  if ok2 and sys and sys.json and sys.json.parse then return sys.json.parse(text or "") end
  return nil
end

local function has(notes, v)
  for _, r in ipairs(type(notes) == "table" and notes or {}) do if type(r) == "table" and r.version == v then return true end end
  return false
end
-- a release's heading in a changelog ("## 0.9.9" or "## 0.9.9: title"; not "## 0.9.90")
local function holds(text, v)
  return type(text) == "string" and (text:find("\n## " .. v:gsub("%.", "%%.") .. "[:%s]") or text:find("\n## " .. v:gsub("%.", "%%.") .. "$")) ~= nil
end

function M.check(o)
  local site, raw, now = o.site or M.SITE, o.raw or M.RAW, o.now
  local prev = type(o.prev) == "table" and o.prev or {}
  local cur = short(o.current) or o.current
  local doc = { v = 1, tried = now, current = o.current, was = prev.was }

  -- Primary: query GitHub Releases API (https://api.github.com/repos/rvcool5/Lookout-Mxv/releases/latest)
  if not o.site or o.site == M.API then
    local raw_json = o.get(o.site or M.API)
    local rel = type(raw_json) == "string" and parse_json(raw_json) or nil
    local tag = type(rel) == "table" and type(rel.tag_name) == "string" and rel.tag_name or nil
    local latest = tag and short(tag) or nil
    if latest then
      doc.status, doc.checked, doc.latest, doc.tag = "ok", now, latest, tag
      doc.link = type(rel.html_url) == "string" and rel.html_url or (M.LINK .. "/tag/" .. tag)
      if type(rel.assets) == "table" then
        for _, a in ipairs(rel.assets) do
          if type(a) == "table" and type(a.name) == "string" and a.name:match("%.ipk$") then
            doc.asset_name = a.name
            doc.asset_url = type(a.browser_download_url) == "string" and a.browser_download_url or nil
            doc.asset_api = type(a.url) == "string" and a.url or nil
            break
          end
        end
      end
      local body = type(rel.body) == "string" and rel.body or ""
      local md = "## " .. latest .. (type(rel.name) == "string" and rel.name ~= "" and (": " .. rel.name) or "") .. "\n" .. body .. "\n"
      doc.notes, doc.more = M.parse(md, o.current, latest)
      if newer(latest, o.current) and #doc.notes == 0 then doc.notes_missing = true end
      return doc
    end
    doc.status, doc.error = "error", "unreachable"
    doc.checked, doc.latest, doc.tag, doc.link = prev.checked, prev.latest, prev.tag, prev.link
    doc.asset_name, doc.asset_url, doc.asset_api = prev.asset_name, prev.asset_url, prev.asset_api
    doc.notes, doc.more, doc.notes_missing = prev.notes, prev.more, prev.notes_missing
    return doc
  end

  local latest, rawv = version_of(o.get(site .. "/latest/VERSION")), nil
  if not latest then rawv = version_of(o.get(raw .. "/VERSION")); latest = rawv end
  if not latest then
    doc.status, doc.error = "error", "unreachable"
    doc.checked, doc.latest, doc.notes, doc.more, doc.notes_missing = prev.checked, prev.latest, prev.notes, prev.more, prev.notes_missing
    return doc
  end
  doc.status, doc.checked, doc.latest, doc.notes, doc.more = "ok", now, latest, {}, 0
  local w = type(doc.was) == "table" and doc.was or nil
  local fill = w and w.to == cur and M.ver(w.from) and not has(w.notes, cur)
  if not newer(latest, o.current) and not fill then return doc end
  local t
  if rawv then t = o.get(raw .. "/CHANGELOG.md")
  else
    t = o.get(site .. "/v" .. latest .. "/CHANGELOG.md")
    if not holds(t, latest) then t = version_of(o.get(raw .. "/VERSION")) == latest and o.get(raw .. "/CHANGELOG.md") or nil end
  end
  if not holds(t, latest) then t = nil end
  if newer(latest, o.current) then
    if t then doc.notes, doc.more = M.parse(t, o.current, latest) else doc.notes_missing = true end
  end
  if fill and t then doc.was = { from = w.from, to = w.to, notes = (M.parse(t, w.from, cur)) } end
  return doc
end

-- a check that could not run at all (no download program): written so the collector waits RETRY
function M.failed(o, why)
  local prev = type(o.prev) == "table" and o.prev or {}
  return { v = 1, tried = o.now, current = o.current, was = prev.was, status = "error", error = why or "unreachable",
           checked = prev.checked, latest = prev.latest, notes = prev.notes, more = prev.more, notes_missing = prev.notes_missing }
end

-- the command that updates this install: install.sh picks the package, or a vendor bundle whose
-- profile says the installer finds it (installer_finds), by itself; a standalone install must
-- name its kind and folder, or the installer would put a package (or a second copy in
-- /opt/lookout) beside it
M.PACKAGE, M.STANDALONE = "/usr/lib/lookout", "/opt/lookout"
function M.command(base, finds)
  base = tostring(base or ""):gsub("/+$", "")
  if finds or base == "" or base == M.PACKAGE then return M.COMMAND end
  if base == M.STANDALONE then return (M.COMMAND:gsub("| sh$", "| LOOKOUT_KIND=generic sh")) end
  if not base:match("^/[%w%._/%-]+$") then return M.COMMAND end
  return (M.COMMAND:gsub("| sh$", "| LOOKOUT_KIND=generic LOOKOUT_DIR=" .. base .. " sh"))
end

-- n: anything that differs between routers (the clock plus the process id); not math.random,
-- whose sequence is the collector's
function M.first_delay(n) return M.FIRST_MIN + math.floor(tonumber(n) or 0) % (M.FIRST_MAX - M.FIRST_MIN + 1) end

function M.due(doc, now, first)
  if not now or now < M.SANE then return false end
  local tried = type(doc) == "table" and tonumber(doc.tried) or nil
  if not tried then return now >= (first or now) end
  if tried > now + 300 then return true end   -- the clock stepped back (NTP after a reboot)
  return now - tried >= (doc.status == "error" and M.RETRY or M.EVERY)
end

function M.adopt(doc, current)
  if type(doc) ~= "table" or not doc.current or not newer(current, doc.current) then return doc, false end
  local moved, kept = {}, {}
  for _, r in ipairs(type(doc.notes) == "table" and doc.notes or {}) do
    if type(r) == "table" and not newer(r.version, current) then moved[#moved + 1] = r else kept[#kept + 1] = r end
  end
  doc.was = { from = short(doc.current), to = short(current), notes = moved }
  -- checked again 10 to 20 minutes after this start: newer notes, and what changed if this
  -- install is newer than the last check knew about
  doc.notes, doc.current, doc.tried = kept, current, nil
  return doc, true
end

function M.view(doc, current, o)
  o = o or {}
  local cur = short(current)
  local v = { v = 1, current = cur or "dev", auto = o.auto ~= false, newer = false, notes = {}, more = 0,
              command = M.command(o.base, o.finds), link = M.LINK }
  if not cur then v.status = "dev"; return v end
  doc = type(doc) == "table" and doc or {}
  v.status = doc.status == "ok" and "ok" or doc.status == "error" and "error" or "never"
  v.error = v.status == "error" and (doc.error or "unreachable") or nil
  v.tried, v.checked = tonumber(doc.tried), tonumber(doc.checked)
  if version_of(doc.latest) then
    v.latest = doc.latest
    v.newer = newer(doc.latest, cur)
    if v.newer then
      v.link = type(doc.link) == "string" and doc.link or (M.LINK .. "/tag/v" .. doc.latest)
      if type(doc.asset_url) == "string" and type(doc.asset_name) == "string" then
        v.command = "wget -O /tmp/" .. doc.asset_name .. " " .. doc.asset_url .. " && opkg install /tmp/" .. doc.asset_name
      end
      for _, r in ipairs(type(doc.notes) == "table" and doc.notes or {}) do
        if type(r) == "table" and newer(r.version, cur) then v.notes[#v.notes + 1] = r end
      end
      v.more = tonumber(doc.more) or 0
      v.notes_missing = #v.notes == 0 or nil
    end
  end
  local w = doc.was
  if type(w) == "table" and short(w.to) == cur and short(w.from) then
    v.was = { from = short(w.from), notes = type(w.notes) == "table" and w.notes or {} }
  end
  return v
end

return M
