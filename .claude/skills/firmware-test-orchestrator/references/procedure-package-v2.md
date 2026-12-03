# Procedure Package v2

Put each independently selectable test in `procedures/<id>/procedure.json`.
The package is intentionally lifecycle-lightweight:

- `requires` declares DUT capabilities such as `firmware.flash`, `os.exec`,
  `file.push`, `file.pull`, `power.reboot.cold`, and `serial.interact`;
- `parameters` declares typed user inputs and defaults;
- `boot_interactions` contains optional expect/send steps executed after power
  on and before the common login readiness check;
- `steps` contains only test-specific actions.

Supported actions are `exec`, `host-exec`, `push`, `pull`, `reboot`,
`serial-interact`, `assert`, `repeat`, and `sleep`. Use `${parameters.name}`
for parameters, `${steps.step-id.stdout}` or another recorded field for prior
step results, `${workdir}` for run-scoped output, `${config}` for the place file,
and `${iteration}` inside `repeat`.

For an executable that needs stdin, CLI arguments, or a Cartesian parameter
matrix, use the reusable `procedures/stdin-matrix` package with a matrix JSON.
It pushes the binary, checks its ELF machine against the DUT `uname -m` before
execution, runs every case, and writes `results.json`, `results.csv`,
`results.md`, and per-case stdout/stderr under `<workdir>/stdin-matrix`. A
matrix JSON may declare `stdin_template`, `args_template`, `order`, `fixed`,
`axes`, `name_template`, `extract_regex`, and `allow_arch_mismatch`, or an
explicit `cases` array. Do not write a per-run shell driver for this workflow.

## Framework-provided progress and timestamps

Do not reimplement these in a procedure; they are supplied for every package by
the common runner:

- **Serial/output timestamps.** The runner prefixes lifecycle and test-phase
  lines with `[YYYY/MM/DD HH:MM:SS]:` (idempotent). A procedure may keep using
  `scripts/serial-timestamp.py`; already-stamped lines are not re-stamped.
- **Real-time item/round progress.** Bash steps may `source
  "$FIRMWARE_TEST_PROGRESS_LIB"` and call `fwtest_item_start`,
  `fwtest_item_done`, `fwtest_round_start`, `fwtest_round_done`. Each call
  persists a `progress.jsonl`/`status.json` event and prints one timestamped
  line immediately, producing one report per tested value/item. Non-bash steps
  may print `[FWPROGRESS] {"phase":"item","status":"fail","message":"..."}` and
  the runner persists/renders it identically.

The package must set `schema_version` to `2` and `lifecycle_contract` to
`external`. It must not contain `flash`, `power_on_login`, `safe_shutdown`,
`cleanup`, `board_farm_release`, transport details, endpoints, credentials, or
machine identity. Validate it offline with:

```bash
python3 scripts/procedure-runner.py validate --package procedures/<id>/procedure.json
python3 scripts/procedure-runner.py catalog
```

Execute only through the common lifecycle runner:

```bash
bash scripts/firmware-test-task.sh --config <place.json> \
  --procedure procedures/<id>/procedure.json --param NAME=VALUE
```
