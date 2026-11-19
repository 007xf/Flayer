#!/bin/bash
# CLT-only build, dependency closure, signing and optional notarization.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
if [ "$#" -gt 0 ]; then shift; fi
exec python3 scripts/package-flayer.py --configuration "$CONFIG" "$@"
