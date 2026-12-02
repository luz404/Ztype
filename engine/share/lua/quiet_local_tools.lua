-- Native candidate bridge for explicit local tools/custom phrases. Original MIT.
-- The host supplies current values; this module never reads files/clipboard.
local M = {}
local MAX_PAYLOAD = 65536
local MAX_CANDIDATES = 128 -- #43: v1–v9 symbol groups (v2 has 102)
local allowed = {date=true, number=true, symbol=true, face=true, clipboard=true,
                 calculator=true, custom_exact=true, custom_prefix=true}

local function unhex(value, limit)
  if #value > limit * 2 or #value % 2 ~= 0 or value:find("[^0-9a-f]") then return nil end
  local decoded = value:gsub("..", function(byte) return string.char(tonumber(byte, 16)) end)
  if decoded:find("\0", 1, true) or not utf8.len(decoded) then return nil end
  return decoded
end

function M.init(env)
  env.connection = env.engine.context.property_update_notifier:connect(function(ctx, name)
    if name == "quiet_local_tools" then ctx:refresh_non_confirmed_composition() end
  end)
end
function M.fini(env)
  if env.connection then env.connection:disconnect() end
end
function M.func(input, segment, env)
  local context = env.engine.context
  if segment.start ~= 0 or segment._end ~= #context.input or input ~= context.input then return end
  local payload = context:get_property("quiet_local_tools") or ""
  if #payload == 0 or #payload > MAX_PAYLOAD then return end
  local encoded_input, offset = payload:match("^QTL1\t([0-9a-f]+)\n()")
  if not encoded_input or unhex(encoded_input, 640) ~= input then return end
  local records, count = {}, 0
  -- Parse all records before yielding. A partial/corrupt payload must not emit
  -- a misleading prefix of what the host intended to display.
  while offset <= #payload do
    local ending = payload:find("\n", offset, true)
    if not ending then return end
    local line = payload:sub(offset, ending - 1)
    local kind, priority, text_hex, comment_hex = line:match("^([a-z_]+)\t(%d+)\t([0-9a-f]+)\t([0-9a-f]*)$")
    if not kind or not allowed[kind] then return end
    priority = tonumber(priority)
    if not priority or priority > 1000000 then return end
    local text, comment = unhex(text_hex, 8192), unhex(comment_hex, 512)
    if not text or not comment then return end
    count = count + 1
    if count > MAX_CANDIDATES then return end
    records[count] = {kind=kind, priority=priority, text=text, comment=comment}
    offset = ending + 1
  end
  for index, record in ipairs(records) do
    local candidate = Candidate("quiet_" .. record.kind, segment.start, segment._end, record.text, record.comment)
    -- Exact user-defined phrases are explicit overrides. Prefix expansions are
    -- lower priority than most exact Chinese words; tools occupy the V namespace.
    if record.kind == "custom_exact" then candidate.quality = 1000 + record.priority / 1000000
    elseif record.kind == "custom_prefix" then candidate.quality = -10 + record.priority / 1000000
    else candidate.quality = 2000 - index / 1000 end
    yield(candidate)
  end
end

return M
