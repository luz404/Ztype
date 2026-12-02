-- #65 上屏后联想下一个词（本地）。Original code, MIT.
--
-- 做法（只用用户自己上屏的文字，阈值按 Ztype 自己的评测调，见 docs/技术评估/65-上屏后联想.md）：
--   * 数据：用户自己上屏的相邻词（上一段 → 这一段），按两种上文记：整段（≤6 字，键 u:）和
--     上文最后 2 个字（键 t:）。存在用户目录 quiet_association.txt（只追加，定期压实），
--     最多 30000 对，180 天没再出现的删掉。另有随包的词库表 quiet_association_dict.lua。
--   * 打分：2×整段次数 + 末两字次数（超过 30 天按 60 天半衰），再加两个低先验：
--     本会话最近上屏过的词 +0.5、词库表 +0.5～0.17。只有「用户历史」部分 ≥ 4 才显示联想
--     （= 同一上文后面打过 2 次），词库和最近词单靠自己过不了阈值，只在显示时补位。
--   * 类型过滤：上一段不是纯汉字（标点、数字、英文、表情）、是人名 / 生物名 / 本地工具候选时，
--     不联想，也不当上文。
--   * #76：一次上屏的整句如果是几个词拼成的（Sentence 的 entrys，或者分几段选的），句子里相邻的词
--     也按同样的键记一对（「明天 → 去」），给 quiet_word_order 给整句加分用，联想也能用上。数据只有这一份。
--   * 和宿主的约定（会话属性）：
--       quiet_association            宿主设 "on" 才工作；"learn"（#76：联想设置关、但学习开着）只记不出；
--                                    "off"（学习关、安全输入、终端）时不学不出。
--       quiet_association_event      宿主写 "pick\t词"（用户选了联想词，宿主自己上屏的）、"undo\t上屏文字"
--                                    （#92 刚上屏的被删掉：撤掉这次记的词对）或 "break"
--                                    （光标动了、宿主直接插了标点数字、换了输入框）。
--       quiet_association_candidates 这里写出：联想词用 \t 隔开；不联想时是空串。
--     暂停学习（quiet_pause_learning=1 或暂停方案）时不学、不出。
-- 组件是 lua_processor，按键一律 kNoop（2），只为了在 init 里挂上屏通知。
local M = {}

local MAX_PAIRS = 30000
local MAX_NEXT_PER_KEY = 12
local EXPIRE_DAYS = 180
local FRESH_DAYS = 30
local HALF_LIFE_DAYS = 60
local THRESHOLD = 4
local MAX_CANDIDATES = 5
local RECENT_UNITS = 50
local MAX_UNIT_KEY = 6
local MAX_NEXT_LENGTH = 4
local BLOCKED_TYPES = {quiet_name = true, quiet_emoji = true, quiet_taxonomy = true, punct = true}

-- ---------------------------------------------------------------- 共享数据（同一个 Lua 状态里所有会话共用）

local store = nil

local function today(clock) return math.floor((clock or os.time)() / 86400) end

local function utf8_chars(text)
  local chars = {}
  for _, code in utf8.codes(text) do chars[#chars + 1] = code end
  return chars
end

-- 只收基本区汉字（一〇 也算），标点、数字、字母、表情一律不算。
local function is_han_text(text)
  if not text or text == "" then return false end
  local ok, result = pcall(function()
    for _, code in utf8.codes(text) do
      if not ((code >= 0x4E00 and code <= 0x9FFF) or code == 0x3007) then return false end
    end
    return true
  end)
  return ok and result
end

local function sub_chars(text, first, last)
  local chars = utf8_chars(text)
  local n = #chars
  if first < 0 then first = n + first + 1 end
  if last < 0 then last = n + last + 1 end
  if first < 1 then first = 1 end
  if last > n then last = n end
  local out = {}
  for i = first, last do out[#out + 1] = utf8.char(chars[i]) end
  return table.concat(out)
end

local function new_store(path, clock)
  return {path = path, clock = clock, db = {}, pairs = 0, log_lines = 0, file = nil, loaded = false}
end

local function effective(entry, day)
  local age = day - entry[2]
  if age <= FRESH_DAYS then return entry[1] end
  return entry[1] * 0.5 ^ ((age - FRESH_DAYS) / HALF_LIFE_DAYS)
end

local function set_pair(s, key, next_text, count, day)
  local nexts = s.db[key]
  if not nexts then nexts = {}; s.db[key] = nexts end
  if not nexts[next_text] then s.pairs = s.pairs + 1 end
  nexts[next_text] = {count, day}
end

local function remove_pair(s, key, next_text)
  local nexts = s.db[key]
  if nexts and nexts[next_text] then
    nexts[next_text] = nil
    s.pairs = s.pairs - 1
    if next(nexts) == nil then s.db[key] = nil end
  end
end

-- 过期的删掉；总数超上限时删分数最低的，删到上限的 90%。
local function prune(s, day)
  local all = {}
  for key, nexts in pairs(s.db) do
    for text, entry in pairs(nexts) do
      if day - entry[2] > EXPIRE_DAYS then remove_pair(s, key, text)
      else all[#all + 1] = {key, text, effective(entry, day), entry[2]} end
    end
  end
  if s.pairs > MAX_PAIRS then
    table.sort(all, function(a, b)
      if a[3] ~= b[3] then return a[3] < b[3] end
      if a[4] ~= b[4] then return a[4] < b[4] end
      if a[1] ~= b[1] then return a[1] < b[1] end
      return a[2] < b[2]
    end)
    local target = math.floor(MAX_PAIRS * 0.9)
    local i = 1
    while s.pairs > target and i <= #all do
      remove_pair(s, all[i][1], all[i][2])
      i = i + 1
    end
  end
end

local function close_file(s)
  if s.file then pcall(function() s.file:close() end) end
  s.file = nil
end

-- 整份重写（用 "w" 打开，保留宿主设好的 0600 权限）。
local function compact(s)
  if not s.path then return end
  close_file(s)
  local file = io.open(s.path, "w")
  if not file then return end
  file:write("# quiet_association 1\n")
  local keys = {}
  for key in pairs(s.db) do keys[#keys + 1] = key end
  table.sort(keys)
  local lines = 0
  for _, key in ipairs(keys) do
    local texts = {}
    for text in pairs(s.db[key]) do texts[#texts + 1] = text end
    table.sort(texts)
    for _, text in ipairs(texts) do
      local entry = s.db[key][text]
      file:write(key, "\t", text, "\t", entry[1], "\t", entry[2], "\n")
      lines = lines + 1
    end
  end
  file:close()
  s.log_lines = lines
end

local function load(s)
  if s.loaded then return end
  s.loaded = true
  if not s.path then return end
  local file = io.open(s.path, "r")
  local lines = 0
  if file then
    for line in file:lines() do
      local key, text, count, day = line:match("^([ut]:[^\t]+)\t([^\t]+)\t(%d+)\t(%d+)$")
      if key then
        set_pair(s, key, text, tonumber(count), tonumber(day))
        lines = lines + 1
      end
    end
    file:close()
  end
  s.log_lines = lines
  local before = s.pairs
  prune(s, today(s.clock))
  if s.pairs ~= before or s.log_lines > s.pairs * 2 + 1000 then compact(s) end
end

local function append(s, key, text, entry)
  if not s.path then return end
  if not s.file then
    s.file = io.open(s.path, "a")
    if not s.file then return end
  end
  s.file:write(key, "\t", text, "\t", entry[1], "\t", entry[2], "\n")
  s.file:flush()
  s.log_lines = s.log_lines + 1
  if s.log_lines > s.pairs * 2 + 1000 then compact(s) end
end

-- #92：记下这次上屏改了哪些词对（改之前的值），上屏后删掉时 M.undo_last 放回去。
local function journal_note(s, key, text)
  local j = s.journal
  if not j then return end
  local nexts = s.db[key]
  local entry = nexts and nexts[text]
  j.changes[#j.changes + 1] = {key, text, entry and {entry[1], entry[2]} or false}
end

local function learn_pair(s, key, text, day)
  local nexts = s.db[key]
  local entry = nexts and nexts[text]
  journal_note(s, key, text)
  if entry then
    entry[1] = entry[1] + 1
    entry[2] = day
  else
    if nexts then
      local count, weakest, weakest_score = 0, nil, math.huge
      for other, value in pairs(nexts) do
        count = count + 1
        local score = effective(value, day)
        if score < weakest_score or (score == weakest_score and other < weakest) then weakest, weakest_score = other, score end
      end
      if count >= MAX_NEXT_PER_KEY and weakest then journal_note(s, key, weakest); remove_pair(s, key, weakest) end
    end
    set_pair(s, key, text, 1, day)
    entry = s.db[key][text]
  end
  append(s, key, text, entry)
  -- 整库修剪删了别的词对：这次上屏就不能精确撤了。
  if s.pairs > MAX_PAIRS * 1.1 then prune(s, day); compact(s); s.journal = nil end
end

-- ---------------------------------------------------------------- 词库表（随包，懒加载一次）

local dictionary = nil
local function dict_table()
  if dictionary == nil then
    local ok, loaded = pcall(require, "quiet_association_dict")
    dictionary = ok and type(loaded) == "table" and loaded or false
  end
  return dictionary
end

-- ---------------------------------------------------------------- 会话状态和打分

-- 学到的「下一个词」：整段 ≤4 字就是整段，再长取开头 2 个字（不知道词边界，宁短勿错）。
local function next_unit(text)
  if utf8.len(text) <= MAX_NEXT_LENGTH then return text end
  return sub_chars(text, 1, 2)
end

local function context_keys(state)
  local keys = {}
  if state.prev and utf8.len(state.prev) <= MAX_UNIT_KEY then keys[#keys + 1] = {"u:" .. state.prev, 2} end
  if state.tail and utf8.len(state.tail) >= 2 then keys[#keys + 1] = {"t:" .. state.tail, 1} end
  return keys
end

-- 返回候选数组（最好的在前）；不够阈值返回空表。
function M.predict(s, state, day)
  if not state.prev then return {} end
  local scores, user = {}, {}
  for _, item in ipairs(context_keys(state)) do
    local nexts = s.db[item[1]]
    if nexts then
      for text, entry in pairs(nexts) do
        local value = item[2] * effective(entry, day)
        scores[text] = (scores[text] or 0) + value
        user[text] = (user[text] or 0) + value
      end
    end
  end
  local best_user = 0
  for _, value in pairs(user) do if value > best_user then best_user = value end end
  if best_user < THRESHOLD then return {} end
  for text in pairs(scores) do
    if state.recent_set[text] then scores[text] = scores[text] + 0.5 end
  end
  local dict = dict_table()
  local line = dict and (dict[state.prev] or (state.tail and dict[state.tail]))
  if line then
    local rank = 0
    for text in line:gmatch("[^\t]+") do
      scores[text] = (scores[text] or 0) + 0.5 * (1 - rank / 3)
      rank = rank + 1
    end
  end
  local list = {}
  for text, value in pairs(scores) do list[#list + 1] = {text, value} end
  table.sort(list, function(a, b) if a[2] ~= b[2] then return a[2] > b[2] end return a[1] < b[1] end)
  local out = {}
  for i = 1, math.min(MAX_CANDIDATES, #list) do out[i] = list[i][1] end
  return out
end

function M.new_state()
  return {prev = nil, tail = "", recent = {}, recent_set = {}}
end

function M.reset(state)
  state.prev = nil
  state.tail = ""
  state.host_tail = nil
end

-- #77：上文断开以后（换了输入框、点了鼠标），用宿主给的光标前文字（会话属性 quiet_neural_context）的最后两个字
-- 当「末两字」上文，只用来联想、不记进数据。
function M.seed_tail(state, host_text)
  if state.prev or (state.tail or "") ~= "" or not host_text or host_text == "" then return end
  local ok, tail = pcall(sub_chars, host_text, -2, -1)
  if ok and utf8.len(tail) == 2 and is_han_text(tail) then
    state.tail = tail
    state.host_tail = true
  end
end

local function remember_recent(state, text)
  local recent = state.recent
  recent[#recent + 1] = text
  state.recent_set[text] = (state.recent_set[text] or 0) + 1
  if #recent > RECENT_UNITS then
    local old = table.remove(recent, 1)
    local left = state.recent_set[old] - 1
    state.recent_set[old] = left > 0 and left or nil
  end
end

-- #76：句子里相邻的词。words 是这次上屏按词切开的（拼起来要等于 text），少于 2 个不学。
local function learn_inner(s, state, text, words, day)
  if type(words) ~= "table" or #words < 2 or table.concat(words) ~= text then return end
  local tail = state.host_tail and "" or state.tail or ""
  for i = 1, #words - 1 do
    tail = sub_chars(tail .. words[i], -2, -1)
    if is_han_text(words[i]) and is_han_text(words[i + 1]) then
      for _, item in ipairs(context_keys({prev = words[i], tail = tail})) do learn_pair(s, item[1], next_unit(words[i + 1]), day) end
    end
  end
end

-- #76：上文（一个词 prev、它前面连起来的最后两个字 tail）后面接 next_word 的分数，和联想打分一样：
-- 2×整段键 + 末两字键（都按天衰减）。没记过是 0。
function M.pair_score(s, prev, tail, next_word, day)
  local unit = next_unit(next_word)
  local total = 0
  for _, item in ipairs(context_keys({prev = prev, tail = tail})) do
    local nexts = s.db[item[1]]
    local entry = nexts and nexts[unit]
    if entry then total = total + item[2] * effective(entry, day) end
  end
  return total
end
M.next_unit = next_unit
M.sub_chars = sub_chars
M.is_han_text = is_han_text

-- 记下一次上屏（learn=false 时只更新上文、不写数据），返回新的联想候选。
-- blocked：上屏的是人名、表情这类，不当上文。words（可选，#76）：这次上屏按词切开。
function M.observe(s, state, text, learn, blocked, day, words)
  s.journal = nil
  if blocked or not is_han_text(text) then
    M.reset(state)
    return {}
  end
  local unit = next_unit(text)
  if learn then s.journal = {text = text, unit = unit, changes = {}} end
  if learn and state.prev then
    for _, item in ipairs(context_keys(state)) do
      -- #77：末两字里有从输入框读来的字时不记（输入框的文字只在内存里用）。
      if not (state.host_tail and item[1]:sub(1, 2) == "t:") then learn_pair(s, item[1], unit, day) end
    end
  end
  if learn then learn_inner(s, state, text, words, day) end
  if state.host_tail and utf8.len(text) >= 2 then state.host_tail = nil end
  if learn then remember_recent(state, unit) end
  state.prev = text
  state.tail = sub_chars(state.tail .. text, -2, -1)
  return M.predict(s, state, day)
end

-- #92 上屏后删掉：撤掉最后一次上屏记的词对（文字对得上才撤），放回上屏前的次数和日子；上文断开。
-- 只撤最后一次：每次上屏（不管学没学）都会换掉记录。
function M.undo_last(s, state, text)
  local j = s.journal
  s.journal = nil
  M.reset(state)
  if not j or j.text ~= text then return false end
  for i = #j.changes, 1, -1 do
    local change = j.changes[i]
    if change[3] then set_pair(s, change[1], change[2], change[3][1], change[3][2])
    else remove_pair(s, change[1], change[2]) end
  end
  if j.unit and state.recent[#state.recent] == j.unit then
    table.remove(state.recent)
    local left = (state.recent_set[j.unit] or 1) - 1
    state.recent_set[j.unit] = left > 0 and left or nil
  end
  if #j.changes > 0 then compact(s) end
  return true
end

-- ---------------------------------------------------------------- Rime 组件

local function user_path()
  local ok, dir = pcall(function() return rime_api.get_user_data_dir() end)
  if ok and dir and dir ~= "" then return dir .. "/quiet_association.txt" end
  return nil
end

function M.shared_store()
  if not store then store = new_store(user_path()) end
  load(store)
  return store
end

-- 测试用：换数据文件和时钟。
function M.open_store(path, clock)
  local s = new_store(path, clock)
  load(s)
  return s
end
M.today = today
M.compact = compact
M.close = close_file
M.prune = prune
M.MAX_PAIRS = MAX_PAIRS

local function enabled(env, context)
  local mode = context:get_property("quiet_association")
  return (mode == "on" or mode == "learn") and context:get_property("quiet_pause_learning") ~= "1"
    and env.engine.schema.config:get_bool("translator/enable_user_dict") ~= false
end

local function publish(context, list)
  local value = table.concat(list, "\t")
  if context:get_property("quiet_association_candidates") ~= value then
    context:set_property("quiet_association_candidates", value)
  end
end

local function blocked_commit(context)
  local ok, blocked = pcall(function()
    for _, segment in ipairs(context.composition:toSegmentation():get_segments()) do
      local candidate = segment:get_selected_candidate()
      local genuine = candidate and candidate:get_genuine()
      local kind = genuine and genuine.type or ""
      if BLOCKED_TYPES[kind] or kind:match("^quiet_local") or kind:match("^quiet_u") then return true end
    end
    return false
  end)
  return not ok or blocked
end

-- #76：这次上屏按词切开：每段选中的候选，整句（Sentence）拆成组成它的词条，其他整段算一个词。
local function sentence_of(candidate)
  local ok, sentence = pcall(function() return candidate:to_sentence() end)
  if ok and sentence then return sentence end
  ok, sentence = pcall(function() return candidate:get_genuine():to_sentence() end)
  return ok and sentence or nil
end
M.sentence_of = sentence_of

local function commit_words(context)
  local words = {}
  local ok = pcall(function()
    for _, segment in ipairs(context.composition:toSegmentation():get_segments()) do
      local candidate = segment:get_selected_candidate()
      if not candidate then words = nil; return end
      local sentence = sentence_of(candidate)
      local entrys = sentence and sentence.entrys
      if entrys and #entrys > 0 then
        for _, entry in ipairs(entrys) do words[#words + 1] = entry.text end
      else
        words[#words + 1] = candidate.text
      end
    end
  end)
  return ok and words or nil
end

local function handle(env, context, text, blocked, words)
  if not enabled(env, context) then
    if store then store.journal = nil end
    M.reset(env.state)
    publish(context, {})
    return
  end
  local s = M.shared_store()
  M.seed_tail(env.state, context:get_property("quiet_neural_context"))
  local list = M.observe(s, env.state, text, true, blocked, today(s.clock), words)
  publish(context, context:get_property("quiet_association") == "on" and list or {})
end

-- #92：这次上屏 librime 主翻译器会给用户词库记哪一条（文字 + 规范拼音 + 记之前的次数），写到会话属性
-- quiet_commit_learned（"文字\t拼 音\t次数"），宿主上屏后读走；上屏后删掉时据此把这次的 +1 撤掉。
-- 只认主翻译器自己的 Phrase / Sentence（librime Memory 记的就是这些段拼起来的整条）；有一段是别的
-- （标点、人名、表情、纠错用的读音表候选……）就不写——宁可不回滚。暂停学习时不写。
local function commit_learned(env, context)
  if context:get_property("quiet_pause_learning") == "1" or env.engine.schema.config:get_bool("translator/enable_user_dict") == false then return "" end
  if env.decoder == nil then
    local made, memory = pcall(Memory, env.engine, env.engine.schema, "quiet_phonetic")
    env.decoder = made and memory or false
  end
  if not env.decoder then return "" end
  local texts, codes, before, segments = {}, {}, 0, 0
  for _, segment in ipairs(context.composition:toSegmentation():get_segments()) do
    local candidate = segment:get_selected_candidate()
    local genuine = candidate and candidate:get_genuine()
    if not genuine then return "" end
    local kind, dynamic = genuine.type or "", genuine:get_dynamic_type()
    if kind:match("^phonetic") or kind:match("^quiet") or (dynamic ~= "Phrase" and dynamic ~= "Sentence") then return "" end
    local native = dynamic == "Phrase" and genuine:to_phrase() or genuine:to_sentence()
    local syllables = native and env.decoder:decode(native.code)
    if type(syllables) ~= "table" or #syllables ~= utf8.len(genuine.text) then return "" end
    for _, syllable in ipairs(syllables) do
      if not syllable:match("^[a-zü]+$") then return "" end
      codes[#codes + 1] = syllable
    end
    texts[#texts + 1] = genuine.text
    segments = segments + 1
    if dynamic == "Phrase" then before = tonumber(native.entry.commit_count) or 0 end
  end
  if segments == 0 then return "" end
  if segments > 1 then before = 0 end
  return table.concat(texts) .. "\t" .. table.concat(codes, " ") .. "\t" .. tostring(before)
end

function M.init(env)
  env.state = M.new_state()
  -- 只在功能开着时才读数据文件（设置关着的人不花加载时间）。
  env.commit_connection = env.engine.context.commit_notifier:connect(function(context)
    local learned_ok, learned = pcall(commit_learned, env, context)
    context:set_property("quiet_commit_learned", learned_ok and learned or "")
    local ok, err = pcall(handle, env, context, context:get_commit_text(), blocked_commit(context), commit_words(context))
    if not ok then log.error("quiet_association: " .. tostring(err)) end
  end)
  env.property_connection = env.engine.context.property_update_notifier:connect(function(context, name)
    if name ~= "quiet_association_event" then return end
    local event = context:get_property("quiet_association_event") or ""
    if event == "" then return end
    local ok, err = pcall(function()
      local pick = event:match("^pick\t(.+)$")
      local undo = event:match("^undo\t(.+)$")
      if pick then handle(env, context, pick, false)
      elseif undo then
        if store then M.undo_last(store, env.state, undo) else M.reset(env.state) end
        publish(context, {})
      else M.reset(env.state); publish(context, {}) end
    end)
    if not ok then log.error("quiet_association: " .. tostring(err)) end
    -- 清空，下一次写同样的值也会通知。
    context:set_property("quiet_association_event", "")
  end)
end

function M.fini(env)
  if env.commit_connection then env.commit_connection:disconnect() end
  if env.property_connection then env.property_connection:disconnect() end
  env.commit_connection, env.property_connection = nil, nil
  if env.decoder then pcall(function() env.decoder:disconnect() end) end
  env.decoder = nil
end

function M.func(key, env) return 2 end

return M
