-- #44 纠错提示：给「打的字母和正确拼音不一样」的候选在 comment 里写一个宿主专用标记。
-- Original code, MIT. 不改候选本身、排序和学习，只改 comment；最后一个过滤器。
--
-- 标记格式（宿主 QTPinyinCorrection 解析，绝不显示给用户）：
--   \x1EQTP1\t<start>\t<end>\t<打的分段>\t<正确音节>\t<flags>\x1F<原来的 comment>
-- 例：\x1EQTP1\t0\t6\tzhen'ji\tzheng'ji\t-\x1F（flags 见 acceptable）
-- start / end 是候选在原始输入里的字节位置；分段和音节都用 ' 隔开。
--
-- 正确音节：Memory(...):decode(Phrase/Sentence.code)。quiet_phonetic 词典和主词典的
-- 音节编号相同（scripts/generate_pinyin_corrections.py 保证），并且它不开用户词库，
-- 不会多开一个可写的用户库连接。
local M = {}

local MARK = "\30QTP1"
local END = "\31"

function M.init(env)
  local ok, memory = pcall(Memory, env.engine, env.engine.schema, "quiet_phonetic")
  env.memory = ok and memory or nil
end

local function split(text)
  local parts = {}
  for part in text:gmatch("[^' ]+") do parts[#parts + 1] = part end
  return parts
end

-- ü / v 当成一样；j q x y 后面的 u 和 v、n l 后面的 ue 和 ve 也一样（方案本来就这么认）。
local function normalize(syllable)
  local s = syllable:gsub("ü", "v")
  s = s:gsub("^([jqxy])v", "%1u")
  s = s:gsub("^([nl])ue$", "%1ve")
  return s
end

-- 主路才有简拼（只打声母：一个字母或 zh ch sh）和末尾补全；读音纠错（quiet_phonetic）
-- 只查完整音节，所以那一路「只打了开头」就是读音不同（例：zhen → zheng，前后鼻音）。
-- flags：a = 允许简拼，c = 最后一个音节允许补全。宿主 QTPinyinCorrection 用同一套规则。
local function acceptable(typed, correct, last, flags)
  typed, correct = normalize(typed), normalize(correct)
  if typed == correct then return true end
  if correct:sub(1, #typed) ~= typed then return false end
  if flags:find("a", 1, true) and (#typed == 1 or typed:match("^[zcs]h$")) then return true end
  return last and flags:find("c", 1, true) ~= nil
end

local function native_code(candidate)
  local genuine = candidate:get_genuine()
  local kind = genuine:get_dynamic_type()
  local native
  if kind == "Phrase" then native = genuine:to_phrase()
  elseif kind == "Sentence" then native = genuine:to_sentence()
  else return nil end
  if not native then return nil end
  return native.code, genuine
end

local function hint(candidate, env)
  local code, genuine = native_code(candidate)
  local preedit = genuine and genuine.preedit
  if not code or not preedit or preedit == "" then return nil end
  -- 只看纯字母拼音；带中文、数字、标点的（自定义短语、混合输入）不标。
  if not preedit:match("^[a-z' ]+$") then return nil end
  local ok, decoded = pcall(function() return env.memory:decode(code) end)
  if not ok or type(decoded) ~= "table" or #decoded == 0 then return nil end
  local typed = split(preedit)
  if #typed ~= #decoded then return nil end -- 对不上就不标
  local phonetic = genuine.type == "phonetic" or genuine.type == "phonetic_tail"
  local at_end = candidate._end >= #env.engine.context.input
  local flags = phonetic and "-" or (at_end and "ac" or "a")
  local corrected = false
  for i = 1, #typed do
    if not decoded[i]:match("^[a-zü]+$") then return nil end
    if not acceptable(typed[i], decoded[i], i == #typed, flags) then corrected = true end
  end
  if not corrected then return nil end
  return table.concat({MARK, tostring(candidate.start), tostring(candidate._end),
      table.concat(typed, "'"), table.concat(decoded, "'"), flags}, "\t") .. END
end

function M.func(translation, env)
  for candidate in translation:iter() do
    if env.memory then
      local ok, marker = pcall(hint, candidate, env)
      if ok and marker then candidate.comment = marker .. (candidate.comment or "") end
    end
    yield(candidate)
  end
end

return M
