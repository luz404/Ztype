-- #59 本地神经重排：加载 libquiet_neural.dylib（quiet_neural.lua、quiet_neural_clock.lua 共用）。Original code, MIT.
-- 同一路径 dlopen 两次是同一个映像，C 里的状态（模型、上文缓存、按键时刻）只有一份。
local M = {}
local module, tried_path = nil, nil

-- 宿主在后台先 dlopen 过、载好了才设 quiet_neural_module（第一次载入要过系统签名校验，可能很慢，
-- 不能让 Rime 线程在第一键上等）。没设就当没有，过滤器照原顺序输出。
function M.get(context)
  local path = context:get_property("quiet_neural_module")
  if path == "" then return nil end
  if tried_path == path then return module end
  tried_path = path
  local open = package.loadlib(path, "luaopen_quiet_neural")
  local ok, value = false, nil
  if open then ok, value = pcall(open) end
  module = ok and value or nil
  return module
end

return M
