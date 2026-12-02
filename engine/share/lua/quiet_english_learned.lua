-- #45 English suggestions from the user's own frequent words. Original code, MIT.
-- The host keeps quiettype_english.json and hands eligible words over in the
-- "quiet_english_learned" property:
--   W\t<lowercase key>\t<text as committed>\t<count>\t<raw 0|1>\n
--   S\t<typed prefix>\t<text>\t<streak>\n   (chosen >= 2 times in a row there)
-- For the pending segment (plain lowercase letters, >= 2) up to two words that
-- start with it are inserted at position 2 (and 3); a word chosen repeatedly
-- under exactly this prefix goes first. Later duplicates are dropped. Runs
-- after quiet_rank and before quiet_rules, so hide/pin rules still apply.
local M = {}
local MAX_PROPERTY_BYTES = 131072
local MAX_WORDS = 1000
local MAX_INSERTED = 2

local function canonical_words()
  local ok, words = pcall(require, "quiet_english_words")
  return ok and type(words) == "table" and words or {}
end

function M.init(env)
  env.serialized = nil
  env.buckets = {}
  env.streaks = {}
  env.connection = env.engine.context.property_update_notifier:connect(function(ctx, name)
    if name == "quiet_english_learned" then ctx:refresh_non_confirmed_composition() end
  end)
end

function M.fini(env)
  if env.connection then env.connection:disconnect() end
end

local function parse(env, raw)
  env.serialized = raw
  env.buckets = {}
  env.streaks = {}
  if #raw > MAX_PROPERTY_BYTES then return end
  local words = nil
  local count = 0
  for line in raw:gmatch("([^\n]*)\n") do
    local kind, a, b, c, d = line:match("^(%u)\t([^\t]+)\t([^\t]+)\t(%d+)\t?(%d*)$")
    if kind == "W" and a:match("^[a-z][a-z0-9.+#-]*$") then
      count = count + 1
      if count > MAX_WORDS then break end
      local text = b
      if d == "1" and text == a then
        -- Letters committed as typed are lowercase; prefer the dictionary's
        -- spelling when there is one (github -> GitHub).
        words = words or canonical_words()
        local entry = words[a]
        if type(entry) == "table" and type(entry[1]) == "string" then text = entry[1] end
      end
      local first = a:sub(1, 1)
      local bucket = env.buckets[first]
      if not bucket then bucket = {}; env.buckets[first] = bucket end
      bucket[#bucket + 1] = {key = a, text = text, original = b, count = tonumber(c) or 0}
    elseif kind == "S" and a:match("^[a-z]+$") then
      env.streaks[a] = {text = b, streak = tonumber(c) or 0}
    end
  end
  for _, bucket in pairs(env.buckets) do
    table.sort(bucket, function(x, y)
      if x.count ~= y.count then return x.count > y.count end
      return x.key < y.key
    end)
  end
end

local function passthrough(translation)
  for candidate in translation:iter() do yield(candidate) end
end

function M.func(translation, env)
  local context = env.engine.context
  local raw = context:get_property("quiet_english_learned") or ""
  if raw ~= env.serialized then parse(env, raw) end
  if raw == "" then return passthrough(translation) end
  local segment = context.composition and context.composition:back()
  if not segment then return passthrough(translation) end
  local start, finish = segment.start, segment._end
  local code = context.input:sub(start + 1, finish)
  if #code < 2 or not code:match("^[a-z]+$") then return passthrough(translation) end
  local bucket = env.buckets[code:sub(1, 1)]
  if not bucket then return passthrough(translation) end

  local streak = env.streaks[code]
  local picked, seen = {}, {}
  local lead = nil
  for _, word in ipairs(bucket) do
    if word.key:sub(1, #code) == code and not seen[word.text] then
      if streak and (word.original == streak.text or word.text == streak.text) then
        lead = word.text
      elseif #picked < MAX_INSERTED then
        picked[#picked + 1] = word.text
      end
      seen[word.text] = true
    end
  end
  if lead then
    table.insert(picked, 1, lead)
    while #picked > MAX_INSERTED do table.remove(picked) end
  end
  if #picked == 0 then return passthrough(translation) end

  local inserted = {}
  for _, text in ipairs(picked) do inserted[text] = true end
  local emitted = 0
  local done = false
  local function emit_inserted(skip)
    for _, text in ipairs(picked) do
      if text ~= skip then yield(Candidate("quiet_english_learned", start, finish, text, "")) end
    end
    done = true
  end
  for candidate in translation:iter() do
    if done then
      if not (inserted[candidate.text] and candidate.start == start) then yield(candidate) end
    else
      emitted = emitted + 1
      if lead then
        -- Chosen repeatedly under this exact prefix: it leads.
        if candidate.text == lead then
          yield(candidate)
          for i = 2, #picked do yield(Candidate("quiet_english_learned", start, finish, picked[i], "")) end
          done = true
        else
          emit_inserted(nil)
          if not inserted[candidate.text] then yield(candidate) end
        end
      else
        -- Never take the first place from the existing first candidate. If
        -- it already is one of our words, keep that native candidate.
        yield(candidate)
        emit_inserted(candidate.text)
      end
    end
  end
  if not done then emit_inserted(nil) end
end

return M
