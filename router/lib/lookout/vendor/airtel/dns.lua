-- vendor/airtel/dns: read and change the upstream DNS provider on the Airtel AOT5222ZY vendor
-- firmware, where /etc/cf-dns.sh owns /var/fyi/sys/dnsmasq.conf (no UCI dnsmasq).
local sys = require "lookout.sys"
local DP = require "lookout.dns_provider"

local M = {
  CONF = "/var/fyi/sys/dnsmasq.conf",
  WATCHER = "/etc/cf-dns.sh",
}

local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end

local function conf_servers(text)
  local l = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local s = line:match("^%s*server=([^%s#]+)")
    if s then l[#l + 1] = s end
  end
  return l
end

function M.dns_read(cfg)
  cfg = cfg or {}
  local data = cfg.data_dir or "/tmp/app/lookout/data"
  local pf = (sys.readf(data .. "/dns-provider") or ""):match("^%s*(%a+)%s*$")
  local conf = sys.readf(M.CONF)
  local prov
  if conf then
    prov = DP.classify(conf_servers(conf), false)
  elseif pf and DP.VALID[pf] then
    prov = pf
  end
  if not prov then return nil end
  local editable = sys.exists(M.WATCHER) or sys.exists(M.CONF)
  return { provider = prov, editable = editable }
end

function M.dns_apply(ctx, provider)
  ctx = ctx or {}
  local cfg = ctx.cfg or {}
  local data = ctx.data or cfg.data_dir or "/tmp/app/lookout/data"
  local run = ctx.run or cfg.run_dir or "/tmp/lookout"
  local watcher = sys.exists(M.WATCHER) and M.WATCHER
    or ((ctx.base or cfg.base) and ((ctx.base or cfg.base) .. "/lib/lookout/vendor/airtel/cf-dns.sh"))
  if not watcher or not sys.exists(watcher) then return nil, "dns_unsupported" end
  if not sys.writef(data .. "/dns-provider", provider .. "\n") then return nil, "storage_write" end
  local cmd = "CF_DNS_ONCE=1 LOOKOUT_DATA=" .. q(data) .. " LOOKOUT_RUN=" .. q(run) .. " sh " .. q(watcher) .. " >/dev/null 2>&1"
  local r = sys.exec(cmd)
  if r ~= 0 and r ~= true then return nil, "dns_write" end
  return { ok = true, provider = provider }
end

return M
