-- #59 本地神经重排。Original code, MIT.
-- 只在「覆盖整串输入、同样字数」的整句候选之间调序：本地字级语言模型（msime keystroke-reranker-8M，
-- Apache-2.0）结合上文给它们打分，分差超过门槛才把模型挑的那条提到第一，其余照原顺序。
-- 放在 uniquifier 之后、quiet_rank 之前：最近选择、#48 金刚区、#57 纠错记忆、置顶 / 隐藏规则都在
-- 后面的过滤器里，照旧优先。不复制候选，选中和学习照旧记原词条。
--
-- 宿主属性：
--   quiet_neural          "on" 才工作（设置里的开关，默认值见 docs/技术评估/59-本地神经重排.md）
--   quiet_neural_context  上文（同一个输入框里最近上屏的字，宿主截到 64 字）
--   quiet_neural_module   libquiet_neural.dylib 的路径（宿主在后台预载完才设；没设就不工作）
--   quiet_neural_model    模型目录（不给就用 <共享目录>/quiet_neural）
--   quiet_neural_wait     "1"：上文缓存没算好时等它（只给测试和评测用，输入法里不设）
--   quiet_neural_debug    "1"：把这次的决定写进属性 quiet_neural_last（测试用）
--   quiet_neural_tau / quiet_neural_tau_name / quiet_neural_budget_ms  覆盖门槛和限时（只给评测、测试用，输入法里不设）
-- 门控（不换）：首选不是整句（词库整词、学过的词、人名、自造词…）；首选不到 MIN_CHARS 字；
-- 前面取候选已经用了超过 BUDGET_MS；系统低电量 / 过热或最近打分偏慢；模型没加载好或缺文件；
-- 分差 ≤ TAU；分差 ≤ TAU_NAME 且组成原首选的词里有个 ≥3 字的词库词、新首选里没了（专名门控）。
--
-- #81 整句多路解码（第一阶段，见 docs/技术评估/81-整句多路解码.md「第一阶段实现」）：
--   librime 每串只留 4 条整句，而且都是最优路的小变体（woxianghetiandele 只有「我想和提案的了」的尾巴变体）。
--   libquiet_neural.dylib 里的解码器在 librime 外用同一部词典（编好的 table.bin，只读映射）和同一个 octagram
--   语法模型做更宽的 beam（每个音节边界 50→10 条），出 TOPK 条整句；和 librime 的前 LIBMAX 个整段汉字候选并成
--   一个池子，每条 s = 语法分 g + LAMBDA × 神经分（按字平均）× 字数，s 最高的比原首选（#59 之后的首选）高 TAU_G
--   以上才换；会拆掉原首选里 ≥3 字词库词的（专名门控，同上）要高 TAU_G_NAME 以上。池子里另外最多 EXTRA 条
--   librime 没有的高分整句排在第 EXTRA_AT 位起（让「我验完了」这种生成出来但排不上第一的能看到）。
--   新造的整句是 Lua 候选（type sentence），上屏时和 #38 人名一样用 Memory:update_userdict 写进用户词库
--   （整句 + 音节编码，commit 1；暂停学习时不写），之后按学过的词走原生路径（门控不动它）。
--   只管全拼：解码器拼不出整串（简拼、纠错、英文、带 ' 的）就退回上面 #59 的做法。末音节补全和 #67 / #74 一样
--   只看最后一段（补全的整句 preedit 只显示打了的字母），librime 的候选（包括 quiet_main 补全出来的）在同一个
--   音节格上强制解码打分，大家按同一把尺子比，不另外让谁。
--   宿主属性 quiet_decoder=off 关掉（只给评测和耗时对照）；quiet_decoder_lambda / _tau / _tau_name / _topk /
--   _extra 覆盖参数（只给评测）。
-- 两三字词看上文（用户 12-01 截图：上文「就以这个」打 weili 首选「威力」）：首选是覆盖整串的 2～3 字词库词
--   （Phrase，不是学过的 user_phrase）、而且有上文时，在同样字数、覆盖整串的词里按「词权重 + PHRASE_LAMBDA ×
--   神经分 × 字数」比，比原首选高 PHRASE_TAU 以上才换。没有上文不动；学过的词、置顶、#57 都在后面的过滤器里照旧优先。
--   宿主属性 quiet_phrase_context=off 关掉，quiet_phrase_tau / _lambda 覆盖参数（只给评测）。
local M = {}

local TAU = 0.5          -- 门控分差（按字平均对数概率），离线评测在偶数号一半上选的
local TAU_NAME = 1.5     -- 专名门控：组成原首选的词里有 ≥3 字的词、新首选没有它时，要求更大的分差
-- #78 分差压缩（整句评测扫下来缺省关：系数 0、不封顶，见 docs/技术评估/78-神经重排专名门控和加分压缩.md）：模型分差先封顶（MARGIN_CAP），再扣掉原首选在引擎原分（Sentence weight，
-- 按字平均）上领先的部分 × NATIVE_WEIGHT，剩下的才和 TAU / TAU_NAME 比。引擎越笃定，模型越难翻。
local MARGIN_CAP = math.huge
local NATIVE_WEIGHT = 0.0
local MIN_CHARS = 2
local MAX_POOL = 9       -- 每键最多给 9 条整句打分
local LOOKAHEAD = 24
local BUDGET_MS = 150    -- 这一键前面（取候选）已经用了这么久就不再打分

-- #81 整句多路解码（数字在偶数号句子上选，见评估页）
local LAMBDA = 2.0
local TAU_G = 6.0
local TAU_G_NAME = 16.0
local TOPK = 32
local LIBMAX = 4         -- librime 前几个整段汉字候选并进池子
local EXTRA = 2          -- librime 没有的高分整句最多再放几条进候选
local EXTRA_AT = 4       -- 从第几位起放
local EXTRA_GAP = 6.0    -- 比池子第一低这么多以上的不放
local MORE = 10          -- 其余 librime 没有的整句按 s 再放这么多条，排在第一页之后（第 MORE_AT 位起）
local MORE_AT = 10
-- 末段已是完整音节、补成更长音节的整句（ta → tai）要多高 EXTEND_MARGIN 才换（同 #74）；原首选末尾是语气字时
-- 不换（推荐您去观前街哟 不改成「…有」、这范围呢 不改成「…内」：#74 已经按原生分数管这件事，这里不再翻）。
local EXTEND_MARGIN = 4.0
local PARTICLES = {}
for _, code in utf8.codes("呢哟呀么吗吧啦哇嘛哈啊哦喔噢呗咯喽嘞") do PARTICLES[utf8.char(code)] = true end
-- 两三字词看上文
local PHRASE_LAMBDA = 2.0
local PHRASE_TAU = 3.0
local PHRASE_POOL = 6
local PHRASE_SCAN_MAX = 12

local loader = require("quiet_neural_module")

local function is_han(text)
  for _, code in utf8.codes(text) do
    if not ((code >= 0x3400 and code <= 0x4DBF) or (code >= 0x4E00 and code <= 0x9FFF) or
            (code >= 0x20000 and code <= 0x323AF)) then return false end
  end
  return true
end

local function chars(text)
  local list = {}
  for _, code in utf8.codes(text) do list[#list + 1] = utf8.char(code) end
  return list
end

-- 原首选（原生整句）里有 ≥3 字的词库词、新首选里却没有它时返回 true（专名、音译、新词常是这样被改坏的）。
-- 两种认法：① librime 的 Sentence 带着组成它的词条（entrys）；② 原首选拼的时候不一定用到长词
-- （hendagongren 很打工人 = 很 + 打工 + 人），所以再按读音查一次词库：原首选里连续 3～LONG_MAX 个字、
-- 新首选里没有的，用 quiet_phonetic 的 Memory 解出这几个字的音节，交给原生翻译器查，词库里正好有这个词就算。
-- 只在神经要换首选时才查（每次最多十几次查词），不影响平常每键的耗时。
local LONG_MAX = 4
-- 词库（尤其是大词表）里有很多带虚字的 3 字碎片（结果是、有那些、到公园、补充到），它们不是要保护的专名 / 新词。
-- 按读音查到的词，开头或结尾是这些字的不算（组成整句的 entrys 那条不受影响：恭王府、全聚德照旧）。
local EDGE_STOP = {}
for _, ch in utf8.codes("的地得了着过是在到上下里中时也把有个一和与及或就都还又去来吗呢吧啊呀哦嘛我你他她它们这那哪不没被让给对从向以使为可") do
  EDGE_STOP[utf8.char(ch)] = true
end
local PHRASE_SCAN = 12

-- 词库里有没有读音是 spelled（da'gong'ren）、字正好是 word 的整词：用原生翻译器查一次，
-- 只看前 PHRASE_SCAN 个覆盖整串的词条（Phrase，不认拼出来的整句）。
local function is_phrase(env, spelled, word)
  if env.native == nil then
    -- quiet_phonetic：和主翻译器同一套词表（quiet_pinyin.phonetic 导入同样的表）、没有用户词库，
    -- 只查不学，也不会在上屏时另开用户库事务。
    local made, native = pcall(Component.ScriptTranslator, env.engine, "quiet_phonetic", "script_translator")
    env.native = made and native or false
  end
  if not env.native then return false end
  -- 借当前段（带着翻译器认的 tag）查另一串，和 #67 quiet_main 的补全查询一样；结果的 _end = 段起点 + 串长。
  local segment = env.engine.context.composition:back()
  if not segment then return false end
  local translation = env.native:query(spelled, segment)
  if not translation then return false end
  local full = segment.start + #spelled
  local scanned = 0
  for candidate in translation:iter() do
    scanned = scanned + 1
    if scanned > PHRASE_SCAN or candidate._end ~= full then break end
    if candidate.text == word and candidate:get_dynamic_type() == "Phrase" then return true end
  end
  return false
end
local function loses_long_word(env, candidate, pick)
  local ok, lost = pcall(function()
    local sentence = candidate:to_sentence()
    if not sentence then return false end
    for _, entry in ipairs(sentence.entrys or {}) do
      local word = entry.text
      if word and (utf8.len(word) or 0) >= 3 and not pick:find(word, 1, true) then return true end
    end
    if env.memory == nil then
      local made, memory = pcall(Memory, env.engine, env.engine.schema, "quiet_phonetic")
      env.memory = made and memory or false
    end
    if not env.memory then return false end
    local syllables = env.memory:decode(sentence.code)
    local text = chars(candidate.text)
    if type(syllables) ~= "table" or #syllables ~= #text then return false end
    for length = LONG_MAX, 3, -1 do
      for start = 1, #text - length + 1 do
        local word = table.concat(text, "", start, start + length - 1)
        if not pick:find(word, 1, true) and not EDGE_STOP[text[start]] and not EDGE_STOP[text[start + length - 1]] then
          if is_phrase(env, table.concat(syllables, "'", start, start + length - 1), word) then return true end
        end
      end
    end
    return false
  end)
  return ok and lost
end

-- 原生分（Sentence / Phrase 的 weight，自然对数）。
local function native_weight(candidate)
  local ok, weight = pcall(function()
    local genuine = candidate:get_genuine()
    local kind = genuine:get_dynamic_type()
    if kind == "Sentence" then return genuine:to_sentence().weight end
    if kind == "Phrase" then return genuine:to_phrase().weight end
    return nil
  end)
  return ok and weight or nil
end
local function sentence_weight(candidate)
  local ok, kind = pcall(function() return candidate:get_genuine():get_dynamic_type() end)
  if not ok or kind ~= "Sentence" then return nil end
  return native_weight(candidate)
end

local function debug(context, value)
  if context:get_property("quiet_neural_debug") == "1" then context:set_property("quiet_neural_last", value) end
end

local function number(context, name, default)
  return tonumber(context:get_property(name)) or default
end

-- ---------------------------------------------------------------- 学习（同 #38 人名）
local function learning_paused(env, context)
  if context:get_property("quiet_pause_learning") == "1" then return true end
  return not env.engine.schema.config:get_bool("translator/enable_user_dict")
end

local function release_memory(env)
  local memory = env.learn_memory
  env.learn_memory = nil
  if memory then pcall(function() memory:disconnect() end) end
end

-- 上屏时选的是解码器造的整句，就写进主用户词库（整句 + 音节编码，commit 1），和原生 Sentence 上屏一样。
-- Memory 留到下一次出候选再断开（理由见 quiet_names.lua 的 learn：断开会提交主翻译器这次上屏开的事务）。
local function learn(env, context)
  local offered = env.offered
  env.offered = {}
  if next(offered) == nil or learning_paused(env, context) then return end
  local picks = {}
  for _, segment in ipairs(context.composition:toSegmentation():get_segments()) do
    local candidate = segment:get_selected_candidate()
    local genuine = candidate and candidate:get_genuine()
    if genuine and genuine.type == "sentence" and genuine:get_dynamic_type() ~= "Sentence" then
      local code = offered[genuine.start .. ":" .. genuine._end .. ":" .. genuine.text]
      if code then picks[#picks + 1] = {text = genuine.text, code = code} end
    end
  end
  if #picks == 0 then return end
  release_memory(env)
  local memory = Memory(env.engine, env.engine.schema, "translator")
  if not memory then return end
  env.learn_memory = memory
  for _, pick in ipairs(picks) do
    local entry = DictEntry()
    entry.text = pick.text
    entry.custom_code = pick.code .. " "
    pcall(function() memory:update_userdict(entry, 1, "") end)
  end
end

function M.init(env)
  env.offered = {}
  env.commit_connection = env.engine.context.commit_notifier:connect(function(context)
    local ok, err = pcall(learn, env, context)
    if not ok then
      env.offered = {}
      log.error("quiet_neural: " .. tostring(err))
    end
  end)
end

-- ---------------------------------------------------------------- 解码器的文件
local function file_exists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

local function decoder_paths(env)
  if env.decoder_paths == nil then
    local user, shared = "", ""
    pcall(function() user = rime_api.get_user_data_dir() or "" end)
    pcall(function() shared = rime_api.get_shared_data_dir() or "" end)
    local table_path, schema_path = nil, nil
    for _, dir in ipairs({user .. "/build", shared .. "/build"}) do
      if not table_path and file_exists(dir .. "/quiet_lexicon.table.bin") then table_path = dir .. "/quiet_lexicon.table.bin" end
      if not schema_path and file_exists(dir .. "/quiet_pinyin.schema.yaml") then schema_path = dir .. "/quiet_pinyin.schema.yaml" end
    end
    if not schema_path and file_exists(shared .. "/quiet_pinyin.schema.yaml") then schema_path = shared .. "/quiet_pinyin.schema.yaml" end
    env.decoder_paths = (table_path and schema_path) and {table_path, schema_path} or false
  end
  return env.decoder_paths
end

local function han_count(text)
  if not is_han(text) then return nil end
  return utf8.len(text)
end

function M.func(translation, env)
  local context = env.engine.context
  release_memory(env)
  env.offered = {}
  if context:get_property("quiet_neural") ~= "on" then
    for candidate in translation:iter() do yield(candidate) end
    return
  end
  local nr = loader.get(context)
  if not nr then
    debug(context, "module")
    for candidate in translation:iter() do yield(candidate) end
    return
  end
  local model_dir = context:get_property("quiet_neural_model")
  if model_dir == "" then model_dir = rime_api.get_shared_data_dir() .. "/quiet_neural" end
  local wait = context:get_property("quiet_neural_wait") == "1"
  local tau = number(context, "quiet_neural_tau", TAU)
  local tau_name = number(context, "quiet_neural_tau_name", TAU_NAME)
  local budget = number(context, "quiet_neural_budget_ms", BUDGET_MS)
  local cap = number(context, "quiet_neural_cap", MARGIN_CAP)
  local native_w = number(context, "quiet_neural_native", NATIVE_WEIGHT)
  local input = context.input
  local decoder_on = context:get_property("quiet_decoder") ~= "off" and nr.decode ~= nil and input:match("^[a-z]+$") ~= nil
  local phrase_on = context:get_property("quiet_phrase_context") ~= "off"
  local state = nr.load(model_dir)
  local paths = decoder_on and decoder_paths(env) or false
  local decoder_state = paths and nr.decoder(paths[1], paths[2]) or "missing"
  -- 上文变了就让后台去算缓存（这一键不等，下一键就能用）；测试 / 评测要等就等。
  local context_text = context:get_property("quiet_neural_context")
  local status = nr.context(context_text)
  if wait and (state == "loading" or status == "pending" or decoder_state == "loading") then
    nr.wait(5000)
    state = nr.load(model_dir)
    status = nr.context(context_text)
    if paths then decoder_state = nr.decoder(paths[1], paths[2]) end
  end
  if decoder_state ~= "ready" then decoder_on = false end
  local input_length = #input
  local has_context = context_text:match("%S") ~= nil

  -- 先收前 LOOKAHEAD 个候选，决定之后一次放出，后面的直接放行。
  --   first59：#59 的池子（和首选同字数的整句，首选得是覆盖整串的整句）
  --   base：首选覆盖整串就是首选，否则是第一个覆盖整串的候选（#68 quiet_screen 会把它换到第一）；它是整句才解码。
  --   lib：前 LIBMAX 个覆盖整串的汉字候选（并进解码池子）
  --   phrase：两三字词看上文的池子
  local buffered, pool, texts, seen = {}, {}, {}, {}
  local lib, lib_index, lib_buffer = {}, {}, {}   -- lib[slot] = 文字；lib_index[buffered 下标] = slot；lib_buffer[slot] = buffered 下标
  local phrase, phrase_texts = {}, {}
  local top_length, eligible, done = nil, true, false
  local base, base_ok, phrase_ok = nil, false, false

  local function whole(candidate) return candidate.start == 0 and candidate._end == input_length end

  -- #59：同字数整句之间按神经分（scores 和 texts 一一对应）。返回选中的 buffered 下标（或 nil）和原因。
  local function decide59(scores)
    local best = 1
    for i = 2, #scores do if scores[i] > scores[best] then best = i end end
    local margin = math.min(scores[best] - scores[1], cap)
    if best ~= 1 and native_w > 0 then
      local first_weight, best_weight = sentence_weight(buffered[pool[1]]), sentence_weight(buffered[pool[best]])
      local chars_count = utf8.len(texts[1]) or 1
      if first_weight and best_weight and first_weight > best_weight then
        margin = margin - native_w * (first_weight - best_weight) / chars_count
      end
    end
    if best == 1 then return nil, "kept" end
    if margin <= tau then return nil, string.format("margin %.3f", margin) end
    if margin <= tau_name and loses_long_word(env, buffered[1], texts[best]) then return nil, string.format("name %.3f", margin) end
    return pool[best], string.format("moved %d %.3f", best, margin)
  end

  -- #81：解码。返回 {pick = buffered 下标或新候选, extras = {新候选…}, reason}。
  local function decode(choice59)
    local lambda = number(context, "quiet_decoder_lambda", LAMBDA)
    local tau_g = number(context, "quiet_decoder_tau", TAU_G)
    local tau_g_name = number(context, "quiet_decoder_tau_name", TAU_G_NAME)
    local extra_n = number(context, "quiet_decoder_extra", EXTRA)
    local items, scored = env.decoded, env.decoded_lib
    if not items then return nil end
    local function s_of(g, n, text)
      if not g or not n then return nil end
      return g + lambda * n * (utf8.len(text) or 1)
    end
    -- 原首选：#59 换过就是它换上来的，否则是 base。
    local first_index = choice59 or base
    local first_slot = lib_index[first_index]
    local first_s = first_slot and s_of(scored[first_slot].g, scored[first_slot].n, lib[first_slot]) or nil
    if not first_s then return {reason = "dec base", extras = {}, more = {}} end
    local best_s, best_item, best_lib = first_s, nil, nil
    local known = {}
    for _, candidate in ipairs(buffered) do known[candidate.text] = true end
    for slot, text in ipairs(lib) do
      if slot <= LIBMAX then
        local s = s_of(scored[slot].g, scored[slot].n, text)
        if s and s > best_s then best_s, best_item, best_lib = s, nil, slot end
      end
    end
    local fresh = {}
    for _, item in ipairs(items) do
      local s = s_of(item.g, item.n, item.text)
      if s and not known[item.text] then
        fresh[#fresh + 1] = {item = item, s = s}
        if s > best_s then best_s, best_item, best_lib = s, item, nil end
      end
    end
    local result = {extras = {}}
    local margin = best_s - first_s
    local pick_text = best_item and best_item.text or best_lib and lib[best_lib] or nil
    local need = tau_g
    if best_item and best_item.completion == 2 then
      local last = lib[first_slot]:sub(utf8.offset(lib[first_slot], -1) or 1)
      need = PARTICLES[last] and math.huge or need + EXTEND_MARGIN
    end
    if not pick_text then result.reason = "dec kept"
    elseif margin <= need then result.reason = string.format("dec margin %.2f", margin)
    elseif margin <= tau_g_name and loses_long_word(env, buffered[first_index], pick_text) then
      result.reason = string.format("dec name %.2f", margin)
    else
      result.reason = string.format("dec moved %s %.2f", best_item and ("b" .. best_item.beam) or ("l" .. best_lib), margin)
      if best_item then result.pick_item = best_item else result.pick_index = lib_buffer[best_lib] end
    end
    -- librime 没有的高分整句（不含已选的），按 s 从高到低。
    table.sort(fresh, function(a, b) return a.s > b.s end)
    local top_s = math.max(first_s, fresh[1] and fresh[1].s or first_s)
    result.more = {}
    for _, f in ipairs(fresh) do
      if f.item ~= result.pick_item then
        if #result.extras < extra_n and f.s >= top_s - EXTRA_GAP then result.extras[#result.extras + 1] = f.item
        elseif #result.more < MORE then result.more[#result.more + 1] = f.item end
      end
    end
    return result
  end

  local function make_candidate(item, quality)
    local candidate = Candidate("sentence", 0, input_length, item.text, "")
    candidate.preedit = item.preedit
    candidate.quality = quality
    env.offered["0:" .. input_length .. ":" .. item.text] = item.code
    return candidate
  end

  local function decide()
    local choice, reason, scores59 = nil, nil, nil
    env.decoded, env.decoded_lib = nil, nil
    -- 1. 解码（和 #59 用同一份神经分）。
    if decoder_on and base_ok and state == "ready" and status == "ready" then
      if nr.since_mark() <= budget then
        local opts = {topk = number(context, "quiet_decoder_topk", TOPK), wait = wait}
        local items, scored = nr.decode(input, lib, opts)
        if items then env.decoded, env.decoded_lib = items, scored end
      end
    end
    -- 2. #59。
    if not eligible then reason = "gate"
    elseif #pool < 2 then reason = "pool"
    elseif state ~= "ready" then reason = state
    elseif nr.since_mark() > budget and not env.decoded then reason = "budget"
    elseif status ~= "ready" then reason = "context"
    else
      if env.decoded and context:get_property("quiet_decoder_n59") == "trie" then
        scores59 = {}
        for i = 1, #pool do
          local slot = lib_index[pool[i]]
          local n = slot and env.decoded_lib[slot].n
          if not n then scores59 = nil break end
          scores59[i] = n
        end
      end
      local why = nil
      if not scores59 then scores59, why = nr.score(texts) end
      if not scores59 then reason = why or "score"
      else choice, reason = decide59(scores59) end
    end
    -- 3. 解码器挑首选、补候选。
    local result = env.decoded and decode(choice) or nil
    -- 解码器真的跑了才在原因后面加「| dec …」（没跑的原因 = #59 自己的原因，测试按它判断降级）。
    debug(context, result and (reason .. " | " .. result.reason) or reason)
    local order = {}
    local quality = buffered[base or 1].quality
    if result and result.pick_item then order[#order + 1] = make_candidate(result.pick_item, quality)
    elseif result and result.pick_index then order[#order + 1] = buffered[result.pick_index] end
    local used = {}
    if result and result.pick_index then used[result.pick_index] = true end
    if choice and not used[choice] then order[#order + 1] = buffered[choice]; used[choice] = true end
    for index, candidate in ipairs(buffered) do
      if not used[index] then order[#order + 1] = candidate end
    end
    if result and #result.more > 0 then
      local at = math.min(MORE_AT, #order + 1)
      for k, item in ipairs(result.more) do table.insert(order, at + k - 1, make_candidate(item, quality)) end
    end
    if result and #result.extras > 0 then
      local at = math.min(EXTRA_AT, #order + 1)
      for k, item in ipairs(result.extras) do table.insert(order, at + k - 1, make_candidate(item, quality)) end
    end
    for _, candidate in ipairs(order) do yield(candidate) end
    done = true
  end

  -- 两三字词看上文：首选是 2～3 字词库词、有上文。按「词权重 + λ × 神经分 × 字数」比。
  local function decide_phrase()
    local lambda = number(context, "quiet_phrase_lambda", PHRASE_LAMBDA)
    local ptau = number(context, "quiet_phrase_tau", PHRASE_TAU)
    local reason = nil
    local pick = nil
    if #phrase < 2 then reason = "phrase pool"
    elseif state ~= "ready" then reason = "phrase " .. state
    elseif status ~= "ready" then reason = "phrase context"
    elseif nr.since_mark() > budget then reason = "phrase budget"
    else
      local scores, why = nr.score(phrase_texts)
      if not scores then reason = "phrase " .. (why or "score")
      else
        local function s_of(i)
          local w = native_weight(buffered[phrase[i]])
          if not w or not scores[i] then return nil end
          return w + lambda * scores[i] * (utf8.len(phrase_texts[i]) or 1)
        end
        local first_s = s_of(1)
        local best, best_s = 1, first_s
        for i = 2, #scores do
          local s = s_of(i)
          if s and best_s and s > best_s then best, best_s = i, s end
        end
        if not first_s then reason = "phrase weight"
        elseif best == 1 then reason = "phrase kept"
        elseif best_s - first_s <= ptau then reason = string.format("phrase margin %.2f", best_s - first_s)
        else pick = phrase[best]; reason = string.format("phrase moved %d %.2f", best, best_s - first_s) end
      end
    end
    debug(context, reason)
    if pick then yield(buffered[pick]) end
    for index, candidate in ipairs(buffered) do
      if index ~= pick then yield(candidate) end
    end
    done = true
  end

  for candidate in translation:iter() do
    if done then
      yield(candidate)
    else
      buffered[#buffered + 1] = candidate
      local index = #buffered
      local is_whole = whole(candidate)
      local count = is_whole and han_count(candidate.text) or nil
      if index == 1 then
        top_length = utf8.len(candidate.text)
        eligible = is_whole and candidate.type == "sentence" and top_length ~= nil and top_length >= MIN_CHARS and
            is_han(candidate.text)
        pool[1], texts[1], seen[candidate.text] = 1, candidate.text, true
        phrase_ok = phrase_on and has_context and is_whole and candidate.type == "phrase" and count ~= nil and
            count >= 2 and count <= 3
        if phrase_ok then phrase[1], phrase_texts[1] = 1, candidate.text end
      elseif eligible and is_whole and utf8.len(candidate.text) == top_length and not seen[candidate.text] and is_han(candidate.text) and
          #pool < MAX_POOL then
        pool[#pool + 1], texts[#texts + 1], seen[candidate.text] = index, candidate.text, true
      end
      if phrase_ok and index > 1 and index <= PHRASE_SCAN_MAX and is_whole and count == utf8.len(phrase_texts[1]) and
          #phrase < PHRASE_POOL and (candidate.type == "phrase" or candidate.type == "user_phrase") then
        local dup = false
        for _, t in ipairs(phrase_texts) do if t == candidate.text then dup = true end end
        if not dup then phrase[#phrase + 1], phrase_texts[#phrase_texts + 1] = index, candidate.text end
      end
      if base == nil and is_whole then
        base = index
        base_ok = decoder_on and count ~= nil and count >= MIN_CHARS and candidate.type == "sentence"
      end
      -- 解码池子用的 librime 候选：前 LIBMAX 个覆盖整串的汉字候选 + #59 的池子。
      if decoder_on and count and lib_index[index] == nil then
        local in59 = eligible and pool[#pool] == index
        local dup = false
        for _, t in ipairs(lib) do if t == candidate.text then dup = true end end
        if not dup and (#lib < LIBMAX or in59) and #lib < 16 then
          lib[#lib + 1] = candidate.text; lib_index[index] = #lib; lib_buffer[#lib] = index
        end
      end
      if phrase_ok then
        if index >= PHRASE_SCAN_MAX or #phrase >= PHRASE_POOL then decide_phrase() end
      elseif base ~= nil and not base_ok and not eligible then
        decide()
      elseif not decoder_on and (not eligible or #pool >= MAX_POOL) then
        decide()
      elseif #buffered >= LOOKAHEAD or (base_ok and #pool >= MAX_POOL and #lib >= LIBMAX) then
        decide()
      end
    end
  end
  if not done then
    if phrase_ok then decide_phrase() else decide() end
  end
end

function M.fini(env)
  release_memory(env)
  if env.commit_connection then env.commit_connection:disconnect() end
  env.commit_connection = nil
  env.offered = {}
  env.native, env.memory = nil, nil
end

return M
