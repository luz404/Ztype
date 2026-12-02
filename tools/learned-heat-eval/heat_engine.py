#!/usr/bin/env python3
"""#94 学过的词按热度排：编译 heat_driver（真引擎、隔离 profile、可拨的宿主时钟）并跑场景。replay.py 等评测共用。"""
import os, shutil, subprocess, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.abspath(os.path.join(HERE, "..", ".."))
SOURCES = ["QTRimeEngine.m", "QTSelectionMemory.m", "QTGlossary.m", "QTUserDictionary.m"]


def build(tmp, ref=None):
    """编译 heat_driver。ref 给了就用那个提交的宿主代码和 Lua（共享目录克隆一份再换 Lua）。返回 (exe, share)。"""
    src = os.path.join(PROJECT, "src")
    share = os.path.join(PROJECT, "engine", "share")
    tag = ref or "new"
    if ref:
        src = os.path.join(tmp, f"src-{tag}")
        os.makedirs(src)
        for name in SOURCES + [n.replace(".m", ".h") for n in SOURCES]:
            data = subprocess.run(["git", "-C", PROJECT, "show", f"{ref}:src/{name}"], capture_output=True, check=True).stdout
            open(os.path.join(src, name), "wb").write(data)
        old = os.path.join(tmp, f"share-{tag}")
        subprocess.run(["cp", "-cR", share, old], check=True)
        lua = os.path.join(old, "lua")
        listed = subprocess.run(["git", "-C", PROJECT, "ls-tree", "--name-only", f"{ref}", "engine/share/lua/"],
                                capture_output=True, text=True, check=True).stdout.split()
        for path in os.listdir(lua):
            if path.endswith(".lua"): os.remove(os.path.join(lua, path))
        for path in listed:
            data = subprocess.run(["git", "-C", PROJECT, "show", f"{ref}:{path}"], capture_output=True, check=True).stdout
            open(os.path.join(lua, os.path.basename(path)), "wb").write(data)
        share = old
    exe = os.path.join(tmp, f"heat_driver-{tag}")
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-fmodules", "-fmodules-cache-path=" + os.path.join(tmp, "mc"), "-w",
                    "-mmacosx-version-min=13.0", "-I" + os.path.join(PROJECT, "engine", "include"), "-I" + src,
                    os.path.join(HERE, "heat_driver.m")] + [os.path.join(src, n) for n in SOURCES] +
                   ["-L" + os.path.join(PROJECT, "engine", "lib"), "-lrime", "-Wl,-needed-lrime-lua", "-Wl,-needed-lrime-octagram",
                    "-Wl,-rpath," + os.path.join(PROJECT, "engine", "lib"), "-framework", "Cocoa", "-o", exe], check=True)
    # 模板 profile：先部署一次（之后每个场景 cp -c 一份，秒开）。
    template = os.path.join(tmp, f"template-{tag}")
    subprocess.run([exe, share, template, "3"], input="q zhidao\n", capture_output=True, text=True, check=True)
    for name in ("quiettype_choices.json",):
        if os.path.exists(os.path.join(template, name)): os.remove(os.path.join(template, name))
    return exe, share, template


def run_ztype(engine, tmp, cmds, topn=10):
    exe, share, template = engine
    profile = tempfile.mkdtemp(prefix="p-", dir=tmp)
    try:
        os.rmdir(profile)
        subprocess.run(["cp", "-cR", template, profile], check=True)
        return subprocess.run([exe, share, profile, str(topn)], input="\n".join(cmds) + "\n", capture_output=True, text=True,
                              timeout=600).stdout
    finally:
        shutil.rmtree(profile, ignore_errors=True)
