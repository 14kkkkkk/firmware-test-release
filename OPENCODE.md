# OpenCode Board Farm Test Guide

This repository uses OpenCode as the conversation entrypoint and
`scripts/firmware-test-task.sh` as the real hardware lifecycle owner. It does
not run Harness.

## New Conversation Full Test Flow

### Runtime Planning Fast Path

For a complete single-board request, finish planning in one model planning turn:

1. Load `firmware-test-orchestrator` and the selected test procedure skill.
2. Inspect only paths supplied by the user and run deterministic local
   validation when required.
3. Return the test plan and command summary for `用户确认`.

Before confirmation, only inspect local files and generate dry-run artifacts.
Do not read maintenance plans, OpenSpec history, the skill registry, archive
contracts, or unrelated transport skills. Do not touch Board Farm or hardware.

The project `permission.skill` allowlist restricts which discovered skills may
be invoked. OpenCode may still list skills installed outside this repository;
the allowlist is an invocation boundary, not a discovery filter.

After `用户确认`, continue in this order.

### 1. Board Farm Preview

Build selectors only from the current confirmed request. Every selector must
contain exactly one explicit `transport_type`. If the user did not name a
transport, run Board Farm preview separately for `raspberry_pi` and `bmc`
(never ask the user to choose or confirm transport):

```bash
python3 scripts/board-farm-mcp.py preview \
  --selector-json '{"transport_type":"raspberry_pi","board":"<board>"}'
python3 scripts/board-farm-mcp.py preview \
  --selector-json '{"transport_type":"bmc","board":"<board>"}'
```

Adopt an available result. The user only specifies the DUT type; the Board Farm
reserve result's `transport_type` is authoritative. Do not infer transport from
conversation history, an archived inventory, a profile, a place name, or an
example, and do not ask the user to confirm or constrain it.

### 2. Capability Gate

Before Board Farm reserve, compare every required workflow action with the
previewed adapter. The runtime capability gate is authoritative: idle means
available, not executable. Exit `64` blocks that candidate before allocation;
an adapter that implements the complete action set may proceed. Do not encode a
permanent Raspberry Pi or BMC block in documentation.

DDR requires its planned lifecycle action plus `exec`, `push`, and `pull`.

### 3. Board Farm Reserve And Place File

Use the exact selector that passed preview and capability checks:

```bash
python3 scripts/board-farm-mcp.py reserve \
  --selector-json '{"transport_type":"<transport>","board":"<board>"}' \
  --requester-id '<stable-requester-id>' \
  --wait-timeout-seconds 28800 \
  > <run-dir>/reserve.json
```

Convert the response:

```bash
python3 scripts/write-board-farm-place-file.py \
  <run-dir>/reserve.json <run-dir>/place.json
```

The place file is the only connection source for the confirmed run.
Do not use `BOARD_FARM_PLACE=<place-name>` for real execution; that is a
legacy/offline inventory fallback. `scripts/config.json missing is not a blocker`, and
`inventory placeholders are not a blocker`: connection details come from the
current reserve response.

Credentials returned by Board Farm are consumed verbatim by the runtime. Do
not print them, reinterpret their shape, or request another confirmation.

### 4. Common Hardware Lifecycle

Run every real test through the common runner. With firmware, it performs
`safe poweroff -> flash -> power-on/login -> test -> safe poweroff -> release`.
Without firmware, it starts at `power-on/login`.

```bash
bash scripts/firmware-test-task.sh \
  --firmware <firmware.bin> \
  --config <run-dir>/place.json \
  -- <test-command> [test-args...]
```

For DDR, the test command is:

```bash
TEST_PROCEDURE_PACKAGE=<test-procedure-package.json> \
  bash scripts/firmware-test-task.sh \
    --firmware <firmware.bin> \
    --config <run-dir>/place.json \
    -- bash scripts/ddr-stream-test.sh \
      <node-topology.json> <rounds-spec.json> <run-dir>/place.json
```

The runner sends all DUT actions through `scripts/dut-control.sh`, which binds
exactly one adapter from the place file. Runtime fallback between Raspberry Pi
and BMC is forbidden. A pre-flash safe-poweroff failure blocks flash and test;
shutdown or cleanup failure must remain visible in the final result.

### 5. Progress And Final Summary

Use these run-scoped files instead of scraping private logs:

- `<run-dir>/progress.jsonl`: append-only progress events;
- `<run-dir>/status.json`: current state;
- `<run-dir>/test.log`: test output.

The common runtime supplies two framework-level behaviors for every test
procedure, so skills do not reimplement them:

- **Serial timestamps.** All lifecycle and test-phase serial/output lines are
  prefixed with `[YYYY/MM/DD HH:MM:SS]:` (idempotent; already-stamped lines are
  not re-stamped). Procedures that already timestamp with
  `scripts/serial-timestamp.py` keep working unchanged.
- **Real-time item/round progress.** Procedures sourced through the exported
  `FIRMWARE_TEST_PROGRESS_LIB` can call the generic helpers
  `fwtest_item_start`, `fwtest_item_done`, `fwtest_round_start`, and
  `fwtest_round_done`. Each call writes a JSONL event + status snapshot and
  prints one timestamped line immediately, so progress is visible during the
  run and one report is produced per tested value/item. Non-bash procedures may
  instead print `[FWPROGRESS] {"phase":"...","status":"...","message":"..."}`
  and the runner persists/renders it the same way.

The Final Summary reports plan, allocation, firmware action, test result and
paths, shutdown, release, and every unresolved failure.

### 6. Adding A Test Procedure

Add one package at procedures/<id>/procedure.json and invoke the common runner:

~~~bash
bash scripts/firmware-test-task.sh \
  --config <run-dir>/place.json \
  --procedure procedures/<id>/procedure.json \
  --param NAME=VALUE
~~~

The v2 package declares required capabilities and test-specific steps. Flash,
power-on/login, pre-ready serial interactions, shutdown, release, and evidence
directories are supplied by the common runtime. Procedure packages must not
contain credentials, endpoints, transport-specific commands, or release logic.

For a pushed executable with stdin or a parameter matrix, use the reusable
`procedures/stdin-matrix` package instead of a per-run shell driver:

~~~bash
bash scripts/firmware-test-task.sh \
  --firmware <firmware.bin> \
  --config <run-dir>/place.json \
  --procedure procedures/stdin-matrix/procedure.json \
  --param binary=<local-executable> \
  --param matrix=<matrix.json>
~~~

The package pushes the executable, checks its ELF architecture against the DUT
before execution, runs every matrix case, and writes complete results under
`<workdir>/stdin-matrix`.

## MCP Setup

The project-local `.mcp.json` supplies the Board Farm MCP endpoint. The direct
resource client is `scripts/board-farm-mcp.py` with `preview`, `reserve`,
`status`, and `release` operations. Use its dry-run mode to validate request
shape without connecting:

```bash
python3 scripts/board-farm-mcp.py --dry-run-tool-request preview \
  --selector-json '{"transport_type":"<transport>","board":"<board>"}'
```

## OpenCode Boundaries

- Run local contract tests freely.
- Never mutate hardware before plan confirmation.
- Do not bypass `scripts/board-farm-mcp.py` or the run-scoped place file.
- Do not call procedure scripts directly for real hardware.
- Do not add Harness runner/state commands.
- Keep test procedure skills lifecycle-lightweight.
- Use `scripts/dut-control.sh` for in-test DUT actions.
