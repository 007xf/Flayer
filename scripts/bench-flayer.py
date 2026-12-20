#!/usr/bin/env python3
"""Offline benchmark for prebuilt artifacts; never builds, plays media, or opens the GUI.

Example: python3 scripts/bench-flayer.py --binary /path/to/Flayer --runs 20 --output before.json
Repeat on the same machine/configuration with --compare before.json. Supply an executable,
not an .app directory. Each sample starts with a fresh temporary HOME and working directory;
OS file caches are not flushed. Capabilities includes bundled-tool probes and renderer init.

Optional --parser-adapter and --domain-adapter are trusted prebuilt, offline, no-argument
executables, not the Swift build/test CLI. Each must run a fixed corpus, check its results,
exit nonzero on failure, and on success emit exactly one JSON object on stdout, e.g.:
{"suite":"MediaTitleParser","fixture":"titles-v1","cases":95}
{"suite":"FlayerDomainRulesTests","fixture":"rules-v1","cases":12}
Adapter latency includes process startup, test runner and fixture checks; it is not isolated
parser CPU time. Omitted adapters are explicitly not measured. No source builds, URLs, or
media inputs are accepted. Use trusted offline artifacts; this is not an OS network sandbox.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import math
import os
import platform
import signal
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path


SCHEMA = "flayer-bench/v1"
CAPS = "backend_capabilities"
PARSER = "media_title_parser"
DOMAIN = "domain_rules"
SUITES = {PARSER: "MediaTitleParser", DOMAIN: "FlayerDomainRulesTests"}


def peak_bytes(value, system):
    if value <= 0:
        return None
    if system == "darwin":
        return value
    if system.startswith("linux"):
        return value * 1024
    return None  # ru_maxrss has no portable unit


def child_env(scratch):
    home, tmp = scratch / "home", scratch / "tmp"
    home.mkdir(mode=0o700)
    tmp.mkdir(mode=0o700)
    # Allowlist also isolates Foundation preferences, native helper discovery and XDG clients.
    return {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "TMPDIR": str(tmp) + os.sep,
            "XDG_CONFIG_HOME": str(home / ".config"), "XDG_CACHE_HOME": str(home / ".cache"),
            "XDG_DATA_HOME": str(home / ".local/share"), "LC_ALL": "C", "PATH": "/usr/bin:/bin",
            "FLAYER_BUNDLED_DEPENDENCIES_ONLY": "1"}


def wait_sample(pid):
    _, status, usage = os.wait4(pid, 0)
    return time.perf_counter_ns(), os.waitstatus_to_exitcode(status), peak_bytes(usage.ru_maxrss, sys.platform)


def run_sample(argv, timeout):
    # wait4 is per invocation; RUSAGE_CHILDREN in this long-lived Python parent would be a
    # high-water mark across *all* invocations. No periodic RSS or runtime polling.
    with tempfile.TemporaryDirectory(prefix="flayer-bench-") as raw:
        scratch = Path(raw).resolve()
        env = child_env(scratch)
        with tempfile.TemporaryFile(dir=scratch) as out, concurrent.futures.ThreadPoolExecutor(1) as waiter:
            # Thread creation is harness setup, not part of the timed launch.
            waiter.submit(lambda: None).result()
            start = time.perf_counter_ns()
            with subprocess.Popen(argv, cwd=scratch, env=env, stdin=subprocess.DEVNULL, stdout=out,
                                  stderr=subprocess.DEVNULL, start_new_session=True) as proc:
                done = waiter.submit(wait_sample, proc.pid)
                try:
                    end, proc.returncode, rss = done.result(timeout=timeout)
                except (concurrent.futures.TimeoutError, KeyboardInterrupt) as exc:
                    if not done.done():
                        try:
                            os.killpg(proc.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                    _, proc.returncode, _ = done.result()
                    if isinstance(exc, KeyboardInterrupt):
                        raise
                    raise ValueError(f"sample exceeded timeout of {timeout:g}s") from exc
                if proc.returncode != 0:
                    raise ValueError(f"sample exited with status {proc.returncode}")
            out.seek(0)
            data = out.read(1024 * 1024 + 1)
            if len(data) > 1024 * 1024:
                raise ValueError("sample report exceeds 1 MiB")
            try:
                payload = json.loads(data)
            except (ValueError, UnicodeError) as exc:
                raise ValueError("sample did not emit a JSON report") from exc
    return {"latency_ms": (end - start) / 1e6, "peak_rss_bytes": rss}, payload


def workload(name, payload):
    if isinstance(payload, dict):
        if name == CAPS:
            tools = payload.get("tools")
            backend = payload.get("nativeBackend")
            if (type(payload.get("schemaVersion")) is int and payload["schemaVersion"] == 1
                    and isinstance(backend, dict) and type(backend.get("available")) is bool
                    and isinstance(tools, dict) and all(isinstance(v, str) for v in tools.values())):
                # Tool versions and native backend availability affect the work performed.
                return {"native_available": backend["available"], "tools": tools}
        elif name in SUITES:
            if (payload.get("suite") == SUITES[name] and isinstance(payload.get("fixture"), str)
                    and payload["fixture"].strip() and type(payload.get("cases")) is int and payload["cases"] > 0):
                return {"fixture": payload["fixture"], "cases": payload["cases"]}
    raise ValueError(f"invalid {name} workload report")


def summarize(samples):
    times = sorted(s["latency_ms"] for s in samples)
    rss = [s["peak_rss_bytes"] for s in samples]
    return {"p50_ms": statistics.median(times), "p95_ms": times[math.ceil(0.95 * len(times)) - 1],
            "peak_rss_bytes": max(rss) if all(v is not None for v in rss) else None}


def measure(name, argv, runs, timeout):
    samples = []
    signature = None
    for i in range(runs):
        try:
            sample, payload = run_sample(argv, timeout)
            actual = workload(name, payload)
            if i and signature != actual:
                raise ValueError("workload changed between samples")
        except (OSError, ValueError) as exc:
            raise ValueError(f"{name} sample {i + 1}/{runs}: {exc}") from exc
        signature = actual
        samples.append(sample)
    return {"status": "measured", "workload": signature, "samples": samples, "summary": summarize(samples)}


def comparison(before, after):
    if not isinstance(before, dict) or any(before.get(k) != after[k] for k in ("schema", "host", "runs")):
        raise ValueError("baseline schema, OS/architecture, or run count differs")
    old_probes = before.get("probes")
    if not isinstance(old_probes, dict) or set(old_probes) != set(after["probes"]):
        raise ValueError("baseline probe set differs")
    deltas = {}
    for name, current in after["probes"].items():
        previous = old_probes[name]
        if not isinstance(previous, dict) or previous.get("status") != current["status"]:
            raise ValueError(f"baseline {name} measurement status differs")
        if current["status"] == "not_measured":
            continue
        if previous.get("workload") != current["workload"]:
            raise ValueError(f"baseline {name} workload differs")
        metrics = previous.get("summary")
        delta = {}
        for key, new in current["summary"].items():
            if not isinstance(metrics, dict) or key not in metrics:
                raise ValueError(f"baseline missing {name}.{key}")
            old = metrics[key]
            if not (key == "peak_rss_bytes" and old is None) and (
                    type(old) not in (int, float) or not math.isfinite(old) or old < 0):
                raise ValueError(f"baseline has invalid {name}.{key}")
            delta[key] = {"absolute": None if old is None or new is None else new - old,
                          "percent": None if not old or new is None else 100 * (new - old) / old}
        deltas[name] = delta
    return deltas


def executable(path):
    resolved = Path(path).resolve(strict=True)
    if not resolved.is_file() or not os.access(resolved, os.X_OK):
        raise ValueError("expected a prebuilt executable file")
    return str(resolved)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--binary", "--flayer", required=True)
    parser.add_argument("--runs", type=int, default=20)
    parser.add_argument("--timeout", type=float, default=180, help="seconds per sample")
    parser.add_argument("--parser-adapter", help="prebuilt offline MediaTitleParser corpus runner")
    parser.add_argument("--domain-adapter", help="prebuilt offline FlayerDomainRulesTests runner")
    parser.add_argument("--compare", type=Path, help="baseline JSON, same workload/host and run count")
    parser.add_argument("--output", type=Path, help="write to a NEW JSON file (default: stdout)")
    args = parser.parse_args(argv)
    if args.runs < 1 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("runs and timeout must be positive and finite")
    if not hasattr(os, "wait4"):
        parser.error("requires a POSIX host with wait4")
    try:
        baseline = json.loads(args.compare.read_bytes()) if args.compare else None
        commands = {CAPS: [executable(args.binary), "backend", "capabilities"]}
        if args.parser_adapter:
            commands[PARSER] = [executable(args.parser_adapter)]
        if args.domain_adapter:
            commands[DOMAIN] = [executable(args.domain_adapter)]
        report = {"schema": SCHEMA, "host": [sys.platform, platform.release(), platform.machine()],
                  "runs": args.runs, "rss_method": "per-invocation wait4 ru_maxrss; null if unsupported; not tree sum",
                  "latency_method": "new process to exit; p50 median; p95 nearest rank; OS caches unmanaged",
                  "probes": {name: measure(name, cmd, args.runs, args.timeout) for name, cmd in commands.items()}}
        for name in SUITES:
            if name not in report["probes"]:
                report["probes"][name] = {"status": "not_measured", "reason": "no prebuilt adapter supplied"}
        if args.compare:
            report["delta_vs_baseline"] = comparison(baseline, report)
        result = json.dumps(report, indent=2, sort_keys=True, allow_nan=False) + "\n"
        if args.output:
            with args.output.open("x", encoding="utf-8") as target:
                target.write(result)
        else:
            sys.stdout.write(result)
    except (ValueError, OSError) as exc:
        parser.exit(1, f"bench-flayer: {exc}\n")


if __name__ == "__main__":
    main()
