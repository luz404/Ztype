-- A single native main translator with a dynamic learning gate. Original, MIT.
-- Keep native Phrases/Sentences, canonical codes and partial selections intact.
-- The host can pause a pending composition without rebuilding its candidate menu.
-- Use a property: native option notifications reset candidate page/highlight.
--
-- #60 打字中途的切分歧义（只看组合末尾正在打的那一段）：
--   1. 末音节 -ng / -n 拆成「去掉末字母 + 首字母简拼」：zhua'jing → zhua'jin'g（抓紧给）。
--      前面的音节按原生首选的切分固定（加 ' 再查一次），只换末尾；新查出来的候选只认
--      切分正好是这样的那一条（不许把前面拆成一串简拼）。按原生分数（Sentence / Phrase
--      的 weight，整句含语法模型）比较，超过原首选一个余量才排第一，原首选排第二。
--      余量按三类分开定：末尾简拼自成一个词（换'个）、整条是词库词条（抓紧干）、
--      简拼和前一个音节连成词（餐'馆）。简拼取的是这个声母下最好的词，分数天然偏高，
--      所以要余量。数字来自 tools/segmentation-eval 的逐字母前缀评测，
--      见 docs/技术评估/60-打字中途切分歧义.md。
--   2. 末尾零声母拆分（xi'an）：原生首选把最后一个音节拆成「音节 + a/o/e 开头」时，
--      原生自己的前几条整段候选里如果有不拆的（xian），排它第一（打字中途后面多半还有字）。
--   3. #67 没打完的末音节：原生首选把最后一段拆成「音节 + 单个 a/e/o」（zhe'ge'jing'di'a
--      这个境地啊）时，把最后两段并起来按前缀树补全成最常用的 1～2 个完整音节
--      （lua/quiet_syllable_completion.lua，dia → dian、diao），前面切分固定各查一次，
--      分数不比原首选低 COMPLETE_MARGIN 以上就排第一；输入框只显示打了的字母。
--      数字见 docs/技术评估/64-68-首屏排序.md。
--      #69：末段正好是「合法音节纠错」也认的更长音节开头（jiu'dia：dia 也是 dai 的换位，
--      quiet_correction_legal.lua 里标 open 的），原生首选多半成了纠错（就带），上面的 di'a 拆分
--      不出现，或者被上面 2 的零声母合并（jiu'di'a → jiu'dia）拿去当首选。照样按 dia 补全（酒店），
--      补全候选排在那个首选后面，谁第一由 quiet_correction_guard 的 LEGAL_MODE 定。
--   4. #74 末段已是合法音节、又是更长音节的开头（nin'ha → 您好、bo'wu'gua → 博物馆），按补全再查，见 extend_tail。
-- 不动的情况：没有歧义的输入；原生首选是用户词库学过的词；末尾明确打了 '；
-- 不在组合末尾的段。最近选择（quiet_rank）、#57 纠错记忆、#48 金刚区、置顶规则都在
-- 后面的过滤器里，照旧优先。不复制候选：排上来的都是原生对象，选择和学习不变。
local M = {}

-- 余量（自然对数分数）。nil = 这一类不换。
local MARGINS = {
  g = {alone = 1.0, phrase = 0.0, span = 10.0},
  n = {alone = 6.0, phrase = nil, span = 4.0},
}
local ALT_SCAN = 8       -- 新查询里最多看几个整段候选
-- #67 没打完的末音节：最多补全成几个音节各查一次、第二个音节至少要有第一个的多少分量、
-- 补全后的分数至少要比原首选高多少。
local COMPLETE_MAX = 2
local COMPLETE_RATIO = 0.2
local COMPLETE_MARGIN = -3.0
-- 补满首屏（像微信输入法 buto → 不同 不通 不投…那样）：补全的候选除首选外最多再出几条；每个补全最多再收几条；
-- 补全音节最多再多看几个、分量至少多少。
local COMPLETE_EXTRA_TOTAL = 4
local COMPLETE_EXTRA = 2
local COMPLETE_EXTRA_OPTIONS = 1
local COMPLETE_EXTRA_RATIO = 0.05
local COMPLETE_EXTRA_GAP = 4.0  -- 比补全首选低这么多以上的不出（qidinenglia 不出「其低能量」）
-- #74 末段是合法音节但没打完：最多补成几个更长音节各查一次；补全后的分数至少要比原首选高多少；
-- 原首选末尾是句末语气字（呢 哟 呀 么 哈…）时余量大得多（推荐您去观前街哟 不改成「…有」）。
local EXTEND_MAX = 2
local EXTEND_MARGIN = 4.0
local EXTEND_PARTICLE_MARGIN = 14.0
local PARTICLES = {}
for _, code in utf8.codes("呢哟呀么吗吧啦哇嘛哈啊哦喔噢呗咯喽嘞") do PARTICLES[utf8.char(code)] = true end
local HEAD_SCAN = 6     -- 零声母拆分：原生前几个候选里找不拆的
local MERGE_MARGIN = 10  -- 零声母拆分：不拆的那条分数最多比首选低这么多

M.MARGINS, M.MERGE_MARGIN = MARGINS, MERGE_MARGIN
M.COMPLETE_MAX, M.COMPLETE_RATIO, M.COMPLETE_MARGIN = COMPLETE_MAX, COMPLETE_RATIO, COMPLETE_MARGIN

-- #69 合法音节纠错里标 open 的串（dia、lia），由 scripts/generate_pinyin_corrections.py 生成。
local legal_table = nil
local function legal_open(text)
  if legal_table == nil then
    local ok, value = pcall(require, "quiet_correction_legal")
    legal_table = ok and type(value) == "table" and value or {}
  end
  return text ~= nil and legal_table[text] == "open"
end

local completions, syllables = nil, nil
local function load_completion()
  if completions == nil then
    local ok, value = pcall(require, "quiet_syllable_completion")
    local valid = ok and type(value) == "table"
    completions = valid and type(value.completions) == "table" and value.completions or {}
    syllables = valid and type(value.syllables) == "table" and value.syllables or {}
  end
end
local function completion_table() load_completion(); return completions end
local function syllable_table() load_completion(); return syllables end

function M.init(env)
  local context = env.engine.context
  env.native = Component.ScriptTranslator(env.engine, "translator", "script_translator")
  env.native:set_memorize_callback(function(native, entry)
    if context:get_property("quiet_pause_learning") == "1" then return false end
    return native:memorize(entry)
  end)
end

-- weight（对数分数）、种类、最后一个词的字节长度（只有整句有）。
local function native_score(candidate)
  local ok, weight, kind, last = pcall(function()
    local kind = candidate:get_dynamic_type()
    if kind == "Phrase" then return candidate:to_phrase().weight, kind, nil end
    if kind == "Sentence" then
      local sentence = candidate:to_sentence()
      local lengths = sentence.word_lengths
      return sentence.weight, kind, type(lengths) == "table" and lengths[#lengths] or nil
    end
    return nil
  end)
  if ok then return weight, kind, last end
  return nil
end

-- 候选的切分：' 分隔，ü 还原成 v。
local function chunks(candidate)
  local preedit = candidate.preedit
  if not preedit or preedit == "" then return nil end
  return (preedit:gsub("ü", "v"):gsub(" ", "'"))
end

-- 1. -ng / -n 拆简拼：返回新查到的候选（已改成覆盖原输入），或 nil。
local function split_tail(env, segment, first, chunked)
  local letter = chunked:match("[aeiouv]ng$") and "g" or chunked:match("[aeiouv]n$") and "n"
  if not letter then return nil end
  local first_weight = native_score(first)
  if not first_weight then return nil end
  local alt = chunked:sub(1, -2) .. "'" .. letter
  local stream = env.native:query(alt, segment)
  if not stream then return nil end
  local full = segment.start + #alt
  local scanned = 0
  for candidate in stream:iter() do
    scanned = scanned + 1
    if candidate._end ~= full or scanned > ALT_SCAN then return nil end
    if chunks(candidate) == alt then
      local weight, kind, last = native_score(candidate)
      if not weight then return nil end
      local class = kind == "Phrase" and "phrase" or last == 1 and "alone" or "span"
      local margin = MARGINS[letter][class]
      if not margin or weight <= first_weight + margin then return nil end
      candidate._end = segment._end
      if candidate.quality < first.quality then candidate.quality = first.quality end
      return candidate
    end
  end
  return nil
end

-- 2. 零声母拆分：首选是 ...xi'an，原生后面几条里有 ...xian（分数不差太多）就返回它的位置。
local function merged_tail(chunked, head)
  local before, previous, vowel = chunked:match("^(.-)([^']+)'([aoe][^']*)$")
  if not before then return nil end
  local merged = before .. previous .. vowel
  local first_weight = native_score(head[1])
  if not first_weight then return nil end
  for index = 2, #head do
    if chunks(head[index]) == merged then
      local weight = native_score(head[index])
      if weight and weight > first_weight - MERGE_MARGIN then return index end
      return nil
    end
  end
  return nil
end

-- 3. #67 没打完的末音节被拆成「音节 + a/e/o」（zhe'ge'jing'di'a 这个境地啊）：
--    把最后两段并起来（dia），按前缀树补全成最常用的 1～2 个完整音节（dian、diao），
--    前面的切分照原首选固定，各查一次；只认切分正好是这样的整段候选，分数超过原首选
--    COMPLETE_MARGIN 才换。输入框只显示打了的字母（zhe'ge'jing'dia），不显示补出来的 n。
local function complete_tail(env, segment, first, chunked, open_key)
  local before, key
  if open_key then
    before, key = chunked:sub(1, #chunked - #open_key), open_key
  else
    local last, vowel
    before, last, vowel = chunked:match("^(.-)([^']+)'([aeo])$")
    if not before then return nil end
    key = last .. vowel
  end
  local options = completion_table()[key]
  if not options then return nil end
  local first_weight = native_score(first)
  if not first_weight then return nil end
  local floor = first_weight + COMPLETE_MARGIN
  -- found[1] 是首选（和以前一样：每个补全只认它的第一条整段候选）；为了补满首屏（buto → 不同 不通 不投
  -- 不痛…），每个补全再多收 COMPLETE_EXTRA 条同样切分的整段候选，分数也要过同一条线。
  local found, seen = {}, {}
  for index, option in ipairs(options) do
    if index > COMPLETE_MAX + COMPLETE_EXTRA_OPTIONS or option[2] < COMPLETE_EXTRA_RATIO then break end
    local primary = index <= COMPLETE_MAX and option[2] >= COMPLETE_RATIO
    local alt = before .. option[1]
    local stream = env.native:query(alt, segment)
    if stream then
      local full = segment.start + #alt
      local scanned, taken = 0, 0
      for candidate in stream:iter() do
        scanned = scanned + 1
        if candidate._end ~= full or scanned > ALT_SCAN then break end
        if chunks(candidate) == alt and not seen[candidate.text] then
          local weight = native_score(candidate)
          if weight and weight > floor then
            seen[candidate.text] = true
            found[#found + 1] = {candidate = candidate, weight = weight, primary = primary and taken == 0}
            taken = taken + 1
            if taken > COMPLETE_EXTRA then break end
          elseif taken == 0 then
            break
          end
        end
      end
    end
  end
  local best = nil
  for index, item in ipairs(found) do
    if item.primary and (not best or item.weight > found[best].weight) then best = index end
  end
  if not best then return nil end
  local head = table.remove(found, best)
  table.sort(found, function(a, b) return a.weight > b.weight end)
  local result = {head.candidate}
  for index = 1, math.min(#found, COMPLETE_EXTRA_TOTAL) do
    if found[index].weight < head.weight - COMPLETE_EXTRA_GAP then break end
    result[#result + 1] = found[index].candidate
  end
  -- 原首选的 preedit 去掉最后一个分隔符：zhe'ge'jing'di'a → zhe'ge'jing'dia。
  local preedit = open_key and first.preedit or first.preedit:sub(1, -3) .. first.preedit:sub(-1)
  for index, candidate in ipairs(result) do
    candidate._end = segment._end
    candidate.preedit = preedit
    if index == 1 and candidate.quality < first.quality then candidate.quality = first.quality end
  end
  return result
end

-- 4. #74 末段已是合法音节、但也是更长音节的开头（nin'ha：ha → hai、hao、hang），多半其实没打完
--    （xiangjinglininha 向经理您好、bowugua 博物馆、nen 能）。照 #67：前面的切分照原首选固定，按补全表
--    补成最常用的 EXTEND_MAX 个更长音节各查一次，只认切分正好是这样的整段候选，取分数高的；比原首选高
--    EXTEND_MARGIN 以上（原首选末尾是语气字时 EXTEND_PARTICLE_MARGIN）才排第一，原首选排第二。
--    不补：末段是零声母音节（de'a 必须的啊）、不是完整音节（ni'hao'm 你好吗）。输入框只显示打了的字母，不标红。
--    #60 的 -n / -ng 拆分、#67 补全先试，它们换了首选就不再试这一条。数字见 docs/技术评估/74-75-末音节补全和首屏让位.md。
local function last_char(text)
  local offset = utf8.offset(text, -1)
  return offset and text:sub(offset) or ""
end

local function extend_tail(env, segment, first, chunked)
  local last = chunked:match("([^']+)$")
  if not last or last:match("^[aeiouv]") or not syllable_table()[last] then return nil end
  local options = completion_table()[last]
  if not options then return nil end
  local first_weight = native_score(first)
  if not first_weight then return nil end
  local floor = first_weight + (PARTICLES[last_char(first.text)] and EXTEND_PARTICLE_MARGIN or EXTEND_MARGIN)
  local before = chunked:sub(1, #chunked - #last)
  local best, best_weight, queried = nil, nil, 0
  for _, option in ipairs(options) do
    if queried >= EXTEND_MAX then break end
    if #option[1] > #last then
      queried = queried + 1
      local alt = before .. option[1]
      local stream = env.native:query(alt, segment)
      if stream then
        local full, scanned = segment.start + #alt, 0
        for candidate in stream:iter() do
          scanned = scanned + 1
          if candidate._end ~= full or scanned > ALT_SCAN then break end
          if chunks(candidate) == alt then
            local weight = native_score(candidate)
            -- 用户词库里学过的（user_phrase）分数和词库词条不在一个尺度上（学过一次的「您好」比词库的
            -- 「您好」低近 3），学过就算够，排在没学过的前面。
            if weight and candidate.type == "user_phrase" then weight = math.max(weight, floor) + 1000 end
            if weight and weight > floor and (not best_weight or weight > best_weight) then
              best, best_weight = candidate, weight
            end
            break
          end
        end
      end
    end
  end
  if not best then return nil end
  best._end = segment._end
  best.preedit = first.preedit
  if best.quality < first.quality then best.quality = first.quality end
  return best
end

-- 宿主属性 quiet_ranking_off：逗号分隔的 issue 号（"64,67"），关掉对应的改动，只给评测和耗时测试做对照。
local function feature_on(context, number)
  local off = context:get_property("quiet_ranking_off")
  return off == "" or not off:find(number, 1, true)
end
M.feature_on = feature_on

function M.func(input, segment, env)
  -- #43: u mode has no pinyin syllable; skip keyboard-swap corrections such as ugi -> 贵.
  if segment:has_tag("quiet_u") then return end
  local stream = env.native:query(input, segment)
  if not stream then return end
  local next_candidate, state = stream:iter()
  -- #60 只看组合末尾的段、纯字母、末尾不是明确的分隔符。宿主属性 quiet_segmentation=off
  -- 关掉（只给耗时测试做对照用）。
  local context = env.engine.context
  local tail = segment._end == #context.input and input:match("^[a-z']+$") ~= nil and
      input:sub(-1) ~= "'" and context:get_property("quiet_segmentation") ~= "off"
  if not tail then
    for candidate in next_candidate, state do yield(candidate) end
    return
  end
  local first = next_candidate(state)
  if not first then return end
  local head = {first}
  local chunked = first._end == segment._end and (first.type == "sentence" or first.type == "phrase") and
      chunks(first)
  -- 切分要和打的字母对得上（j/q/x/y 后打 v 显示成 u 的就对不上，不处理）。
  if chunked and (chunked:gsub("'", "")) ~= input then chunked = nil end
  if chunked then
    local ok, alt = pcall(split_tail, env, segment, first, chunked)
    local done = false
    if ok and alt then
      yield(alt)
      done = true
    elseif first.type == "sentence" then
      while #head < HEAD_SCAN do
        local candidate = next_candidate(state)
        if not candidate then break end
        head[#head + 1] = candidate
        if candidate._end ~= segment._end then break end
      end
      local merged_ok, index = pcall(merged_tail, chunked, head)
      if merged_ok and index then
        yield(table.remove(head, index)); done = true
        -- #69：并起来的末段是 open 串（jiu'di'a → jiu'dia，多半是纠错「就带」），照样补全（酒店），
        -- 补全排在它后面。
        local split = chunked:match("([^']+'[aeo])$")
        if split and legal_open((split:gsub("'", ""))) then done = false end
      end
    end
    if not done and (first.type == "sentence" or first.type == "phrase") and feature_on(context, "67") then
      local last = chunked:match("([^']+)$")
      local open_key = legal_open(last) and last or nil  -- 原生首选就是 jiu'dia（没拆开）
      local completed_ok, completed = pcall(complete_tail, env, segment, first, chunked, open_key)
      if completed_ok and completed then
        -- #69 的补全排在原首选后面（见文件头）。
        if open_key then yield(table.remove(head, 1)) end
        for _, candidate in ipairs(completed) do yield(candidate) end
        done = true
      end
    end
    if not done and (first.type == "sentence" or first.type == "phrase") and feature_on(context, "74") then
      local extended_ok, extended = pcall(extend_tail, env, segment, first, chunked)
      if extended_ok and extended then yield(extended) end
    end
  end
  for _, candidate in ipairs(head) do yield(candidate) end
  for candidate in next_candidate, state do yield(candidate) end
end

function M.fini(env)
  if not env.native then return end
  -- Lua GC need not run when a session is destroyed. Release the native DB now
  -- so explicit dictionary export/backup can open it immediately after cleanup.
  env.native:set_memorize_callback(nil)
  env.native:finish_session()
  env.native:disconnect()
  env.native = nil
end

return M
