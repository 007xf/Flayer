#!/usr/bin/env bash
# Report independent failures, never run a command from a data file.
set -u -o pipefail
cd -P -- "$(dirname -- "$0")/.." || exit 2
usage() {
  cat <<'HELP'
Usage: scripts/run-arch-gates.sh [--fast] [--arch-check scripts/check-architecture-boundaries.py]
       [--enforce-budget --bench-report FILE]
Fast: enforce the same static architecture budget as full mode; skip heavy suites.
Full: requires architecture checker and a nonempty FlayerDomainRulesTests run;
runs Python discovery and focused Swift tests. Use the normal project build queue.
Runtime budget checking is opt-in: it consumes a pre-recorded bench-flayer.py
report, never launches an app, and fails without calibration/report.
HELP
}
readonly checker=scripts/check-architecture-boundaries.py
readonly budget=docs/architecture/phase1-budget.json
fast=0; enforce=0; report=''; failures=0
while (( $# )); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --fast) fast=1 ;;
    --enforce-budget) enforce=1 ;;
    --bench-report) [[ $# -ge 2 && -n "$2" ]] || { usage >&2; exit 2; }; report=$2; shift ;;
    --arch-check)
      [[ ${2:-} == "$checker" ]] || { echo "Invalid checker: only $checker is supported" >&2; exit 2; }
      shift ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
if [[ -n "$report" && $enforce = 0 ]]; then usage >&2; exit 2; fi
# Use only the canonical regular file, also tracked as a regular file at stage 0.
trusted_checker() {
  local entry
  [[ ! -L scripts && ! -L "$checker" && -f "$checker" ]] || return 1
  entry=$(git ls-files --stage --error-unmatch -- "$checker") || return 1
  case "$entry" in
    "100644 "*$' 0\t'"$checker"|"100755 "*$' 0\t'"$checker") return 0 ;;
    *) return 1 ;;
  esac
}

scratch=$(mktemp -d) || exit 2
trap 'rm -rf -- "$scratch"' EXIT
mkdir -m 700 "$scratch/home" "$scratch/tmp" || exit 2
export HOME="$scratch/home" CFFIXED_USER_HOME="$scratch/home" TMPDIR="$scratch/tmp"
export PYTHONDONTWRITEBYTECODE=1
py=(python3 -I -B)
gate() {
  local title=$1
  shift
  if "$@"; then printf 'PASS %s\n' "$title"
  else printf 'FAIL %s\n' "$title" >&2; failures=$((failures + 1)); fi
}
check_budget() {
  "${py[@]}" - "$1" "$budget" "$report" <<'PY'
import json
import math
import sys
from pathlib import Path

def read(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > 8 * 1024 * 1024:
        raise ValueError("expected a regular JSON file under 8 MiB")
    def unique(pairs):
        result = {}
        for k, v in pairs:
            if k in result:
                raise ValueError(f"duplicate budget/report field {k!r}")
            result[k] = v
        return result
    def invalid_constant(token):
        raise ValueError(f"invalid JSON number {token}")
    result = json.loads(path.read_bytes(), object_pairs_hook=unique, parse_constant=invalid_constant)
    if not isinstance(result, dict):
        raise ValueError("expected a JSON object")
    return result

def metric(n):
    return type(n) in (int, float) and math.isfinite(n) and n >= 0

try:
    mode, budget_path, report_path = sys.argv[1:]
    b = read(Path(budget_path))
    if b.get("schema") != "flayer-arch-budget/v1":
        raise ValueError("wrong architecture budget schema")
    if mode == "static":
        # The checker accepts partial budgets. The gate requires every approved
        # category so a missing/empty/invalid config cannot become a green run.
        counts = {"max_reverse_layer_edge_total", "max_non_ui_appkit_total",
                  "max_excluded_uiswiftui_files", "max_bidirectional_cycle_count"}
        if {k for k in b if k.startswith("max_")} != counts | {"max_reverse_edges"}:
            raise ValueError("missing or unknown static budget category")
        if any(type(b[k]) is not int or b[k] < 0 for k in counts):
            raise ValueError("expected nonnegative integer static maximum")
        edges = b["max_reverse_edges"]
        if not isinstance(edges, dict) or not edges:
            raise ValueError("missing static edge limits")
        for group, limits in edges.items():
            if not group or not isinstance(limits, dict) or not limits or any(
                    not name or type(limit) is not int or limit < 0 for name, limit in limits.items()):
                raise ValueError("invalid static edge limits")
        required = b.get("required_pure_targets")
        if (not isinstance(required, list) or not required
                or any(not isinstance(t, str) or not t.strip() or t != t.strip() for t in required)
                or len(set(required)) != len(required)):
            raise ValueError("required_pure_targets must be a non-empty list of unique non-empty strings")
        sys.exit(0)  # Runtime calibration is deliberately independent.
    if b.get("status") != "calibrated":
        raise ValueError("Phase 1 budget is uncalibrated; record and approve a baseline first")
    if not report_path:
        raise ValueError("a measured --bench-report FILE is required")
    r = read(Path(report_path))
    if (r.get("schema") != "flayer-bench/v1" or type(b.get("runs")) is not int
            or b["runs"] < 1 or type(r.get("runs")) is not int or r["runs"] != b["runs"]
            or not isinstance(b.get("host"), list) or len(b["host"]) != 3
            or not all(isinstance(v, str) and v for v in b["host"]) or r.get("host") != b["host"]):
        raise ValueError("wrong benchmark schema, host or run count")
    thresholds = 0
    for probe, spec in b["probes"].items():
        if probe not in ("backend_capabilities", "media_title_parser", "domain_rules"):
            raise ValueError(f"unknown probe {probe}")
        for name, limit in spec["maximum"].items():
            if name not in ("p50_ms", "p95_ms", "peak_rss_bytes"):
                raise ValueError(f"unknown metric {name}")
            if limit is None:
                continue  # optional adapters without approved limits are not required
            thresholds += 1
            sample = r["probes"].get(probe)
            if (not isinstance(spec.get("workload"), dict) or not spec["workload"]
                    or not isinstance(sample, dict) or sample.get("status") != "measured"
                    or sample.get("workload") != spec["workload"]):
                raise ValueError(f"{probe}: missing, unmeasured or different workload")
            actual = sample.get("summary", {}).get(name)
            if not metric(limit) or not metric(actual) or actual > limit:
                raise ValueError(f"{probe}.{name}: measured={actual!r} maximum={limit!r}")
    if not thresholds:
        raise ValueError("no numeric thresholds configured")
    print(f"checked {thresholds} calibrated limits")
except (ValueError, OSError, TypeError, KeyError, AttributeError, OverflowError) as exc:
    sys.exit(f"budget: {exc}")
PY
}
architecture() {
  printf 'Architecture: checker=%s static-budget=%s\n' "$checker" "$budget"
  trusted_checker || { echo 'Required tracked regular architecture checker unavailable; static budget not enforced.' >&2; return 1; }
  check_budget static || return 1
  "${py[@]}" "$checker" --enforce-budget "$budget"
}
gate 'architecture boundaries (static budget)' architecture
echo 'SKIPPED forbidden names (developer-only; run separately in the development checkout)'
gate 'localization tables' "${py[@]}" scripts/flayer_l10n_block.py check
gate 'localization fragments' "${py[@]}" scripts/flayer_l10n_fragment.py --check
gate 'sources' "${py[@]}" scripts/generate-sources-table.py --check
gate 'notices' "${py[@]}" scripts/generate-third-party-notices.py --check

if (( enforce )); then gate 'Phase 1 measured runtime budget' check_budget runtime
else echo 'SKIPPED measured runtime budget (not requested)'; fi

domain() {
  local developer target log
  local -a args=(swift test --build-system native --no-parallel --filter FlayerDomainRulesTests)
  developer=$(xcode-select -p 2>/dev/null) || developer=
  if [[ -n "$developer" ]]; then
    for target in "$developer/Library/Developer/Frameworks" "$developer/Library/Frameworks" "$developer/Platforms/MacOSX.platform/Developer/Library/Frameworks"; do
      if [[ -d "$target/Testing.framework" ]]; then
        args+=(-Xswiftc "-F$target" -Xlinker "-F$target" -Xlinker -rpath -Xlinker "$target")
        break
      fi
    done
  fi
  log="$scratch/domain.log"
  "${args[@]}" 2>&1 | tee "$log" || return 1
  # SwiftPM can exit successfully even if its filter selected zero tests.
  grep -Eq '(Test run with [1-9][0-9]* tests? .*passed|Executed [1-9][0-9]* tests?, with 0 failures)' "$log" ||
    { echo 'No passing non-empty focused suite was confirmed.' >&2; return 1; }
}
if (( fast )); then
  echo 'SKIP Python discovery and Swift FlayerDomainRulesTests (--fast)'
else
  gate 'Python suite' "${py[@]}" -m unittest discover -s scripts/tests
  gate 'Swift focused: FlayerDomainRulesTests' domain
fi
if (( failures )); then result=FAIL; else result=PASS; fi
printf 'Gates: result=%s failures=%s fast=%s\n' "$result" "$failures" "$fast"
(( failures == 0 ))
