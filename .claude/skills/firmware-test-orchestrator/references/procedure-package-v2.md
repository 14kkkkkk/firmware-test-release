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
