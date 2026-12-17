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
        # —— 图表分层 ——
        ("曲线有总量面积层", "areaStyle" in idx),
        ("曲线有趋势层均线", "rollingMean" in idx),
        ("曲线 y 轴零基线", "min: 0," in idx),
        ("5 分钟粒度默认不平滑", "smooth = bucketMode !== 'fivemin'" in idx),
        ("曲线有指标条", "renderChartMetrics" in idx and "chartMetrics" in idx),
        # —— 热力图 ——
        ("热力图有日/月切换", "btn_heat_day" in idx and "btn_heat_month" in idx),
        ("热力图取 traffic.day / traffic.month", "pickDayList" in idx and "pickMonthList" in idx),
        ("热力图月视图带日级迷你格", "mo-mini" in idx),
        # —— 热力图固定值色阶 ——
        ("色阶按窗口峰值百分比分档", "const r = v / max;" in idx and "r > 0.72" in idx and "r > 0.18" in idx),
        ("色阶不依赖额度读数", "loadHeatBasis" not in idx and "quotaCycleDays" not in idx and "const HEAT_EDGES =" not in idx),
        ("无相对口径退路残留", "heatLevelRel" not in idx),
        ("色阶只有 5 档（无 6 档残留）", "--hm6" not in idx and ".hm-cell.l6" not in idx and ".mo-mini i.l6" not in idx),
        ("图例灰块标注无数据", "无数据" in idx),
        # —— 热力图 · 按小时 ——
        ("热力图有月/天/小时三档", "btn_heat_month" in idx and "btn_heat_day" in idx and "btn_heat_hour" in idx),
        ("粒度顺序为月→天→小时", idx.index("btn_heat_month") < idx.index("btn_heat_day") < idx.index("btn_heat_hour")),
        ("按小时读 traffic.hour", "traffic.hour" in idx and "pickHourList" in idx),
        ("按小时每行一天 24 列", "hh-row" in idx and "hh-cell" in idx and "repeat(24,15px)" in idx),
        ("按小时用独立档位", "heatLevelHour" in idx and "HEAT_EDGES_HOUR" in idx),
        ("天/月仍用全局档位", "≤18% / ≤40% / ≤55% / ≤72% / 峰值" in idx),
        ("粒度胶囊按小时显示小时", "heatGran === 'hour') ? '小时'" in idx),
        # —— 安全约定 ——
        ("全页不拼 innerHTML", "innerHTML" not in idx),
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
