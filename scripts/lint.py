#!/usr/bin/env python3
"""仓库规则检查：用代码代替 AGENTS.md 与各类说明文档中可以机械判定的约定。

用法：python3 scripts/lint.py [仓库根目录]
每条违规输出 `路径:行: [规则] 说明`，有违规时退出码为 1。scripts/test-connection.sh 会先运行本检查。
"""
import pathlib
import re
import subprocess
import sys

# 仅有 Command Line Tools 时缺少这些宏的插件（macOS 27 SDK 实测），CI 的完整 Xcode 编译不会报错。
CLT_MISSING_MACROS = {
    "@State": re.compile(r"@State\b(?!Object)"),
    "@Entry": re.compile(r"@Entry\b"),
    "#Preview": re.compile(r"#Preview\b"),
    "@Previewable": re.compile(r"@Previewable\b"),
}
# 历史文件一个文件放多个界面类型，保持原名；新增文件须以主类型命名。
LEGACY_UNNAMED_FILES = {
    "Sources/UUDisplay/AboutWindow.swift",
    "Sources/UUDisplay/Config.swift",
    "Sources/UUDisplay/PermissionsWindow.swift",
    "Sources/UUDisplay/SettingsWindow.swift",
    "Sources/UUDisplay/SetupWizard.swift",
}
AGENTS_MD_BUDGET = 1024
# 只跟踪这些 Markdown：README.md 与 docs/HEADLESS.md 写给用户，AGENTS.md 是唯一的代理指令。
# 其余说明文档在 tools/agent-eval 的消融评测中没有带来收益，已删除。
MARKDOWN_ALLOWLIST = {"README.md", "AGENTS.md", "docs/HEADLESS.md"}
PATH_PREFIXES = ("Sources", "scripts", "tests", "docs", "Assets", "Vendor", ".github")
TEXT_SUFFIXES = {".swift", ".sh", ".py", ".md", ".txt", ".yml", ".yaml", ".h", ".m"}
SKIP_DIRS = {".git", ".build", ".swiftpm", "build", "dist", "__pycache__"}
TYPE_DECL = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|private|fileprivate|internal|final|open|indirect)\s+)*"
    r"(?:class|struct|enum|actor|protocol)\s+([A-Za-z_]\w*)", re.M)
PATH_REF = re.compile(r"(?<![\w./@-])((?:%s)/[\w@.{},+/-]*[\w}/])" % "|".join(re.escape(p) for p in PATH_PREFIXES))
MD_LINK = re.compile(r"\]\(([^)\s]+)\)")
BARE_MD = re.compile(r"(?<![\w./-])([\w-]+\.md)\b")


class Lint:
    def __init__(self, root: pathlib.Path, legacy_unnamed=LEGACY_UNNAMED_FILES):
        self.root = root
        self.legacy_unnamed = set(legacy_unnamed)
        self.errors = []

    def error(self, path, line, rule, message):
        self.errors.append(f"{path}:{line}: [{rule}] {message}")

    def files(self):
        try:
            out = subprocess.run(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                                 cwd=self.root, capture_output=True, check=True).stdout.decode()
            names = sorted({n for n in out.split("\0") if n and (self.root / n).is_file()})
        except (OSError, subprocess.CalledProcessError):
            names = sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*")
                           if p.is_file() and not SKIP_DIRS.intersection(p.relative_to(self.root).parts))
        return names

    def text(self, rel):
        return (self.root / rel).read_text(encoding="utf-8", errors="replace")

    def run(self):
        files = self.files()
        self.basenames = {pathlib.PurePath(f).name for f in files}
        swift = [f for f in files if f.endswith(".swift")]
        for rel in swift:
            code = strip_swift_comments_and_strings(self.text(rel))
            self.check_macros(rel, code)
            if rel.startswith("Sources/"):
                self.check_indentation(rel, self.text(rel))
        self.check_file_names(swift)
        self.check_test_wiring(files)
        self.check_local_packages(files)
        self.check_release_version()
        self.check_references(files)
        self.check_agents_budget()
        self.check_markdown(files)
        return self.errors

    def check_macros(self, rel, code):
        for name, pattern in CLT_MISSING_MACROS.items():
            for match in pattern.finditer(code):
                self.error(rel, code.count("\n", 0, match.start()) + 1, "clt-macro",
                           f"{name} 是 SwiftUI 宏，仅有 Command Line Tools 时无法编译；"
                           "界面状态放进 ObservableObject，并用 @StateObject / @ObservedObject 持有")

    def check_indentation(self, rel, source):
        previous = None
        for number, line in enumerate(source.splitlines(), 1):
            if not line.strip():
                continue
            indent = len(line) - len(line.lstrip(" "))
            if line[:len(line) - len(line.lstrip())].count("\t"):
                self.error(rel, number, "indent", "缩进只用空格")
            elif previous is not None and previous[1].endswith("{") and indent % 4 and indent != previous[0] + 4:
                self.error(rel, number, "indent", "代码块按 4 个空格缩进")
            code = re.sub(r"//.*$", "", line).rstrip()
            previous = (indent, code)

    def check_file_names(self, swift):
        for rel in self.legacy_unnamed - set(swift):
            self.error("scripts/lint.py", 1, "file-name", f"LEGACY_UNNAMED_FILES 中的 {rel} 已不存在，请移除")
        for rel in swift:
            path = pathlib.PurePath(rel)
            if not rel.startswith("Sources/") or path.name == "main.swift" or rel in self.legacy_unnamed:
                continue
            names = TYPE_DECL.findall(strip_swift_comments_and_strings(self.text(rel)))
            if path.stem not in names:
                self.error(rel, 1, "file-name", f"文件名须与文件中的主类型同名（当前类型：{', '.join(names) or '无'}）")

    def check_test_wiring(self, files):
        runners = {f: self.text(f) for f in files if re.fullmatch(r"scripts/test-[\w-]+\.sh", f)}
        suite = runners.get("scripts/test-connection.sh", "")
        for rel in files:
            path = pathlib.PurePath(rel)
            if path.parent.as_posix() != "tests":
                continue
            if path.suffix == ".swift" and not path.name.endswith("-main.swift"):
                self.error(rel, 1, "test-wiring", "Swift 测试命名为 tests/<功能>-main.swift（@main + precondition）")
            elif path.suffix == ".swift" and not any(rel in text for text in runners.values()):
                self.error(rel, 1, "test-wiring", "测试未接入 scripts/test-connection.sh")
            elif path.suffix == ".py" and rel not in suite:
                self.error(rel, 1, "test-wiring", "测试未接入 scripts/test-connection.sh")

    def check_local_packages(self, files):
        for rel in files:
            if pathlib.PurePath(rel).name == "Package.swift":
                for number, line in enumerate(self.text(rel).splitlines(), 1):
                    if re.search(r"\.package\s*\(\s*url\s*:", line):
                        self.error(rel, number, "local-deps", "依赖须以本地副本放在 Vendor/ 并用 .package(path:) 引用")
        if (self.root / "Package.resolved").exists() and re.search(r'"identity"', self.text("Package.resolved")):
            self.error("Package.resolved", 1, "local-deps", "不应存在远程依赖记录")

    def check_release_version(self):
        build = self.root / "scripts/build-app.sh"
        readme = self.root / "README.md"
        if not (build.exists() and readme.exists()):
            return
        match = re.search(r'VERSION="\$\{VERSION:-([0-9.]+)\}"', build.read_text())
        if not match:
            self.error("scripts/build-app.sh", 1, "release-version", "找不到默认 VERSION")
            return
        version, text = match.group(1), readme.read_text()
        expected = {"版本徽章": f"release-{version}-blue", "DMG 文件名": f"UUyc-companion-{version}.dmg",
                    "本地默认版本": f"本地默认版本为 `{version}`"}
        for label, needle in expected.items():
            if needle not in text:
                self.error("README.md", 1, "release-version", f"{label}须与 scripts/build-app.sh 的 VERSION {version} 一致")
        for other in set(re.findall(r"UUyc-companion-(\d+\.\d+\.\d+)\.dmg", text)) - {version}:
            self.error("README.md", 1, "release-version", f"下载说明仍是 {other}，应为 {version}")

    def check_references(self, files):
        for rel in files:
            path = pathlib.PurePath(rel)
            # 消融评测要从基线提交重建已删除的文档，引用它们是有意的。
            if path.suffix not in TEXT_SUFFIXES or rel == "scripts/lint.py" or rel.startswith(("tests/", "tools/agent-eval/")):
                continue
            for number, line in enumerate(self.text(rel).splitlines(), 1):
                for ref in PATH_REF.findall(line):
                    for target in expand_braces(ref.rstrip(".")):
                        # 资源可以只写主名，如 Assets/AppIcon/MenuBarIconTemplate 指 .png / @2x.png / .svg。
                        base = self.root / target
                        if not base.exists() and not any(base.parent.glob(glob_escape(base.name) + "[.@]*")):
                            self.error(rel, number, "dead-ref", f"引用的路径 {target} 不存在")
                if path.suffix == ".md":
                    for target in MD_LINK.findall(line):
                        target = target.split("#", 1)[0]
                        if target and "://" not in target and not target.startswith("mailto:"):
                            if not (self.root / path.parent / target).exists():
                                self.error(rel, number, "dead-ref", f"链接 {target} 不存在")
                for name in BARE_MD.findall(line):
                    if name not in self.basenames:
                        self.error(rel, number, "dead-ref", f"引用的文档 {name} 不存在")

    def check_agents_budget(self):
        agents = self.root / "AGENTS.md"
        if agents.exists() and agents.stat().st_size > AGENTS_MD_BUDGET:
            self.error("AGENTS.md", 1, "agents-budget",
                       f"AGENTS.md 上限 {AGENTS_MD_BUDGET} 字节：能写成检查的约定放进 scripts/lint.py 或测试；"
                       "新增文字须先通过 tools/agent-eval 的消融评测")

    def check_markdown(self, files):
        for rel in files:
            if rel.endswith(".md") and rel not in MARKDOWN_ALLOWLIST:
                self.error(rel, 1, "md-allowlist",
                           "不再新增说明文档：能写成检查的放进 scripts/lint.py 或测试；给代理看的文字先通过 "
                           "tools/agent-eval 的消融评测，给用户看的指南从 README 链接，再加入 MARKDOWN_ALLOWLIST")


def glob_escape(name):
    return re.sub(r"([*?\[])", r"[\1]", name)


def expand_braces(ref):
    match = re.search(r"\{([^{}]*)\}", ref)
    if not match:
        return [ref]
    head, tail = ref[:match.start()], ref[match.end():]
    return [expanded for option in match.group(1).split(",") for expanded in expand_braces(head + option + tail)]


def strip_swift_comments_and_strings(source):
    """把注释和字符串字面量替换为空格，保留换行以便定位行号。"""
    out, i, n, depth = [], 0, len(source), 0
    while i < n:
        if source.startswith("/*", i):
            depth, i = depth + 1, i + 2
            out.append("  ")
        elif depth and source.startswith("*/", i):
            depth, i = depth - 1, i + 2
            out.append("  ")
        elif depth:
            out.append("\n" if source[i] == "\n" else " ")
            i += 1
        elif source.startswith("//", i):
            end = source.find("\n", i)
            end = n if end < 0 else end
            out.append(" " * (end - i))
            i = end
        elif source.startswith('"""', i):
            end = source.find('"""', i + 3)
            end = n if end < 0 else end + 3
            out.append("".join("\n" if c == "\n" else " " for c in source[i:end]))
            i = end
        elif source[i] == '"':
            j = i + 1
            while j < n and source[j] not in '"\n':
                j += 2 if source[j] == "\\" else 1
            out.append(" " * (min(j + 1, n) - i))
            i = j + 1
        else:
            out.append(source[i])
            i += 1
    return "".join(out)


def main(argv):
    root = pathlib.Path(argv[1]).resolve() if len(argv) > 1 else pathlib.Path(__file__).resolve().parent.parent
    errors = Lint(root).run()
    for line in errors:
        print(line)
    if errors:
        print(f"❌ lint：{len(errors)} 处违规", file=sys.stderr)
        return 1
    print("✅ lint 通过")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
