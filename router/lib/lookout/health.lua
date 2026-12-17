-- health: the dashboard banner's items (state.health, plan 16.8), every source in one place.
--
--   register(source, fn)   fn(ctx) -> { item, ... } for one of SOURCES (replaces an earlier fn)
--   items(ctx) -> health[] the registered sources in SOURCES order; a source that fails is left out
--   IDS                    every id an item can have -> its source ("lost_*": one per doctor check
--                          that worked at setup and no longer does)
--   known(id) -> bool
--   item = { id, level = "error" | "warn" | "info", text, fix?, action?, since? }
--
-- storage (store.lua), sync (sync/queue.lua) and aps (nodes.lua: an access point the owner named,
-- or another lookout the owner confirmed, that does not answer, by name up to three; apfeed.lua: a
-- connected access point whose sign-in is gone or whose admin page cannot be read) are registered
-- here. setup (setupd.health, the doctor report against the
-- one saved at setup), remote (remote/handlers.lua) and vpn (vpn/handlers.health_items: a
-- connection down while its devices have no internet, the firewall refused the VPN rules,
-- WireGuard gone) are registered by
-- lookoutd, which holds their state. ctx = { data_free = bytes free where history is kept }
-- (normalize.build).
--
-- Plan 16.8 ids not produced yet: iface_missing (needs a fallback interface, which config.load
-- does not have), iface_new (needs clients per new segment against the setup baseline),
-- offload_hides (coverage).
local M = {}

M.SOURCES = { "storage", "setup", "dns", "remote", "vpn", "sync", "aps" }

M.IDS = {
  storage_missing = "storage", storage_perms = "storage", write_budget = "storage", storage_full = "storage",
  config_newer = "setup", setup_unfinished = "setup", firmware_changed = "setup", ["lost_*"] = "setup",
  clock_unset = "setup", low_memory = "setup",
  dns_silent = "dns",
  remote_missing = "remote", remote_public = "remote",
  vpn_down = "vpn", vpn_rules = "vpn", vpn_missing = "vpn",
  sync_backlog = "sync",
  ap_down = "aps", ap_feed = "aps",
}

function M.known(id)
  return type(id) == "string" and (M.IDS[id] ~= nil or (id:match("^lost_[%w_]+$") ~= nil))
end

local FN = {
  storage = function(ctx) return require("lookout.store").health(ctx) end,
  dns = function(ctx) return require("lookout.analytics.dnsstate").health(ctx) end,
  sync = function() return require("lookout.sync.queue").health() end,
  aps = function() return require("lookout.nodes").health() end,
}

function M.register(source, fn)
  local ok = false
  for _, s in ipairs(M.SOURCES) do if s == source then ok = true end end
  assert(ok, "health source " .. tostring(source))
  FN[source] = fn
end

function M.items(ctx)
  ctx = ctx or {}
  local out = {}
  for _, s in ipairs(M.SOURCES) do
    if FN[s] then
      local ok, h = pcall(FN[s], ctx)
      if ok and type(h) == "table" then for _, x in ipairs(h) do out[#out + 1] = x end end
    end
  end
  return out
end

return M
