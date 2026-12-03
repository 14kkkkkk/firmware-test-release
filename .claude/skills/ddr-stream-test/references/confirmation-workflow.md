# Confirmation Workflow

Claude Code must ask the user to confirm the following before running any DDR stream benchmark.

## Skill/Script Defect Stop Rule

- This workflow is for validating the DDR skill/script contract first and running DDR second.
- If a skill contract defect, repository script defect, missing mandatory precondition, or need for an ad-hoc model-authored helper script appears during execution, stop DDR execution immediately.
- Add or update the regression test first, then fix the skill or repository script first.
- Resume flashing or DDR benchmarking only after the repaired contract has passed verification.

## Planning Stage

### Pre-check

If the current task card already has a `rounds_spec.json` but no sibling `approved.json` marker, default to rebuilding the plan from fresh planning inputs.
Only reuse that file when the user explicitly asks to keep it as the current plan.

If the current task already has `node_topology.json` and `rounds_spec.json` paths, run `scripts/ddr-task-preflight.sh <node_topology.json> <rounds_spec.json> [task_card.json]` and show the report before continuing.
Do not treat the current task card's `rounds_spec.json` as a pre-test deletion target when a sibling `approved.json` marker is present; that case is handled by the task artifact preflight step below.

### Configuration Summary

- Do not collect machine credentials during planning, generate a concrete connection summary, or read local config files to confirm IPs, usernames, or passwords.
- Machine credentials for single-task, v1 multi-task, and v2 multi-task come from Board Farm allocation after planning and preflight pass.
- After Board Farm allocation completes, Claude Code may run `scripts/read-runtime-config.sh` against the allocated runtime config to show a structured connection summary before execution.
- Keep the post-allocation connection summary separate from the plan summary. Do not mix test-mode wording into the connection summary itself.
- During planning, Claude Code should present a plan summary only. The first line of that plan summary must state the current test mode:
  - `single-task` for the single-task path
  - `single_machine_sequential` when the approved task list targets one machine sequentially
  - `multi_machine_parallel` when the approved v2 task list uses logical board queues

### Node JSON Validation

- If the user did not provide a node topology path, ask for it explicitly.
- If the user already provided a node topology path in the first message, do not ask again; run `scripts/parse-node-topology.sh <node_topology.json>` directly.
- Only after the normalized node JSON summary is shown to the user should Claude Code ask for the full DDR planning inputs for the current task card.
- The runtime runner `scripts/ddr-stream-test.sh` must refuse to start unless the node topology file is present and valid for the current task card.

### Multi-task Framing

If the user requests multiple DDR tasks:

- First ask for the total `task_count` before collecting task-specific planning fields.
- After `task_count` is confirmed, ask for `single_machine_sequential` or task-list v2 `multi_machine_parallel`.
- Execute task cards sequentially in v1 `single_machine_sequential` mode.
- `single_machine_sequential` reserves one Raspberry Pi place through Board Farm after all task plans and preflight checks pass; task cards do not bind concrete endpoints during planning.
- In task-list v2 `multi_machine_parallel`, plan with logical board IDs and user-provided Board Farm tags rather than concrete IP addresses.
- Task-list v2 task cards must not contain non-empty `machine_credentials` or task-level `resource_requirements`; concrete Raspberry Pi/DUT connection details come only from Board Farm allocation output, and resource requirements come from task-list `logical_boards`.
- The user must approve which Board Farm tags belong to each logical board ID before any resource allocation, for example `board-A tags: d3000, raspberry_pi`.
- A task-list v2 logical board must use either `board_farm_tags` or legacy `resource_requirements`, not both.
- The user must approve which tasks belong to each logical board ID before any resource allocation, for example `board-A: task-01 -> task-03` and `board-B: task-02`.
- The user must approve the allocation policy during planning: wait timeout, fail-fast behavior, and whether post-allocation human confirmation is required.
- Parallelism is derived from the number of logical boards; do not ask the user for `max_parallelism`.
- Default `require_allocation_confirmation` is false. If Board Farm allocation completes hours later, scripts should validate the allocation against the approved policy and continue without waking the user for another confirmation.
- If `require_allocation_confirmation=true`, the script stops after writing the allocation output, releases the just-reserved Board Farm resources, and exits before execution. Review the allocation output, then rerun with `require_allocation_confirmation=false` to execute.
- `wait_timeout_seconds` is enforced by `python3 scripts/board-farm-mcp.py reserve`; the local allocation adapter records the approved policy while binding returned place data to logical boards.
- Board Farm allocation must happen only after every task card, `rounds_spec.json`, approval marker, and task preflight check has passed.
- Create one task card per DDR task.
- Start detailed planning from `task-01` and continue in order (`task-02`, ..., `task-<NN>`); do not skip ahead.
- For v1 task lists, collect only planning fields before allocation; do not collect concrete machine credentials or generate task-scoped connection summaries during planning.
- For v2 task lists, collect/confirm the logical board ID and Board Farm tags first; concrete machine credentials are not available until Board Farm allocation after plan preflight.
- For each task card, collect the following information before moving to the next task card:
  - **Transport**: never collected or confirmed from the user; decided entirely by the Board Farm preview/reserve result
  - **v1 runtime binding**: no additional connection fields; the single allocated Board Farm place supplies Raspberry Pi and D3000 test-board/server connection details after planning
  - **Logical board assignment for v2 task lists**: `logical_board` plus optional repeated `board_farm_tags` matching the task list
  - **Firmware decision**: whether this task needs a firmware flash; if yes, firmware image path/version
  - **Node topology**: path to the node topology JSON file for this task
  - **DDR stream planning inputs** described below
- Persist each task card to `.omx/ddr-stream/tasks/task-<NN>/task-card.json` so earlier task cards are not overwritten and planning artifacts stay in ignored runtime state.
- If a task card path is inside the repository, it must stay under `.omx/ddr-stream/tasks/`.
- Show the full task list to the user for approval before any firmware flashing starts.
- Preserve the existing single-task flow unchanged when the user requests only one DDR task.
- Once the mode is known, every plan summary should restate it explicitly so the user can tell whether the current work is single-task, single-machine sequential, or multi-machine parallel.
- If the user provides complete multi-task input in one message (including `task_count`, mode, and per-task fields), generate a full draft first, but still confirm tasks sequentially from `task-01`.

### Planning Inputs

Use the structure below after the node JSON summary is shown for the current task card.
Do not present the plan intake as menu options.
Do not require the user to fill a template or remember the whole schema.
Start with a natural-language explanation of the parameter areas that still need to be confirmed, then ask the user to describe the intended DDR test in normal language.
Infer a draft structured plan from the user's reply, then confirm that inferred plan sequentially.

Preferred interaction shape:
1. validate config summary and node JSON
2. explain in natural language which parameter areas still need to be pinned down
3. ask the user to describe the intended test in normal language
4. infer a draft structured plan from that reply
5. present the inferred parameters back to the user in a concise reviewable form
6. confirm the inferred parameters sequentially, correcting only the fields the user changes
7. only ask narrow follow-ups for fields that are still missing, contradictory, or invalid

Single-task one-shot compatibility:
- Enable one-shot fast path only if the first user message already contains:
  - an explicit node topology JSON path
  - explicit firmware intent (`needs flash` yes/no) and firmware image path when flash is required
  - an explicit round organization source (`rounds[]` or `affinity_list` or progressive steps)
  - an explicit metric set (used for `rounds_spec.metrics`)
  - chart intent (`x_axis` and `y_metric`, with `y_metric` aligned to the metric set)
- The authoritative rule source for this gate is `doc/FAST_PATH_RULES.md`.
- In this one-shot fast path, request one explicit approval confirmation for the draft plan instead of forcing a full section-by-section interview.
- If the user confirms, continue directly with rounds spec generation and execution preparation.
- If the user edits any fields, remain in planning mode and regenerate the draft based on the latest user input.

Multi-task one-shot compatibility:
- Enable one-shot draft generation only when the same input contains:
  - explicit `task_count`
  - explicit execution mode (`single_machine_sequential` or `multi_machine_parallel`)
  - complete required fields for each task card
- In this case, generate a full multi-task draft, then run task-by-task confirmation in strict order (`task-01` to `task-<NN>`).
- Do not skip per-task confirmation even when the initial input is complete.
- If one task is incomplete or contradictory, stop at that task and request correction before continuing.

#### Round Organization

The inferred plan should include round organization fields that cover:
- test goal and expected coverage scope (after config + node JSON pre-check)
- how many rounds to run
- which nodes belong to each round

Do not provide menu presets here. Instead, require the user to provide either:
- explicit `rounds[]` entries, one per round
- or a semicolon-separated `affinity_list` that will be expanded into rounds
- In `affinity_list` mode, the current runner derives `omp_num_threads` from the CPU count of each affinity set
- If the user needs custom thread counts, explicit round names, or any per-round behavior outside that derivation, require explicit `rounds[]` entries instead of `affinity_list`

The following examples may be shown only as examples, not as selectable menu items:
- 单 NUMA 节点内扩展：`0;0-7;0-7,16-23;0-7,16-23,32-35`
- 多 NUMA 节点组合：`0-7,16-23,32-35;0-7,16-23,32-35,8-15,24-31,44-47`
- 全系统扩展：由用户直接给出完整 affinity 序列

其中 `affinity` 必须是规范 CPU-set 字符串：按 CPU 编号升序排列，合并相邻 CPU 为区间，用逗号分隔，不能重复、重叠或乱序；非规范但语义等价的写法可能会被拒绝。
同一条规范也适用于 `scripts/ddr-stream-test.sh` 里的每个 `round.affinity`。
If a round command is supplied, it must exactly match the command derived from `affinity` and `omp_num_threads`.
不同 node 的 `affinity` 也不能重叠，否则脚本会拒绝。

#### Log Extraction Rules

**Metrics selection constrains the chart Y axis.** The runner extracts every selected metric into `metrics.json`, and the chart plots the single metric named by `chart.y_metric`.

Do not present metric selection as a menu. Infer the intended metric list from the user's natural-language description, then confirm it.

The common stream metrics below may be shown as examples only:
- `Copy`
- `Scale`
- `Add`
- `Triad`

For each inferred metric, the draft plan should define:
- the keyword to search for
- whether the useful value is before or after the keyword
- whether the value uses token offset (`method: offset`) or regex capture (`method: regex`)
- the expected unit

#### Chart Method

The draft plan should define:
- what the x axis represents
- what the y axis represents

Do not present chart settings as a menu. Infer likely chart settings from the user's description, then confirm them:
- `chart.x_axis` as either `OMP_NUM_THREADS` or `GOMP_CPU_AFFINITY`
- `chart.y_metric` as one of the metric names already declared in the metrics list

The final chart must also follow these rules:
- each benchmark command becomes one point on the line chart
- the x axis must be either `GOMP_CPU_AFFINITY` or `OMP_NUM_THREADS`
- the user chooses which of those two values is used for the x axis
- each benchmark command remains one chart point; the runner does not collapse commands
- each point must display a numeric label for that point's y-axis value (data label on point)

#### Background Execution

Do not ask this as a menu. Infer the most likely `background.mode` from the user's description, then confirm it:
- `all`
- `foreground`
- `none`
- `mixed`

If `background.mode` is `mixed`, the confirmed plan must contain explicit per-round `background` values so execution does not reopen the question later.

### Generate And Approve `rounds_spec.json`

After collecting all planning inputs for the current task card, Claude Code should call `scripts/write-rounds-spec.sh` to generate the final `rounds_spec.json`.
Do not hand-author the final JSON when the fixed writer can express the confirmed plan.

After generation:

- **Single-task mode**: write `rounds_spec.json` to `.claude/skills/ddr-stream-test/references/rounds_spec.json`
- **Multi-task mode**: write that task card's `rounds_spec.json` to `.omx/ddr-stream/tasks/task-<NN>/rounds_spec.json`
- Treat `rounds-spec.example.json` as a human reference and sample output, not as a reminder to hand-craft the final JSON
- Show the generated file content for user review as part of the task card
- In multi-task mode, do not proceed to execution for any task card until the full task list has been approved
- In single-task mode, the full task list is the single task card, so approval of that card is enough to proceed
- After the current task card's `rounds_spec.json` is approved, write a sibling `approved.json` marker with `scripts/write-rounds-approval.sh <rounds_spec.json> --confirm <token>`
- In the single-task one-shot fast path, once the user gives explicit approval, generate and approve `rounds_spec.json` immediately; do not reopen already confirmed planning fields.

This file must be generated **before** any firmware flashing starts for that task card. The runner `scripts/ddr-stream-test.sh` requires both `<node_topology.json>` and `<rounds_spec.json>` as arguments, so both files must exist and be validated before execution.

### Task Artifact Preflight

Before execution starts, Claude Code should run:

```bash
scripts/ddr-task-preflight.sh <node_topology.json> <rounds_spec.json> [task_card.json]
```

- Show the preflight report to the user.
- If cleanup candidates are reported, do not present a keep/delete menu. Resolve cleanup before this task starts, or stop and tell the user which artifacts must be handled first.
- Treat the current task card's `rounds_spec.json` as a required dependency when a sibling `approved.json` marker is present; without that marker, it should be treated as an unapproved planning artifact.
- In multi-task mode, `scripts/ddr-stream-multi-task.sh` enforces this check automatically and stops when cleanup candidates exist unless `ALLOW_STALE_TASK_ARTIFACTS=1` is explicitly set.

## Execution Stage

### Flash, Boot, And Run

- If the approved DDR work plan includes a firmware update, keep the workflow owned by `ddr-stream-test` and hand off Raspberry Pi transport actions to `.claude/skills/raspberry-pi-firmware-test/SKILL.md` after the plan is confirmed.
- Use `scripts/raspi-flash-and-wait.sh` when the goal is to scp firmware to the Raspberry Pi, safely shut down the DUT through Raspberry Pi pyserial with Raspberry Pi `boff` fallback only after repeated serial no-response probes, run `flash xxx.bin`, run `source /etc/bash.bashrc && bon`, and wait for `ft login:` / `Welcome` through pyserial before running DDR tests.
- If post-login commands are needed on the test board, first complete readiness with `scripts/raspi-flash-and-wait.sh`, then run the commands explicitly with `scripts/ssh-server.sh <server_ip> <command>`.
- After the server is ready for the current task card, run `scripts/ddr-stream-test.sh <node_topology.json> <rounds_spec.json>` to launch the benchmark and collect results using that task card's artifacts.
- Before launching any DDR round, the runner must obtain root privileges directly, through password-based `sudo -S`, or through passwordless `sudo su`, then run:
  - `echo madvise > /sys/kernel/mm/transparent_hugepage/enabled`
  - `echo madvise > /sys/kernel/mm/transparent_hugepage/defrag`
- This transparent hugepage setup is mandatory. If root escalation or either command fails, stop before `stream-test.elf` starts and report the setup failure.
- In `single_machine_sequential` mode, execute the approved task list with `scripts/ddr-stream-multi-task.sh <task_list.json>`.
- In `multi_machine_parallel` mode, execute the approved task list with `scripts/ddr-stream-multi-task-watch.sh <task_list.json>` so per-board release requests are consumed during the run.
- In multi-task mode, use `scripts/ddr-stream-multi-task.sh --dry-run <task_list.json>` when only validation/preflight evidence is needed before real execution.
- In task-list v2 `multi_machine_parallel`, the watcher starts `scripts/ddr-stream-multi-task.sh` in the background, then consumes per-board release requests while the orchestrator validates the full plan, allocates logical boards, writes task-scoped runtime configs, and runs one serial task queue per logical board.

### Execution Constraints

- Do not start DDR execution before the flash step and login prompt if the approved plan requires a fresh boot.
- Do not ask the user to restate the plan after flashing unless the topology, firmware, or rounds spec changed.
- Do not ask the user to choose metrics, x-axis, y-axis, round shape, or background mode during execution. Those belong only to the planning stage.
- In the single-task one-shot fast path, confirmation should transition directly into execution prep (`write-rounds-spec` -> `write-rounds-approval` -> preflight) without additional planning prompts.
- In v1 multi-task mode, execute the approved task cards in order; do not start the next task card until the current one has finished.
- In v2 `multi_machine_parallel`, do not start per-board queues until every task plan passes preflight and every required logical board is allocated.

### Completion And Outputs

- A task card is "finished" when:
  - DDR benchmark completed successfully
  - Results pulled back to `ret/<TS>/`
  - `metrics.json` and `summary.json` generated
  - Optional: `tmp/` cleanup completed
- Only after these steps are verified, proceed to the next task card.

**Project root structure:**
- `tmp/` - Temporary workspace for payload/fetch artifacts (deleted after test)
- `ret/` - Final results parent directory

**Local results (ret/${TS}/):**
- `ret/${TS}/metrics.json` - Extracted metric values
- `ret/${TS}/summary.json` - Test summary with observations
- `ret/${TS}/chart.vega-lite.md` - Vega-Lite spec (Markdown)
- `ret/${TS}/chart.html` - Browser-ready HTML chart (loads Vega assets from CDN)

### Post-test Cleanup

**Step A: Delete temporary files**
```bash
rm -rf tmp/
```
Removes the runner scratch workspace so stale payload/fetch artifacts do not leak into the next run.

**Step B: Preserve plan and runtime artifacts by default**

- Do not introduce an execution-tail cleanup menu for `rounds_spec.json`, task cards, manifests, or generated runtime config files.
- Keep these files by default for traceability and reruns unless the user explicitly requests a separate cleanup action outside the test execution flow.
- In multi-task mode, this default retention also applies to `.omx/ddr-stream/task-runs/run-<TS>/task-<NN>/config.json`, `.omx/ddr-stream/task-runs/run-<TS>/task-<NN>/preflight.json`, task cards, and the run manifest.
