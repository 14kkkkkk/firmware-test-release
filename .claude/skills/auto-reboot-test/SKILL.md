---
name: auto-reboot-test
description: Downstream auto reboot runtime contract for confirmed orchestrator task artifacts.
---

# Auto Reboot Test

## When To Use

Use this downstream contract only after `firmware-test-orchestrator` selects the
auto reboot workflow and provides confirmed task artifacts.

## Responsibility

`auto-reboot-test` owns automatic reboot task execution contracts, boot log
preservation, deferred failure analysis, and status handoff. Per-board release
is consumed from the outer lifecycle; this Skill does not implement release or
safe-poweroff. It is a downstream contract, not a user-facing global router.
It requests each warm or cold reboot through `scripts/dut-control.sh` and does
not implement transport-specific power, flash, serial, SOL, or login behavior.

## Runtime Entrypoint

- `scripts/auto-reboot-test.sh` is the lifecycle-lightweight procedure driver
  (rounds, per-round boot timeout, boot log preservation, summary/failure
  index). It must run under `scripts/firmware-test-task.sh` with
  `FIRMWARE_TEST_LIFECYCLE_OWNED=1`.
- Warm reboot boot observation is provided by `scripts/raspi-warm-reboot.sh`
  via `scripts/dut-control.sh reboot --mode warm --boot-timeout SEC
  --boot-log <path>`.

## Artifact Inputs

- Confirmed workflow route from `firmware-test-orchestrator`.
- Auto reboot task-list v2 and task-card artifacts.
- Optional `test-procedure-package` for reboot test command sequence and result
  criteria; hardware lifecycle stays external.
- Firmware intent, attempt target, boot timeout, and logical board assignment.
- Board Farm-derived control binding and Board Farm place data.

## Hard Safety Gates

- Confirm the plan before flashing, reboot execution, or allocation.
- Preserve task-list v2 and task-card v2 validation.
- Release each completed board through the per-board release lifecycle.
- Keep complete full boot logs for failed attempts.
- Defer LLM failure analysis until all testing is complete.
- Require safe poweroff before successful resource release.

## Forbidden Actions

- Do not collect machine credentials during planning.
- Do not run failure analysis before all boards finish.
- Do not release a resource as successful after safe poweroff failure.

## Verification

Run contract checks with:

```bash
rg -n "test-procedure-package|task-list v2|per-board release|deferred failure analysis|full boot logs|safe poweroff" .claude/skills/auto-reboot-test
```
## References

- `references/task-list-v2.example.json`
- `references/task-card-v2.example.json`
