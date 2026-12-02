-- V-mode editing is handled before selector so calculator digits/operators
-- remain input. Numeric custom codes are accepted only for explicitly defined
-- shortcuts, so normal pinyin number selection is preserved.
local M = {}
local function custom_prefix(value, env)
  local payload = env.engine.context:get_property("quiet_custom_codes") or ""
  if #payload > 330000 then return false end
  if env.codes_payload ~= payload then
    env.codes_payload, env.codes = payload, {}
    for code in payload:gmatch("[^\n]+") do
      if #env.codes >= 10000 then break end
      if #code <= 32 and code:match("^[a-z0-9]+$") then env.codes[#env.codes + 1] = code end
    end
  end
  for _, code in ipairs(env.codes) do
    if code:sub(1, #value) == value then return true end
  end
  return false
end
function M.func(key, env)
  local ctx = env.engine.context
  if not ctx:get_option("quiet_v_mode") or key:ctrl() or key:alt() or key:super() or key:release() then return 2 end
  local input = ctx.input
  local code = key.keycode
  if input:sub(1, 1) ~= "v" and code >= 48 and code <= 122 then
    local char = string.char(code)
    if char:match("^[a-z0-9]$") and ((char:match("%d") and custom_prefix(input .. char, env)) or
        (input:match("%d") and char:match("%a"))) then
      if #input < 32 then ctx:push_input(char) end
      return 1
    end
  end
  if input == "" and code == string.byte("v") then ctx:push_input("v"); return 1 end
  if input:sub(1, 1) ~= "v" then return 2 end
  if code >= 33 and code <= 126 then
    local char = string.char(code)
    local numeric = input == "v" or input:match("^v[%d%.%(+%-]") or input:match("^vcalc") or input:match("^vr")
    if char:match("%d") and not numeric then return 2 end
    if #input >= 160 then return 1 end
    ctx:push_input(char)
    return 1
  end
  return 2
end
return M
