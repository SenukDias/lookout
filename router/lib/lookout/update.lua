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

M.SITE = "https://lookout.rohitm.dev"
M.RAW = "https://raw.githubusercontent.com/TheRohit/lookout/dist"
M.LINK = "https://github.com/TheRohit/lookout/releases"
M.COMMAND = "wget -qO- https://lookout.rohitm.dev/install.sh | sh"
M.MAX_NOTES = 262144
M.RELEASES, M.ITEMS, M.CHARS = 6, 12, 400
M.FIRST_MIN, M.FIRST_MAX = 600, 1200   -- 10 to 20 minutes after the collector starts
M.EVERY, M.RETRY = 21600, 3600          -- then every 6 hours; an hour after a failure
M.SANE = 1700000000                     -- a clock before this (no NTP yet) never checks

function M.ver(s)
  local a, b, c = tostring(s or ""):match("^%s*v?(%d+)%.(%d+)%.(%d+)%-?r?%d*%s*$")
  if not a then return nil end
  return { tonumber(a), tonumber(b), tonumber(c) }
end

function M.cmp(a, b)
  local x, y = M.ver(a), M.ver(b)
  if not x or not y then return nil end
  for i = 1, 3 do
    if x[i] ~= y[i] then return x[i] < y[i] and -1 or 1 end
  end
  return 0
end
local function newer(a, b) local c = M.cmp(a, b); return c ~= nil and c > 0 end

local function short(v) return tostring(v or ""):match("^%s*v?(%d+%.%d+%.%d+)") end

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
    local v, title = line:match("^## v?(%d+%.%d+%.%d+):?%s*(.-)%s*$")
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
  return type(text) == "string" and #text < 64 and text:match("^%s*(%d+%.%d+%.%d+)%s*$") or nil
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
  local cur = M.ver(o.current) and o.current:match("^%s*v?(%d+%.%d+%.%d+)") or o.current
  local doc = { v = 1, tried = now, current = o.current, was = prev.was }
  local latest, rawv = version_of(o.get(site .. "/latest/VERSION")), nil
  if not latest then rawv = version_of(o.get(raw .. "/VERSION")); latest = rawv end
  if not latest then
    -- keep what the last good check found, so a day offline does not hide an update
    doc.status, doc.error = "error", "unreachable"
    doc.checked, doc.latest, doc.notes, doc.more, doc.notes_missing = prev.checked, prev.latest, prev.notes, prev.more, prev.notes_missing
    return doc
  end
  doc.status, doc.checked, doc.latest, doc.notes, doc.more = "ok", now, latest, {}, 0
  -- what changed in the update this install now runs, when the last check had no notes for it
  local w = type(doc.was) == "table" and doc.was or nil
  local fill = w and w.to == cur and M.ver(w.from) and not has(w.notes, cur)
  if not newer(latest, o.current) and not fill then return doc end
  -- the changelog of the newest release holds every older one. The dist branch's when its VERSION
  -- answered (the site did not: don't wait for it twice), else the site's, else the branch's when
  -- it holds that release.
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
      v.link = M.LINK .. "/tag/v" .. doc.latest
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
