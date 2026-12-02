-- Tag only text already admitted by the explicit-shortcut processor. A
-- recognizer regexp would greedily swallow ordinary numeric candidate keys.
local M = {}
function M.func(segmentation, env)
  local input = env.engine.context.input
  local is_v = input:sub(1, 1) == "v" and #input <= 160
  local custom = #input <= 32 and input:match("^[a-z0-9]+$") and input:match("%d")
  -- #43: u + letters is u mode AND still English / mixed (user, upan). Keep the abc tag and let
  -- the later segmentors run; abc_segmentor merges its tag into this same whole-input segment.
  if not is_v and #input <= 40 and input:match("^u[a-z]*$") and segmentation:get_current_start_position() == 0 then
    local segment = Segment(0, #input)
    segment.tags = Set({"abc", "quiet_u"})
    segmentation:add_segment(segment)
    return true
  end
  if not is_v and not custom then return true end
  if segmentation:get_current_start_position() ~= 0 then return true end
  local segment = Segment(0, #input)
  segment.tags = Set({is_v and "quiet_tools" or "quiet_custom"})
  segmentation:add_segment(segment)
  return false
end
return M
