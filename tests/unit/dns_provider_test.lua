-- dns_provider: upstream DNS provider detection and switching across stock OpenWrt (dnsmasq UCI
-- and Lookout-managed AdGuard Home) and Airtel AOT5222ZY vendor firmware (vendor/airtel/dns + cf-dns.sh).
local T = ...
local sys = require "lookout.sys"
local DP = require "lookout.dns_provider"

T.test("dns_provider: classifies Google, Cloudflare, ISP, custom, conditional and loopback lists", function()
  T.eq(DP.classify({ "8.8.8.8", "8.8.4.4", "2001:4860:4860::8888" }, true), "google")
  T.eq(DP.classify({ "[/lan/]127.0.0.1:54", "8.8.8.8", "8.8.4.4" }, false), "google")
  T.eq(DP.classify({ "8.8.8.8@ppp111", "2001:4860:4860::8888@ppp111" }, false), "google")
  T.eq(DP.classify({ "1.1.1.1", "1.0.0.1", "2606:4700:4700::1111" }, true), "cloudflare")
  T.eq(DP.classify({ "[/lan/]127.0.0.1:54", "1.1.1.1" }, false), "cloudflare")
  T.eq(DP.classify({}, false), "isp")
  T.eq(DP.classify({ "/corp.internal/10.0.0.5" }, false), "isp")
  T.eq(DP.classify({ "9.9.9.9" }, true), "custom")
  T.eq(DP.classify({ "8.8.8.8", "1.1.1.1" }, true), "custom")
  local p, why = DP.classify({ "127.0.0.1:54" }, false)
  T.eq(p, nil); T.eq(why, "loopback")
end)

T.test("dns_provider: adguard_dns_config sets LAN-safe defaults (ratelimit=0, optimistic cache, ECS, no DNSSEC)", function()
  local g = DP.adguard_dns_config("google", 54)
  T.eq(g.ratelimit, 0)
  T.eq(g.cache_optimistic, true)
  T.eq(g.edns_cs_enabled, true)
  T.eq(g.dnssec_enabled, false)
  T.same(g.upstream_dns, { "[/lan/]127.0.0.1:54", "8.8.8.8", "8.8.4.4", "2001:4860:4860::8888", "2001:4860:4860::8844" })
  T.same(g.fallback_dns, { "1.1.1.1", "1.0.0.1" })
  local cf = DP.adguard_dns_config("cloudflare", 54)
  T.same(cf.upstream_dns, { "[/lan/]127.0.0.1:54", "1.1.1.1", "1.0.0.1", "2606:4700:4700::1111", "2606:4700:4700::1001" })
  T.same(cf.fallback_dns, { "8.8.8.8", "8.8.4.4" })
  local isp = DP.adguard_dns_config("isp", 54)
  T.same(isp.upstream_dns, { "127.0.0.1:54" })
  T.same(isp.fallback_dns, {})
end)

T.test("dns_provider: dnsmasq_uci_cmds preserves conditional routes and toggles noresolv", function()
  local c1 = DP.dnsmasq_uci_cmds("dhcp.@dnsmasq[0]", "google", { "/home.corp/10.0.0.2", "1.1.1.1" })
  T.eq(c1[1], "uci -q delete dhcp.@dnsmasq[0].server")
  T.eq(c1[2], "uci add_list dhcp.@dnsmasq[0].server='/home.corp/10.0.0.2'")
  T.eq(c1[3], "uci set dhcp.@dnsmasq[0].noresolv='1'")
  T.eq(c1[4], "uci add_list dhcp.@dnsmasq[0].server='8.8.8.8'")
  local c2 = DP.dnsmasq_uci_cmds("dhcp.@dnsmasq[0]", "isp", { "8.8.8.8" })
  T.same(c2, { "uci -q delete dhcp.@dnsmasq[0].server", "uci set dhcp.@dnsmasq[0].noresolv='0'" })
end)

T.test("dns_provider: OpenWrt dnsmasq and managed/unmanaged AdGuard Home read + apply", function()
  local real = { run = sys.run, exec = sys.exec, http = sys.http, readf = sys.readf }
  local dhcp_out, http_get, http_post, ran = "", {}, {}, {}
  sys.run = function(c) if c:match("uci %-q show dhcp") then return dhcp_out end; return "" end
  sys.exec = function(c) ran[#ran + 1] = c; return 0 end
  sys.http = function(url, h)
    local path = url:match("^http://[^/]+(.*)$")
    if h.method == "POST" then http_post[path] = sys.json.parse(h.body); return 200, "{}" end
    if http_get[path] then return 200, http_get[path] end
    return nil, "refused"
  end
  sys.readf = function(p) if p == "/etc/lookout/adguard.pass" then return "pw\n" end; return real.readf(p) end

  local ok, err = pcall(function()
    -- 1. Stock OpenWrt built-in dnsmasq on port 53
    dhcp_out = "dhcp.@dnsmasq[0]=dnsmasq\ndhcp.@dnsmasq[0].noresolv='1'\ndhcp.@dnsmasq[0].server='1.1.1.1' '1.0.0.1'\n"
    T.same(DP.read({}), { provider = "cloudflare", editable = true })
    local r = DP.apply({ cfg = {} }, "google")
    T.same(r, { ok = true, provider = "google" })
    T.ok(ran[1]:match("server='8%.8%.8%.8'") and ran[1]:match("uci commit dhcp"))
    T.ok(ran[2]:match("dnsmasq reload"))

    -- 2. Stock OpenWrt + managed AdGuard Home (syncs dnsmasq AND updates AdGuard)
    ran, http_post = {}, {}
    dhcp_out = "dhcp.@dnsmasq[0]=dnsmasq\ndhcp.@dnsmasq[0].port='54'\ndhcp.@dnsmasq[0].noresolv='1'\ndhcp.@dnsmasq[0].server='1.1.1.1'\n"
    http_get["/control/dns_info"] = '{"upstream_dns":["[/lan/]127.0.0.1:54","8.8.8.8","8.8.4.4"]}'
    local ag_cfg = { dns_source = "adguard", adguard_managed = true, adguard_user = "lookout" }
    T.same(DP.read(ag_cfg), { provider = "google", editable = true })
    T.same(DP.apply({ cfg = ag_cfg }, "isp"), { ok = true, provider = "isp" })
    T.ok(ran[1]:match("noresolv='0'") and ran[1]:match("uci commit dhcp"), "dnsmasq synced for ISP + future switch back")
    T.same(http_post["/control/dns_config"].upstream_dns, { "127.0.0.1:54" })
    T.eq(http_post["/control/dns_config"].ratelimit, 0)

    -- 3. Unmanaged AdGuard Home: detected read-only, apply refused
    http_get["/control/status"] = '{"running":true}'
    local ro_cfg = { dns_source = "adguard", adguard_managed = false }
    T.same(DP.read(ro_cfg), { provider = "google", editable = false })
    T.same({ DP.apply({ cfg = ro_cfg }, "cloudflare") }, { nil, "dns_adguard_readonly" })

    -- 4. AP mode: nil on read, refused on apply
    T.eq(DP.read({ topology = "ap" }), nil)
    T.same({ DP.apply({ cfg = { topology = "ap" } }, "google") }, { nil, "ap_mode" })
  end)
  for k, v in pairs(real) do sys[k] = v end
  if not ok then error(err, 0) end
end)

T.test("dns_provider: Airtel cf-dns.sh switches between cloudflare, google, and isp", function()
  local MP = require "minpath"
  local tmp = T.tmpdir()
  local q = "'" .. tmp .. "'"
  os.execute("mkdir -p " .. q .. "/stub " .. q .. "/bin " .. q .. "/run " .. q .. "/data")
  local C = tmp .. "/dnsmasq.conf"
  local PF = tmp .. "/data/dns-provider"
  local GW = tmp .. "/dnsgw"
  T.writef(GW, "1_1_1_1:ppp111:203.0.113.2:117.96.122.122,59.144.144.100\n")
  T.writef(C, "server=117.96.122.122@ppp111\nserver=59.144.144.100@ppp111\n")
  for _, n in ipairs({ "killall", "pidof", "dnsmasq", "logger" }) do
    T.writef(tmp .. "/stub/" .. n, "#!/bin/sh\necho " .. n .. " >> " .. q .. "/called\n")
  end
  os.execute("chmod 755 " .. q .. "/stub/*")
  local path = tmp .. "/stub:" .. MP.fill(tmp .. "/bin")
  local W = T.ROOT .. "/router/lib/lookout/vendor/airtel/cf-dns.sh"
  local function once()
    return T.sh("PATH='" .. path .. "' CF_DNS_ONCE=1 CF_DNS_CONF='" .. C .. "' CF_DNS_PROVIDER_FILE='" .. PF ..
      "' CF_DNS_DNSGW='" .. GW .. "' LOOKOUT_RUN='" .. tmp .. "/run' sh '" .. W .. "' 2>&1; echo rc=$?")
  end
  -- 1. Default (no provider file) -> Cloudflare, saving original ISP servers
  T.match(once(), "rc=0")
  local c1 = T.readf(C)
  T.match(c1, "server=1%.1%.1%.1@ppp111")
  T.match(c1, "log%-queries")
  T.match(T.readf(tmp .. "/run/isp-dns.servers") or "", "117%.96%.122%.122")

  -- 2. Switch to Google
  T.writef(PF, "google\n")
  T.match(once(), "rc=0")
  local c2 = T.readf(C)
  T.match(c2, "server=8%.8%.8%.8@ppp111")
  T.match(c2, "server=2001:4860:4860::8888@ppp111")

  -- 3. Switch back to ISP (restores saved ISP servers without reboot)
  T.writef(PF, "isp\n")
  T.match(once(), "rc=0")
  local c3 = T.readf(C)
  T.match(c3, "server=117%.96%.122%.122@ppp111")
  T.match(c3, "server=59%.144%.144%.100@ppp111")
  T.match(c3, "log%-queries")

  -- 4. Second pass on ISP does nothing (no unnecessary dnsmasq restart)
  os.remove(tmp .. "/called")
  T.match(once(), "rc=0")
  T.eq(T.readf(tmp .. "/called"), nil, "isp config already matches")

  -- 5. Fallback to /var/dnsmasq/dnsgw when isp-dns.servers is absent
  os.remove(tmp .. "/run/isp-dns.servers")
  T.writef(PF, "google\n"); once()
  T.writef(PF, "isp\n"); once()
  T.match(T.readf(C), "server=117%.96%.122%.122@ppp111")

  os.execute("rm -rf " .. q)
end)
