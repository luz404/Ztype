-- Parser for the host's "quiet_recent_choices" property. Original code, MIT.
-- One record per line: <input key>\t<text>[\t<count>]\n
-- count (#48) is how many times in a row the text was chosen for this input;
-- records written before #48 have no count and mean 1.
-- #66: the input key is "<letters>|<syllable lengths>" (zhegejingdian|3,2,4,4): the
-- typed letters (no ' or spaces) plus the chunk lengths of the chosen candidate's
-- segmentation, so a choice only comes back for the same input with the same
-- segmentation. Keys written before #66 are the letters alone and still match any
-- segmentation of that input. The host keeps one record per letters: choosing another
-- text for the same letters replaces it.
-- Shared by quiet_rank (recent choice first), quiet_core_zone (#48) and quiet_main (#66).
local M = {}
local MAX_PROPERTY_BYTES = 262144
local MAX_RECORDS = 2048

local cached_serialized = nil
local cached = {}
local cached_letters = {}

-- Returns {[input key] = {text = ..., count = n, letters = ..., lengths = "3,2" | nil}}
-- and {[letters] = record}; cached per property value.
function M.parse(serialized)
  serialized = serialized or ""
  if serialized == cached_serialized then return cached, cached_letters end
  local choices, by_letters = {}, {}
  if #serialized <= MAX_PROPERTY_BYTES then
    local records = 0
    for line in serialized:gmatch("([^\n]*)\n") do
      local input, text, count = line:match("^([^\t]+)\t([^\t]+)\t?(%d*)$")
      if input then
        records = records + 1
        if records > MAX_RECORDS then break end
        local letters, lengths = input:match("^([^|]+)|([%d,]+)$")
        local record = {text = text, count = math.max(1, tonumber(count) or 1),
                        letters = letters or input, lengths = lengths}
        choices[input] = record
        -- A pattern record wins over a legacy one for the same letters.
        if not by_letters[record.letters] or lengths then by_letters[record.letters] = record end
      end
    end
  end
  cached_serialized = serialized
  cached = choices
  cached_letters = by_letters
  return choices, by_letters
end

-- The remembered record for these letters (pattern or legacy), or nil.
function M.record(serialized, letters)
  local _, by_letters = M.parse(serialized)
  return by_letters[letters]
end

-- "3,2,4,4" for a preedit zhe'ge'jing'dian (ü counts as one letter), or nil.
function M.lengths(preedit)
  if not preedit or preedit == "" then return nil end
  local lengths = {}
  for chunk in preedit:gsub("ü", "v"):gmatch("[^' ]+") do lengths[#lengths + 1] = tostring(#chunk) end
  if #lengths == 0 then return nil end
  return table.concat(lengths, ",")
end

-- Does this candidate carry the remembered segmentation? Legacy records match any.
function M.matches(record, candidate)
  if not record or candidate.text ~= record.text then return false end
  return not record.lengths or M.lengths(candidate.preedit) == record.lengths
end

-- zhegejingdian + "3,2,4,4" -> zhe'ge'jing'dian, or nil when the lengths do not add up.
function M.split(letters, lengths)
  local pieces, position = {}, 1
  for length in lengths:gmatch("%d+") do
    local n = tonumber(length)
    if n < 1 then return nil end
    pieces[#pieces + 1] = letters:sub(position, position + n - 1)
    position = position + n
  end
  if position ~= #letters + 1 then return nil end
  return table.concat(pieces, "'")
end

return M
