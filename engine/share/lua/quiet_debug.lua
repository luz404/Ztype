-- #71 坏例调试：候选来源标注。Original code, MIT.
-- 调试开关：在每个候选上标出它来自哪个词典 / 哪一步，方便看坏例。
--
-- 挂在 filters 链最后。宿主属性 quiet_debug = "on" 时才工作（宿主隐藏开关，见 docs/坏例调试.md）；
-- 没开时 tags_match 直接返回 false，librime 整个跳过这个过滤器，正常打字不多花时间。
-- 开着时只在 comment 末尾追加一个宿主专用标记，不改候选、排序和学习：
--   \x1EQTD1\t<来源代码>\t<来源中文>\x1F
-- 宿主（QTInputController）拿掉标记，在候选后面显示「来源中文」小标签，方便用户截图反馈。
--
-- 来源（M.source）：
--   learned   学过的词（用户词库 user_phrase）
--   sentence  主翻译器拼出来的整句；phrase 主翻译器词库整词
--   complete  末音节补全（#67、原生 completion）；abbrev 简拼拼凑（中间有只打了声母的段）；
--   abbrev_tail 只有最后一段是声母（ni'hao'm 你好吗、打字中途的 zhua'j）
--   typo      键盘纠错（quiet_spelling 的错拼派生）；phonetic 读音纠偏（quiet_phonetic）
--   english / english_fix / english_learned  英文词表 / 英文纠错 / #45 英文常用词
--   name 人名（#38）；emoji 表情（#42）；custom 自定义短语；tool v 模式工具；u u 模式；
--   taxonomy 生物分类名；punct 标点；other 其他
-- 认法和 quiet_correction_guard 一样：原生 Phrase / Sentence 的 code 用 quiet_phonetic 的 Memory
-- 解出正确音节，和 preedit 里打的分段逐个比。
local M = {}

local MARK = "\30QTD1"
local END = "\31"

M.LABELS = {
  learned = "学过", sentence = "整句", phrase = "词库", complete = "补全", abbrev = "简拼", abbrev_tail = "末简",
  typo = "纠错", phonetic = "读音", english = "英文", english_fix = "英纠", english_learned = "英常",
  name = "人名", emoji = "表情", custom = "短语", tool = "工具", u = "u模式", taxonomy = "分类",
  punct = "标点", other = "其他",
}

local function normalize(syllable)
  local s = syllable:gsub("ü", "v")
  s = s:gsub("^([jqxy])v", "%1u")
  s = s:gsub("^([nl])ue$", "%1ve")
  return s
end

-- 主翻译器候选：拼音逐段比对。返回 sentence / phrase / learned / complete / abbrev / typo，或 nil。
local function main_kind(candidate, genuine, memory, input_end)
  local dynamic = genuine:get_dynamic_type()
  local native
  if dynamic == "Phrase" then native = genuine:to_phrase()
  elseif dynamic == "Sentence" then native = genuine:to_sentence()
  else return nil end
  local base = genuine.type == "user_phrase" and "learned" or dynamic == "Sentence" and "sentence" or "phrase"
  if genuine.type == "completion" then base = "complete" end
  local preedit = genuine.preedit and genuine.preedit:gsub("ü", "v")
  if not memory or not native or not preedit or not preedit:match("^[a-z' ]+$") then return base end
  local ok, decoded = pcall(function() return memory:decode(native.code) end)
  if not ok or type(decoded) ~= "table" or #decoded == 0 then return base end
  local typed = {}
  for part in preedit:gmatch("[^' ]+") do typed[#typed + 1] = part end
  if #typed ~= #decoded then return base end
  local at_end = candidate._end >= input_end
  local typo, abbrev, abbrev_tail, completion = false, false, false, false
  for i = 1, #typed do
    local t, c = normalize(typed[i]), normalize(decoded[i])
    if t ~= c then
      local prefix = c:sub(1, #t) == t
      if prefix and (#t == 1 or t:match("^[zcs]h$")) then
        if i == #typed and at_end then abbrev_tail = true else abbrev = true end
      elseif prefix and at_end and i == #typed then completion = true
      else typo = true end
    end
  end
  if typo then return "typo" end
  if abbrev then return "abbrev" end
  if abbrev_tail then return "abbrev_tail" end
  if completion then return "complete" end
  return base
end

-- 来源代码。memory 可以是 nil（那就不细分纠错 / 简拼 / 补全）。
function M.source(candidate, memory, input_end)
  local genuine = candidate:get_genuine()
  local kind = genuine.type
  if kind == "phonetic" or kind == "phonetic_tail" or candidate.type == "phonetic" then return "phonetic" end
  if kind == "quiet_name" then return "name" end
  if kind == "quiet_emoji" then return "emoji" end
  if kind == "quiet_english_learned" then return "english_learned" end
  if kind == "english_correction" then return "english_fix" end
  if kind == "quiet_custom_exact" or kind == "quiet_custom_prefix" then return "custom" end
  if kind == "quiet_taxonomy" then return "taxonomy" end
  if kind == "quiet_u" then return "u" end
  if kind == "punct" then return "punct" end
  if kind:sub(1, 6) == "quiet_" then return "tool" end
  local ok, main = pcall(main_kind, candidate, genuine, memory, input_end)
  if ok and main then
    -- 英文词表（table_translator@quiet_english）也是 Phrase：按文字认。
    if candidate.text:match("^[%a][%a%s%.'%-]*$") then return "english" end
    return main
  end
  if candidate.text:match("^[%a][%a%s%.'%-]*$") then return "english" end
  return "other"
end

-- 原生分数：Phrase / Sentence 的 weight（对数，整句含语法模型）；别的候选没有。
function M.weight(candidate)
  local ok, weight = pcall(function()
    local genuine = candidate:get_genuine()
    local dynamic = genuine:get_dynamic_type()
    if dynamic == "Phrase" then return genuine:to_phrase().weight end
    if dynamic == "Sentence" then return genuine:to_sentence().weight end
    return nil
  end)
  if ok then return weight end
  return nil
end

function M.memory(env)
  local ok, memory = pcall(Memory, env.engine, env.engine.schema, "quiet_phonetic")
  return ok and memory or nil
end

function M.init(env)
  env.memory = nil
  env.memory_tried = false
end

function M.tags_match(segment, env)
  return env.engine.context:get_property("quiet_debug") == "on"
end

function M.func(translation, env)
  if not env.memory_tried then
    env.memory_tried = true
    env.memory = M.memory(env)
  end
  local input_end = #env.engine.context.input
  for candidate in translation:iter() do
    local ok, code = pcall(M.source, candidate, env.memory, input_end)
    code = ok and code or "other"
    candidate.comment = (candidate.comment or "") .. MARK .. "\t" .. code .. "\t" .. (M.LABELS[code] or code) .. END
    yield(candidate)
  end
end

return M
