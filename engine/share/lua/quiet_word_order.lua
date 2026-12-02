-- #76 个人词序给整句加分。Original code, MIT.
--
-- 数据：不另存，用 #65 联想记下的「词 → 下一个词」（quiet_association.lua，键 u:整段 / t:末两字，
-- 有上限、按天衰减；上屏的整句也拆成相邻的词记进去）。个人词对只来自用户自己的上屏。
-- 打分：只看覆盖整串输入的原生整句（librime 的 Sentence，带组成它的词条 entrys），两两和原首选比：
--   一条整句对另一条的分数 = Σ 相邻两个词的 pair_score（2×整段 + 末两字，单个边界封顶 CAP），
--   只算「区分得开」的词对：两个词连起来的字在另一条里也有（两条都有的「这个」「看看」）就不算——
--   否则切得碎的错句（这/个/经典）边界多、白捡常见词对的分；
--   + 上文（宿主属性 quiet_neural_context 的最后两个字）接第一个词（两条第一个词一样时不算）。
-- 挑战者只看第二条整句（MAX_RANK，评测里放宽到第 3～9 条只多改坏、不多改对）：它的分数达到 MIN_SCORE、
-- 并且比原首选（对它）的分数高出 MARGIN，就提到第一，其余照原顺序。
-- 放在 quiet_neural 之后、quiet_rank 之前：最近选择、#48 金刚区、#57 纠错记忆、置顶 / 隐藏规则照旧优先。
--
-- 宿主属性：
--   quiet_word_order     "on" 才工作（默认值见 docs/技术评估/76-77-个人词序和光标前上文.md）
--   quiet_association    "on" / "learn" = 学习开着、不是安全输入 / 终端（同 #65）；"off" 时不工作
--   quiet_pause_learning "1" 时不工作
--   quiet_word_order_min / quiet_word_order_margin  覆盖门槛（只给评测、测试用）
--   quiet_word_order_debug 非空：把这次的决定写进 quiet_word_order_last（测试、评测用；"2" 再带上每条的切分）
local association = require("quiet_association")
local M = {}

local MIN_SCORE = 3      -- = 这对词以前上屏过 1 次（整段 2 + 末两字 1）
local MARGIN = 1
local CAP = 6            -- 单个词边界最多算到「上屏过 2 次」，免得一对高频词压过整句
local LOOKAHEAD = 24
local MAX_RANK = 2       -- 只让第二条整句和原首选比

local function debug(context, value)
  if context:get_property("quiet_word_order_debug") ~= "" then context:set_property("quiet_word_order_last", value) end
end

local function words_of(candidate)
  local sentence = association.sentence_of(candidate)
  local entrys = sentence and sentence.entrys
  if not entrys or #entrys < 2 then return nil end
  local words = {}
  for _, entry in ipairs(entrys) do words[#words + 1] = entry.text end
  if table.concat(words) ~= candidate.text then return nil end
  return words
end

-- words 这条整句对 other（另一条整句的文字）的分数。
local function score(s, words, left, day, other)
  local total = 0
  local tail = left
  if utf8.len(left) >= 2 and other:sub(1, #words[1]) ~= words[1] then
    total = total + math.min(CAP, association.pair_score(s, nil, left, words[1], day))
  end
  for i = 1, #words - 1 do
    tail = association.sub_chars(tail .. words[i], -2, -1)
    if association.is_han_text(words[i]) and association.is_han_text(words[i + 1]) and
        not other:find(words[i] .. words[i + 1], 1, true) then
      total = total + math.min(CAP, association.pair_score(s, words[i], tail, words[i + 1], day))
    end
  end
  return total
end

-- 上文最后两个字（必须是汉字，否则不算）。
local function left_context(context)
  local text = context:get_property("quiet_neural_context") or ""
  if text == "" then return "" end
  local ok, tail = pcall(association.sub_chars, text, -2, -1)
  if ok and association.is_han_text(tail) then return tail end
  return ""
end

local function active(env, context)
  if context:get_property("quiet_word_order") ~= "on" then return false end
  local mode = context:get_property("quiet_association")
  if mode ~= "on" and mode ~= "learn" then return false end
  if context:get_property("quiet_pause_learning") == "1" then return false end
  return env.engine.schema.config:get_bool("translator/enable_user_dict") ~= false
end

function M.func(translation, env)
  local context = env.engine.context
  if not active(env, context) then
    for candidate in translation:iter() do yield(candidate) end
    return
  end
  local min_score = tonumber(context:get_property("quiet_word_order_min")) or MIN_SCORE
  local margin = tonumber(context:get_property("quiet_word_order_margin")) or MARGIN
  local s = association.shared_store()
  local day = association.today(s.clock)
  local left = left_context(context)
  local input_length = #context.input

  local buffered, pool = {}, {}
  local eligible, done = true, false

  local function decide()
    local choice, reason = nil, "gate"
    if eligible and #pool >= 2 then
      local first_text = table.concat(pool[1][2])
      local list, best, best_gain = {}, nil, -math.huge
      for i = 2, math.min(#pool, MAX_RANK) do
        local mine = score(s, pool[i][2], left, day, first_text)
        local theirs = score(s, pool[1][2], left, day, table.concat(pool[i][2]))
        list[#list + 1] = string.format("%.1f:%.1f", mine, theirs)
        if context:get_property("quiet_word_order_debug") == "2" then list[#list] = list[#list] .. "=" .. table.concat(pool[i][2], "/") end
        if mine >= min_score and mine - theirs >= margin and mine - theirs > best_gain then best, best_gain = i, mine - theirs end
      end
      local all = table.concat(list, ",")
      if best then
        choice = pool[best][1]
        reason = string.format("moved %d ", best) .. all
      else
        reason = "kept " .. all
      end
    elseif eligible then reason = "pool" end
    debug(context, reason)
    if choice then yield(buffered[choice]) end
    for index, candidate in ipairs(buffered) do
      if index ~= choice then yield(candidate) end
    end
    done = true
  end

  for candidate in translation:iter() do
    if done then
      yield(candidate)
    else
      buffered[#buffered + 1] = candidate
      local whole = candidate.start == 0 and candidate._end == input_length
      local words = whole and candidate.type == "sentence" and words_of(candidate) or nil
      if #buffered == 1 then
        eligible = words ~= nil
        if words then pool[1] = {1, words} end
      elseif words then
        pool[#pool + 1] = {#buffered, words}
      end
      if not eligible or #buffered >= LOOKAHEAD or #pool >= MAX_RANK then decide() end
    end
  end
  if not done then decide() end
end

return M
