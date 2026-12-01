---
name: raspberry-pi-firmware-test
description: Downstream Raspberry Pi transport contract for confirmed firmware test artifacts.
---

# Raspberry Pi Firmware Test

## When To Use

Use this downstream contract when `firmware-test-orchestrator` and the runtime
planner provide confirmed artifacts whose Board Farm-derived control binding is
Raspberry Pi.

## Responsibility

`raspberry-pi-firmware-test` owns the Raspberry Pi transport surface: firmware
upload to the Raspberry Pi, flash and wait, pyserial DUT control, serial login,
post-flash readiness, and safe poweroff. It is a downstream contract.

## Artifact Inputs

- Confirmed workflow route from `firmware-test-orchestrator`.
- Task card or runtime config with Board Farm-derived control binding `raspberry_pi`.
- Allocation-derived Raspberry Pi place data.
- Firmware path and optional post-flash helper command from confirmed artifacts.

## Hard Safety Gates

- Use pyserial for DUT control and readiness.
- Run safe poweroff before flash and before resource release.
- Use flash and wait through the Raspberry Pi host.
- Require serial login success before workload execution.
- Enforce no SSH bypass to the DUT before serial readiness.
- Consume control binding from allocation/runtime config.
- Enforce no fallback from Raspberry Pi to any other transport.

## Forbidden Actions

- Do not SCP firmware to the DUT or SSH into the DUT to flash.
- Do not translate standalone DUT shutdown directly to `boff`.
- Do not collect task-level planning fields owned by runtime skills.

## Verification

Run contract checks with:

```bash
rg -n "pyserial|safe poweroff|flash and wait|serial login|no ssh bypass|control binding|no fallback" .claude/skills/raspberry-pi-firmware-test
```
