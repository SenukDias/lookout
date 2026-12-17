#!/bin/sh
# The dashboard in a real browser (agent-browser) against dev/mock.py: what dev/test-ui.mjs cannot
# reach because it needs the page (app.js). Each check prints "ok" or "FAIL"; exit 1 on a failure.
#   - Capture 30 seconds: a device with an IPv4 address (every network, and the vendor firmware),
#     a device seen over IPv6 only (by MAC, every network), and a device with no address on an
#     access point (refused in the page). No page error on any path; the mock then has the capture.
#   - The Network filter: shown with names and subnets where devices are on two networks or more,
#     hidden on the vendor firmware, on a single-network router and on an access point.
#   - Other lookouts: the one Home line while none is in the menu (Review, then gone), the line above
#     the rows on a page not opened at a home address, Add to menu (the row stays put, its focus too),
#     the ones in the menu first, the same box at two addresses, a box gone, the access point icon.
#   - Roaming (--aps=3 --ubus --roams): the device page's Roaming card (the router's count past the
#     50 moves kept, Show all, a run cut while still switching), one 24-hour chart with a line per
#     access point and labelled dBm lines, Connectivity logs without the moves, an access point
#     removed since in a colour of its own, an offline device's card and a one-reading series.
#   - The Access points page (--aps=3 --ubus --roams --feeder): the banner's Fix lands on the box's page
#     (its banner hidden there), a box down (the fix first, where its devices went), the list's order,
#     header, channel clash and look-alike, a box's page (devices weakest first, the weak filter, room
#     for lookout), back and forward, wired ports, Add (step 1's errors, an address nobody answers at,
#     the look-alike connected by itself, Done opens its page, no room: install disabled), Settings'
#     one row; and the page with none yet (--nodes=2: the lookout found as an access point).
#   - A main router with no Wi-Fi of its own (--no-wifi --aps=3 --ubus): its Wi-Fi pages stay open and
#     say so, and the Devices filter counts only Wi-Fi devices under an access point.
#   - Copy in the Access points page's dialog (--aps=3, Change connection) the way the router serves the page: plain http
#     on a LAN address, so no navigator.clipboard (taken away here, as 127.0.0.1 counts as secure).
#     The whole command is copied from inside the modal dialog, the toast shows above it, focus
#     comes back to Copy; when copying fails the command is selected for Ctrl+C.
#   - A device on an access point, the same on every page (--ap-sibling --ap-quiet --ap-nearby --no-hostapd
#     --you-on-ap): the box's second MAC folded in, a nameless box by its maker, an idle device with no address,
#     the device page, Block, Home's Wi-Fi card and retries, the access point's radios, Channels (your access
#     points apart, the devices that lose Wi-Fi), coverage measured by the access point; the suggestion by
#     maker, the centred empty page, and the page following an add made in another tab.
#     sh dev/test-browser.sh          (skipped when agent-browser is not installed)
set -u
cd "$(dirname "$0")/.." || exit 1
command -v agent-browser >/dev/null 2>&1 || { echo "test-browser: agent-browser not installed: skipped"; exit 0; }
P=${PORT:-8871}
S="lktb$$"
n=0; bad=0; pid=
ab() { agent-browser --session "$S" "$@"; }
check() {   # what, got, want
  n=$((n + 1))
  if [ "$2" = "$3" ]; then echo "  ok    $1"; else bad=$((bad + 1)); echo "  FAIL  $1"; echo "        expected $3"; echo "        got      $2"; fi
}
stop() { [ -n "$pid" ] && kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; pid=; }
start() {   # mock switches...
  stop
  python3 dev/mock.py "$P" "$@" >/dev/null 2>&1 & pid=$!
  i=0; while [ $i -lt 50 ] && ! curl -s -o /dev/null "http://127.0.0.1:$P/"; do i=$((i + 1)); sleep 0.1; done
  ab open "http://127.0.0.1:$P/" >/dev/null
  ab cookies set lookout_key devkey --url "http://127.0.0.1:$P/" >/dev/null
  ab storage local set lookout_ui '{"view":"clients","range":"d1"}' >/dev/null
  ab open "http://127.0.0.1:$P/" >/dev/null; ab wait 2200 >/dev/null
  # page errors from here on (the page redraws every second: an error in a draw shows up)
  js "window.__errs = []; addEventListener('error', e => __errs.push(e.message)); addEventListener('unhandledrejection', e => __errs.push(String(e.reason)))" >/dev/null
  js "document.querySelector('button[data-view=\"clients\"]').click()" >/dev/null; ab wait 1500 >/dev/null
}
js() { ab eval "$1" 2>/dev/null; }
# open a device, press Capture 30 seconds; prints the toast and whether the mock now has a capture
capture() {
  js "document.querySelector('li[data-dev=\"$1\"]').click()" >/dev/null; ab wait 600 >/dev/null
  js "document.querySelector('#detail [data-act=\"capture\"]').click()" >/dev/null; ab wait 900 >/dev/null
  js "(async () => document.getElementById('toast').textContent + ' | ' + (await fetch('api/x?op=pcap&mac=$1')).status)()"
}
errs() { js "JSON.stringify(window.__errs)"; }
# wait until a page condition holds (up to N quarter seconds, default 80): the mock answers a first ping after 4 s
until_js() { i=0; while [ $i -lt "${2:-80}" ]; do [ "$(js "$1")" = true ] && return 0; ab wait 250 >/dev/null; i=$((i + 1)); done; return 1; }
trap 'stop; ab close >/dev/null 2>&1' EXIT

echo "test-browser: every network (--vlans)"
start --vlans
check "the Network filter: names and subnets" "$(js "JSON.stringify([...document.querySelectorAll('#fNet label')].map(l => l.querySelector('i').textContent))")" \
  '"[\"Main192.168.1.0/24\",\"IoT192.168.20.0/24\",\"Guest192.168.30.0/24\",\"cameras192.168.40.0/24\",\"work192.168.50.0/24\"]"'
check "the Network filter shows" "$(js "document.getElementById('fNet').parentNode.hidden")" false
check "a device row names its network" "$(js "document.querySelector('li[data-dev=\"44:65:0d:2a:71:c3\"] .netl').textContent")" '"IoT"'
check "capture: a device on another network (IPv4)" "$(capture 44:65:0d:2a:71:c3)" '"Capturing 30 seconds of traffic | 200"'
check "capture: a device seen over IPv6 only (by MAC)" "$(capture 00:55:da:61:4f:20)" '"Capturing 30 seconds of traffic | 200"'
check "the device page names its network" "$(js "document.querySelector('#detail .dtitle p').textContent.includes('IoT network')")" true
# Device name, type and custom icon use one Save. Exercise a real image file in the browser.
js "document.querySelector('#detail [data-act=rename]').click()" >/dev/null
until_js "document.getElementById('dlg').open"
check "select arrows leave room for text" "$(js "[...document.querySelectorAll('select.field')].every(el => { const css = getComputedStyle(el); return css.appearance === 'none' && css.backgroundImage.includes('svg') && parseFloat(css.paddingRight) >= 30; })")" true
js "(async () => {
  const canvas = document.createElement('canvas'), input = document.getElementById('iconFile'), files = new DataTransfer();
  canvas.width = 120; canvas.height = 80;
  canvas.getContext('2d').fillRect(0, 0, 120, 80);
  files.items.add(new File([await new Promise(resolve => canvas.toBlob(resolve))], 'icon.png', {type:'image/png'}));
  input.files = files.files; input.dispatchEvent(new Event('change'));
})()" >/dev/null
until_js "document.querySelector('#iconPreview img')?.naturalWidth === 48"
js "document.getElementById('dlgType').value = 'console'; document.getElementById('dlgOk').click()" >/dev/null
until_js "!!document.querySelector('#detail .bigico img.user-icon')"
check "saved device icon is available separately from state" "$(js "(async () => Object.keys((await (await fetch('api/x?op=device_icons')).json()).icons).length)()")" 1
js "document.querySelector('#detail [data-act=rename]').click()" >/dev/null
until_js "document.getElementById('dlg').open"
js "document.getElementById('iconRemove').click(); document.getElementById('dlgOk').click()" >/dev/null
until_js "!document.querySelector('#detail .bigico img.user-icon')"
check "removing an icon preserves the type" "$(js "document.querySelector('#detail .dtitle p').textContent.includes('Game console')")" true
js "document.getElementById('devPrivacy').click()" >/dev/null
until_js "document.getElementById('devPrivacy')?.checked && !document.getElementById('devPrivacy').disabled"
js "document.querySelector('#detail [data-act=rename]').click()" >/dev/null
until_js "document.getElementById('dlg').open"
check "privacy hides the saved type and keeps the name editable" "$(js "document.getElementById('dlgType').disabled && document.getElementById('dlgType').value === 'auto' && !document.getElementById('dlgI').disabled")" true
js "document.getElementById('dlgI').value = 'Private room'; document.getElementById('dlgOk').click()" >/dev/null
until_js "document.querySelector('#detail .dtitle').textContent.includes('Private room')"
js "document.getElementById('devPrivacy').click()" >/dev/null
until_js "!document.getElementById('devPrivacy')?.checked && !document.getElementById('devPrivacy').disabled"
check "editing a private name preserves the type for when privacy ends" "$(js "document.querySelector('#detail .dtitle p').textContent.includes('Game console')")" true
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: one network, stock firmware (--device generic)"
start --device generic
check "no Network filter" "$(js "document.getElementById('fNet').parentNode.hidden")" true
js "LK.ap.go('sync')" >/dev/null
until_js "!!document.getElementById('yClient-auto')" >/dev/null
check "Cloud sync uses curl automatically when OpenSSL is absent" "$(js "!document.getElementById('yClient-openssl').disabled && document.getElementById('yClient-auto').ariaPressed === 'true' && document.querySelector('.a-client [role=status]').textContent === 'Using curl'")" true
js "const nameInput = document.getElementById('yLb'); nameInput.value = 'My database'; nameInput.dispatchEvent(new Event('input', { bubbles: true })); document.getElementById('yClient-curl').click()" >/dev/null
until_js "document.getElementById('yClient-curl')?.ariaPressed === 'true'" >/dev/null
check "changing the HTTPS client preserves unsaved destination edits" "$(js "document.getElementById('yLb').value")" '"My database"'
check "the HTTPS client saves independently of the draft" "$(js "(async () => { const s = await (await fetch('api/x?op=sync')).json(); return s.clients.mode === 'curl' && !s.sinks.length; })()")" true
js "document.getElementById('yClient-openssl').click()" >/dev/null
check "selecting missing OpenSSL offers installation and keeps curl active" "$(js "!!document.getElementById('yInstall') && document.querySelector('.a-client [role=status]').textContent === 'Using curl'")" true
js "document.getElementById('yInstall').click()" >/dev/null
until_js "document.querySelector('.a-client [role=status]')?.textContent === 'Using OpenSSL'" >/dev/null
check "install and use saves the client and preserves the draft" "$(js "(async () => { const s = await (await fetch('api/x?op=sync')).json(); return s.clients.mode === 'openssl' && s.clients.openssl && document.getElementById('yLb').value === 'My database'; })()")" true
js "document.getElementById('yLv-devices').click()" >/dev/null
until_js "!!document.getElementById('yTable-devices')" >/dev/null
check "per-device preview starts collapsed and omits sites" "$(js "document.getElementById('yTable-devices')?.open === false && !document.getElementById('yTable-dns')")" true
js "for (const [id, value] of [['yUrl','turso://db.turso.io'],['yTok','test-token']]) { const el = document.getElementById(id); el.value = value; el.dispatchEvent(new Event('input', { bubbles: true })); } document.getElementById('ySave').click()" >/dev/null
until_js "document.getElementById('yOn')?.checked && !document.getElementById('yOn').disabled" >/dev/null
check "the status text does not toggle the destination" "$(js "document.getElementById('yState').click(); document.getElementById('yOn').checked && !document.getElementById('yOn').disabled")" true
for enabled in false true; do
  js "document.getElementById('yOn').click()" >/dev/null
  until_js "document.getElementById('yOn')?.checked === $enabled && !document.getElementById('yOn').disabled" >/dev/null
  check "the switch saves enabled=$enabled without Save changes" "$(js "(async () => { const s = await (await fetch('api/x?op=sync')).json(); return s.sinks.length === 1 && s.sinks[0].enabled === $enabled; })()")" true
done
# Hold removal open across a status refresh, then let the real mock request finish.
check "removing locks the editor immediately and keeps it locked across a status poll" "$(js "(async () => {
  const original = window.fetch, byId = id => document.getElementById(id);
  let release, polled = false;
  const hold = new Promise(resolve => { release = resolve; });
  const locked = () => byId('yRm').disabled && !document.querySelector('#syncBody [data-sk]:enabled, .a-edit :is(input,select,button):enabled');
  window.fetch = async (url, opts) => {
    const q = new URL(url, location.href).searchParams;
    if (q.get('op') === 'sync_remove') await hold;
    if (q.get('op') === 'sync' && q.get('known_client') === 'openssl') polled = true;
    return original(url, opts);
  };
  try {
    byId('yRm').click(); byId('yRm').click();
    const immediate = locked();
    await LK_SYNC.load();
    return immediate && polled && locked() && byId('yClient-openssl').ariaPressed === 'true';
  } finally { window.fetch = original; release(); }
})()")" true
until_js "!!document.getElementById('ySave') && !document.getElementById('yRm')" >/dev/null
check "removal unlocks the new destination form" "$(js "!document.getElementById('yLb').disabled && !document.getElementById('ySave').disabled")" true
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: vendor firmware (--device airtel)"
start --device airtel
check "no Network filter" "$(js "document.getElementById('fNet').parentNode.hidden")" true
m=$(js "(async () => { const s = await (await fetch('api/x?op=state')).json(); return s.devices.find(d => d.ip4 && d.link && d.link.type === 'wifi').mac; })()" | tr -d '"')
check "capture: a device with an address" "$(capture "$m")" '"Capturing 30 seconds of traffic | 200"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: access point (--device airtel --ap: it has tcpdump)"
start --device airtel --ap
check "no Network filter" "$(js "document.getElementById('fNet').parentNode.hidden")" true
m=$(js "(async () => { const s = await (await fetch('api/x?op=state')).json(); const d = s.devices.find(d => !d.ip4 && d.link && d.link.type === 'wifi'); return d ? d.mac : ''; })()" | tr -d '"')
if [ -n "$m" ]; then
  check "capture: no address on an access point is refused in the page" "$(capture "$m")" '"This device has no IP address yet. | 404"'
else
  check "the access point has a Wi-Fi device with no address to try" "none" "one"
fi
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: other lookouts, none in the menu yet (--nodes=4 --confirmed=none; a page not opened at a home address)"
start --nodes=4 --confirmed=none
js "document.querySelector('button[data-view=\"dash\"]').click()" >/dev/null; ab wait 600 >/dev/null
check "Home: one line, a count only, until it is dismissed" "$(js "document.querySelector('#hBanner .phint').textContent.trim().replace(/\s+/g, ' ')")" \
  '"Note: 3 other boxes on your network answer as lookout. Add the ones that are yours to the menu to switch between their dashboards. Review"'
js "document.querySelector('#hBanner [data-phint][data-apsec]').click()" >/dev/null; ab wait 700 >/dev/null
check "Review opens Other lookouts, marked in the index" "$(js "[document.activeElement.textContent, document.querySelector('#sIdx a.on').hash].join()")" '"Other lookouts,#network"'
check "the line above the rows names this box's address (no menu on this page)" "$(js "document.getElementById('pIntro').textContent.split('. ').pop()")" \
  '"Add the ones that are yours to the menu; you can switch to them when you open this dashboard at 192.168.1.1."'
check "count, labels, no Open on this page, glyph lines" "$(js "[document.getElementById('pNote').textContent, [...document.querySelectorAll('#pUn [data-pconf]')].map(b => b.textContent).join('/'), document.querySelectorAll('#sPeers a[target]').length, document.querySelector('#pUn .pst.itx.drop .gl') ? 1 : 0].join()")" \
  '"3 on your network,Add to menu/Add to menu/Add to menu,0,1"'
js "document.querySelector('#pUn [data-pconf=\"1\"][data-paddr=\"192.168.1.3\"]').click()" >/dev/null; ab wait 900 >/dev/null
check "Add to menu: one toast, the row stays where it was, its button now Remove from menu and focused" \
  "$(js "[document.getElementById('toast').textContent, document.querySelector('#pUn > li .dm').textContent, document.activeElement.textContent, document.getElementById('pList').hidden].join()")" \
  '"attic added to the menu.,attic,Remove from menu,true"'
check "the Home line is not back once one is in the menu" "$(js "localStorage.getItem('lookout_peerhint')")" '"1"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: other lookouts, yours first (in the menu, then gone) (--nodes=4 --missing=3 --same-id)"
start --nodes=4 --missing=3 --same-id
js "document.querySelector('button[data-view=\"settings\"]').click()" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#sIdx a[href=\"#network\"]').click()" >/dev/null
check "count: on the network, and the ones of yours gone" "$(js "document.getElementById('pNote').textContent")" '"4 on your network · 3 gone"'
check "yours (in the menu, then gone), then the others under their own line" \
  "$(js "[[...document.querySelectorAll('#pList .dm, #pMiss .dm, #pUnH:not([hidden]), #pUn .dm')].map(e => e.textContent).join('/')].join()")" \
  '"attic/basement/garage/old-attic-ap/shed/Not in the menu/attic/garden-office"'
check "the same box at two addresses: plain on the one in the menu, a warning on the other" \
  "$(js "[document.querySelector('#pList > li .pst').className, document.querySelector('#pList > li .pst').textContent, document.querySelector('#pUn > li .pst').className, document.querySelector('#pUn > li [data-pconf]').textContent].join()")" \
  '"pst,Also answering at 192.168.1.66,pst itx slow,Use this address"'
check "a box gone: Remove, and when it was last seen" "$(js "[document.querySelector('#pMiss [data-pconf]').textContent, document.querySelector('#pMiss .pst').textContent.replace(/^Off: /, '').slice(0, 34)].join()")" \
  '"Remove,Gone from your network · Last seen"'
check "the access point icon on access point rows" "$(js "document.querySelector('#pList .sq svg path').getAttribute('d').startsWith('M8 17h.01')")" true

echo "test-browser: moves between access points (--aps=3 --ubus --roams)"
start --aps=3 --ubus --roams
dev() { js "document.querySelector('li[data-dev=\"$1\"]').click()" >/dev/null; ab wait 700 >/dev/null; }
dev 9a:31:c2:5e:10:02
check "more moves today than the 50 kept: the router's count" "$(js "document.querySelector('#roamCard .rmsum').textContent")" '"Moved 60 times today between Upstairs and Garage."'
check "the Roaming card lists 6 runs, then Show all" "$(js "[document.querySelectorAll('#roamCard .rmt li').length, document.querySelector('#roamCard .rmall').textContent].join()")" '"6,Show all 9"'
js "document.querySelector('#roamCard .rmall').click()" >/dev/null; ab wait 400 >/dev/null
check "Show all lists every run, the cut one says it was still switching" "$(js "[document.querySelectorAll('#roamCard .rmt li').length, [...document.querySelectorAll('#roamCard .rmt li')].some(l => /still switching/.test(l.textContent))].join()")" '"9,true"'
check "one 24-hour chart: a line per access point, labelled dBm lines" "$(js "[document.querySelectorAll('#detail svg[role=img]').length, document.querySelectorAll('#detail .health .ln-r:not(.dot)').length, document.querySelectorAll('#detail .health .sgy').length > 1, /dBm$/.test([...document.querySelectorAll('#detail .health .sgy')].at(-1).textContent)].join()")" '"1,2,true,true"'
check "Connectivity logs leave the moves to the Roaming card" "$(js "[...document.querySelectorAll('#detail .tblwrap td')].some(td => /Switched between|Moved from|more times/.test(td.textContent))")" false
check "signal values never wrap inside" "$(js "[...document.querySelectorAll('#roamCard .rmt .nw')].every(e => getComputedStyle(e).whiteSpace === 'nowrap')")" true
dev 62:be:31:20:1e:69
check "an access point removed since: its own colour, named as an access point" "$(js "(() => { const c = [...document.querySelectorAll('#detail .hhead .chipx i[style]')].map(i => i.style.background); return [c.length, new Set(c).size, [...document.querySelectorAll('#detail .hhead .chipx')].some(x => x.textContent === 'Access point')].join() })()")" '"3,3,true"'
js "(() => { const i = document.querySelector('#fpane input[data-status=off]'); if (i && !i.checked) i.click(); })()" >/dev/null; ab wait 500 >/dev/null
m=$(js "(() => { const l = document.querySelector('li[data-dev=\"f8:ab:05:17:44:94\"]'); if (l) l.click(); return !!l })()")
ab wait 700 >/dev/null
if [ "$m" = true ]; then
  check "an offline device with moves: its Roaming card, its one reading a dot" "$(js "[!!document.getElementById('roamCard'), !!document.querySelector('#detail .health .ln-r.dot')].join()")" '"true,true"'
else
  check "the offline device with moves is listed" "$m" true
fi
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: the Access points page (--aps=3 --ubus --roams --feeder)"
start --aps=3 --ubus --roams --feeder
js "document.querySelector('button[data-view=\"dash\"]').click()" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#hBanner [data-apgo]').click()" >/dev/null; ab wait 900 >/dev/null
check "the banner's Fix opens the page of the one not answering, and its banner hides there" \
  "$(js "[location.pathname, document.querySelector('#v-aps h1').textContent, !!document.querySelector('#hBanner [data-apgo]'), document.querySelector('#v-aps .state').className].join()")" '"/access-points,Garden office,false,state drop"'
check "a box down: the fix comes first, and where its devices went" \
  "$(js "[document.querySelector('#v-aps .dgrid').classList.contains('brk'), document.querySelector('#v-aps .dside h2').textContent, [...document.querySelectorAll('#v-aps .wl li')].map(l => l.lastElementChild.textContent).join('/')].join()")" '"true,Connection,Now on Upstairs/Offline/Offline"'
js "document.querySelector('#v-aps [data-apact=\"back\"]').click()" >/dev/null; ab wait 700 >/dev/null
check "the list: this router first, the one needing attention, then the rest by name" "$(js "[...document.querySelectorAll('#v-aps .apt .row')].map(r => r.dataset.row).join()")" '"self,5ea1ab02,5ea1ab01,5ea1ab00"'
check "the header names the broken box; a channel clash and a look-alike above the rows" \
  "$(js "[document.querySelector('#v-aps .th .hx').textContent, document.querySelector('#v-aps .chl .bd').textContent, document.querySelectorAll('#v-aps .chl .cm.f').length, /Archer A7/.test(document.querySelector('#v-aps .sugg').textContent)].join()")" '"Problem: Garden office is not answering,5 GHz,2,true"'
js "document.querySelector('#v-aps [data-apopen=\"5ea1ab00\"]').click()" >/dev/null; ab wait 700 >/dev/null
check "a box's page: its devices weakest first, radios, moves, activity, connection" \
  "$(js "[document.querySelector('#v-aps h1').textContent, (s => s.every((v, i) => !i || v >= s[i - 1]))([...document.querySelectorAll('#v-aps .dtab .dr .sg .n')].map(e => parseInt(e.textContent.replace('−', '-')))), [...document.querySelectorAll('#v-aps .card2 h2')].map(h => h.textContent.replace(/ on .*/, '')).join('/')].join()")" \
  '"Upstairs,true,Devices/Radios/Wired ports/Moves today/Activity/Connection"'
js "document.querySelector('#v-aps [data-apact=\"weak\"]').click()" >/dev/null; ab wait 300 >/dev/null
check "the weak filter shows only the weak ones" "$(js "[document.querySelector('#v-aps [data-apact=\"weak\"]').getAttribute('aria-pressed'), document.querySelectorAll('#v-aps .dtab .dr').length, document.querySelector('#v-aps [data-apact=\"weak\"]').textContent].join()")" '"true,2,2 weak"'
check "the private link already reports wired ports without an install suggestion" "$(js "document.querySelectorAll('#v-aps .sugg2').length")" 0
js "history.back()" >/dev/null; ab wait 700 >/dev/null
check "back: the list" "$(js "[!!document.querySelector('#v-aps .apt'), !!document.querySelector('#v-aps h1')].join()")" '"true,false"'
js "history.forward()" >/dev/null; ab wait 700 >/dev/null
check "forward: the box's page again" "$(js "document.querySelector('#v-aps h1').textContent")" '"Upstairs"'
js "LK.ap.go('aps', '5ea1ab01')" >/dev/null; ab wait 700 >/dev/null
check "lookout on it: its wired ports, the one to this router first" "$(js "[...document.querySelectorAll('#v-aps .ports .pr .pn')].map(e => e.textContent).join('/')")" '"LAN 1 (to this router)/LAN 2/LAN 3/LAN 4"'
js "LK.ap.go('aps')" >/dev/null; ab wait 600 >/dev/null
# Add: the errors of step 1, an address nobody answers at, then the look-alike, connected
js "document.querySelector('#v-aps [data-apact=\"add\"]').click()" >/dev/null; ab wait 400 >/dev/null
js "document.querySelector('#addDlg [data-f=\"next1\"]').click()" >/dev/null; ab wait 300 >/dev/null
check "Add, step 1: nothing picked" "$(js "[document.getElementById('addT').textContent, document.querySelector('#addDlg .res').textContent.trim()].join()")" '"Add access point,Problem: Pick a device or type an address."'
js "document.querySelector('#addDlg input[value=\"addr\"]').click()" >/dev/null; ab wait 200 >/dev/null
addr() { js "(() => { const i = document.getElementById('addAddr'); i.value = '$1'; i.dispatchEvent(new Event('input', { bubbles: true })); document.getElementById('addName').value = 'Hall'; document.querySelector('#addDlg [data-f=\"next1\"]').click(); })()" >/dev/null; ab wait "${2:-400}" >/dev/null; js "(document.getElementById('addErrA') || {}).textContent || ''"; }
check "Add: not a home network address" "$(addr 8.8.8.8)" '"Enter a local network address (10.x, 172.16–31.x or 192.168.x), like 192.168.1.20."'
check "Add: this router's own address" "$(addr 192.168.1.1)" '"That is this router’s own address."'
check "Add: an address nobody answers at" "$(addr 192.168.1.99 300 >/dev/null; until_js "!!document.getElementById('addErrA')" >/dev/null; js "(document.getElementById('addErrA') || {}).textContent || ''")" '"Nothing answers at 192.168.1.99. Check the address, and that the box is on."'
js "document.querySelector('#addDlg input[name=\"dev\"][value=\"9a:31:c2:5e:60:01\"]').click()" >/dev/null; ab wait 200 >/dev/null
js "document.querySelector('#addDlg [data-f=\"next1\"]').click()" >/dev/null; until_js "document.getElementById('addT').textContent.startsWith('What should')" 
check "Add, step 2: See its devices by default; installing says it takes two commands (storage first)" \
  "$(js "[document.getElementById('addT').textContent, document.querySelector('#addDlg input[name=\"how\"]:checked').value, /two commands over SSH: one to check its free storage/.test(document.querySelector('#addDlg input[value=\"lookout\"]').closest('.opt').textContent)].join()")" '"What should lookout show about Archer A7?,ubus,true"'
js "document.querySelector('#addDlg [data-f=\"next2\"]').click()" >/dev/null; until_js "/rpcd/.test(document.getElementById('addCmd').textContent)" 
check "Add, step 3: the command, Copy, waiting" "$(js "[/rpcd/.test(document.getElementById('addCmd').textContent), document.querySelector('#addDlg [data-f=\"copy\"]').disabled].join()")" '"true,false"'
until_js "document.getElementById('addT').textContent.endsWith('is connected')"
check "Add: connected by itself" "$(js "document.getElementById('addT').textContent")" '"Archer A7 is connected"'
js "document.querySelector('#addDlg [data-f=\"done\"]').click()" >/dev/null; ab wait 900 >/dev/null
check "Done opens its page" "$(js "[document.querySelector('#v-aps h1').textContent, !!document.querySelector('#v-aps .fresh')].join()")" '"Archer A7,true"'
js "document.querySelector('#v-aps [data-apact=\"switch\"]').click()" >/dev/null; ab wait 400 >/dev/null
check "no room on it: installing is offered disabled, with the reason" \
  "$(js "[document.querySelector('#addDlg input[value=\"lookout\"]').disabled, /Not enough room for lookout: it needs about 2 MB of free storage and this one has 144 KB/.test(document.querySelector('#addDlg input[value=\"lookout\"]').closest('.opt').textContent)].join()")" '"true,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
js "document.querySelector('button[data-view=\"settings\"]').click()" >/dev/null; ab wait 600 >/dev/null
js "document.querySelector('#sIdx a[href=\"#network\"]').click()" >/dev/null
check "Network is the only visible Settings panel" "$(js "[location.hash, document.querySelectorAll('#sDetail .scol:not([hidden])').length].join()")" '"#network,1"'
js "document.querySelector('#sAps [data-apgo]').click()" >/dev/null; ab wait 600 >/dev/null
check "Settings keeps one row; it opens the page" "$(js "[document.querySelectorAll('#aRows > *').length, location.pathname].join()")" '"1,/access-points"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: the older connection needs lookout for wired ports"
start --aps=3 --ubus --ap-http
js "LK.ap.go('aps', '5ea1ab00')" >/dev/null
until_js "!!document.querySelector('#v-aps .sugg2:has([data-apact=install])')" 12
check "room for lookout: one quiet suggestion in Connection" "$(js "[document.querySelectorAll('#v-aps .sugg2:has([data-apact=install])').length, /Has room for lookout/.test(document.querySelector('#v-aps .sugg2:has([data-apact=install])').textContent)].join()")" '"1,true"'

echo "test-browser: the history picker in Settings"
MOCK_INS=year start --device generic
js "document.querySelector('button[data-view=\"settings\"]').click()" >/dev/null
until_js "!!document.getElementById('sPeriod')" 12
check "USB history length" "$(js "document.getElementById('sPeriod').textContent")" '"12 months"'
js "document.getElementById('sPeriod').click()" >/dev/null
until_js "!!document.querySelector('#historyChoices input:checked')" 12
check "the current history length is selected" "$(js "document.querySelector('#historyChoices input:checked').value")" '"year"'
js "document.querySelector('#historyChoices input[value=long]').click(); document.getElementById('historyNext').click()" >/dev/null
until_js "!!document.querySelector('input[name=ret][value=long]:checked')" 16
check "a new length opens in setup for review" "$(js "[location.hash, document.querySelector('input[name=ret]:checked').value].join()")" '"#step=storage,long"'

echo "test-browser: the Access points dialogs and Back (--aps=3 --ubus --feeder)"
start --aps=3 --ubus --feeder
# Add from a device's page: the dialog moves on by itself although the Access points page is not open behind it
js "document.querySelector('li[data-dev=\"9a:31:c2:5e:60:01\"]').click()" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#detail [data-act=\"apmark\"]').click()" >/dev/null; ab wait 400 >/dev/null
js "document.querySelector('#addDlg [data-f=\"next1\"]').click()" >/dev/null
until_js "document.getElementById('addT').textContent.startsWith('What should')" 120 >/dev/null
check "Add from a device's page: step 2 comes by itself, the pre-check found OpenWrt" \
  "$(js "[location.pathname, document.getElementById('addT').textContent, /runs OpenWrt, so all three work/.test(document.querySelector('#addDlg .res').textContent)].join()")" '"/devices,What should lookout show about Archer A7?,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
# Back closes the dialogs of the page being left
js "LK.ap.go('aps')" >/dev/null; ab wait 300 >/dev/null; js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#v-aps [data-apact=\"switch\"]').click()" >/dev/null; ab wait 400 >/dev/null
o=$(js "document.getElementById('addDlg').open"); js "history.back()" >/dev/null; ab wait 600 >/dev/null
check "Back closes Change connection with the page" "$o,$(js "[document.getElementById('addDlg').open, !!document.querySelector('#v-aps .apt')].join()")" 'true,"false,true"'
js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#v-aps [data-apact=\"rename\"]').click()" >/dev/null; ab wait 300 >/dev/null
o=$(js "document.getElementById('renDlg').open"); js "history.back()" >/dev/null; ab wait 600 >/dev/null
check "Back closes Rename with the page" "$o,$(js "document.getElementById('renDlg').open")" 'true,false'
# the pre-check: not OpenWrt (only "on" left), HTTPS only (install chosen); Cancel while step 1 checks takes the box off again
js "LK.ap.go('aps')" >/dev/null; ab wait 600 >/dev/null
typed() { js "document.querySelector('#v-aps [data-apact=\"add\"]').click()" >/dev/null; ab wait 300 >/dev/null
  js "document.querySelector('#addDlg input[value=\"addr\"]').click()" >/dev/null; ab wait 200 >/dev/null
  js "(() => { const i = document.getElementById('addAddr'); i.value = '$1'; i.dispatchEvent(new Event('input', { bubbles: true })); document.getElementById('addName').value = '$2'; document.querySelector('#addDlg [data-f=\"next1\"]').click(); })()" >/dev/null; }
how() { js "['ubus', 'lookout', 'ping'].map(v => (i => (i.checked ? '*' : '') + (i.disabled ? '-' : '+'))(document.querySelector('#addDlg input[name=\"how\"][value=\"' + v + '\"]'))).join(' ')"; }
typed 192.168.1.98 Shed; until_js "document.getElementById('addT').textContent.startsWith('What should')" 120 >/dev/null
check "pre-check, not OpenWrt: it says so, only Only know if it is on can be chosen" "$(how),$(js "/doesn’t seem to run OpenWrt/.test(document.querySelector('#addDlg .res').textContent)")" '"- - *+",true'
js "document.querySelector('#addDlg [data-f=\"sure\"]').click()" >/dev/null; ab wait 200 >/dev/null
check "pre-check, not OpenWrt: the owner can say it does" "$(how)" '"*+ + +"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
typed 192.168.1.97 Studio; until_js "document.getElementById('addT').textContent.startsWith('What should')" 120 >/dev/null
check "pre-check, HTTPS only: its device list greyed, install chosen, one command (no storage step)" \
  "$(how),$(js "[document.querySelector('#addDlg .stp').textContent, /HTTPS only/.test(document.querySelector('#addDlg .res').textContent)].join()")" '"- *+ +","Step 2 of 3,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
typed 192.168.1.96 Porch; ab wait 150 >/dev/null
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 2500 >/dev/null
check "Cancel while step 1 checks: the box it added goes again" "$(js "(async () => (await (await fetch('api/x?op=state')).json()).nodes.some(n => n.name === 'Porch'))()")" false
# Remove: Back is never trapped on the list (from the list, and opened straight from another page)
rm_ap() { js "void LK.menus.ap().find(i => i.t === 'Remove').go()" >/dev/null; ab wait 300 >/dev/null; js "document.getElementById('dlgOk').click()" >/dev/null; ab wait 1200 >/dev/null
  js "document.querySelector('#addDlg [data-f=\"close\"]') && document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null; }
js "document.querySelector('button[data-view=\"clients\"]').click()" >/dev/null; ab wait 500 >/dev/null
js "LK.ap.go('aps')" >/dev/null; ab wait 500 >/dev/null
js "document.querySelector('#v-aps [data-apopen=\"5ea1ab01\"]').click()" >/dev/null; ab wait 600 >/dev/null
rm_ap
check "Remove from a box opened from the list: the list" "$(js "[location.pathname, !!document.querySelector('#v-aps .apt'), !document.querySelector('#v-aps [data-row=\"5ea1ab01\"]')].join()")" '"/access-points,true,true"'
js "history.back()" >/dev/null; ab wait 600 >/dev/null
check "… then Back leaves the list" "$(js "location.pathname")" '"/devices"'
js "LK.ap.go('aps', 'self')" >/dev/null; ab wait 300 >/dev/null; js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 600 >/dev/null
js "history.back()" >/dev/null; ab wait 400 >/dev/null; js "history.forward()" >/dev/null; ab wait 600 >/dev/null
rm_ap
check "Remove from a box opened from another box: the list in its place" "$(js "[location.pathname, !!document.querySelector('#v-aps .apt')].join()")" '"/access-points,true"'
js "history.back()" >/dev/null; ab wait 600 >/dev/null
check "… then Back goes to the page before it, not to the removed box" "$(js "[location.pathname, (document.querySelector('#v-aps h1') || {}).textContent].join()")" '"/access-points,This router"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: lookout on the access point, on the Access points page (--aps=6 --feeder)"
start --aps=6 --feeder
js "LK.ap.go('aps', '5ea1ab01')" >/dev/null; ab wait 700 >/dev/null
check "a feeder's page: connected by lookout on it, no live-feed line" "$(js "[document.querySelector('#v-aps h1').textContent, document.querySelector('#v-aps .cconn .kv .v').textContent, /Joins and leaves/.test(document.querySelector('#v-aps .cconn').textContent)].join()")" '"Garage,lookout, installed on it,false"'
again() { js "LK.menus.ap().find(x => x.t === 'Connect again').go()" >/dev/null; until_js "/ feeder [0-9a-f]{64} <\/dev\/null$/m.test(document.getElementById('addCmd').textContent)" >/dev/null; js "document.getElementById('addCmd').textContent.match(/feeder ([0-9a-f]{64})/)[1]"; }
c1=$(again)
check "Connect again: a new pairing code, the old one stops working" "$(js "[document.getElementById('addT').textContent, /new pairing code/.test(document.querySelector('#addDlg .k2').textContent)].join()")" '"Connect Garage again,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
c2=$(again)
check "Connect again twice: two different codes" "$([ -n "$c1" ] && [ "$c1" != "$c2" ] && echo yes)" "yes"
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
js "LK.ap.go('aps', '5ea1ab04')" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#v-aps .state [data-apact=\"update\"]').click()" >/dev/null; until_js "/ feeder [0-9a-f]{64} <\/dev\/null$/m.test(document.getElementById('addCmd').textContent)" >/dev/null
check "too old: Update it gives the pairing command, which updates lookout there" "$(js "[document.getElementById('addT').textContent, /keeps its settings/.test(document.querySelector('#addBody').textContent)].join()")" '"Update lookout on Hallway,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#v-aps [data-apact=\"switch\"]').click()" >/dev/null; ab wait 500 >/dev/null
check "Change connection: room for lookout, so installing is offered" "$(js "[document.getElementById('addT').textContent, document.querySelector('#addDlg input[value=\"lookout\"]').disabled, /Has room for lookout/.test(document.querySelector('#addDlg input[value=\"lookout\"]').closest('.opt').textContent)].join()")" '"How lookout connects to Upstairs,false,true"'
js "document.querySelector('#addDlg input[value=\"lookout\"]').click()" >/dev/null; ab wait 200 >/dev/null
js "document.querySelector('#addDlg [data-f=\"next2\"]').click()" >/dev/null; until_js "/ feeder [0-9a-f]{64} <\/dev\/null$/m.test(document.getElementById('addCmd').textContent)" >/dev/null
until_js "document.getElementById('addT').textContent.endsWith('is connected')"
check "switched to lookout on it: connected the new way" "$(js "[document.getElementById('addT').textContent, /wired ports/.test(document.querySelector('#addBody').textContent)].join()")" '"Upstairs is connected,true"'
js "document.querySelector('#addDlg [data-f=\"done\"]').click()" >/dev/null; ab wait 900 >/dev/null
check "its page now: connected by lookout on it" "$(js "document.querySelector('#v-aps .cconn .kv .v').textContent")" '"lookout, installed on it"'
js "document.querySelector('#v-aps [data-apact=\"switch\"]').click()" >/dev/null; ab wait 500 >/dev/null
js "document.querySelector('#addDlg input[value=\"ping\"]').click()" >/dev/null; ab wait 200 >/dev/null
js "document.querySelector('#addDlg [data-f=\"next2\"]').click()" >/dev/null; ab wait 800 >/dev/null
check "back to checks only: the command that ends the pairing there" "$(js "[document.getElementById('addT').textContent, /feeder off/.test(document.querySelector('#addBody pre').textContent)].join()")" '"Unpair Upstairs,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: joins and leaves as they happen, and speeds, on the Access points page (--aps=3 --ubus --live)"
start --aps=3 --ubus --live
js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 900 >/dev/null
check "followed live: as they happen, no ask" "$(js "[[...document.querySelectorAll('#v-aps .cconn .kv > div')].map(d => d.textContent).find(t => /Joins/.test(t)), /Connect again to see/.test(document.querySelector('#v-aps .cconn').textContent)].join()")" '"Joins and leavesAs they happen,false"'
check "its devices' speeds, from the access point's counters" "$(js "[...document.querySelectorAll('#v-aps .dtab .dr .rt .dn')].some(e => /\\d/.test(e.textContent))")" true
js "LK.ap.go('aps', '5ea1ab01')" >/dev/null; ab wait 900 >/dev/null
check "a sign-in from before the live feed: asks for Connect again on its Connection card" "$(js "[/Connect again to see joins and leaves as they happen\\./.test(document.querySelector('#v-aps .cconn').textContent), !!document.querySelector('#v-aps .cconn [data-apact=\"again\"]')].join()")" '"true,true"'
js "document.querySelector('#v-aps .cconn [data-apact=\"again\"]').click()" >/dev/null; until_js "/rpcd/.test(document.getElementById('addCmd').textContent)" >/dev/null
check "Connect again: the setup command, with the live feed's permission" "$(js "[document.getElementById('addT').textContent, /:subscribe/.test(document.getElementById('addCmd').textContent)].join()")" '"Connect Garage again,true"'
js "document.querySelector('#addDlg [data-f=\"close\"]').click()" >/dev/null; ab wait 300 >/dev/null
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: a main router with no Wi-Fi of its own, its access points sharing theirs (--no-wifi --aps=3 --ubus)"
start --no-wifi --aps=3 --ubus
check "Devices: the access point filter counts Wi-Fi devices only, no This router without Wi-Fi" "$(js "[...document.querySelectorAll('#fAp label')].map(l => l.textContent).join('|')")" '"Upstairs 9|Garage 3|Garden office 2"'
check "the Wi-Fi pages are not greyed out" "$(js "[...document.querySelectorAll('.rail button.off')].map(b => b.dataset.view).join()")" '""'
js "document.querySelector('button[data-view=\"radios\"]').click()" >/dev/null; ab wait 800 >/dev/null
check "Wi-Fi radios: no Wi-Fi of its own, the access points shown" "$(js "[document.querySelector('#rBands .note').textContent, document.getElementById('rDevs').closest('.card2').hidden].join()")" '"This router has no Wi-Fi of its own; showing your access points.,false"'
js "LK.ap.go('aps')" >/dev/null; ab wait 700 >/dev/null
check "Access points: this router's row says it has no Wi-Fi" "$(js "document.querySelector('#v-aps .row[data-row=\"self\"] .dvn').textContent")" '"No Wi-Fi of its own"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: the Access points page with none yet (--nodes=2)"
start --nodes=2
js "LK.ap.go('aps')" >/dev/null; ab wait 700 >/dev/null
check "empty: one sentence, the lookout found as an access point, Add" \
  "$(js "[!!document.querySelector('#v-aps .emp .lead'), /attic at 192.168.1.3 runs lookout as an access point/.test(document.querySelector('#v-aps .sugg').textContent), document.querySelector('#v-aps .emp [data-apact=\"add\"]').textContent].join()")" '"true,true,Add access point"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: copy in the access point dialog, no navigator.clipboard (--aps=3)"
start --aps=3
js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 700 >/dev/null
js "document.querySelector('#v-aps [data-apact=\"switch\"]').click()" >/dev/null; ab wait 500 >/dev/null
js "document.querySelector('#addDlg input[value=\"ubus\"]').click()" >/dev/null; ab wait 200 >/dev/null
js "document.querySelector('#addDlg [data-f=\"next2\"]').click()" >/dev/null; until_js "/rpcd/.test(document.getElementById('addCmd').textContent)" >/dev/null
check "the dialog shows the command, no line over 200 characters" \
  "$(js "(() => { const c = document.getElementById('addCmd').textContent; return [document.getElementById('addDlg').open, c.startsWith(\"sh -e <<'EOF'\\n\") && c.endsWith('\\nEOF'), c.split('\\n').every(l => l.length <= 200)].join() })()")" '"true,true,true"'
js "Object.defineProperty(Navigator.prototype, 'clipboard', { get: () => undefined, configurable: true });
  window.__copied = null; document.addEventListener('copy', () => { const a = document.activeElement;
  window.__copied = a && a.value != null ? a.value.slice(a.selectionStart, a.selectionEnd) : String(getSelection()); window.__inDlg = !!(a && a.tagName === 'TEXTAREA' && a.closest('#addDlg')); })" >/dev/null
ab click '#addDlg [data-f="copy"]' >/dev/null; ab wait 400 >/dev/null
check "Copy: the whole command, copied from inside the dialog" \
  "$(js "[navigator.clipboard === undefined, window.__copied === document.getElementById('addCmd').textContent, window.__copied.length > 900, window.__inDlg].join()")" '"true,true,true,true"'
check "Copy: the toast shows inside the dialog, focus back on Copy, no textarea left" \
  "$(js "[document.getElementById('toast').closest('dialog')?.id, document.getElementById('toast').className, document.getElementById('toast').textContent, document.activeElement.dataset.f, document.querySelectorAll('textarea[aria-hidden]').length].join()")" \
  '"addDlg,toast show ,Command copied,copy,0"'
js "document.execCommand = () => false" >/dev/null
ab click '#addDlg [data-f="copy"]' >/dev/null; ab wait 400 >/dev/null
check "Copy that fails: the command is selected for Ctrl+C, and the toast says so" \
  "$(js "[String(getSelection()) === document.getElementById('addCmd').textContent, document.getElementById('toast').className, document.getElementById('toast').textContent].join()")" \
  "\"true,toast show bad,Couldn't copy it here. It is selected: press Ctrl+C (Cmd+C on a Mac).\""
ab click '#addDlg [data-f="close"]' >/dev/null; ab wait 300 >/dev/null
check "the dialog closed, the toast is back on the page" "$(js "[document.getElementById('addDlg').open, document.getElementById('toast').parentNode === document.body].join()")" '"false,true"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: the same on every page for a device on an access point (--aps=3 --ubus --ap-sibling --ap-quiet --ap-nearby --no-hostapd --you-on-ap)"
start --aps=3 --ubus --ap-sibling --ap-quiet --ap-nearby --no-hostapd --you-on-ap
until_js "LK.D().devices.some(d => d.node) && !!document.querySelector('li[data-dev=\"9a:31:c2:5e:10:08\"]')" >/dev/null
check "Devices: the first access point's second MAC is not a device; a nameless box is called by its maker; an idle one with no address is listed" \
  "$(js "[!!document.querySelector('li[data-dev=\"02:5a:11:3c:00:20\"]'), LK.D().byMac['60:32:b1:70:93:89']._c.label, !!document.querySelector('li[data-dev=\"9a:31:c2:5e:10:07\"]'), LK.D().byMac['9a:31:c2:5e:10:08'].ip].join()")" '"false,TP-Link 70:93:89,true,"'
js "document.querySelector('li[data-dev=\"9a:31:c2:5e:10:08\"]').click()" >/dev/null; ab wait 500 >/dev/null
check "a device on an access point: named there twice at most (the line under its name, the path), no address shown as a dash" \
  "$(js "[(document.querySelector('#detail .dhead').textContent.match(/Upstairs/g) || []).length, (document.querySelector('#detail .path').textContent.match(/Upstairs/g) || []).length, /—/.test(document.querySelector('#detail .path .hop').textContent)].join()")" '"1,1,true"'
js "document.querySelector('#detail [data-act=\"block\"]').click()" >/dev/null; ab wait 300 >/dev/null
check "Block on an access point's device: it stays on its Wi-Fi, what it has open may carry on" \
  "$(js "document.getElementById('dlgB').textContent")" '"It stays on Upstairs’s Wi-Fi, and nothing new it opens reaches the internet until you unblock it. What it has open now may carry on for a while."'
js "document.getElementById('dlgX').click()" >/dev/null; ab wait 200 >/dev/null
js "document.querySelector('button[data-view=\"dash\"]').click()" >/dev/null; ab wait 900 >/dev/null
check "Home: Wi-Fi health and signal count every Wi-Fi device in the home, the access points' too" \
  "$(js "(() => { const D = LK.D(), w = D.devices.filter(d => d.link === 'wifi' && !d.held); return [document.querySelectorAll('#wSwarm .pt').length === w.filter(d => d.sig).length, w.some(d => d.node), document.getElementById('wChk').textContent.includes('of ' + w.length)].join() })()")" '"true,true,true"'
check "Home: retries come from the access points when this router's driver has none" "$(js "document.querySelectorAll('#wRet i').length > 0")" true
js "LK.ap.go('aps', '5ea1ab00')" >/dev/null; ab wait 900 >/dev/null
check "an access point's page: its radios list their networks, its other MAC is shown, not listed as a device" \
  "$(js "[[...document.querySelectorAll('#v-aps .apr .nets')].map(e => e.textContent.replace(/ ·.*/, '')).join('|'), /02:5a:11:3c:00:20/.test(document.querySelector('#v-aps .cconn').textContent)].join()")" '"Home, Home-guest|Home, Home-guest,true"'
js "LK.ap.go('channels')" >/dev/null; until_js "!!document.querySelector('#chNets .grp')" >/dev/null
check "Channels: your access point apart from the neighbours, not counted as a router nearby (5 GHz: Upstairs only)" \
  "$(js "[document.querySelector('#chNets .grp').textContent, document.querySelector('#chNets .note').textContent].join()")" '"Your access points (1),10 routers nearby, loudest first"'
js "document.querySelector('#chMine [data-chuse]:not([disabled]), #chMine [data-chrestore]:not([disabled])').click()" >/dev/null; ab wait 300 >/dev/null
check "Channels: the devices that lose Wi-Fi are this router's own on that band" \
  "$(js "(() => { const D = LK.D(), n = D.devices.filter(d => d.link === 'wifi' && !d.node && d.band === '5').length; return document.getElementById('dlgB').textContent.startsWith((n === 1 ? '1 device' : n + ' devices') + ' on 5 GHz') })()")" true
js "document.getElementById('dlgX').click()" >/dev/null; ab wait 200 >/dev/null
js "LK.ap.go('wifi')" >/dev/null; until_js "/measured by/.test(document.getElementById('wifiBody').textContent)" 40 >/dev/null
check "Coverage by room: a phone on an access point is measured by that access point" "$(js "/measured by Upstairs, which updates every 10 seconds/.test(document.getElementById('wifiBody').textContent)")" true
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: a nameless box suggested by its maker, its second MAC folded in once it is added (--ap-sibling)"
start --ap-sibling
js "LK.ap.go('aps')" >/dev/null; until_js "/TP-Link 70:93:89 at 192.168.1.250/.test((document.querySelector('#v-aps .sugg') || {}).textContent)" 60 >/dev/null
check "suggested: the box, not its second MAC (that one has no web page)" "$(js "document.querySelector('#v-aps .sugg').textContent")" '"One is on your network already: TP-Link 70:93:89 at 192.168.1.250 looks like an access point. Add it"'
check "the empty page is centred" "$(js "[getComputedStyle(document.querySelector('#v-aps .emp')).textAlign, getComputedStyle(document.querySelector('#v-aps .emp')).justifyItems].join()")" '"center,center"'
js "fetch('api/x?op=ap_add', { method: 'POST', headers: { 'X-Lookout': '1', 'Content-Type': 'application/json' }, body: JSON.stringify({ name: 'Archer', addr: '192.168.1.250', mac: '60:32:b1:70:93:89' }) })" >/dev/null
until_js "LK.D().aps.length === 1" 40 >/dev/null
check "added from another tab: the page shows it without a reload; the second MAC leaves the device list" \
  "$(js "[!document.querySelector('#v-aps .emp'), /Archer/.test(document.getElementById('apPage').textContent), !LK.D().byMac['60:32:b1:70:93:8a'], LK.D().aps[0].macs.join()].join()")" '"true,true,true,60:32:b1:70:93:8a"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: saved traffic for offline devices"
start
js "document.querySelector('[data-status=off]').click(); document.querySelector('#clist [data-dev=\"f8:ab:05:17:44:94\"]').click(); document.querySelector('#detail [data-usage]').click()" >/dev/null
until_js "document.querySelector('#dTbl .v')?.textContent.includes('12')" >/dev/null
check "an offline device opens its saved data, not live or router-wide totals" "$(js "[location.pathname, document.getElementById('dFilter').hidden, document.querySelectorAll('#dTbl .v').length, document.querySelector('#dTbl .v')?.textContent, document.getElementById('dSum').hidden].join('|')")" '"/logs|false|1|12.0 MB|true"'
check "the router-wide CSV is not offered in a single device's history" "$(js "document.getElementById('dMore').hidden")" true
js "document.getElementById('dPrev').click(); document.getElementById('dPrev').click()" >/dev/null
until_js "document.getElementById('dTbl').textContent.includes('No traffic recorded for this device')" >/dev/null
check "an older day with no record doesn't show data from another device or day" "$(js "document.getElementById('dTbl').textContent.includes('No traffic recorded for this device')")" true
js "document.getElementById('dNext').click(); document.getElementById('dClear').click()" >/dev/null
until_js "!!document.querySelector('#dTbl [data-usage=\"02:00:5e:10:00:99\"]')" >/dev/null
check "showing all devices restores the selected day's totals export" "$(js "(() => { const b = document.getElementById('dMore'); return !b.hidden && !b.disabled; })()")" true
js "document.querySelector('#dTbl [data-usage=\"02:00:5e:10:00:99\"]').click()" >/dev/null
check "a saved device absent from inventory is selectable by address" "$(js "[document.getElementById('dDevice').textContent, document.querySelector('#dTbl .v')?.textContent].join('|')")" '"02:00:5e:10:00:99|9.0 MB"'
js "document.getElementById('dPrev').click(); history.back()" >/dev/null
until_js "!!document.querySelector('#dTbl [data-usage=\"02:00:5e:10:00:99\"]')" >/dev/null
check "Back restores the date and the row that opened the device history" "$(js "document.querySelector('#dTbl [data-usage=\"02:00:5e:10:00:99\"]')?.parentElement.querySelector('.v').textContent")" '"9.0 MB"'
js "history.forward()" >/dev/null
until_js "document.getElementById('dTbl').textContent.includes('No traffic recorded for this device')" >/dev/null
check "Forward restores the filtered device on the date last viewed" "$(js "[document.getElementById('dDevice').textContent, document.getElementById('dTbl').textContent.includes('No traffic recorded for this device')].join('|')")" '"02:00:5e:10:00:99|true"'
check "no page errors" "$(errs)" '"[]"'

echo "test-browser: device and connection controls"
start
js "document.getElementById('cMore').click()" >/dev/null
check "the Devices options button opens the CSV menu" "$(js "document.querySelector('#xmenu [role=menuitem]')?.textContent")" '"Download shown devices (CSV)"'
js "const sort = document.getElementById('cSort'); sort.value = 'name'; sort.dispatchEvent(new Event('change', { bubbles: true }))" >/dev/null
ab reload >/dev/null
until_js "!!window.LK?.D()" >/dev/null
check "Devices remembers the chosen sort after reload" "$(js "document.getElementById('cSort').value")" '"name"'
check "Live defers rebuilding protocols until focus leaves the selector" "$(js "(() => {
  LK.ap.go('flows');
  const select = document.getElementById('flowProto'), q = document.getElementById('flowQ');
  const redraw = () => q.dispatchEvent(new Event('input'));
  const includesNumber = () => Array.from(select.options).some(o => o.value === '47');
  select.focus();
  LK.D().feed.push([1, '192.0.2.1', '192.0.2.2', 47, 0]);
  redraw(); const kept = document.activeElement === select && !includesNumber();
  q.focus(); redraw();
  return kept && includesNumber();
})()")" true

echo "test-browser: Performance monitoring"
js "LK.ap.go('perf')" >/dev/null
until_js "!!document.querySelector('#pfBody .pfnow')"
check "monitoring starts on" "$(js "document.getElementById('pfOn').checked")" true
js "document.getElementById('pfOn').click()" >/dev/null
until_js "LK.D().performance === false"
check "turning monitoring off clears the readings" "$(js "document.getElementById('pfBody').hidden && !LK_PERF.data() && !document.querySelector('#pfBody .pfnow')")" true
ab reload >/dev/null
until_js "window.LK?.D()?.performance === false"
check "an off page offers the switch without loading the charts" "$(js "!window.LK_PERF && !document.getElementById('pfOn').checked && document.getElementById('pfHelp').offsetWidth > 0 && document.getElementById('pfStarting').hidden")" true
js "LK.ap.go('settings'); document.querySelector('#sIdx a[href=\"#history\"]').click()" >/dev/null
check "Settings shows the same choice" "$(js "document.getElementById('sPerfOn').offsetWidth > 0 && !document.getElementById('sPerfOn').checked")" true
js "document.getElementById('sPerfOn').click()" >/dev/null
until_js "LK.D().performance === true"
js "LK.ap.go('perf')" >/dev/null
until_js "!!document.querySelector('#pfBody .pfnow')"
check "Settings restores monitoring and the charts" "$(js "document.getElementById('pfOn').checked && document.getElementById('pfHelp').hidden && document.getElementById('pfStarting').hidden && !!window.LK_PERF?.data()?.hist")" true

echo "test-browser: $((n - bad)) of $n passed"
[ $bad -eq 0 ]
