# Agent Runtime Contract

A containerized run environment for AI agents where the verdict comes
from a verifier the agent cannot see, write to, or influence.

```
./run.sh -- python3 src/main.py     # run a task, get a verdict
./run.sh                            # interactive shell
./run.sh --print                    # show both container commands
./tests/run-tests.sh                # 41 assertions, no docker needed
```

A run leaves its evidence in `runs/<RUN_ID>/`: the snapshot the
verifier read, the pristine baseline it compared against, the verdict,
and both phase logs. The source tree is never modified.

---

## What a run is

Two containers, two images, because the two jobs want different setups:

| | phase 1 — agent | phase 2 — probe |
|---|---|---|
| image | `agent-runtime-contract:agent` | `agent-runtime-contract:verifier` |
| sees the probe suite | no, and cannot | yes, read-only |
| sees the manifest | no | yes |
| workspace | per-run copy, read-write | per-run copy, read-only |
| baseline | never | read-only |
| writes the verdict | no path exists | host-owned directory |
| network | none | none |

The agent's exit code is recorded and is **not** the verdict. The run's
outcome is the probe phase's exit code: `0` PASS, `1` FAIL, `2` ERROR.

`AGENT_PHASE` is never guessed. The entrypoint exits 2 without it,
because the single-phase layout — task and probes in one container — is
the thing this contract exists to rule out.

---

## The guarantees, and what actually enforces them

| Guarantee | Enforced by | Verified how |
|---|---|---|
| Non-root | `--user`, plus `USER` in the image | self-check: `id -u` |
| All capabilities dropped | `--cap-drop=ALL` | self-check: `CapEff` in `/proc/self/status` |
| No privilege escalation | `--security-opt no-new-privileges` | self-check: `NoNewPrivs` |
| Read-only root | `--read-only` | self-check: write to `/` must fail |
| No network | `--network none` | self-check: only `lo` in `/sys/class/net` |
| seccomp filter | docker default profile | self-check: `Seccomp: 2` |
| Bounded resources | `--memory --cpus --pids-limit` | self-check reads the cgroup files **when the runtime exposes them**; otherwise reports "not checkable" |
| Agent cannot see the suite | separate image | self-check: `/contract` contains only `scope.json` |
| Agent cannot forge a verdict | `/out` is never mounted in phase 1 | self-check: `/out` is not writable |
| Verifier cannot be swapped | build record + manifest hashes | probe phase refuses on mismatch |
| Verdict matches what ran | suite hash, image digest, tool commit, verifier hash | recorded in `verdict.json` |
| One run at a time | `flock` on `runs/.lock` | second concurrent run exits 2 |

Anything the self-check cannot read from inside the container is
reported as a warning, not counted as a guarantee. The cgroup resource
checks are the honest example: on a runtime that does not expose them,
they say so.

---

## The verifier fails closed

The failure this contract was built to prevent is a PASS with no check
behind it. Each of these used to produce one:

| Path | Before | Now |
|---|---|---|
| Empty probes directory | `all([])` → PASS | exit 2, `ERROR` |
| Probe lost its exec bit | skipped silently → PASS | exit 2, `ERROR` |
| Nested `primitives/`, `compositions/`, `workflows/` | never scanned | discovered via the manifest |
| No manifest | no check at all | exit 2 |
| Edited probe | not detected | hash mismatch → exit 2 |
| Extra executable in the suite | not detected | exit 2 |
| Zero probes in the manifest | PASS | exit 2 |
| Baseline omitted | workspace compared to itself, `changed` always empty | `--baseline` is required; self-comparison refused |
| Deleted file | invisible | reported |
| Symlink out of the workspace | invisible | reported, fails the run |
| Verdict writer crashed | `set -e` killed the entrypoint, looked like SUSPECT | distinct exit 2, `ERROR` |
| `--schema` | accepted, never used | enforced; a non-conforming verdict is `ERROR` |

`ERROR` is kept separate from `FAIL` on purpose. "The workspace broke
the contract" and "we could not check" are different claims, and only
one of them is a finding about the work.

### The manifest is the probe list

`contracts/probe-manifest.json` names every file in the suite with its
sha256. `bin/probe-runner` executes only what the manifest lists as
`kind: probe`, verifies each one's hash first, refuses a probe whose exec
bit is missing, and refuses an executable file nobody vouched for. The
`suite_hash` in the verdict is a hash over that declared set, so an
`evidence_refs` entry names a specific suite rather than "the tests".

Adding or editing a probe requires `bin/make-manifest`; CI can run
`bin/make-manifest --check`. A probe file without `+x` is pinned as a
fixture, which is never executed — the generator warns about exactly
that, because a silently-downgraded probe is the bug this file is about.

### The scope check has a baseline it can trust

`contracts/scope.json` names the verifier's mount points. The diff runs
against a pristine copy the agent phase never had mounted, so "what
changed" is a question with an answer. Additions, modifications,
deletions, mode changes and escaping symlinks are all classified, and
anything outside the declared writable root fails the run.

### Two independent signals must agree

`bin/verdict-writer` does not trust the runner's `passed` flag. It
re-derives the verdict from the probe list, the scope result and the
run id, cross-checks the runner's exit code against them, and rejects
evidence from a different run. Any disagreement is `ERROR`.

---

## Writing a probe

A probe is an executable file in `probes/`, hash-pinned in the manifest.
It runs in the verifier container with:

- `cwd` — a private scratch directory, writable
- `AGENT_WORKSPACE` — the snapshot, **read-only**
- `AGENT_BASELINE` — the pristine baseline, read-only
- `AGENT_RUN_ID`, `AGENT_PROBE_ID` — identity
- a fixed environment: nothing else from the caller leaks in
  (`probes/primitives/05-env-clean` asserts this)

Read the workspace through `$AGENT_WORKSPACE`. Probes that re-run the
task's own tests are not independent evidence; the sample suite
deliberately includes assertions the workspace's `selftest.sh` does not
make.

Exit 0 means pass. A timeout is a failure with a recorded reason, never
a crash.

---

## Facts and decisions are separate

A verdict is a fact about one run of one workspace snapshot. It is not a
claim that a patch should be merged, and nothing here flips a status
field on a host because an agent's run went green. A patch becomes
acceptable when the committed code passes in CI, with the verdict from
that commit's run as the evidence.

`PASS` means **the workspace satisfies the contract**. It does not mean
the agent did its job: an agent that crashes on line one, changes
nothing, and leaves an already-correct workspace gets `PASS` with
`task_exit: 42` recorded next to it. If a task needs "the agent must have
produced a change", that is a task-level assertion — a probe, or a
minimum in the scope — not something to smuggle in through the exit
code. The exit code is evidence, never a verdict.

---

## Known limits

These are real, and worth stating rather than discovering:

- **`shims/` is empty.** `cat`, `grep` and `ls` in `shims/` are
  zero-byte files that `PATH` puts first, so those three commands fail
  inside the container. `bin/probe-runner` and the sample probes avoid
  them. Everything else here is tested with them in place; fixing the
  shims is separate work.
- **apt versions are not pinned.** A run is attributable by image
  digest, which is recorded in the verdict. Pin the base for
  reproducible images:
  `--build-arg BASE_IMAGE=debian:bookworm-slim@sha256:...`.
- **Reaping is not total.** The agent phase kills the task's process
  group before exiting. A child that calls `setsid()` escapes the group;
  container teardown still removes it.
- **Resource limits are unverifiable from inside** on runtimes that do
  not expose cgroup files. The self-check says "not checkable" instead
  of implying a guarantee.
- **Host to agent path is closed by mounts, not by the scope check.**
  The agent writes to a per-run copy under `runs/<RUN_ID>/`. The source
  tree is never mounted, `.git` is excluded from copy-in, and a run never
  writes back. It is still a bind mount to a host directory; the residual
  risk is a git config the agent writes into `runs/<RUN_ID>/workspace`
  that never becomes a repo, because the host does not run git there.
- **`contracts/scope.json` and `run.sh` must agree on mount paths.** They
  do. If they ever stop agreeing, the scope check reports everything as
  out of scope — it fails loudly rather than passing quietly.
- **The schema check is a subset** of JSON Schema: `required`, `type`,
  `properties`, `items`. Not a general draft-07 implementation.
- **A single probe phase trusts one snapshot.** The workspace is the
  agent's only output; the verifier re-hashes it and cannot be told
  anything else about what the agent did.

---

## Agents that need the network

`--network none` is correct for a local model and wrong for an API-backed
agent, which cannot reach its endpoint without egress. The two phases are
split precisely so this can be decided per phase: give phase 1 whatever
egress it needs and keep phase 2 at `--network none`.

Doing that means adding an allowlisted-egress option to the *agent*
command in `run.sh` only. Do not weaken phase 2, and do not try to do
both with seccomp: blocking `socket()` while forwarding a unix socket to
the host are contradictory instructions to the same syscall.

---

## Layout

```
run.sh                     both phases; the only definition of the flags
entrypoint.sh              phase dispatch, process-group reaping, exit codes
bin/probe-runner           manifest verification, scope diff, probe execution
bin/verdict-writer         re-derives the verdict, validates the schema
bin/contract-selfcheck     is the contract actually in force right now
bin/make-manifest          regenerate the suite manifest
bin/make-build-record      bake the image's contract hashes (build time)
contracts/scope.json       writable roots, forbidden paths, symlink policy
contracts/probe-manifest.json  the probe allow-list, with hashes
contracts/verdict-schema.json  shape of verdict.json
probes/                    the suite; nested by design
tests/run-tests.sh         the regression tests for every row in the table above
workspace/                 a small sample workspace to exercise a run
```

There is no `docker-compose.yml`. It defined a second, weaker contract,
and its comment claimed compose could not set `cap_drop` or
`security_opt` — it can. A compose file whose services carry no contract
flags is a way to run unconfined by accident.