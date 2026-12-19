-- strip: drop debug metadata (lineinfo, locvars, upvalue names, nested source
-- strings) from Lua 5.1 chunks in RAM at require() time. Cuts compiled code
-- heap by ~35% at zero flash cost; top-level source is kept so debug.getinfo
-- path lookup still works. Supports LE/BE and OpenWrt LNUM Lua 5.1 bytecode,
-- falling back cleanly to the unstripped function on any unfamiliar format.
local sbyte, ssub, srep, tconcat = string.byte, string.sub, string.rep, table.concat
local sdump, loadstring = string.dump, loadstring
local M = {}

local function read_u(s, pos, n, le)
  local v = 0
  if le then
    for i = n - 1, 0, -1 do v = v * 256 + sbyte(s, pos + i) end
  else
    for i = 0, n - 1 do v = v * 256 + sbyte(s, pos + i) end
  end
  return v, pos + n
end

function M.strip_bytes(bin)
  if type(bin) ~= "string" or #bin < 16 or ssub(bin, 1, 6) ~= "\27Lua\81\0" then return nil end
  local le_b, sz_int, sz_st, sz_ins, sz_num, integral = sbyte(bin, 7, 12)
  if (le_b ~= 0 and le_b ~= 1) or (sz_int ~= 4 and sz_int ~= 8)
     or (sz_st ~= 4 and sz_st ~= 8) or (sz_ins ~= 4 and sz_ins ~= 8)
     or (sz_num ~= 4 and sz_num ~= 8) then
    return nil
  end
  local le = (le_b == 1)
  local z_int, z_st = srep("\0", sz_int), srep("\0", sz_st)
  local len = #bin
  local out = { ssub(bin, 1, 12) }
  local function skip_str(pos)
    if pos + sz_st - 1 > len then return nil end
    local n
    n, pos = read_u(bin, pos, sz_st, le)
    if pos + n - 1 > len then return nil end
    return pos + n
  end
  local function walk(pos, keep_src)
    local p0 = pos
    local p1 = skip_str(pos)
    if not p1 then return nil end
    out[#out + 1] = keep_src and ssub(bin, p0, p1 - 1) or z_st
    pos = p1
    -- linedefined, lastlinedefined, nups, numparams, is_vararg, maxstacksize
    local hdr_end = pos + 2 * sz_int + 4
    if hdr_end - 1 > len then return nil end
    -- code
    local ncode, cpos = read_u(bin, hdr_end, sz_int, le)
    local code_end = cpos + ncode * sz_ins
    if code_end - 1 > len then return nil end
    -- constants
    local nk, kpos = read_u(bin, code_end, sz_int, le)
    for _ = 1, nk do
      if kpos > len then return nil end
      local tag = sbyte(bin, kpos)
      kpos = kpos + 1
      if tag == 0 then
        -- nil
      elseif tag == 1 then
        kpos = kpos + 1
      elseif tag == 3 then
        kpos = kpos + sz_num
      elseif tag == 4 then
        kpos = skip_str(kpos)
        if not kpos then return nil end
      elseif tag == 9 and integral >= 2 and integral <= 8 then
        -- OpenWrt LNUM LUA_TINT constant
        kpos = kpos + integral
      else
        return nil
      end
      if kpos - 1 > len then return nil end
    end
    -- emit header + code + constants verbatim in one slice
    out[#out + 1] = ssub(bin, pos, kpos - 1)
    pos = kpos
    -- nested prototypes
    if pos + sz_int - 1 > len then return nil end
    local np, ppos = read_u(bin, pos, sz_int, le)
    out[#out + 1] = ssub(bin, pos, ppos - 1)
    pos = ppos
    for _ = 1, np do
      pos = walk(pos, false)
      if not pos then return nil end
    end
    -- skip lineinfo
    if pos + sz_int - 1 > len then return nil end
    local nline
    nline, pos = read_u(bin, pos, sz_int, le)
    pos = pos + nline * sz_int
    if pos - 1 > len then return nil end
    -- skip locvars
    if pos + sz_int - 1 > len then return nil end
    local nloc
    nloc, pos = read_u(bin, pos, sz_int, le)
    for _ = 1, nloc do
      pos = skip_str(pos)
      if not pos or pos + 2 * sz_int - 1 > len then return nil end
      pos = pos + 2 * sz_int
    end
    -- skip upvalues
    if pos + sz_int - 1 > len then return nil end
    local nup
    nup, pos = read_u(bin, pos, sz_int, le)
    for _ = 1, nup do
      pos = skip_str(pos)
      if not pos then return nil end
    end
    out[#out + 1] = z_int .. z_int .. z_int
    return pos
  end
  local fin = walk(13, true)
  if fin ~= len + 1 then return nil end
  return tconcat(out)
end

function M.strip_fn(fn)
  if type(fn) ~= "function" then return fn end
  local ok, bin = pcall(sdump, fn)
  if not ok or not bin then return fn end
  local stripped = M.strip_bytes(bin)
  if not stripped then return fn end
  local loaded = loadstring(stripped)
  return type(loaded) == "function" and loaded or fn
end

local installed = false
function M.install()
  if installed or os.getenv("LOOKOUT_KEEP_DEBUG") == "1" then return false end
  local base = package.loaders and package.loaders[2]
  if type(base) ~= "function" then return false end
  installed = true
  package.loaders[2] = function(name)
    local r = base(name)
    if type(r) == "function" then return M.strip_fn(r) end
    return r
  end
  return true
end

return M
