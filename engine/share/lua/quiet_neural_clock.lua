-- #59 本地神经重排：每次按键最先记下时刻，quiet_neural 用它算「这一键前面已经用了多久」。Original code, MIT.
-- 不处理按键（总是返回 kNoop）；quiet_neural 没开时什么都不做，也不加载模块。
local loader = require("quiet_neural_module")
local M = {}
function M.func(key, env)
  local context = env.engine.context
  if context:get_property("quiet_neural") == "on" then
    local nr = loader.get(context)
    if nr then nr.mark() end
  end
  return 2
end
return M
