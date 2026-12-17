-- dns_provider: detect and switch the router's upstream DNS provider (google | cloudflare | isp)
-- across stock OpenWrt (dnsmasq UCI or Lookout-managed AdGuard Home) and vendor hooks (e.g.
-- vendor/airtel/dns.lua). Unmanaged AdGuard Home and access points stay read-only.
--
-- Public:
--   PRESETS, VALID
--   classify(servers, noresolv) -> "google" | "cloudflare" | "isp" | "custom"
--   adguard_dns_config(provider, port) -> /control/dns_config payload
--   dnsmasq_uci_cmds(ref, provider, existing_servers) -> { "uci ...", ... }
--   read(cfg) -> { provider = ..., editable = bool } | nil
--   apply(ctx, provider) -> { ok = true, provider = ... } | nil, why
local sys = require "lookout.sys"
local A = require "lookout.probes.adguard"
local U = require "lookout.probes.putil"
local DM = require "lookout.probes.dnsmasq_uci"

local M = {
  DNSMASQ_PORT = 54,
  VALID = { google = true, cloudflare = true, isp = true },
  PRESETS = {
    google = {
      servers = { "8.8.8.8", "8.8.4.4", "2001:4860:4860::8888", "2001:4860:4860::8844" },
      fallback = { "1.1.1.1", "1.0.0.1" },
    },
    cloudflare = {
      servers = { "1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001" },
      fallback = { "8.8.8.8", "8.8.4.4" },
    },
    isp = { servers = {}, fallback = {} },
  },
}

local GOOGLE = {
  ["8.8.8.8"] = true, ["8.8.4.4"] = true,
  ["2001:4860:4860::8888"] = true, ["2001:4860:4860::8844"] = true,
  ["dns.google"] = true, ["https://dns.google/dns-query"] = true, ["tls://dns.google"] = true,
}
local CLOUDFLARE = {
  ["1.1.1.1"] = true, ["1.0.0.1"] = true,
  ["2606:4700:4700::1111"] = true, ["2606:4700:4700::1001"] = true,
  ["one.one.one.one"] = true, ["1dot1dot1dot1.cloudflare-dns.com"] = true,
  ["cloudflare-dns.com"] = true, ["https://cloudflare-dns.com/dns-query"] = true,
  ["https://1.1.1.1/dns-query"] = true, ["tls://1.1.1.1"] = true, ["tls://one.one.one.one"] = true,
}

local function q(v) return "'" .. tostring(v):gsub("'", "'\\''") .. "'" end
local function ok_exec(c) local r = sys.exec(c); return r == 0 or r == true end

local function norm_server(s)
  if type(s) ~= "string" then return nil end
  s = s:match("^%s*(.-)%s*$"):lower()
  if s == "" or s:sub(1, 1) == "#" then return nil end
  if s:match("^%[/.-/%]") or s:match("^/.-/") then return nil, "conditional" end
  s = s:gsub("@[%w%._%-]+$", "")
  -- strip :port on IPv4 or bracketed IPv6, keeping bare IPv6 intact
  local v6 = s:match("^%[([%x:]+)%]:?%d*$")
  if v6 then s = v6
  elseif s:match("^%d+%.%d+%.%d+%.%d+:%d+$") then s = s:match("^(%d+%.%d+%.%d+%.%d+):%d+$") end
  if s == "127.0.0.1" or s == "::1" or s == "localhost" then return nil, "loopback" end
  return s
end

-- Pure classification of an upstream server list.
function M.classify(servers, noresolv)
  local ext, loop = {}, false
  for _, raw in ipairs(servers or {}) do
    local s, kind = norm_server(raw)
    if s then ext[#ext + 1] = s
    elseif kind == "loopback" then loop = true end
  end
  if #ext == 0 then
    if loop then return nil, "loopback" end
    return noresolv and "custom" or "isp"
  end
  local all_g, all_cf = true, true
  for _, s in ipairs(ext) do
    if not GOOGLE[s] then all_g = false end
    if not CLOUDFLARE[s] then all_cf = false end
  end
  if all_g then return "google" end
  if all_cf then return "cloudflare" end
  return "custom"
end

function M.adguard_dns_config(provider, port, domain)
  port = port or M.DNSMASQ_PORT
  domain = (type(domain) == "string" and domain:match("^[%w%.%-]+$")) and domain or "lan"
  local lp = "127.0.0.1:" .. tostring(port)
  local p = M.PRESETS[provider]
  local up, fb
  if p and #p.servers > 0 then
    up = { "[/" .. domain .. "/]" .. lp }
    for _, s in ipairs(p.servers) do up[#up + 1] = s end
    fb = {}
    for _, s in ipairs(p.fallback) do fb[#fb + 1] = s end
  else
    up = { lp }
    fb = {}
  end
  return {
    ratelimit = 0,
    cache_optimistic = true,
    edns_cs_enabled = true,
    dnssec_enabled = false,
    upstream_mode = "load_balance",
    upstream_dns = up,
    fallback_dns = fb,
    local_ptr_upstreams = { lp },
    use_private_ptr_resolvers = true,
    resolve_clients = true,
  }
end

-- Build UCI commands to set dnsmasq's upstream servers while keeping conditional `/domain/ip` rules.
function M.dnsmasq_uci_cmds(ref, provider, existing_servers)
  ref = (ref and ref:match("^dhcp%.[%w_@%[%]]+$")) and ref or "dhcp.@dnsmasq[0]"
  local c = { "uci -q delete " .. ref .. ".server" }
  for _, raw in ipairs(existing_servers or {}) do
    if type(raw) == "string" and raw:match("^/.-/") then
      c[#c + 1] = "uci add_list " .. ref .. ".server=" .. q(raw)
    end
  end
  local p = M.PRESETS[provider]
  if p and #p.servers > 0 then
    c[#c + 1] = "uci set " .. ref .. ".noresolv='1'"
    for _, s in ipairs(p.servers) do c[#c + 1] = "uci add_list " .. ref .. ".server=" .. q(s) end
  else
    c[#c + 1] = "uci set " .. ref .. ".noresolv='0'"
  end
  return c
end

local function vendor_call(cfg, fn, ...)
  for _, m in ipairs((cfg and cfg.vendor) or {}) do
    local ok, v = pcall(require, m)
    if ok and type(v) == "table" and v[fn] then
      local a, b = v[fn](...)
      if a ~= nil or b ~= nil then return a, b end
    end
  end
end

local function dnsmasq_inst()
  local show = sys.run("uci -q show dhcp 2>/dev/null") or ""
  if show == "" then return {}, nil end
  local secs = U.uci(show)
  local dom
  for _, s in ipairs(secs) do if s.type == "dnsmasq" and type(s.o.domain) == "string" then dom = s.o.domain; break end end
  return DM.instances(secs), dom
end

function M.read_dnsmasq()
  local inst, dom = dnsmasq_inst()
  local i = inst[1]
  if not i then return nil end
  local prov = M.classify(i.servers, i.noresolv) or "isp"
  return { provider = prov, editable = (#inst == 1 and i.port == 53), inst = i, count = #inst, domain = dom }
end

function M.read_adguard(cfg)
  local info = A.get(cfg, "/control/dns_info")
  if not info or type(info.upstream_dns) ~= "table" then return nil end
  local prov, why = M.classify(info.upstream_dns, false)
  if not prov and why == "loopback" then
    local dm = M.read_dnsmasq()
    prov = dm and dm.provider or "isp"
  end
  return { provider = prov or "custom", editable = (cfg and cfg.adguard_managed == true) }
end

function M.read(cfg)
  cfg = cfg or {}
  if cfg.topology == "ap" then return nil end
  local vr = vendor_call(cfg, "dns_read", cfg)
  if vr then return vr end
  if cfg.dns_source == "adguard" or cfg.adguard_managed == true then
    local ag = M.read_adguard(cfg)
    if ag then return ag end
  end
  local dm = M.read_dnsmasq()
  if dm then
    if not dm.editable then
      -- dnsmasq off port 53: an unmanaged AdGuard Home may own DNS
      local ag = M.read_adguard(cfg)
      if ag then return ag end
    end
    return { provider = dm.provider, editable = dm.editable }
  end
  return nil
end

function M.apply(ctx, provider)
  ctx = ctx or {}
  local cfg = ctx.cfg or {}
  if not M.VALID[provider] then return nil, "provider" end
  if cfg.topology == "ap" then return nil, "ap_mode" end
  local vr, vwhy = vendor_call(cfg, "dns_apply", ctx, provider)
  if vr ~= nil or vwhy ~= nil then return vr, vwhy end

  local dm = M.read_dnsmasq()
  if cfg.adguard_managed == true then
    -- keep dnsmasq in sync so switching back to the built-in list preserves the chosen provider,
    -- and so ISP mode (which forwards via 127.0.0.1:54) immediately uses WAN resolvers
    if dm and dm.count == 1 then
      local cmds = M.dnsmasq_uci_cmds(dm.inst.section, provider, dm.inst.servers)
      cmds[#cmds + 1] = "uci commit dhcp"
      if ok_exec(table.concat(cmds, " && ")) then
        sys.exec("/etc/init.d/dnsmasq reload >/dev/null 2>&1")
      end
    end
    local port = (dm and dm.inst and dm.inst.port ~= 53 and dm.inst.port) or M.DNSMASQ_PORT
    local ok, why = A.send(cfg, "POST", "/control/dns_config", M.adguard_dns_config(provider, port, dm and dm.domain), 10)
    if not ok then return nil, "dns_" .. tostring(why) end
    return { ok = true, provider = provider }
  end

  if cfg.dns_source == "adguard" or (dm and not dm.editable and A.status(cfg)) then
    return nil, "dns_adguard_readonly"
  end
  if not dm or not dm.editable then return nil, "dns_unsupported" end

  local cmds = M.dnsmasq_uci_cmds(dm.inst.section, provider, dm.inst.servers)
  cmds[#cmds + 1] = "uci commit dhcp"
  if not ok_exec(table.concat(cmds, " && ")) then return nil, "dns_write" end
  sys.exec("/etc/init.d/dnsmasq reload >/dev/null 2>&1")
  return { ok = true, provider = provider }
end

return M
