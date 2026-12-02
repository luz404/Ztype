-- #42 Emoji 候选过滤器：用桩跑（不开引擎），只测插位、模式、版本过滤这些契约。
local path = debug.getinfo(1, "S").source:sub(2)
local directory = path:match("^(.*)/") or "."
package.path = directory .. "/../engine/share/lua/?.lua;" .. package.path
local module = dofile(directory .. "/../engine/share/lua/quiet_emoji.lua")
local data = require("quiet_emoji_data")
local MARK = "\30QTE1\31"
local emitted = {}
Candidate = function(kind, start, finish, text, comment)
  return {type = kind, start = start, _end = finish, text = text, comment = comment}
end
yield = function(candidate) emitted[#emitted + 1] = candidate end

local function run(input, texts, properties)
  emitted = {}
  local list = {}
  for _, item in ipairs(texts) do
    if type(item) == "table" then list[#list + 1] = {text = item[1], start = item[2], _end = item[3]}
    else list[#list + 1] = {text = item, start = 0, _end = #input} end
  end
  local translation = {iter = function()
    local i = 0
    return function() i = i + 1; return list[i] end
  end}
  local context = {input = input, get_property = function(_, key) return properties[key] end}
  module.func(translation, {engine = {context = context}})
  local out = {}
  for i, c in ipairs(emitted) do out[i] = c.text end
  return out, emitted
end
local system = {quiet_emoji_mode = "system", quiet_emoji_max_version = "17.0"}
local wechat = {quiet_emoji_mode = "wechat", quiet_emoji_max_version = "17.0"}

-- 普通应用：第 2 位是系统 Emoji，第 1 位不变，原第 2 位起顺延。
local out, raw = run("weixiao", {"微笑", "威校", "未消"}, system)
assert(out[1] == "微笑" and out[2] == data.system["微笑"] and out[3] == "威校" and out[4] == "未消", table.concat(out, " "))
assert(out[2] == "😊", "weixiao -> 😊, got " .. out[2])
assert(raw[2].type == "quiet_emoji" and raw[2].comment == MARK and raw[2].start == 0 and raw[2]._end == 7)
out = run("kaixin", {"开心", "开新"}, system)
assert(out[2] == "😄", "kaixin second: " .. tostring(out[2]))
-- 一个词最多 1 个表情：苹果在雾凇里有 🍎 🍏，只给第一个。
out = run("pingguo", {"苹果", "平果"}, system)
assert(out[2] == "🍎" and out[3] == "平果" and #out == 3, table.concat(out, " "))
-- 微信：给微信代码；没有代码的词给系统 Emoji。
out, raw = run("weixiao", {"微笑", "威校"}, wechat)
assert(out[1] == "微笑" and out[2] == "[微笑]" and out[3] == "威校", table.concat(out, " "))
-- 11-05：微信代码带预览 Emoji（标记后面），候选 text 仍是代码（上屏不变）；没配预览的只有标记。
assert(raw[2].comment == MARK .. "😊", "wechat preview after the marker: " .. raw[2].comment)
out, raw = run("wulian", {"捂脸"}, wechat)
assert(out[2] == "[捂脸]" and raw[2].comment == MARK .. "🤦", "[捂脸] previews 🤦")
out, raw = run("wangchai", {"旺柴"}, wechat)
assert(out[2] == "[旺柴]" and raw[2].comment == MARK, "[旺柴] has no preview, text only")
out, raw = run("pingguo", {"苹果"}, wechat)
assert(out[2] == "🍎" and raw[2].comment == MARK, "system emoji fallback has no preview")
out, raw = run("weixiao", {"微笑"}, system)
assert(raw[2].comment == MARK, "system mode has no preview")
out = run("pingguo", {"苹果", "平果"}, wechat)
assert(out[2] == "🍎", "wechat pingguo falls back to system emoji")
out = run("xiaoku", {"笑哭"}, wechat)
assert(out[2] == "[破涕为笑]", "synonym 笑哭 -> [破涕为笑]")
-- 关闭 / 没设：原样。
for _, props in ipairs({{quiet_emoji_mode = "off"}, {}}) do
  out = run("weixiao", {"微笑", "威校"}, props)
  assert(#out == 2 and out[2] == "威校", "off passes through")
end
-- 单字不给（xiao -> 笑）。
out = run("xiao", {"笑", "小", "校"}, system)
assert(#out == 3 and out[2] == "小", "single character gets no emoji")
-- 只覆盖前半段的候选不当锚点。
out = run("weixiaode", {{"微笑", 0, 7}, {"威", 0, 3}}, system)
assert(#out == 2, "partial candidate is no anchor")
-- 只看第 1 个候选：第 2 个才有表情时不给（weixin：微信 🛰️ 卫星 会让人以为是微信的表情）。
out = run("weixin", {"微信", "卫星", "微型"}, system)
assert(#out == 3 and out[2] == "卫星", "only the first candidate is an anchor: " .. table.concat(out, " "))
-- 只有一个候选也能插。
out = run("weixiao", {"微笑"}, system)
assert(#out == 2 and out[2] == "😊")
-- 版本过滤：老系统不给新 Emoji，换下一个能显示的；没有能显示的就不给。
assert(data.system["困了"]:find("@16", 1, true), "fixture: 困了 starts with an Emoji 16 face")
out = run("kunle", {"困了"}, {quiet_emoji_mode = "system", quiet_emoji_max_version = "15.1"})
assert(out[2] == "😪", "older macOS skips 🫩 (16.0): " .. tostring(out[2]))
out = run("kunle", {"困了"}, {quiet_emoji_mode = "system", quiet_emoji_max_version = "16.0"})
assert(out[2] == "🫩", "macOS with Emoji 16 shows 🫩")
assert(data.system["变形"] == "🫪@17", "fixture: 变形 only has an Emoji 17 entry")
out = run("bianxing", {"变形"}, {quiet_emoji_mode = "system", quiet_emoji_max_version = "16.0"})
assert(#out == 1, "Emoji 17 never shown below 17.0")
out = run("bianxing", {"变形"}, {quiet_emoji_mode = "system"})
assert(#out == 1, "missing max version means Emoji 14.0")
-- 数据表：单字、非汉字的词不在表里；微信代码只有文字。
for word, value in pairs(data.system) do
  assert(utf8.len(word) >= 2 and not word:find("[A-Za-z0-9]"), "system key " .. word)
  assert(value ~= "", word)
end
local codes = 0
for word, code in pairs(data.wechat) do
  codes = codes + 1
  assert(utf8.len(word) >= 2 and code:match("^%[.+%]$"), word .. " " .. code)
end
assert(codes >= 100, "wechat words " .. codes)
-- 预览只给真有的代码，值是一个 Emoji（不是文字代码），且每个能出候选的代码要么有预览、要么明确留空。
local previews, used = 0, {}
for _, code in pairs(data.wechat) do used[code] = true end
for code, preview in pairs(data.wechat_preview) do
  previews = previews + 1
  assert(code:match("^%[.+%]$") and preview ~= "" and not preview:find("[%[%]A-Za-z0-9]") and utf8.len(preview) <= 4, code .. " " .. preview)
end
assert(previews >= 80 and data.wechat_preview["[微笑]"] == "😊" and data.wechat_preview["[强]"] == "👍" and data.wechat_preview["[OK]"] == "👌" and
  data.wechat_preview["[玫瑰]"] == "🌹" and data.wechat_preview["[旺柴]"] == nil and data.wechat_preview["[社会社会]"] == nil, "preview table " .. previews)
print("Emoji Lua filter: position 2, first candidate kept, system / wechat / wechat preview / fallback, off, single character, partial span, first candidate only, version filter, data shape passed.")
