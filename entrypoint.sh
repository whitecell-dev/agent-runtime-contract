#!/usr/bin/env bash
# ======================================================================
# Agent Runtime Contract — entrypoint
#
# Two phases, and which one runs is never guessed:
#
#   AGENT_PHASE=agent   run the task. The probe suite is not in the
#                       container. Nothing produced here is evidence;
#                       the container's exit code is what the host
#                       records, and even that does not decide the
#                       verdict.
#   AGENT_PHASE=probe   run the verification suite against a read-only
#                       snapshot of the workspace and write the
#                       verdict. Runs in a different container, as a
#                       different uid-visible filesystem, with no
#                       handle on anything the agent phase could
#                       reach.
#
# No AGENT_PHASE is a hard error. The old one-phase behaviour, where
# the task and the probes shared a container, is exactly the setup
# this contract exists to rule out.
# ======================================================================

set -euo pipefail

RUN_ID="${AGENT_RUN_ID:-unknown}"
VERDICT_DIR="${AGENT_VERDICT_DIR:-/out}"
SCOPE="${AGENT_SCOPE:-/contract/scope.json}"
PROBES_DIR="${AGENT_PROBES:-/contract/probes}"
BASELINE="${AGENT_BASELINE:-/run/baseline}"
WORKSPACE="${AGENT_WORKSPACE:-/workspace}"
SCHEMA="${AGENT_VERDICT_SCHEMA:-/contract/verdict-schema.json}"
PROBE_SCRATCH="${AGENT_PROBE_SCRATCH:-/probe-scratch}"
PROBE_TIMEOUT="${AGENT_PROBE_TIMEOUT:-300}"

log() { echo "[contract] $*" >&2; }

# PID 1 does not get the kernel's default signal dispositions, so
# without this a Ctrl-C would sit there until docker's 10s timeout and
# then be SIGKILLed, taking the task's leftovers with it.
TASK_PID=""
on_signal() {
  log "signal received; terminating the task's process group"
  if [ -n "$TASK_PID" ]; then
    kill -TERM -- "-$TASK_PID" 2>/dev/null || true
  fi
  exit 143
}
trap on_signal TERM INT HUP

# Export the paths the self-check and the runner resolve by default, so
# there is one source of truth for them inside the container.
export AGENT_RUN_ID="$RUN_ID"
export AGENT_VERDICT_DIR="$VERDICT_DIR"
export AGENT_WORKSPACE="$WORKSPACE"
export AGENT_BASELINE="$BASELINE"
export AGENT_PROBE_SCRATCH="$PROBE_SCRATCH"

die_contract() {
  log "FATAL: $*"
  exit 2
}

case "${AGENT_PHASE:-}" in
  agent|probe) : ;;
  "")
    die_contract "AGENT_PHASE is not set. Use run.sh, or pass AGENT_PHASE=agent or
       AGENT_PHASE=probe explicitly. Refusing to guess: the single-phase
       layout (task and probes in one container) is not a supported run."
    ;;
  *)
    die_contract "unknown AGENT_PHASE '$AGENT_PHASE' (want 'agent' or 'probe')"
    ;;
esac

# ----------------------------------------------------------------------
# Self-check: the contract must be in force before anything else runs.
# Catches a missing flag, not a hostile agent.
# ----------------------------------------------------------------------
log "run_id=$RUN_ID phase=$AGENT_PHASE"

selfcheck_args=(--phase "$AGENT_PHASE")
if [ "$AGENT_PHASE" = "probe" ]; then
  selfcheck_args+=(--probes "$PROBES_DIR" --baseline "$BASELINE")
  selfcheck_report="$PROBE_SCRATCH/selfcheck.json"
else
  selfcheck_report="/tmp/selfcheck.json"
fi

if ! contract-selfcheck "${selfcheck_args[@]}" --report "$selfcheck_report"; then
  die_contract "runtime contract is not in force (see the selfcheck output above)"
fi

# ======================================================================
# Phase: agent
# ======================================================================

run_agent_phase() {
  if [ ! -r "$SCOPE" ]; then
    die_contract "scope definition not readable at $SCOPE"
  fi

  if [ "$#" -eq 0 ]; then
    die_contract "no task command given"
  fi

  # The task runs in its own process group so that anything it leaves
  # behind -- a watcher, a build daemon, a stray sleep -- can be reaped
  # before the phase exits, rather than still running while the
  # container is torn down. This catches children of the task; a child
  # that calls setsid() to escape its group is not reaped here, though
  # the container teardown still removes it.
  log "executing task in its own process group: $*"

  set +e
  set -m
  "$@" &
  TASK_PID=$!
  set +m
  wait "$TASK_PID"
  local task_exit=$?
  set -e
  # The task itself has exited; keep the group id for the reap below but
  # stop pointing the signal trap at it.
  local task_pgid="$TASK_PID"
  TASK_PID=""

  log "task exited with code $task_exit"

  if kill -0 -- "-$task_pgid" 2>/dev/null; then
    log "reaping leftover process group $task_pgid"
    kill -TERM -- "-$task_pgid" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 -- "-$task_pgid" 2>/dev/null || break
      sleep 0.2
    done
    kill -KILL -- "-$task_pgid" 2>/dev/null || true
    log "process group $task_pgid reaped"
  fi

  # The task's exit code is reported, never interpreted. It cannot make
  # this run pass or fail: only the probe phase decides that, and it
  # runs in a different container.
  exit "$task_exit"
}

# ======================================================================
# Phase: probe
# ======================================================================

run_probe_phase() {
  for required in "$SCOPE" "$SCHEMA"; do
    [ -r "$required" ] || die_contract "not readable: $required"
  done

  [ -d "$PROBES_DIR" ] || die_contract "probe suite not present at $PROBES_DIR"
  [ -d "$WORKSPACE" ] || die_contract "workspace snapshot not present at $WORKSPACE"
  [ -d "$BASELINE" ] || die_contract "baseline not present at $BASELINE"

  mkdir -p "$VERDICT_DIR" "$PROBE_SCRATCH"

  log "running suite against snapshot $WORKSPACE (baseline $BASELINE)"

  set +e
  probe-runner \
    --scope "$SCOPE" \
    --manifest "${AGENT_MANIFEST:-/contract/probe-manifest.json}" \
    --probes "$PROBES_DIR" \
    --workspace "$WORKSPACE" \
    --baseline "$BASELINE" \
    --scratch-dir "$PROBE_SCRATCH" \
    --probe-timeout "$PROBE_TIMEOUT" \
    --run-id "$RUN_ID" \
    --out "$VERDICT_DIR/probe-verdict.json"
  local probe_exit=$?
  set -e

  log "probe runner exited with code $probe_exit"

  # The writer's exit code is captured, never allowed to abort this
  # script. A writer that crashed used to kill the entrypoint under
  # set -e, which made an infrastructure fault look like SUSPECT.
  set +e
  verdict-writer \
    --run-id "$RUN_ID" \
    --task-exit "${AGENT_TASK_EXIT:-unknown}" \
    --probe-exit "$probe_exit" \
    --probe-verdict "$VERDICT_DIR/probe-verdict.json" \
    --schema "$SCHEMA" \
    --min-probes "${AGENT_MIN_PROBES:-1}" \
    --image-digest "${AGENT_IMAGE_DIGEST:-unknown}" \
    --image-id "${AGENT_IMAGE_ID:-unknown}" \
    --tool-commit "${AGENT_TOOL_COMMIT:-unknown}" \
    --verifier-sha256 "${PROBE_RUNNER_SHA256:-unknown}" \
    --run-dir "${AGENT_RUN_DIR:-unknown}" \
    --out "$VERDICT_DIR/verdict.json"
  local writer_exit=$?
  set -e

  if [ ! -s "$VERDICT_DIR/verdict.json" ]; then
    log "verdict file missing or empty (writer exit $writer_exit)"
    exit 2
  fi

  if [ "$probe_exit" -eq 2 ] || [ "$writer_exit" -eq 2 ]; then
    log "verdict: ERROR -- the run is not evidence of anything"
    log "         (exit 2: contract or infrastructure fault, not a violation)"
    exit 2
  fi

  if [ "$writer_exit" -ne 0 ]; then
    log "verdict: FAIL -- the workspace did not satisfy the contract"
    exit 1
  fi

  log "verdict: PASS"
  exit 0
}

if [ "$AGENT_PHASE" = "agent" ]; then
  run_agent_phase "$@"
else
  run_probe_phase
fi