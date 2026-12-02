-- Keep the normal decoder's first choice; offer bounded pronunciation options
-- after it, ordered against the correct-spelling words by dictionary weight.
-- Original code, MIT. No candidate cloning or learning.
--
-- #40: a fixed slot 2-5 for every alternative pushed common correct-spelling
-- words down (zhengji: 政绩 7th behind 真迹/针剂/甄姬/真机). Now a static
-- alternative goes in front of a correct-spelling complete word only when its
-- own dictionary weight is at least as high (zhenji: 征集/整机/政绩 still beat
-- 针剂, so #44's corrected 政绩 stays on the first page). Learned alternatives
-- (the user chose them before) keep the slot right after the first choice.
-- Whatever is still pending is released before any partial / sentence /
-- non-dictionary candidate, and at the latest after FLUSH_AT outputs, so the
-- alternatives never fall off the first page.
local M = {}
local FLUSH_AT = 5

local function phrase_weight(candidate)
  local ok, weight = pcall(function()
    local genuine = candidate:get_genuine()
    if genuine:get_dynamic_type() ~= "Phrase" then return nil end
    return genuine:to_phrase().weight
  end)
  if ok then return weight end
  return nil
end

function M.func(translation, env)
  local pending = {}
  local emitted_primary = false
  local emitted = 0
  local seen = {}
  local input_end = #env.engine.context.input
  local function emit_once(candidate)
    -- The learned reader and static fallback can return the same text, and
    -- the main decoder can return it again later. Keep the first real native
    -- object for this input span; do not clone or merge its learning code.
    -- A shorter partial candidate with the same text is a distinct choice.
    local key = candidate.start .. ":" .. candidate._end .. ":" .. candidate.text
    if not seen[key] then
      seen[key] = true
      yield(candidate)
      emitted = emitted + 1
    end
  end
  local function release(limit)
    -- pending is in descending weight order (learned first, weight = huge).
    while #pending > 0 and (limit == nil or pending[1].weight >= limit) do
      emit_once(table.remove(pending, 1).candidate)
    end
  end
  for candidate in translation:iter() do
    if candidate.type == "phonetic" then
      -- quiet_phonetic marks learned alternatives with quality >= 100.5.
      local weight = phrase_weight(candidate)
      if candidate.quality >= 100.5 or weight == nil then weight = math.huge end
      local at = #pending + 1
      while at > 1 and pending[at - 1].weight < weight do at = at - 1 end
      table.insert(pending, at, {candidate = candidate, weight = weight})
    elseif not emitted_primary then
      emit_once(candidate)
      emitted_primary = true
      -- Learned alternatives keep the slot directly after the first choice.
      release(math.huge)
    else
      if #pending > 0 then
        local weight = phrase_weight(candidate)
        local complete = candidate.start == 0 and candidate._end >= input_end
        if emitted >= FLUSH_AT or not complete or weight == nil then
          release(nil)
        else
          release(weight)
        end
      end
      emit_once(candidate)
    end
  end
  -- If there is no main-route result, the real dictionary alternatives remain
  -- selectable. Normal compositions do supply a main candidate.
  release(nil)
end

return M
