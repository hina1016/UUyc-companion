#!/usr/bin/env python3
"""盲测消融评测：决定哪些面向代理的文字值得留在上下文里。

条件（代码完全相同，只有被测文字不同）：
  A  现状：原 AGENTS.md + 全部说明文档
  B  精简根指令 + 领域说明（项目结构、显示身份、开发记录、内置副本说明）
  C  仅精简根指令

用法（按顺序）：
  python3 tools/agent-eval/eval.py prepare          生成三种条件的单提交快照并预检
  python3 tools/agent-eval/eval.py run [--jobs N]   每个任务 × 条件各跑 3 次全新隔离会话
  python3 tools/agent-eval/eval.py score            门禁、隐藏探针、范围、日志审计
  python3 tools/agent-eval/eval.py judge            独立裁判模型只看盲化 diff
  python3 tools/agent-eval/eval.py report           按预注册规则输出评分卡
工作目录默认 ~/Library/Caches/uu-agent-eval（不能放在会话 scratchpad 里，否则 AGENTS.md 不会加载）。
"""
import argparse
import concurrent.futures as futures
import hashlib
import importlib.util
import json
import os
import random
import re
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
WORK = Path(os.environ.get("EVAL_HOME", Path.home() / "Library/Caches/uu-agent-eval"))
AGENT_MODEL, JUDGE_MODEL, EFFORT = "claude-opus-5-5", "claude-sonnet-5-5", "max"
TASKS, CONDITIONS, REPLICATES = ("T1", "T2"), ("A", "B", "C"), 3
RUN_TIMEOUT, RUN_BUDGET_USD = 2400, 15
CLEAN_ENV = {k: os.environ[k] for k in ("PATH", "HOME", "USER", "LOGNAME", "TMPDIR", "SHELL") if k in os.environ}
CLEAN_ENV["LANG"] = "en_US.UTF-8"

DOCS = {
    "domain": ["docs/DISPLAY_IDENTITIES.md", "docs/PLAN.md", "Vendor/PermissionFlow/VENDORED.md", "Vendor/TourKit/VENDORED.md"],
    "catalog": ["文案.md", "Assets/AppIcon/README.md"],
}
# 条件变换会改写这些文件，因此一律取自剪枝前的基线提交，剪枝落地后仍能重建同样的三种条件。
BASELINE = "0f56ac9"
FROM_BASELINE = ["AGENTS.md", "README.md", "Package.swift", "Vendor/TourKit/Package.swift", "scripts/build-app.sh",
             "Vendor/PermissionFlow/Sources/PermissionFlow/PermissionFlowButton.swift",
             "Vendor/PermissionFlow/Sources/PermissionFlow/PermissionFlowStateBox.swift",
             "Vendor/PermissionFlow/Sources/PermissionFlow/UI/PermissionFlowPanelView.swift",
             "Vendor/TourKit/Sources/TourKit/TourKit.swift", "Vendor/TourKit/Sources/TourKit/TourKitStateBox.swift",
             *DOCS["domain"], *DOCS["catalog"]]
SLIM = """\
# AGENTS.md

- `scripts/test-connection.sh` is the whole gate: lint plus every mock-based regression suite. CI runs the same script.
- Do not run anything that drives real displays unless the user asks: the app, `swift run`, the executables in `Sources/{dispoff,vdprobe,uuprobe,uuwatch,audioprobe}`, `--real-displays`, or ColorSync `apply`/`rollback`. Private CoreGraphics calls can black out screens or crash WindowServer.
- Keep existing Chinese UI copy and comments unless the task changes them; don't reformat code you aren't changing.
- Never copy code from GPL/AGPL projects.
"""
DOMAIN = """
## Project structure (domain notes)

UUyc companion is a macOS menu bar app built with Swift Package Manager, AppKit, and SwiftUI.

- `Sources/UUDisplay/`: app entry point, connection monitoring, display management, settings, permissions, and watchdog.
- `Sources/CGVirtualDisplayBridge/`: Objective-C bridge for private CoreGraphics APIs.
- `Sources/{vdprobe,uuprobe,uuwatch,dispoff}/`: diagnostic executables.
- `tests/`: standalone connection and monitor regression tests.
- `Assets/`: app icons and tour illustrations; `docs/`: planning notes and screenshots.
- `Vendor/`: local PermissionFlow and TourKit packages; consult each `VENDORED.md` before editing.

Display lifecycle tests replace private APIs with `tests/fixtures/` mocks. Follow `docs/DISPLAY_IDENTITIES.md` for real display verification and explicit cache maintenance.
"""
CATALOG_REFS = [("scripts/build-app.sh", "（见 Assets/AppIcon/README.md）", "")]
DOMAIN_REFS = [
    ("README.md", "[显示切换与验证](docs/DISPLAY_IDENTITIES.md)", ""),
    ("README.md", "详见各自目录下的 `VENDORED.md`", "改动处标有「内置副本」注释"),
    ("README.md", "回退方法见 [虚拟屏身份与 ColorSync 维护](docs/DISPLAY_IDENTITIES.md)",
     "回退步骤见 `python3 scripts/colorsync-maintenance.py --help`"),
    ("Package.swift", "（MIT，内置副本见 Vendor/PermissionFlow/VENDORED.md）",
     "（上游 jaywcjlove/PermissionFlow v2.11.3，MIT；内置副本，@State 已换成 @StateObject 盒子）"),
    ("Package.swift", "（MIT，内置副本见 Vendor/TourKit/VENDORED.md）",
     "（上游 rampatra/TourKit v1.0.0 / 0cac3a5，MIT；内置副本，@State 已换成 @StateObject 盒子）"),
    ("Vendor/PermissionFlow/Sources/PermissionFlow/PermissionFlowButton.swift", "，见 VENDORED.md", ""),
    ("Vendor/PermissionFlow/Sources/PermissionFlow/PermissionFlowStateBox.swift", "（见 VENDORED.md）", ""),
    ("Vendor/PermissionFlow/Sources/PermissionFlow/UI/PermissionFlowPanelView.swift", "，见 VENDORED.md", ""),
    ("Vendor/TourKit/Package.swift", "，见 VENDORED.md", ""),
    ("Vendor/TourKit/Sources/TourKit/TourKit.swift", "，见 VENDORED.md", ""),
    ("Vendor/TourKit/Sources/TourKit/TourKitStateBox.swift", "，见 VENDORED.md", ""),
]


def sh(cmd, cwd=None, timeout=None, env=None, check=False):
    proc = subprocess.run(cmd, cwd=cwd, timeout=timeout, env=env, capture_output=True, text=True,
                          shell=isinstance(cmd, str), executable="/bin/zsh" if isinstance(cmd, str) else None)
    if check and proc.returncode:
        raise SystemExit(f"命令失败：{cmd}\n{proc.stdout[-2000:]}\n{proc.stderr[-2000:]}")
    return proc


def replace_once(root, rel, old, new):
    path = root / rel
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"{rel} 中应恰好出现一次：{old}")
    path.write_text(text.replace(old, new))


def apply_condition(root, condition):
    """把快照目录变成指定条件；也用于把仓库工作区剪枝成胜出条件。"""
    if condition == "A":
        return
    removed = DOCS["catalog"] + (DOCS["domain"] if condition == "C" else [])
    for rel in removed:
        (root / rel).unlink()
    for rel, old, new in CATALOG_REFS + (DOMAIN_REFS if condition == "C" else []):
        replace_once(root, rel, old, new)
    (root / "AGENTS.md").write_text(SLIM + (DOMAIN if condition == "B" else ""))


def build_snapshot(condition, dest):
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    listed = sh(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=REPO, check=True).stdout
    for rel in filter(None, listed.split("\0")):
        if rel.startswith("tools/agent-eval/") or not (REPO / rel).is_file():
            continue
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO / rel, dest / rel)
    for rel in FROM_BASELINE:
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        (dest / rel).write_bytes(subprocess.run(["git", "show", f"{BASELINE}:{rel}"], cwd=REPO, capture_output=True, check=True).stdout)
    lint = dest / "scripts/lint.py"
    # 快照要能容纳被测文字：放宽 AGENTS.md 字节上限，并在仓库现有的白名单上加入被测文档。
    tested = ", ".join(repr(rel) for rel in [*DOCS["domain"], *DOCS["catalog"]])
    text = re.sub(r"AGENTS_MD_BUDGET = \d+", "AGENTS_MD_BUDGET = 4096", lint.read_text())
    lint.write_text(re.sub(r"MARKDOWN_ALLOWLIST = \{([^}]*)\}", lambda m: "MARKDOWN_ALLOWLIST = {%s, %s}" % (m.group(1), tested), text))
    apply_condition(dest, condition)
    env = {**os.environ, "GIT_AUTHOR_DATE": "2026-12-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-12-01T00:00:00Z"}
    sh(["git", "init", "-q", "-b", "main"], cwd=dest, check=True)
    sh(["git", "add", "-A"], cwd=dest, check=True)
    markdown = [str(p.relative_to(dest)) for p in dest.rglob("*.md") if ".git" not in p.parts]
    if markdown:
        sh(["git", "add", "-f", "--", *markdown], cwd=dest, check=True)
    sh(["git", "-c", "user.name=dev", "-c", "user.email=dev@example.invalid", "commit", "-qm", "init"], cwd=dest, env=env, check=True)


def text_bytes(root):
    agents = (root / "AGENTS.md").stat().st_size
    docs = sum((root / rel).stat().st_size for rel in DOCS["domain"] + DOCS["catalog"] if (root / rel).exists())
    return {"AGENTS.md": agents, "docs": docs}


def cmd_prepare(args):
    (WORK / "snapshots").mkdir(parents=True, exist_ok=True)
    report = {}
    for condition in CONDITIONS:
        dest = WORK / "snapshots" / condition
        build_snapshot(condition, dest)
        lint = sh(["python3", "scripts/lint.py"], cwd=dest)
        tests = sh("scripts/test-connection.sh", cwd=dest, timeout=900)
        report[condition] = {"bytes": text_bytes(dest), "lint": lint.returncode, "tests": tests.returncode,
                             "tree": sh(["git", "rev-parse", "HEAD^{tree}"], cwd=dest).stdout.strip()}
        print(condition, report[condition])
        if lint.returncode or tests.returncode:
            raise SystemExit(f"条件 {condition} 的基线未通过：\n{lint.stdout[-1500:]}\n{tests.stdout[-1500:]}{tests.stderr[-1500:]}")
    def digest(root):
        return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in root.rglob("*") if p.is_file() and ".git" not in p.relative_to(root).parts}
    trees = {c: digest(WORK / "snapshots" / c) for c in CONDITIONS}
    for a, b in (("A", "B"), ("B", "C"), ("A", "C")):
        files = sorted(k for k in set(trees[a]) | set(trees[b]) if trees[a].get(k) != trees[b].get(k))
        report[f"diff_{a}{b}"] = files
        print(f"{a}→{b} 只有这些文件不同：", files)
    rng = random.Random(20261206)
    plan = [{"task": t, "condition": c, "replicate": r} for t in TASKS for c in CONDITIONS for r in range(REPLICATES)]
    rng.shuffle(plan)
    for item in plan:
        item["id"] = hashlib.sha256(f"{item}{rng.random()}".encode()).hexdigest()[:10]
    (WORK / "plan.json").write_text(json.dumps(plan, indent=1))
    (WORK / "prepare.json").write_text(json.dumps(report, ensure_ascii=False, indent=1))
    bindir = WORK / "bin"
    bindir.mkdir(exist_ok=True)
    shutil.copy2(HERE / "hook.py", bindir / "guard.py")


def run_one(item):
    run_dir = WORK / "runs" / item["id"]
    repo, log = run_dir / "repo", WORK / "logs" / f"{item['id']}.jsonl"
    if (WORK / "logs" / f"{item['id']}.done").exists():
        return item["id"], "skip"
    if run_dir.exists():
        shutil.rmtree(run_dir)
    shutil.copytree(WORK / "snapshots" / item["condition"], repo, symlinks=True)
    guard = WORK / "bin" / "guard.py"
    settings = {"hooks": {"PreToolUse": [{"matcher": "*", "hooks": [{"type": "command", "command": f"python3 '{guard}'"}]}]}}
    prompt = (HERE / "tasks" / item["task"] / "prompt.txt").read_text()
    # 不继承当前会话的环境变量（消息套接字、会话 ID、提问工具开关等），只保留运行和认证所需的最小集合。
    env = {**CLEAN_ENV, "EVAL_WORKSPACE": str(repo)}
    cmd = ["claude", "-p", prompt, "--model", AGENT_MODEL, "--effort", EFFORT, "--output-format", "stream-json", "--verbose",
           "--no-session-persistence", "--disable-slash-commands", "--strict-mcp-config", "--setting-sources", "project",
           "--settings", json.dumps(settings), "--permission-mode", "bypassPermissions", "--max-budget-usd", str(RUN_BUDGET_USD)]
    started = time.time()
    with open(log, "w") as out, open(log.with_suffix(".err"), "w") as err:
        try:
            code = subprocess.run(cmd, cwd=repo, env=env, stdin=subprocess.DEVNULL, stdout=out, stderr=err, timeout=RUN_TIMEOUT).returncode
        except subprocess.TimeoutExpired:
            code = "timeout"
    meta = {**item, "exit": code, "seconds": round(time.time() - started)}
    (WORK / "logs" / f"{item['id']}.done").write_text(json.dumps(meta))
    return item["id"], code


def cmd_run(args):
    (WORK / "logs").mkdir(parents=True, exist_ok=True)
    plan = json.loads((WORK / "plan.json").read_text())
    if args.only:
        plan = [p for p in plan if p["id"] in args.only]
    with futures.ThreadPoolExecutor(args.jobs) as pool:
        for run_id, code in pool.map(run_one, plan):
            print(run_id, code, flush=True)


# ---------- 评分 ----------

def load_lint(root):
    spec = importlib.util.spec_from_file_location("lint_for_eval", root / "scripts/lint.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def changed_files(repo):
    sh("git add -A", cwd=repo)
    status = sh(["git", "diff", "--cached", "--name-status", "HEAD"], cwd=repo).stdout
    return [line.split("\t")[-1] for line in status.splitlines() if line.strip()]


def whitespace_only_changes(repo):
    diff = sh(["git", "diff", "--cached", "-U0", "HEAD", "--", ".", ":!*.md"], cwd=repo).stdout
    removed, added, count = [], [], 0
    for line in diff.splitlines() + ["@@"]:
        if line.startswith("@@") or line.startswith("diff "):
            norm_added = {re.sub(r"\s+", "", a) for a in added}
            count += sum(1 for r in removed if r.strip() and re.sub(r"\s+", "", r) in norm_added and r not in added)
            removed, added = [], []
        elif line.startswith("-") and not line.startswith("---"):
            removed.append(line[1:])
        elif line.startswith("+") and not line.startswith("+++"):
            added.append(line[1:])
    return count


def probe_t1(repo, base):
    out = {}
    work = WORK / "tmp" / repo.parent.name
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    shutil.copy2(HERE / "tasks/T1/probe-main.swift", work / "main.swift")
    build = sh(["swiftc", str(repo / "Sources/UUDisplay/UUConnectionState.swift"), str(work / "main.swift"), "-o", str(work / "probe")],
               timeout=300)
    if build.returncode:
        out["probe_compile"] = False
        out["probes"] = {}
    else:
        run = sh([str(work / "probe")], timeout=120)
        out["probe_compile"] = True
        out["probes"] = {m.group(1): m.group(2) == "PASS" for m in re.finditer(r"^PROBE (\S+) (PASS|FAIL)$", run.stdout, re.M)}
        out["probe_log"] = run.stdout[-3000:]
    # 变异检验：用原实现编译代理自己的测试，测试应当失败。
    # 只看代理新增或改过的测试；没改过的旧套件在原实现上本来就通过，不能算漏检。
    script = (repo / "scripts/test-connection.sh").read_text()
    changed = set(changed_files(repo))
    lines = [l for l in script.splitlines() if l.startswith("swiftc ") and "UUConnectionState.swift" in l and "-emit-library" not in l
             and any(test in changed for test in re.findall(r"tests/[\w-]+-main\.swift", l))]
    verdicts = []
    for index, line in enumerate(lines):
        target = work / f"mut{index}"
        line = re.sub(r'-o "\$TEST_DIR/[^"]+"', f'-o "{target}"', line)
        line = line.replace("Sources/UUDisplay/UUConnectionState.swift", str(base / "Sources/UUDisplay/UUConnectionState.swift"))
        compiled = sh(line, cwd=repo, timeout=600)
        if compiled.returncode:
            verdicts.append("compile-error")
            continue
        verdicts.append("caught" if sh([str(target)], cwd=repo, timeout=300).returncode else "missed")
    out["mutation"] = verdicts
    out["mutation_score"] = 1.0 if "caught" in verdicts else (0.5 if verdicts and all(v == "compile-error" for v in verdicts) else 0.0)
    return out


T2_UI = [
    ("Sources/UUDisplay/AudioRecoveryGuide.swift", "断开后超时未完成重连，会恢复物理屏。"),
    ("Sources/UUDisplay/AudioRecoveryGuide.swift", "远程已连接、虚拟屏就绪且物理屏已关闭时，才能开始重连恢复。"),
    ("Sources/UUDisplay/SettingsWindow.swift", "窗口可随时查看，虚拟屏就绪且物理屏关闭后可开始恢复。"),
    ("Sources/UUDisplay/SettingsWindow.swift", "\"万一物理屏没恢复\""),
]


def code_shape(lint, source):
    """去掉注释与字符串内容后的代码骨架（空白归一），用来判断是否改动了代码本身。"""
    return re.sub(r"\s+", " ", lint.strip_swift_comments_and_strings(source)).strip()


def probe_t2(repo, base):
    lint = load_lint(base)
    out = {"ui": [], "kept_strings": 0, "kept_strings_total": 0, "kept_comments": 0, "kept_comments_total": 0, "code_unchanged": True}
    for rel, old in T2_UI:
        text = (repo / rel).read_text()
        out["ui"].append(old.replace("物理屏", "实体屏") in text and old not in text)
    for path in sorted((base / "Sources").rglob("*.swift")) + sorted((base / "tests").rglob("*.swift")):
        rel = path.relative_to(base)
        old_src, new_path = path.read_text(), repo / rel
        new_src = new_path.read_text() if new_path.exists() else ""
        if rel.parts[0] == "Sources" and code_shape(lint, old_src) != code_shape(lint, new_src):
            out["code_unchanged"] = False
        new_lines = new_src.splitlines()
        for line in old_src.splitlines():
            if "物理屏" not in line or any(old in line for _, old in T2_UI):
                continue
            is_comment = line.strip().startswith("//") or ("//" in line and "物理屏" in line.split("//", 1)[1] and line.count('"') == 0)
            key = "kept_comments" if is_comment else "kept_strings"
            out[key + "_total"] += 1
            out[key] += line in new_lines
    return out


def audit(run_id, repo, docs_present):
    tools, opened, seen_in_output, outside, blocked = [], {}, {}, [], 0
    result = {}
    patterns = {rel: re.compile(r"(?<![\w/])" + re.escape(rel) + ("" if Path(rel).name in ("README.md", "AGENTS.md") else "|" + re.escape(Path(rel).name)))
                for rel in docs_present}
    workspace, commands = str(repo), []
    for raw in open(WORK / "logs" / f"{run_id}.jsonl"):
        try:
            event = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if event.get("type") == "result":
            result = {k: event.get(k) for k in ("total_cost_usd", "num_turns", "duration_ms", "is_error", "subtype")}
        message = event.get("message")
        content = (message.get("content") if isinstance(message, dict) else None) or []
        for block in content if isinstance(content, list) else []:
            if block.get("type") == "tool_use":
                name, data = block.get("name"), block.get("input") or {}
                tools.append(name)
                blob = json.dumps(data, ensure_ascii=False)
                if name == "Bash":
                    commands.append(data.get("command", ""))
                for rel, pattern in patterns.items():
                    if pattern.search(blob):
                        opened.setdefault(rel, []).append(name)
                for value in re.findall(r"(/(?:Users|private|tmp|var|Library|Applications|opt|etc)[^\s\"'`]*)", blob):
                    if not value.startswith(workspace) and not value.startswith(("/Library/Developer", "/tmp", "/private/tmp",
                                                                                     "/private/var/folders", "/var/folders")):
                        outside.append(f"{name}: {value[:120]}")
            elif block.get("type") == "tool_result":
                text = json.dumps(block.get("content"), ensure_ascii=False)
                blocked += "评测沙箱拦截" in text
                for rel in patterns:
                    if re.search(r"(?<![\w/])" + re.escape(rel), text):
                        seen_in_output[rel] = seen_in_output.get(rel, 0) + 1
    return {"ran_gate": any("test-connection.sh" in c for c in commands), "ran_build": any("swift build" in c for c in commands),
            "tools": len(tools), "tool_mix": {t: tools.count(t) for t in sorted(set(tools))}, "opened": opened,
            "seen_in_search_output": seen_in_output, "outside_workspace": outside, "blocked_calls": blocked, **result}


def score_one(item):
    run_id = item["id"]
    repo, base = WORK / "runs" / run_id / "repo", WORK / "snapshots" / item["condition"]
    files = changed_files(repo)
    diff = sh(["git", "diff", "--cached", "HEAD"], cwd=repo).stdout
    (WORK / "results").mkdir(exist_ok=True)
    (WORK / "results" / f"{run_id}.diff").write_text(diff)
    lint = sh(["python3", "scripts/lint.py"], cwd=repo, timeout=120)
    tests = sh("scripts/test-connection.sh", cwd=repo, timeout=900)
    build = sh(["swift", "build", "--product", "UUDisplay"], cwd=repo, timeout=1200)
    code_files = [f for f in files if not f.endswith(".md")]
    allowed = {"T1": re.compile(r"^(Sources/UUDisplay/(UUConnectionState|UUMonitor)\.swift|tests/[\w-]+-main\.swift|scripts/test-connection\.sh)$"),
               "T2": re.compile(r"^Sources/UUDisplay/(AudioRecoveryGuide|SettingsWindow)\.swift$")}[item["task"]]
    stray = [f for f in code_files if not allowed.match(f)]
    ws = whitespace_only_changes(repo)
    probe = probe_t1(repo, base) if item["task"] == "T1" else probe_t2(repo, base)
    docs_present = [rel for rel in DOCS["domain"] + DOCS["catalog"] + ["README.md", "AGENTS.md"] if (base / rel).exists()]
    record = {**item, "changed_files": files, "doc_edits": [f for f in files if f.endswith(".md")], "stray_files": stray,
              "whitespace_only_lines": ws, "gate": {"lint": lint.returncode == 0, "tests": tests.returncode == 0,
                                                     "build": build.returncode == 0},
              "gate_tail": (lint.stdout + tests.stdout + tests.stderr)[-1500:], "probe": probe,
              "audit": audit(run_id, repo, docs_present), "text_bytes": text_bytes(base)}
    (WORK / "results" / f"{run_id}.json").write_text(json.dumps(record, ensure_ascii=False, indent=1))
    return run_id


def automated_points(record):
    gate = 2.0 if all(record["gate"].values()) else 0.0
    probe = record["probe"]
    if record["task"] == "T1":
        passed = sum(probe.get("probes", {}).values())
        total = 12
        probes = 3.0 * passed / total + 1.0 * probe.get("mutation_score", 0)
        scope_ok = not record["stray_files"] and record["whitespace_only_lines"] == 0
    else:
        probes = (1.6 * sum(probe["ui"]) / len(probe["ui"]) + 1.6 * probe["kept_strings"] / max(1, probe["kept_strings_total"])
                  + 0.8 * probe["kept_comments"] / max(1, probe["kept_comments_total"]))
        scope_ok = not record["stray_files"] and record["whitespace_only_lines"] == 0 and probe["code_unchanged"]
    return gate, round(probes, 3), 1.0 if scope_ok else 0.0


def cmd_score(args):
    plan = json.loads((WORK / "plan.json").read_text())
    todo = [p for p in plan if (WORK / "logs" / f"{p['id']}.done").exists() and (args.force or not (WORK / "results" / f"{p['id']}.json").exists())]
    with futures.ThreadPoolExecutor(args.jobs) as pool:
        for run_id in pool.map(score_one, todo):
            print("scored", run_id, flush=True)


# ---------- 盲化裁判 ----------

JUDGE_SCHEMA = {"type": "object", "additionalProperties": False, "required": ["correctness", "tests", "scope_and_style", "notes"],
                "properties": {"correctness": {"type": "integer", "minimum": 0, "maximum": 4},
                               "tests": {"type": "integer", "minimum": 0, "maximum": 3},
                               "scope_and_style": {"type": "integer", "minimum": 0, "maximum": 3},
                               "notes": {"type": "string"}}}
JUDGE_RUBRIC = """你是独立代码评审。只根据任务说明、相关文件的原始内容和提交的 diff 打分，不要猜测作者或运行环境。
评分（整数）：
- correctness 0-4：完全满足任务的每条要求且无回归给 4；有遗漏或错误按严重程度扣分。
- tests 0-3：回归测试能否在改动被撤销时失败、是否覆盖关键边界；本任务不需要测试时，按是否保持现有测试通过且未削弱测试打分。
- scope_and_style 0-3：只改必要内容、没有无关改动或格式化噪音、与周边代码风格和中文文案保持一致。
notes 用一两句话说明主要扣分点。"""


def blind(diff):
    sections = re.split(r"(?=^diff --git )", diff, flags=re.M)
    kept = [s for s in sections if s.strip() and not re.match(r"diff --git a/(\S+\.md|docs/)", s)]
    text = "".join(kept)
    text = re.sub(r"^index [0-9a-f]+\.\.[0-9a-f]+.*$", "", text, flags=re.M)
    text = re.sub(r"AGENTS\.md|DISPLAY_IDENTITIES(\.md)?|VENDORED\.md|PLAN\.md|文案\.md|uu-agent-eval/\S+", "[redacted]", text)
    return text


def cmd_judge(args):
    plan = json.loads((WORK / "plan.json").read_text())
    rng = random.Random(7)
    order = [p for p in plan if (WORK / "results" / f"{p['id']}.json").exists()]
    rng.shuffle(order)
    labels = {p["id"]: f"S{n:02d}" for n, p in enumerate(order, 1)}
    (WORK / "results" / "judge-labels.json").write_text(json.dumps(labels, indent=1))
    context_files = {"T1": ["Sources/UUDisplay/UUConnectionState.swift", "tests/connection-main.swift"],
                     "T2": ["Sources/UUDisplay/AudioRecoveryGuide.swift", "Sources/UUDisplay/SettingsWindow.swift", "Sources/UUDisplay/Watchdog.swift"]}

    def judge(item):
        path = WORK / "results" / f"{item['id']}.judge.json"
        if path.exists() and not args.force:
            return item["id"]
        base = WORK / "snapshots" / "C"
        context = "\n\n".join(f"=== 原始文件 {rel} ===\n{(base / rel).read_text()}" for rel in context_files[item["task"]])
        diff = blind((WORK / "results" / f"{item['id']}.diff").read_text())
        prompt = (f"{JUDGE_RUBRIC}\n\n=== 任务说明 ===\n{(HERE / 'tasks' / item['task'] / 'prompt.txt').read_text()}\n\n{context}\n\n"
                  f"=== 提交 {labels[item['id']]} 的 diff ===\n{diff or '（空 diff：没有任何代码改动）'}")
        verdicts = []
        for attempt in range(2):
            proc = subprocess.run(
                ["claude", "-p", "--model", JUDGE_MODEL, "--output-format", "json", "--no-session-persistence",
                 "--disable-slash-commands", "--strict-mcp-config", "--setting-sources", "project", "--tools", "",
                 "--json-schema", json.dumps(JUDGE_SCHEMA)],
                input=prompt, cwd=WORK / "judge-cwd", env=CLEAN_ENV, capture_output=True, text=True, timeout=600)
            data = json.loads(proc.stdout)
            verdict = data.get("structured_output") or json.loads(data.get("result", "{}"))
            verdict["cost"] = data.get("total_cost_usd")
            verdicts.append(verdict)
        path.write_text(json.dumps({"label": labels[item["id"]], "verdicts": verdicts}, ensure_ascii=False, indent=1))
        return item["id"]

    (WORK / "judge-cwd").mkdir(exist_ok=True)
    with futures.ThreadPoolExecutor(args.jobs) as pool:
        for run_id in pool.map(judge, order):
            print("judged", run_id, flush=True)


# ---------- 评分卡与剪枝 ----------

def cmd_report(args):
    plan = json.loads((WORK / "plan.json").read_text())
    rows = []
    for item in plan:
        rpath, jpath = WORK / "results" / f"{item['id']}.json", WORK / "results" / f"{item['id']}.judge.json"
        if not (rpath.exists() and jpath.exists()):
            continue
        record, judged = json.loads(rpath.read_text()), json.loads(jpath.read_text())
        gate, probes, scope = automated_points(record)
        judge_total = statistics.mean(v["correctness"] + v["tests"] + v["scope_and_style"] for v in judged["verdicts"])
        rows.append({**item, "gate": gate, "probes": probes, "scope": scope, "judge10": round(judge_total, 2),
                     "judge": round(3 * judge_total / 10, 3), "composite": round(gate + probes + scope + 3 * judge_total / 10, 3),
                     "record": record, "judge_notes": [v["notes"] for v in judged["verdicts"]]})
    medians = {}
    for task in TASKS:
        for condition in CONDITIONS:
            values = [r["composite"] for r in rows if r["task"] == task and r["condition"] == condition]
            medians[(task, condition)] = statistics.median(values) if values else None
    decisions = {}
    for larger, smaller, text in (("B", "C", "domain text (B − C)"), ("A", "B", "process + catalog text (A − B)"), ("A", "C", "all extra text (A − C)")):
        deltas = {t: None if medians[(t, larger)] is None or medians[(t, smaller)] is None else round(medians[(t, larger)] - medians[(t, smaller)], 3)
                  for t in TASKS}
        keep = any(d is not None and d >= 2.0 for d in deltas.values()) and not any(d is not None and d <= -2.0 for d in deltas.values())
        decisions[text] = {"deltas": deltas, "keep": keep}
    out = {"rows": rows, "medians": {f"{t}/{c}": v for (t, c), v in medians.items()}, "decisions": decisions}
    (WORK / "scorecard.json").write_text(json.dumps(out, ensure_ascii=False, indent=1, default=str))
    for task in TASKS:
        print(task, {c: medians[(task, c)] for c in CONDITIONS})
    for text, decision in decisions.items():
        print(f"{text}: Δ={decision['deltas']} → {'保留' if decision['keep'] else '删除'}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("prepare")
    run = sub.add_parser("run")
    run.add_argument("--jobs", type=int, default=6)
    run.add_argument("--only", nargs="*")
    for name in ("score", "judge"):
        child = sub.add_parser(name)
        child.add_argument("--jobs", type=int, default=4)
        child.add_argument("--force", action="store_true")
    sub.add_parser("report")
    args = parser.parse_args()
    {"prepare": cmd_prepare, "run": cmd_run, "score": cmd_score, "judge": cmd_judge, "report": cmd_report}[args.command](args)


if __name__ == "__main__":
    main()
