-- Bounded pronunciation alternatives. Original code, MIT.
-- Main spelling/segmentation and sentence decoding remain unchanged. This
-- separate native translator returns only real complete dictionary Phrases.
-- Static fallback and the persistent Phrase language owner have no user DB.
-- Learned fallback detaches its temporary reader BEFORE yielding a candidate.
-- The main Memory alone learns the original native code exactly once.
local M = {}
local MIN_INPUT = 2
local MAX_INPUT = 36
local MAX_LOOKAHEAD = 128
local MAX_ALTERNATIVES = 4

function M.init(env)
  env.translator = Component.Translator(env.engine, "", "script_translator@quiet_phonetic")
  env.phrase_memory = Memory(env.engine, env.engine.schema, "quiet_phonetic")
end

-- #54: f/h, r/l and huang/wang are default-off, so their options mean "on"
-- (quiet_fuzzy_*); an unset option leaves them off. Keep FH_HU equal to the
-- table in scripts/generate_pinyin_corrections.py.
local FH_HU = {fa = "hua", fan = "huan", fang = "huang", fei = "hui", fen = "hun",
  feng = "hong", fo = "huo", fu = "hu"}
for source, target in pairs({fa = "hua", fan = "huan", fang = "huang", fei = "hui",
    fen = "hun", feng = "hong", fo = "huo", fu = "hu"}) do FH_HU[target] = source end

local function enabled_reading(canonical, spelling, context)
  local nasal = not context:get_option("quiet_disable_nasal")
  local retroflex = not context:get_option("quiet_disable_retroflex")
  local nl = not context:get_option("quiet_disable_nl")
  local fh = context:get_option("quiet_fuzzy_fh")
  local rl = context:get_option("quiet_fuzzy_rl")
  local hw = context:get_option("quiet_fuzzy_huangwang")
  if nasal and retroflex and nl and fh and rl and hw then return true end
  if not (nasal or retroflex or nl or fh or rl or hw) then return false end
  local positions = {[1] = true}
  for syllable in canonical:gmatch("[a-z]+") do
    local alternatives = {[syllable] = true}
    local first = syllable:sub(1, 1)
    if retroflex then
      if syllable:match("^[zcs]h") then alternatives[first..syllable:sub(3)] = true
      elseif syllable:match("^[zcs]") then alternatives[first.."h"..syllable:sub(2)] = true end
    end
    if nl and (first == "n" or first == "l") then alternatives[(first == "n" and "l" or "n")..syllable:sub(2)] = true end
    if nasal then
      if syllable:match("ng$") then alternatives[syllable:sub(1,-2)] = true
      elseif syllable:match("n$") then alternatives[syllable.."g"] = true end
    end
    if fh then
      if first == "f" or first == "h" then alternatives[(first == "f" and "h" or "f")..syllable:sub(2)] = true end
      if FH_HU[syllable] then alternatives[FH_HU[syllable]] = true end
    end
    if rl and (first == "r" or first == "l") then alternatives[(first == "r" and "l" or "r")..syllable:sub(2)] = true end
    if hw and (syllable == "huang" or syllable == "wang") then
      alternatives[syllable == "huang" and "wang" or "huang"] = true
    end
    local next_positions = {}
    for pos in pairs(positions) do for alternative in pairs(alternatives) do
      if spelling:sub(pos, pos + #alternative - 1) == alternative then next_positions[pos + #alternative] = true end
    end end
    positions = next_positions
  end
  return positions[#spelling + 1] == true
end

local function learned_candidates(input, segment, env)
  local learned = {}
  -- Paused mode excludes personalized reads as well as learning writes.
  if not env.engine.schema.config:get_bool("translator/enable_user_dict") then return learned end
  local reader = Component.Translator(env.engine, "", "script_translator@quiet_phonetic_reader")
  local ok = pcall(function()
    local stream = reader:query(input, segment)
    if not stream then return end
    local checked = 0
    for source in stream:iter() do
      checked = checked + 1
      if checked > MAX_LOOKAHEAD then break end
      if source.type == "user_phrase" and source:get_dynamic_type() == "Phrase" and
          source._end == segment._end then
        -- Copy the complete native entry, including its canonical syllable IDs.
        -- Its Phrase must use a Language that survives reader:disconnect().
        local entry = DictEntry(source:to_phrase().entry)
        local phrase = Phrase(env.phrase_memory, "user_phrase", source.start,
            source._end, entry):toCandidate()
        phrase.comment = source.comment
        learned[#learned + 1] = phrase
      end
    end
  end)
  -- A yielded coroutine can be selected immediately. Clear the reader's native
  -- Memory before any yield so it cannot write or start a second transaction.
  reader:disconnect()
  if not ok then return {} end
  return learned
end

function M.func(input, segment, env)
  if #input < MIN_INPUT or #input > MAX_INPUT or not input:match("^[a-z' ]+$") then return end
  if segment:has_tag("quiet_u") then return end -- #43 u mode: no pinyin readings
  local learned = learned_candidates(input, segment, env)
  local translation = env.translator:query(input, segment)
  if not translation and #learned == 0 then return end
  local next_static, static_state
  if translation then next_static, static_state = translation:iter() end
  local learned_index = 0
  local function next_candidate()
    learned_index = learned_index + 1
    if learned[learned_index] then return learned[learned_index] end
    return next_static and next_static(static_state) or nil
  end
  local checked, count = 0, 0
  local spelling = input:gsub("[' ]", "")
  for candidate in next_candidate do
    checked = checked + 1
    if checked > MAX_LOOKAHEAD then break end
    -- Distinguish a real dictionary Phrase from a generated Sentence, even
    -- though both carry native phonetics. Do not introduce fuzzy sentence beams
    -- or partial-prefix alternatives into an otherwise valid long composition.
    if candidate:get_dynamic_type() == "Phrase" and candidate._end == segment._end then
      -- spelling_hints exposes the dictionary's canonical code. Skip exact
      -- matches already supplied by the main translator. A one-character
      -- nasal alternative must match the exact one-syllable n/ng contrast;
      -- it cannot consume a partial multi-syllable spelling.
      local canonical = candidate.comment:gsub("[' ]", "")
      local scalar = utf8.len(candidate.text) == 1 and utf8.codepoint(candidate.text) or 0
      local single_han = (scalar >= 0x3400 and scalar <= 0x9fff) or
          (scalar >= 0x20000 and scalar <= 0x323af)
      local one_nasal = single_han and
          (canonical .. "g" == spelling or spelling .. "g" == canonical) and
          (canonical:match("n$") or canonical:match("ng$")) and
          not candidate.comment:match("%a[%s']+%a")
      if canonical ~= spelling and (utf8.len(candidate.text) >= 2 or one_nasal) and
          enabled_reading(candidate.comment, spelling, env.engine.context) then
        if count >= MAX_ALTERNATIVES and not one_nasal then break end
        -- Deliver the bounded stream to quiet_phonetic_merge first. That filter
        -- retains the original main-route first candidate, then places these
        -- optional alternatives by weight among the correct-spelling words. This is an internal routing value, not a claim that a
        -- guessed reading is more likely than a valid word or sentence.
        -- Only four alternatives enter the first-page priority group. Further
        -- single-character nasal matches remain pageable after normal results,
        -- so a valid character is not silently deleted by the preview budget.
        -- #40: learned alternatives (user_phrase from the reader) are marked
        -- with quality >= 100.5 so the merge filter keeps them right after the
        -- first choice; static ones are ordered by dictionary weight there.
        local learned_bonus = candidate.type == "user_phrase" and 0.5 or 0.0
        candidate.quality = count < MAX_ALTERNATIVES and
            (100.0 + learned_bonus + math.min(0.01, math.exp(candidate:to_phrase().weight))) or -100.0
        candidate.type = count < MAX_ALTERNATIVES and "phonetic" or "phonetic_tail"
        candidate.comment = ""
        yield(candidate) -- same native object/code/spans; never a text-only copy
        count = count + 1
        if count >= MAX_ALTERNATIVES and not one_nasal then break end
      end
    end
  end
end

return M
