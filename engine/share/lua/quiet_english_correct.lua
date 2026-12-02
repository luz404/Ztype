-- Original QuietType code, MIT. Dictionaries retain their own licenses.
-- Bounded, one-edit English spelling correction; no network, logging or learning.
local M = {}
local alphabet = "abcdefghijklmnopqrstuvwxyz"

function M.init(env)
  env.words = require("quiet_english_words")
end

function M.func(input, segment, env)
  if not segment:has_tag("abc") or #input < 6 or #input > 24 or
      not input:match("^[a-z]+$") or env.words[input] then return end
  local matches = {}
  local function consider(code)
    if env.words[code] then matches[code] = env.words[code] end
  end
  -- One accidental extra character, one adjacent transposition, one missing
  -- character, or one substitution. At most 1,400 constant-time map lookups.
  for i = 1, #input do
    local before, after = input:sub(1, i - 1), input:sub(i + 1)
    consider(before .. after)
    if i < #input then
      consider(before .. input:sub(i + 1, i + 1) .. input:sub(i, i) .. input:sub(i + 2))
    end
    for j = 1, #alphabet do consider(before .. alphabet:sub(j, j) .. after) end
  end
  for i = 0, #input do
    for j = 1, #alphabet do
      consider(input:sub(1, i) .. alphabet:sub(j, j) .. input:sub(i + 1))
    end
  end
  local ordered = {}
  for code, value in pairs(matches) do ordered[#ordered + 1] = {code, value[1], value[2]} end
  table.sort(ordered, function(a, b)
    if a[3] ~= b[3] then return a[3] > b[3] end
    return a[1] < b[1]
  end)
  for i = 1, math.min(3, #ordered) do
    local candidate = Candidate("english_correction", segment.start, segment._end,
      ordered[i][2], "拼写纠错")
    candidate.quality = 0.9
    yield(candidate)
  end
end

return M
