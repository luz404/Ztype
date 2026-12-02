-- #43 u 模式：u + 部件拼音（ututu 垚、ushijiu 尻）或 u + 笔画（uhspn 木）。Original code, MIT.
-- 数据：quiet_radical（rime-radical-pinyin，GPL-3.0）、quiet_stroke（rime-stroke，LGPL-3.0）两个
-- 原生词典，打包时预编译；读音注释来自 quiet_char_pinyin（pinyin-data，MIT）。
--
-- quiet_custom_segmentor 把 u 开头的纯字母输入同时标成 abc 和 quiet_u，所以英文和中英混合词
-- （user、update、U盘 upan）照常由 table_translator@quiet_english 给出。这里只决定 u 模式候选
-- 排在哪：输入正好是一个完整的英文 / 混合词时英文排第一（u 模式候选质量压低），
-- 否则 u 模式候选排最前面。
-- 顺序：拆字完整匹配 → 笔画完整匹配 → 笔画前缀补全 → 拆字前缀补全；同一档按字频（词典权重）。
-- 笔画里的 d（点）按 n 处理。笔画 + 部件混打不做。
-- 候选是普通 Candidate（不是 Phrase），不进用户词库；宿主也不把它记进最近选择。
local M = {}
local MAX_INPUT = 40
local TIER_LIMIT = 120
local SCAN_LIMIT = 600
local TOP_QUALITY = 100      -- above every pinyin / English candidate (tools use 2000)
local BELOW_ENGLISH = 0.05   -- below an exact English / mixed word

local function translator(env, name)
  local ok, value = pcall(Component.Translator, env.engine, "", name)
  return ok and value or nil
end

function M.init(env)
  env.radical = translator(env, "table_translator@quiet_radical")
  env.stroke = translator(env, "table_translator@quiet_stroke")
  env.english = translator(env, "table_translator@quiet_english")
end

function M.fini(env)
  env.radical, env.stroke, env.english = nil, nil, nil
end

local readings = nil
local function reading(text)
  if readings == nil then
    local ok, value = pcall(require, "quiet_char_pinyin")
    readings = ok and type(value) == "table" and value or {}
  end
  return readings[text] or ""
end

local function is_han_character(text)
  if utf8.len(text) ~= 1 then return false end
  local code = utf8.codepoint(text)
  return (code >= 0x3400 and code <= 0x4DBF) or (code >= 0x4E00 and code <= 0x9FFF)
end

-- Collect up to TIER_LIMIT exact and TIER_LIMIT completion characters.
local function lookup(component, code, segment)
  local exact, prefix = {}, {}
  if not component or code == "" then return exact, prefix end
  local ok = pcall(function()
    local translation = component:query(code, segment)
    if not translation then return end
    local scanned = 0
    for candidate in translation:iter() do
      scanned = scanned + 1
      if scanned > SCAN_LIMIT then break end
      -- Only entries that consume the whole code (tututu 垚, not the tutu 圭 prefix match).
      if candidate._end - candidate.start == #code and is_han_character(candidate.text) then
        local bucket = candidate.type == "completion" and prefix or exact
        if #bucket < TIER_LIMIT then bucket[#bucket + 1] = candidate.text end
        if #exact >= TIER_LIMIT and #prefix >= TIER_LIMIT then break end
      end
    end
  end)
  if not ok then return {}, {} end
  return exact, prefix
end

-- True when the whole input is one complete English or mixed word (user, update, upan).
local function complete_english(env, input, segment)
  if not env.english then return false end
  local found = false
  pcall(function()
    local translation = env.english:query(input, segment)
    if not translation then return end
    local scanned = 0
    for candidate in translation:iter() do
      scanned = scanned + 1
      if scanned > 32 then break end
      if candidate.type ~= "completion" and candidate.start == segment.start and candidate._end == segment._end then
        found = true
        break
      end
    end
  end)
  return found
end

M.is_han_character = is_han_character

-- Ordered character list for the code after u. Exposed for the stub test.
function M.characters(env, code, segment)
  local radical_exact, radical_prefix = lookup(env.radical, code, segment)
  local stroke_exact, stroke_prefix = {}, {}
  if code:match("^[hspnzd]+$") then
    stroke_exact, stroke_prefix = lookup(env.stroke, (code:gsub("d", "n")), segment)
  end
  local ordered, seen = {}, {}
  for _, tier in ipairs({radical_exact, stroke_exact, stroke_prefix, radical_prefix}) do
    for _, text in ipairs(tier) do
      if not seen[text] then
        seen[text] = true
        ordered[#ordered + 1] = text
      end
    end
  end
  return ordered
end

function M.func(input, segment, env)
  if not segment:has_tag("quiet_u") or #input > MAX_INPUT or not input:match("^u[a-z]*$") then return end
  local code = input:sub(2)
  if code == "" then
    local hint = Candidate("quiet_u", segment.start, segment._end, "u", "u 模式：部件拼音，或笔画 h横 s竖 p撇 n捺(d点) z折")
    -- First, like Sogou's u hint; space then commits the letter u itself.
    hint.quality = TOP_QUALITY
    yield(hint)
    return
  end
  local characters = M.characters(env, code, segment)
  if #characters == 0 then return end
  local base = complete_english(env, input, segment) and BELOW_ENGLISH or TOP_QUALITY
  for index, text in ipairs(characters) do
    local candidate = Candidate("quiet_u", segment.start, segment._end, text, reading(text))
    candidate.quality = base - index / 10000
    yield(candidate)
  end
end

return M
