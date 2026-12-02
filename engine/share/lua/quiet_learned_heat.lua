-- #94 学过的词的热度（宿主属性 quiet_learned_heat + quiet_learned_now）。Original code, MIT.
-- 宿主（src/QTSelectionMemory.m 的热度账本）每行写一条：<字母>\t<词>\t<h>\t<t>\t<次数>\t<s>\n
--   h：最后一次选时的热度（选 1 次 = 1；再选 = 旧热度 × e^(−间隔 / 1 天) + 1，连按照样加），t：那一刻（秒），
--   s：那一刻的突发热度（再选 = 旧 s × e^(−间隔 / 10 秒) + 1）。
-- 突发打折（几秒内连选不算「真想要」：间隔 1 秒连选要 2 次才到第 1，隔 1 分钟选 1 次就第 1；
-- 参数按 Ztype 自己的场景测试 tests/learned_heat_test.m 调出来的）：
--   现在的突发热度 s × e^(−距上次 / 10 秒) 还没衰减完（> 0.05）、而且 热度 − BURST_WEIGHT × 突发热度 ≤ 0.9 时，
--   当下按「刚冷」排（第 2）。BURST_WEIGHT = 0.5：1 秒后看，连选 1 次打折、2 次不打折。几十秒后就不影响。
-- quiet_learned_now 是宿主时钟的「现在」（秒，每次开始打字时设；没有就用 os.time()）。
-- 热：现在的热度 h × e^(−(now − t) / 1 天) > 0.9（指数衰减的热度；选 1 次热约 2.5 小时，相隔不久
-- 选 3 次约 1.2 天），或者距上次 < EXTEND × (1 + ln n)（n = 选过几次，连按也算；EXTEND = 0.75 天：
-- 1 次 18 小时、3 次 1.6 天、10 次 2.5 天）。只按热度公式，选 1 次 2.5 小时就冷，刚学的词第二天就排不到第 1；
-- Ztype 的词频分不出常用词的强弱，只能取一个时长：0.75 天是按 Ztype 自己的评测调出来的——用户学习回放
-- （tools/learned-heat-eval/replay.py，6,000 段）首选 45.68% → 45.72%，同时守住「误选 1 次、一天后常用词回第 1」
-- （见评估页第 4 节）。
-- 宿主属性 quiet_heat_extend（天）覆盖 EXTEND（0 = 只用公式；只给评测）。
-- quiet_core_zone 用它决定常用字词位置上学过的词排第几；账本里没有的词它照 #48 的次数规则排。
local M = {}
local MAX_PROPERTY_BYTES = 262144
local MAX_RECORDS = 4096
local DAY = 86400
local HOT = 0.9
local EXTEND = 0.75
local BURST = 10          -- 突发热度时间常数（秒）
local BURST_WEIGHT = 0.5
local BURST_FLOOR = 0.05
M.HOT, M.EXTEND, M.BURST_WEIGHT = HOT, EXTEND, BURST_WEIGHT

local cached_serialized = nil
local cached = {}

-- {[字母] = {[词] = {h = 热度, t = 秒, count = 次数}}}，按属性值缓存。
function M.parse(serialized)
  serialized = serialized or ""
  if serialized == cached_serialized then return cached end
  local result = {}
  if #serialized <= MAX_PROPERTY_BYTES then
    local records = 0
    for letters, text, h, t, count, spur in serialized:gmatch("([^\t\n]+)\t([^\t\n]+)\t([%d.]+)\t([%d.]+)\t(%d+)\t?([%d.]*)\n") do
      records = records + 1
      if records > MAX_RECORDS then break end
      local by_text = result[letters]
      if not by_text then by_text = {}; result[letters] = by_text end
      by_text[text] = {h = tonumber(h) or 0, t = tonumber(t) or 0, count = math.max(1, tonumber(count) or 1), s = tonumber(spur) or 0}
    end
  end
  cached_serialized = serialized
  cached = result
  return result
end

-- 这串字母下学过的词 → {[词] = {hot = 是否热, value = 热的给现在的热度、冷的给距上次几天, count = 次数}}；没有就是 nil。
function M.for_letters(serialized, letters, now, extend)
  local records = M.parse(serialized)[letters]
  if not records then return nil end
  now = tonumber(now) or os.time()
  extend = tonumber(extend) or EXTEND
  local out = {}
  for text, record in pairs(records) do
    local seconds = math.max(0, now - record.t)
    local days = seconds / DAY
    local heat = record.h * math.exp(-days)
    local spur = record.s * math.exp(-seconds / BURST)
    if spur > BURST_FLOOR and heat - BURST_WEIGHT * spur <= HOT then
      out[text] = {hot = false, value = 0, count = record.count, burst = true}
    elseif heat > HOT or days < extend * (1 + math.log(record.count)) then
      out[text] = {hot = true, value = heat, count = record.count}
    else
      out[text] = {hot = false, value = days, count = record.count}
    end
  end
  return out
end

-- 冷了以后最早排第几（从「刚冷」到 30 天由第 2 滑到第 4，7 天以后按次数 log 还回一部分）：
--   ramp = (e^(天数/30) − 1) / (e − 1)（天数封顶 30）；还回 = 天数 ≥ 7 时 0.833 × log(min(次数, 500)) / log(500)；
--   名次 = 2 + ⌊2 × ramp × (1 − 还回)⌋，即第 2～4。天数不知道（账本里没有）按 30 天算。
-- 按这个式子：选 1 次 14 天第 2、30 天第 4；3 次 30 天第 3；100 次 30 天第 2。冷了也不出首屏（直道 30 天后见 tests/learned_heat_test.m）。
function M.cold_place(days, count)
  days = math.min(30, math.max(0, days or 30))
  local ramp = (math.exp(days / 30) - 1) / (math.exp(1) - 1)
  local refund = 0
  if days >= 7 then
    refund = 0.833 * math.log(math.min(math.max(count or 1, 1), 500)) / math.log(500)
  end
  return 2 + math.floor(2 * ramp * (1 - refund) + 1e-9)
end

return M
