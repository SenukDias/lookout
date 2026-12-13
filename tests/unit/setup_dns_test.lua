local T = ...
local sys = require "lookout.sys"
local setup = require "lookout.setup"

-- Simulate the service separately from UCI: a successful commit is not a
-- successful restart, and the next plan can already be empty.
local function run(opts)
  local calls, live = {}, opts.live ~= false
  local probe = {}
  function probe:setup()
    if opts.retry then return nil, "nothing to change" end
    return { changes = { "uci commit dhcp" }, restart = "/etc/init.d/dnsmasq restart" }
  end
  function probe:status() return { running = live } end
  local exec, sleep = sys.exec, sys.sleep
  sys.sleep = function() if opts.delayed then live = true end end
  sys.exec = function(cmd)
    calls[#calls + 1] = cmd:match("^([^>]+) >") or cmd
    if cmd == "uci commit dhcp" then return opts.commit or 0 end
    if cmd:find(" restart", 1, true) then
      live = opts.stayed or false
      return opts.restart or 1
    end
    live = not opts.broken
    return live and 0 or 1
  end
  local ok, result = pcall(setup.dns_logging_on, { dns_setup = probe })
  sys.exec, sys.sleep = exec, sleep
  assert(ok, result)
  return result, calls
end

T.test("setup: a stopped dnsmasq gets one start after a failed or misleading restart", function()
  for _, code in ipairs({ 1, 0 }) do
    local result, calls = run({ restart = code })
    T.eq(result, "ok")
    T.same(calls, { "uci commit dhcp", "/etc/init.d/dnsmasq restart", "/etc/init.d/dnsmasq start" })
  end
  local result, calls = run({ broken = true })
  T.eq(result, "failed"); T.eq(#calls, 3)
end)

T.test("setup: no recovery start on commit failure, late startup, live daemon or offline retry", function()
  local result, calls = run({ commit = 1 })
  T.eq(result, "failed"); T.eq(#calls, 1)
  result, calls = run({ delayed = true, restart = 0 })
  T.eq(result, "ok"); T.eq(#calls, 2)
  result, calls = run({ stayed = true })
  T.eq(result, "failed"); T.eq(#calls, 2)
  result, calls = run({ live = false, retry = true })
  T.eq(result, "failed"); T.eq(#calls, 0)
  result, calls = run({ retry = true })
  T.eq(result, "ok"); T.eq(#calls, 0)
end)
