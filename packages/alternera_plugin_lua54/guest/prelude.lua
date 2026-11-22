-- The Lua 5.4 step's API, run at the start of every call, after the
-- libraries open (`alt_setup`: the module is not pre-initialised, so
-- nothing is kept from one call to the next). The C glue (lua54_guest.c)
-- gives it its natives as `__` globals, which it takes and removes, and it
-- returns the glue's entry points: `run` and `failure`. Everything the API needs is held in
-- locals here, so a script that replaces `json.encode`, `pairs` or
-- `string.match` changes only its own results, never what the step
-- answers.
--
-- The API is Script's (the built-in Lua step's), so a script moves over
-- with few changes: req, res, vars, steps, input, context, err, outputs,
-- json, obj, arr, map, merge, blank, omit_blank, store, tenant, pipeline,
-- fail, now, uuid, time.add and random. Not here yet: xml, os, random.seed
-- and json.encode's options (the plugin's guide lists them).
--
-- `run` answers the reply frame as six values: status, flags, a, b, c and
-- outputs (alternera_guest.h).

local host, body_read, refused = __host, __body, __refused
local json_decode, json_encode, encoded_kind = __json_decode, __json_encode, __encoded_kind
local keys_of, set_shape, msgh = __keys, __shape, __msgh
local native_now, native_uuid, native_time_add = __now, __uuid, __time_add
local markers = __markers
__host, __body, __refused, __json_decode, __json_encode, __encoded_kind = nil, nil, nil, nil, nil, nil
__keys, __shape, __msgh, __now, __uuid, __time_add, __markers = nil, nil, nil, nil, nil, nil, nil

local null, omit, OBJECT, ARRAY, TYPED = markers.null, markers.omit, markers.object, markers.array, markers.typed
local type, select, error, rawget, rawset, rawequal, next, ipairs, pairs, tostring, tonumber =
  type, select, error, rawget, rawset, rawequal, next, ipairs, pairs, tostring, tonumber
local setmetatable, raw_getmetatable, xpcall, pcall = setmetatable, getmetatable, xpcall, pcall
local obj = obj
local s_find, s_match, s_lower, s_sub, s_format = string.find, string.match, string.lower, string.sub, string.format
local t_concat, t_pack, t_unpack = table.concat, table.pack, table.unpack
local math_type, math_floor, math_random = math.type, math.floor, math.random
local utf8_codes, utf8_char = utf8.codes, utf8.char

setmetatable(null, {__name = "json.null", __tostring = function() return "null" end})
setmetatable(omit, {__name = "omit_blank"})

-- A failure that is not a Lua error: fail(...) on purpose, or a host
-- call's error the script did not handle. A script can catch one with
-- pcall and read its type and message.
TYPED.__name = "error"
TYPED.__index = nil
TYPED.__tostring = function(e)
  local message = rawget(e, "message")
  if message == nil or message == "" then return tostring(rawget(e, "type")) end
  return tostring(rawget(e, "type")) .. ": " .. tostring(message)
end

-- A decoded or obj() object's metatable is its shape (its key order); a
-- script sees the marker, as on the built-in Lua step.
getmetatable = function(v)
  local mt = raw_getmetatable(v)
  if mt ~= nil and type(mt) == "table" and rawget(mt, "__keys") ~= nil then return OBJECT end
  return mt
end

-- Host calls -------------------------------------------------------------

-- The answer's values, or the error raised as a typed one (by the glue).
local function call(op, ...)
  return t_unpack(host(op, ...))
end

local function first(op, ...)
  local value = host(op, ...)[1]
  if rawequal(value, null) then return nil end
  return value
end

json = {
  null = null,
  object = OBJECT,
  array = ARRAY,
  decode = function(text, options)
    return json_decode(text, options)
  end,
  encode = function(...)
    local n = select("#", ...)
    if n == 0 then error("json.encode: expects a value", 2) end
    local value, options = ...
    if options ~= nil then
      error("json.encode: options are not available in Lua 5.4 yet; encode the value as it is", 2)
    end
    return json_encode(value)
  end,
}

store = {
  get = function(...) return first("store.get", ...) end,
  put = function(...) return call("store.put", ...) end,
  update = function(...) return call("store.update", ...) end,
  delete = function(...) return call("store.delete", ...) end,
  list = function(...) return call("store.list", ...) end,
}

tenant = {
  var = function(...) return first("tenant.var", ...) end,
  secret = function(...) return first("tenant.secret", ...) end,
}

local function text(v)
  if v == nil then return "" end
  return tostring(v)
end

fail = function(kind, message, status)
  local code = ""
  if math_type(status) == "integer" and status > 0 then
    code = tostring(status)
  elseif math_type(status) == "float" and status > 0 and status == math_floor(status) then
    code = tostring(math_floor(status))
  end
  error(setmetatable({kind = "fail", type = text(kind), message = text(message), status = code}, TYPED))
end

log = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
  host("log", t_concat(parts, " "))
end

-- Time and random ---------------------------------------------------------

now = function(format) return native_now(format) end
uuid = function() return native_uuid() end
time = {add = function(t, seconds) return native_time_add(t, seconds) end}

local function integer(v)
  if math_type(v) == "integer" then return v end
  if math_type(v) == "float" and v == math_floor(v) then return math_floor(v) end
  return nil
end

local ALPHANUMERIC = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
local MAX_RANDOM_STRING = 10000

random = {}

random.int = function(...)
  if select("#", ...) < 2 then error("random.int: expects min and max", 2) end
  local min, max = integer((select(1, ...))), integer((select(2, ...)))
  if min == nil or max == nil or min > max then
    error("random.int: expects two integers, min <= max", 2)
  end
  return math_random(min, max)
end

random.string = function(n, alphabet)
  local chars = {}
  if alphabet == nil then
    alphabet = ALPHANUMERIC
  elseif type(alphabet) ~= "string" or alphabet == "" then
    error("random.string: the alphabet must be non-empty text", 2)
  end
  for _, code in utf8_codes(alphabet) do chars[#chars + 1] = utf8_char(code) end
  local count = integer(n)
  if count == nil or count < 0 or count > MAX_RANDOM_STRING then
    error("random.string: the length must be an integer of 0.." .. MAX_RANDOM_STRING, 2)
  end
  local out = {}
  for i = 1, count do out[i] = chars[math_random(1, #chars)] end
  return t_concat(out)
end

random.pick = function(list)
  if type(list) ~= "table" or #list == 0 then
    error("random.pick: expects a non-empty array", 2)
  end
  return list[math_random(1, #list)]
end

-- Read-only views ----------------------------------------------------------

-- `steps` is what the earlier steps left, read only at every level: a view
-- whose metatable holds the table it shows (`__readonly`, which json.encode
-- writes in its place) and answers reads with views of what it holds, so
-- `pairs`, `ipairs`, `#` and indexing see the data while a write stops the
-- script. `next` sees an empty table.
local READ_ONLY = "steps is read only: it holds what the earlier steps left"
local shown_by = {} -- view -> the table it shows
local view_of = {}  -- table -> its view

local function view(data)
  if type(data) ~= "table" or rawequal(data, null) then return data end
  local existing = view_of[data]
  if existing ~= nil then return existing end
  local mt = raw_getmetatable(data)
  if mt ~= nil and rawget(mt, "__keys") ~= nil then mt = OBJECT end
  local v = setmetatable({}, {
    __readonly = data,
    __metatable = mt or false,
    __index = function(_, k) return view(data[k]) end,
    __newindex = function() error(READ_ONLY, 2) end,
    __len = function() return #data end,
    __pairs = function()
      local step, state = pairs(data)
      return function(_, k)
        local key, value = step(state, k)
        if key == nil then return nil end
        return key, view(value)
      end, nil, nil
    end,
  })
  shown_by[v] = data
  view_of[data] = v
  return v
end

-- The table a value shows when it is a view, else the value itself.
local function unview(v)
  if type(v) ~= "table" then return v end
  return shown_by[v] or v
end

-- Builders ----------------------------------------------------------------

local function whitespace(s) return s_find(s, "^[ \t\r\n\f\v]*$") ~= nil end

local function is_blank(v)
  if v == nil then return true end
  if type(v) == "string" then return whitespace(v) end
  return rawequal(v, null)
end

blank = function(v) return is_blank(v) end
omit_blank = function(v) if is_blank(v) then return omit end return v end

map = function(list, f)
  if type(list) ~= "table" or f == nil then error("map: expects a table and a function", 2) end
  local source = unview(list)
  local viewed = source ~= list
  local out, n, i = {}, 0, 1
  while true do
    local element = rawget(source, i)
    if element == nil then break end
    if viewed then element = view(element) end
    local value = f(element, i)
    if value ~= nil then
      n = n + 1
      out[n] = value
    end
    i = i + 1
  end
  return setmetatable(out, ARRAY)
end

-- A table's keys in its order: an object's recorded keys first, then the
-- rest as pairs walks them.
local function ordered_keys(t)
  local keys, seen = {}, {}
  local recorded = keys_of(t)
  if recorded ~= nil then
    for _, k in ipairs(recorded) do
      if rawget(t, k) ~= nil then
        keys[#keys + 1] = k
        seen[k] = true
      end
    end
  end
  for k in pairs(t) do
    if not seen[k] then keys[#keys + 1] = k end
  end
  return keys
end

local function is_object(v)
  v = unview(v)
  if type(v) ~= "table" or rawequal(v, null) then return false end
  local mt = raw_getmetatable(v)
  if mt == ARRAY then return false end
  if mt == OBJECT or (type(mt) == "table" and rawget(mt, "__keys") ~= nil) then return true end
  -- unmarked: an object unless its keys are exactly 1..n
  local count, max = 0, 0
  for k in next, v do
    count = count + 1
    if math_type(k) ~= "integer" or k < 1 then return true end
    if k > max then max = k end
  end
  return count == 0 or max ~= count
end

local merge_tables
merge_tables = function(tables)
  local order, values = {}, {}
  for _, given in ipairs(tables) do
    local t = unview(given)
    for _, k in ipairs(ordered_keys(t)) do
      local v = rawget(t, k)
      if t ~= given then v = view(v) end
      local existing = values[k]
      if existing ~= nil then
        if is_object(existing) and is_object(v) then v = merge_tables({existing, v}) end
        values[k] = v
      else
        order[#order + 1] = k
        values[k] = v
      end
    end
  end
  -- The order is recorded for string keys; any others follow them.
  local out, shaped = {}, {}
  for _, k in ipairs(order) do
    rawset(out, k, values[k])
    if type(k) == "string" then shaped[#shaped + 1] = k end
  end
  return set_shape(out, shaped)
end

merge = function(...)
  local tables = {}
  for i = 1, select("#", ...) do
    local t = select(i, ...)
    if t ~= nil then
      if type(t) ~= "table" or rawequal(t, null) then
        error("merge: every argument must be a table (or nil)", 2)
      end
      tables[#tables + 1] = t
    end
  end
  return merge_tables(tables)
end

-- The call's values ---------------------------------------------------------

local REQUEST, RESPONSE = 0, 1
local own_side, own_message, own_read

-- A message from the env: its body read from the host the first time the
-- script reads it (`body_size` null when the step holds none), so a
-- script that never reads it copies nothing.
local function message(m, which)
  if m == nil or rawequal(m, null) then return nil end
  local size = rawget(m, "body_size")
  rawset(m, "body_size", nil)
  if rawequal(rawget(m, "content_type"), null) then rawset(m, "content_type", nil) end
  if rawequal(rawget(m, "status"), null) then rawset(m, "status", nil) end
  if size == nil or rawequal(size, null) then return m end
  local shape = raw_getmetatable(m)
  setmetatable(m, {
    __name = "json.object",
    __keys = shape and rawget(shape, "__keys") or {},
    __index = function(t, k)
      if k ~= "body" then return nil end
      local body = body_read(which, size)
      rawset(t, "body", body)
      if which == own_side then own_read = body end
      return body
    end,
  })
  return m
end

-- The message the step's own body belongs to, as the script now has it.
local function own()
  if own_side == REQUEST then own_message = req else own_message = res end
end

pipeline = {
  -- The callee's result; req, res and vars are what it left, its body the
  -- step's own from then on.
  call = function(name, inputs)
    local answer = host("pipeline.call", name, inputs)
    local exchange = answer[2]
    if type(exchange) == "table" then
      local new_req, new_res, new_vars = rawget(exchange, "req"), rawget(exchange, "res"), rawget(exchange, "vars")
      own_read = nil
      if new_req ~= nil then req = message(new_req, REQUEST) end
      if new_res ~= nil then res = message(new_res, RESPONSE) end
      if new_vars ~= nil then vars = new_vars end
      own()
    end
    local result = answer[1]
    if rawequal(result, null) then return nil end
    return result
  end,
}

local function plain(v, default)
  if v == nil or rawequal(v, null) then return default end
  return v
end

local function install(env)
  own_side = env.own == "res" and RESPONSE or REQUEST
  own_read = nil
  req = message(env.req, REQUEST)
  res = message(env.res, RESPONSE)
  own()
  vars = plain(env.vars, obj())
  input = plain(env.input, obj())
  context = plain(env.context, obj())
  err = plain(env.err, nil)
  steps = view(plain(env.steps, obj()))
  outputs = obj()
end

-- The reply -----------------------------------------------------------------

local RETURNED, NOTHING, FAILED, SCRIPT_ERROR, INVALID_RESULT, HOST_ERROR = 0, 1, 2, 3, 5, 6
local VALUE_JSON, HAS_CONTENT_TYPE = 1, 2

local function kind(v)
  if rawequal(v, null) then return "json.null" end
  local t = type(v)
  if t == "table" then return "a table" end
  if t == "number" then return "a number" end
  if t == "boolean" then return "a boolean" end
  if t == "string" then return "a string" end
  return "a " .. t
end

-- The `outputs` object as JSON, "" for none; nil and why when it cannot be.
local function outputs_json()
  local value = rawget(_G, "outputs")
  if value == nil then return "" end
  if not is_object(value) then return nil, "outputs must be a table of names to values" end
  if next(unview(value)) == nil then return "" end
  local ok, json = pcall(json_encode, value)
  if not ok then return nil, "outputs: " .. tostring(json) end
  return json
end

-- Whether a content type names JSON: application/json, text/json or a
-- +json type, as the proxy's media types read it.
local function json_type(content_type)
  if type(content_type) ~= "string" then return false end
  local essence = s_match(content_type, "^%s*([^;%s]+)")
  if essence == nil then return false end
  essence = s_lower(essence)
  return essence == "application/json" or essence == "text/json" or s_sub(essence, -5) == "+json"
end

local function invalid(why, outputs)
  return INVALID_RESULT, 0, why, "", "", outputs or ""
end

local function finish(mode, n, value, content_type)
  local outputs, why = outputs_json()
  if outputs == nil then return invalid(why) end

  if mode == "value" then
    if value == nil then return NOTHING, 0, "", "", "", outputs end
    if n >= 2 and content_type ~= nil and type(content_type) ~= "string" then
      return invalid("the content type (the second value) must be a string or nil; got " .. kind(content_type), outputs)
    end
    if type(value) == "string" then return RETURNED, 0, value, "", "", outputs end
    local ok, json = pcall(json_encode, value)
    if not ok then return invalid("the returned value is not JSON: " .. tostring(json), outputs) end
    return RETURNED, VALUE_JSON, json, "", "", outputs
  end

  if value == nil then
    if content_type ~= nil then
      return invalid("a content type needs a body string: the script returned nil and a content type", outputs)
    end
    return NOTHING, 0, "", "", "", outputs
  end
  if type(value) ~= "string" then
    return invalid("script must return a string (use json.encode(...) for JSON) or nil; got " .. kind(value), outputs)
  end
  if content_type ~= nil and type(content_type) ~= "string" then
    return invalid("the content type (the second value) must be a string or nil; got " .. kind(content_type), outputs)
  end
  -- A body json.encode made, returned without a content type, is JSON,
  -- unless the message is already JSON or the body is the one it got.
  if content_type == nil and encoded_kind(value) == 1 and value ~= own_read then
    local current = own_message and rawget(own_message, "content_type")
    if not json_type(current) then content_type = "application/json" end
  end
  if content_type ~= nil then return RETURNED, HAS_CONTENT_TYPE, value, content_type, "", outputs end
  return RETURNED, 0, value, "", "", outputs
end

-- An error that ended the script: fail(...), a host call's error, a
-- refused allocation, or a Lua error (its message "line N: …" from the
-- glue's handler). "not enough memory" is the limit only when the
-- allocator refused something in this call (`refused()`): Lua raises a
-- script's own error("not enough memory") as a memory error too.
local function failure(e)
  local outputs = outputs_json() or ""
  if type(e) == "table" and raw_getmetatable(e) == TYPED then
    local what = rawget(e, "kind")
    if what == "fail" then
      return FAILED, 0, text(rawget(e, "type")), text(rawget(e, "message")), text(rawget(e, "status")), outputs
    end
    return HOST_ERROR, 0, text(rawget(e, "type")), text(rawget(e, "message")), "", outputs
  end
  if e == "not enough memory" then refused() end
  local message = type(e) == "string" and e or tostring(e)
  local line, rest = s_match(message, "^line (%d+): (.*)$")
  if line then return SCRIPT_ERROR, 0, rest, line, "", outputs end
  return SCRIPT_ERROR, 0, message, "", "", outputs
end

local function settle(mode, ok, ...)
  if not ok then return failure((...)) end
  return finish(mode, select("#", ...), ...)
end

return {
  -- chunk: the script compiled; env_json: the request frame's env.
  run = function(chunk, env_json)
    local env = json_decode(env_json)
    install(env)
    return settle(env.mode, xpcall(chunk, msgh))
  end,
  failure = failure,
}
