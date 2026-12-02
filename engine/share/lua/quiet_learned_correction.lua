-- #57 记住我改过的错。Original code, MIT.
-- 宿主属性 quiet_learned_corrections：每行 <打错的拼音（去掉 ' 和空格）>\t<当时选的词>\n。
-- 整串输入对上一条记录时，把这个词（覆盖整串输入的同一个原生候选）排到第一；
-- 别的候选按原顺序跟在后面。不复制候选，选择和学习照旧。
-- 放在 quiet_core_zone 之后（用户亲手改过的错不用再选 3 次），quiet_rules 之前
-- （明确的置顶 / 隐藏规则仍然最优先）。只看前 LOOKAHEAD 个，找不到就原样输出。
local M = {}
local MAX_BYTES = 131072
local MAX_RECORDS = 1024
local LOOKAHEAD = 256

local cached_raw = nil
local cached = {}

local function parse(raw)
  if raw == cached_raw then return cached end
  local entries = {}
  if #raw <= MAX_BYTES then
    local records = 0
    for line in raw:gmatch("([^\n]*)\n") do
      local input, text = line:match("^([^\t]+)\t([^\t]+)$")
      if input then
        records = records + 1
        if records > MAX_RECORDS then break end
        entries[input] = text
      end
    end
  end
  cached_raw, cached = raw, entries
  return entries
end

function M.func(translation, env)
  local context = env.engine.context
  local input = context.input
  local key = (input:lower():gsub("[' ]", ""))
  local wanted = parse(context:get_property("quiet_learned_corrections") or "")[key]
  if not wanted then
    for candidate in translation:iter() do yield(candidate) end
    return
  end
  local buffer = {}
  local done = false
  for candidate in translation:iter() do
    if done then
      yield(candidate)
    elseif candidate.text == wanted and candidate.start == 0 and candidate._end == #input then
      yield(candidate)
      for _, other in ipairs(buffer) do yield(other) end
      buffer, done = {}, true
    else
      buffer[#buffer + 1] = candidate
      if #buffer >= LOOKAHEAD then
        for _, other in ipairs(buffer) do yield(other) end
        buffer, done = {}, true
      end
    end
  end
  for _, other in ipairs(buffer) do yield(other) end
end

return M
