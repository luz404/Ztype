-- QuietType native candidate ranking. Original code, MIT.
-- Preserves Rime Candidate objects, so selection, pagination, and user learning
-- retain their native meanings. No glossary, filesystem, or network access.
local frequencies = require("quiet_character_frequencies")
local recent_choices = require("quiet_recent_choices")
local M = {}
local MAX_LOOKAHEAD = 256

-- #66: when a composition is committed, tell the host the segmentation of the
-- selected candidates in property quiet_commit_pattern = "<lengths>\t<text>"
-- (3,2,4,4\t这个景点). The host keys the recent choice by letters + lengths and
-- only trusts the pattern when <text> equals what it committed. Empty when a
-- selected candidate has no usable segmentation (the host then keys by letters).
local function commit_pattern(context)
  local lengths, texts = {}, {}
  local ok = pcall(function()
    for _, segment in ipairs(context.composition:toSegmentation():get_segments()) do
      local candidate = segment:get_selected_candidate()
      if not candidate then lengths = nil; return end
      local pattern = recent_choices.lengths(candidate.preedit)
      if not pattern then lengths = nil; return end
      lengths[#lengths + 1] = pattern
      texts[#texts + 1] = candidate.text
    end
  end)
  if not ok or not lengths or #lengths == 0 then return "" end
  return table.concat(lengths, ",") .. "\t" .. table.concat(texts)
end

function M.init(env)
  env.commit_connection = env.engine.context.commit_notifier:connect(function(context)
    context:set_property("quiet_commit_pattern", commit_pattern(context))
  end)
end

function M.fini(env)
  if env.commit_connection then env.commit_connection:disconnect() end
end

-- The record may carry a count (#48); quiet_core_zone keeps a choice made
-- fewer than 3 times out of the first four places when they are common words.
-- #66: a record carries the chosen candidate's segmentation; only a candidate with
-- the same text and the same segmentation comes first (recent_choices.matches).
local function recent_choice(context, spelling)
  return recent_choices.record(context:get_property("quiet_recent_choices") or "", spelling)
end

local function is_han_character(text)
  if utf8.len(text) ~= 1 then return false end
  local code = utf8.codepoint(text)
  return (code >= 0x3400 and code <= 0x4DBF) or
         (code >= 0x4E00 and code <= 0x9FFF) or
         (code >= 0x20000 and code <= 0x323AF)
end

function M.func(translation, env)
  local context = env.engine.context
  local spelling = context.input
  local key = spelling:lower():gsub("[' ]", "")
  local preferred = recent_choice(context, key)
  -- 宿主属性 quiet_ranking_off 含 66：只比文字（#66 以前的做法），给测试做对照。
  local text_only = (context:get_property("quiet_ranking_off") or ""):find("66", 1, true) ~= nil
  -- Abbreviations compete across pronunciations: use a common character prior
  -- for every consonant, without an n→你 or other manually pinned word table.
  local initial = spelling:match("^[bpmfdtnlgkhjqxrzcsyw]$") ~= nil
  if not initial and not preferred then
    for candidate in translation:iter() do yield(candidate) end
    return
  end

  local buffered = {}
  local chosen = nil
  local count = 0
  local drained = false
  local function drain()
    if initial then
      table.sort(buffered, function(a, b)
        if a.frequency ~= b.frequency then return a.frequency > b.frequency end
        return a.index < b.index
      end)
    end
    for _, entry in ipairs(buffered) do if entry.candidate.type == "quiet_custom_exact" then yield(entry.candidate) end end
    if chosen then yield(chosen.candidate) end
    for _, entry in ipairs(buffered) do if entry.candidate.type ~= "quiet_custom_exact" then yield(entry.candidate) end end
    drained = true
  end
  for candidate in translation:iter() do
    if drained then
      yield(candidate)
    else
    count = count + 1
    local entry = {candidate = candidate, index = count}
    -- Only an exact completed choice may become first. A remembered partial
    -- character cannot displace full-word candidates in another composition.
    local complete = candidate.start == 0 and candidate._end == #spelling
    if preferred and complete and not chosen and (recent_choices.matches(preferred, candidate) or text_only and candidate.text == preferred.text) then
      chosen = entry
    else
      entry.frequency = candidate.type == "quiet_custom_exact" and 1000000000 or initial and complete and is_han_character(candidate.text)
          and (frequencies[candidate.text] or 0) or -1
      buffered[#buffered + 1] = entry
    end
    if count == MAX_LOOKAHEAD or (not initial and chosen) then drain() end
    end
  end
  if not drained then drain() end
end

return M
