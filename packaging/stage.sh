#!/bin/sh
# stage.sh <target> <dir>: lay out one build's files in <dir> as packaging/manifest says.
#   target  package            the OpenWrt package's root (openwrt/lookout/Makefile)
#           <tarball profile>  a tarball bundle (build.sh): tarball/profiles/<profile>.conf
#   stage.sh exec <profile>    print the files a tarball's install.sh makes executable
# Runs on the build machine (macOS or the SDK image), never on a router.
set -e
umask 022
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/.." && pwd)
die() { echo "stage.sh: $*" >&2; exit 1; }
T=${1:?usage: stage.sh <package|profile> <dir> | stage.sh exec <profile>}
ONLY_EXEC=0
if [ "$T" = exec ]; then ONLY_EXEC=1; T=${2:?usage: stage.sh exec <profile>}; else OUT=${2:?usage: stage.sh <package|profile> <dir>}; fi

set -a
. "$HERE/values.conf"
if [ "$T" != package ]; then
  [ -f "$HERE/tarball/profiles/$T.conf" ] || die "unknown profile $T (package $(cd "$HERE/tarball/profiles" && ls *.conf | grep -v lookout | sed 's/\.conf$//' | tr '\n' ' '))"
  . "$HERE/tarball/profiles/$T.conf"
fi
set +a

# the manifest's lines for this target: "<source> <mode> <path>", comments and other targets dropped
lines() {
  sed -e 's/#.*//' "$HERE/manifest" | while read -r src pm pp tm tp profs; do
    [ -n "$src" ] || continue
    if [ "$T" = package ]; then m=$pm; p=${pp#/}; else
      m=$tm; p=$tp
      if [ -n "$profs" ]; then case " $profs " in *" $T "*) ;; *) continue ;; esac; fi
    fi
    [ "$m" = - ] && continue
    echo "$src $m $p"
  done
}

# install.sh's chmod list: the 755 files, in manifest order, without install.sh itself
if [ "$T" != package ]; then
  EXEC=$(lines | awk '$2 == "755" && $3 != "install.sh" { printf "%s$B/%s", (n++ ? " " : ""), $3 }')
  export EXEC
fi
[ "$ONLY_EXEC" = 1 ] && { echo "$EXEC"; exit 0; }

hash8() { { md5sum 2>/dev/null || md5; } < "$1" | cut -c1-8; }
# every *.html: each local script and stylesheet it names gets ?v=<content hash>
stamp() {
  _s=$(mktemp "${TMPDIR:-/tmp}/lookout-stamp.XXXXXX")
  trap 'rm -f "$_s"' EXIT
  trap 'rm -f "$_s"; exit 130' INT
  trap 'rm -f "$_s"; exit 143' TERM
  for f in "$1"/*.js "$1"/*.css; do
    [ -f "$f" ] || continue
    b=${f##*/}; v=$(hash8 "$f"); r=$(printf '%s' "$b" | sed 's/[.]/[.]/g')
    printf 's|src="%s"|src="%s?v=%s"|g\ns|href="%s"|href="%s?v=%s"|g\n' "$r" "$b" "$v" "$r" "$b" "$v" >> "$_s"
  done
  if [ -f "$HERE/VERSION" ]; then
    ver=$(tr -d '\r\n ' < "$HERE/VERSION")
    [ -n "$ver" ] && printf 's|<meta name="lookout-version" content="">|<meta name="lookout-version" content="%s">|g\n' "$ver" >> "$_s"
  fi
  for h in "$1"/*.html; do
    [ -f "$h" ] || continue
    sed -f "$_s" "$h" > "$h.stage"
    mv "$h.stage" "$h"
  done
  rm -f "$_s"
  trap - EXIT INT TERM
}

COMPACT=${LOOKOUT_COMPACT:-1}

# Lossless Lua compaction (POSIX awk): strips comments, blank lines, and leading/trailing
# indentation while preserving shebangs, quoted strings, and multi-line long strings ([[...]], [=[...]=]).
compact_lua_file() {
  awk '
BEGIN { in_lstr = 0; in_lcom = 0; in_q = "" }
function long_open(s, pos,    n, i, eq) {
  n = length(s)
  if (pos > n || substr(s, pos, 1) != "[") return ""
  eq = ""
  i = pos + 1
  while (i <= n && substr(s, i, 1) == "=") {
    eq = eq "="
    i++
  }
  if (i <= n && substr(s, i, 1) == "[") {
    lb_next = i + 1
    return "]" eq "]"
  }
  return ""
}
{
  line = $0
  sub(/\r$/, "", line)
  if (NR == 1 && substr(line, 1, 2) == "#!") {
    print line
    next
  }
  if (!in_lstr && !in_lcom && in_q == "") {
    if (line ~ /^[ \t]*$/) next
    if (line ~ /^[ \t]*--/ && line !~ /^[ \t]*--\[=*\[/) next
    if (index(line, "--") == 0 && index(line, "[[") == 0 && index(line, "[=") == 0 && substr(line, length(line), 1) != "\\") {
      sub(/^[ \t]+/, "", line)
      sub(/[ \t]+$/, "", line)
      if (line != "") print line
      next
    }
  }
  verbatim = (in_lstr || in_q != "")
  pos = 1
  n = length(line)
  out = ""
  while (pos <= n) {
    if (in_lstr) {
      k = index(substr(line, pos), lclose)
      if (k == 0) {
        out = out substr(line, pos)
        pos = n + 1
      } else {
        len = k - 1 + length(lclose)
        out = out substr(line, pos, len)
        pos += len
        in_lstr = 0
      }
    } else if (in_lcom) {
      k = index(substr(line, pos), lclose)
      if (k == 0) {
        pos = n + 1
      } else {
        pos += k - 1 + length(lclose)
        in_lcom = 0
        if (out != "" && pos <= n) out = out " "
      }
    } else if (in_q != "") {
      c = substr(line, pos, 1)
      if (c == "\\") {
        if (pos < n) {
          out = out substr(line, pos, 2)
          pos += 2
        } else {
          out = out "\\"
          pos = n + 1
        }
      } else if (c == in_q) {
        out = out c
        in_q = ""
        pos++
      } else {
        out = out c
        pos++
      }
    } else {
      c = substr(line, pos, 1)
      if (c == "\"" || c == "\047") {
        in_q = c
        out = out c
        pos++
      } else if (c == "-" && pos < n && substr(line, pos + 1, 1) == "-") {
        lc = long_open(line, pos + 2)
        if (lc != "") {
          in_lcom = 1
          lclose = lc
          pos = lb_next
        } else {
          pos = n + 1
        }
      } else if (c == "[") {
        ls = long_open(line, pos)
        if (ls != "") {
          in_lstr = 1
          lclose = ls
          out = out substr(line, pos, lb_next - pos)
          pos = lb_next
        } else {
          out = out c
          pos++
        }
      } else {
        out = out c
        pos++
      }
    }
  }
  if (!verbatim) sub(/^[ \t]+/, "", out)
  if (!in_lstr && in_q == "") sub(/[ \t]+$/, "", out)
  if (verbatim || in_lstr || in_q != "" || out != "") print out
}
' "$1" > "$2" && cat "$2" > "$1"
}

# Lossless CSS compaction (POSIX awk): strips /* ... */ comments outside quoted strings,
# blank lines, and leading/trailing whitespace.
compact_css_file() {
  awk -v page="${3:-0}" '
BEGIN { in_com = 0; in_q = "" }
# Only the standalone stylesheet in index.html. Preserve all other whitespace.
page && /^<style>$/ { style = 1; print; next }
page && /^<\/style>$/ { style = 0; print; next }
page && !style { print; next }
{
  line = $0
  sub(/\r$/, "", line)
  if (!in_com && in_q == "") {
    if (line ~ /^[ \t]*$/) next
    if (index(line, "/*") == 0 && index(line, "*/") == 0 && substr(line, length(line), 1) != "\\") {
      sub(/^[ \t]+/, "", line)
      sub(/[ \t]+$/, "", line)
      if (line != "") print line
      next
    }
  }
  verbatim = (in_q != "")
  pos = 1
  n = length(line)
  out = ""
  while (pos <= n) {
    if (in_com) {
      k = index(substr(line, pos), "*/")
      if (k == 0) {
        pos = n + 1
      } else {
        pos += k + 1
        in_com = 0
        if (out != "" && pos <= n) out = out " "
      }
    } else if (in_q != "") {
      c = substr(line, pos, 1)
      if (c == "\\") {
        if (pos < n) {
          out = out substr(line, pos, 2)
          pos += 2
        } else {
          out = out "\\"
          pos = n + 1
        }
      } else if (c == in_q) {
        out = out c
        in_q = ""
        pos++
      } else {
        out = out c
        pos++
      }
    } else {
      c = substr(line, pos, 1)
      if (c == "\"" || c == "\047") {
        in_q = c
        out = out c
        pos++
      } else if (c == "/" && pos < n && substr(line, pos + 1, 1) == "*") {
        in_com = 1
        pos += 2
      } else {
        out = out c
        pos++
      }
    }
  }
  if (!verbatim) sub(/^[ \t]+/, "", out)
  if (in_q == "") sub(/[ \t]+$/, "", out)
  if (verbatim || in_q != "" || out != "") print out
}
' "$1" > "$2" && cat "$2" > "$1"
}

compact_one_lua() {
  (
    _t=$(mktemp "${TMPDIR:-/tmp}/lookout-compact.XXXXXX")
    trap 'rm -f "$_t"' EXIT
    trap 'rm -f "$_t"; exit 130' INT
    trap 'rm -f "$_t"; exit 143' TERM
    compact_lua_file "$1" "$_t"
  )
}

compact_tree_lua() {
  (
    _t=$(mktemp "${TMPDIR:-/tmp}/lookout-compact.XXXXXX")
    trap 'rm -f "$_t"' EXIT
    trap 'rm -f "$_t"; exit 130' INT
    trap 'rm -f "$_t"; exit 143' TERM
    find "$1" -type f -name '*.lua' | while IFS= read -r _f; do
      compact_lua_file "$_f" "$_t"
    done
  )
}

# Only scripts with our own file header. Keep third-party notices and generated
# files intact. Stop at the first possible multiline token, even if it might
# just be a backtick inside a string or regexp. Preserve a newline between
# statements so automatic semicolon insertion is unchanged.
compact_js_file() {
  LC_ALL=C awk '
NR == 1 { if ($0 !~ /^\/\* lookout[: ]/) exit; header = 1 }
verbatim { print; next }
header {
  endpos = index($0, "*/")
  if (!endpos) next
  header = 0
  $0 = substr($0, endpos + 2)
}
/^[ \t]*$/ || /^[ \t]*\/\// { next }
index($0, "`") || index($0, "/*") || /\\\r?$/ { verbatim = 1 }
{ sub(/^[ \t]+/, ""); print }
' "$1" > "$2" || return 1
  if [ -s "$2" ]; then cat "$2" > "$1"; fi
}

compact_www() {
  (
    _t=$(mktemp "${TMPDIR:-/tmp}/lookout-compact.XXXXXX")
    trap 'rm -f "$_t"' EXIT
    trap 'rm -f "$_t"; exit 130' INT
    trap 'rm -f "$_t"; exit 143' TERM
    if command -v python3 >/dev/null 2>&1 && [ -f "$HERE/compact-js.py" ]; then
      python3 "$HERE/compact-js.py" "$1"/*.js
      _py_js=1
    else
      _py_js=0
    fi
    for _f in "$1"/*.css "$1"/*.js "$1"/index.html; do
      [ -f "$_f" ] || continue
      case $_f in
        *.css) compact_css_file "$_f" "$_t" ;;
        *.html) compact_css_file "$_f" "$_t" 1 ;;
        *.js) [ "$_py_js" = 0 ] && compact_js_file "$_f" "$_t" ;;
      esac
    done
  )
}

# wwwz: a script or stylesheet of 2 kB or more stays only as <file>.gz, made after the pages got
# their content versions from the plain files. httpd.lua sends those bytes as they are (and unpacks
# them for the rare client that takes no gzip). -n: no name or time in the header, so the same
# source gives the same bytes.
GZ_MIN=2048
gz_www() {
  for _f in "$1"/*.js "$1"/*.css; do
    [ -f "$_f" ] || continue
    [ "$(wc -c < "$_f")" -ge "$GZ_MIN" ] || continue
    gzip -9n "$_f"
  done
}

mkdir -p "$OUT"
lines | while read -r src m p; do
  src=$(echo "$src" | sed "s/{profile}/$T/g")
  opt=0
  case $src in *\?) opt=1; src=${src%?} ;; esac
  f=$REPO/$src; d=$OUT/$p
  if [ ! -e "$f" ]; then
    [ "$opt" = 1 ] && continue
    die "$src is missing"
  fi
  mkdir -p "$(dirname "$d")"
  case $m in
    tree|www|wwwz)
      mkdir -p "$d"; cp -R "$f/." "$d/"
      find "$d" -name '._*' -exec rm -f {} +
      if [ "$m" != tree ]; then
        if [ -n "${LOOKOUT_OUI_FILE:-}" ]; then
          python3 "$HERE/makers.py" "$LOOKOUT_OUI_FILE" >> "$d/device-rules.js"
        fi
        if [ "$COMPACT" != 0 ]; then compact_www "$d"; fi
        stamp "$d"
        if [ "$m" = wwwz ]; then gz_www "$d"; fi
      elif [ "$COMPACT" != 0 ]; then
        compact_tree_lua "$d"
      fi ;;
    644|755)
      case $src in
        *.in) awk -f "$HERE/tarball/render.awk" "$f" > "$d" ;;
        *) cp "$f" "$d" ;;
      esac
      if [ "$COMPACT" != 0 ]; then
        case $d in *.lua|*/www/api/*) compact_one_lua "$d" ;; esac
      fi
      chmod "$m" "$d" ;;
    *) die "$src: unknown mode $m" ;;
  esac
done
