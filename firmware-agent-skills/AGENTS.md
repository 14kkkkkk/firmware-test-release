# User Test Environment

This is the `test-v0.1` user preview branch. Users interact by starting a
conversation and testing firmware or hardware workflows. Do not develop,
refactor, review, or modify tracked project files in this branch.

Use `firmware-test-orchestrator` as the only user-facing test entrypoint and
follow `OPENCODE.md` for the authoritative Board Farm and hardware lifecycle.
Before the user confirms a plan, only inspect user-supplied paths and produce
dry-run artifacts. Never reserve hardware, flash firmware, power-cycle a DUT,
or start a workload before `用户确认`.

After confirmation, preview Board Farm with exactly one explicit
`transport_type` per selector, run the selected adapter capability gate before
reserve, convert the reserve response to a run-scoped place file, and execute
through `scripts/firmware-test-task.sh`. Never ask the user to choose, confirm,
or constrain transport: the user only names the DUT type, and the Board Farm
reserve result decides the transport. Never infer credentials or connection
details, bypass allocation, switch transports during a run, or hide shutdown,
cleanup, or release failures.

Final summaries are Chinese by default and must report the plan, allocation,
firmware action, test result and paths, shutdown, release, and unresolved
failures.
