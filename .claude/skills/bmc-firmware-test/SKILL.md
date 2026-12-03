---
name: bmc-firmware-test
description: Downstream BMC transport contract for confirmed firmware test artifacts.
---

# BMC Firmware Test

## When To Use

Use this downstream contract when `firmware-test-orchestrator` and the runtime
planner provide confirmed artifacts whose Board Farm-derived control binding is
BMC.

## Responsibility

`bmc-firmware-test` owns the BMC transport surface: firmware upload to the BMC
via SCP, flash and wait by `bmc_type` (e2000/ast2500), DUT power control
(`obmcutil`/`ipmitool`), SOL-over-SSH console login and readiness, safe
shutdown, and release reporting. It is a downstream contract, not a global
router. Test-file transfer uses the DUT network endpoint through the unified
adapter; it does not use the BMC management filesystem.

Firmware and the flash script are uploaded to the BMC's `/tmp` directory
(tmpfs), never to `~/fw-test/files`. The BMC root filesystem is a read-only
squashfs plus a small (~8MB) cow overlay and cannot hold a multi-MB firmware
image; `/tmp` is the writable tmpfs mount with enough space.

## Artifact Inputs

- Confirmed workflow route from `firmware-test-orchestrator`.
- Task card or runtime config with Board Farm-derived control binding `bmc`.
- Allocation-derived `endpoints.bmc` and `endpoints.dut`, with independent
  `credential_ref` values for BMC management/SOL and DUT SSH/SCP.
- Firmware path from confirmed artifacts.
- `bmc_type` limited to `e2000` or `ast2500`.

## Hard Safety Gates

- Run safe poweroff before flash and before resource release.
- Use SOL-over-SSH (`serial_over_ssh_port`) for DUT console read/write.
- Use the BMC management SSH channel only for power and flash commands.
- Require serial login/readiness success before workload execution.
- Consume control binding and endpoints from allocation/runtime config only.
- Enforce no fallback between BMC and Raspberry Pi.
- Fail closed when real host/credentials are not injected by the runtime resolver.
- Preserve safe shutdown and release evidence before Board Farm release.

## Forbidden Actions

- Do not use DUT SSH/SCP for power control or flashing; it is allowed only for
  adapter-owned test bundle and result transfer.
- Do not translate standalone DUT shutdown directly to `obmcutil chassisoff`.
- Do not invent real BMC host/IP, username, password, or tokens.
- Do not fallback from BMC to Raspberry Pi during one task execution.

## Verification

Run contract checks with:

```bash
rg -n "SOL-over-SSH|safe poweroff|flash and wait|no fallback|control binding|bmc_type|e2000|ast2500" .claude/skills/bmc-firmware-test
test -x scripts/bmc-common.sh
test -x scripts/bmc-flash-and-wait.sh
test -x scripts/bmc-safe-poweroff-dut.sh
```

## References

- `references/artifact-contract.md`
- `references/readiness-and-release-boundaries.md`
