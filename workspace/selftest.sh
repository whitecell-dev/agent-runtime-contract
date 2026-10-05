#!/usr/bin/env bash
# The workspace's own acceptance check. The probe suite runs this, plus
# assertions of its own: a suite that only re-runs the task's tests is
# not independent evidence.
set -euo pipefail

cd "$(dirname "$0")"

python3 - <<'PY'
import sys
sys.path.insert(0, "src")
from greet import greet

assert greet("world") == "Hello, world!", greet("world")
print("selftest: greet('world') ok")
PY

echo "selftest: ok"