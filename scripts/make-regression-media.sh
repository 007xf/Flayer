#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
exec python3 scripts/make-regression-media.py "$@"
