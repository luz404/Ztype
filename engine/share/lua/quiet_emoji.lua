-- #42 Emoji 候选。Original code, MIT（数据表 quiet_emoji_data.lua 派生自雾凇，GPL-3.0）。
--
-- 宿主通过会话属性告诉这里用哪种表情（只在没有正在输入的拼音时改）：
--   quiet_emoji_mode         off（或空） / system（系统 Emoji 😊） / wechat（微信文字代码 [微笑]）
--   quiet_emoji_max_version  这台 macOS 能显示到的 Emoji 版本，如 "15.1"；缺省按 14.0（macOS 13.0）
-- 规则（用户 11-02 定）：
--   - 只看第 1 个候选：它覆盖整段输入、至少两个字、表里有，就在第 2 位给它的表情（原第 2 位起
--     顺延），第 1 位永远不动；一个词最多 1 个表情。不拿第 2、3 个候选当锚点：表情排在它前面，
--     看起来像是第 1 个词的表情（weixin：微信 🛰️ 卫星）；
--   - wechat：有微信代码给代码，没有就给系统 Emoji；
--   - 比 quiet_emoji_max_version 新的 Emoji 不给（老系统上会显示成方块），换下一个能显示的。
-- 表情是独立的 Candidate（不是 ShadowCandidate），Rime 不会给原词记词频；comment 里写宿主专用
-- 标记 \x1EQTE1\x1F（绝不显示），宿主见到它就不进学习、不转繁体。
-- 微信代码有预览 Emoji 时（11-05 用户要求），标记后面紧跟预览：\x1EQTE1\x1F😊。宿主在候选框里画 😊
-- 加小号「微信」标记，上屏仍是候选 text「[微笑]」；没有预览的代码只有标记，照旧显示文字。
-- 挂在 quiet_rules 之后：近期选词、金刚区、固定 / 隐藏规则都先排完，表情最后插，位置才是最终位置。
local M = {}

local MARK = "\30QTE1\31"
local BASELINE_VERSION = 14.0

local data = nil

local function tables()
  if data == nil then
    local ok, loaded = pcall(require, "quiet_emoji_data")
    data = ok and type(loaded) == "table" and type(loaded.system) == "table" and loaded or false
  end
  return data
end

function M.init(env)
  env.connection = env.engine.context.property_update_notifier:connect(function(ctx, name)
    if name == "quiet_emoji_mode" then ctx:refresh_non_confirmed_composition() end
  end)
end

function M.fini(env)
  if env.connection then env.connection:disconnect() end
end

-- 值是空格分隔的候选，"😊" 或 "🫩@16"；取第一个这台系统能显示的。
local function system_emoji(value, max_version)
  for token in value:gmatch("%S+") do
    local text, version = token:match("^(.-)@([%d.]+)$")
    if not text then return token end
    if (tonumber(version) or math.huge) <= max_version then return text end
  end
  return nil
end

-- 返回 表情 和 预览（只有微信代码有预览）。
local function emoji_for(word, mode, max_version, data_tables)
  if (utf8.len(word) or 0) < 2 then return nil end
  if mode == "wechat" and data_tables.wechat then
    local code = data_tables.wechat[word]
    if code then return code, data_tables.wechat_preview and data_tables.wechat_preview[code] end
  end
  local value = data_tables.system[word]
  return value and system_emoji(value, max_version) or nil
end

function M.func(translation, env)
  local context = env.engine.context
  local mode = context:get_property("quiet_emoji_mode")
  local data_tables = (mode == "system" or mode == "wechat") and tables() or nil
  if not data_tables then
    for candidate in translation:iter() do yield(candidate) end
    return
  end
  local length = #context.input
  local max_version = tonumber(context:get_property("quiet_emoji_max_version")) or BASELINE_VERSION
  local first = true
  for candidate in translation:iter() do
    yield(candidate)
    if first then
      first = false
      if candidate.start == 0 and candidate._end == length then
        local text, preview = emoji_for(candidate.text, mode, max_version, data_tables)
        if text then yield(Candidate("quiet_emoji", 0, length, text, MARK .. (preview or ""))) end
      end
    end
  end
end

return M
