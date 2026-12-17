-- analytics/events: the event list (P.events, newest 400) that the Events page shows; every
-- event is also queued for the cloud sync.
-- Public: init(L); event(mac, kind, text)
local sys = require "lookout.sys"
local U = require "lookout.util"
local Q = require "lookout.sync.queue"
local ring, now = U.ring, sys.now

local M = { revision = 0 }
local P, privacy
function M.init(L) P, privacy = L.P, L.privacy end

local function event(mac, kind, text, ts_opt)
  local who = mac == "router" and "router" or tostring(mac or ""):lower()
  if who == "" or (privacy and privacy[who]) then return end
  local at = ts_opt and math.floor(ts_opt) or math.floor(now())
  local n = #P.events
  M.revision = M.revision + 1
  ring(P.events, { at, who, kind, text }, 400)
  if ts_opt and n > 0 and P.events[#P.events - 1] and at < (P.events[#P.events - 1][1] or 0) then
    table.sort(P.events, function(a, b) return (a[1] or 0) < (b[1] or 0) end)
  end
  Q.uprow("events", at, who, kind, text)
end
M.event = event

return M
