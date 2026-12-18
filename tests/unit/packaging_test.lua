-- packaging/: the manifest and the one staging step both builds use (packaging/stage.sh), the
-- tarball scripts (Airtel ones byte-identical to the pre-phase-6 ones), and the OpenWrt package
-- files (syntax, config, keep list, CGI entry). The package itself is built and installed by
-- dev/build-packages.sh and dev/smoke-packages.sh.
local T = ...
local REPO = T.ROOT
local PK = REPO .. "/packaging"
local FILES = PK .. "/openwrt/lookout/files"
local FS = require "nixio.fs"
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function md5(p) return (T.sh("md5sum " .. q(p)):match("^(%x+)")) end
-- a script or stylesheet of a staged www/: the file, or what its .gz unpacks to (the package)
local function md5_asset(p)
  if FS.stat(p) then return md5(p) end
  return (T.sh("gzip -dc " .. q(p .. ".gz") .. " | md5sum"):match("^(%x+)"))
end
-- stage(target) -> dir, output: a whole tarball bundle (target = profile) or the package's root
local function stage(target)
  local d = T.tmpdir()
  local o = T.sh("sh " .. q(PK .. "/stage.sh") .. " " .. target .. " " .. q(d) .. " 2>&1; echo rc=$?")
  return d, o
end
local render = stage

-- packaging/manifest: { src, opt, pkg = { mode, path } | nil, tar = { mode, path } | nil, profiles }
local function manifest()
  local out = {}
  for l in T.readf(PK .. "/manifest"):gmatch("[^\n]+") do
    l = l:gsub("#.*", "")
    local w = {}
    for x in l:gmatch("%S+") do w[#w + 1] = x end
    if #w > 0 then
      T.ok(#w >= 5, "manifest line: " .. l)
      local e = { src = w[1]:gsub("%?$", ""), opt = w[1]:sub(-1) == "?", profiles = {} }
      if w[2] ~= "-" then e.pkg = { mode = w[2], path = w[3]:gsub("^/", "") } end
      if w[4] ~= "-" then e.tar = { mode = w[4], path = w[5] } end
      for i = 6, #w do e.profiles[w[i]] = true end
      out[#out + 1] = e
    end
  end
  return out
end
-- what a staged tree must hold: path -> mode (files only), from the manifest and the repository.
-- gz: the files a "wwwz" tree may hold as <file>.gz instead (scripts and stylesheets at its top)
local function expected(target)
  local want, gz = {}, {}
  for _, e in ipairs(manifest()) do
    local o
    if target == "package" then o = e.pkg elseif next(e.profiles) == nil or e.profiles[target] then o = e.tar end
    local src = REPO .. "/" .. e.src:gsub("{profile}", target)
    if o and FS.stat(src) then
      if o.mode == "tree" or o.mode == "www" or o.mode == "wwwz" then
        for f in T.sh("cd " .. q(src) .. " && find . -type f ! -name '._*' | sed 's|^./||'"):gmatch("[^\n]+") do
          want[o.path .. "/" .. f] = FS.stat(src .. "/" .. f, "modedec")
          if o.mode == "wwwz" and (f:match("^[^/]+%.js$") or f:match("^[^/]+%.css$")) then gz[o.path .. "/" .. f] = true end
        end
      else
        want[o.path] = tonumber(o.mode)
      end
    else
      T.ok(not o or e.opt, "manifest source missing: " .. e.src)
    end
  end
  return want, gz
end
local function staged(d)
  local got = {}
  for f in T.sh("cd " .. q(d) .. " && find . -type f | sed 's|^./||'"):gmatch("[^\n]+") do got[f] = FS.stat(d .. "/" .. f, "modedec") end
  return got
end

-- md5 of the Airtel scripts: as they were at 8ba41c3 (router/lib/lookout/vendor/airtel/tarball/),
-- except where a dated note says what changed. The router runs these; a change here must be
-- deliberate (update the sum in the same commit).
local AIRTEL = {
  -- 2026-12-08 (install, start, uninstall): a router fresh from the unlock has no /etc/cf-dns.sh and
  -- no BEGIN_CF_DNS block, so install.sh no longer needs the first and adds the second, and
  -- uninstall.sh removes a watcher that lookout itself put there; the web server listens on br0's
  -- address (192.168.1.1 when it has none); install.sh checks that it answers before it says so;
  -- start.sh writes the collector's pid at once, so stop.sh can stop one that is still starting
  ["install.sh"] = "17e72925ef3a7dd2208d83c52a599112",
  ["start.sh"] = "021dda49c569cb9e8f05b793b58b346a",
  ["stop.sh"] = "15f196149a12ba56df2f8583d3876ebd",
  ["uninstall.sh"] = "08e7503d36713b53e9dc080b466717c1",
  ["lookout.conf"] = "f6b22794dde09376e0085eab0ff45e52",
  ["rename-from-netdash.sh"] = "f56044410cdc8e75526eb4f0f84e9531",   -- 2026-12-07: busybox-minimal fixes (PATH walk, no md5sum/cmp needed, programs precondition); step 9 acts as a viewer; 16 MB precondition; --check writes nothing to flash
}

T.test("stage airtel-aot5222zy: scripts byte-identical to the pinned ones", function()
  local d, o = render("airtel-aot5222zy")
  T.match(o, "rc=0")
  for f, sum in pairs(AIRTEL) do T.eq(md5(d .. "/" .. f), sum, f) end
  T.eq(T.sh("ls -l " .. q(d) .. " | awk '/\\.sh$/ {print $1}' | sort -u"), "-rwxr-xr-x\n", "scripts executable")
end)

-- every shell script that runs on the Airtel router, checked for programs its busybox lacks
-- (tests/lib/minpath.lua): no `command -v`, dirname, du, sort, md5sum, cmp, readlink, mktemp, ...
-- The rename script may name md5sum after `have md5sum` (a PATH walk with fallbacks).
T.test("router-side scripts: nothing the Airtel busybox lacks", function()
  local MP = require "minpath"
  local d = render("airtel-aot5222zy")
  local g = render("generic-tarball")
  local files = {
    d .. "/install.sh", d .. "/start.sh", d .. "/stop.sh", d .. "/uninstall.sh", d .. "/rename-from-netdash.sh",
    g .. "/install.sh", g .. "/start.sh", g .. "/stop.sh", g .. "/uninstall.sh", PK .. "/tarball/lookout.sh",
    REPO .. "/router/adblock.sh", REPO .. "/router/turso-send.sh", REPO .. "/router/lib/lookout/vendor/airtel/cf-dns.sh",
  }
  local bad = {}
  for _, f in ipairs(files) do
    for _, x in ipairs(MP.offenders(T.readf(f) or "", { "have md5sum", "^%s*TOOLS=" })) do bad[#bad + 1] = f:match("[^/]+/[^/]+$") .. ":" .. x end
  end
  T.eq(table.concat(bad, "\n"), "", "calls to programs the Airtel busybox lacks")
end)

-- the one-command installer (install.sh at the repository root) runs on that router as well: it
-- finds programs with its own PATH walk (`have`), and names mktemp and sha256sum only with a
-- fallback beside them
T.test("install.sh: valid shell, no `command -v`, nothing the Airtel busybox lacks without a fallback", function()
  local f = REPO .. "/install.sh"
  local s = T.readf(f)
  T.eq(T.sh("sh -n " .. q(f) .. " 2>&1; echo $?"), "0\n", "syntax")
  T.ok(not s:find("command %-v"), "command -v (the Airtel sh has no `command` builtin)")
  local MP = require "minpath"
  T.eq(table.concat(MP.offenders(s, { "have sha256sum", "neither sha256sum nor openssl", "mktemp %-d .* 2>/dev/null%) &&" }), "\n"), "", "calls to programs the Airtel busybox lacks")
  -- the one-liner is the released copy on the project's site; downloads try that site first and
  -- the dist branch second, and never GitHub's API (60 requests an hour for one address)
  T.match(s, "wget %-qO%- https://lookout%.rohitm%.dev/install%.sh | sh")
  T.match(s, "\nSITE=%${LOOKOUT_SITE:%-https://lookout%.rohitm%.dev} ")
  T.match(s, "\nRAW=%${LOOKOUT_RAW:%-https://raw%.githubusercontent%.com/TheRohit/lookout/dist} ")
  T.ok(not s:find("lookout/main/install.sh", 1, true), "the one-liner runs the released copy, not main's")
  T.ok(not s:find("api.github.com", 1, true), "no download through GitHub's API")
end)

T.test("stage generic-tarball: valid shell, no template left, no Airtel pieces", function()
  local d, o = render("generic-tarball")
  T.match(o, "rc=0")
  for _, f in ipairs({ "install.sh", "start.sh", "stop.sh", "uninstall.sh" }) do
    local s = T.readf(d .. "/" .. f)
    T.ok(s, f)
    T.eq(T.sh("sh -n " .. q(d .. "/" .. f) .. " 2>&1; echo $?"), "0\n", f .. " syntax")
    T.ok(not s:find("@@", 1, true) and not s:find("#@", 1, true), f .. ": template markers left")
    for _, w in ipairs({ "/tmp/app", "cf-dns", "192.168.1.", "br0", "net" .. "dash" }) do T.ok(not s:find(w, 1, true), f .. " mentions " .. w) end
  end
  T.eq(T.readf(d .. "/rename-from-netdash.sh"), nil, "no rename tool")
  T.match(T.readf(d .. "/install.sh"), "_init%-token")
  T.match(T.readf(d .. "/start.sh"), "uhttpd %-f %-S %-D [^\n]*%-h %$B/www ")
  local conf = require("lookout.settings").parse(T.readf(d .. "/lookout.conf"))
  T.eq(conf[2].type, "setup"); T.eq(conf[2].o.state, "new")
  T.same(conf[3].o.listen, { "lan" })
end)

T.test("stage: unknown profile, missing value and unbalanced blocks are errors", function()
  local _, o = render("nope")
  T.match(o, "unknown profile nope"); T.match(o, "rc=1")
  local d = T.tmpdir()
  T.writef(d .. "/t.in", "a @@MISSING_VALUE@@\n")
  T.match(T.sh("awk -f " .. q(PK .. "/tarball/render.awk") .. " " .. q(d .. "/t.in") .. " 2>&1; echo rc=$?"), "no value for MISSING_VALUE.*rc=1")
  T.writef(d .. "/u.in", "#@if X\na\n")
  T.match(T.sh("X=1 awk -f " .. q(PK .. "/tarball/render.awk") .. " " .. q(d .. "/u.in") .. " 2>&1; echo rc=$?"), "missing #@endif.*rc=1")
  T.writef(d .. "/v.in", "#@if X\nx-on\n#@if !Y\ny-off\n#@else\ny-on\n#@endif\n#@else\nx-off\n#@endif\nv=@@V@@ @@ not-a-name @@\n")
  T.eq(T.sh("X=1 Y=0 V='a&b\\1' awk -f " .. q(PK .. "/tarball/render.awk") .. " " .. q(d .. "/v.in")), "x-on\ny-off\nv=a&b\\1 @@ not-a-name @@\n")
  T.eq(T.sh("X=0 Y=1 V= awk -f " .. q(PK .. "/tarball/render.awk") .. " " .. q(d .. "/v.in")), "x-off\nv= @@ not-a-name @@\n")
end)

T.test("package files: shell syntax", function()
  for _, f in ipairs({ FILES .. "/lookout.init.in", FILES .. "/lookout.defaults", FILES .. "/lookout.cli", PK .. "/stage.sh",
                       PK .. "/tarball/lookout.sh", REPO .. "/build.sh", REPO .. "/dev/build-packages.sh",
                       REPO .. "/dev/smoke-packages.sh", REPO .. "/dev/openwrt-test/smoke-package.sh", REPO .. "/dev/openwrt-test/smoke-tarball.sh",
                       REPO .. "/dev/openwrt-test/smoke-get.sh", REPO .. "/dev/publish-r2.sh", REPO .. "/dev/release.sh",
                       FILES .. "/lookout-tunnel.init", FILES .. "/tunnel-run" }) do
    T.eq(T.sh("sh -n " .. q(f) .. " 2>&1; echo $?"), "0\n", f)
  end
end)

T.test("remote fakes: shell syntax", function()
  local fx = REPO .. "/tests/fixtures/remote"
  for _, f in ipairs({ "bin/apk", "bin/opkg", "bin/fakepkg.sh", "bin/tailscale", "bin/tailscaled", "bin/curl", "bin/uclient-fetch",
                       "init/tailscale", "init/cloudflared", "init/lookout-tunnel", "init/recorder", "sandbox-bin/uci", "sandbox-bin/ip", "sandbox-bin/uname", "sandbox-bin/logread" }) do
    T.eq(T.sh("sh -n " .. q(fx .. "/" .. f) .. " 2>&1; echo $?"), "0\n", f)
  end
  T.ok(T.sh("[ -x " .. q(FILES .. "/tunnel-run") .. " ] && echo x") == "x\n", "tunnel-run is executable")
end)

T.test("manifest: every source exists, every shipped file has a line, the Makefile stages it", function()
  local listed = {}
  for _, e in ipairs(manifest()) do
    listed[e.src] = true
    if not e.src:find("{profile}", 1, true) then T.ok(e.opt or FS.stat(REPO .. "/" .. e.src), "source missing: " .. e.src) end
    for _, o in ipairs({ e.pkg or false, e.tar or false }) do
      if o then T.ok(({ ["644"] = 1, ["755"] = 1, tree = 1, www = 1, wwwz = 1 })[o.mode], e.src .. ": mode " .. o.mode) end
    end
    -- only the package's own web server answers /app.js from app.js.gz; a tarball may run uhttpd
    T.ok(not (e.tar and e.tar.mode == "wwwz"), e.src .. ": wwwz in a tarball")
  end
  for f in T.sh("cd " .. q(REPO .. "/router") .. " && find . -maxdepth 1 -type f ! -name '._*' | sed 's|^./||'"):gmatch("[^\n]+") do
    T.ok(listed["router/" .. f], "router/" .. f .. " has no line in packaging/manifest")
  end
  T.ok(listed["router/lib"] and listed["router/www"], "router/lib and router/www")
  for f in T.sh("ls " .. q(FILES)):gmatch("[^\n]+") do T.ok(listed["packaging/openwrt/lookout/files/" .. f], "files/" .. f .. " has no line") end
  for f in T.sh("ls " .. q(PK .. "/tarball/profiles") .. " | grep -v lookout.conf | sed 's/.conf$//'"):gmatch("[^\n]+") do
    T.ok(T.readf(PK .. "/tarball/profiles/" .. f .. ".lookout.conf"), f .. ".lookout.conf")
  end
  local mk = T.readf(PK .. "/openwrt/lookout/Makefile")
  T.match(mk, "stage%.sh package %$%(PKG_BUILD_DIR%)/root")
  -- no web server among them: the package runs lookout's own (httpd.lua)
  T.match(mk, "DEPENDS:=%+lua %+luci%-lib%-jsonc %+luci%-lib%-nixio %+libubus%-lua %+iw\n")
  T.match(mk, "PKGARCH:=all")
  T.match(mk, "USERID:=lookout=")
  T.eq(T.readf(FILES .. "/lookout.keep"), "/etc/config/lookout\n/etc/lookout/\n/etc/tailscale/\n")
  T.match(T.readf(PK .. "/VERSION"), "^%d+%.%d+%.%d+\n$")
end)

-- the staged trees hold exactly what the manifest says, with its modes; every page's local
-- scripts and stylesheets carry a content version (bug: setup.html was versioned by no build,
-- and the generic tarball versioned nothing)
for _, target in ipairs({ "package", "generic-tarball", "airtel-aot5222zy" }) do
  T.test("stage " .. target .. ": the tree is the manifest, and every page is versioned", function()
    local d, o = stage(target)
    T.match(o, "^rc=0\n$")
    local want, gz = expected(target)
    local got = staged(d)
    local diff = {}
    for f, m in pairs(want) do
      if gz[f] and got[f .. ".gz"] then
        if got[f] then diff[#diff + 1] = f .. ": both the file and its .gz" end
        if got[f .. ".gz"] ~= m then diff[#diff + 1] = f .. ".gz: want " .. m .. ", got " .. tostring(got[f .. ".gz"]) end
      elseif got[f] ~= m then diff[#diff + 1] = f .. ": want " .. m .. ", got " .. tostring(got[f]) end
    end
    for f, m in pairs(got) do
      if not want[f] and not (f:match("%.gz$") and gz[f:sub(1, -4)]) then diff[#diff + 1] = f .. ": not in the manifest (" .. m .. ")" end
    end
    table.sort(diff)
    T.eq(table.concat(diff, "\n"), "", "staged tree vs manifest")
    local www = d .. (target == "package" and "/usr/share/lookout/www" or "/www")
    local pages = 0
    for h in T.sh("ls " .. q(www) .. " | grep '[.]html$'"):gmatch("[^\n]+") do
      pages = pages + 1
      local html = T.readf(www .. "/" .. h)
      local n = 0
      for f, v in html:gmatch('src="([%w%-_]+%.js)%?v=(%x+)"') do n = n + 1; T.eq(v, md5_asset(www .. "/" .. f):sub(1, 8), h .. " " .. f) end
      for f, v in html:gmatch('href="([%w%-_]+%.css)%?v=(%x+)"') do n = n + 1; T.eq(v, md5_asset(www .. "/" .. f):sub(1, 8), h .. " " .. f) end
      T.ok(n >= 2, h .. ": versioned " .. n)
      T.ok(not html:find('src="[%w%-_]+%.js"') and not html:find('href="[%w%-_]+%.css"'), h .. ": an unversioned local script or stylesheet is left")
    end
    T.ok(pages >= 2, "index.html and setup.html: " .. pages)
    T.match(T.readf(www .. "/index.html"), 'src="icons%.js%?v=%x+"', "icons.js too (it ships with lookout)")
    -- The package keeps a script or stylesheet of 2 kB or more only compressed (httpd.lua sends
    -- those bytes as they are); a tarball, which uhttpd may serve, keeps every file plain.
    local ngz, small = 0, 0
    for f in T.sh("cd " .. q(www) .. " && find . -type f | sed 's|^./||'"):gmatch("[^\n]+") do
      local size = FS.stat(www .. "/" .. f, "size")
      if f:match("%.gz$") then
        ngz = ngz + 1
        T.ok(target == "package", target .. ": " .. f)
        T.ok(f:match("^[^/]+%.js%.gz$") or f:match("^[^/]+%.css%.gz$"), f .. ": only scripts and stylesheets at the top")
        local plain = tonumber(T.sh("gzip -dc " .. q(www .. "/" .. f) .. " | wc -c"))
        T.ok(plain >= 2048 and size < plain, f .. ": " .. tostring(plain) .. " B, " .. size .. " B compressed")
        -- no time in the header (bytes 5-8): the same source gives the same package
        T.eq(T.readf(www .. "/" .. f):sub(5, 8), "\0\0\0\0", f .. ": header time")
      elseif target == "package" and (f:match("^[^/]+%.js$") or f:match("^[^/]+%.css$")) then
        small = small + 1
        T.ok(size < 2048, f .. ": " .. size .. " B is kept plain")
      end
    end
    if target == "package" then
      T.ok(ngz >= 10, "compressed: " .. ngz)
      T.ok(FS.stat(www .. "/app.js.gz") and not FS.stat(www .. "/app.js"), "app.js only as app.js.gz")
      T.ok(FS.stat(www .. "/index.html") and FS.stat(www .. "/setup.html"), "the pages stay plain (they are stamped when served)")
      T.eq(FS.stat(d .. "/usr/share/lookout/www/api"), nil, "no CGI entry: the package's web server loads api.lua itself")
      T.eq(FS.stat(d .. "/usr/lib/lookout/httpd.lua", "modedec"), 755)
    else
      T.eq(ngz, 0)
    end
    os.execute("rm -rf " .. q(d))
  end)
end

-- The package runs lookout's own web server (one process, as the web user); the generic tarball
-- runs uhttpd when the firmware has it, with the flags of values.conf.
T.test("stage: the package's init runs httpd.lua as a daemon; the generic tarball's start.sh gives uhttpd its flags", function()
  local want = T.readf(PK .. "/values.conf"):match("\nUHTTPD_ARGS='([^']+)'")
  T.match(want, "%-x /api"); T.match(want, "%-N 50")
  local p = stage("package")
  local g = stage("generic-tarball")
  local init, start = T.readf(p .. "/etc/init.d/lookout"), T.readf(g .. "/start.sh")
  T.ok(init:find('procd_set_param command "$LOOKOUT_LIB/httpd.lua" --daemon $addrs', 1, true), "package init: " .. (init:match("[^\n]*httpd[^\n]*") or "none"))
  T.ok(init:find('procd_set_param env LOOKOUT_WWW="$LOOKOUT_WWW"', 1, true), "the pages' directory")
  T.ok(init:find('[ "$web_user" = root ] || procd_set_param user "$web_user"', 1, true), "as the web user")
  T.ok(not init:find("uhttpd", 1, true) and not init:find("@@", 1, true), "no uhttpd, no unfilled value")
  T.ok(start:find("uhttpd " .. want .. " -h ", 1, true), "tarball start.sh: " .. (start:match("uhttpd[^\n]*") or "none"))
  T.eq(T.sh("sh -n " .. q(p .. "/etc/init.d/lookout") .. " 2>&1; echo $?"), "0\n")
  -- the staged server is the one the init starts: it parses, and says what it needs
  T.eq(T.sh("luac -p " .. q(p .. "/usr/lib/lookout/httpd.lua") .. " 2>&1; echo $?"), "0\n")
end)

-- install.sh makes the bundle's 755 files executable: the list comes from the manifest
T.test("stage: install.sh's chmod list is the manifest's 755 files", function()
  for _, prof in ipairs({ "generic-tarball", "airtel-aot5222zy" }) do
    local d = stage(prof)
    local list = T.readf(d .. "/install.sh"):match("\nchmod 755 (%$B/[^\n]+)\n")
    T.ok(list, prof .. ": chmod line")
    local n = 0
    for f in (list or ""):gmatch("%$B/(%S+)") do n = n + 1; T.eq(FS.stat(d .. "/" .. f, "modedec"), 755, prof .. " " .. f) end
    for f, m in pairs(expected(prof)) do
      if m == 755 and not f:find("/", 1, true) and f ~= "install.sh" then T.ok(list:find("$B/" .. f, 1, true), prof .. ": " .. f .. " not in the chmod list") end
    end
    T.ok(n >= 9, prof .. ": " .. n)
    T.eq(T.sh("sh " .. q(PK .. "/stage.sh") .. " exec " .. prof), list .. "\n")
  end
end)

T.test("package files: brand logos in the main package, luci-app-lookout", function()
  local json = require "luci.jsonc"
  local main = T.readf(PK .. "/openwrt/lookout/Makefile")
  T.ok(not main:find("rm %-f [^\n]*icons"), "the main package keeps www/icons.js (brand logos)")
  T.match(main, "trademarks of their owners")
  T.eq(T.sh("ls " .. q(PK .. "/openwrt")), "lookout\nluci-app-lookout\n", "no separate icon package")
  local L = PK .. "/openwrt/luci-app-lookout"
  local mk = T.readf(L .. "/Makefile")
  T.match(mk, "DEPENDS:=%+lookout %+luci%-base %+rpcd"); T.match(mk, "PKGARCH:=all")
  for f in mk:gmatch("%$%(PKG_BUILD_DIR%)/([%w%-_]+%.?%a*)") do T.ok(T.readf(L .. "/files/" .. f), "files/" .. f) end
  local menu = json.parse(T.readf(L .. "/files/menu.json"))
  T.eq(menu["admin/status/lookout"].action.path, "lookout/dashboard")
  T.same(menu["admin/status/lookout"].depends.acl, { "luci-app-lookout" })
  local acl = json.parse(T.readf(L .. "/files/acl.json"))["luci-app-lookout"]
  T.same(acl.write, { ubus = { lookout = { "handoff" } } }, "one call, nothing else")
  T.eq(acl.read, nil)
  T.ok(T.readf(L .. "/files/dashboard.js"):find("method: 'handoff'", 1, true), "the view calls lookout.handoff")
  local plug = L .. "/files/rpcd-lookout"
  T.eq(T.sh("sh -n " .. q(plug) .. " && echo ok"), "ok\n")
  T.ok(json.parse(T.sh("sh " .. q(plug) .. " list")).handoff, "list answers JSON")
  T.match(T.sh("sh " .. q(plug) .. " call frob"), '"unknown method"')
end)

-- An upgrade must never run _uninstall: it would delete the VPN's connections, rules and boot
-- guard (setup.clean) along with the firewall table. opkg runs the old package's prerm on an
-- upgrade with PKG_UPGRADE=1 (on a removal 0); apk 3 (25.12) runs no pre-deinstall on an upgrade
-- at all, only the new package's post-upgrade (OpenWrt's postinst with PKG_UPGRADE=1). Both
-- checked against the real package managers in the 24.10 and 25.12 images (dev-notes "Upgrades").
T.test("package scripts: an upgrade stops and restarts the service, never uninstalls; a removal does", function()
  local mk = T.readf(PK .. "/openwrt/lookout/Makefile")
  local function body(name)
    local b = mk:match("define Package/lookout/" .. name .. "\n(.-)\nendef")
    T.ok(b, name); return (b:gsub("%$%$", "$"))
  end
  local d = T.tmpdir()
  local log = d .. "/log"
  T.writef(d .. "/init", "#!/bin/sh\necho \"init $1\" >> " .. log .. "\n")
  T.writef(d .. "/cli", "#!/bin/sh\necho \"cli $1\" >> " .. log .. "\n")
  os.execute("chmod 755 " .. q(d .. "/init") .. " " .. q(d .. "/cli"))
  local function run(name, upgrade)
    local sc = body(name):gsub("/etc/init%.d/lookout", d .. "/init"):gsub("/usr/lib/lookout/cli%.lua", d .. "/cli")
    T.writef(d .. "/s", sc); os.remove(log)
    local env = upgrade == nil and "unset PKG_UPGRADE IPKG_INSTROOT; " or ("unset IPKG_INSTROOT; PKG_UPGRADE=" .. upgrade .. " ")
    local rc = T.sh(env .. "sh " .. q(d .. "/s") .. "; echo $?")
    return (T.readf(log) or ""), rc
  end
  T.same({ run("prerm", "1") }, { "init stop\n", "0\n" }, "opkg upgrade: stopped, nothing removed")
  T.same({ run("prerm", "0") }, { "init stop\ncli _uninstall\n", "0\n" }, "opkg removal")
  T.same({ run("prerm", nil) }, { "init stop\ncli _uninstall\n", "0\n" }, "apk removal (no PKG_UPGRADE)")
  T.same({ run("postinst", "1") }, { "init restart\n", "0\n" }, "upgrade: the new version runs")
  T.same({ run("postinst", nil) }, { "", "0\n" }, "first install: the default postinst starts it")
  -- apk's pre-upgrade/post-upgrade come only from postinst: no other script could uninstall
  for n in mk:gmatch("define Package/lookout/(%w+)") do
    T.ok(n == "install" or n == "conffiles" or n == "description" or n == "postinst" or n == "prerm" or n == "postrm", "package script: " .. n)
  end
  T.ok(not body("postinst"):find("_uninstall", 1, true)); T.ok(not body("postrm"):find("_uninstall", 1, true))
  os.execute("rm -rf " .. q(d))
end)

T.test("package files: default UCI config (plan 6.2) parses and has safe defaults", function()
  local C = require "lookout.config"
  local secs = require("lookout.settings").parse(T.readf(FILES .. "/lookout.config"))
  local by = {}
  for _, s in ipairs(secs) do if s.name then by[s.name] = s end end
  T.eq(by.main.o.data_dir, "/srv/lookout"); T.eq(by.main.o.run_dir, "/tmp/lookout"); T.eq(by.main.o.profile, "auto")
  T.eq(by.setup.o.state, "new")
  T.same(by.server.o.listen, { "lan" }); T.eq(by.server.o.port, "8080"); T.eq(by.server.o.user, "lookout"); T.eq(by.server.o.server, "own")
  T.eq(by.features.o.capture, "0"); T.eq(by.features.o.per_device_domains, "0")
  T.eq(by.tailscale.o.enabled, "0"); T.eq(by.cloudflare.o.enabled, "0")
  T.match(by.geo.o.url, "^https://")
  for _, s in ipairs(secs) do if s.type == "sink" then T.eq(s.o.enabled, "0", "sinks off") end end
  -- what lookoutd reads from it
  local flat = C.parse_uci_show("lookout.main=lookout\nlookout.main.data_dir='/srv/lookout'\n")
  T.eq(flat[1].o.data_dir, "/srv/lookout")
end)

T.test("package files: the CGI entry runs api.lua from the bundle it sits in", function()
  local d = T.tmpdir()
  os.execute("mkdir -p " .. q(d .. "/www/api") .. " && cp " .. q(FILES .. "/api-cgi") .. " " .. q(d .. "/www/api/x"))
  T.writef(d .. "/api.lua", 'io.write("bundle api ", (debug.getinfo(1, "S").source))\n')
  T.eq(T.sh("lua " .. q(d .. "/www/api/x")), "bundle api @" .. d .. "/api.lua")
end)

T.test("packaging: every run-dir file the web user's API touches is made for it at start", function()
  -- api.lua runs as the unprivileged web user in the package: it cannot create files in the
  -- root-owned run dir, only touch ones the init script made for it (the Channels page waited
  -- forever when channels.want was missing)
  local api = T.readf(T.ROOT .. "/router/api.lua")
  local init = T.readf(T.ROOT .. "/packaging/openwrt/lookout/files/lookout.init.in")
  local made = {}
  for list in init:gmatch("for f in ([%w%._ ]+); do") do for f in list:gmatch("%S+") do made[f] = true end end
  local missing = {}
  for f in api:gmatch('sys%.touch%(RUN %.%. "/([%w%._]+)"%)') do if not made[f] then missing[#missing + 1] = f end end
  T.same(missing, {})
end)
