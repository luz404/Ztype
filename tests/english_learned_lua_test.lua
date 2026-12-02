-- #45 quiet_english_learned: fake Candidate / context, bundled Lua runtime.
local path = debug.getinfo(1, "S").source:sub(2)
local directory = path:match("^(.*)/") or "."
package.path = directory .. "/../engine/share/lua/?.lua;" .. package.path
local module = dofile(directory .. "/../engine/share/lua/quiet_english_learned.lua")
local emitted = {}
Candidate = function(kind, start, finish, text, comment)
  return {type=kind, start=start, _end=finish, text=text, comment=comment}
end
yield = function(candidate) emitted[#emitted + 1] = candidate end

local function translation(texts, start, finish)
  local list = {}
  for i, text in ipairs(texts) do list[i] = {type="native", start=start, _end=finish, text=text} end
  return {iter=function()
    local i = 0
    return function() i = i + 1; return list[i] end
  end}
end

local env = nil
local function run(input, property, texts, start)
  start = start or 0
  emitted = {}
  local context = {
    input=input,
    get_property=function(self, key) assert(key == "quiet_english_learned"); return property end,
    composition={back=function() return {start=start, _end=#input} end},
    property_update_notifier={connect=function() return {disconnect=function() end} end},
  }
  if not env then env = {engine={context=context}}; module.init(env) end
  env.engine.context = context
  module.func(translation(texts, start, #input), env)
  local out = {}
  for i, c in ipairs(emitted) do out[i] = c.text end
  return out, emitted
end
local function join(list) return table.concat(list, ",") end

local native = {"爱国", "昂贵", "阿哥", "爱过", "agent", "啊"}
local agent3 = "W\tagent\tagent\t3\t0\n"

-- agent chosen 3 times: position 2, the later native duplicate is dropped.
local out, cands = run("ag", agent3, native)
assert(join(out) == "爱国,agent,昂贵,阿哥,爱过,啊", join(out))
assert(cands[2].type == "quiet_english_learned" and cands[2].start == 0 and cands[2]._end == 2)

-- Chosen twice in a row under "ag": first.
out = run("ag", agent3 .. "S\tag\tagent\t2\n", native)
assert(join(out) == "agent,爱国,昂贵,阿哥,爱过,啊", join(out))

-- One letter: untouched.
out = run("a", agent3, native)
assert(join(out) == join(native), join(out))

-- Two words for the same prefix: positions 2 and 3, by count; at most two.
out = run("ag", agent3 .. "W\tagenda\tagenda\t5\t0\nW\tagile\tagile\t2\t0\n", native)
assert(join(out) == "爱国,agenda,agent,昂贵,阿哥,爱过,啊", join(out))

-- Streak word leads, the other one follows at position 2.
out = run("ag", agent3 .. "W\tagenda\tagenda\t5\t0\nS\tag\tagent\t2\n", native)
assert(join(out) == "agent,agenda,爱国,昂贵,阿哥,爱过,啊", join(out))

-- Empty property (learning paused): untouched.
out = run("ag", "", native)
assert(join(out) == join(native), join(out))

-- Pending segment after a confirmed Chinese prefix: woyong|ag.
out, cands = run("woyongag", agent3, {"爱国", "agent"}, 6)
assert(join(out) == "爱国,agent", join(out))
assert(cands[2].start == 6 and cands[2]._end == 8)

-- Case is kept as committed; raw lowercase letters use the dictionary spelling.
out = run("gi", "W\tgithub\tGitHub\t2\t0\n", {"给", "个"})
assert(join(out) == "给,GitHub,个", join(out))
out = run("gi", "W\tgithub\tgithub\t2\t1\n", {"给", "个"})
assert(join(out) == "给,GitHub,个", join(out))
out = run("qu", "W\tquiettype\tquiettype\t2\t1\n", {"去", "区"})
assert(join(out) == "去,quiettype,区", join(out))

-- First native candidate already is the word: keep it first, no duplicate.
out = run("agent", agent3, {"agent", "阿根廷"})
assert(join(out) == "agent,阿根廷", join(out))

-- Non-letter pending code: untouched.
out = run("ag1", agent3, native)
assert(join(out) == join(native), join(out))

-- No native candidates at all: still offered.
out = run("ag", agent3, {})
assert(join(out) == "agent", join(out))

-- Malformed / oversized property: ignored as a whole.
out = run("ag", string.rep("x", 140000), native)
assert(join(out) == join(native), join(out))

print("English suggestion Lua filter: position 2, streak first, max 2, prefix only, pending segment span, case/canonical spelling, dedupe, paused and malformed property contracts passed.")
