# lookout: notes for Claude

Architecture, modules and router quirks live in `docs/dev-notes.md`; read the parts you touch.
This file holds what the UI revamp (0.9.1) taught about working on the dashboard and with the
owner.

## Working with the owner

- Ship big visual changes as the default, not behind a switch, unless the owner asks for one. The
  New design sat behind a Beta toggle for a whole round because nobody asked; the owner wanted it
  on.
- Small, critique-driven rounds beat a big-bang redesign. A one-shot "100x better" rewrite was
  thrown away. What worked: each round fixes concrete findings, with before/after screenshots
  (light and dark, 1440 and 390 wide) the owner can compare.
- Get an independent critique (a separate reviewer agent) for design rounds and for anything that
  must work on hardware nobody here has. Hand it the code and the goal, not your conclusions.
- "Fixed" means fixed everywhere. When the owner points at one crowded or misaligned spot, find
  the same pattern across every page and width, then show them the result.
- Never name other products in user-facing text: PR titles, release notes, CHANGELOG, UI copy
  (the design follows t3code's language; say "the new design").
- Update docs as you build: every PR that adds, changes, or removes user-facing features, UI,
  CLI commands, settings, hardware profiles, or architecture must update the relevant pages in
  `docs-site/content/docs/` (and `docs/` or `docs-site/public/screens/` when applicable) in the
  same PR, then verify with `(cd docs-site && bun run build && bun run types:check)`.
- Before opening any PR, add a short entry to `CHANGELOG.md` describing what changed.
  Use the top `Unreleased` section unless the PR prepares a named release. Verify that
  the entry is included in the PR diff.
- Commit only when asked; the owner says when to push to main or open a PR.

## UI rulebook

Read `docs/ui-smells.md` before any UI work and audit each screen against its checklist. Summary
rule: if a design choice only exists to show that its maker could make it, delete it. Every
animation, gradient, border, badge and icon must communicate state or hierarchy. Badges are only
for non-default states. Copy talks about the user's task, never our stack or our instructions,
in plain words with no marketing verbs. No monospace eyebrows, emoji in controls or headings,
purple/aurora gradients, or cards nested in cards.

## Dashboard (router/www)

- Plain HTML/CSS/JS, no build step. `packaging/stage.sh` stamps a content version on every page's
  css and js; new files need a line in `packaging/manifest`.
- One design. `router/www/design.css`, loaded last by `index.html` and `setup.html`, holds the
  design's shared layer; `data-redesign` is fixed on their `<html>` (the classic design and its
  switch were removed after 0.9.2). Rules under `[data-redesign]` win over the older base rules in
  the inline style and `views.css`.
- Specificity traps. `views.css` breakpoint and dark-theme rules can outrank `design.css`; use
  `:root[data-redesign] .nv …` chains and check dark mode. Devices, Topology and Live set their own
  local tokens, so override them in `design.css` (`:root[data-redesign] :is(#v-clients,#v-topo,#v-flows)`).
- Colours by role: `--blue` for actions, switches, focus; `--viz` (data blue) for charts, maps and
  ramps. One blue, one green, one red. One filled primary button per view; one selected style.
- Shapes: radii 12 (cards) / 8 (controls) / 6 (badges); controls 32px, 36px on phones.
- Text spacing rules (checked across every page with DOM audits during the revamp):
  - An icon next to text: use `.itx` (flex, `align-items:flex-start`, the icon `margin-top:2px`).
    A wrapped or following line starts under the text, never under the icon.
  - Stacked lines from different elements get at least 4px between them; line-height at least
    1.3 × font size.
  - Prose with a small inline icon may wrap normally; stat labels may sit tight on their numbers.
- Real logos wherever a brand exists: `icons.js` (`LOOKOUT_APPS`, `LOOKOUT_BRAND`, Simple Icons,
  CC0) and `sync.js` (`SMARK` for sync destinations). Generic icons only where nothing has a brand
  (webhooks, unknown devices).
- Every view needs a designed empty state: check `python3 dev/mock.py 8781 --empty` too.
- Settings has a sticky section list on desktop and a separate list on phones. Each row’s description
  comes from its `data-tip` (shown under the label, so `insights.js` suppresses that tooltip).

## Seeing and checking UI changes

- Mock: `python3 dev/mock.py 8765` (sign-in cookie `lookout_key=devkey`), `--empty` for empty states.
- Screenshots: `dev/shoot.sh URL OUT [prefix] [views]` (`THEMES=dark`), `dev/shoot-extras.sh OUT` (sign-in, empty dashboard, banner, sync, remote, setup).
  Keep before/after sets outside git.
- README screenshots: `dev/shoot-readme.sh` (dark, redact on); re-shoot them when
  a release changes how pages look.
- Checks before handing back: `node dev/test-ui.mjs`, `python3 dev/contract_test.py`,
  `python3 dev/check-schema.py`, `bash dev/check-names.sh`; `dev/test.sh` needs Docker.

## Performance & low-end router rules

Lookout must run smoothly on 32-128 MB RAM, 8-16 MB flash, slow single-core MIPS/ARMv7 routers
(both little- and big-endian), not just high-end ARM64 boxes.

- **No shell forks on hot paths**: use `sys.lua` (`nixio.fs.statvfs`, `nixio.getifaddrs`,
  `sys.exists`/`mtime`/`fsize`, bounded `/proc` reads) instead of `df`, `ifconfig`, `ls`, or
  `gzip` in live ticks. Keep `sys.replay` paths intact so golden fixtures stay byte-identical.
- **Lazy-load and unload modules**: never eagerly `require` optional, viewer-only, or periodic
  modules in `lookoutd.lua` (`normalize`, `apfeed`, `nodes`, `geo`, `geoprobe`, `update`, `perf`,
  `setupd`, `remote`, idle sync sinks). Unload startup/unselected probes after detection
  (`package.loaded[name] = nil`), and extract tiny shared helpers (`device_fields.lua`,
  `update_schedule.lua`) instead of keeping large modules resident.
- **Bound every cache and honour `sys.low_mem`**: every memo/lookup cache (Lua and browser JS)
  must have an explicit size cap and use smaller limits when `sys.low_mem` is true
  (`MemTotal <= 128 MB`). Never accumulate unbounded per-IP, per-MAC, or per-flow tables.
- **Lua 5.1 & hot-loop discipline**: keep `lookoutd.lua` well below Lua 5.1's 60-upvalue limit
  (group modules in `MOD`/`L`). In high-frequency parsers (`flows_procfs.lua`, `using.lua`,
  `net_proc.lua`, `wifi_iw.lua`), reject irrelevant rows before parsing extra fields, pass
  values in registers instead of per-row tables, reuse scratch tables, and defer expiry sweeps
  until the next deadline.
- **Avoid redundant JSON & flash writes**: live snapshots (`live_state.lua`) reuse serialized
  fragments for slowly changing fields (`history` bars, `caps`, `days`, `events`) while always
  encoding fresh live totals, and drop `state.ev` before writing `state-slim.json`/`state.json`.
  Use `sys.writef_if_changed` for durable flash files to cut flash wear.
- **HTTP/API caching**: cache static/gzipped/stamped assets and raw API responses by
  `(mtime, size, ino)` with strict byte caps (`httpd.lua`, `api.lua`), serve pre-compressed
  `.gz` when available, and keep cookie/header parsing O(n).
- **Portability invariants**: use monotonic `sys.mono()` (`/proc/uptime`) for intervals, rates,
  and deadlines; `util.LE` / `util.ip4_hex()` for `/proc/net/*` hex IPv4s (big-endian MIPS);
  `util.full6()` for IPv6; and `util.delta()` / `util.sum_delta()` for 32-bit counters.
- **Flash footprint**: `packaging/stage.sh` compacts staged Lua, CSS, inline `<style>`, and
  first-party JS using POSIX/BusyBox `awk` before `?v=` stamping. Keep `/* lookout: ... */`
  headers on first-party scripts and verify staged builds with `luac -p` and
  `LOOKOUT_WWW=<staged-www> node dev/test-ui.mjs`.
- **Dashboard UI performance**: skip DOM/canvas/SVG work for hidden views or unchanged state
  signatures, separate DOM reads from writes to avoid layout thrashing, replace O(N^2) lookups
  with per-snapshot Maps, and prune long-lived caches.
- **Measure before claiming wins**: benchmark CPU, `VmRSS`/`VmHWM`, post-GC Lua heap, and
  staged package bytes in OpenWrt Docker (`dev/bench-optimisation.lua`) against `main`.
