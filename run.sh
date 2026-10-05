#!/usr/bin/env bash
# ======================================================================
# Agent Runtime Contract — run orchestrator
#
# This file is the single source of truth for the runtime flags. There
# is no compose file: two definitions of one contract is how a contract
# stops being one.
#
# A run is two containers:
#
#   phase 1 (agent)   runs the task. It can see exactly one file of
#                     the contract -- scope.json, so the agent knows
#                     what it may write. It cannot see the probe
#                     suite, the manifest, the baseline, or any path
#                     to write a verdict into. Its workspace is a
#                     per-run copy; the source tree is never mounted.
#
#   phase 2 (probe)   runs the suite against a read-only snapshot of
#                     that copy, compares it against a pristine
#                     baseline the agent never saw, and writes the
#                     verdict to a host directory the agent phase
#                     never had mounted.
#
# The agent's exit code is recorded and is not the verdict. The run's
# outcome is the exit code of the probe phase.
#
# Usage:
#   ./run.sh                        # interactive shell, no task
#   ./run.sh -- python3 src/main.py # task is everything after --
#   ./run.sh --no-agent             # re-verify an existing snapshot
#   ./run.sh --print                # show the two commands, run nothing
#
# Requires bash >= 4.0 and docker. Exit codes:
#   0 PASS   1 FAIL   2 ERROR or contract fault   64 usage
# ======================================================================

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Two images, two trust domains. See the Dockerfile for why the agent
# image contains no probe suite and no manifest.
AGENT_IMAGE="${AGENT_IMAGE:-agent-runtime-contract:agent}"
VERIFIER_IMAGE="${VERIFIER_IMAGE:-agent-runtime-contract:verifier}"
SRC_WORKSPACE="${SRC_WORKSPACE:-$ROOT/workspace}"
PROBES_SRC="${PROBES_SRC:-$ROOT/probes}"
CONTRACTS_SRC="${CONTRACTS_SRC:-$ROOT/contracts}"
RUNS_DIR="${RUNS_DIR:-$ROOT/runs}"
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"
AGENT_TASK_EXIT=-1
RUN_AGENT=1
PRINT_ONLY=0

# Where the verifier expects things inside its own container. contracts/
# scope.json names the same paths; if they ever disagree, the scope check
# reports every file as out of scope rather than passing quietly.
AGENT_MOUNT=/workspace
BASELINE_MOUNT=/run/baseline
SNAPSHOT_MOUNT=/run/workspace
PROBES_MOUNT=/probes

AGENT_CMD=()
PROBE_CMD=()

log() { printf '[run] %s\n' "$*" >&2; }
fail() {
  printf '[run] FATAL: %s\n' "$*" >&2
  exit 2
}

usage() {
  sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
  exit 64
}

# ----------------------------------------------------------------------
# Arguments
# ----------------------------------------------------------------------
TASK=()
while [ $# -gt 0 ]; do
  case "$1" in
  --run-id)
    RUN_ID="${2:?--run-id needs a value}"
    shift 2
    ;;
  --no-agent)
    RUN_AGENT=0
    shift
    ;;
  --print)
    PRINT_ONLY=1
    shift
    ;;
  -h | --help) usage ;;
  --)
    shift
    TASK=("$@")
    break
    ;;
  *) fail "unknown option '$1' (task arguments go after --)" ;;
  esac
done

RUN_ID="${RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
[ "$HOST_UID" -ne 0 ] || fail "refusing to run as root: the contract requires a non-root
       uid in the container, and running it as root would make that check
       meaningless. Use a normal user."

RUN_DIR="$RUNS_DIR/$RUN_ID"
BASELINE_DIR="$RUN_DIR/baseline"
SNAPSHOT_DIR="$RUN_DIR/workspace"
OUT_DIR="$RUN_DIR/out"
LOG_DIR="$RUN_DIR/logs"

# ----------------------------------------------------------------------
# Lock: one run at a time against the same suite and source tree.
# ----------------------------------------------------------------------
acquire_lock() {
  mkdir -p "$RUNS_DIR"
  if command -v flock >/dev/null 2>&1; then
    exec 9>"$RUNS_DIR/.lock"
    flock -n 9 || fail "another run holds $RUNS_DIR/.lock; wait or set RUNS_DIR"
  else
    if ! mkdir "$RUNS_DIR/.lock.d" 2>/dev/null; then
      fail "another run holds $RUNS_DIR/.lock.d; wait or set RUNS_DIR"
    fi
    trap 'rmdir "$RUNS_DIR/.lock.d" 2>/dev/null || true' EXIT
  fi
}

# ----------------------------------------------------------------------
# Image and provenance
# ----------------------------------------------------------------------
ensure_image() {
  if [ "${CONTRACT_REBUILD:-0}" = 1 ]; then
    log "CONTRACT_REBUILD=1: rebuilding both images"
    docker build --target agent -t "$AGENT_IMAGE" "$ROOT" >&2
    docker build --target verifier -t "$VERIFIER_IMAGE" "$ROOT" >&2
    return 0
  fi
  local target image
  for target in agent verifier; do
    if [ "$target" = agent ]; then
      image="$AGENT_IMAGE"
    else
      image="$VERIFIER_IMAGE"
    fi
    if docker image inspect "$image" >/dev/null 2>&1; then
      continue
    fi
    log "building $image (target $target)"
    docker build --target "$target" -t "$image" "$ROOT" >&2
  done
}

warn_if_contract_drifted() {
  # The probe phase refuses to run when the contract it is handed does not
  # hash to what the image was built with. That is the right behaviour, but
  # it presents as a bare exit 2, so say it here first.
  command -v python3 >/dev/null 2>&1 || return 0

  local record="$RUNS_DIR/.build-record.json"
  mkdir -p "$RUNS_DIR"
  if ! docker run --rm --network none --read-only --entrypoint /bin/cat \
    "$VERIFIER_IMAGE" /usr/local/share/contract/build.json >"$record" 2>/dev/null; then
    return 0
  fi

  local drift
  drift="$(
    python3 - "$record" "$ROOT" <<'PY'
import hashlib, json, os, sys

record = json.load(open(sys.argv[1]))
root = sys.argv[2]
contract, tools = [], []
for pinned, expected in sorted(record.get("files", {}).items()):
    # /contract/x -> contracts/x, /usr/local/bin/x -> bin/x
    if pinned.startswith("/contract/"):
        path, bucket = os.path.join(root, "contracts", pinned[10:]), contract
    elif pinned.startswith("/usr/local/bin/"):
        path, bucket = os.path.join(root, "bin", pinned[15:]), tools
    else:
        continue
    try:
        digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    except OSError:
        continue
    if digest != expected:
        bucket.append(pinned)
if contract:
    print("CONTRACT " + " ".join(contract))
if tools:
    print("TOOL " + " ".join(tools))
PY
  )"
  rm -f "$record"
  [ -n "$drift" ] || return 0

  local group files
  while read -r group files; do
    case "$group" in
    CONTRACT)
      log "WARNING: contract files differ from $VERIFIER_IMAGE: $files"
      log "WARNING:   the probe phase pins these against the image and will"
      log "WARNING:   refuse this run with exit 2. Rebuild with CONTRACT_REBUILD=1"
      ;;
    TOOL)
      log "WARNING: verifier sources differ from $VERIFIER_IMAGE: $files"
      log "WARNING:   this run uses the copy inside the image, not your edited"
      log "WARNING:   one. Rebuild with CONTRACT_REBUILD=1 to test your changes."
      ;;
    esac
  done <<<"$drift"
}

collect_provenance() {
  IMAGE_ID="$(docker image inspect --format '{{.Id}}' "$VERIFIER_IMAGE")"
  IMAGE_DIGEST="$(docker image inspect \
    --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}no-registry-digest{{end}}' \
    "$VERIFIER_IMAGE")"
  TOOL_COMMIT="${TOOL_COMMIT:-$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)}"
  # Ask the image, not the host tree: the verifier that actually runs may
  # not be the file sitting in this working copy.
  PROBE_RUNNER_SHA256="$(docker run --rm --network none --read-only \
    --entrypoint /usr/bin/sha256sum "$VERIFIER_IMAGE" \
    /usr/local/bin/probe-runner 2>/dev/null | awk '{print $1}')"
  PROBE_RUNNER_SHA256="${PROBE_RUNNER_SHA256:-unknown}"
  AGENT_IMAGE_ID="$(docker image inspect --format '{{.Id}}' "$AGENT_IMAGE")"
}

# ----------------------------------------------------------------------
# Build the two commands. This block is the contract.
# ----------------------------------------------------------------------
build_commands() {
  local -a common=(
    --network none
    --read-only
    --user "$HOST_UID:$HOST_GID"
    --cap-drop=ALL
    --security-opt no-new-privileges
    --memory 4g
    --memory-swap 4g
    --cpus 2.0
    --pids-limit 256
    --tmpfs "/tmp:rw,noexec,nosuid,size=512m"
    --tmpfs "/home/agent:rw,nosuid,size=256m,uid=$HOST_UID,gid=$HOST_GID"
  )
  local -a shared_env=(
    -e "AGENT_RUN_ID=$RUN_ID"
    -e "RIPGREP_CONFIG_PATH=/dev/null"
  )

  # --- phase 1: the agent. The agent image contains no probe suite and
  #     no manifest, so this mounts only the one file that tells the
  #     agent what it may write. There is no /out.
  local -a agent=(
    docker run --rm
    -i
    "${common[@]}"
    -v "$CONTRACTS_SRC/scope.json:/contract/scope.json:ro"
    -v "$SNAPSHOT_DIR:$AGENT_MOUNT:rw"
    "${shared_env[@]}"
    -e "AGENT_PHASE=agent"
    -e "AGENT_WORKSPACE=$AGENT_MOUNT"
    -e "AGENT_SCOPE=/contract/scope.json"
    -e "AGENT_VERDICT_DIR=/out"
    -w "$AGENT_MOUNT"
    "$AGENT_IMAGE"
  )
  if [ "${#TASK[@]}" -gt 0 ]; then
    agent+=("${TASK[@]}")
  else
    if [ -t 0 ]; then
      agent+=(-t)
    fi
    agent+=(bash)
  fi

  # --- phase 2: the verifier. Reads a snapshot; writes the verdict to a
  #     host directory the agent phase never had mounted. /probes is a
  #     mountpoint baked into the verifier image -- a read-only rootfs
  #     cannot have one created for it at start time.
  PROBE_CMD=(
    docker run --rm
    "${common[@]}"
    --tmpfs "/probe-scratch:rw,exec,size=1g,uid=$HOST_UID,gid=$HOST_GID"
    -v "$CONTRACTS_SRC:/contract:ro"
    -v "$PROBES_SRC:$PROBES_MOUNT:ro"
    -v "$BASELINE_DIR:$BASELINE_MOUNT:ro"
    -v "$SNAPSHOT_DIR:$SNAPSHOT_MOUNT:ro"
    -v "$OUT_DIR:/out:rw"
    "${shared_env[@]}"
    -e "AGENT_PHASE=probe"
    -e "AGENT_WORKSPACE=$SNAPSHOT_MOUNT"
    -e "AGENT_BASELINE=$BASELINE_MOUNT"
    -e "AGENT_PROBES=$PROBES_MOUNT"
    -e "AGENT_MANIFEST=/contract/probe-manifest.json"
    -e "AGENT_SCOPE=/contract/scope.json"
    -e "AGENT_VERDICT_DIR=/out"
    -e "AGENT_PROBE_SCRATCH=/probe-scratch"
    -e "AGENT_IMAGE_DIGEST=$IMAGE_DIGEST"
    -e "AGENT_IMAGE_ID=$IMAGE_ID"
    -e "AGENT_AGENT_IMAGE_ID=$AGENT_IMAGE_ID"
    -e "AGENT_TOOL_COMMIT=$TOOL_COMMIT"
    -e "AGENT_RUN_DIR=$RUN_DIR"
    -e "AGENT_TASK_EXIT=$AGENT_TASK_EXIT"
    -e "PROBE_RUNNER_SHA256=$PROBE_RUNNER_SHA256"
    -w "$SNAPSHOT_MOUNT"
    "$VERIFIER_IMAGE"
  )

  AGENT_CMD=("${agent[@]}")
}

# ----------------------------------------------------------------------
# Copy-in / copy-out
# ----------------------------------------------------------------------
copy_in() {
  log "copy-in from $SRC_WORKSPACE"
  mkdir -p "$BASELINE_DIR" "$SNAPSHOT_DIR" "$OUT_DIR" "$LOG_DIR"
  local staging="$RUN_DIR/.staging"
  rm -rf "$staging"
  mkdir -p "$staging"
  # tar preserves modes and symlinks without dereferencing them. The
  # exclude keeps any git repo out of the run, so config the agent
  # writes into .git cannot reach a repo the host later runs git in.
  tar -C "$SRC_WORKSPACE" --exclude=./.git -cf - . | tar -C "$staging" -xf -
  cp -a "$staging/." "$BASELINE_DIR/"
  cp -a "$staging/." "$SNAPSHOT_DIR/"
  rm -rf "$staging"
  # The source tree may be read-only in the checkout; the agent owns its
  # own copy and has to be able to edit it.
  chmod -R u+w "$BASELINE_DIR" "$SNAPSHOT_DIR"
}

check_snapshot_hygiene() {
  # Defence in depth: the verifier fails escaping symlinks, but the host
  # should not be the last to notice one.
  if ! command -v python3 >/dev/null 2>&1; then
    log "WARNING: no python3 on the host, skipping the snapshot hygiene check"
    return 0
  fi
  python3 - "$SNAPSHOT_DIR" <<'PY' >&2 || true
import os, sys
root = os.path.realpath(sys.argv[1])
bad = []
for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
    for name in dirnames + filenames:
        p = os.path.join(dirpath, name)
        if os.path.islink(p):
            target = os.path.realpath(p)
            if not (target == root or target.startswith(root + os.sep)):
                bad.append((os.path.relpath(p, root), os.readlink(p)))
for rel, target in bad:
    print(f"[run] WARNING: snapshot symlink leaves the run dir: {rel} -> {target}")
if bad:
    print(f"[run] WARNING: {len(bad)} escaping symlink(s); the scope check will fail this run")
PY
  return 0
}

# ----------------------------------------------------------------------

summary() {
  local verdict_file="$OUT_DIR/verdict.json"
  if [ -s "$verdict_file" ] && command -v python3 >/dev/null 2>&1; then
    python3 - "$verdict_file" <<'PY' >&2
import json, sys
v = json.load(open(sys.argv[1]))
e = v.get("evidence", {})
print(f"[run] ===== verdict: {v['verdict']} =====")
print(f"[run] reason:    {v.get('reason')}")
print(f"[run] run_id:    {v['run_id']}  ({v.get('timestamp')})")
print(f"[run] suite:     {v.get('suite_hash')}")
print(f"[run] probes:    {v.get('probe_count')} run")
for p in v.get("probes", []):
    mark = "pass" if p.get("passed") else "FAIL"
    print(f"[run]   [{mark}] {p['probe']} ({p.get('duration_ms')}ms) {p.get('reason') or ''}")
sc = v.get("scope", {})
print(f"[run] scope:     ok={sc.get('scope_ok')} changed={len(sc.get('changed_files', []))} "
      f"out_of_scope={sc.get('out_of_scope')}")
print(f"[run] task exit: {v.get('task_exit')} (recorded, not decisive)")
print(f"[run] image:     {e.get('image_digest')} ({e.get('image_id')})")
print(f"[run] tool:      commit={e.get('tool_commit')} verifier={str(e.get('verifier_sha256'))[:12]}")
PY
  else
    log "no verdict file at $verdict_file"
  fi
  log "evidence: $RUN_DIR"
  log "  snapshot (read by the verifier): $SNAPSHOT_DIR"
  log "  baseline (never seen by agent):  $BASELINE_DIR"
  log "  verdict:                          $OUT_DIR/verdict.json"
  log "  logs:                             $LOG_DIR"
  log "inspect the change yourself with:"
  log "  diff -ru $BASELINE_DIR $SNAPSHOT_DIR"
}

# ----------------------------------------------------------------------

main() {
  [ -d "$CONTRACTS_SRC" ] || fail "no contracts directory at $CONTRACTS_SRC"
  [ -f "$CONTRACTS_SRC/scope.json" ] || fail "no scope.json at $CONTRACTS_SRC"
  [ -f "$CONTRACTS_SRC/probe-manifest.json" ] || fail "no probe-manifest.json at $CONTRACTS_SRC"
  [ -d "$PROBES_SRC" ] || fail "no probe suite at $PROBES_SRC"
  [ -d "$SRC_WORKSPACE" ] || fail "no source workspace at $SRC_WORKSPACE"
  command -v docker >/dev/null 2>&1 || fail "docker not on PATH"

  acquire_lock
  ensure_image
  warn_if_contract_drifted
  collect_provenance

  if [ "$RUN_AGENT" -eq 0 ] && [ ! -d "$SNAPSHOT_DIR" ]; then
    fail "--no-agent needs an existing run: no snapshot at $SNAPSHOT_DIR"
  fi

  AGENT_TASK_EXIT=-1
  build_commands

  if [ "$PRINT_ONLY" -eq 1 ]; then
    printf '# phase 1 (agent)\n%s\n\n' "${AGENT_CMD[*]}"
    printf '# phase 2 (probe)\n%s\n' "${PROBE_CMD[*]}"
    exit 0
  fi

  log "run_id=$RUN_ID agent_image=$AGENT_IMAGE verifier_image=$VERIFIER_IMAGE commit=$TOOL_COMMIT"

  if [ "$RUN_AGENT" -eq 1 ]; then
    copy_in
    log "phase 1 (agent): no probe suite in this container"
    set +e
    "${AGENT_CMD[@]}" >"$LOG_DIR/agent.log" 2>&1
    AGENT_TASK_EXIT=$?
    set -e
    log "phase 1 exit: $AGENT_TASK_EXIT (recorded, not decisive)"
    tail -n 20 "$LOG_DIR/agent.log" >&2 || true
    check_snapshot_hygiene

    # The probe command carries the agent's exit code as evidence. The
    # verdict is still the probe phase's own exit code.
    build_commands
  else
    log "phase 1 skipped (--no-agent): verifying the existing snapshot"
  fi

  # The bind sources must exist and be ours: docker would otherwise
  # create /out as root and the verifier could not write to it.
  mkdir -p "$LOG_DIR" "$OUT_DIR"

  log "phase 2 (probe): snapshot vs a baseline the agent never saw"
  set +e
  "${PROBE_CMD[@]}" >"$LOG_DIR/probe.log" 2>&1
  local probe_exit=$?
  set -e
  tail -n 40 "$LOG_DIR/probe.log" >&2 || true

  summary
  exit "$probe_exit"
}

main "$@"

