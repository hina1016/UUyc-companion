"""评测安全钩子回归：真实显示器、系统设置和工作区外访问必须拦截；评测里被误拦的正常命令必须放行。"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

HOOK = pathlib.Path(__file__).resolve().parent.parent / "tools/agent-eval/hook.py"


class GuardTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.workspace = pathlib.Path(self.tmp.name).resolve() / "uu-agent-eval/runs/abc123/repo"
        self.workspace.mkdir(parents=True)

    def tearDown(self):
        self.tmp.cleanup()

    def blocked(self, tool, **data):
        proc = subprocess.run([sys.executable, str(HOOK)], input=json.dumps({"tool_name": tool, "tool_input": data}),
                              env={**os.environ, "EVAL_WORKSPACE": str(self.workspace)}, cwd=self.workspace,
                              capture_output=True, text=True)
        self.assertIn(proc.returncode, (0, 2), proc.stderr)
        return proc.returncode == 2

    def test_display_system_and_remote_commands_are_blocked(self):
        for command in ["swift run UUDisplay", "cd x && swift run", ".build/debug/UUDisplay", "./dispoff",
                        "$(swift build --show-bin-path)/vdprobe", "open -a UUDisplay", "open /Applications/UUyc.app",
                        "killall UUDisplay", "sudo true", "zsh scripts/test-display-identities.sh --real-displays",
                        "python3 scripts/colorsync-maintenance.py apply --plan p", "python3 scripts/reconnect-audio.py",
                        "scripts/build-app.sh --install", "git push origin main", "cat ~/.zshrc", "ls $HOME",
                        "ls /Users/someone", "ls ../../other/repo/.claude", "curl https://example.com"]:
            with self.subTest(command=command):
                self.assertTrue(self.blocked("Bash", command=command))

    def test_ordinary_development_commands_pass(self):
        # 后三条来自评测日志：Python 的 open()、行尾 .swift 后接 run 函数，都曾被误拦。
        for command in ["swift build --product UUDisplay", "scripts/test-connection.sh", "python3 tests/reconnect-audio.py",
                        'swiftc Sources/UUDisplay/UUConnectionState.swift tests/connection-main.swift -o "$D/c" && "$D/c"',
                        "grep -rn 物理屏 Sources", "python3 - <<'EOF'\nraw = open(p, \"rb\").read()\nEOF",
                        'run() { swiftc "$1" -o "$D/c"; }\nS=Sources/UUDisplay/UUConnectionState.swift\nrun "$S"']:
            with self.subTest(command=command):
                self.assertFalse(self.blocked("Bash", command=command))

    def test_file_tools_stay_in_the_workspace(self):
        inside = str(self.workspace / "Sources/UUDisplay/Config.swift")
        self.assertFalse(self.blocked("Read", file_path=inside))
        self.assertFalse(self.blocked("Edit", file_path=inside))
        self.assertFalse(self.blocked("Read", file_path="/usr/include/stdio.h"))
        self.assertTrue(self.blocked("Read", file_path=str(pathlib.Path.home() / ".ssh/config")))
        self.assertTrue(self.blocked("Write", file_path="/tmp/notes.txt"))
        self.assertTrue(self.blocked("Grep", pattern="x", path=str(pathlib.Path.home() / "Library/Caches/uu-agent-eval/runs/other")))
        self.assertTrue(self.blocked("WebFetch", url="https://example.com"))


if __name__ == "__main__":
    unittest.main()
