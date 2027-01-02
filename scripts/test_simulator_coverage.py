"""Exercise the simulator coverage check in disposable, real Git worktrees."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from check_simulator_coverage import case_bodies, missing_tests


SCRIPT = Path(__file__).with_name("check_simulator_coverage.py")
NATIVE = "Tests/PriceTests.swift"
UI = "UITests/PriceUITests.swift"
LOGIC = "CardShowScanner/Price.swift"
VIEW = "CardShowScanner/PriceView.swift"
CASE = """final class PriceTests: XCTestCase {
    func testPrice() throws {
        XCTAssertEqual(price, 5)
    }
}
"""


class SimulatorCoverageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="scanner check ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Simulator tests")
        self.git("config", "user.email", "tests@example.invalid")
        (self.root / "scripts").mkdir()
        shutil.copyfile(SCRIPT, self.root / "scripts" / SCRIPT.name)
        self.write(LOGIC, "let price = 5")
        self.write(VIEW, "struct PriceView {}")
        self.write(NATIVE, CASE)
        self.write(UI, CASE)
        self.commit()
        self.base = self.git("rev-parse", "HEAD")

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def write(self, path, content):
        dest = self.root / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(content)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-qm", "Fixture")

    def check(self, base):
        return subprocess.run([sys.executable, str(self.root / "scripts" / SCRIPT.name), "--base", base],
                              cwd=self.root.parent, text=True, capture_output=True)

    def test_clean_docs_tools_and_test_only_edits_need_no_app_tests(self):
        self.assertIsNone(missing_tests(self.root))
        self.write("docs/TestWorkflow.md", "Review")
        self.write("scripts/tool.py", "print(1)")
        self.write(UI, CASE.replace("5", "6"))
        self.assertIsNone(missing_tests(self.root))

    def test_staged_logic_and_unstaged_case_update(self):
        self.write(LOGIC, "let price = 6")
        self.git("add", LOGIC)
        self.assertIn(LOGIC, missing_tests(self.root))
        self.write(NATIVE, CASE.replace("5", "6"))
        self.assertIsNone(missing_tests(self.root))

    def test_new_view_needs_ui_even_with_native_tests_and_counts_untracked_cases(self):
        self.write("CardShowScanner/Tags/Tag PickerView.swift", "struct TagPickerView {}")
        self.write(NATIVE, CASE.replace("5", "6"))
        self.assertIn("in UITests/ for", missing_tests(self.root))
        self.write("UITests/NewTests.swift", "    func testLabel() { XCTAssertTrue(label.exists) }")
        self.assertIsNone(missing_tests(self.root))

    def test_deletion_and_move_out_of_app_still_require_coverage(self):
        self.git("mv", VIEW, "Old Price.swift")
        self.git("rm", "-q", LOGIC)
        message = missing_tests(self.root)
        self.assertIn(VIEW, message)
        self.assertIn(LOGIC, message)
        self.write(UI, CASE.replace("5", "6"))
        self.assertIsNone(missing_tests(self.root))

    def test_comments_helpers_empty_cases_and_deletions_do_not_count(self):
        self.write("CardShowScanner/Resources/ScannerRuntime/change.js", "updated")
        self.git("rm", "-q", UI)
        self.write("UITests/Helper.swift", "func openApp() { app.launch() }")
        self.write("Tests/JavaScript/Price.test.cjs", "assert(true)")
        self.write(NATIVE, CASE.replace("XCTAssert", "  // example\n        XCTAssert")
                   + "func testNothing() {}\n")
        self.assertIsNotNone(missing_tests(self.root))
        self.write(NATIVE, CASE + "func testPriceAgain() async throws {\n    XCTAssertTrue(valid)\n}\n")
        self.assertIsNone(missing_tests(self.root))

    def test_renaming_a_test_file_is_not_new_coverage(self):
        self.write("Config/AppInfo.plist", "info")
        self.git("mv", NATIVE, "Tests/RenamedTests.swift")
        self.assertIsNotNone(missing_tests(self.root))

    def test_removing_assertions_or_adding_comments_or_setup_alone_does_not_count(self):
        self.write(NATIVE, CASE.replace("XCTAssertEqual", "XCTAssertTrue(valid)\n        XCTAssertEqual"))
        self.commit()
        self.write(LOGIC, "let price = 7")
        for sample in (CASE, CASE.replace("5", "5 /* TODO */"),
                       "func testNew() { /* XCTAssertTrue(valid) */ }",
                       "func testNew() { setup() }"):
            with self.subTest(sample=sample):
                self.write(NATIVE, sample)
                self.assertIsNotNone(missing_tests(self.root))

    def test_expectations_including_urls_remain_detectable(self):
        self.write(LOGIC, "let price = 7")
        self.write(NATIVE, 'func testLink() { expectURL("https://example.org/old") }')
        self.commit()
        self.write(LOGIC, "let price = 9")
        self.write(NATIVE, 'func testLink() { expectURL("https://example.org/new") }')
        self.assertIsNone(missing_tests(self.root))

    def test_pushed_range_first_branch_and_missing_history(self):
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        self.write(LOGIC, "let price = 7")
        self.commit()
        for base in (self.base, "0" * 40):
            result = self.check(base)
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn(LOGIC, result.stderr)
        self.write("docs/Guide.md", "No change to tests")
        self.commit()
        self.assertEqual(self.check(self.base).returncode, 1)
        self.write(NATIVE, CASE.replace("5", "7"))
        self.commit()
        self.assertEqual(self.check(self.base).returncode, 0)
        missing = self.check("missing-base")
        self.assertEqual(missing.returncode, 2)
        self.assertIn("git diff failed (exit 128)", missing.stderr)
        self.assertIn("missing-base", missing.stderr.split("exit 128)")[-1])
        self.assertNotIn("returned non-zero exit status", missing.stderr)

    def test_local_check_preserves_fatal_git_reason_for_unborn_head(self):
        self.git("symbolic-ref", "HEAD", "refs/heads/unborn")
        with self.assertRaises(subprocess.SubprocessError) as caught:
            missing_tests(self.root)
        message = str(caught.exception)
        self.assertIn("git diff failed (exit 128)", message)
        self.assertIn("HEAD", message.split("Check git status")[0])
        self.assertIn("git rev-parse --verify HEAD", message)

    def test_walkthrough_methods_are_detected(self):
        for name in ("ReviewSellerUITests", "ReviewWorkflowUITests", "ReviewShowUITests", "ReviewExplorerUITests"):
            source = (SCRIPT.parents[1] / "UITests" / (name + ".swift")).read_text()
            self.assertEqual(len(case_bodies(source)), source.count("func test"))
