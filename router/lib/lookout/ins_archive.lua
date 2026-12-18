-- Completed Insights and map summaries on USB. Keep the frequently rewritten
-- ins.json small. Read the rest in pages, only for a long dashboard range.
local sys = require "lookout.sys"
local store = require "lookout.store"
local M = { DIR = "/ins-days", RECENT = 35 }
local DATE = "^%d%d%d%d%-%d%d%-%d%d$"
local FILE = "^(%d%d%d%d%-%d%d%-%d%d)%.json$"

-- Called on the first save and once a day, after queued uploads have been
-- prepared. This also moves older days out of a pre-upgrade 90-day ins.json.
function M.roll(data, ins, t, retention, frozen)
  local dir, keep = data .. M.DIR, store.first_day(t, retention)
  local recent, today = store.first_day(t, M.RECENT), sys.date("%Y-%m-%d", t)
  local files, err = sys.ls(dir)
  local saved, ok = {}, not err
  for _, f in ipairs(files) do
    local k = f:match(FILE)
    if k then
      if k < keep then ok = sys.remove(dir .. "/" .. f) and ok
      elseif retention < 90 then
        -- A shorter custom window can still include days outside ins.json.
        local row = sys.loadjson(dir .. "/" .. f)
        if row and type(row.day) == "table" then
          if frozen and k < today then
            frozen[k] = frozen[k] or sys.json.stringify(row.day)
          else
            ins.days[k] = ins.days[k] or row.day
          end
          ok = sys.remove(dir .. "/" .. f) and ok
        else ok = false end
      else saved[k] = true end
    end
  end
  -- Save each finished day once, even while it is still in the recent copy.
  -- A restart with the drive disconnected can replace that copy on reconnect.
  if retention >= 90 and not store.state.fallback then
    if not sys.stat(dir) then sys.mkdir(dir) end
    local function write_day(k, raw_json, tbl)
      if not saved[k] and k >= keep and k < today and k:match(DATE) then
        if tbl and tbl.geo then tbl.geo.w = nil end
        local out = {}
        for _, o in ipairs(ins.out) do
          if sys.date("%Y-%m-%d", o[1]) == k then out[#out + 1] = o end
        end
        local payload = raw_json and ('{"day":' .. raw_json .. ',"out":' .. sys.json.stringify(out) .. "}")
          or sys.json.stringify({ day = tbl, out = out })
        saved[k] = sys.writef(dir .. "/" .. k .. ".json", payload)
        if not saved[k] then ok = false end
      end
    end
    for k, d in pairs(ins.days) do write_day(k, nil, d) end
    if frozen then
      for k, s in pairs(frozen) do if not ins.days[k] then write_day(k, s, nil) end end
    end
  end
  for k in pairs(ins.days) do
    if k < keep or (k < recent and (saved[k] or store.state.fallback)) then ins.days[k] = nil end
  end
  if frozen then
    for k in pairs(frozen) do
      if k < keep or (k < recent and (saved[k] or store.state.fallback)) then frozen[k] = nil end
    end
  end
  return ok
end

function M.page(data, from, retention)
  local dir = data .. M.DIR
  local files, err = sys.ls(dir)
  if err then return nil end
  local keep = store.first_day(sys.time(), retention)
  local page, count = { days = {}, out = {} }, 0
  for _, f in ipairs(files) do
    local k = f:match(FILE)
    if k and k >= from and k >= keep then
      if count == 31 then page.next = k; break end
      local row = sys.loadjson(dir .. "/" .. f)
      if not row or type(row.day) ~= "table" or type(row.out) ~= "table" then return nil end
      page.days[k] = row.day
      for _, o in ipairs(row.out) do page.out[#page.out + 1] = o end
      count = count + 1
    end
  end
  return page
end

function M.erase(data, mac, redact)
  local dir = data .. M.DIR
  local files, err = sys.ls(dir)
  local ok = not err
  for _, f in ipairs(files) do
    if f:match(FILE) then
      local path = dir .. "/" .. f
      local row = sys.loadjson(path)
      if not row or type(row.day) ~= "table" then ok = false
      else
        local valid, changed = pcall(redact, row.day, mac)
        if not valid then ok = false
        elseif changed then ok = sys.writef(path, sys.json.stringify(row)) and ok end
      end
    end
  end
  return ok
end

return M
