-- #48 金刚区 + #94 学过的词按热度排：每个输入的前 4 位先给常用字词。Original code, MIT.
--
-- 用户定（12-02，#94）：「照微信改」，取代 11-05 的「学过的字词要选够 3 次才能挤进前 4」。现在：
--   * 学过的词「热」（宿主热度账本 quiet_learned_heat：热度 = Σ e^(−距每次选 / 1 天) > 0.9，或距上次
--     < 0.75 天 × (1 + ln 次数)：选 1 次热 18 小时、3 次 1.6 天；几秒内连选当下打折，要连选 2 次才第 1）：照原顺序（最近选择、librime 用户词能排第 1），只排在比它更热的核心词后面；
--   * 冷了：排在前 (名次 − 1) 个核心词后面，名次 = 第 2～4，按距上次几天和次数算（quiet_learned_heat.cold_place，
--     30 天封顶，7 天以后次数多的少掉几名），不会比它自己的静态名次更靠后；
--   * 账本里没有的（升级前学的、只进了 librime 的：导入、粘贴、分字、整句里顺带学的）和 #45 英文常用词：照 #48，
--     选够 3 次才进前 4，排在次数不比它少的核心词后面；不够时最多第 5。升级当天排序不变，选过一次以后才按热度。
-- 只在前 4 本来就是「高频词」时管：lingshijie 这种长串静态前几位是拼凑的（令世界、零食界），学到的词照最近选择
-- 一直排第 1（人名、自造词选 1 次一直第 1，最近选择 365 天才删）。只往后挪，不往前提。
--
-- 「高频词」（核心词）：不受学习影响的首屏前 4 个候选里，满足下面三条的。
-- 首屏前 4 = 不开用户词库的同一部词典（schema 的 quiet_static 段）查这一段拼音的
-- 结果，再按 quiet_phonetic_merge 的规则插进没学过的读音纠偏候选（bang 的 半 办 般）。
--   * 真词条（Phrase），不是拼出来的整句（Sentence）、人名或其他 Lua 候选；
--   * 覆盖整段拼音（不是只管前半段的部分候选）；
--   * 静态权重 >= HIGH_WEIGHT。权重是 ln(雾凇词频) - 18.42；-8.5 约等于词频 20,400，
--     正好是单字里第 3,000 个常用字的词频（第 3,000 字 20,550），base 词库里约前
--     45,000 个词。高频 3000 词每个都在自己拼音的静态前 4 而且够线（3000/3000）；
--     随机拼 3 个常用音节的 500 串，一个核心词都没有（500/500 不保护）。拼凑出来的
--     「令世界」(5,210 → -9.86)、「被禁」(13,400 → -8.94)不够线。数据见 docs/技术评估/48-高频字词金刚区.md。
-- 核心词一个都没有就不保护（原样输出）。
--
-- 「学过的」：不是核心词，而且是下面任一来源：Rime 用户词库的 user_phrase（commit_count）、quiet_phonetic 学过的
-- 读音纠偏候选（quality >= 100.5）、宿主「最近选择」、#45 英文常用词、宿主热度账本（同一串字母、覆盖整段）。
-- 次数取各来源最大的（只用来算冷了以后的名次和英文词的门槛）。核心词自己学过的同样按热 / 冷排（热的只排在更热的
-- 核心词后面）。冷了的名次不会比它自己的静态名次更靠后（学过的「知道」冷了也还是第 1、「是 时 事」的「事」不出第 3）。
-- 只看前 LOOKAHEAD 个，不丢候选、不复制候选（原生对象原样传下去，选择和学习不变）。
--
-- 省事：首屏前 4 个里没有学过的候选时直接原样输出，不查静态词典。
-- 放在 quiet_rank、quiet_english_learned 之后（它们会把最近选择、英文词提前），
-- quiet_rules 之前（用户明确的置顶 / 隐藏规则仍然最优先），
-- quiet_correction_hint 仍是最后一个。
-- 宿主属性 quiet_ranking_off 含 94：退回 #48 的「选够 3 次」（只给测试、评测做对照）。
local recent_choices = require("quiet_recent_choices")
local learned_heat = require("quiet_learned_heat")
local frequencies = require("quiet_character_frequencies")

local M = {}
local ZONE = 4
local MIN_COUNT = 3
local HIGH_WEIGHT = -8.5
local LOOKAHEAD = 64
local STATIC_INITIAL_LOOKAHEAD = 256
local ALTERNATIVE_SCAN = 16
local MAX_ENGLISH_BYTES = 131072

M.ZONE, M.MIN_COUNT, M.HIGH_WEIGHT = ZONE, MIN_COUNT, HIGH_WEIGHT

function M.init(env)
  local ok, translator = pcall(Component.Translator, env.engine, "", "script_translator@quiet_static")
  env.static = ok and translator or nil
  env.english_serialized = nil
  env.english = {}
end

function M.fini(env)
  env.static = nil
end

local function english_counts(env, raw)
  if raw == env.english_serialized then return env.english end
  env.english_serialized = raw
  env.english = {}
  if #raw > MAX_ENGLISH_BYTES then return env.english end
  for key, count in raw:gmatch("W\t([^\t\n]+)\t[^\t\n]+\t(%d+)[^\n]*\n") do
    env.english[key] = tonumber(count) or 0
  end
  return env.english
end

local function is_han_character(text)
  if utf8.len(text) ~= 1 then return false end
  local code = utf8.codepoint(text)
  return (code >= 0x3400 and code <= 0x4DBF) or
         (code >= 0x4E00 and code <= 0x9FFF) or
         (code >= 0x20000 and code <= 0x323AF)
end

local function commit_count(candidate)
  local ok, count = pcall(function()
    local genuine = candidate:get_genuine()
    if genuine:get_dynamic_type() ~= "Phrase" then return 0 end
    return genuine:to_phrase().entry.commit_count
  end)
  return ok and tonumber(count) or 0
end

-- nil: not learned. Otherwise the highest pick count any source knows.
local function learned_count(candidate, state)
  local count = nil
  local genuine = candidate:get_genuine()
  if genuine.type == "user_phrase" or (candidate.type == "phonetic" and candidate.quality >= 100.5) then
    count = commit_count(candidate)
  elseif candidate.type == "quiet_english_learned" then
    count = state.english[candidate.text:lower():gsub(" ", "")] or 0
  end
  local recent = state.recent
  if recent and recent_choices.matches(recent, candidate) and candidate.start == state.start and
      candidate._end == state.finish then
    count = math.max(count or 0, recent.count)
  end
  return count
end

local function phrase_weight(candidate)
  local ok, weight = pcall(function()
    local genuine = candidate:get_genuine()
    if genuine:get_dynamic_type() ~= "Phrase" then return nil end
    return genuine:to_phrase().weight
  end)
  return ok and weight or nil
end

-- Static (learning-free) first four of this segment → set of core texts.
-- main route: the quiet_static query. Reading alternatives (quiet_phonetic,
-- not learned) come from the live stream: they do not depend on learning.
-- Their places follow quiet_phonetic_merge: the first main candidate stays
-- first; an alternative goes in front of a complete main word whose weight is
-- not higher than its own; a partial / sentence main candidate releases them.
local function core_texts(env, context, segment, alternatives)
  local input = context.input:sub(segment.start + 1, segment._end)
  local ok, translation = pcall(function() return env.static:query(input, segment) end)
  if not ok or not translation then return {}, 0 end
  -- A lone consonant is ordered by character frequency in quiet_rank; mirror it.
  local initial = context.input:match("^[bpmfdtnlgkhjqxrzcsyw]$") ~= nil
  local list = {}
  for candidate in translation:iter() do
    list[#list + 1] = candidate
    if #list >= (initial and STATIC_INITIAL_LOOKAHEAD or ZONE) then break end
  end
  if initial then
    for index, candidate in ipairs(list) do
      local complete = candidate._end == segment._end
      list[index] = {candidate = candidate, index = index,
        frequency = complete and is_han_character(candidate.text) and (frequencies[candidate.text] or 0) or -1}
    end
    table.sort(list, function(a, b)
      if a.frequency ~= b.frequency then return a.frequency > b.frequency end
      return a.index < b.index
    end)
    for index, entry in ipairs(list) do list[index] = entry.candidate end
  end
  local top = {}
  local next_alternative = 1
  local function add(text, weight, full)
    if #top < ZONE then top[#top + 1] = {text = text, weight = weight, full = full} end
  end
  for index, candidate in ipairs(list) do
    if #top >= ZONE then break end
    local weight = phrase_weight(candidate)
    local full = candidate.start == segment.start and candidate._end == segment._end
    if index > 1 then
      while next_alternative <= #alternatives and #top < ZONE and
          (weight == nil or not full or alternatives[next_alternative].weight >= weight) do
        local alternative = alternatives[next_alternative]
        add(alternative.text, alternative.weight, true)
        next_alternative = next_alternative + 1
      end
    end
    add(candidate.text, weight, full)
  end
  while next_alternative <= #alternatives and #top < ZONE do
    add(alternatives[next_alternative].text, alternatives[next_alternative].weight, true)
    next_alternative = next_alternative + 1
  end
  -- places: text → static place (1-4) of every complete candidate there;
  -- core: the same for the common words only.
  local core, places, count = {}, {}, 0
  for place, item in ipairs(top) do
    if item.full and not places[item.text] then
      places[item.text] = place
      if item.weight and item.weight >= HIGH_WEIGHT then
        core[item.text] = place
        count = count + 1
      end
    end
  end
  return core, count, places
end

-- #94: this candidate's heat record (same letters, covering the whole segment), or nil.
local function heat_of(candidate, state)
  if not state.heat or candidate.start ~= state.start or candidate._end ~= state.finish then return nil end
  return state.heat[candidate.text]
end

-- nil: not learned. Otherwise {count = highest pick count any source knows, heat = record | nil,
-- english = true for #45 words}.
local function learned_info(candidate, state)
  local count = learned_count(candidate, state)
  local heat = heat_of(candidate, state)
  if count == nil and heat == nil then return nil end
  if heat then count = math.max(count or 0, heat.count) end
  return {count = count or 0, heat = heat, english = candidate.type == "quiet_english_learned"}
end

function M.func(translation, env)
  local context = env.engine.context
  local segment = context.composition and context.composition:back()
  local next_candidate, iter_state = translation:iter()
  if not env.static or not segment then
    for candidate in next_candidate, iter_state do yield(candidate) end
    return
  end
  local key = context.input:lower():gsub("[' ]", "")
  -- 宿主属性 quiet_ranking_off 含 94：退回 #48 的「选够 3 次」（测试、评测对照用）。
  local legacy = (context:get_property("quiet_ranking_off") or ""):find("94", 1, true) ~= nil
  local state = {
    recent = recent_choices.record(context:get_property("quiet_recent_choices") or "", key),
    english = english_counts(env, context:get_property("quiet_english_learned") or ""),
    heat = not legacy and learned_heat.for_letters(context:get_property("quiet_learned_heat") or "", key,
        context:get_property("quiet_learned_now"), context:get_property("quiet_heat_extend")) or nil,
    start = segment.start,
    finish = segment._end,
  }

  -- Cheap check first: no learned word on the first four places.
  local head = {}
  local suspect = false
  while #head < ZONE do
    local candidate = next_candidate(iter_state)
    if not candidate then break end
    head[#head + 1] = candidate
    if learned_info(candidate, state) then suspect = true end
  end
  local core, core_count, places = {}, 0, {}
  if suspect then
    -- Static reading alternatives are released by quiet_phonetic_merge within
    -- the first few places; look a little further to collect them.
    while #head < ALTERNATIVE_SCAN do
      local candidate = next_candidate(iter_state)
      if not candidate then break end
      head[#head + 1] = candidate
    end
    local alternatives = {}
    for _, candidate in ipairs(head) do
      local weight = candidate.type == "phonetic" and candidate.quality < 100.5 and phrase_weight(candidate)
      if weight then alternatives[#alternatives + 1] = {text = candidate.text, weight = weight} end
    end
    table.sort(alternatives, function(a, b) return a.weight > b.weight end)
    core, core_count, places = core_texts(env, context, segment, alternatives)
  end
  if core_count == 0 then
    for _, candidate in ipairs(head) do yield(candidate) end
    for candidate in next_candidate, iter_state do yield(candidate) end
    return
  end

  -- Protect: the first places take the static first four (core words included)
  -- and learned words (hot ones in the live order, cold ones behind a core word or
  -- more); #45 English words under 3 picks wait, and other candidates that came
  -- early wait behind them. Collect until every core word was seen.
  local pool = head
  local seen_core, seen_count = {}, 0
  local function note(candidate)
    if core[candidate.text] and candidate.start == segment.start and candidate._end == segment._end and
        not seen_core[candidate.text] then
      seen_core[candidate.text] = true
      seen_count = seen_count + 1
    end
  end
  for _, candidate in ipairs(pool) do note(candidate) end
  while seen_count < core_count and #pool < LOOKAHEAD do
    local candidate = next_candidate(iter_state)
    if not candidate then break end
    pool[#pool + 1] = candidate
    note(candidate)
  end
  local zone, weak, other, rest = {}, {}, {}, {}
  local zone_core = {}
  local core_left = core_count
  local index = 0
  for _, candidate in ipairs(pool) do
    index = index + 1
    if core_left == 0 then
      rest[#rest + 1] = candidate
    else
      local complete = candidate.start == segment.start and candidate._end == segment._end and
          not zone_core[candidate.text]
      local info = learned_info(candidate, state)
      -- count > 0: #48 count rule (legacy, English); hot: heat value (#94); cold: earliest place (#94).
      local item = {candidate = candidate, index = index, count = 0,
                    place = complete and places[candidate.text] or math.huge}
      local hot = info and info.heat and info.heat.hot and info.heat.value or nil
      -- #94 cold learned word: earliest place 2-4 (never later than its own static place).
      local function cold_place()
        local days = info.heat and not info.heat.hot and info.heat.value or 30
        local place = learned_heat.cold_place(days, info.count)
        if item.place ~= math.huge and place >= item.place then return nil end
        return place
      end
      if complete and core[candidate.text] then
        zone_core[candidate.text] = true
        core_left = core_left - 1
        item.core = true
        local counted = info and (legacy or info.english or not info.heat)
        if counted and info.count >= MIN_COUNT then item.count = info.count end
        item.picks = info and info.count or 0
        if info and not counted then
          if hot then item.hot = hot else item.cold = cold_place() end
        end
        zone[#zone + 1] = item
      elseif info and (legacy or info.english or not info.heat) then
        if info.count >= MIN_COUNT then
          item.count = info.count
          zone[#zone + 1] = item
        else
          weak[#weak + 1] = candidate
        end
      elseif info then
        if hot then
          item.hot = hot
        else
          item.cold = cold_place()
        end
        zone[#zone + 1] = item
      elseif complete and places[candidate.text] then
        zone_core[candidate.text] = true
        zone[#zone + 1] = item
      else
        other[#other + 1] = candidate
      end
    end
  end
  -- 1. Static words that are neither learned-by-count nor hot: static order on the
  -- slots they hold (quiet_phonetic_merge may have placed alternatives around a
  -- learned first; a cold learned core word goes back to its static place).
  local slots, static_items = {}, {}
  for slot, item in ipairs(zone) do
    if item.count == 0 and not item.hot and not item.cold and item.place ~= math.huge then
      slots[#slots + 1] = slot
      static_items[#static_items + 1] = item
    end
  end
  table.sort(static_items, function(a, b) return a.place < b.place end)
  for i, slot in ipairs(slots) do zone[slot] = static_items[i] end
  -- 2. Only moves items later; bounded by the zone size.
  --   #48 count (no heat record / English): behind every core word picked at least as often, and every hot one.
  --   #94 hot: behind every core word that is hotter (core words without heat are 0).
  --   #94 cold: behind the first (place − 1) core words (all of them when there are fewer).
  local function target(i, item)
    if item.count > 0 then
      local last = nil
      for j = i + 1, #zone do
        -- A hot core word (picked lately) also stays ahead of a word learned by count only.
        if zone[j].core and (zone[j].picks >= item.count or zone[j].hot) then last = j end
      end
      return last
    elseif item.hot then
      local last = nil
      for j = i + 1, #zone do
        if zone[j].core and zone[j] ~= item and (zone[j].hot or 0) > item.hot then last = j end
      end
      return last
    elseif item.cold then
      local before = 0
      for j = 1, i - 1 do if zone[j].core and zone[j] ~= item then before = before + 1 end end
      local need = item.cold - 1 - before
      if need <= 0 then return nil end
      local last = nil
      for j = i + 1, #zone do
        if zone[j].core then
          last = j
          need = need - 1
          if need == 0 then break end
        end
      end
      return last
    end
    return nil
  end
  for _ = 1, #zone * 2 do
    local moved = false
    for i, item in ipairs(zone) do
      local last = target(i, item)
      if last then
        table.remove(zone, i)
        table.insert(zone, last, item)
        moved = true
        break
      end
    end
    if not moved then break end
  end
  for i = 1, math.min(ZONE, #zone) do yield(zone[i].candidate) end
  for _, candidate in ipairs(weak) do yield(candidate) end
  for i = ZONE + 1, #zone do yield(zone[i].candidate) end
  for _, candidate in ipairs(other) do yield(candidate) end
  for _, candidate in ipairs(rest) do yield(candidate) end
  for candidate in next_candidate, iter_state do yield(candidate) end
end

return M
