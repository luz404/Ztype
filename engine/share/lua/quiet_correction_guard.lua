-- #62 纠错守门：精确候选优先，键盘纠错候选不挤掉对的词。Original code, MIT.
-- 规则和门槛按 Ztype 自己的评测调（见 docs/技术评估/62-63-纠错守门和错拼代价.md）。
--
-- 认法和 #44 quiet_correction_hint 一样：原生 Phrase / Sentence 的 code 用 quiet_phonetic 的
-- Memory 解出正确音节，和 preedit 里打的分段逐个比。每个候选分成：
--   exact    每个音节都打全了；
--   complete 只有最后一个音节没打完（末尾补全）；
--   next     只有最后一段是声母简拼（zhong'g：这个音节 + 下一个字的声母）；
--   loose    中间有简拼；
--   typo     至少一个音节是 quiet_spelling 的键盘错拼派生（邻键 / 换位 / 重复键 / 漏字母）；
--   other    读音纠偏（quiet_phonetic）、非原生候选、对不上的：原样不动。
-- 只看首屏（9 个），首屏没有 typo 时什么都不改。规则：
--   0. #72 按纠错类型扣分（整句分里每种纠错单独扣分，数值按 Ztype 自己的评测调）：
--      每个 typo 候选认出每段错拼的类型（邻键 / 换位 / #69 合法音节换位 / 重复键 / 漏字母），
--      分数（native weight，和整句的语法模型分同一个对数刻度，已含 librime 那一档 correction / fuzz 代价）再减
--      TYPE_COST[类型] × 段数（末尾补全 / 简拼每段再减 COMPLETION_COST，非纠错候选也减）。
--      首屏里覆盖同一段、同一种（词 / 整句）的非纠错原生候选，扣完以后分数比它高的，都排到它前面
--      （只往后挪纠错，不往前提）。#69 合法音节纠错不挪（规则 1c / 2b 专门管），英文词不挪（quiet_screen 管）。
--      宿主属性 quiet_typo_cost=off 关掉，或写成 neighbor=3,swap=1,… 临时改代价（评测、测试用）。
--   1. 首位是 typo、前 PROMOTE_WINDOW(2) 名里有覆盖同一段、不超过 MAX_HANZI(3) 个字的 exact /
--      complete 候选 → 对调。首位只是换位纠错时不对调（KEEP_SWAP：换位最像手快打反，wiexin 微信）。
--   1b. 首位 typo 的错拼只在输入末尾，而且那个错拼串也可能是「这个音节 + 下一个字的开头」
--      （jib = ji + b…，quiet_correction_tails.lua，由生成脚本输出）：多半是还没打完。首屏里第一个
--      覆盖整段的 exact / complete / next 候选，分数不比它低 TAIL_MARGIN 以上，就排第一。
--   2. 前 TOP(3) 名里有覆盖整段的 exact 候选，并且是单字、或者「可信」（分数不比首屏最好的 typo
--      低 TRUST_MARGIN 以上；分数 = Sentence / Phrase 的 weight，整句含语法模型）→ 覆盖整段的
--      typo 都挪出首屏。
--   3. 首屏里有覆盖整段的 exact 候选时，首屏 typo 最多 MAX_TYPOS(2) 个（有可信 exact 时 1 个）。
--      没有 exact 时（真打错了，整串不是合法拼音）不限：只在「有精确候选」的前提下才限。
--   1c. #69 合法音节纠错（打的那段本身也是合法音节：jingdia 的 dia 也是 dai 的换位，
--      quiet_correction_legal.lua）原生排在首位时，按 LEGAL_MODE：
--        "first"  留在首位（这个惊呆，和微信输入法看到的一样）；
--        "second" 把首屏第一个覆盖同一段的非纠错原生候选提到它前面（纠错排第二）；
--        "open"   只有那段在输入末尾、又是更长音节的开头时（dia 也是 dian 的开头，多半还没打完）
--                 才排第二，其余留在首位。
--      宿主属性 quiet_legal_typo=first / second / open 可以临时改（评测和回归测试用）。
--      这一个候选不受规则 2「可信精确」挪走、占规则 3 的名额（它能排第一，说明加上错拼代价
--      以后整句分仍然最好，quiet_spelling 的 LEGAL_*）；前 3 名有单字精确时照样挪走。
--   2b. #69 首屏任何位置有覆盖整段的单字精确候选（整个输入就是一个打全的音节：mie 灭、gou 够）
--      → 覆盖整段的合法音节纠错都挪出首屏（mie 不出「没」，gou 不出「过」）。
-- 数字来自 tools/correction-eval 的评测，见 docs/技术评估/62-63-纠错守门和错拼代价.md、
-- 69-合法音节换位纠错.md。
-- 「挪出首屏」是排到首屏后面，不删：#57 纠错记忆、最近选择、置顶规则还能把它排回第一。
--
-- 放在 uniquifier 之后、quiet_rank 之前：守门只修原生排序；最近选择（quiet_rank）、
-- #45 英文词、#48 金刚区、#57 纠错记忆、置顶 / 隐藏规则、Emoji 都在后面，用户自己的选择照旧
-- 最优先。放在 uniquifier 之后，看的首屏和用户看到的是同一批（去重后）；放在 quiet_phonetic_merge
-- 之后，读音纠偏候选已经插好位置（它们不是 typo，不动）。quiet_correction_hint 仍是最后一个。
-- 不复制候选（原生对象原样传下去，选择和学习不变）。
-- 宿主属性 quiet_correction_guard=off 可以关掉（只给评测和耗时测试做开 / 关对照）。
local tails = require("quiet_correction_tails")
local legal = require("quiet_correction_legal")
local M = {}

local PAGE = 9
local REFILL = 9          -- 挪走纠错后，最多再往后取几个候选补满首屏
M.PROMOTE_WINDOW = 2
M.MAX_HANZI = 3
M.KEEP_SWAP = true
M.PROMOTE_KINDS = {exact = true, complete = true}  -- 规则 1 可以提上来的候选
M.TRUST_KINDS = {exact = true}                     -- 规则 2 认的「精确」
M.TAIL_DEFER = true
M.TAIL_KINDS = {exact = true, complete = true, next = true}
M.TAIL_MARGIN = 3.0
M.TOP = 3
M.TRUST_MARGIN = 4.0
M.MAX_TYPOS = 2
M.MAX_TYPOS_TRUSTED = 1
M.CAP_NEEDS_EXACT = true
M.LEGAL_MODE = "second"
M.LEGAL_KINDS = {exact = true, complete = true, next = true, loose = true}
-- #72 每类纠错再扣的分（log 刻度，见 docs/技术评估/72-73-纠错分类型扣分和学习衰减.md）。
-- 补全 / 简拼每段扣 COMPLETION_COST（纠错和非纠错候选都扣）。#69 合法音节纠错不参加规则 0。
M.TYPE_COST = {neighbor = 3, swap = 3, repeat_key = 3, omit = 3, other = 3}
M.COMPLETION_COST = 6
M.DEMOTE_KINDS = {exact = true, complete = true, next = true, loose = true}

function M.init(env)
  local ok, memory = pcall(Memory, env.engine, env.engine.schema, "quiet_phonetic")
  env.memory = ok and memory or nil
end

local function normalize(syllable)
  local s = syllable:gsub("ü", "v")
  s = s:gsub("^([jqxy])v", "%1u")
  s = s:gsub("^([nl])ue$", "%1ve")
  return s
end

-- 打的分段 typed 是不是正确音节 correct 的换位（同长、只有相邻两个字母对调）。
local function is_swap(typed, correct)
  if #typed ~= #correct then return false end
  local first
  for i = 1, #typed do
    if typed:sub(i, i) ~= correct:sub(i, i) then first = i break end
  end
  return first ~= nil and first < #typed and typed:sub(first, first) == correct:sub(first + 1, first + 1) and
      typed:sub(first + 1, first + 1) == correct:sub(first, first) and
      typed:sub(first + 2) == correct:sub(first + 2)
end

local ROWS = {"qwertyuiop", "asdfghjkl", "zxcvbnm"}
local NEIGHBOR = {}
for _, row in ipairs(ROWS) do
  for i = 1, #row do
    NEIGHBOR[row:sub(i, i) .. row:sub(i + 1, i + 1)] = true
    NEIGHBOR[row:sub(i + 1, i + 1) .. row:sub(i, i)] = true
  end
end

-- #72 打的分段 typed 相对正确音节 correct 是哪类错（和 generate_pinyin_corrections.py 的四类一样）。
local function typo_type(typed, correct)
  if is_swap(typed, correct) then return "swap" end
  if #typed == #correct + 1 then
    for i = 1, #typed do
      if typed:sub(1, i - 1) .. typed:sub(i + 1) == correct then
        local c = typed:sub(i, i)
        if c == typed:sub(i - 1, i - 1) or c == typed:sub(i + 1, i + 1) then return "repeat_key" end
        return "other"
      end
    end
  elseif #typed + 1 == #correct then
    for i = 2, #correct do
      if correct:sub(1, i - 1) .. correct:sub(i + 1) == typed then return "omit" end
    end
  elseif #typed == #correct then
    local diff
    for i = 1, #typed do
      if typed:sub(i, i) ~= correct:sub(i, i) then
        if diff then return "other" end
        diff = i
      end
    end
    if diff and NEIGHBOR[typed:sub(diff, diff) .. correct:sub(diff, diff)] then return "neighbor" end
  end
  return "other"
end

-- 返回 kind（见文件头）、是否只有换位、weight、错拼是否只在末尾而且在 tails 表里、
-- 有没有一段错拼本身是合法音节、这段是不是在末尾而且也是更长音节的开头（#69）。
local function classify(candidate, env, input_end)
  local genuine = candidate:get_genuine()
  if genuine.type == "phonetic" or genuine.type == "phonetic_tail" then return "other" end
  local dynamic = genuine:get_dynamic_type()
  local native
  if dynamic == "Phrase" then native = genuine:to_phrase()
  elseif dynamic == "Sentence" then native = genuine:to_sentence()
  else return "other" end
  -- lv / nv 的 preedit 显示成 lü（#69 评测里 woliashuohaodeyaochuqulv 的纠错整句因此没认出来）。
  local preedit = genuine.preedit and genuine.preedit:gsub("ü", "v")
  if not native or not preedit or not preedit:match("^[a-z' ]+$") then return "other" end
  local decoded = env.memory:decode(native.code)
  if type(decoded) ~= "table" or #decoded == 0 then return "other" end
  local typed = {}
  for part in preedit:gmatch("[^' ]+") do typed[#typed + 1] = part end
  if #typed ~= #decoded then return "other" end
  local at_end = candidate._end >= input_end
  local typo, abbrev, completion, swap_only, tail_only, has_legal = false, false, false, true, true, false
  local legal_open = false
  local abbrev_last = false
  local counts = {completions = 0}
  for i = 1, #typed do
    local t, c = normalize(typed[i]), normalize(decoded[i])
    if t ~= c then
      local prefix = c:sub(1, #t) == t
      if prefix and (#t == 1 or t:match("^[zcs]h$")) then
        if i == #typed and at_end then abbrev_last = true else abbrev = true end
        counts.completions = counts.completions + 1
      elseif prefix and at_end and i == #typed then
        completion = true
        counts.completions = counts.completions + 1
      else
        typo = true
        local kind = typo_type(t, c)
        -- #69 合法音节换位（dia←dai）单独成一类（这类候选规则 0 不挪，见 demote_by_type）。
        if kind == "swap" and legal[t] then kind = "legal" end
        counts[kind] = (counts[kind] or 0) + 1
        if not is_swap(t, c) then swap_only = false end
        if legal[t] then has_legal = true end
        if legal[t] == "open" and at_end and i == #typed then legal_open = true end
        if not (at_end and i == #typed and tails[t]) then tail_only = false end
      end
    end
  end
  -- 只有最后一段是简拼（zhong'g：这个音节 + 下一个字的声母）算 "next"。
  local kind = typo and "typo" or abbrev and "loose" or abbrev_last and "next" or
      completion and "complete" or "exact"
  counts.dynamic = dynamic
  return kind, typo and swap_only, native.weight, typo and tail_only, typo and has_legal, legal_open, counts
end

local function info(entry, env, input_end)
  if entry.kind then return entry end
  local ok, kind, swap, weight, tail, is_legal, open, counts = pcall(classify, entry.candidate, env, input_end)
  entry.kind = ok and kind or "other"
  entry.swap = ok and swap or false
  entry.tail = ok and tail or false
  entry.legal = ok and is_legal or false
  entry.open = ok and open or false
  entry.weight = ok and weight or nil
  entry.counts = ok and counts or nil
  entry.hanzi = utf8.len(entry.candidate.text) or 0
  return entry
end

-- quiet_typo_cost：""（缺省代价）、"off"、或 "neighbor=3,swap=1,repeat_key=2,omit=3,completion=0.5"。
local cost_cache_raw, cost_cache = nil, nil
local function costs(raw)
  if raw == "" then return M.TYPE_COST, M.COMPLETION_COST end
  if raw == cost_cache_raw then return cost_cache[1], cost_cache[2] end
  local types, completion = {}, M.COMPLETION_COST
  for k, v in pairs(M.TYPE_COST) do types[k] = v end
  if raw == "off" then
    for k in pairs(types) do types[k] = 0 end
    completion = 0
  else
    for k, v in raw:gmatch("([%w_]+)=([%d%.]+)") do
      if k == "completion" then completion = tonumber(v) elseif types[k] then types[k] = tonumber(v) end
    end
  end
  cost_cache_raw, cost_cache = raw, {types, completion}
  return types, completion
end

local function penalty(entry, types, completion)
  local counts = entry.counts
  if not counts then return 0 end
  local total = completion * counts.completions
  for kind, n in pairs(counts) do
    if kind ~= "completions" and kind ~= "dynamic" then total = total + (types[kind] or 0) * n end
  end
  return total
end

-- 0. #72：纠错候选按类型扣分以后，排到首屏里扣完分比它高、覆盖同一段的非纠错原生候选后面。
local function demote_by_type(head, types, completion)
  local order = {}
  for _, entry in ipairs(head) do
    -- #69 合法音节纠错不在这里挪：拼写层已经多扣了 4 档，排第几由规则 1c / 2b 专门管。
    -- 英文词（amazon → Amazon，词库里带拼音码，也会被认成纠错）不挪：英文排第几归 quiet_screen 管。
    if entry.kind == "typo" and not entry.legal and entry.weight and entry.counts and
        not entry.candidate.text:match("^[%w%p ]+$") then
      order[#order + 1] = entry
    end
  end
  for _, entry in ipairs(order) do
    local adjusted = entry.weight - penalty(entry, types, completion)
    local index
    for i, other in ipairs(head) do if other == entry then index = i break end end
    local target
    for j = index + 1, #head do
      local other = head[j]
      -- 只和同一种原生候选比（词和词、整句和整句）：librime 的词条分和整句分不完全同一刻度，
      -- 原生排序也不是只看分（zehge 的「这个」排在分数更高的整句「则合格」前面）。
      if M.DEMOTE_KINDS[other.kind] and other.weight and other.counts and other.counts.dynamic == entry.counts.dynamic and
          other.candidate.start == entry.candidate.start and other.candidate._end == entry.candidate._end and
          other.weight - penalty(other, types, completion) > adjusted then
        target = j
      end
    end
    if target then table.insert(head, target, table.remove(head, index)) end
  end
end

function M.func(translation, env)
  local context = env.engine.context
  local next_candidate, state = translation:iter()
  if not env.memory or context:get_property("quiet_correction_guard") == "off" then
    for candidate in next_candidate, state do yield(candidate) end
    return
  end
  local input_end = #context.input
  local head = {}
  while #head < PAGE do
    local candidate = next_candidate(state)
    if not candidate then break end
    head[#head + 1] = info({candidate = candidate}, env, input_end)
  end
  local has_typo = false
  for _, entry in ipairs(head) do if entry.kind == "typo" then has_typo = true break end end
  if not has_typo then
    for _, entry in ipairs(head) do yield(entry.candidate) end
    for candidate in next_candidate, state do yield(candidate) end
    return
  end

  local types, completion = costs(context:get_property("quiet_typo_cost") or "")
  local any_cost = completion ~= 0
  for _, v in pairs(types) do if v ~= 0 then any_cost = true end end
  if any_cost then demote_by_type(head, types, completion) end

  local first = head[1]
  local function same_span(entry)
    return entry.candidate.start == first.candidate.start and entry.candidate._end == first.candidate._end
  end
  local function full(entry)
    return entry.candidate.start == first.candidate.start and entry.candidate._end >= input_end
  end
  -- 1. 首位纠错、前 2 名有短的精确候选 → 对调。
  if first.kind == "typo" and not (M.KEEP_SWAP and first.swap) then
    for i = 2, math.min(M.PROMOTE_WINDOW, #head) do
      local entry = head[i]
      if M.PROMOTE_KINDS[entry.kind] and entry.hanzi <= M.MAX_HANZI and same_span(entry) then
        table.insert(head, 1, table.remove(head, i))
        break
      end
    end
  end
  -- 1b. 首位的错拼只在输入末尾、而且那个错拼串也可能是「这个音节 + 下一个字的开头」
  --     （chengg、diann、zhon'g…，quiet_correction_tails）：多半是还没打完，不是打错。
  --     首屏里有覆盖整段的非纠错原生候选（整句、简拼都算）就把它排第一。
  if M.TAIL_DEFER and head[1].kind == "typo" and head[1].tail then
    for i = 2, #head do
      local entry = head[i]
      if M.TAIL_KINDS[entry.kind] and full(entry) then
        if entry.weight and head[1].weight and entry.weight >= head[1].weight - M.TAIL_MARGIN then
          table.insert(head, 1, table.remove(head, i))
        end
        break
      end
    end
  end
  -- 1c. #69 合法音节纠错排首位：按 LEGAL_MODE 留着，或让第一个同段的非纠错候选排到它前面。
  if head[1].kind == "typo" and head[1].legal then head[1].keep = true end
  local legal_mode = context:get_property("quiet_legal_typo")
  if legal_mode ~= "first" and legal_mode ~= "second" and legal_mode ~= "open" then legal_mode = M.LEGAL_MODE end
  if head[1].kind == "typo" and head[1].legal and
      (legal_mode == "second" or (legal_mode == "open" and head[1].open)) then
    for i = 2, #head do
      local entry = head[i]
      if M.LEGAL_KINDS[entry.kind] and same_span(entry) then
        table.insert(head, 1, table.remove(head, i))
        break
      end
    end
  end
  -- 2. 前 3 名有覆盖整段的单字精确，或可信的精确（分数和首屏最好的纠错比）。
  local best_typo
  for _, entry in ipairs(head) do
    if entry.kind == "typo" and entry.weight and (not best_typo or entry.weight > best_typo) then best_typo = entry.weight end
  end
  local kill, single, trusted, has_exact = false, false, false, false
  for _, entry in ipairs(head) do
    if M.TRUST_KINDS[entry.kind] and full(entry) then has_exact = true end
  end
  local legal_kill = false
  for _, entry in ipairs(head) do
    if M.TRUST_KINDS[entry.kind] and full(entry) and entry.hanzi == 1 then legal_kill = true end
  end
  for i = 1, math.min(M.TOP, #head) do
    local entry = head[i]
    if M.TRUST_KINDS[entry.kind] and full(entry) then
      if entry.hanzi == 1 then kill, single = true, true end
      if entry.hanzi > 1 and entry.weight and best_typo and entry.weight >= best_typo - M.TRUST_MARGIN then
        kill, trusted = true, true
      end
    end
  end
  -- 3. 组首屏：纠错候选按上限放，多的和被拦下的挪到首屏后面。
  local cap = trusted and M.MAX_TYPOS_TRUSTED or M.MAX_TYPOS
  if M.CAP_NEEDS_EXACT and not has_exact then cap = PAGE end
  local page, later, typos = {}, {}, 0
  local function place(entry)
    if entry.kind == "typo" and ((kill and full(entry) and (single or not entry.keep)) or
        (legal_kill and entry.legal and full(entry)) or (typos >= cap and not entry.keep)) then
      later[#later + 1] = entry.candidate
    else
      if entry.kind == "typo" then typos = typos + 1 end
      page[#page + 1] = entry.candidate
    end
  end
  for _, entry in ipairs(head) do place(entry) end
  local extra = 0
  while #page < PAGE and #later > 0 and extra < REFILL do
    local candidate = next_candidate(state)
    if not candidate then break end
    extra = extra + 1
    place(info({candidate = candidate}, env, input_end))
  end
  for _, candidate in ipairs(page) do yield(candidate) end
  for _, candidate in ipairs(later) do yield(candidate) end
  for candidate in next_candidate, state do yield(candidate) end
end

return M
