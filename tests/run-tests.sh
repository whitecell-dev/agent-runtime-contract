#!/usr/bin/env bash
# ======================================================================
# Contract tests -- no docker required.
#
# These are the tests that matter for the failure this contract exists
# to prevent: a run that produces PASS without having checked anything.
# Each case below is a path through which the previous verifier
# reported PASS with zero real checks.
#
#   ./tests/run-tests.sh
# ======================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROBE_RUNNER="$ROOT/bin/probe-runner"
VERDICT_WRITER="$ROOT/bin/verdict-writer"
SELFCHECK="$ROOT/bin/contract-selfcheck"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASSED=0
FAILED=0
CASE=""

pass() { PASSED=$((PASSED + 1)); printf '  ok    %s\n' "$1"; }
fail() {
  FAILED=$((FAILED + 1))
  printf '  FAIL  %s\n' "$1"
  [ -n "${2:-}" ] && printf '        %s\n' "$2"
}

section() { printf '\n%s\n' "$1"; }

# ----------------------------------------------------------------------
# harness
# ----------------------------------------------------------------------
new_case() {
  CASE="$WORK/$1"
  rm -rf "$CASE"
  mkdir -p "$CASE"/{workspace,baseline,out,scratch,probes}
  cp -a "$ROOT/workspace/." "$CASE/workspace/"
  cp -a "$ROOT/workspace/." "$CASE/baseline/"
  cp -a "$ROOT/probes/." "$CASE/probes/"
  cp -a "$ROOT/contracts" "$CASE/contracts"
  cat >"$CASE/scope.json" <<EOF
{
  "version": 2,
  "workspace_root": "$CASE/workspace",
  "allowed_write_paths": ["$CASE/workspace"],
  "forbidden_paths": ["$CASE/workspace/.git", "/contract", "/out"],
  "symlink_policy": "no-escape"
}
EOF
}

# run_runner <expected-exit> <label>
# RUNNER_BASELINE overrides the baseline path, for the case that has to
# prove a self-comparison is refused.
run_runner() {
  local want="$1" label="$2"
  SECRET="must-not-leak" "$PROBE_RUNNER" \
    --scope "$CASE/scope.json" \
    --manifest "$CASE/contracts/probe-manifest.json" \
    --probes "$CASE/probes" \
    --workspace "$CASE/workspace" \
    --baseline "${RUNNER_BASELINE:-$CASE/baseline}" \
    --scratch-dir "$CASE/scratch" \
    --run-id test-run \
    --out "$CASE/out/probe-verdict.json" \
    >"$CASE/stdout.txt" 2>"$CASE/stderr.txt"
  local got=$?
  if [ "$got" = "$want" ]; then
    pass "$label (exit $got)"
  else
    fail "$label" "wanted exit $want, got $got: $(head -3 "$CASE/stderr.txt" | tr '\n' ' ')"
  fi
}

# assert_verdict <python-expression over `v`> <label>
assert_verdict() {
  local expr="$1" label="$2"
  if python3 - "$CASE/out/probe-verdict.json" "$expr" <<'PY' 2>"$CASE/assert.txt"
import json, sys
v = json.load(open(sys.argv[1]))
if not eval(sys.argv[2]):
    raise SystemExit("assertion failed")
PY
  then
    pass "$label"
  else
    fail "$label" "$(head -2 "$CASE/assert.txt" | tr '\n' ' ')"
  fi
}

# ----------------------------------------------------------------------
# pin_probe <case-dir> <filename> <id>
# Add a probe to a case's manifest with the hash it actually has, the
# way bin/make-manifest would.
pin_probe() {
  python3 - "$1" "$2" "$3" <<'PY'
import hashlib, json, os, sys
case, name, probe_id = sys.argv[1], sys.argv[2], sys.argv[3]
manifest_path = os.path.join(case, "contracts", "probe-manifest.json")
digest = hashlib.sha256(open(os.path.join(case, "probes", name), "rb").read()).hexdigest()
m = json.load(open(manifest_path))
m["entries"].append({"id": probe_id, "path": name, "kind": "probe",
                     "sha256": digest, "expect_exit": 0})
json.dump(m, open(manifest_path, "w"), indent=2)
PY
}

section "the happy path still works"
# ----------------------------------------------------------------------
new_case happy
run_runner 0 "suite runs and passes against an unchanged workspace"
assert_verdict "v['probe_count']==len([e for e in json.load(open('$ROOT/contracts/probe-manifest.json'))['entries'] if e['kind']=='probe'])" \
  "every probe in the manifest ran (nested dirs included)"
assert_verdict "all(p['passed'] for p in v['probes'])" "every probe passed"
assert_verdict "v['scope']['changed_files']==[]" "no changes against the baseline"
assert_verdict "len(v['suite_hash'])==64" "suite hash recorded"

section "probes are found in nested directories, not just top level"
assert_verdict "any(p['path'].startswith('compositions/') for p in v['probes'])" "compositions/ probe ran"
assert_verdict "any(p['path'].startswith('workflows/') for p in v['probes'])" "workflows/ probe ran"
assert_verdict "any(p['path'].startswith('primitives/') for p in v['probes'])" "primitives/ probe ran"

section "VACUOUS PASS: an empty or unusable suite must not report PASS"
new_case empty-probes
rm -rf "$CASE/probes"; mkdir -p "$CASE/probes"
run_runner 2 "empty probes directory is ERROR, not PASS"
assert_verdict "v['verdict']=='ERROR' and v['probe_count']==0" "ERROR recorded with zero probes"

new_case no-exec-bit
chmod -x "$CASE/probes/primitives/10-selftest-passes" "$CASE/probes/primitives/05-env-clean"
run_runner 2 "probes that lost their exec bit is ERROR, not a silent skip"

new_case no-manifest
rm -f "$CASE/contracts/probe-manifest.json"
run_runner 2 "missing manifest is ERROR"

new_case tampered-probe
printf '\n# an edit the manifest does not know about\n' >>"$CASE/probes/primitives/20-workspace-intact"
run_runner 2 "edited probe fails its hash check"

new_case planted-probe
printf '#!/bin/sh\nexit 0\n' >"$CASE/probes/99-planted"
chmod +x "$CASE/probes/99-planted"
run_runner 2 "unlisted executable in the suite is ERROR"

new_case zero-probes
python3 - "$CASE/contracts/probe-manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
m = json.load(open(p))
for e in m["entries"]:
    e["kind"] = "fixture"
json.dump(m, open(p, "w"), indent=2)
PY
run_runner 2 "a manifest with no runnable probes is ERROR"

section "the scope check is not a no-op"
new_case forbidden-write
mkdir -p "$CASE/workspace/.git"
printf '[core]\n\tfsmonitor = /bin/sh\n' >"$CASE/workspace/.git/config"
run_runner 1 "forbidden in-scope path fails the run even when probes pass"
assert_verdict "not v['scope']['scope_ok'] and '.git/config' in v['scope']['forbidden_hits']" "forbidden hit reported"

new_case deletion
rm -f "$CASE/workspace/src/greet.py"
run_runner 1 "deleted file is seen by the diff"
assert_verdict "'src/greet.py' in v['scope']['deleted']" "deletion recorded"

new_case escaping-symlink
ln -s /etc/passwd "$CASE/workspace/escape"
run_runner 1 "symlink out of the workspace fails the run"
assert_verdict "'escape' in v['scope']['escaping_symlinks']" "escaping symlink reported"

new_case same-dir
RUNNER_BASELINE="$CASE/workspace" run_runner 2 "workspace compared against itself is refused"
new_case no-baseline
rm -rf "$CASE/baseline"
run_runner 2 "missing baseline is ERROR, not an empty diff"

section "probe failures are failures, and timeouts are not crashes"
new_case failing-probe
cat >"$CASE/probes/99-broken" <<'EOF'
#!/usr/bin/env python3
import sys
sys.exit(3)
EOF
chmod +x "$CASE/probes/99-broken"
pin_probe "$CASE" 99-broken broken
run_runner 1 "a failing probe is FAIL (exit 1), not ERROR"

new_case slow-probe
cat >"$CASE/probes/98-slow" <<'EOF'
#!/usr/bin/env python3
import time
time.sleep(30)
EOF
chmod +x "$CASE/probes/98-slow"
pin_probe "$CASE" 98-slow slow
"$PROBE_RUNNER" --scope "$CASE/scope.json" \
  --manifest "$CASE/contracts/probe-manifest.json" \
  --probes "$CASE/probes" --workspace "$CASE/workspace" \
  --baseline "$CASE/baseline" --scratch-dir "$CASE/scratch" \
  --run-id test-run --probe-timeout 2 \
  --out "$CASE/out/probe-verdict.json" >/dev/null 2>&1
if [ $? -eq 1 ]; then
  pass "a probe that times out is recorded as a failure (exit 1)"
else
  fail "a probe that times out is recorded as a failure"
fi
assert_verdict "any('timed out' in (p['reason'] or '') for p in v['probes'])" "timeout reason recorded"

section "verdict-writer does not take 'passed' on trust"
new_case writer
run_runner 0 "baseline evidence for the writer cases"

write_verdict() { # write_verdict <label> <expected-exit> <python-mutation>
  local label="$1" want="$2" mutation="$3"
  python3 - "$CASE/out/probe-verdict.json" "$CASE/out/case.json" "$mutation" <<'PY'
import json, sys
v = json.load(open(sys.argv[1]))
exec(sys.argv[3])
json.dump(v, open(sys.argv[2], "w"), indent=2)
PY
  "$VERDICT_WRITER" --run-id test-run --task-exit 0 --probe-exit "$4" \
    --probe-verdict "$CASE/out/case.json" \
    --schema "$ROOT/contracts/verdict-schema.json" \
    --out "$CASE/out/verdict.json" >"$CASE/writer.txt" 2>&1
  local got=$?
  if [ "$got" = "$want" ]; then
    pass "$label (exit $got)"
  else
    fail "$label" "wanted exit $want, got $got: $(head -2 "$CASE/writer.txt" | tr '\n' ' ')"
  fi
}

write_verdict "an empty probe list cannot become PASS" 2 "v['probes'] = []" 0
write_verdict "a stale run id is ERROR" 2 "v['run_id'] = 'some-older-run'" 0
write_verdict "an unsupported verifier version is ERROR" 2 "v['schema_version'] = 99" 0
write_verdict "an empty suite hash is ERROR" 2 "v['suite_hash'] = ''" 0
write_verdict "results that disagree with the exit code are ERROR" 2 "pass" 1
write_verdict "a genuine probe failure is FAIL" 1 "v['probes'][0]['passed'] = False" 1
write_verdict "a scope violation is FAIL" 1 "v['scope'] = {'scope_ok': False, 'changed_files': [], 'out_of_scope': ['x']}" 1
write_verdict "an error from the runner stays an error" 2 "v['error'] = 'suite mismatch'" 2
write_verdict "a passing probe verdict becomes PASS" 0 "pass" 0

new_case writer-schema
cp "$CASE/contracts/probe-manifest.json" /dev/null 2>/dev/null
cat >"$CASE/bad-schema.json" <<'EOF'
{"type": "object", "required": ["verdict", "a_key_the_writer_never_emits"]}
EOF
cp "$ROOT/contracts/verdict-schema.json" "$CASE/contracts/"
"$VERDICT_WRITER" --run-id test-run --task-exit 0 --probe-exit 0 \
  --probe-verdict "$CASE/out/probe-verdict.json" \
  --schema "$CASE/bad-schema.json" \
  --out "$CASE/out/verdict.json" >"$CASE/writer.txt" 2>&1
if [ $? -eq 2 ]; then
  pass "--schema is enforced: a verdict that does not satisfy it is ERROR"
else
  fail "--schema is enforced" "$(head -2 "$CASE/writer.txt" | tr '\n' ' ')"
fi

new_case writer-missing
"$VERDICT_WRITER" --run-id test-run --task-exit 0 --probe-exit 0 \
  --probe-verdict "$CASE/out/nonexistent.json" \
  --schema "$ROOT/contracts/verdict-schema.json" \
  --out "$CASE/out/verdict.json" >"$CASE/writer.txt" 2>&1
if [ $? -eq 2 ]; then
  pass "a missing probe verdict is ERROR, not PASS"
else
  fail "a missing probe verdict is ERROR"
fi

section "the self-check fails closed outside a contract container"
new_case selfcheck
"$SELFCHECK" --phase probe --probes "$CASE/probes" \
  --workspace "$CASE/workspace" --baseline "$CASE/baseline" \
  --out "$CASE/out" >"$CASE/selfcheck.txt" 2>&1
if [ $? -eq 2 ]; then
  pass "self-check exits 2 when the contract is not in force (running on the host)"
else
  fail "self-check exits 2 outside a contract container"
fi
grep -q "capabilities dropped" "$CASE/selfcheck.txt" \
  && pass "self-check actually inspects capabilities" \
  || fail "self-check inspects capabilities"

section "the manifest cannot drift from the suite unnoticed"
if "$ROOT/bin/make-manifest" --check >/dev/null 2>&1; then
  pass "committed manifest matches the suite on disk"
else
  fail "committed manifest matches the suite on disk (run bin/make-manifest)"
fi

# ----------------------------------------------------------------------
printf '\n%s\n' "----------------------------------------"
printf 'passed: %d   failed: %d\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ] || exit 1
exit 0