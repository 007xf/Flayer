"""Synthetic benchmark-contract tests. No Swift build, app, network, or real media."""
import contextlib
import importlib.util
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "bench-flayer.py"
spec = importlib.util.spec_from_file_location("flayer_bench", SCRIPT)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)

CAPS = '{"schemaVersion":1,"nativeBackend":{"available":false},"tools":{}}'
PARSER = '{"suite":"MediaTitleParser","fixture":"invented-v1","cases":3}'


class BenchTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)

    def fake(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/sh\nset -eu\n" + body + "\n", encoding="utf-8")
        path.chmod(0o700)
        return str(path)

    def caps(self):
        return self.fake("Flayer fixture", f"""
test "$#" -eq 2 && test "$1" = backend && test "$2" = capabilities || exit 2
test "$HOME" = "$CFFIXED_USER_HOME" && test -d "$HOME" && test -d "$TMPDIR"
test "$FLAYER_BUNDLED_DEPENDENCIES_ONLY" = 1
test -z "${{FLAYER_BENCH_SENTINEL:-}}" && test "$PATH" = /usr/bin:/bin || exit 3
test "$(pwd -P)/home" = "$HOME" && test ! -e "$HOME/first" || exit 4
touch "$HOME/first"
printf '%s\\n' '{CAPS}'
""")

    def run_cli(self, *args):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            bench.main([str(arg) for arg in args])
        return json.loads(output.getvalue()) if output.getvalue() else None

    def test_three_prebuilt_workloads_and_isolation(self):
        caps = self.caps()
        parser = self.fake("parser fixture", f"test \"$#\" -eq 0; printf '%s\\n' '{PARSER}'")
        domain = self.fake("domain fixture", "echo '{\"suite\":\"FlayerDomainRulesTests\",\"fixture\":\"rules-v1\",\"cases\":2}'")
        with mock.patch.dict(os.environ, {"FLAYER_BENCH_SENTINEL": "do-not-inherit"}):
            report = self.run_cli("--binary", caps, "--runs", "2", "--parser-adapter", parser, "--domain-adapter", domain)
        self.assertEqual(set(report["probes"]), {bench.CAPS, bench.PARSER, bench.DOMAIN})
        self.assertEqual(report["probes"][bench.DOMAIN]["workload"], {"fixture": "rules-v1", "cases": 2})
        self.assertEqual(report["probes"][bench.PARSER]["workload"], {"fixture": "invented-v1", "cases": 3})
        for probe in report["probes"].values():
            self.assertEqual(len(probe["samples"]), 2)
            self.assertGreater(probe["summary"]["p50_ms"], 0)
            self.assertGreaterEqual(probe["summary"]["p95_ms"], probe["summary"]["p50_ms"])
        self.assertNotIn(str(self.root), json.dumps(report))

    def test_missing_and_mismatched_domain_and_parser(self):
        report = self.run_cli("--binary", self.caps(), "--runs", "1")
        for name in (bench.DOMAIN, bench.PARSER):
            self.assertEqual(report["probes"][name]["status"], "not_measured")
            self.assertNotIn("summary", report["probes"][name])
        with self.assertRaisesRegex(ValueError, "workload"):
            bench.workload(bench.DOMAIN, json.loads(PARSER))
        old = json.loads(json.dumps(report))
        old["probes"][bench.DOMAIN]["status"] = "measured"
        with self.assertRaisesRegex(ValueError, "status"):
            bench.comparison(old, report)

    def test_compare_new_reports(self):
        before = self.root / "before.json"
        args = ("--flayer", self.caps(), "--runs", "1")
        self.run_cli(*args, "--output", before)
        original = before.read_bytes()
        after = self.run_cli(*args, "--compare", before)
        metric = after["delta_vs_baseline"][bench.CAPS]["p50_ms"]
        old = json.loads(original)["probes"][bench.CAPS]["summary"]["p50_ms"]
        new = after["probes"][bench.CAPS]["summary"]["p50_ms"]
        self.assertAlmostEqual(metric["absolute"], new - old)
        self.assertAlmostEqual(metric["percent"], (new - old) * 100 / old)
        self.assertEqual(before.read_bytes(), original)

    def test_peak_rss_units_and_percentiles(self):
        self.assertEqual(bench.peak_bytes(7, "darwin"), 7)
        self.assertEqual(bench.peak_bytes(7, "linux"), 7168)
        self.assertIsNone(bench.peak_bytes(7, "other"))
        self.assertIsNone(bench.peak_bytes(0, "darwin"))
        rows = [{"latency_ms": v, "peak_rss_bytes": v * 4} for v in range(20, 0, -1)]
        self.assertEqual(bench.summarize(rows), {"p50_ms": 10.5, "p95_ms": 19, "peak_rss_bytes": 80})
        rows[0]["peak_rss_bytes"] = None
        self.assertIsNone(bench.summarize(rows)["peak_rss_bytes"])

    def test_failures_and_unrelated_json_are_not_samples(self):
        for script, error in [("exit 3", "status 3"), ("echo done", "JSON report"), ("echo '{}'", "workload")]:
            with self.subTest(script=script), self.assertRaisesRegex(ValueError, error):
                bench.measure(bench.CAPS, [self.fake("fake", script)], 1, 5)
        with self.assertRaisesRegex(ValueError, "timeout"):
            bench.measure(bench.CAPS, [self.fake("sleep", "exec /bin/sleep 10")], 1, 0.1)

    def test_changed_environment_or_corpus_not_comparable(self):
        args = ("--flayer", self.caps(), "--runs", "1")
        a = self.run_cli(*args)
        for path, value in [(("host",), ["other"]), (("runs",), 2), (("probes",), {}),
                            (("probes", bench.CAPS, "workload"), {"native_available": True}),
                            (("probes", bench.CAPS, "summary", "p95_ms"), "oops")]:
            old = json.loads(json.dumps(a))
            node = old
            for key in path[:-1]:
                node = node[key]
            node[path[-1]] = value
            with self.subTest(path=path), self.assertRaises(ValueError):
                bench.comparison(old, a)

    def test_empty_or_changed_fixture_not_counted(self):
        with self.assertRaisesRegex(ValueError, "workload"):
            bench.workload(bench.PARSER, {"suite": "MediaTitleParser", "fixture": "a", "cases": 0})
        changed = [({}, json.loads(PARSER)), ({}, {**json.loads(PARSER), "fixture": "b"})]
        with mock.patch.object(bench, "run_sample", side_effect=changed), self.assertRaisesRegex(ValueError, "changed"):
            bench.measure(bench.PARSER, ["unused"], 2, 1)


if __name__ == "__main__":
    unittest.main()
