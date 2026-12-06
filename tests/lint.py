import importlib.util
import pathlib
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("lint", ROOT / "scripts/lint.py")
lint = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lint)


class LintTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        self.write("scripts/test-connection.sh", "swiftc tests/demo-main.swift\npython3 tests/demo.py\n")
        self.write("tests/demo-main.swift", "@main enum T { static func main() {} }\n")
        self.write("tests/demo.py", "")
        self.write("Package.swift", '.package(path: "Vendor/Kit"),\n')
        self.write("Vendor/Kit/Package.swift", "")
        self.write("Sources/App/Widget.swift", "struct Widget {\n    var n = 0\n}\n")

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(textwrap.dedent(text))

    def rules(self):
        return [line.split("[", 1)[1].split("]", 1)[0] for line in lint.Lint(self.root, legacy_unnamed=()).run()]

    def test_clean_repository_passes(self):
        self.assertEqual(self.rules(), [])

    def test_clt_missing_macros_are_rejected_outside_comments_and_strings(self):
        self.write("Vendor/Kit/Sources/Kit/View.swift", """\
            // 原为 @State，见说明
            let note = "@State"
            struct Box { @StateObject var box = Model() }
            struct V { @State var n = 0 }
            #Preview { V() }
            extension EnvironmentValues { @Entry var x = 0 }
            """)
        self.assertEqual(self.rules(), ["clt-macro", "clt-macro", "clt-macro"])

    def test_block_indentation_uses_four_spaces_but_allows_aligned_closures(self):
        self.write("Sources/App/Aligned.swift", """\
            struct Aligned {
                init(a: Int,
                     run: () -> Void = {
                         print(1)
                     }) {
                    print(a)
                }
            }
            """)
        self.assertEqual(self.rules(), [])
        self.write("Sources/App/Widget.swift", "struct Widget {\n  var n = 0\n}\n")
        self.assertEqual(self.rules(), ["indent"])
        self.write("Sources/App/Widget.swift", "struct Widget {\n\tvar n = 0\n}\n")
        self.assertEqual(self.rules(), ["indent"])

    def test_source_files_are_named_after_a_declared_type(self):
        self.write("Sources/App/Helpers.swift", "enum Other {}\n")
        self.write("Sources/App/main.swift", "print(1)\n")
        self.assertEqual(self.rules(), ["file-name"])

    def test_tests_follow_naming_and_are_wired_into_a_runner(self):
        self.write("tests/orphan-main.swift", "")
        self.write("tests/helper.swift", "")
        self.write("tests/orphan.py", "")
        self.assertEqual(sorted(self.rules()), ["test-wiring", "test-wiring", "test-wiring"])

    def test_dependencies_must_be_local(self):
        self.write("Package.swift", '.package(url: "https://example.com/x.git", from: "1.0.0"),\n')
        self.assertEqual(self.rules(), ["local-deps"])

    def test_release_version_matches_readme(self):
        self.write("scripts/build-app.sh", 'VERSION="${VERSION:-1.2.0}"\n')
        self.write("README.md", "release-1.2.0-blue UUyc-companion-1.2.0.dmg 本地默认版本为 `1.2.0`\n")
        self.assertEqual(self.rules(), [])
        self.write("README.md", "release-1.2.0-blue UUyc-companion-1.1.9.dmg 本地默认版本为 `1.2.0`\n")
        self.assertEqual(self.rules(), ["release-version", "release-version"])

    def test_references_to_removed_files_are_rejected(self):
        self.write("Assets/Icon.png", "")
        self.write("README.md", "[ok](Assets/Icon.png) [gone](docs/GONE.md) 见 Assets/Icon\n")
        self.write("scripts/build.sh", "# 说明见 docs/MISSING.md 与 NOTES.md\ncp Assets/Icon.png out/\n")
        self.write("tools/agent-eval/eval.py", 'DOCS = ["docs/GONE.md", "PLAN.md"]\n')
        self.assertEqual(sorted(self.rules()), ["dead-ref", "dead-ref", "dead-ref", "dead-ref"])

    def test_markdown_is_limited_to_the_allowlist(self):
        self.write("README.md", "说明\n")
        self.write("AGENTS.md", "- 规则\n")
        self.write("docs/HEADLESS.md", "指南\n")
        self.assertEqual(self.rules(), [])
        self.write("docs/NOTES.md", "笔记\n")
        self.assertEqual(self.rules(), ["md-allowlist"])

    def test_agents_md_has_a_byte_budget(self):
        self.write("AGENTS.md", "x" * lint.AGENTS_MD_BUDGET)
        self.assertEqual(self.rules(), [])
        self.write("AGENTS.md", "x" * (lint.AGENTS_MD_BUDGET + 1))
        self.assertEqual(self.rules(), ["agents-budget"])


if __name__ == "__main__":
    unittest.main()
