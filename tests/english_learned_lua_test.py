#!/usr/bin/env python3
"""#45: run the English suggestion filter test with Lua shipped in this project's existing native engine.

This is a pure Lua bridge contract test with Candidate/yield substitutes, not a
full Rime integration or an actual input-method UI test. No user data is opened.
"""
import ctypes
from pathlib import Path

project = Path(__file__).resolve().parent.parent
libraries = project / "engine" / "lib"
ctypes.CDLL(str(libraries / "librime.1.dylib"), mode=ctypes.RTLD_GLOBAL)
lua = ctypes.CDLL(str(libraries / "librime-lua.dylib"))
lua.luaL_newstate.restype = ctypes.c_void_p
lua.luaL_openlibs.argtypes = [ctypes.c_void_p]
lua.luaL_loadfilex.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
lua.luaL_loadfilex.restype = ctypes.c_int
lua.lua_pcallk.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int,
                         ctypes.c_int, ctypes.c_ssize_t, ctypes.c_void_p]
lua.lua_pcallk.restype = ctypes.c_int
lua.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_size_t)]
lua.lua_tolstring.restype = ctypes.c_char_p
lua.lua_close.argtypes = [ctypes.c_void_p]
state = lua.luaL_newstate()
if not state:
    raise RuntimeError("Cannot initialize the bundled Lua runtime")
try:
    lua.luaL_openlibs(state)
    script = str(project / "tests" / "english_learned_lua_test.lua").encode("utf-8")
    status = lua.luaL_loadfilex(state, script, None)
    if status == 0:
        status = lua.lua_pcallk(state, 0, 0, 0, 0, None)
    if status:
        raise RuntimeError(lua.lua_tolstring(state, -1, None).decode("utf-8"))
finally:
    lua.lua_close(state)
