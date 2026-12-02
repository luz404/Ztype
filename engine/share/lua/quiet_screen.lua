-- 首屏守门（#68 首选覆盖整个输入、#64 首屏按来源限配额）。Original code, MIT.
--
-- #68 首选必须覆盖整个输入（守门，防止以后的重排把半截候选排到第一）：首选只管前半截输入
--     （_end 没到这一段的末尾）时，在前 COVER_SCAN 个候选里找第一个覆盖整段的，换到第一。
--     一个覆盖整段的都没有（比如后半截根本拼不成音节）就不动。
-- #64 首屏按来源限配额（不是减分；名额按 Ztype 自己的前缀评测定：简拼 / 英文 / 新词各 1 个时
--     标准答案进首屏 61 个、掉出 0 个，比 2 个、3 个都好，见 docs/技术评估/64-68-首屏排序.md）：
--     首屏 PAGE 个候选里，下面三类各自最多 QUOTA 个，超出的让位给后面的整句 / 精确候选
--     （覆盖整段、不属于这三类、不是联想补全）：首屏里就有的挪到超额候选前面（超额的往后挪，
--     仍在首屏）；首屏里没有才从首屏后面换上来，被换下来的按原顺序排在首屏后面。
--       jp  简拼派生：切分里除了最后一段以外还有只打了声母的段（he'l'l'o 和力量哦）；
--           只有最后一段是声母（ni'hao'm 你好吗、打字中途的 zhua'j）不算。
--       en  英文：候选是英文字母（英文词表、英文纠错、#45 英文常用词）。
--       new 刚学的新词：用户词库里选过不到 3 次的词（和 #48 金刚区「够 3 次」同一条线）。
--     找不到可以让位的整句 / 精确候选时：#75 超额的是简拼拼凑句，就让位给前半截的词条（同一起点、
--     没到段末、词库里的词，不是半截整句；xiangjinglininh → 向经理您好 向经理 向井理 香精…），
--     被换下的照样排在首屏后面；连这种词也没有才原样不动。首选（第 1 个）从不挪，
--     首选由前面的最近选择、#57 纠错记忆、#60/#67 切分决定，这里只管第 2～9 个。
-- 英文抢首选（主控 11-30 定，修 lon → lone、ton → ton）：首选是英文，而输入本身是拼音
--     （能切成「完整音节 … + 最后一段是某个音节的开头」，如 lon、ton、api），就把后面第一个
--     覆盖整段、含汉字、不是简拼拼凑（了哦那 l'o'n）也不是联想补全的中文候选换到第一；
--     像微信输入法那样（ton → 同 通 痛 桶…），这时首屏里的英文和简拼拼凑都挪到首屏后面（翻页还能选）。
--     中文候选只认词库里的整词（Phrase），不认拼出来的整句（abandon 啊搬动）。
--     不动：输入不是拼音（hello、iphone、obsiadian → Obsidian 纠错）；5 个字母以上而且打的
--     正好是这个英文词（lemon、amazon）；这个英文词是这串输入的最近选择，或在 #45 英文常用词
--     里（用户学过）；找不到合适的中文候选。
--     宿主属性 quiet_ranking_off 含 "en" 时关掉。
-- #82 首屏不出只换一个字的废整句（用户 12-01：woyanwanle 首屏「我演完了 我演完乐 我演完勒 握演完了」）：
--     首屏第 2～9 位里，覆盖整段的原生整句（type sentence）和首选一样长、只差一个字，而且是废变体，
--     就挪到首屏后面（不删，翻页还能选），空位按原顺序用后面的候选补上。废变体 = 三条都满足：
--       1. 换上的字比首选那个字少见两个数量级以上（字频表 quiet_character_frequencies：乐 / 勒 比 了、
--          握 比 我）；他 / 她 / 它、于 / 与、是 / 时、的 / 地 / 得 这种常见互换不挪；
--       2. 原生分数（整句含语法模型，对数）比首选低 5 以上（语法模型也认为差得远）；
--       3. 差的是最后一个字时，首选的最后一个字得是句末语气字 / 助词（了 的 啊 吗 呢…）；否则多半是
--          打字中途下一个词的开头（…沟通和 / …沟通合、我家还 / 我家孩），不挪。
--     评测集 92,917 个前缀上标准答案出首屏 0 个（只按「差一个字」挪时出首屏 4,581 个，见评估页）。
--     在英文抢首选之后、#64 配额之前做；#64 让位时也不会把这种变体换回首屏。词库词（phrase，如末简
--     你好吗 / 你好嘛）不算；首选是最近选择 / #57 纠错记忆换上来的变体时，原来分数更高的整句不挪。
--     宿主属性 quiet_ranking_off 含 "82" 时关掉。
-- 放在 quiet_learned_correction 之后、quiet_rules 之前：用户明确的置顶 / 隐藏规则仍然最优先。
-- 不复制候选，原生对象原样传下去，选择和学习不变。
-- 宿主属性 quiet_ranking_off 含 "64" / "68" / "75" 时关掉对应的一项（只给评测和耗时测试做对照）。
local M = {}
local PAGE = 9
local COVER_SCAN = 32
local QUOTA_SCAN = 24
local QUOTA = {jp = 1, en = 1, new = 1}
local NEW_WORD_COUNT = 3
local ENGLISH_SCAN = 600
local ENGLISH_EXACT_MIN = 5
local MAX_ENGLISH_BYTES = 131072
local VARIANT_SCAN = 24
-- #82：变体的原生分数（对数）至少比首选低这么多、换上的字至少比原来的字少见这么多倍，才算废变体。
local VARIANT_GAP = 5
local VARIANT_RATIO = 100
local recent_choices = require("quiet_recent_choices")

local pinyin = nil
local function pinyin_tables()
  if pinyin == nil then
    local ok, value = pcall(require, "quiet_syllable_completion")
    pinyin = ok and type(value) == "table" and type(value.syllables) == "table" and
        type(value.completions) == "table" and value or false
  end
  return pinyin
end

-- 输入能不能切成「完整音节 … + 某个音节的开头」（最后一段可以没打完）。
local function is_pinyin(letters)
  local tables = pinyin_tables()
  if not tables or #letters == 0 or #letters > 64 then return false end
  local syllables, prefixes = tables.syllables, tables.completions
  local reachable = {[0] = true}
  for position = 0, #letters - 1 do
    if reachable[position] then
      for length = 1, math.min(6, #letters - position) do
        local piece = letters:sub(position + 1, position + length)
        if position + length == #letters then
          if prefixes[piece] then return true end
        elseif syllables[piece] then
          reachable[position + length] = true
        end
      end
    end
  end
  return false
end
M.is_pinyin = is_pinyin

local english_raw, english_keys = nil, {}
local function learned_english(raw)
  if raw ~= english_raw then
    english_raw, english_keys = raw, {}
    if #raw <= MAX_ENGLISH_BYTES then
      for key in raw:gmatch("W\t([^\t\n]+)\t[^\n]*\n") do english_keys[key] = true end
    end
  end
  return english_keys
end

M.PAGE, M.QUOTA, M.COVER_SCAN, M.QUOTA_SCAN = PAGE, QUOTA, COVER_SCAN, QUOTA_SCAN

local function commit_count(candidate)
  local ok, count = pcall(function()
    local genuine = candidate:get_genuine()
    if genuine.type ~= "user_phrase" or genuine:get_dynamic_type() ~= "Phrase" then return nil end
    return genuine:to_phrase().entry.commit_count
  end)
  return ok and count or nil
end

-- 切分里除最后一段外有只打了声母的段。
local function interior_abbreviation(preedit)
  if not preedit or preedit == "" then return false end
  local pieces = {}
  for piece in preedit:gmatch("[^' ]+") do pieces[#pieces + 1] = piece end
  for index = 1, #pieces - 1 do
    local piece = pieces[index]
    if piece:match("^[bpmfdtnlgkhjqxrzcsyw]$") or piece:match("^[zcs]h$") then return true end
  end
  return false
end

local function source(candidate)
  local text = candidate.text
  if text:match("^%a") and not text:find("[\128-\255]") then return "en" end
  local count = commit_count(candidate)
  if count and count < NEW_WORD_COUNT then return "new" end
  if interior_abbreviation(candidate.preedit) then return "jp" end
  return nil
end
M.source = source

local function feature_on(context, number)
  local off = context:get_property("quiet_ranking_off")
  return off == "" or not off:find(number, 1, true)
end

local function has_han(text)
  for _, code in utf8.codes(text) do
    if (code >= 0x3400 and code <= 0x9FFF) or (code >= 0x20000 and code <= 0x323AF) then return true end
  end
  return false
end

local function utf8_chars(text)
  local chars = {}
  for _, code in utf8.codes(text) do chars[#chars + 1] = code end
  return chars
end

-- #82：text 和 chars（首选的字）一样长、只有一个字不一样时，返回（首选那个字, 变体那个字, 第几个字）。
local function one_char_apart(chars, text)
  local index, mine, theirs, at = 0, nil, nil, nil
  for _, code in utf8.codes(text) do
    index = index + 1
    if index > #chars then return nil end
    if code ~= chars[index] then
      if mine then return nil end
      mine, theirs, at = chars[index], code, index
    end
  end
  if index ~= #chars or not mine then return nil end
  return mine, theirs, at
end

-- 句末语气字 / 助词：首选最后一个字是这些时，最后一个字的变体（了 → 乐 / 勒）才挪。
-- 最后一个字不是语气字时多半是打字中途下一个词的开头（…合 / …和、我家孩 / 我家还），不挪。
local PARTICLES = {}
for _, code in utf8.codes("了的啊吗呢吧呀哦嘛么啦哈哟喔") do PARTICLES[code] = true end

local frequencies = nil
local function char_frequency(code)
  if frequencies == nil then
    local ok, value = pcall(require, "quiet_character_frequencies")
    frequencies = ok and type(value) == "table" and value or false
  end
  return frequencies and frequencies[utf8.char(code)] or 0
end
M.one_char_apart = one_char_apart

-- 原生分数（Phrase / Sentence 的 weight，整句含语法模型）；拿不到返回 nil。
local function native_weight(candidate)
  local ok, weight = pcall(function()
    local genuine = candidate:get_genuine()
    local dynamic = genuine:get_dynamic_type()
    if dynamic == "Phrase" then return genuine:to_phrase().weight end
    if dynamic == "Sentence" then return genuine:to_sentence().weight end
    return nil
  end)
  return ok and weight or nil
end

-- 首选是英文、输入是拼音、用户没学过这个英文词时返回 true。
local function english_should_yield(context, first, letters)
  if source(first) ~= "en" or not letters:match("^[a-z]+$") or not is_pinyin(letters) then return false end
  local recent = recent_choices.record(context:get_property("quiet_recent_choices") or "", letters)
  if recent and recent.text == first.text then return false end
  local key = first.text:lower():gsub(" ", "")
  if learned_english(context:get_property("quiet_english_learned") or "")[key] then return false end
  -- 5 个字母以上、而且打的正好是这个英文词（lemon、amazon、salon）：当成真的在打英文，不换。
  -- 4 个字母以内（ton、con、lon）或英文是补全 / 纠错出来的（ranger ← rangker）才换。
  if #letters >= ENGLISH_EXACT_MIN and key == letters then return false end
  return true
end

function M.func(translation, env)
  local context = env.engine.context
  local segment = context.composition and context.composition:back()
  local next_candidate, state = translation:iter()
  local cover_on, quota_on = feature_on(context, "68"), feature_on(context, "64")
  local english_on = feature_on(context, "en")
  local variant_on = feature_on(context, "82")
  if not segment or (not cover_on and not quota_on and not english_on and not variant_on) then
    for candidate in next_candidate, state do yield(candidate) end
    return
  end
  local start, finish = segment.start, segment._end
  local function covers(candidate) return candidate.start == start and candidate._end == finish end

  local head, rest = {}, {}
  local drained = false
  local function pull()
    if drained then return nil end
    local candidate = next_candidate(state)
    if not candidate then drained = true; return nil end
    rest[#rest + 1] = candidate
    return candidate
  end
  while #head < PAGE do
    local candidate = next_candidate(state)
    if not candidate then drained = true; break end
    head[#head + 1] = candidate
  end
  if #head == 0 then return end

  -- #68
  if cover_on and not covers(head[1]) then
    local found = nil
    for index = 2, #head do
      if covers(head[index]) then found = index; break end
    end
    if found then
      table.insert(head, 1, table.remove(head, found))
    else
      while #head + #rest < COVER_SCAN do
        local candidate = pull()
        if not candidate then break end
        if covers(candidate) then
          table.remove(rest)
          table.insert(head, 1, candidate)
          table.insert(rest, 1, table.remove(head))
          break
        end
      end
    end
  end

  -- 英文抢首选
  if english_on and covers(head[1]) then
    local letters = context.input:sub(start + 1, finish)
    if english_should_yield(context, head[1], letters) then
      -- 只认词库里的整词（Phrase），不认拼出来的整句：abandon 拼成「啊搬动」这种不能抢英文。
      local function chinese(candidate)
        if not covers(candidate) or candidate.type ~= "phrase" or not has_han(candidate.text) or
            interior_abbreviation(candidate.preedit) then return false end
        local ok, kind = pcall(function() return candidate:get_genuine():get_dynamic_type() end)
        return ok and kind == "Phrase"
      end
      local found = nil
      for index = 2, #head do
        if chinese(head[index]) then found = table.remove(head, index); break end
      end
      if not found then
        local scan = 1
        while not found do
          if scan > #rest and (#head + #rest >= ENGLISH_SCAN or not pull()) then break end
          if chinese(rest[scan]) then found = table.remove(rest, scan) else scan = scan + 1 end
        end
        -- 首屏少了一个：把被挤出的末位放回 rest 最前面。
        if found and #head >= PAGE then table.insert(rest, 1, table.remove(head)) end
      end
      if found then
        table.insert(head, 1, found)
        -- ton → 同 通 痛 桶…，首屏没有英文：英文让出首选后，首屏里的英文和简拼拼凑
        -- （脱欧那 t'o'n）全部挪到首屏后面，空位按原顺序用后面的其他候选补上；补不满就留在原位。
        local function off_page(candidate)
          if candidate.text:match("^%a") then return true end  -- 英文和字母开头的混合词（Control键）
          return source(candidate) == "jp"
        end
        local kept, moved = {}, {}
        for index, candidate in ipairs(head) do
          if index > 1 and off_page(candidate) then moved[#moved + 1] = candidate
          else kept[#kept + 1] = candidate end
        end
        local scan = 1
        while #kept < #head and #moved > 0 do
          if scan > #rest and (#head + #rest >= ENGLISH_SCAN or not pull()) then break end
          local candidate = rest[scan]
          if not off_page(candidate) then kept[#kept + 1] = table.remove(rest, scan) else scan = scan + 1 end
        end
        local missing = #head - #kept
        for index = 1, missing do kept[#kept + 1] = moved[index] end
        for index = #moved, missing + 1, -1 do table.insert(rest, 1, moved[index]) end
        head = kept
      end
    end
  end

  -- #82 和首选只差一个字的整句（我演完了 → 我演完乐 我演完勒 握演完了）挪到首屏后面，
  -- 空位按原顺序用后面不是这种变体的候选补上；补不上就留在原位。首选不动。
  local deferred = {}
  local first_chars = variant_on and utf8_chars(head[1].text) or nil
  local first_weight = variant_on and native_weight(head[1]) or nil
  -- 原生分数比首选低的才挪：首选是最近选择 / 纠错记忆换上来的变体（握演完了）时，原来的最优整句
  -- （我演完了）分数更高，留在首屏。
  local function variant(candidate)
    if first_chars == nil or first_weight == nil or candidate.type ~= "sentence" or not covers(candidate) then
      return false
    end
    local mine, theirs, at = one_char_apart(first_chars, candidate.text)
    if not mine then return false end
    if at == #first_chars and not PARTICLES[mine] then return false end
    -- 换上的字比首选那个字少见得多（乐 / 勒 比 了、握 比 我 少两个数量级以上）才算废变体；
    -- 他 / 她 / 它、于 / 与、是 / 时、的 / 地 / 得 这种常见的互换留在首屏。
    if char_frequency(theirs) * VARIANT_RATIO > char_frequency(mine) then return false end
    local weight = native_weight(candidate)
    return weight ~= nil and weight <= first_weight - VARIANT_GAP
  end
  if variant_on and #head > 1 then
    local kept, moved = {head[1]}, {}
    for index = 2, #head do
      if variant(head[index]) then moved[#moved + 1] = head[index] else kept[#kept + 1] = head[index] end
    end
    if #moved > 0 then
      local scan = 1
      while #kept < #head do
        if scan > #rest and (#head + #rest >= VARIANT_SCAN or not pull()) then break end
        local candidate = rest[scan]
        if variant(candidate) then
          moved[#moved + 1] = table.remove(rest, scan)
        else
          kept[#kept + 1] = table.remove(rest, scan)
        end
      end
      -- 补不满：剩下的变体按原顺序留在首屏末尾。
      local missing = #head - #kept
      for index = 1, missing do kept[#kept + 1] = moved[index] end
      for index = missing + 1, #moved do deferred[#deferred + 1] = moved[index] end
      head = kept
    end
  end

  -- #64
  if quota_on and #head > 1 then
    -- 让位的对象：覆盖整段的整句 / 精确候选（不是联想补全、不属于三类）。先找首屏里排在
    -- 超额候选后面的（挪到它前面，超额的往后挪一位，还在首屏）；首屏里没有，再找首屏后面的
    -- （rest 里已读的、再往后读到 QUOTA_SCAN 为止；超额的换到首屏后面）。
    local function eligible(candidate)
      return covers(candidate) and candidate.type ~= "completion" and not source(candidate) and not variant(candidate)
    end
    -- rest 里第一个符合的拿出来（rest 不够就往后读，读到 QUOTA_SCAN 为止）。
    local function take(accept)
      local scan = 1
      while true do
        if scan > #rest and (#head + #rest >= QUOTA_SCAN or not pull()) then return nil end
        local candidate = rest[scan]
        if accept(candidate) then
          table.remove(rest, scan)
          return candidate
        end
        scan = scan + 1
      end
    end
    local function next_exact() return take(eligible) end
    -- #75 超额的简拼拼凑句找不到整句 / 精确候选时，让位给前半截的词条（xiangjinglininh →
    -- 向经理您好 向经理 向井理 香精…）：从同一起点开始、没到段末、词库里的词（Phrase，不是半截整句）。
    -- 只给 jp 用；先找首屏里排在后面的，再从首屏后面读（到 QUOTA_SCAN 为止）。
    local partial_on = feature_on(context, "75")
    -- 首屏里已经有同样文字的别的候选（buto：补全的「不同」和前半截的「不同」）就不再让它上来。
    local function on_page(candidate)
      for _, shown in ipairs(head) do
        if shown ~= candidate and shown.text == candidate.text then return true end
      end
      return false
    end
    local function partial_phrase(candidate)
      if candidate.start ~= start or candidate._end >= finish or candidate.type == "completion" or
          source(candidate) or on_page(candidate) then return false end
      local ok, kind = pcall(function() return candidate:get_genuine():get_dynamic_type() end)
      return ok and kind == "Phrase"
    end
    local counts = {jp = 0, en = 0, new = 0}
    local index = 1
    while index <= #head do
      local kind = source(head[index])
      -- 用户 12-01 定：首屏第 2～9 位不留简拼拼凑句，有可让位的候选就全让；找不到才留。
      local quota = (kind == "jp" and partial_on) and 0 or QUOTA[kind]
      if kind and index > 1 and counts[kind] >= quota then
        local later = nil
        for j = index + 1, #head do
          if eligible(head[j]) then later = j; break end
        end
        local replacement = not later and next_exact() or nil
        if not later and not replacement and kind == "jp" and partial_on then
          for j = index + 1, #head do
            if partial_phrase(head[j]) then later = j; break end
          end
          if not later then replacement = take(partial_phrase) end
        end
        if later then
          table.insert(head, index, table.remove(head, later))
        elseif replacement then
          deferred[#deferred + 1] = head[index]
          head[index] = replacement
        else
          counts[kind] = counts[kind] + 1
        end
      elseif kind then
        counts[kind] = counts[kind] + 1
      end
      index = index + 1
    end
  end

  for _, candidate in ipairs(head) do yield(candidate) end
  for _, candidate in ipairs(deferred) do yield(candidate) end
  for _, candidate in ipairs(rest) do yield(candidate) end
  if not drained then
    for candidate in next_candidate, state do yield(candidate) end
  end
end

return M
