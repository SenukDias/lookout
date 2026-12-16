local T = ...
local sys = require "lookout.sys"
local http = require "lookout.adguard_http"
local ctx, status = {run="/tmp/test"}, "/control/status"

T.test("adguard_http: the same address cases as the connection form", function()
  local cases = sys.json.parse(T.readf(T.ROOT .. "/tests/fixtures/adguard-origins.json"))
  for _, url in ipairs(cases.valid) do T.ok(http.normalize(url), url) end
  for _, url in ipairs(cases.invalid) do T.eq(http.normalize(url), nil, url) end
end)

T.test("adguard_http: strict origins and private IPv4 only", function()
  assert(http.normalize("HTTP://localhost:03000/") == "http://127.0.0.1:3000")
  assert(http.normalize("https://My-DNS.home:443/") == "https://my-dns.home")
  for _, host in ipairs({"127.1.1.1", "10.0.1.2", "172.16.0.1", "172.31.255.255", "192.168.0.1"}) do
    assert(http.normalize("https://" .. host))
  end
  for _, url in ipairs({"http://localhost", "http://10.1.2.3:80", "http://127.0.0.2:3000", "https://a:",
      "https://a:0", "https://a:65536", "https://a//", "https://a/b", "https://u:p@a", "https://a?", "https://a#",
      "https://a\n", "https://-a", "https://a..b", "https://a-", "https://a;id", "https://[::1]", "https://8.8.8.8",
      "https://172.15.0.1", "https://172.32.0.1", "https://169.254.1.1", "https://127.1", "https://0x08080808",
      "https://010.1.2.3", "https://10.1.2.256", "https://" .. string.rep("a",64)}) do
    local value, err = http.normalize(url)
    assert(not value and err == "adguard_invalid", url)
  end
end)

local function stub(fields, test)
  local old = {}
  for k,v in pairs(fields) do old[k] = sys[k]; sys[k] = v end
  local ok, err = pcall(test)
  for k in pairs(fields) do sys[k] = old[k] end
  assert(ok, err)
end

T.test("adguard_http: bounded loopback GET, paths, credentials and framing", function()
  local link = {url="http://localhost:3000", user="", password=""}
  local reply, sent, cap = 'HTTP/1.0 200 OK\r\n\r\n{"running":true}'
  stub({ask=function(host, port, req, opts)
    assert(host == "127.0.0.1" and port == 3000 and opts.wait <= 3)
    sent, cap = req, opts.max
    return reply
  end}, function()
    assert(http.get(ctx, link, status).running and not sent:find("Authorization"))
    assert(cap <= 300000)
    link.user, link.password = "u", "p"
    reply = 'HTTP/1.0 200 OK\r\n\r\n{"enabled":true,"filters":[]}'
    T.same(http.get(ctx, link, "/control/filtering/status").filters, {})
    assert(sent:find("GET /control/filtering/status HTTP/1.0",1,true) and sent:find("Authorization: Basic dTpw"))
    reply = 'HTTP/1.0 200 OK\r\n\r\n{"enabled":true,"interval":24,"filters":null,"whitelist_filters":null}'
    T.same(http.get(ctx,link,"/control/filtering/status").filters, {})
    for _,body in ipairs({'{"enabled":true,"interval":24}', '{"enabled":true,"filters":{}}',
        '{"enabled":true,"interval":24,"other":{"filters":null}}', '{"enabled":true,"filters":[null]}'}) do
      reply = "HTTP/1.0 200 OK\r\n\r\n" .. body
      T.eq(select(2,http.get(ctx,link,"/control/filtering/status")), "adguard_invalid")
    end
    reply = "HTTP/1.1 403 Forbidden\r\n\r\n"
    assert(select(2,http.get(ctx,link,status)) == "adguard_auth")
    reply = 'HTTP/1.1 302 Found\r\n\r\n{}'
    T.eq(select(2,http.get(ctx,link,status)), "adguard_redirect")
    reply = 'HTTP/1.0 200 OK\r\n\r\n{}' .. string.rep(' ',cap)
    T.eq(select(2,http.get(ctx,link,status)), "adguard_large")
    for _, raw in ipairs({'HTTP/1.0 200 OK\r\nContent-Length: 9\r\n\r\n{}',
        'BAD\r\n\r\nsecret'}) do
      reply = raw
      assert(select(2,http.get(ctx,link,status)) == "adguard_unreachable")
    end
    sent = nil
    assert(not http.get(ctx,link,"/control/querylog"))
    for _, pair in ipairs({{"","p"},{"u",""},{"u:","p"},{"u","p\r"},{string.rep("u",129),"p"},{"u",string.rep("p",513)}}) do
      link.user, link.password = unpack(pair)
      assert(select(2,http.get(ctx,link,status)) == "adguard_invalid")
    end
    assert(not sent)
  end)
end)

T.test("adguard_http: HTTPS pins every request and passes auth only through stdin", function()
  local link = {url="https://dns.lan:444", user="u", password="p"}
  local addr, reply, curl = "192.168.1.2", '{}\n200:0\n', '/bin/curl'
  local command, config
  stub({sh=function() return curl end,
    writef_private=function() error("must not write credentials") end,
    run_for=function(cmd, seconds, input)
      assert(seconds <= 5)
      if cmd:find("getaddrinfo") then return addr .. "\n" end
      command, config = cmd, input
      if not reply then error("transport failure") end
      return reply
    end}, function()
    assert(http.get(ctx,link,status))
    assert(config:find("Basic dTpw") and command:find(" -K - ", 1, true) and not command:find("dTpw"))
    for _, s in ipairs({"curl -q", "--proxy ''", "--max-redirs 0", "--resolve 'dns.lan:444:192.168.1.2'", "head -c"}) do
      assert(command:find(s,1,true),s)
    end
    command, addr = nil, "8.8.8.8"
    assert(select(2,http.get(ctx,link,status)) == "adguard_invalid" and not command)
    addr, reply = "10.1.2.3", "\n000:60\n"
    assert(select(2,http.get(ctx,link,status)) == "adguard_tls")
    reply = "{}\n401:0\n"
    assert(select(2,http.get(ctx,link,status)) == "adguard_auth")
    reply = nil
    assert(select(2,http.get(ctx,link,status)) == "adguard_unreachable")
    curl = ""
    assert(select(2,http.get(ctx,link,status)) == "adguard_no_curl")
  end)
end)
