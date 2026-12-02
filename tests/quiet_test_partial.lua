-- Test-only filter for tests/run_ranking.sh (never shipped in engine/share). Original code, MIT.
-- With host property quiet_test_partial_first=1 it moves the first candidate that covers only
-- part of the segment to the front, to simulate an upstream filter ranking wrongly (#68 guard).
local M = {}
function M.func(translation, env)
  local context = env.engine.context
  local segment = context.composition and context.composition:back()
  if context:get_property("quiet_test_partial_first") ~= "1" or not segment then
    for candidate in translation:iter() do yield(candidate) end
    return
  end
  local buffer, moved = {}, false
  for candidate in translation:iter() do
    if not moved and candidate._end < segment._end then
      yield(candidate)
      for _, other in ipairs(buffer) do yield(other) end
      buffer, moved = {}, true
    elseif moved then
      yield(candidate)
    else
      buffer[#buffer + 1] = candidate
      if #buffer >= 64 then
        for _, other in ipairs(buffer) do yield(other) end
        buffer, moved = {}, true
      end
    end
  end
  for _, other in ipairs(buffer) do yield(other) end
end
return M
