-- Run with the bundled Lua runtime; stubs test the native bridge contract only.
local path = debug.getinfo(1, "S").source:sub(2)
local directory = path:match("^(.*)/") or "."
local module = dofile(directory .. "/../engine/share/lua/quiet_local_tools.lua")
local emitted = {}
Candidate = function(kind, start, finish, text, comment)
  return {type=kind, start=start, _end=finish, text=text, comment=comment}
end
yield = function(candidate) emitted[#emitted + 1] = candidate end
local function hex(text) return (text:gsub(".", function(char) return string.format("%02x", char:byte()) end)) end
local function payload(input, kind, text, comment)
  return "QTL1\t" .. hex(input) .. "\n" .. kind .. "\t100\t" .. hex(text) .. "\t" .. hex(comment or "") .. "\n"
end
local function run(input, data, start, finish)
  emitted = {}
  local context = {input=input, get_property=function(self, key)
    assert(key == "quiet_local_tools")
    return data
  end}
  module.func(input, {start=start or 0, _end=finish or #input}, {engine={context=context}})
  return emitted
end
local clip = "fixture\n第二行\tvalue"
local valid = payload("vclip", "clipboard", clip, "本次读取")
local candidates = run("vclip", valid)
assert(#candidates == 1 and candidates[1].text == clip and candidates[1].type == "quiet_clipboard")
assert(candidates[1].start == 0 and candidates[1]._end == 5 and candidates[1].quality > 1000)
assert(#run("vdate", valid) == 0, "stale property")
assert(#run("vclip", valid, 1) == 0, "partial segment")
assert(#run("vclip", valid, 0, 4) == 0, "partial end")
assert(#run("vclip", valid .. "garbage") == 0, "reject whole payload before emitting")
assert(#run("vclip", payload("vclip", "unknown", "bad")) == 0, "unknown kind")
assert(#run("vclip", payload("vclip", "clipboard", "a\0b")) == 0, "NUL rejected")
assert(#run("vclip", payload("vclip", "clipboard", string.char(255))) == 0, "invalid UTF-8 rejected")
assert(#run("vclip", "QTL1\t76636c6970\nclipboard\t100\t7\t\n") == 0, "odd hex rejected")
local exact = run("brb", payload("brb", "custom_exact", "马上回来"))[1]
local prefix = run("brb", payload("brb", "custom_prefix", "马上回来"))[1]
assert(exact.quality > 1000 and prefix.quality < 0, "native quality scopes")
local records = "QTL1\t76\n" .. ("symbol\t0\t61\t\n"):rep(128)
assert(#run("v", records) == 128, "max native list (#43: v1-v9 symbol groups)")
assert(#run("v", records .. "symbol\t0\t61\t\n") == 0, "oversize list rejected whole")
assert(#run("v", string.rep("x", 65537)) == 0, "oversize wire rejected")
print("Local tools Lua bridge: exact span, stale input, native candidate types, UTF-8, delimiter and bounded payload contracts passed.")
