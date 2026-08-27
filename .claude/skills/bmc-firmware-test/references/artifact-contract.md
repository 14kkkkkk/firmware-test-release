# BMC Artifact Contract

This reference describes BMC artifact fields for the Phase 4B transport
contract. JSON snippets here are documentation examples only. Formal routing
fixture evidence lives under `fixtures/firmware-test/`.

## Control Binding

BMC artifacts consume a Board Farm-derived control binding value. The current
JSON artifact still uses the historical `selected-transport` schema name:

```json
{
  "schema_version": 1,
  "source": "board-farm-allocation",
  "logical_board": "board-a",
  "task_id": "task-01",
  "transport_type": "bmc",
  "allocation_id": "allocation-ref",
  "endpoints": {
    "bmc": {
      "place_name": "d3000-bmc-01",
      "bmc_type": "e2000",
      "bmc_host_ref": "board-farm:bmc-host:d3000-bmc-01",
      "ssh_port": 22022,
      "serial_over_ssh_port": 2200,
      "credential_ref": "board-farm:credential:d3000-bmc-01",
      "power_on_command_ref": "bmc-command:power-on",
      "power_off_command_ref": "bmc-command:power-off",
      "power_status_command_ref": "bmc-command:power-status",
      "safe_shutdown_policy_ref": "bmc-policy:safe-shutdown-v1",
      "flash_script_ref": "bmc-flash-script:e2000",
      "log_output_ref": "bmc-log-root:task-01",
      "boot_success_pattern_ref": "board-farm:boot-pattern:d3000-bmc-01",
      "login_ready_pattern_ref": "board-farm:login-pattern:d3000-bmc-01",
      "firmware_upload_dir_ref": "board-farm:upload-dir:d3000-bmc-01",
      "scp_upload_ref": "board-farm:scp-upload:d3000-bmc-01"
    },
    "dut": {
      "host_ref": "board-farm:dut-host:d3000-bmc-01",
      "ssh_port": 22,
      "credential_ref": "board-farm:credential:d3000-dut-01"
    }
  }
}
```

`bmc_type` is limited to `e2000|ast2500`. `flash_script_ref` is a repo-legal
ref in the form `bmc-flash-script:<bmc_type>`; it must not point into
`.claude/skills/bmc-firmware-test/scripts/`. Both supported types share one
repo-level flash script asset under `scripts/`:

- `bmc-flash-script:e2000` and `bmc-flash-script:ast2500` → `scripts/e2k-flash-bios.sh`
  (`bmc-flash-and-wait.sh` uploads the script to the BMC upload dir before
  invoking it with the firmware basename). Unsupported refs fail closed.

The flash script files are committed only when real BMC flash verification
begins.

## Release Request

BMC release requests use the common release-request artifact. Released
`forced_poweroff_success` is allowed only when all accepted conditions hold:

- the historical `selected_transport` value is `bmc`;
- `safe_shutdown.status` is `forced_poweroff_success`;
- `safe_shutdown.accepted_by_policy` is JSON boolean `true`;
- `safe_shutdown.policy_ref` is a non-empty string;
- `cleanup.status` is `success`.

Ordinary `safe_shutdown.status == "success"` plus cleanup success remains a
valid release path without policy evidence. Raspberry Pi must not release
through `forced_poweroff_success`.

## Credential Boundary

Planning artifacts remain credential-free. `credential_ref`, `bmc_host_ref`,
and allocation-derived runtime refs are resolved by runtime configuration.
The BMC and DUT `credential_ref` values must be different. Reserve/runtime
resolution injects BMC `host/username/password` for management and SOL, and DUT
`host/username/password` for SSH/SCP. Real passwords must never enter planning
artifacts or ordinary logs. External BMC
repository content is not a current `6.3` or `6.4` input, dependency, or setup
step.
