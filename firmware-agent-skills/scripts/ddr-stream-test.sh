#!/usr/bin/env bash
#
# DDR stream-test orchestrator (OpenSpec 7.3 follow-up, decision D1).
#
# Sole caller of the four 7.3 segments. Restores the archive monolith's
# in-process guarantees as explicit caller contracts:
#   - KI-1: result paths come from payload/runtime.env (single source), and
#     REMOTE_EXIT propagates across the process boundary (remote-exec exit N
#     => fetch/parse still run with REMOTE_EXIT=N, then orchestrator exits N).
#   - KI-2: PYTHON_BIN (resolved by common.sh) is exported for the T2.2
#     parse-summary change; current parse-summary still owns its invocation.
#   - KI-3: outputs are forced under project tmp/ / ret/; paths outside
#     these runtime roots (including escaping symlinks) are refused, without
#     requiring Git metadata.
#   - KI-4: DUT transport/session is delegated to dut-control adapters; this
#     orchestrator only wires the test segments and never selects a transport.
#
# Usage: ddr-stream-test.sh <node_topology.json> <rounds_spec.json> <config_file>
#
# Contract authority: docs/maintenance/skill-system-detailed-design.md §4 and
# D1-PLAN T1.1 (docs/maintenance/phase5-7-3-followup-decisions.md). Archive is
# a behavior reference, not a binding contract.
#
# Red lines: the four segments' verbatim Python heredocs are untouched; the
# procedure owns no lifecycle or transport/session implementation. BMC remains
# capability-gated until its DUT session readiness is implemented.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Segment directory: defaults to $SCRIPT_DIR (the four 7.3 segments live
# alongside this orchestrator). Overridable via DDR_SEGMENT_DIR for tests so
# the linear-flow contract can be exercised against fake segments without
# depending on segment-internal business correctness (which is the segments'
# own contract suites' job). Production callers never set this.
SEGMENT_DIR="${DDR_SEGMENT_DIR:-$SCRIPT_DIR}"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"

# --- positional inputs -------------------------------------------------------
NODE_TOPOLOGY="${1:-}"
ROUNDS_SPEC="${2:-}"
CONFIG_FILE="${3:-}"

if [[ -z "$NODE_TOPOLOGY" || -z "$ROUNDS_SPEC" || -z "$CONFIG_FILE" ]]; then
    echo "用法: $0 <node_topology.json> <rounds_spec.json> <config_file>" >&2
    exit 1
fi
for f in "$NODE_TOPOLOGY" "$ROUNDS_SPEC" "$CONFIG_FILE"; do
    if [[ ! -f "$f" ]]; then
        echo "错误: 输入文件不存在: $f" >&2
        exit 1
    fi
done

# --- KI-3: force WORKDIR/RESULTS under project tmp/ and ret/ ----------------
# The per-segment default derives WORKDIR_LOCAL from $PAYLOAD_DIR/.., which a
# caller could point at a tracked path. The orchestrator owns the layout and
# forces both under the project's runtime tmp/ (artifacts) and ret/ (results).
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CALLER_ROOT="$PROJECT_ROOT"
WORKDIR_BASE="$CALLER_ROOT/tmp/ddr-stream-results"
RESULTS_PARENT_DIR="$CALLER_ROOT/ret"

# RUN_TS mirrors payload-build L83 so all segments use one run-scoped artifact
# namespace. It is procedure state, not a transport/session concern.
RUN_TS="${RUN_TS:-$(date -u +"%Y%m%d-%H%M%S")-$$-$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
WORKDIR_LOCAL="$WORKDIR_BASE/$RUN_TS"
export RUN_TS WORKDIR_LOCAL RESULTS_PARENT_DIR

# --- KI-3: PAYLOAD_DIR guard (caller may force it via env) ------------------
PAYLOAD_DIR="${PAYLOAD_DIR:-$WORKDIR_LOCAL/payload}"
"$PYTHON_BIN" "$SCRIPT_DIR/lib/runtime_path_guard.py" "$PROJECT_ROOT" "$PAYLOAD_DIR"
"$PYTHON_BIN" "$SCRIPT_DIR/lib/runtime_path_guard.py" "$PROJECT_ROOT" "$WORKDIR_LOCAL"
"$PYTHON_BIN" "$SCRIPT_DIR/lib/runtime_path_guard.py" "$PROJECT_ROOT" "$RESULTS_PARENT_DIR/$RUN_TS"
mkdir -p "$WORKDIR_BASE" "$RESULTS_PARENT_DIR"
export PAYLOAD_DIR

# KI-2: common.sh resolves PYTHON_BIN here; export it so T2.2 can switch
# parse-summary from bare python3 to the inherited interpreter without changing
# the orchestrator contract again.
export PYTHON_BIN

# Optional lightweight procedure package gate. Test skills may provide only
# their test-owned procedure contract; lifecycle fields remain owned upstream.
validate_test_procedure_package_if_set

require_common_lifecycle_for_hardware_config() {
    if [[ "${FIRMWARE_TEST_LIFECYCLE_OWNED:-}" == "1" ]]; then
        return 0
    fi
    local hardware_anchor
    hardware_anchor="$(load_first_config_value \
        "$CONFIG_FILE" \
        "BOARD_FARM_RESERVATION_TOKEN" \
        "board_farm_reservation_token" \
        "reservation_token" \
        "token" \
        "_reservation_token" 2>/dev/null || true)"
    if [[ -z "$hardware_anchor" ]]; then
        return 0
    fi

    cat >&2 <<'EOF'
错误: 真实硬件 DDR 测试必须通过 scripts/firmware-test-task.sh 进入统一生命周期。
要求流程: 按计划选择 prepare 或 power-on/login -> test -> safe poweroff -> release

示例:
  bash scripts/firmware-test-task.sh \
    [--firmware <firmware.bin>] \
    --config <place.json> \
    -- bash scripts/ddr-stream-test.sh <node_topology.json> <rounds_spec.json> <place.json>

测试 procedure 不提供独立硬件生命周期；请通过 firmware-test-task.sh 运行。
EOF
    return 1
}

# --- linear flow: payload-build -> remote-exec -> result-fetch -> parse -----
# Segments are invoked via `bash` (not direct exec) so they need no executable
# bit — matches the 7.3 split-contract test convention (run_bash uses bash).
require_common_lifecycle_for_hardware_config

# Step 1: build the payload bundle (writes PAYLOAD_DIR/runtime.env).
bash "$SEGMENT_DIR/ddr-payload-build.sh" "$NODE_TOPOLOGY" "$ROUNDS_SPEC" "$CONFIG_FILE" "$PAYLOAD_DIR"

# Step 2: run on the DUT through the public controller boundary. Propagate
# REMOTE_EXIT, but continue fetch/parse like the archive monolith so failed
# remote runs still produce available artifacts and the final exit preserves
# the remote status.
REMOTE_EXIT=0
bash "$SEGMENT_DIR/ddr-remote-exec.sh" "$PAYLOAD_DIR" "$CONFIG_FILE" || REMOTE_EXIT=$?
export REMOTE_EXIT

# Source the bundle as the single source of truth for result paths (KI-1).
# D1: result-fetch now reads REMOTE_PAYLOAD_DIR / RESULTS_DIR_NAME / FETCH_ROOT
# from runtime.env itself, so the orchestrator passes only PAYLOAD_DIR (the
# atomic contract change of D1-PLAN D). FETCH_ROOT here is the bundle's value
# (payload-build writes $WORKDIR_LOCAL/fetch), used for the parse call below.
# HIGH1 (D3): runtime.env is unauthenticated — use the safe whitelist parser,
# never `source` (which would shell-interpret the bundle).
load_runtime_env_safe "$PAYLOAD_DIR/runtime.env"
RESULTS_DIR_NAME="${RESULTS_DIR_NAME:-results}"
FETCH_ROOT="${FETCH_ROOT:-$WORKDIR_LOCAL/fetch}"

# Step 3: fetch results + clean the remote bundle (D1: <payload_dir> <config>).
bash "$SEGMENT_DIR/ddr-result-fetch.sh" "$PAYLOAD_DIR" "$CONFIG_FILE"

# Step 4: parse fetched logs into metrics/summary/charts + print summary.
PARSE_EXIT=0
bash "$SEGMENT_DIR/ddr-parse-summary.sh" "$FETCH_ROOT/$RESULTS_DIR_NAME" "$WORKDIR_LOCAL" || PARSE_EXIT=$?

# Step 5: publish run-scoped results to the ret/ results directory (KI-3
# RESULTS_PARENT_DIR). The parse step writes into WORKDIR_LOCAL; copy the
# generated artifacts so the contract location ret/<TS>/ is populated.
RESULTS_DIR_LOCAL="$RESULTS_PARENT_DIR/$RUN_TS"
mkdir -p "$RESULTS_DIR_LOCAL"
if [[ -d "$WORKDIR_LOCAL" ]]; then
    cp -f "$WORKDIR_LOCAL"/*.json "$WORKDIR_LOCAL"/*.html "$WORKDIR_LOCAL"/*.md \
        "$RESULTS_DIR_LOCAL/" 2>/dev/null || true
    if [[ -d "$WORKDIR_LOCAL/fetch" ]]; then
        cp -rf "$WORKDIR_LOCAL/fetch"/* "$RESULTS_DIR_LOCAL/" 2>/dev/null || true
    fi
fi
echo "[Result] 结果已发布到: $RESULTS_DIR_LOCAL"

if [[ "$REMOTE_EXIT" -ne 0 ]]; then
    exit "$REMOTE_EXIT"
fi
exit "$PARSE_EXIT"
