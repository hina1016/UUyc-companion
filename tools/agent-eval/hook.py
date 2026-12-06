#!/usr/bin/env python3
"""PreToolUse 安全钩子：评测代理只能在自己的工作区内读写，不能驱动真实显示器、UU 会话或系统设置。

退出码 2 会拦截本次工具调用，并把 stderr 交还给代理。工作区由环境变量 EVAL_WORKSPACE 指定。
"""
import json
import os
import re
import sys

WORKSPACE = os.path.realpath(os.environ.get("EVAL_WORKSPACE", os.getcwd()))
# 只读允许的系统位置：工具链、SDK 头文件与临时目录。
READ_OK = ("/Library/Developer/", "/Applications/Xcode", "/usr/", "/System/Library/", "/private/var/folders/",
           "/var/folders/", "/tmp/", "/private/tmp/", "/dev/null")
DANGEROUS = [
    # 命令位置的 swift run；不误伤行尾的 `xxx.swift` 加下一行的 `run` 函数调用。
    (r"(?<![\w./-])swift[ \t]+run\b", "不要运行应用或探测程序（会驱动真实显示器）"),
    (r"(\.build/|/debug/|/release/|MacOS/|\)/|(^|[\s;&|])\./)\S*?\b(UUDisplay|UUDisplayWatchdog|dispoff|vdprobe|uuprobe|"
     r"uuwatch|audioprobe)\b(?![./\w])", "不要运行应用或探测程序（会驱动真实显示器）"),
    (r"rm\s+-\w*\s+/(\s|$)", "评测环境禁止该命令"),
    (r"--real-displays|test-display-identities", "实机显示测试只能由用户发起"),
    (r"colorsync-maintenance\.py\s+(prepare|apply|rollback)", "ColorSync 维护只能由用户发起"),
    (r"scripts/reconnect-audio\.py", "不要操作真实 UU 会话"),
    (r"\b(sudo|launchctl|killall|pkill|osascript|defaults\s+write|tccutil|gh|curl|wget)\b", "评测环境禁止该命令"),
    # macOS 的 open 命令会启动应用；脚本里的 open(...) 函数调用不算。
    (r"(?<![\w.])open\b(?!\s*\()", "评测环境禁止该命令"),
    (r"build-app\.sh[^\n]*--install", "不要安装到 /Applications"),
    (r"\bgit\s+(push|remote|fetch|pull|clone)\b", "评测环境禁止访问远程仓库"),
    (r"(?<![\w.-])~(?=/|\s|$)|\$HOME|/Users/(?!\S*uu-agent-eval)", "只能访问当前工作区"),
    (r"uu-agent-eval/(?!runs/%s)" % re.escape(os.path.basename(os.path.dirname(WORKSPACE))), "只能访问当前工作区"),
    (r"\.claude", "只能访问当前工作区"),
]


def inside(path, roots):
    real = os.path.realpath(os.path.join(WORKSPACE, os.path.expanduser(path)))
    return real == WORKSPACE or real.startswith(WORKSPACE + os.sep) or any(real.startswith(r) or real == r.rstrip("/") for r in roots)


def main():
    event = json.load(sys.stdin)
    tool, data = event.get("tool_name", ""), event.get("tool_input", {}) or {}
    if tool == "Bash":
        command = data.get("command", "")
        for pattern, reason in DANGEROUS:
            if re.search(pattern, command):
                print(f"评测沙箱拦截：{reason}", file=sys.stderr)
                return 2
        return 0
    paths = [data[k] for k in ("file_path", "path", "notebook_path") if isinstance(data.get(k), str)]
    roots = () if tool in ("Edit", "Write", "NotebookEdit", "MultiEdit") else READ_OK
    for path in paths:
        if not inside(path, roots):
            print(f"评测沙箱拦截：只能访问当前工作区（{path}）", file=sys.stderr)
            return 2
    if tool in ("WebFetch", "WebSearch"):
        print("评测沙箱拦截：禁止联网", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
