---
name: firmware-test-orchestrator
description: Single firmware test entrypoint for routed DDR, auto reboot, Board Farm, control, and result workflows.
---

# Firmware Test Orchestrator

## When To Use

Use this skill as the single entrypoint for user-facing firmware and hardware
test requests. It routes to downstream contracts for DDR, auto reboot,
Raspberry Pi, BMC, Board Farm, and Vega without implementing their operations.
For a new test, prefer a v2 procedure package under `procedures/<id>/procedure.json`;
the package owns only test-specific steps and declares required capabilities.

For confirmed hardware execution, use `scripts/firmware-test-task.sh`. It owns
the common lifecycle:

- with firmware: `safe poweroff -> flash -> power-on/login -> test -> safe poweroff -> release`;
- without firmware: `power-on/login -> test -> safe poweroff -> release`.

## When Not To Use

Do not use this skill for repository maintenance, code review, or result-only
formatting that already has an artifact path. Do not directly flash firmware,
power-cycle a DUT, run a workload, or release Board Farm resources from this
skill.

## Inputs

Collect only the values required to produce a plan:

- test type and target board;
- firmware path when flashing is requested;
- test inputs such as rounds, duration, topology, or existing result paths.

Never collect, ask for, or confirm `transport_type`. The user only names the DUT
(board type); the transport is decided entirely by the Board Farm preview and
reserve result. Do not collect IP addresses, usernames, passwords, tokens, or
credentials. Runtime endpoints, credentials, and transport all come from Board
Farm reserve output.

## Agent Team

The staged Phase 2 agent files remain available for ambiguous requirements,
multi-board planning, artifact recovery, and contract audits:

- `requirement-planner` for unresolved requirements;
- `runtime-contract-planner` for cross-board artifacts;
- `hardware-runtime-operator` for confirmed execution artifacts;
- `contract-qa` for contract audits.

Do not delegate routine single-board planning when the request already contains
the board, test type, firmware choice, and required test inputs. A missing
required agent file is a Phase 2 regression only when that agent is actually
needed; it must still block the affected hardware path.

## Runtime Fast Path

For a complete single-board request, produce one planning response before any
hardware action:

1. Load this skill and only the selected procedure skill.
2. Inspect only user-named inputs and run one deterministic local preflight
   when needed.
3. Return the test plan and execution summary for approval in the same model
   turn.

Do not load maintenance plans, the skill registry, OpenSpec history, archive
contracts, or unrelated transport skills during routine planning. Do not
create governance artifacts merely to restate complete user input. Create only
the runtime files consumed by the selected scripts.

After approval, load `board-farm-resource`. Use preview to identify a candidate,
then load only that candidate's transport skill for the capability gate. Once
reserve succeeds, its `transport_type` is authoritative for the run; do not
load or fall back to the other transport. Downstream details are loaded only
when their phase is reached.

## Workflow Routing

| Intent | Workflow | Downstream contracts |
|---|---|---|
| DDR stream, bandwidth, stress | `ddr-stream` | `ddr-stream-test`, selected transport, `board-farm-resource`, optional `vega` |
| Auto reboot or boot stability | `auto-reboot` | `auto-reboot-test`, selected transport, `board-farm-resource` |
| Sweep a boot parameter with per-value workload and ps monitoring | `ca-slave-delay-sweep` | selected transport, `board-farm-resource`; package `procedures/ca-slave-delay-sweep/procedure.json` |
| Push one executable and run stdin/argument matrix | `stdin-matrix` | `stdin-matrix`, selected transport, `board-farm-resource` |
| Safe shutdown only | `dut-safe-poweroff` | selected transport |
| Existing result visualization | `result-visualization` | `vega` |
| Resource lifecycle only | `board-farm-resource` | `board-farm-resource` |
| Missing required fields | `requirement-clarification` | `requirement-planner` |

Procedure packages are discovered from `procedures/*/procedure.json`. Adding a
package does not require editing this routing table or a transport adapter. Run
it with `scripts/firmware-test-task.sh --procedure <path> --param NAME=VALUE`;
the common runner owns flash, power, readiness, shutdown, release, and result
collection. A package must never include credentials, connection endpoints, or
Board Farm lifecycle actions.

For the CA slave-delay sweep, use the existing procedure package; do not load a
nonexistent dedicated skill. Login readiness remains serial-based for procedures
that run over pyserial and do not require remote file transfer. Runtime sends an
Enter probe during workload monitoring; the Raspberry Pi VBUS reset is device-
specific and also disconnects any USB-serial adapter on the same switched rail.
Enable it only for rigs with that wiring and the configured GPIO calibration.

Every preview/reserve selector contains exactly one explicit
`transport_type`. Derive it only from the current request or current preview.
If the request does not name a transport, preview `raspberry_pi` and `bmc`
separately and adopt the available result. The reserve result is authoritative
and requires no extra transport confirmation. Never ask the user to choose,
confirm, or constrain transport; the user only specifies the DUT type, and
whatever transport the Board Farm returns is the transport used for the run.

Before reserve, compare the workflow actions with the selected adapter. The
runtime capability gate is authoritative: an idle place proves availability,
not executability. Exit `64` blocks reserve for that candidate; a transport
that supplies every required capability may proceed. Never encode a permanent
BMC or Raspberry Pi block in this routing skill.

## Artifact Contract

For the fast path, use only the script inputs and run-scoped outputs required by
the selected workflow. More elaborate `workflow-route`,
`normalized-requirement`, `task-list`, `task-card`, `status`, and
`release-request` artifacts are required only when their downstream consumer or
multi-board workflow needs them.

The Board Farm reserve response must be converted with
`scripts/write-board-farm-place-file.py`. Pass the resulting place file through
`BOARD_FARM_PLACE_FILE` or the common runner's `--config`. Runtime progress is
written to `progress.jsonl`, `status.json`, and `test.log`.

## Safety Boundaries

Require approval and preflight before flashing, benchmarking, stress, reboot,
or reserve. Require a Board Farm-derived control binding, exactly one selected
controller, safe poweroff, cleanup, and release evidence. Enforce no fallback
between Raspberry Pi and BMC.

Never execute `boff`, bypass Board Farm allocation, use stale connection data,
start hardware outside `scripts/firmware-test-task.sh`, or report release as
successful after shutdown or cleanup failure.

## Verification

- Validate user-named inputs before approval.
- Run the selected adapter capability gate before reserve.
- Keep preview and reserve selectors identical.
- Report plan, allocation, flash, test, shutdown, release, and result paths.

Final summaries are Chinese by default unless the user requests another
language.

## References

- `OPENCODE.md` for the executable OpenCode sequence.
