-- Explicit per-spelling candidate rules. Original implementation, MIT.
-- Candidate identities and native learning survive sorting/filtering.
local M = {}
function M.init(env)
  env.serialized = nil
  env.connection = env.engine.context.property_update_notifier:connect(function(ctx, name)
    if name == "quiet_candidate_rules" then ctx:refresh_non_confirmed_composition() end
  end)
end
function M.fini(env)
  if env.connection then env.connection:disconnect() end
end
function M.func(translation, env)
  local ctx = env.engine.context
  local raw = ctx:get_property("quiet_candidate_rules") or ""
  if env.serialized ~= raw then
    env.serialized = raw
    env.rules = {}
    if #raw <= 1048576 then
      local count = 0
      for input, text, action in raw:gmatch("([^\t\n]+)\t([^\t\n]+)\t([^\t\n]+)\n") do
        count = count + 1
        if count > 2000 then break end
        env.rules[input] = env.rules[input] or {}
        env.rules[input][text] = action
      end
    end
  end
  local rules = env.rules[ctx.input]
  if not rules then for c in translation:iter() do yield(c) end; return end
  local buffer, pinned, count = {}, {}, 0
  local flushed = false
  local function flush()
    for _, c in ipairs(pinned) do yield(c) end
    for _, c in ipairs(buffer) do yield(c) end
    flushed = true
  end
  for c in translation:iter() do
    local action = rules[c.text]
    if action ~= "hide" then
      if flushed then yield(c)
      elseif action == "pin" and c.start == 0 and c._end == #ctx.input then pinned[#pinned+1] = c
      else buffer[#buffer+1] = c end
    end
    count = count + 1
    if not flushed and count >= 512 then flush() end
  end
  if not flushed then flush() end
end
return M
