-- #38 人名候选（姓 + 两字名）。Original code, MIT.
--
-- 条件：当前这段拼音 = 常见姓氏读音 + 两个音节，而且这两个音节在「两字名频率表」里有。
--   * 主路首选是拼出来的句子（如 lizhenglin → 力争林）：最多 2 个人名候选插在第 2、3 位；
--   * 主路首选是整词（Phrase，如 zhangwei → 张伟）：首屏不插，排在主路前 12 个之后。
-- 打分只在人名之间比（姓氏次数 × 两字名次数），不和整句模型的分数比。
-- 数据：quiet_names_surnames.lua / quiet_names_given.lua（scripts/prepare_name_tables.py 生成）。
--
-- 学习（D1）：人名候选是普通 Lua 候选，主翻译器不会记它。上屏时（commit_notifier）
-- 如果选的是人名候选，临时开一个绑定主用户词库（translator 段）的 Memory，用
-- Memory:update_userdict 写入「李政霖 li zheng lin」（何时断开见 learn）。暂停学习
-- （quiet_pause_learning 属性为 1，或 quiet_pinyin_paused 方案 translator/enable_user_dict
-- 为 false）时不写。写入落在主翻译器这次上屏开的事务里，上屏后马上退格撤销会一起撤销。
--
-- 候选类型 quiet_name、没有 comment：#44 纠错提示只标 Phrase/Sentence，不会给它加标记；
-- preedit 写成 li'zheng'lin，拼音行照常显示。选项 quiet_disable_names 打开时不出人名。
local surnames = require("quiet_names_surnames")
local given = require("quiet_names_given")

local M = {}
local MIN_SPELLING = 4
local MAX_SPELLING = 24
local MAX_NAMES = 2          -- 用户定：最多 2 个
local NAMES_PER_SPLIT = 3    -- 每种切分取前 3 个两字名
local SURNAMES_PER_SPLIT = 2 -- 同一个读音取前 2 个姓（li → 李、黎）
local PAGE_LOOKAHEAD = 12    -- 首选是整词时，人名排在主路这么多个候选之后
local DEDUP_LOOKAHEAD = 8    -- 插第 2、3 位时，和后面这么多个主路候选去重
local TYPE = "quiet_name"

local function learning_paused(env, context)
  if context:get_property("quiet_pause_learning") == "1" then return true end
  return not env.engine.schema.config:get_bool("translator/enable_user_dict")
end

local function release_memory(env)
  local memory = env.learn_memory
  env.learn_memory = nil
  if memory then pcall(function() memory:disconnect() end) end
end

local function learn(env, context)
  local offered = env.offered
  env.offered = {}
  if next(offered) == nil or learning_paused(env, context) then return end
  local picks = {}
  for _, segment in ipairs(context.composition:toSegmentation():get_segments()) do
    local candidate = segment:get_selected_candidate()
    local genuine = candidate and candidate:get_genuine()
    if genuine and genuine.type == TYPE then
      local code = offered[genuine.start .. ":" .. genuine._end .. ":" .. genuine.text]
      if code then picks[#picks + 1] = {text = genuine.text, code = code} end
    end
  end
  if #picks == 0 then return end
  -- 只在真的要写时才开 Memory。不能常驻：第二个用户库 Memory 会在每次上屏时另开事务，
  -- 打乱主翻译器的学习和撤销。也不能写完马上断开：断开会释放它的 UserDictionary，
  -- 析构时提交数据库上正在进行的事务（就是主翻译器这次上屏开的那个），上屏后马上退格
  -- 就撤销不了。所以留到下一次出候选（用户已经开始打下一段）或会话结束时再断开
  -- （release_memory），效果和主翻译器自己下次上屏时提交一样。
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
      log.error("quiet_names: " .. tostring(err))
    end
  end)
end

function M.fini(env)
  release_memory(env)
  if env.commit_connection then env.commit_connection:disconnect() end
  env.commit_connection = nil
  env.offered = {}
end

-- 返回 {text, code, preedit} 列表，按「姓氏次数 × 两字名次数」从高到低。
-- typed：用户自己打的分隔符位置（在去掉分隔符的拼写里的字节偏移），必须落在音节边界上。
local function generate(spelling, typed)
  local results = {}
  for cut = 1, math.min(#spelling - 2, 12) do
    local family = surnames[spelling:sub(1, cut)]
    local rest = spelling:sub(cut + 1)
    local groups = family and given[rest]
    if groups then
      local family_code = family.code or spelling:sub(1, cut)
      for split, list in groups:gmatch("(%d+):([^;]+)") do
        split = tonumber(split)
        local first, second = rest:sub(1, split), rest:sub(split + 1)
        local boundaries = {[cut] = true, [cut + split] = true}
        local inner = family_code:find(" ", 1, true)
        if inner then boundaries[inner - 1] = true end
        local allowed = true
        for position in pairs(typed) do
          if not boundaries[position] then allowed = false end
        end
        local taken = 0
        for name, count in list:gmatch("([^,%d]+)(%d+)") do
          if not allowed or taken >= NAMES_PER_SPLIT then break end
          taken = taken + 1
          local code = family_code .. " " .. first .. " " .. second
          for index = 1, math.min(#family, SURNAMES_PER_SPLIT * 2), 2 do
            results[#results + 1] = {
              text = family[index] .. name,
              code = code,
              preedit = code:gsub(" ", "'"),
              score = family[index + 1] * tonumber(count),
              order = #results,
            }
          end
        end
      end
    end
  end
  table.sort(results, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.order < b.order
  end)
  return results
end

local function spelling_of(raw)
  if not raw:match("^[a-z' ]+$") then return nil end
  local spelling, typed = {}, {}
  local length = 0
  for char in raw:gmatch(".") do
    if char == "'" or char == " " then
      if length > 0 then typed[length] = true end
    else
      length = length + 1
      spelling[#spelling + 1] = char
    end
  end
  typed[length] = nil
  return table.concat(spelling), typed
end

function M.func(translation, env)
  release_memory(env)
  env.offered = {}
  local context = env.engine.context
  local input = context.input
  local next_candidate, state = translation:iter()
  local first = next_candidate(state)
  if not first then return end
  local names = {}
  local whole_word = false
  -- quiet_disable_names：关掉人名候选（测试用它比较开关前后的首屏）。
  if not context:get_option("quiet_disable_names") and first._end <= #input and #input - first.start <= MAX_SPELLING + 8 then
    local raw = input:sub(first.start + 1)
    local spelling, typed = spelling_of(raw)
    if spelling and #spelling >= MIN_SPELLING and #spelling <= MAX_SPELLING then
      names = generate(spelling, typed)
      local kind = first:get_genuine():get_dynamic_type()
      whole_word = first._end == #input and kind ~= "Sentence"
    end
  end
  if #names == 0 then
    yield(first)
    for candidate in next_candidate, state do yield(candidate) end
    return
  end
  -- 先看后面一小段主路候选，已经有的字（比如学过之后主路自己给出的李政霖）不再重复。
  local buffered = {first}
  local seen = {[first.text] = true}
  local limit = whole_word and PAGE_LOOKAHEAD or (1 + DEDUP_LOOKAHEAD)
  while #buffered < limit do
    local candidate = next_candidate(state)
    if not candidate then break end
    buffered[#buffered + 1] = candidate
    seen[candidate.text] = true
  end
  local start, finish = first.start, #input
  local made = {}
  for _, name in ipairs(names) do
    if #made >= MAX_NAMES then break end
    if not seen[name.text] then
      seen[name.text] = true
      local candidate = Candidate(TYPE, start, finish, name.text, "")
      candidate.preedit = name.preedit
      candidate.quality = first.quality
      env.offered[start .. ":" .. finish .. ":" .. name.text] = name.code
      made[#made + 1] = candidate
    end
  end
  if whole_word then
    for _, candidate in ipairs(buffered) do yield(candidate) end
    for _, candidate in ipairs(made) do yield(candidate) end
  else
    yield(first)
    for _, candidate in ipairs(made) do yield(candidate) end
    for index = 2, #buffered do yield(buffered[index]) end
  end
  for candidate in next_candidate, state do yield(candidate) end
end

return M
