"""Gate wiring and exit status in a temporary checkout, without Swift or a build."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

GATE = Path(__file__).resolve().parents[1] / "run-arch-gates.sh"
CHECKER = "scripts/check-architecture-boundaries.py"
BUDGET = "docs/architecture/phase1-budget.json"
STATIC = {
    "schema": "flayer-arch-budget/v1", "status": "uncalibrated",
    "max_reverse_layer_edge_total": 1, "max_non_ui_appkit_total": 0,
    "max_excluded_uiswiftui_files": 0, "max_bidirectional_cycle_count": 2,
    "max_reverse_edges": {"Example": {"ExampleType": 1}},
    "required_pure_targets": ["FlayerDomainRules"],
}


class ArchGateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        (self.root / "scripts").mkdir()
        self.gate = self.root / "scripts" / GATE.name
        shutil.copyfile(GATE, self.gate)
        self.checker = self.root / CHECKER
        self.budget = self.root / BUDGET
        self.budget.parent.mkdir(parents=True)
        self.budget.write_text(json.dumps(STATIC))
        self.env = {"HOME": tmp.name, "TMPDIR": tmp.name, "PATH": os.defpath,
                    "GIT_CONFIG_NOSYSTEM": "1"}
        self.git("init", "-q")
        for name in ("flayer_l10n_block.py", "flayer_l10n_fragment.py",
                     "generate-sources-table.py", "generate-third-party-notices.py"):
            (self.root / "scripts" / name).write_text("# public gate fixture\n")

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.root, env=self.env, check=True,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def install_checker(self, body=None, *, track=True):
        # Exact arguments, not just a successful process, are the contract.
        if body is None:
            body = f"import sys\nprint('CANONICAL_RAN')\nsys.exit(sys.argv[1:] != ['--enforce-budget', {BUDGET!r}])\n"
        self.checker.write_text(body)
        if track:
            self.git("add", "--", CHECKER)

    def run_gate(self, *args):
        return subprocess.run(["bash", str(self.gate), "--fast", *args], cwd=self.root,
                              env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              text=True, timeout=30)

    def test_static_budget_runs_even_when_runtime_is_uncalibrated(self):
        self.install_checker()
        for args in ((), ("--arch-check", CHECKER)):
            with self.subTest(args=args):
                run = self.run_gate(*args)
                self.assertEqual(run.returncode, 0, run.stdout)
                for expected in (f"checker={CHECKER} static-budget={BUDGET}", "CANONICAL_RAN",
                                 "PASS architecture boundaries (static budget)",
                                 "SKIPPED measured runtime budget", "SKIPPED forbidden names",
                                 "Gates: result=PASS failures=0"):
                    self.assertIn(expected, run.stdout)

    def test_absent_untracked_or_symlink_checker_fails_fast_gate(self):
        for kind in ("missing", "untracked", "symlink"):
            with self.subTest(kind=kind):
                if kind == "untracked":
                    self.install_checker(track=False)
                elif kind == "symlink":
                    target = self.checker.with_name("fixture.py")
                    self.checker.rename(target)
                    self.checker.symlink_to(target.name)
                    self.git("add", "--", CHECKER)
                run = self.run_gate()
                self.assertEqual(run.returncode, 1, run.stdout)
                self.assertIn("static budget not enforced", run.stdout)
                self.assertIn("FAIL architecture boundaries", run.stdout)
                self.assertIn("Gates: result=FAIL", run.stdout)
                self.assertNotIn("CANONICAL_RAN", run.stdout)

    def test_other_tracked_checker_is_neither_discovered_nor_accepted(self):
        other = "scripts/check-arch-boundaries.py"
        (self.root / other).write_text("print('ALTERNATE_RAN')\n")
        self.git("add", "--", other)
        for args, code in (((), 1), (("--arch-check", other), 2)):
            with self.subTest(args=args):
                run = self.run_gate(*args)
                self.assertEqual(run.returncode, code, run.stdout)
                self.assertNotIn("ALTERNATE_RAN", run.stdout)

    def test_checker_failure_is_reported_and_propagated(self):
        self.install_checker("print('fixture budget exceeded')\nraise SystemExit(1)\n")
        run = self.run_gate()
        self.assertEqual(run.returncode, 1, run.stdout)
        self.assertIn("fixture budget exceeded", run.stdout)
        self.assertIn("FAIL architecture boundaries", run.stdout)
        self.assertIn("Gates: result=FAIL failures=1", run.stdout)

    def test_missing_or_invalid_static_budget_is_not_green(self):
        self.install_checker()
        without_required = {k: v for k, v in STATIC.items() if k != "required_pure_targets"}
        for value in (
            None,
            "{",
            "{}",
            json.dumps({**STATIC, "max_reverse_edges": {}}),
            json.dumps({**STATIC, "max_reverse_layer_edge_total": False}),
            json.dumps(without_required),
            json.dumps({**STATIC, "required_pure_targets": []}),
            json.dumps({**STATIC, "required_pure_targets": "FlayerDomainRules"}),
            json.dumps({**STATIC, "required_pure_targets": [""]}),
            json.dumps({**STATIC, "required_pure_targets": [" FlayerDomainRules"]}),
            json.dumps({**STATIC, "required_pure_targets": ["FlayerDomainRules", "FlayerDomainRules"]}),
        ):
            with self.subTest(value=value):
                if value is None:
                    self.budget.unlink()
                else:
                    self.budget.write_text(value)
                run = self.run_gate()
                self.assertEqual(run.returncode, 1, run.stdout)
                self.assertIn("FAIL architecture boundaries", run.stdout)
                self.assertNotIn("CANONICAL_RAN", run.stdout)

    def test_runtime_opt_in_fails_without_calibration_or_measurement(self):
        self.install_checker()
        for status, reason in (("uncalibrated", "uncalibrated"), ("calibrated", "--bench-report")):
            with self.subTest(status=status):
                self.budget.write_text(json.dumps({**STATIC, "status": status}))
                run = self.run_gate("--enforce-budget")
                self.assertEqual(run.returncode, 1, run.stdout)
                self.assertIn(reason, run.stdout)
                self.assertIn("PASS architecture boundaries", run.stdout)
                self.assertIn("FAIL Phase 1 measured runtime budget", run.stdout)

    def test_public_script_path_wiring_only_names_the_canonical_checker(self):
        # A dev-only path in even a comment or help text breaks export hygiene.
        references = re.findall(r"scripts/check-[\w-]+\.(?:py|sh)\b", GATE.read_text())
        self.assertEqual(set(references), {CHECKER})


if __name__ == "__main__":
    unittest.main()
