import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parents[1] / "check-architecture-boundaries.py"
SPEC = importlib.util.spec_from_file_location("check_architecture_boundaries", SCRIPT_PATH)
MOD = importlib.util.module_from_spec(SPEC)
assert SPEC and SPEC.loader
SPEC.loader.exec_module(MOD)


class ArchitectureBoundariesTests(unittest.TestCase):
    def _write(self, root: Path, rel: str, content: str) -> None:
        p = root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")

    def test_detects_reverse_edges_and_pure_target_violations(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                'let p = Package(targets: [.target(name: "FlayerDomainRules"), .executableTarget(name: "Flayer")])\n',
            )
            self._write(
                root,
                "Sources/Flayer/Core/SampleCore.swift",
                "import AppKit\nfinal class SampleCore { let x = FlayerPreferencesStore.shared }\n",
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/BadRule.swift",
                "import AppKit\npublic struct BadRule {}\n",
            )
            metrics = MOD.collect_metrics(root)
            self.assertEqual(metrics["reverse_layer_edge_total"], 1)
            self.assertEqual(metrics["non_ui_appkit_total"], 1)
            self.assertEqual(len(metrics["pure_target_violations"]["FlayerDomainRules"]), 1)

            failures = MOD.check_budget(
                metrics,
                {
                    "required_pure_targets": ["FlayerDomainRules"],
                    "max_reverse_layer_edge_total": 0,
                    "max_non_ui_appkit_total": 0,
                },
            )
            self.assertEqual(len(failures), 3)

    def test_clean_pure_target_passes_budget(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                'let p = Package(targets: [.target(name: "FlayerDomainRules"), .executableTarget(name: "Flayer")])\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/ClockRule.swift",
                "import Foundation\npublic struct ClockRule: Sendable {}\n",
            )
            self._write(
                root,
                "Sources/Flayer/Core/CleanCore.swift",
                "import Foundation\nfinal class CleanCore {}\n",
            )
            metrics = MOD.collect_metrics(root)
            self.assertEqual(metrics["reverse_layer_edge_total"], 0)
            self.assertEqual(metrics["non_ui_appkit_total"], 0)
            self.assertEqual(metrics["pure_target_violations"]["FlayerDomainRules"], [])
            failures = MOD.check_budget(
                metrics,
                {
                    "required_pure_targets": ["FlayerDomainRules"],
                    "max_reverse_layer_edge_total": 0,
                    "max_non_ui_appkit_total": 0,
                    "max_excluded_uiswiftui_files": 0,
                },
            )
            self.assertEqual(failures, [])

    def test_ignores_commented_reverse_references_and_maps_subsystems(self) -> None:
        self.assertEqual(MOD.subsystem_for_relpath("Sources/Flayer/Core/A.swift"), "Core")
        self.assertEqual(MOD.subsystem_for_relpath("Sources/Flayer/Flayer/Model/Prefs.swift"), "Flayer/Model")
        self.assertEqual(MOD.subsystem_for_relpath("Sources/FlayerDomainRules/Rule.swift"), "FlayerDomainRules")
        self.assertIsNone(MOD.subsystem_for_relpath("Tests/FlayerTests/SampleTests.swift"))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(root, "Package.swift", '.executableTarget(name: "Flayer")\n')
            self._write(
                root,
                "Sources/Flayer/Core/Commented.swift",
                'import Foundation\n// FlayerPreferencesStore should not trigger a reverse edge\nlet url = "https://example.invalid/path"\n',
            )
            metrics = MOD.collect_metrics(root)
            self.assertEqual(metrics["reverse_layer_edge_total"], 0)
            self.assertEqual(metrics["non_ui_appkit_total"], 0)

    def test_cli_write_baseline_compare_and_enforce_budget(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                'let p = Package(targets: [\n'
                '    .target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules"),\n'
                '    .executableTarget(name: "Flayer"),\n'
                '])\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/Rules.swift",
                "import Foundation\npublic struct Rules: Sendable {}\n",
            )
            self._write(
                root,
                "Sources/Flayer/Core/CoreTypes.swift",
                "final class CoreAlpha { var m1: MediaAlpha?; var m2: MediaBeta? }\nfinal class CoreBeta {}\n",
            )
            self._write(
                root,
                "Sources/Flayer/Media/MediaTypes.swift",
                "final class MediaAlpha { var c1: CoreAlpha?; var c2: CoreBeta? }\nfinal class MediaBeta { let p = FlayerPreferencesStore.shared }\n",
            )
            self._write(
                root,
                "Sources/Flayer/UISwiftUI/DeadView.swift",
                "struct DeadView {}\n",
            )

            baseline_path = root / "out" / "baseline.json"
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                rc = MOD.main(["--root", str(root), "--write-baseline", str(baseline_path), "--json"])
            self.assertEqual(rc, 0)
            self.assertTrue(baseline_path.is_file())
            written = json.loads(baseline_path.read_text(encoding="utf-8"))
            self.assertEqual(written, json.loads(stdout.getvalue()))
            self.assertEqual(written["excluded_uiswiftui"]["files"], 1)
            self.assertEqual(written["bidirectional_cycle_count"], 1)
            self.assertEqual(written["reverse_layer_edges"]["Media"]["FlayerPreferencesStore"], ["Sources/Flayer/Media/MediaTypes.swift"])
            self.assertIn("pure_targets", written["enforcement_classification"]["hard_boundary_rules"])
            self.assertIn("reverse_layer_edges", written["enforcement_classification"]["heuristic_regression_metrics"])

            passing_budget = root / "budget-pass.json"
            passing_budget.write_text(
                json.dumps(
                    {
                        "required_pure_targets": ["FlayerDomainRules"],
                        "max_reverse_layer_edge_total": 1,
                        "max_reverse_edges": {"Media": {"FlayerPreferencesStore": 1}},
                        "max_excluded_uiswiftui_files": 1,
                        "max_bidirectional_cycle_count": 1,
                    }
                ),
                encoding="utf-8",
            )
            out_pass = io.StringIO()
            with contextlib.redirect_stdout(out_pass):
                rc_pass = MOD.main(
                    [
                        "--root",
                        str(root),
                        "--compare",
                        str(baseline_path),
                        "--enforce-budget",
                        str(passing_budget),
                    ]
                )
            self.assertEqual(rc_pass, 0)
            self.assertIn("ARCHITECTURE BUDGET OK", out_pass.getvalue())

            failing_budget = root / "budget-fail.json"
            failing_budget.write_text(
                json.dumps(
                    {
                        "required_pure_targets": ["FlayerDomainRules"],
                        "max_reverse_edges": {"Media": {"FlayerPreferencesStore": 0}},
                        "max_excluded_uiswiftui_files": 0,
                        "max_bidirectional_cycle_count": 0,
                    }
                ),
                encoding="utf-8",
            )
            out_fail, err_fail = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out_fail), contextlib.redirect_stderr(err_fail):
                rc_fail = MOD.main(["--root", str(root), "--enforce-budget", str(failing_budget)])
            self.assertEqual(rc_fail, 1)
            stderr_text = err_fail.getvalue()
            self.assertIn("Media -> FlayerPreferencesStore", stderr_text)
            self.assertIn("excluded UISwiftUI files regressed", stderr_text)
            self.assertIn("bidirectional_cycle_count regressed", stderr_text)

    def test_pure_target_rejects_non_foundation_imports_io_globals_and_manifest_deps(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                'let p = Package(targets: [\n'
                '    .target(name: "FlayerDomainRules", dependencies: ["CFlayerMPV"], path: "Sources/FlayerDomainRules"),\n'
                '    .executableTarget(name: "Flayer")\n'
                '])\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/Leaky.swift",
                "import Foundation\n"
                "import CoreGraphics\n"
                "@_exported import AppKit\n"
                "public import struct Darwin.stat\n"
                "/* import SwiftUI */\n"
                "public func touch() {\n"
                "    _ = FileManager.default\n"
                "    _ = URLSession.shared\n"
                "    _ = Process()\n"
                "}\n",
            )
            self._write(
                root,
                "Sources/Flayer/Core/CommentedAppKit.swift",
                "import Foundation\n/* import AppKit */\n// import AppKit\nlet s = \"\"\"\nimport AppKit\n\"\"\"\n",
            )
            metrics = MOD.collect_metrics(root)
            # Commented and string-literal AppKit imports in Core must not count as non-UI AppKit imports.
            self.assertEqual(metrics["non_ui_appkit_total"], 0)
            rules = {v["rule"] for v in metrics["pure_target_violations"]["FlayerDomainRules"]}
            self.assertIn("Package.swift declares non-empty dependencies for pure target", rules)
            self.assertIn("disallowed import: CoreGraphics", rules)
            self.assertIn("disallowed import: AppKit", rules)
            self.assertIn("disallowed import: Darwin", rules)
            self.assertNotIn("disallowed import: SwiftUI", rules)
            self.assertNotIn("disallowed import: Foundation", rules)
            self.assertIn("FileManager", rules)
            self.assertIn("URLSession", rules)
            self.assertIn("Process", rules)

            failures = MOD.check_budget(metrics, {"required_pure_targets": ["FlayerDomainRules"]})
            self.assertTrue(any("CoreGraphics" in f for f in failures))
            self.assertTrue(any("AppKit" in f for f in failures))
            self.assertTrue(any("FileManager" in f for f in failures))
            self.assertTrue(any("Package.swift declares non-empty dependencies" in f for f in failures))

    def test_required_pure_targets_fails_when_missing_or_empty_and_allows_empty_deps(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(root, "Package.swift", '.executableTarget(name: "Flayer")\n')
            metrics = MOD.collect_metrics(root)
            failures = MOD.check_budget(metrics, {"required_pure_targets": ["FlayerDomainRules"]})
            self.assertEqual(len(failures), 2)
            self.assertTrue(any("missing or has no compiled Swift files" in f for f in failures))
            self.assertTrue(any("not declared in Package.swift" in f for f in failures))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                '.target(name: "FlayerDomainRules", dependencies: [], path: "Sources/FlayerDomainRules")\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/Pure.swift",
                "import Foundation\n/* FileManager */\nlet label = \"import CoreGraphics\"\npublic struct Pure {}\n",
            )
            metrics = MOD.collect_metrics(root)
            self.assertEqual(metrics["pure_target_violations"]["FlayerDomainRules"], [])
            failures = MOD.check_budget(metrics, {"required_pure_targets": ["FlayerDomainRules"]})
            self.assertEqual(failures, [])

    def test_missing_empty_or_invalid_required_pure_targets_always_fails_budget(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                '.target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules")\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/Clean.swift",
                "import Foundation\npublic struct Clean {}\n",
            )
            metrics = MOD.collect_metrics(root)
            invalid_budgets = [
                {},
                {"required_pure_targets": []},
                {"required_pure_targets": None},
                {"required_pure_targets": "FlayerDomainRules"},
                {"required_pure_targets": [""]},
                {"required_pure_targets": ["   "]},
                {"required_pure_targets": [" FlayerDomainRules"]},
                {"required_pure_targets": ["FlayerDomainRules", "FlayerDomainRules"]},
                {"required_pure_targets": [123]},
            ]
            for bad in invalid_budgets:
                with self.subTest(budget=bad):
                    failures = MOD.check_budget(metrics, bad)
                    self.assertTrue(
                        any("required_pure_targets" in f for f in failures),
                        f"Expected required_pure_targets failure for {bad!r}, got {failures!r}",
                    )

    def test_manifest_bound_custom_path_exclude_sources_and_fail_closed_parse_errors(self) -> None:
        # 1. Custom path outside Sources/, honoring exclude and sources.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                'let p = Package(targets: [\n'
                '    .target(\n'
                '        name: "FlayerDomainRules",\n'
                '        path: "Modules/CustomRules",\n'
                '        exclude: ["Fixtures", "Excluded.swift"],\n'
                '        sources: ["Live"]\n'
                '    ),\n'
                '    .target(name: "ExtraPureRules", path: "Modules/ExtraPure"),\n'
                '])\n',
            )
            self._write(root, "Modules/CustomRules/Live/Good.swift", "import Foundation\npublic struct Good {}\n")
            self._write(root, "Modules/CustomRules/Fixtures/BadFixture.swift", "import AppKit\n")
            self._write(root, "Modules/CustomRules/Excluded.swift", "import AppKit\n")
            self._write(root, "Modules/CustomRules/Unlisted.swift", "import AppKit\n")
            self._write(root, "Modules/ExtraPure/Rule.swift", "import Foundation\npublic struct Extra {}\n")

            budget_path = root / "budget.json"
            budget_path.write_text(
                json.dumps({"required_pure_targets": ["FlayerDomainRules", "ExtraPureRules"]}),
                encoding="utf-8",
            )
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = MOD.main(["--root", str(root), "--enforce-budget", str(budget_path)])
            self.assertEqual(rc, 0, out.getvalue())

            # Inject a violation into a live file under custom path -> must fail.
            self._write(
                root,
                "Modules/CustomRules/Live/Bad.swift",
                "import Foundation\npublic func leak() -> Data? { try? Data(contentsOf: URL(fileURLWithPath: \"/tmp/x\")) }\n",
            )
            metrics = MOD.collect_metrics(root, pure_targets=["ExtraPureRules"])
            rules = {v["rule"] for v in metrics["pure_target_violations"]["FlayerDomainRules"]}
            self.assertIn("contentsOf:", rules)
            failures = MOD.check_budget(metrics, {"required_pure_targets": ["FlayerDomainRules", "ExtraPureRules"]})
            self.assertTrue(any("contentsOf:" in f for f in failures))

        # 2. Dynamic / non-literal path, exclude, or sources must fail closed via manifest_parse_error.
        for label, target_decl in (
            ("dynamic-path", '.target(name: "FlayerDomainRules", path: rulesDir)'),
            ("interpolated-path", '.target(name: "FlayerDomainRules", path: "Sources/\\(name)")'),
            ("dynamic-exclude", '.target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules", exclude: excluded)'),
            ("concat-exclude", '.target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules", exclude: ["A"] + extra)'),
            ("dynamic-sources", '.target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules", sources: sourceFiles)'),
        ):
            with self.subTest(label=label), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                self._write(root, "Package.swift", f"let p = Package(targets: [{target_decl}])\n")
                self._write(root, "Sources/FlayerDomainRules/Pure.swift", "import Foundation\npublic struct Pure {}\n")
                metrics = MOD.collect_metrics(root)
                failures = MOD.check_budget(metrics, {"required_pure_targets": ["FlayerDomainRules"]})
                self.assertTrue(
                    any("manifest parse error" in f for f in failures),
                    f"{label}: expected manifest parse error, got {failures!r}",
                )

        # 3. Escaping or missing manifest path must fail closed.
        for label, bad_path, expected_substr in (
            ("parent-escape", "../outside", "escapes repository"),
            ("absolute-escape", "/tmp/outside", "escapes repository"),
            ("missing-dir", "Modules/DoesNotExist", "missing or not a directory"),
        ):
            with self.subTest(label=label), tempfile.TemporaryDirectory() as td:
                root = Path(td)
                self._write(
                    root,
                    "Package.swift",
                    f'.target(name: "FlayerDomainRules", path: "{bad_path}")\n',
                )
                metrics = MOD.collect_metrics(root)
                failures = MOD.check_budget(metrics, {"required_pure_targets": ["FlayerDomainRules"]})
                self.assertTrue(
                    any(expected_substr in f for f in failures),
                    f"{label}: expected {expected_substr!r}, got {failures!r}",
                )

    def test_pure_target_scans_string_interpolations_and_expanded_side_effect_apis(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                '.target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules")\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/InterpolatedAndIO.swift",
                "import Foundation\n"
                'public func badStrings(url: URL, data: Data) throws -> [String] {\n'
                '    let a = "path=\\(FileManager.default.currentDirectoryPath)"\n'
                '    let b = #"env=\\#(ProcessInfo.processInfo.environment)"#\n'
                '    let c = "nested=\\("inner \\(Bundle.main.bundlePath)")"\n'
                '    let d = try Data(contentsOf: url)\n'
                '    try d.write(to: url)\n'
                '    _ = DispatchQueue.main\n'
                '    _ = OperationQueue()\n'
                '    _ = RunLoop.main\n'
                '    _ = Timer.self\n'
                '    _ = FileHandle.standardOutput\n'
                '    _ = URLRequest(url: url)\n'
                '    _ = URLCache.shared\n'
                '    _ = HTTPCookieStorage.shared\n'
                '    _ = URLProtocol.self\n'
                '    _ = DistributedNotificationCenter.default()\n'
                '    _ = InputStream.self\n'
                '    _ = OutputStream.self\n'
                '    _ = NSFileCoordinator.self\n'
                '    _ = NSFilePresenter.self\n'
                '    return [a, b, c]\n'
                '}\n',
            )
            metrics = MOD.collect_metrics(root)
            rules = {v["rule"] for v in metrics["pure_target_violations"]["FlayerDomainRules"]}
            for expected in (
                "FileManager",
                "ProcessInfo",
                "Bundle",
                "contentsOf:",
                ".write(to:",
                "DispatchQueue",
                "OperationQueue",
                "RunLoop",
                "Timer",
                "FileHandle",
                "URLRequest",
                "URLCache",
                "HTTPCookieStorage",
                "URLProtocol",
                "DistributedNotificationCenter",
                "InputStream",
                "OutputStream",
                "NSFileCoordinator",
                "NSFilePresenter",
            ):
                self.assertIn(expected, rules, f"Expected violation {expected!r} in {rules!r}")

        # Non-interpolated string text, raw literal \(...), and comments inside interpolations stay clean.
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            self._write(
                root,
                "Package.swift",
                '.target(name: "FlayerDomainRules", path: "Sources/FlayerDomainRules")\n',
            )
            self._write(
                root,
                "Sources/FlayerDomainRules/CleanStrings.swift",
                "import Foundation\n"
                'public let s1 = "FileManager.default Data(contentsOf: x) data.write(to: y)"\n'
                'public let s2 = #"literal \\(FileManager.default)"#\n'
                'public let s3 = "ok=\\(/* FileManager.default */ 42)"\n',
            )
            metrics = MOD.collect_metrics(root)
            self.assertEqual(metrics["pure_target_violations"]["FlayerDomainRules"], [])


if __name__ == "__main__":
    unittest.main()
