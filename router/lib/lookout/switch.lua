-- switch: per-port MAC attribution and byte counters for swconfig switches (e.g. QCA8337/ar8xxx
-- on OpenWrt ath79 targets where all LAN ports share one CPU interface like eth0.1 and Software
-- Flow Offloading bypasses conntrack byte accounting).
--
-- Also supports optional manual WAN switch port accounting (`wan_port` in UCI/config) for routers
-- where WAN shares the CPU interface and accurate WAN RX/TX counters live on a switch port, and
-- optional manual `device_ports` bindings when a switch driver has no `arl_table`.
local sys = require "lookout.sys"
local json = sys.json

local M = {}

local WRAP32 = 4294967296   -- 2^32 (32-bit MIB counters on legacy drivers; ar8xxx accumulates u64)
local HALF32 = 2147483648   -- 2^31 (only wrap when prev is in top half and cur is in bottom half)
local MAX_BPS = 10e9        -- 10 Gbps plausibility cap to filter counter resets
local MAX_WRAP_BPS = 1.25e9 -- 1.25 Gbps cap for 32-bit wrap so counter resets never inject ~4 GB

-- Parse `swconfig dev <sw> get arl_table`:
--   "Port 2: MAC 00:11:22:33:44:55" (ar8xxx) or "MAC ... port N"
-- Multicast and all-zero MACs are ignored.
function M.parse_arl(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local l = line:lower()
    local mac = l:match("(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)")
    local port = tonumber(l:match("port%s*:?%s*(%d+)") or "")
    if mac and port and mac ~= "00:00:00:00:00:00" and tonumber(mac:sub(1, 2), 16) % 2 == 0 then
      out[mac] = port
    end
  end
  return out
end

-- Parse `swconfig dev <sw> port <n> get mib` output into { rx = <bytes>, tx = <bytes> }.
-- Switch port direction:
--   rx (RxGoodByte / RxByte / RxOctets): bytes received into the switch port from the attached peer
--   tx (TxByte / TxGoodByte / TxOctets): bytes transmitted out of the switch port toward the peer
-- For a LAN client: tx = download to client, rx = upload from client.
-- For a WAN uplink: rx = download from ISP, tx = upload to ISP.
function M.parse_mib(text)
  if type(text) ~= "string" or text == "" then return nil end
  local rxg, rxb, txb, txg
  for line in text:gmatch("[^\n]+") do
    local l = line:lower()
    local v = tonumber(l:match("^%s*rxgoodbyte%s*[:=]%s*(%d+)") or "")
    if v then rxg = v end
    v = tonumber(l:match("^%s*rxbyte%s*[:=]%s*(%d+)") or l:match("^%s*rxoctets%s*[:=]%s*(%d+)") or l:match("^%s*rx_bytes%s*[:=]%s*(%d+)") or "")
    if v then rxb = v end
    v = tonumber(l:match("^%s*txbyte%s*[:=]%s*(%d+)") or l:match("^%s*txoctets%s*[:=]%s*(%d+)") or l:match("^%s*tx_bytes%s*[:=]%s*(%d+)") or "")
    if v then txb = v end
    v = tonumber(l:match("^%s*txgoodbyte%s*[:=]%s*(%d+)") or "")
    if v then txg = v end
  end
  local rx, tx = rxg or rxb, txb or txg
  if not (rx and tx) then return nil end
  return { rx = rx, tx = tx }
end

-- Counter delta with safe 32-bit unsigned MIB wrap handling and reset guard.
-- Note: ar8xxx accumulates u64 in kernel; once any value >= 2^32 is observed (`is64`),
-- a drop `cur < prev` is always a counter reset (0) rather than a 32-bit wrap.
function M.delta(cur, prev, dt, is64)
  if type(cur) ~= "number" or type(prev) ~= "number" then return 0 end
  local d, wrapped = 0, false
  if cur >= prev then
    d = cur - prev
  elseif not is64 and prev >= HALF32 and prev < WRAP32 and cur >= 0 and cur < HALF32 then
    d = (WRAP32 - prev) + cur
    wrapped = true
  else
    return 0
  end
  local cap = wrapped and MAX_WRAP_BPS or MAX_BPS
  if dt and dt > 0 and d * 8 / dt > cap then return 0 end
  return d
end

-- Parse /etc/board.json switch port metadata.
function M.parse_board_ports(board_text, swname, cpu_fallback)
  local names, roles = {}, {}
  local cpu, wan = tonumber(cpu_fallback), nil
  local ok, b = pcall(json.parse, board_text or "")
  local sw
  if ok and type(b) == "table" and type(b.switch) == "table" then
    sw = (swname and b.switch[swname]) or select(2, next(b.switch))
  end
  for _, p in ipairs(type(sw) == "table" and type(sw.ports) == "table" and sw.ports or {}) do
    local n = type(p) == "table" and tonumber(p.num)
    if n then
      if p.device then
        cpu = cpu or n
        roles[n] = "cpu"
      elseif p.role == "wan" then
        wan = wan or n
        roles[n] = "wan"
        names[n] = "wan"
      elseif p.role == "lan" then
        roles[n] = "lan"
        names[n] = "lan" .. (tonumber(p.index) or n)
      end
    end
  end
  return { names = names, roles = roles, cpu = cpu, wan = wan }
end

-- Parse manual `wan_port` setting: "1", "port1", "switch0:1" -> swname (or nil), port_num
function M.parse_port_spec(spec)
  if type(spec) ~= "string" then return nil, nil end
  spec = spec:match("^%s*(.-)%s*$")
  local sw, p = spec:match("^([%w_%-]+):port(%d+)$")
  if not sw then sw, p = spec:match("^([%w_%-]+):(%d+)$") end
  if sw and p then return sw, tonumber(p) end
  p = spec:match("^port(%d+)$") or spec:match("^(%d+)$")
  if p then return nil, tonumber(p) end
  return nil, nil
end

-- Parse manual `device_ports` setting: "aa:bb:cc:dd:ee:ff=2, 11:22:33:44:55:66=lan3"
-- Returns { [mac] = port_token } where port_token is a port number or name ("lan3").
function M.parse_device_ports(spec)
  local out = {}
  if type(spec) == "table" then
    for _, entry in ipairs(spec) do
      for k, v in pairs(M.parse_device_ports(entry)) do out[k] = v end
    end
    return out
  end
  if type(spec) ~= "string" or spec == "" then return out end
  for item in spec:gmatch("[^,%s]+") do
    local mac, val = item:match("^(%x%x:%x%x:%x%x:%x%x:%x%x:%x%x)=([%w_%-:]+)$")
    if mac and val then out[mac:lower()] = val:lower() end
  end
  return out
end

-- Resolve a port token ("2", "port2", "lan3") to (port_num, port_name) using board port metadata.
function M.resolve_port(tok, meta)
  if type(tok) ~= "string" then return nil, nil end
  local n = tonumber(tok:match("^port(%d+)$") or tok:match("^(%d+)$") or "")
  if n then return n, (meta and meta.names[n]) or ("port" .. n) end
  if meta and meta.names then
    for pn, nm in pairs(meta.names) do if nm == tok then return pn, nm end end
  end
  return nil, nil
end

-- The switch stats service returns all ports in one reply. Keep only valid
-- byte pairs so a missing or malformed port can still use its own MIB.
local function switch_stats()
  local stats = sys.ubus("switch", "stats")
  if type(stats) ~= "table" then return nil end
  local out = {}
  for key, p in pairs(stats) do
    local n = type(key) == "string" and tonumber(key:match("^port(%d+)$") or "")
    if n and type(p) == "table" then
      local rx, tx = tonumber(p.rx_bytes), tonumber(p.tx_bytes)
      if rx and tx and rx >= 0 and tx >= 0 then out[n] = { rx = rx, tx = tx, src = "ubus" } end
    end
  end
  -- Even an empty table means the service answered. Fall back for this
  -- sample and ask again on the next tick.
  return out
end

function M.new(cfg)
  local o = { cfg = cfg or {}, probed = false, sw = nil, meta = nil, arl = {}, arl_empty = 0, arl_skip = 0,
              mib_poll_off = false, is64 = false, lan_dt = 0, last_rates = {}, prev = {} }

  function o:init()
    if self.probed or sys.replay then return self.sw ~= nil end
    self.probed = true
    local list = sys.sh("swconfig list 2>/dev/null") or ""
    local sw = list:match("Found:%s*([%w_%-]+)")
    if sw then
      self.sw = sw
      -- The flat ubus portN keys cannot distinguish two physical switches.
      self.multiple = list:find("Found:.-Found:") ~= nil
      local help = sys.sh("swconfig dev " .. sw .. " help 2>/dev/null") or ""
      local cpu = tonumber(help:match("cpu @ (%d+)") or "")
      self.meta = M.parse_board_ports(sys.readf("/etc/board.json"), sw, cpu)
      local pi = (sys.sh("swconfig dev " .. sw .. " get ar8xxx_mib_poll_interval 2>/dev/null") or ""):match("^%s*(%d+)%s*$")
      if pi == "0" then
        self.mib_poll_off = true
        io.stderr:write("lookout: switch: " .. sw .. " has ar8xxx_mib_poll_interval=0; per-port MIB counters are off (enable with: uci set network.@switch[0].ar8xxx_mib_poll_interval='500' && uci commit network && /etc/init.d/network reload)\n")
      end
    else
      self.meta = M.parse_board_ports(sys.readf("/etc/board.json"), nil, nil)
    end
    self.manual = M.parse_device_ports(self.cfg.device_ports)
    return self.sw ~= nil
  end

  -- The caller owns this cycle's snapshot. Keep only service availability
  -- and rate baselines on the long-lived switch object.
  local function read_port(self, tick, sw, n)
    if not self.multiple and (not self.sw or self.sw == sw) then
      if tick.stats == nil then
        tick.stats = false
        if not self.retry_at or tick.t >= self.retry_at then
          tick.stats = switch_stats() or false
          -- Most swconfig routers have no switch.stats service. Avoid a failed
          -- RPC (or ubus subprocess) on every tick. Retry after a service restart.
          if tick.stats then
            self.ubus_ok, self.retry_at = true, nil
          elseif not self.ubus_ok and self.sw and not self.mib_poll_off then
            self.retry_at = tick.t + 300
          end
        end
      end
      if tick.stats and tick.stats[n] then return tick.stats[n] end
    end
    if not sw or not sw:match("^[%w_%-]+$") or (sw == self.sw and self.mib_poll_off) then return nil end
    local key = sw .. ":" .. n
    if tick[key] == nil then
      local m = M.parse_mib(sys.sh("swconfig dev " .. sw .. " port " .. n .. " get mib 2>/dev/null"))
      if m then
        m.src = "mib"
      elseif sw == self.sw then
        -- No working fallback for this port. A temporary ubus outage must
        -- not leave it on the shared CPU counters for five minutes.
        self.retry_at = nil
      end
      tick[key] = m or false
    end
    return tick[key] or nil
  end

  function o:active()
    if sys.replay then return false end
    if not self.probed then self:init() end
    return self.sw ~= nil or (self.cfg.wan_port ~= nil and self.cfg.wan_port ~= "")
  end

  function o:scan_arl()
    if sys.replay then return end
    if not self.probed then self:init() end
    if not self.sw then return end
    if self.arl_skip > 0 then self.arl_skip = self.arl_skip - 1; return end
    local text = sys.sh("swconfig dev " .. self.sw .. " get arl_table 2>/dev/null") or ""
    local arl = M.parse_arl(text)
    if next(arl) then
      self.arl, self.arl_empty, self.arl_skip = arl, 0, 0
    else
      self.arl_empty = self.arl_empty + 1
      if self.arl_empty >= 3 then self.arl_skip = 15 end
    end
  end

  -- Merge dedicated switch ports into the bridge port map and compute per-port rates for
  -- single-MAC LAN switch ports (plus any manually bound `device_ports`).
  -- `skip_macs` excludes known paired AP MACs so an AP's port traffic isn't attributed to the AP box itself.
  function o:step_lan(dt, base_ports, stations, prates, skip_macs, tick)
    if sys.replay then return base_ports end
    if not self.probed then self:init() end
    if not self.sw and not next(self.manual or {}) then return base_ports end
    local meta = self.meta or { names = {}, roles = {} }
    local cpu, wan = meta.cpu, meta.wan
    local _, cfg_wan_p = M.parse_port_spec(self.cfg.wan_port)
    if cfg_wan_p then wan = cfg_wan_p end

    -- Count ALL ARL MACs per physical switch port (so a port feeding an AP or downstream switch
    -- with Wi-Fi clients behind it never collapses to count == 1).
    local by_port, mac_port = {}, {}
    for mac, pnum in pairs(self.arl or {}) do
      if pnum ~= cpu and pnum ~= wan then
        by_port[pnum] = (by_port[pnum] or 0) + 1
        if not (stations and stations[mac]) then mac_port[mac] = pnum end
      end
    end
    -- Apply explicit manual device_ports overrides
    local manual_ports = {}
    for mac, tok in pairs(self.manual or {}) do
      local pnum, pname = M.resolve_port(tok, meta)
      if pnum and not (stations and stations[mac]) then
        mac_port[mac] = pnum
        manual_ports[pnum] = pname
      end
    end
    if not next(mac_port) then return base_ports end

    local ports = {}
    for mac, p in pairs(base_ports or {}) do ports[mac] = p end
    local sample_ports = {}
    for mac, pnum in pairs(mac_port) do
      local pname = manual_ports[pnum] or meta.names[pnum] or ("port" .. pnum)
      ports[mac] = pname
      if manual_ports[pnum] or (by_port[pnum] == 1 and not (skip_macs and skip_macs[mac])) then
        sample_ports[pnum] = pname
      end
    end

    if dt and dt > 0 and next(sample_ports) then
      -- Throttle LAN MIB forks to at most once every ~3.5 s on active 2 s ticks (saves CPU on MIPS);
      -- always run the very first sample immediately to seed baselines, and reuse cached rates between samples.
      local need_seed = false
      for pnum in pairs(sample_ports) do if not self.prev[pnum] then need_seed = true; break end end
      self.lan_dt = (self.lan_dt or 0) + dt
      if need_seed or self.lan_dt >= 3.5 or dt >= 3.5 then
        local span = self.lan_dt
        self.lan_dt = 0
        tick = tick or { t = sys.now() }
        local next_prev, next_rates = {}, {}
        for pnum, pname in pairs(sample_ports) do
          local m = read_port(self, tick, self.sw, pnum)
          if m then
            if m.rx >= WRAP32 or m.tx >= WRAP32 then self.is64 = true end
            next_prev[pnum] = m
            local p = self.prev[pnum]
            if p and p.src == m.src and span > 0 then
              local dtx = M.delta(m.tx, p.tx, span, self.is64)
              local drx = M.delta(m.rx, p.rx, span, self.is64)
              local r = { down = dtx * 8 / span, up = drx * 8 / span }
              prates[pname] = r
              next_rates[pname] = r
            end
          end
        end
        self.prev, self.last_rates = next_prev, next_rates
      else
        for _, pname in pairs(sample_ports) do
          if self.last_rates[pname] then prates[pname] = self.last_rates[pname] end
        end
      end
    end
    return ports
  end

  -- Sample configured `wan_port` counters (rx = download from ISP, tx = upload to ISP).
  function o:sample_wan(tick)
    if sys.replay or not self.cfg.wan_port or self.cfg.wan_port == "" then return nil end
    if not self.probed then self:init() end
    local sw, pnum = M.parse_port_spec(self.cfg.wan_port)
    sw = sw or self.sw
    if not pnum then return nil end
    local m = read_port(self, tick or { t = sys.now() }, sw, pnum)
    if not m then
      if not self.warned_wan then
        io.stderr:write("lookout: switch: no counters for WAN port " .. self.cfg.wan_port .. ", using interface counters\n")
        self.warned_wan = true
      end
      return nil
    end
    if m.rx >= WRAP32 or m.tx >= WRAP32 then self.is64 = true end
    return { rx = m.rx, tx = m.tx, src = "switch:" .. m.src .. ":" .. tostring(sw or "default") .. ":" .. pnum, wrap32 = true }
  end

  return o
end

return M
