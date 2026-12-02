-- #76 个人词序 / #77 光标前上文：纯 Lua 契约（quiet_association 的句内词对、pair_score、seed_tail；
-- quiet_word_order 过滤器的门控、打分、只换整句、空历史不变）。Candidate / yield 是替身，不开真实用户数据。
local path = debug.getinfo(1, "S").source:sub(2)
local directory = path:match("^(.*)/") or "."
package.path = directory .. "/../engine/share/lua/?.lua;" .. package.path
local A = require("quiet_association")
local W = dofile(directory .. "/../engine/share/lua/quiet_word_order.lua")

local function check(condition, message) if not condition then error("FAIL: " .. message, 2) end end
local now = 20000 * 86400
local clock = function() return now end
local day = function() return math.floor(now / 86400) end

-- 1. 句内词对：一次上屏的整句拆成词，相邻的词记成一对（同 #65 的键）；拼不回原文的不学。
local s = A.open_store(nil, clock)
local st = A.new_state()
A.observe(s, st, "我们明天去北京", true, false, day(), {"我们", "明天", "去", "北京"})
check(s.db["u:我们"] and s.db["u:我们"]["明天"], "u:我们 → 明天")
check(s.db["u:明天"] and s.db["u:明天"]["去"], "u:明天 → 去")
check(s.db["t:天去"] and s.db["t:天去"]["北京"], "t:天去 → 北京 (last two characters)")
check(A.pair_score(s, "明天", "明天", "去", day()) == 3, "one occurrence scores 2 (u:) + 1 (t:)")
check(A.pair_score(s, "明天", "明天", "区", day()) == 0, "unseen pair scores 0")
local before = s.pairs
A.observe(s, A.new_state(), "你好世界", true, false, day(), {"你好", "地球"})
check(s.pairs == before, "words that do not spell the commit are ignored")
A.observe(s, A.new_state(), "你好世界", false, false, day(), {"你好", "世界"})
check(s.pairs == before, "learn=false (paused / secure) writes nothing")
-- 衰减：150 天后同一对的分数变小。
local fresh = A.pair_score(s, "我们", "我们", "明天", day())
now = now + 150 * 86400
check(A.pair_score(s, "我们", "我们", "明天", day()) < fresh, "pair score decays by day")
now = now - 150 * 86400

-- 2. #77 seed_tail：断开后用宿主给的光标前文字的最后两个字当末两字上文；只用来联想、不记进数据。
local st2 = A.new_state()
A.seed_tail(st2, "今天下午我想")
check(st2.tail == "我想" and st2.host_tail, "seeded from host text")
local pairs_before = s.pairs
A.observe(s, st2, "去", true, false, day())
check(s.pairs == pairs_before, "host text is never written (no t:想去 learned from the seed)")
check(st2.host_tail, "one-character commit keeps the host flag (tail 想去 still has a host character)")
A.observe(s, st2, "看电影", true, false, day())
check(s.db["u:去"] and s.db["u:去"]["看电影"], "typed pair u:去 → 看电影 is learned")
check(not (s.db["t:想去"] and s.db["t:想去"]["看电影"]), "t: key containing a host character is not learned")
check(st2.host_tail == nil, "after a 2+ character commit the tail is all typed text")
local st3 = A.new_state()
A.seed_tail(st3, "Hello，")
check(st3.tail == "", "non-Han host tail is not used")
local st4 = A.new_state()
A.observe(s, st4, "我们", false, false, day())
A.seed_tail(st4, "别的字")
check(st4.prev == "我们", "seed only after a break (typed context wins)")

-- 3. 过滤器：替身。
local props = {}
local function context_for(input)
  return {input = input, get_property = function(_, k) return props[k] or "" end,
          set_property = function(_, k, v) props[k] = v end}
end
local function sentence(text, words, input)
  local entrys = {}
  for _, w in ipairs(words) do entrys[#entrys + 1] = {text = w} end
  return {text = text, type = "sentence", start = 0, _end = #input,
          to_sentence = function() return {entrys = entrys} end, get_genuine = function(self) return self end}
end
local function phrase(text, input, kind)
  return {text = text, type = kind or "phrase", start = 0, _end = #input,
          to_sentence = function() return nil end, get_genuine = function(self) return self end}
end
local function run(input, list, enable_user_dict)
  local ctx = context_for(input)
  local env = {engine = {context = ctx, schema = {config = {get_bool = function() return enable_user_dict ~= false end}}}}
  local out = {}
  _G.yield = function(c) out[#out + 1] = c.text end
  local i = 0
  W.func({iter = function() return function() i = i + 1; return list[i] end end}, env)
  return out
end
-- 共享的数据就是 quiet_association.shared_store()；测试里换成内存里的一份。
A.shared_store = function() return s end
local input = "womenmingtianqubeijing"
local function cands()
  return {sentence("我们明天区北京", {"我们", "明天", "区", "北京"}, input),
          sentence("我们明天去北京", {"我们", "明天", "去", "北京"}, input),
          phrase("我们", input:sub(1, 5))}
end
props = {quiet_word_order = "on", quiet_association = "learn", quiet_word_order_debug = "1"}
local out = run(input, cands())
check(out[1] == "我们明天去北京" and out[2] == "我们明天区北京" and out[3] == "我们", "learned order lifts the sentence: " .. table.concat(out, ","))
check(props.quiet_word_order_last:match("^moved 2"), "debug says moved: " .. tostring(props.quiet_word_order_last))
for _, case in ipairs({
  {"off", {quiet_word_order = "off", quiet_association = "learn"}},
  {"association off (secure / terminal / learning off)", {quiet_word_order = "on", quiet_association = "off"}},
  {"paused", {quiet_word_order = "on", quiet_association = "on", quiet_pause_learning = "1"}},
}) do
  props = case[2]
  check(run(input, cands())[1] == "我们明天区北京", case[1] .. ": original order")
end
props = {quiet_word_order = "on", quiet_association = "on"}
check(run(input, cands(), false)[1] == "我们明天区北京", "paused schema (enable_user_dict false): original order")
-- 首选不是整句（词库整词 / 学过的词 / 纠错…）：不动。
props = {quiet_word_order = "on", quiet_association = "on"}
local list = cands()
table.insert(list, 1, phrase("我们明天去北京", input, "user_phrase"))
check(run(input, list)[1] == "我们明天去北京" and run(input, cands())[1] == "我们明天去北京", "phrase first is kept")
local list2 = {phrase("某词", input), sentence("我们明天去北京", {"我们", "明天", "去", "北京"}, input)}
check(run(input, list2)[1] == "某词", "non-sentence first: untouched")
-- 空历史：一模一样。
local empty = A.open_store(nil, clock)
A.shared_store = function() return empty end
check(run(input, cands())[1] == "我们明天区北京", "empty history: original order")
-- 上文：光标前「明天」+ 学过的「明天 → 去」给只有一个词边界的整句加分。
A.shared_store = function() return s end
local input2 = "qubeijing"
local function cands2()
  return {sentence("区北京", {"区", "北京"}, input2), sentence("去北京", {"去", "北京"}, input2)}
end
props = {quiet_word_order = "on", quiet_association = "on", quiet_neural_context = "我们明天"}
check(run(input2, cands2())[1] == "去北京", "left context (last two characters) counts")
props.quiet_neural_context = "Hello"
-- 没上文时只剩「去 → 北京」的整段键 2 分（单字没有末两字键），不够门槛 3：不动。
check(run(input2, cands2())[1] == "区北京", "without left context one u: hit (2) stays under MIN_SCORE")
props.quiet_word_order_min = "2"
check(run(input2, cands2())[1] == "去北京", "threshold override (test / eval only)")

print("PASS: #76 word order Lua: sentence pairs reuse #65 keys, decay, learn=false, filter lifts learned order, off / association off / paused / " ..
      "non-sentence first untouched, empty history unchanged, left context, threshold; #77 seed_tail used for prediction only, never written")
