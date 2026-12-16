-- HTTPS for cloud sync. Choose before posting: trying a second client after a lost
-- reply could insert the same rows twice. Keep turso-send.sh's probes in sync.
local sys = require "lookout.sys"
local M = {}
local function q(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

function M.valid(mode) return mode == "auto" or mode == "curl" or mode == "openssl" end

local function probe(cmd)
  local out, why = sys.run_for(cmd .. " </dev/null 2>/dev/null && echo probe_ok", 3)
  return not why and out:match("probe_ok%s*$") and out or ""
end

function M.clients(mode)
  mode = mode or "auto"
  local v = probe("curl -q --version")
  local curl = v:match("^curl ") and v:match("\nProtocols:[^\n]*%shttps%f[%s]") ~= nil or false
  local openssl = probe("openssl version"):match("^OpenSSL ") ~= nil
  local active
  if curl and mode ~= "openssl" then active = "curl"
  elseif openssl and mode ~= "curl" then active = "openssl" end
  return { mode = mode, active = active, curl = curl, openssl = openssl }
end

function M.unavailable(mode)
  if mode == "curl" then return "curl with HTTPS support is unavailable. Choose Automatic or install curl." end
  if mode == "openssl" then return "OpenSSL is unavailable. Choose Automatic or install openssl-util." end
  return "No HTTPS client is available. Install curl or openssl-util."
end

-- Connection tests should distinguish an unavailable program from a server
-- that refused a connection or presented a certificate we cannot verify.
function M.problem(why, mode)
  if why == M.unavailable(mode) then return why end
  if why == "tls_verify" then return "Couldn't verify the server certificate. Check the host name, router clock and CA certificates." end
  if why == "timeout" then return "The server took too long to respond." end
  if why == "no_answer" then return "The server didn't respond. Check the address and the connection." end
end

-- curl decodes chunked responses itself. Read the final status separately from
-- the body, including HTTP errors. Only accept a completed transfer.
local function curl(url, headers, body, file, secs)
  local h = file .. ".headers"
  if not sys.writef_private(h, headers) then return nil, "cannot write the headers" end
  if not sys.writef_private(file, body) then sys.remove(h); return nil, "cannot write the request" end
  local cmd = "curl -q -s --globoff --proto =https --max-time " .. secs ..
    " -H " .. q("@" .. h) .. " --data-binary " .. q("@" .. file) ..
    " -w '\\n%{http_code}' " .. q(url) .. " 2>/dev/null; echo \" rc=$?\""
  local out, why = sys.run_for(cmd, secs)
  sys.remove(h); sys.remove(file)
  local resp, status, rc = out:match("^(.*)\n(%d%d%d) rc=(%d+)%s*$")
  if why == "timeout" or rc == "28" then return nil, "timeout" end
  if rc == "60" or rc == "77" then return nil, "tls_verify" end
  if rc ~= "0" or status == "000" then return nil, "no_answer" end
  return tonumber(status), resp
end

function M.post(c, host, port, path, headers, body, secs)
  if path:sub(1, 1) ~= "/" or path:find("[%s%c]") then return nil, "bad_url" end
  -- Reuse the selection across the queries in one inspection or upgrade.
  c.client = c.client or M.clients(c.https_client).active
  local client = c.client
  if not client then return nil, M.unavailable(c.https_client) end
  local authority = host .. (port ~= 443 and (":" .. port) or "")
  local f = (c.run or "/tmp/lookout") .. "/sync-req." .. tostring(sys.getpid())
  local lines = {}
  for k, v in pairs(headers) do
    if k:find("[%c]") or v:find("[%c]") then return nil, "bad_header" end
    lines[#lines + 1] = k .. ": " .. v
  end
  -- curl's header file uses one LF per line. It adds the HTTP line endings itself.
  if client == "curl" then return curl("https://" .. authority .. path, table.concat(lines, "\n") .. "\n", body, f, secs) end
  local hs = table.concat(lines, "\r\n")
  local req = "POST " .. path .. " HTTP/1.1\r\nHost: " .. authority .. "\r\n" .. hs ..
    "\r\nContent-Length: " .. #body .. "\r\nConnection: close\r\n\r\n" .. body
  if not sys.writef_private(f, req) then return nil, "cannot write the request" end
  local raw, why = sys.run_for("openssl s_client -quiet -connect " .. host .. ":" .. port .. " -servername " .. host ..
    " -verify_hostname " .. host .. " -CAfile /etc/ssl/certs/ca-certificates.crt -verify_return_error < " .. q(f) .. " 2>/dev/null", secs)
  sys.remove(f)
  if why == "timeout" then return nil, "timeout" end
  return M.parse_http(raw)
end

function M.parse_http(raw)
  local head, body = (raw or ""):match("^(.-)\r\n\r\n(.*)$")
  if not head then return nil, "no_answer" end
  local status = tonumber(head:match("^HTTP/%d%.?%d? (%d+)") or "")
  if head:lower():find("transfer%-encoding:%s*chunked") then
    local out, i = {}, 1
    while true do
      local hex, e = body:match("^(%x+)[^\r\n]*\r\n()", i)
      if not hex or tonumber(hex, 16) == 0 then break end
      local n = tonumber(hex, 16); out[#out + 1] = body:sub(e, e + n - 1); i = e + n + 2
    end
    body = table.concat(out)
  end
  return status, body
end
return M
