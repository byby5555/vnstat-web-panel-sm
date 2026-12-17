#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""前端静态检查：内联 JS 语法（需要 node，缺失则跳过）+ 关键安全约定。

用法：python3 tests/check_frontend.py
"""
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile

WEB = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "web")
FILES = ["index.html", "login.html"]

fail = 0


def ok(msg):
    print(f"  OK   {msg}")


def bad(msg, detail=""):
    global fail
    fail += 1
    print(f"  FAIL {msg}")
    if detail:
        print(f"       {detail}")


def check_scripts():
    node = shutil.which("node")
    for fn in FILES:
        path = os.path.join(WEB, fn)
        html = io.open(path, encoding="utf-8", newline="").read()
        blocks = re.findall(r"<script(?![^>]*\bsrc=)[^>]*>(.*?)</script>", html, re.S | re.I)
        if not blocks:
            bad(f"{fn}: 没找到内联 script")
            continue
        if not node:
            print(f"  SKIP {fn}: 未安装 node，跳过 JS 语法检查")
            continue
        for i, code in enumerate(blocks):
            with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False, encoding="utf-8") as tf:
                tf.write(code)
                tmp = tf.name
            r = subprocess.run([node, "--check", tmp], capture_output=True, text=True)
            os.unlink(tmp)
            if r.returncode == 0:
                ok(f"{fn} script#{i+1} 语法通过")
            else:
                bad(f"{fn} script#{i+1} 语法错误", r.stderr[:600])


def check_conventions():
    idx = io.open(os.path.join(WEB, "index.html"), encoding="utf-8", newline="").read()
    log = io.open(os.path.join(WEB, "login.html"), encoding="utf-8", newline="").read()

    data_url = idx.split("function dataUrl")[1].split("}")[0] if "function dataUrl" in idx else ""
    checks = [
        ("会话令牌不进 URL", "session_token:" not in data_url),
        ("取数带 X-Session-Token 头", "'X-Session-Token': getSessionToken()" in idx),
        ("写服务器带 X-Session-Token 头", "'X-Session-Token': getSessionToken()," in idx),
        ("阈值读取服务器优先", "const s = await fetchQuotaFile();" in idx),
        ("起算日钳位与后端一致", "clampDayOfMonth" in idx),
        ("不再用 innerHTML 拼错误信息", "innerHTML =" not in idx),
        ("图片走 fetch + blob", "URL.createObjectURL" in idx),
        ("登录页已拦开放重定向", "!/^\\/(?!\\/)/.test(next)" in log),
    ]
    for name, cond in checks:
        ok(name) if cond else bad(name)


if __name__ == "__main__":
    print("=== JS 语法 ===")
    check_scripts()
    print()
    print("=== 关键约定 ===")
    check_conventions()
    print()
    print("失败项:", fail)
    sys.exit(1 if fail else 0)
