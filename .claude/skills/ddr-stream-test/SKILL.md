---
name: ddr-stream-test
description: Downstream DDR stream runtime contract for confirmed orchestrator task artifacts.
---

# DDR Stream Test

## When To Use

Use this downstream contract only after `firmware-test-orchestrator` selects the
DDR stream workflow and provides confirmed task artifacts.

## Responsibility

`ddr-stream-test` owns DDR-specific planning checks, node topology validation,
round specification review, execution handoff, result evidence, and result
handoff. Resource release status is consumed from the outer lifecycle; this
skill never performs poweroff or Board Farm release. It is a downstream
contract, not a user-facing global router.

The repo-level execution entrypoint is `scripts/ddr-stream-test.sh`. It is the
orchestrator-owned caller for the split DDR segments. DUT commands and files
cross only the public `scripts/dut-control.sh` boundary; privileged commands
use its adapter-owned `exec --privileged` capability.

## Artifact Inputs

- Confirmed workflow route from `firmware-test-orchestrator`.
- DDR task card or task-list v2 with logical boards and Board Farm tags.
- Optional `test-procedure-package` for DDR-specific command sequence and
  result criteria; hardware lifecycle stays external.
- User-provided node topology JSON.
- Approved `rounds_spec.json` for each task.
- Board Farm-derived control binding whose selected adapter implements the
  required `exec`, `push`, and `pull` capabilities.

## Hard Safety Gates

- Confirm approval before flashing, benchmarking, or execution.
- Run node JSON validation and task preflight before execution.
- Use watcher status for multi-board progress and per-board release.
- Keep result handoff to `vega` after execution completes.
- Require control binding from allocation/runtime config.
- Enforce no fallback between transports.
- Consume, but do not implement, the Board Farm release lifecycle and safe
  poweroff evidence from the outer runner.

## Forbidden Actions

- Do not collect concrete IPs, usernames, or credentials during planning.
- Do not read connection or credential fields in the test procedure or bundle.
- Do not call transport-specific adapters, SSH/SCP helpers, power controls,
  flashing scripts, or Board Farm release clients.
- Do not autodiscover or guess the node topology path.
- Do not bypass approval, preflight, watcher, release, or control binding.

## Verification

Run contract checks with:

```bash
rg -n "scripts/ddr-stream-test.sh|test-procedure-package|approval|preflight|watcher|release|result handoff|control binding|no fallback" .claude/skills/ddr-stream-test
```

## References

- `references/node-topology.example.json`
- `references/task-list-v2.example.json`
- `references/task-card-v2.example.json`
