#!/usr/bin/env python3
"""评测集路径（各评测工具共用）。

优先用环境变量 ZTYPE_EVAL_SET（一个 jsonl 文件，每行 {"input": 拼音, "gold": 标准答案, "context": 上文（可选）, ...}）。
没设时读同目录的 eval_set.local（一行路径；只在维护者的私有仓库里有，公开版不带）。
两样都没有时给一个打不开的占位路径，工具报错时能看到要设这个变量。直接运行本文件会打印当前路径。
"""
import os

HERE = os.path.dirname(os.path.abspath(__file__))
PLACEHOLDER = "（请设环境变量 ZTYPE_EVAL_SET=评测集.jsonl）"


def path():
    value = os.environ.get("ZTYPE_EVAL_SET", "").strip()
    if not value:
        local = os.path.join(HERE, "eval_set.local")
        if os.path.isfile(local):
            with open(local, encoding="utf-8") as f:
                value = f.read().strip()
    return os.path.expanduser(value) if value else PLACEHOLDER


DEFAULT_TESTSET = path()

if __name__ == "__main__":
    print(DEFAULT_TESTSET)
