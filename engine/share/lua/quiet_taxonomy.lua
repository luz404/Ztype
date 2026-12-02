-- #40 生物分类名（××属、××科），默认关。Original code, MIT.
-- 设置里勾选「收录生物分类名」后，宿主把选项 quiet_taxonomy 设为真，才查这张独立的表。
-- 关着时不查表、不出候选。只出和整个输入对上的整词；复制成普通候选（不带编码），
-- 所以不学习、不改主词库词频，也不会被 #44 纠错提示误标（它只看 Phrase / Sentence）。
local M = {}
local MAX_RESULTS = 6

function M.init(env)
  env.translator = Component.Translator(env.engine, "", "script_translator@quiet_taxonomy")
end

function M.func(input, segment, env)
  if not env.engine.context:get_option("quiet_taxonomy") then return end
  if #input < 4 or not input:match("^[a-z' ]+$") then return end
  local translation = env.translator:query(input, segment)
  if not translation then return end
  local count = 0
  for native in translation:iter() do
    if native.start == segment.start and native._end == segment._end then
      local candidate = Candidate("quiet_taxonomy", native.start, native._end, native.text, "")
      -- 低于主词库的整词、高于只覆盖一部分输入的候选。
      candidate.quality = -1.0
      yield(candidate)
      count = count + 1
      if count >= MAX_RESULTS then break end
    end
  end
end

return M
