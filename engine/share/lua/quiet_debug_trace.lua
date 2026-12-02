-- #71 坏例调试：每个过滤器之后的排序快照。Original code, MIT.
-- 后处理链每一步之后存一次候选快照，看是哪个过滤器把排序改坏的。
--
-- 正式方案里不挂它。坏例调试工具 tools/debug/candidate_trace 在自己的临时 share 副本里，
-- 把 lua_filter@*quiet_debug_trace@<步骤名> 插在 filters 链的开头和每个过滤器后面；
-- 宿主属性 quiet_debug_trace = "1" 时才记（tags_match），记的是这一步输出的前
-- quiet_debug_depth（默认 24）个候选，写进属性 quiet_debug_step_<步骤名>，一行一个候选：
--   序号 \t 文字 \t type \t 原生 type \t 动态类型 \t quality \t 原生分数 \t 来源 \t preedit \t start \t end \t comment
-- 只缓冲这么多个，后面的原样放行；不复制候选。
local debug = require("quiet_debug")
local M = {}

local function clean(text)
  if not text then return "" end
  text = text:gsub("\30QT[^\31]*\31", ""):gsub("[\t\n]", " ")
  return text
end

local function number(value)
  if value == nil then return "" end
  return string.format("%.4f", value)
end

function M.init(env)
  env.memory = nil
  env.memory_tried = false
end

function M.tags_match(segment, env)
  return env.engine.context:get_property("quiet_debug_trace") == "1"
end

function M.func(translation, env)
  local context = env.engine.context
  if not env.memory_tried then
    env.memory_tried = true
    env.memory = debug.memory(env)
  end
  local depth = tonumber(context:get_property("quiet_debug_depth")) or 24
  local input_end = #context.input
  local buffered, lines = {}, {}
  local next_candidate, state = translation:iter()
  while #buffered < depth do
    local candidate = next_candidate(state)
    if not candidate then break end
    buffered[#buffered + 1] = candidate
    local genuine = candidate:get_genuine()
    local ok, source = pcall(debug.source, candidate, env.memory, input_end)
    lines[#lines + 1] = table.concat({
      tostring(#buffered), clean(candidate.text), candidate.type, genuine.type, genuine:get_dynamic_type(),
      number(candidate.quality), number(debug.weight(candidate)), ok and source or "other",
      clean(candidate.preedit), tostring(candidate.start), tostring(candidate._end), clean(candidate.comment),
    }, "\t")
  end
  context:set_property("quiet_debug_step_" .. env.name_space, table.concat(lines, "\n"))
  for _, candidate in ipairs(buffered) do yield(candidate) end
  for candidate in next_candidate, state do yield(candidate) end
end

return M
