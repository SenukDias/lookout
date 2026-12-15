-- probes/adblock_hosts: lookout's own ad blocker, a hosts file that dnsmasq answers from
-- (adblock.sh builds it; UCI addnhosts on OpenWrt, a vendor module elsewhere).
-- Probe interface (plan section 4):
--   ab_p:status()            -> { on, count, updated, busy, msg, allow = {}, managed = true }
--                               count/updated nil when adblock.sh has not reported them
--   ab_p:set(on)  ab_p:update()  ab_p:allow(domain, bool)    run adblock.sh in the background
--   ab_p:wire(build)         build the list if it is missing (a reboot; not when build == false)
--                            and make dnsmasq read it (each start of the collector, set(true))
-- Files: <data>/adblock.on (switch), <data>/adblock.allow (one domain per line),
-- <run>/adblock.status (key=value lines written by adblock.sh).
-- ctx.base / ctx.scriptenv: where adblock.sh is and the environment it needs (lookoutd and
-- api.lua each pass their own, as before).
local sys = require "lookout.sys"
local readf, writef = sys.readf, sys.writef

local M = { DOMAIN = "adblock", SRC = "hosts" }
local P = {}
P.__index = P

-- needs dnsmasq as the DNS source: the block list is a dnsmasq hosts file
function M.detect(ctx)
  local dns = ctx.probes and ctx.probes.dns
  if dns and dns.SRC == "dnsmasq" then return 10, "hosts" end
  return 0, "needs_dnsmasq"
end

function M.new(ctx)
  return setmetatable({ cfg = ctx.cfg, base = ctx.base or ctx.cfg.base, env = ctx.scriptenv or "",
                       dns_setup = ctx.probes and ctx.probes.dns_setup }, P)
end

function P:status()
  local cfg = self.cfg
  local s, allow, deny = {}, {}, {}
  for k, v in (readf(cfg.run_dir .. "/adblock.status") or ""):gmatch("(%w+)=([^\n]*)") do s[k] = v end
  for x in (readf(cfg.data_dir .. "/adblock.allow") or ""):gmatch("[^\n]+") do allow[#allow + 1] = x end
  for x in (readf(cfg.data_dir .. "/adblock.deny") or ""):gmatch("[^\n]+") do deny[#deny + 1] = x end
  return { on = readf(cfg.data_dir .. "/adblock.on") ~= nil, count = tonumber(s.count or ""), updated = tonumber(s.updated or ""),
           busy = s.busy == "1", msg = (s.msg and s.msg ~= "") and s.msg or nil, allow = allow, deny = #deny > 0 and deny or nil, managed = true }
end

local function run(self, cmd) sys.exec(self.env .. self.base .. "/adblock.sh " .. cmd .. " </dev/null >/dev/null 2>&1 &") end

-- dnsmasq answers from the list only when it reads the file: on OpenWrt any file in /tmp/hosts
-- (nothing to change), else UCI addnhosts through the dns_setup probe, or a vendor module. The list
-- is in RAM: after a reboot it is built again here (not when `build` is false: set() runs
-- adblock.sh itself). true when dnsmasq's config was changed.
function P:wire(build)
  local cfg = self.cfg
  local old = cfg.run_dir and cfg.run_dir .. "/adblock.hosts"
  if build ~= false and cfg.run_dir and not sys.exists(cfg.adblock_hosts or old) then run(self, "apply") end
  -- the list's place before it moved to /tmp/hosts (an upgrade without a reboot): ~5 MB of RAM
  if old and cfg.adblock_hosts and cfg.adblock_hosts ~= old and sys.exists(old) then sys.remove(old) end
  local d = self.dns_setup
  if not (d and d.wire_adblock) then return false end
  local ok, changed = pcall(d.wire_adblock, d)
  return ok and changed == true
end

function P:set(on)
  local cfg = self.cfg
  if on then writef(cfg.data_dir .. "/adblock.on", "1") else sys.remove(cfg.data_dir .. "/adblock.on") end
  if on then self:wire(false) end
  run(self, on and "on" or "off")
  return true
end

function P:update() run(self, "update"); return true end

-- returns false, "domain" for an invalid name
local function edit_domain_list(file, d, yes)
  d = tostring(d or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  if #d > 253 or not d:match("^[a-z0-9][a-z0-9%.%-_]*$") then return nil, "domain" end
  local data, why = sys.read_checked(file)
  if not data and why ~= "missing" then return nil, "storage_read" end
  local l = {}
  for x in (data or ""):gmatch("[^\n]+") do if x ~= d then l[#l + 1] = x end end
  if yes ~= false then l[#l + 1] = d end
  if not writef(file, #l > 0 and table.concat(l, "\n") .. "\n" or "") then return nil, "storage_write" end
  return d
end

function P:allow(d, yes)
  local ok, why = edit_domain_list(self.cfg.data_dir .. "/adblock.allow", d, yes)
  if not ok then return nil, why end
  run(self, "apply")
  return true
end

function P:deny(d, yes)
  local cfg = self.cfg
  local dom, why = edit_domain_list(cfg.data_dir .. "/adblock.deny", d, yes)
  if not dom then return nil, why end
  if yes ~= false then self:wire(false) end
  run(self, "apply")
  return true
end

return M
