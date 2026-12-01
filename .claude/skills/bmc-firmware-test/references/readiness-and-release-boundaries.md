# BMC Readiness And Release Boundaries

BMC is a downstream transport contract with repo-level adapter and lifecycle
scripts wired. Real hardware execution remains blocked until reviewed `6.5`
readiness evidence exists. This file lists current blockers and release
boundaries without defining new `6.5` evidence filenames, log refs, or reviewer
approval mechanics beyond the accepted decision record.

## Current Blockers

- No real execution evidence exists in this repository.
- BMC has no default route.
- BMC is not registered in manifest or profile routing.
- Formal BMC control-binding fixture evidence exists under
  `fixtures/firmware-test/`, but it is fixture evidence only and does not prove
  real execution or default-route readiness.
- No reviewed real hardware readiness package exists.
- The repo-level adapter and lifecycle scripts are wired
  (`scripts/bmc-common.sh`, `scripts/bmc-flash-and-wait.sh`,
  `scripts/bmc-safe-poweroff-dut.sh`) and `firmware-test-task.sh` selects them
  when the control binding is BMC; real execution still requires
  runtime-injected host/credentials plus real hardware evidence.
- No BMC-specific agent exists; execution remains with
  `hardware-runtime-operator`.

## Release Boundary

Resource release may be successful through ordinary safe shutdown success plus
cleanup success, or through BMC accepted `forced_poweroff_success` with policy
evidence and cleanup success. Safe shutdown failure and cleanup failure block
successful release reporting.

## Contract Ownership

This repository owns the new BMC skill, adapter, lifecycle scripts, and wrapper
contract. Historical BMC skill repositories may be read only as background
implementation reference; they are not current required inputs, output compatibility targets, or readiness-evidence sources; they are not runtime dependencies,
setup steps, or runnable capability sources. Do not copy scripts, command
bodies, classifier details, stdout/stderr printing conventions, or real
hardware behavior into contract and fixture work unless the behavior is
redefined in the current wrapper contract and covered by current tests.
