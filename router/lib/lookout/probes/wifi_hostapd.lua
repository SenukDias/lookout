-- probes/wifi_hostapd: radios, SSIDs and stations on stock OpenWrt from hostapd's ubus objects
-- (`hostapd.<ifname>` get_status / get_clients / del_client), discovery through
-- `network.wireless status`, and `iw` for what hostapd does not report (width, tx power, noise,
-- retries, inactive and connected time, NSS). Plan section 4 "Wi-Fi", 8.2.
--
--   detect(ctx) -> score, reason       85 when `ubus list` has hostapd.<ifname> objects, else 0
--   new(ctx) -> wifi_p
--     wifi_p:radios() -> { { id, phy, band, channel, freq_mhz, width_mhz, txpower_dbm, noise_dbm, standard,
--                            bss = { { ifname, ssid, bssid, segment, hidden, mld } } } }
--       id = UCI radio section ("radio1", or the phy when there is no wireless status); band "2.4"|"5"|"6"
--     wifi_p:stations() -> { [mac] = { ifname, radio, ssid, band, channel, signal, signal_avg, noise, rx_bytes, tx_bytes,
--                                       rx_packets, tx_packets, tx_retries, tx_failed, rx_rate, tx_rate, inactive_ms,
--                                       connected_s, standard, nss, airtime_rx_us, airtime_tx_us, src, links, mld, assoc_link } }
--       bytes and packets are counted at the AP (rx = received from the station); rates in bits/s;
--       src = "hostapd+iw" | "hostapd" | "iw"; links = nil, or for a multi-link (MLO) station keyed by
--       its MLD address: { { id, address, bssid, band } } with mld = our AP MLD address and assoc_link
--       = the association link's id (OpenWrt main only; band from the BSSID of one of our BSS)
--     wifi_p:station(mac) -> one entry, fresh;  wifi_p:kick(mac) -> true | nil, reason
--   pure (tests): parse_iw_stations(text) parse_iw_info(text) parse_survey(text) parse_clients(json, ref, rel)
--                 rate_scale(clients, ref, rel) fw_scale(rel) release_of(text)
--     bss_objects(ubus_list_text) build_radios(wireless, statuses, iwinfo, surveys)
local sys = require "lookout.sys"
local U = require "lookout.probes.putil"

local M = { DOMAIN = "wifi", SRC = "hostapd+iw", RETRIES = true, TTL = 30 }

------------------------------------------------------------------ parsers
-- `iw dev <if> station dump` -> { [mac] = {...} } with the section 4 field names
function M.parse_iw_stations(text)
  local st, cur = {}, nil
  for line in (text or ""):gmatch("[^\n]+") do
    local mac = line:match("^Station (%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
    if mac then cur = {}; st[mac:lower()] = cur
    elseif cur then
      local k, v = line:match("^%s*([%a][%a %-/]*):%s*(.-)%s*$")
      if k == "rx bytes" then cur.rx_bytes = tonumber(v)
      elseif k == "tx bytes" then cur.tx_bytes = tonumber(v)
      elseif k == "rx packets" then cur.rx_packets = tonumber(v)
      elseif k == "tx packets" then cur.tx_packets = tonumber(v)
      elseif k == "tx retries" then cur.tx_retries = tonumber(v)
      elseif k == "tx failed" then cur.tx_failed = tonumber(v)
      elseif k == "signal" then cur.signal = tonumber(v:match("^(%-?%d+)"))
      elseif k == "signal avg" then cur.signal_avg = tonumber(v:match("^(%-?%d+)"))
      elseif k == "inactive time" then cur.inactive_ms = tonumber(v:match("(%d+)"))
      elseif k == "connected time" then cur.connected_s = tonumber(v:match("(%d+)"))
      elseif k == "tx bitrate" then local r, s, n = U.parse_bitrate(v); cur.tx_rate = r; cur.standard = s or cur.standard; cur.nss = n or cur.nss
      elseif k == "rx bitrate" then local r, s, n = U.parse_bitrate(v); cur.rx_rate = r; cur.standard = cur.standard or s; cur.nss = cur.nss or n end
    end
  end
  return st
end

-- `iw dev <if> info` -> { phy, channel, freq_mhz, width_mhz, txpower_dbm, ssid, type }
function M.parse_iw_info(text)
  if type(text) ~= "string" or text == "" then return nil end
  local ch, mhz = text:match("channel (%d+) %((%d+) MHz%)")
  return { phy = (text:match("\n%s*wiphy (%d+)") and ("phy" .. text:match("\n%s*wiphy (%d+)"))) or nil,
           channel = tonumber(ch), freq_mhz = tonumber(mhz), width_mhz = tonumber(text:match("width: (%d+) MHz")),
           txpower_dbm = tonumber(text:match("txpower ([%-%d%.]+) dBm")), ssid = text:match("\n%s*ssid ([^\n]+)"),
           type = text:match("\n%s*type (%S+)") }
end

-- `iw dev <if> survey dump` -> noise of the channel "[in use]", or nil
function M.parse_survey(text)
  -- the noise line that follows the "[in use]" frequency line
  local inuse = false
  for line in (text or ""):gmatch("[^\n]+") do
    if line:match("^Survey data") then inuse = false end
    if line:find("%[in use%]") then inuse = true end
    local n = line:match("noise:%s*(%-?%d+)")
    if inuse and n then return tonumber(n) end
  end
  return nil
end

-- hostapd's rate unit depends on its build: kbit/s on older and vendor builds, 10 bit/s on stock
-- OpenWrt 23.05, 24.10 and 25.12 (driver_nl80211.c already turns the kernel's 100 kbit/s into kbit/s,
-- and OpenWrt's ubus.c multiplies by 100 again; an Archer C6 v2 on 25.12.6 sent tx 13000000 /
-- rx 8670000 for iwinfo's 130.0 / 86.7 MBit/s). One unit per answer, decided in this order:
--   1. iw / iwinfo list some of its stations with a rate (in their own unit): the ratio of theirs to
--      hostapd's number, about 10 for 10 bit/s and about 1000 for kbit/s, decides for the whole
--      answer, the stations they don't list too (theirs still win for the ones they list);
--   2. the firmware: stock OpenWrt 23.05 or later, or a snapshot -> 10 bit/s; an older OpenWrt
--      release -> kbit/s (release: { distribution, version }, as `system board` gives it;
--      release_of() reads /etc/openwrt_release the same way). Another distribution says nothing
--      (forks built on 23.05 or later carry the same hostapd change; older ones and vendor builds
--      do not): the size decides;
--   3. only then the size: no station's link reaches 12 Gbit/s, so a number above 12000000 means
--      10 bit/s (an answer whose stations are all under 120 Mbit/s, often on 2.4 GHz, looks like
--      kbit/s here: why it comes last).
-- -> the factor that turns this answer's rates into bit/s, and which rule decided (ref|fw|size)
local RATE_10BPS = 12000000
local function by_ratio(cl, ref)
  if type(ref) ~= "table" then return nil end
  local v10, v1000 = 0, 0
  for mac, c in pairs(cl) do
    local m, r = U.mac(mac), type(c) == "table" and type(c.rate) == "table" and c.rate or nil
    local w = m and r and type(ref[m]) == "table" and ref[m] or nil
    if w then
      for _, d in ipairs({ "rx", "tx" }) do
        local raw, bps = tonumber(r[d]), tonumber(w[d .. "_rate"])
        if raw and raw > 0 and bps and bps > 0 then
          local q = bps / raw
          if q > 3 and q < 30 then v10 = v10 + 1 elseif q > 300 and q < 3000 then v1000 = v1000 + 1 end
        end
      end
    end
  end
  if v10 > v1000 then return 10 elseif v1000 > v10 then return 1000 end
end
function M.fw_scale(rel)
  rel = type(rel) == "table" and rel or {}
  local v, d = rel.version, rel.distribution
  if type(v) ~= "string" then return nil end
  if type(d) == "string" and d ~= "OpenWrt" then return nil end
  if v:match("^SNAPSHOT") then return 10 end
  local a, b = v:match("^(%d+)%.(%d+)")
  a, b = tonumber(a), tonumber(b)
  if not a then return nil end
  return (a > 23 or (a == 23 and b >= 5)) and 10 or 1000
end
-- /etc/openwrt_release -> { distribution, version } (DISTRIB_ID, DISTRIB_RELEASE)
function M.release_of(text)
  text = type(text) == "string" and text or ""
  return { distribution = text:match("DISTRIB_ID='([^']*)'"), version = text:match("DISTRIB_RELEASE='([^']*)'") }
end
local function rate_scale(cl, ref, rel)
  local k = by_ratio(cl, ref)
  if k then return k, "ref" end
  k = M.fw_scale(rel)
  if k then return k, "fw" end
  local function big(r) r = type(r) == "table" and r or {}; return (tonumber(r.rx) or 0) > RATE_10BPS or (tonumber(r.tx) or 0) > RATE_10BPS end
  for _, c in pairs(cl) do
    if type(c) == "table" then
      if big(c.rate) then return 10, "size" end
      if type(c.links) == "table" then for _, l in pairs(c.links) do if type(l) == "table" and big(l.rate) then return 10, "size" end end end
    end
  end
  return 1000, "size"
end
M.rate_scale = rate_scale

local function dbm(v)
  local n = tonumber(v)
  if not n then return nil end
  -- defensive guard: sign-extend unsigned 32-bit dBm if a binding ever returns one, and drop out-of-range values
  if n >= 2147483648 and n < 4294967296 then n = n - 4294967296 end
  if n >= 0 or n < -128 then return nil end
  return n
end

-- `ubus call hostapd.<if> get_clients` -> { [mac] = {...} }, the factor its rates were read with
-- ref: iw's or iwinfo's stations on the same interface ({ [mac] = { rx_rate, tx_rate } } in bit/s);
-- rel: the firmware's { distribution, version } (rate_scale above)
function M.parse_clients(j, ref, rel)
  local out = {}
  local cl = type(j) == "table" and type(j.clients) == "table" and j.clients or {}
  local k = rate_scale(cl, ref, rel)
  for mac, c in pairs(cl) do
    local m = U.mac(mac)
    if m and type(c) == "table" then
      local b = type(c.bytes) == "table" and c.bytes or {}
      local p = type(c.packets) == "table" and c.packets or {}
      local r = type(c.rate) == "table" and c.rate or {}
      local a = type(c.airtime) == "table" and c.airtime or {}
      local e = {
        rx_bytes = tonumber(b.rx), tx_bytes = tonumber(b.tx), rx_packets = tonumber(p.rx), tx_packets = tonumber(p.tx),
        rx_rate = tonumber(r.rx) and tonumber(r.rx) * k or nil, tx_rate = tonumber(r.tx) and tonumber(r.tx) * k or nil,
        signal = dbm(c.signal), airtime_rx_us = tonumber(a.rx), airtime_tx_us = tonumber(a.tx),
        standard = c.eht and "be" or c.he and "ax" or c.vht and "ac" or c.ht and "n" or nil,
        authorized = c.authorized, wds = c.wds == true or nil,
      }
      -- multi-link (OpenWrt main with 802.11be; 24.10 and 25.12 send none of this): a non-AP MLD
      -- is listed once, under its MLD address, with the counters of its association link and
      -- ap_mld_address, assoc_link_id, links = [ { link_id, address, bssid } ] (address: the
      -- station's on that link, bssid: ours). hostapd's ubus.c, hostapd_ubus_sta_mld_add.
      if type(c.links) == "table" then
        -- link ids are 0..14, each once: at most 15 links, a repeated id keeps its first entry
        local links, ids = {}, {}
        for _, l in ipairs(c.links) do
          local id = type(l) == "table" and tonumber(l.link_id)
          if id and id >= 0 and id <= 14 and id == math.floor(id) and not ids[id] then
            ids[id] = true
            links[#links + 1] = { id = id, address = U.mac(l.address), bssid = U.mac(l.bssid) }
            if #links >= 15 then break end
          end
        end
        if #links > 0 then
          e.links, e.mld = links, U.mac(c.ap_mld_address)
          local a = tonumber(c.assoc_link_id)
          e.assoc_link = a and a >= 0 and a <= 14 and a == math.floor(a) and a or nil
        end
      end
      out[m] = e
    end
  end
  return out, k
end

-- `ubus list` -> sorted BSS interface names that have a hostapd.<ifname> object
function M.bss_objects(text)
  local l = {}
  if type(text) == "table" then
    for i = 1, #text do
      local n = type(text[i]) == "string" and text[i]:match("^hostapd%.(%S+)$")
      if n then l[#l + 1] = n end
    end
  else
    for line in (text or ""):gmatch("[^\n]+") do
      local n = line:match("^hostapd%.(%S+)$")
      if n then l[#l + 1] = n end
    end
  end
  table.sort(l)
  return l
end

local function truthy(v) return v == true or v == "1" or v == 1 end

-- wireless: `network.wireless status`; statuses: ifname -> get_status; iwinfo: ifname -> parse_iw_info;
-- surveys: ifname -> noise; objs: list of hostapd ifnames (used when there is no wireless status)
function M.build_radios(wireless, statuses, iwinfo, surveys, objs)
  statuses, iwinfo, surveys = statuses or {}, iwinfo or {}, surveys or {}
  local radios, byid = {}, {}
  local function radio(id)
    if not byid[id] then byid[id] = { id = id, bss = {} }; radios[#radios + 1] = byid[id] end
    return byid[id]
  end
  local seen = {}
  if type(wireless) == "table" then
    for _, rid in ipairs(U.sorted_keys(wireless)) do
      local r = wireless[rid]
      if type(r) == "table" then
        local c = type(r.config) == "table" and r.config or {}
        local rec = radio(rid)
        rec.band = U.band(c.band) or (c.hwmode == "11g" and "2.4") or nil
        rec.channel = tonumber(c.channel)
        rec.width_mhz = U.htwidth(c.htmode)
        rec.standard = U.htstandard(c.htmode)
        rec.up = r.up
        for _, i in ipairs(type(r.interfaces) == "table" and r.interfaces or {}) do
          local ic = type(i.config) == "table" and i.config or {}
          local mode = ic.mode or "ap"
          if mode == "mesh" and i.ifname and i.ifname ~= "" and r.up ~= false and not truthy(r.disabled)
            and not truthy(c.disabled) and not truthy(i.disabled) and not truthy(ic.disabled) then
            rec.mesh = true
          elseif i.ifname and mode == "ap" then
            local st = statuses[i.ifname] or {}
            local net = U.list(ic.network)
            rec.bss[#rec.bss + 1] = { ifname = i.ifname, ssid = st.ssid or ic.ssid, bssid = st.bssid and st.bssid:lower() or nil,
                                      segment = net[1], hidden = truthy(ic.hidden) or nil, mld = truthy(ic.mlo) or nil }
            seen[i.ifname] = true
          end
        end
      end
    end
  end
  -- hostapd objects not listed by the wireless status (no netifd Wi-Fi, or older firmware): group by phy
  for _, ifn in ipairs(objs or {}) do
    if not seen[ifn] then
      local st = statuses[ifn] or {}
      local phy = st.phy or (iwinfo[ifn] or {}).phy or ifn:match("^(phy%d+)%-")
      local rec = radio(phy or ifn)
      rec.bss[#rec.bss + 1] = { ifname = ifn, ssid = st.ssid or (iwinfo[ifn] or {}).ssid, bssid = st.bssid and st.bssid:lower() or nil }
    end
  end
  -- fill each radio from its first BSS that answers: hostapd status, then iw (live values win over UCI)
  for _, rec in ipairs(radios) do
    for _, b in ipairs(rec.bss) do
      local st, iw = statuses[b.ifname], iwinfo[b.ifname]
      if st then
        rec.phy = rec.phy or st.phy
        rec.freq_mhz = rec.freq_mhz or tonumber(st.freq)
        rec.channel = tonumber(st.channel) or rec.channel
      end
      if iw then
        rec.phy = rec.phy or iw.phy
        rec.channel = iw.channel or rec.channel
        rec.freq_mhz = iw.freq_mhz or rec.freq_mhz
        rec.width_mhz = iw.width_mhz or rec.width_mhz
        rec.txpower_dbm = rec.txpower_dbm or iw.txpower_dbm
      end
      rec.noise_dbm = rec.noise_dbm or surveys[b.ifname]
      rec.phy = rec.phy or b.ifname:match("^(phy%d+)%-")
    end
    rec.band = U.band(rec.freq_mhz) or rec.band
  end
  return radios
end

------------------------------------------------------------------ probe
local function list_bss()
  if not sys.replay and sys.ubus_objects then return M.bss_objects(sys.ubus_objects()) end
  return M.bss_objects(sys.sh("ubus list"))
end

function M.detect()
  local objs = list_bss()
  if #objs > 0 then return 85, #objs .. " hostapd BSS on ubus" end
  return 0, "no hostapd objects on ubus"
end

function M.new(ctx)
  local o = { map = nil, objs = nil, at = nil, last = {}, iw_cache = {}, iw_at = {} }
  -- quirks.wifi_survey = false: never run `iw ... survey dump` (a driver that crashes on it,
  -- like some vendor Wi-Fi 6 drivers); radios then have no noise figure
  local q = ctx and ctx.cfg and ctx.cfg.quirks or {}
  local survey = q.wifi_survey ~= false

  local function refresh(force)
    local now = sys.time()
    if not force and o.map and o.at and now - o.at < M.TTL then return end
    local objs = list_bss()
    local statuses, iwinfo, surveys = {}, {}, {}
    for _, ifn in ipairs(objs) do
      statuses[ifn] = sys.ubus("hostapd." .. ifn, "get_status")
      iwinfo[ifn] = M.parse_iw_info(sys.sh("iw dev " .. ifn .. " info"))
      if survey then surveys[ifn] = M.parse_survey(sys.sh("iw dev " .. ifn .. " survey dump")) end
    end
    local radios = M.build_radios(sys.ubus("network.wireless", "status"), statuses, iwinfo, surveys, objs)
    if not sys.replay then
      local W = require("lookout.probes.wifienv_iw")
      o.phy_widths = o.phy_widths or {}
      local phy_txt = {}
      for _, r in ipairs(radios) do
        if type(r.phy) == "string" and r.phy:match("^phy%d+$") and r.band then
          local k = r.phy .. ":" .. r.band
          if o.phy_widths[k] == nil then
            if phy_txt[r.phy] == nil then phy_txt[r.phy] = sys.sh("iw phy " .. r.phy .. " info") or "" end
            o.phy_widths[k] = W.parse_phy_widths(phy_txt[r.phy], r.band) or false
          end
          if o.phy_widths[k] then r.widths_mhz = o.phy_widths[k] end
        end
      end
    end
    local map = {}
    for _, r in ipairs(radios) do
      for _, b in ipairs(r.bss) do map[b.ifname] = { radio = r.id, ssid = b.ssid, band = r.band, channel = r.channel, noise = r.noise_dbm } end
    end
    -- not o.radios: that is the method below
    o.objs, o.map, o.rlist, o.at = objs, map, radios, now
  end

  function o:radios()
    refresh(true)
    if #self.rlist == 0 then return nil, "no access point interfaces" end
    return self.rlist
  end

  function o:stations()
    refresh(false)
    local out, bands = {}, {}
    for _, r in ipairs(self.rlist or {}) do for _, b in ipairs(r.bss) do if b.bssid then bands[b.bssid] = r.band end end end
    -- the firmware's word on hostapd's rate unit (read once; it does not change while running)
    self.rel = self.rel or M.release_of(sys.readf("/etc/openwrt_release"))
    local mono = not sys.replay and sys.mono() or nil
    local assoc_parse
    for _, ifn in ipairs(self.objs) do
      local m = self.map[ifn] or {}
      local iw, iw_src
      local raw_hc = sys.ubus("hostapd." .. ifn, "get_clients")
      if sys.replay then
        iw = M.parse_iw_stations(sys.sh("iw dev " .. ifn .. " station dump"))
        iw_src = "iw"
      else
        -- Prefer zero-fork ubus iwinfo assoclist over spawning `sh -c iw ...` every tick.
        if self.iwinfo_ok ~= false then
          local al = sys.ubus("iwinfo", "assoclist", { device = ifn })
          if type(al) == "table" and type(al.results) == "table" then
            self.iwinfo_ok = true
            assoc_parse = assoc_parse or require("lookout.aps").parse_assoclist
            iw, iw_src = assoc_parse(al), "iw"
          elseif self.iwinfo_ok == nil then
            self.iwinfo_ok = false
          end
        end
        if not iw then
          -- Minimal image without rpcd-mod-iwinfo: throttle `iw station dump` to every 10 s
          -- unless a new station appeared in hostapd's client list.
          local cached = self.iw_cache[ifn]
          local age = self.iw_at[ifn] and (mono - self.iw_at[ifn]) or 999
          local need_iw = (not cached) or age >= 10
          if not need_iw and type(raw_hc) == "table" and type(raw_hc.clients) == "table" then
            for mac in pairs(raw_hc.clients) do
              local lm = U.mac(mac)
              if lm and not cached[lm] then need_iw = true; break end
            end
          end
          if need_iw then
            cached = M.parse_iw_stations(sys.sh("iw dev " .. ifn .. " station dump"))
            self.iw_cache[ifn], self.iw_at[ifn] = cached, mono
          end
          iw, iw_src = cached, "iw"
        end
      end
      local hc = M.parse_clients(raw_hc, iw, self.rel)
      for mac, h in pairs(hc) do
        local e = U.copy(h)
        local w = iw[mac]
        if w then
          for k, v in pairs(w) do if e[k] == nil then e[k] = v end end
          -- iw prints the link rate with its unit; it wins over hostapd's number
          e.rx_rate, e.tx_rate = w.rx_rate or e.rx_rate, w.tx_rate or e.tx_rate
          e.src = "hostapd+" .. (iw_src or "iw")
        else e.src = "hostapd" end
        e.ifname, e.radio, e.ssid, e.band, e.channel, e.noise = ifn, m.radio, m.ssid, m.band, m.channel, m.noise
        -- (wds: a repeater's link to this box, its uplink; the feeder marks it)
        e.authorized = nil
        for _, l in ipairs(e.links or {}) do l.band = l.bssid and bands[l.bssid] or nil end
        out[mac] = e
      end
      for mac, w in pairs(iw) do
        if not out[mac] then
          local e = U.copy(w)
          e.ifname, e.radio, e.ssid, e.band, e.channel, e.noise, e.src = ifn, m.radio, m.ssid, m.band, m.channel, m.noise, "iw"
          out[mac] = e
        end
      end
    end
    self.last = out
    return out
  end

  function o:station(mac)
    mac = U.mac(mac); if not mac then return nil, "bad mac" end
    local st = self:stations()
    return st[mac] or nil, st[mac] and nil or "not associated"
  end

  function o:kick(mac)
    mac = U.mac(mac); if not mac then return nil, "bad mac" end
    local e = self.last[mac] or self:stations()[mac]
    if not e then return nil, "not associated" end
    local args = sys.json.stringify({ addr = mac, reason = 5, deauth = true, ban_time = 0 })
    local out = sys.run("ubus call hostapd." .. e.ifname .. " del_client '" .. args .. "' 2>&1")
    if out ~= "" then return nil, (out:gsub("%s+$", "")) end
    return true
  end
  return o
end

return M
