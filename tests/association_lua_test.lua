-- #65 quiet_association 纯 Lua 契约：打分、阈值、类型过滤、上限、过期、持久化。不开真实用户数据。
local path = debug.getinfo(1, "S").source:sub(2)
local directory = path:match("^(.*)/") or "."
package.path = directory .. "/../engine/share/lua/?.lua;" .. package.path
local A = dofile(directory .. "/../engine/share/lua/quiet_association.lua")

local function check(condition, message) if not condition then error("FAIL: " .. message, 2) end end
local function joined(list) return table.concat(list, ",") end
local tmp = os.tmpname()
os.remove(tmp)
local now = 20000 * 86400
local clock = function() return now end
local day = function() return math.floor(now / 86400) end

local s = A.open_store(tmp, clock)
local st = A.new_state()

-- 1. 没有历史：不联想（词库表单靠自己过不了阈值）。
check(#A.observe(s, st, "谢谢", true, false, day()) == 0, "no history, no association even though the dictionary knows 谢谢")
A.observe(s, st, "你", true, false, day())
A.reset(st)
-- 只打过 1 次「谢谢 你」：分数 2（整段）+ 0（末两字是 谢谢 同一个键已算在 t:）… 实际 2+1=3 < 4，不显示。
check(#A.observe(s, st, "谢谢", true, false, day()) == 0, "one occurrence stays under the threshold")
A.observe(s, st, "你", true, false, day())
A.reset(st)
-- 第 2 次之后：显示，你 在第一。
local list = A.observe(s, st, "谢谢", true, false, day())
check(list[1] == "你", "two occurrences show 你 first, got " .. joined(list))
-- 词库补位：谢谢 → 合作 / 大家 在后面（低先验）。
local hasDict = false
for _, text in ipairs(list) do if text == "大家" or text == "合作" then hasDict = true end end
check(hasDict, "dictionary fills the shown list: " .. joined(list))
check(#list <= 5, "at most 5 candidates")

-- 2. 类型过滤：标点、数字、英文、表情、人名之后不联想，并且断开上文。
for _, text in ipairs({"，", "。", "2026", "agent", "😊", "OK了"}) do
  local st2 = A.new_state()
  A.observe(s, st2, "谢谢", false, false, day())
  check(#A.observe(s, st2, text, true, false, day()) == 0, "no association after " .. text)
  check(st2.prev == nil and st2.tail == "", "context breaks after " .. text)
end
local st3 = A.new_state()
check(#A.observe(s, st3, "谢谢", true, true, day()) == 0 and st3.prev == nil, "blocked commit (name / emoji) neither predicts nor becomes context")
-- 断开后下一段不和上一段连成一对。
local before = s.pairs
local st4 = A.new_state()
A.observe(s, st4, "今天", true, false, day())
A.observe(s, st4, "。", true, false, day())
A.observe(s, st4, "下雨", true, false, day())
check(s.pairs == before, "no pair learned across punctuation")

-- 3. 不学习（learn=false）只换上文。
local st5 = A.new_state()
A.observe(s, st5, "明天", false, false, day())
A.observe(s, st5, "见", false, false, day())
check(s.db["u:明天"] == nil, "learn=false writes nothing")

-- 4. 末两字上文：长句上屏后按最后两个字联想；长段学成开头两个字。
local st6 = A.new_state()
for _ = 1, 4 do
  A.reset(st6)
  A.observe(s, st6, "我们今天一起去吃饭", true, false, day())
  A.observe(s, st6, "好不好", true, false, day())
end
A.reset(st6)
check(A.observe(s, st6, "晚上一起去吃饭", true, false, day())[1] == "好不好", "tail key 吃饭 predicts 好不好")
A.reset(st6)
A.observe(s, st6, "开会", true, false, day())
A.observe(s, st6, "我们讨论一下方案", true, false, day())
check(s.db["u:开会"]["我们"] ~= nil, "a long unit is learned as its first two characters")

-- 5. 衰减和过期：31 天后分数开始减半，181 天没出现的删掉。
local st7 = A.new_state()
for _ = 1, 2 do A.reset(st7); A.observe(s, st7, "辛苦", true, false, day()); A.observe(s, st7, "了", true, false, day()) end
A.reset(st7)
check(A.observe(s, st7, "辛苦", false, false, day())[1] == "了", "fresh pair shows")
now = now + 150 * 86400
A.reset(st7)
check(#A.observe(s, st7, "辛苦", false, false, day()) == 0, "an old pair decays below the threshold")
now = now + 40 * 86400
A.prune(s, day())
check(s.db["u:辛苦"] == nil, "181-day expiry")

-- 6. 每个上文最多 12 个后续；总数上限。
local st8 = A.new_state()
for i = 1, 20 do
  A.reset(st8); A.observe(s, st8, "测试", true, false, day()); A.observe(s, st8, utf8.char(0x4E00 + i), true, false, day())
end
local n = 0
for _ in pairs(s.db["u:测试"]) do n = n + 1 end
check(n == 12, "12 followers per context, got " .. n)

-- 7. 持久化：压实后重新打开内容一样；追加日志也能读回。
A.compact(s)
local reopened = A.open_store(tmp, clock)
check(reopened.pairs == s.pairs, "reload after compaction: " .. reopened.pairs .. " vs " .. s.pairs)
local st9 = A.new_state()
A.observe(s, st9, "上午", true, false, day()); A.observe(s, st9, "好", true, false, day())
A.close(s)
local again = A.open_store(tmp, clock)
check(again.db["u:上午"] and again.db["u:上午"]["好"], "appended pair survives a reload")
os.remove(tmp)

-- 8. 总数上限：超过 3 万对时删到九成。
local big = A.open_store(nil, clock)
local st10 = A.new_state()
for i = 1, 34000 do
  A.reset(st10)
  A.observe(big, st10, utf8.char(0x4E00 + i % 9000) .. utf8.char(0x4E00 + (i * 7) % 9000), true, false, day())
  A.observe(big, st10, utf8.char(0x5E00 + i % 3000), true, false, day())
end
check(big.pairs <= A.MAX_PAIRS * 1.1, "pair cap holds, got " .. big.pairs)

-- 9. #92 上屏后删掉：撤掉最后一次上屏记的词对（原来有的放回原次数 / 日子，原来没有的删掉），落盘后重开也一样；
-- 文字对不上、或不是最后一次上屏，都不撤。
local utmp = os.tmpname(); os.remove(utmp)
local u = A.open_store(utmp, clock)
local su = A.new_state()
A.observe(u, su, "今天", true, false, day()); A.observe(u, su, "天气", true, false, day())   -- 今天 → 天气 1 次
A.reset(su)
now = now + 3 * 86400
A.observe(u, su, "今天", true, false, day())
A.observe(u, su, "天气", true, false, day())                                                -- 今天 → 天气 第 2 次
check(u.db["u:今天"]["天气"][1] == 2, "second occurrence counted")
A.observe(u, su, "很好", true, false, day())                                                -- 天气 → 很好（新词对）
check(u.db["u:天气"] and u.db["u:天气"]["很好"], "new pair learned")
check(not A.undo_last(u, A.new_state(), "天气"), "only the last commit (很好) can be undone")
A.observe(u, su, "今天", true, false, day()); A.observe(u, su, "天气", true, false, day())
local before = u.db["u:今天"]["天气"]
check(before[1] == 3, "third occurrence")
check(A.undo_last(u, su, "天气"), "undo the last commit")
check(u.db["u:今天"]["天气"][1] == 2 and u.db["u:今天"]["天气"][2] == day(), "count back to 2")
check(su.prev == nil and su.tail == "", "context breaks after undo")
check(not A.undo_last(u, su, "天气"), "undo is one-shot")
-- 新词对：撤掉就删掉；落盘（压实）后重开一样。
A.reset(su); A.observe(u, su, "周末", true, false, day()); A.observe(u, su, "爬山", true, false, day())
check(u.db["u:周末"]["爬山"], "new pair present before undo")
check(A.undo_last(u, su, "爬山"), "undo new pair")
check(not (u.db["u:周末"] and u.db["u:周末"]["爬山"]), "new pair removed")
A.close(u)
local ureopen = A.open_store(utmp, clock)
check(not (ureopen.db["u:周末"] and ureopen.db["u:周末"]["爬山"]) and ureopen.db["u:今天"]["天气"][1] == 2, "undo persisted")
-- 句内词对（#76）也撤。
A.reset(su)
A.observe(ureopen, su, "明天去爬山", true, false, day(), {"明天", "去", "爬山"})
check(ureopen.db["u:明天"] and ureopen.db["u:明天"]["去"], "inner pair learned")
check(A.undo_last(ureopen, su, "明天去爬山"), "undo inner pairs")
check(not ureopen.db["u:明天"], "inner pair removed")
-- 不学的上屏（learn=false）也会换掉记录：之后撤不了前一次。
A.reset(su); A.observe(ureopen, su, "周末", true, false, day()); A.observe(ureopen, su, "爬山", true, false, day())
A.observe(ureopen, su, "好", false, false, day())
check(not A.undo_last(ureopen, su, "爬山"), "a later commit (even unlearned) ends the undo window")
A.close(ureopen); os.remove(utmp)

print("PASS: #92 association undo restores exact prior counts/days, removes new pairs, persists, one-shot, last-commit only; #65 association Lua: threshold (2 occurrences), dictionary/recent only fill, type filters, context break, tail-2 context, decay / 180-day expiry, 12 per context, 30000 cap, append log + compaction reload")
