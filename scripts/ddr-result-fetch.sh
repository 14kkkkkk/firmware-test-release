#!/bin/bash
# Segment 3 of the DDR stream split (OpenSpec 7.3 + follow-up D1).
# Fetches results from the DUT (Step 4) and cleans the remote execution bundle
# (Step 4.5) through dut-control. Pull failure is fatal; cleanup failure is a
# non-fatal warning.
#
# Caller contract — D1 (KI-1 / KI-3):
# Input is <payload_dir> <config_file>. The remote results dir, the local fetch
# root, and the cleanup target are ALL derived from payload/runtime.env
# (single source of truth — the same keys ddr-payload-build.sh writes and the
# orchestrator sources). This removes the 7.3 positional-arg form where a
# caller-supplied <remote_results_dir> made Step 4.5 cleanup rm -rf "." fragile
# when only a basename was passed. cleanup targets REMOTE_PAYLOAD_DIR directly
# (no dirname), so a malformed RESULTS_DIR_NAME can never shrink the rm target.
# PAYLOAD_DIR must land under a gitignored path (KI-3): the same guard the
# orchestrator applies, enforced here so an independently-invoked result-fetch
# cannot leak run-scoped procedure state onto a tracked path.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=scripts/common.sh
source "$SCRIPT_DIR/common.sh"
DUT_CONTROL_SCRIPT="${DDR_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"

PAYLOAD_DIR="${1:-}"
CONFIG_FILE="${2:-}"

if [[ -z "$PAYLOAD_DIR" || -z "$CONFIG_FILE" ]]; then
    echo "用法: $0 <payload_dir> <config_file>" >&2
    echo "       (paths come from <payload_dir>/runtime.env; KI-1 single source)" >&2
    exit 1
fi
if [[ ! -f "$PAYLOAD_DIR/runtime.env" ]]; then
    echo "错误: runtime.env 不存在: $PAYLOAD_DIR/runtime.env (KI-1: 必须由 ddr-payload-build.sh 生成)" >&2
    exit 1
fi

# KI-3: PAYLOAD_DIR must be gitignored so runtime state never lands on a
# tracked path. Mirrors scripts/ddr-stream-test.sh's guard so an
# independently-invoked result-fetch cannot bypass it.
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
if ! git -C "$PROJECT_ROOT" check-ignore "$PAYLOAD_DIR" >/dev/null 2>&1; then
    echo "错误: PAYLOAD_DIR 不在 gitignore 路径下 (KI-3): $PAYLOAD_DIR" >&2
    echo "提示: 让 PAYLOAD_DIR 落在 tmp/ 或 ret/ 等 gitignored 路径下。" >&2
    exit 1
fi

# KI-1 / HIGH1 (D3): runtime.env is an UNAUTHENTICATED file (any process that
# can write the gitignored tmp/ tree can tamper with it). Use the safe whitelist
# parser instead of `source` — never let the bundle be shell-interpreted.
load_runtime_env_safe "$PAYLOAD_DIR/runtime.env"
: "${REMOTE_PAYLOAD_DIR:?runtime.env missing REMOTE_PAYLOAD_DIR}"
: "${RESULTS_DIR_NAME:?runtime.env missing RESULTS_DIR_NAME}"
: "${FETCH_ROOT:?runtime.env missing FETCH_ROOT}"

# HIGH2 (D3): RESULTS_FETCH_DIR feeds `rm -rf` (L61). Validate FETCH_ROOT lands
# under the fixed PROJECT_ROOT/tmp|ret approved roots (NOT the caller's $(pwd),
# which is caller-controllable), and RESULTS_DIR_NAME is a pure basename so the
# rm target cannot escape FETCH_ROOT. Guard order: KI-3 git check-ignore (PAYLOAD)
# already ran above; these target the parsed FETCH_ROOT/RESULTS_DIR_NAME values.
assert_path_under_approved_root "$FETCH_ROOT" "$PROJECT_ROOT/tmp" "$PROJECT_ROOT/ret"
assert_safe_basename "$RESULTS_DIR_NAME" "RESULTS_DIR_NAME"

# D3/R6: REMOTE_PAYLOAD_DIR is interpolated into the L81 remote ssh command
# string `rm -rf "$REMOTE_PAYLOAD_DIR"` -> second-order injection. Reject shell
# metacharacters before reaching L81. (REMOTE_PAYLOAD_DIR is a remote path that
# may contain '/', so no basename check here — shell-meta rejection is the
# defense against the 2nd-order command-string injection.)
assert_no_shell_meta "$REMOTE_PAYLOAD_DIR" "REMOTE_PAYLOAD_DIR"

REMOTE_RESULTS_DIR="$REMOTE_PAYLOAD_DIR/$RESULTS_DIR_NAME"
RESULTS_FETCH_DIR="$FETCH_ROOT/$RESULTS_DIR_NAME"
echo ""
echo "[Step 4] 拉回远端结果..."
mkdir -p "$FETCH_ROOT"
rm -rf "$RESULTS_FETCH_DIR"
if ! "$DUT_CONTROL_SCRIPT" --config "$CONFIG_FILE" pull \
    --source "$REMOTE_RESULTS_DIR" --target "$FETCH_ROOT/"; then
    echo "错误: 拉回结果目录失败" >&2
    exit 1
fi

# Fail closed if the fetched results directory is absent (archive baseline
# Step 4 guard). A scp exit 0 with a missing target indicates a partial fetch
# and must not silently proceed to parse. (Like the archive, this checks
# presence via -d, not non-emptiness.)
if [[ ! -d "$RESULTS_FETCH_DIR" ]]; then
    echo "错误: 未找到结果目录: $RESULTS_FETCH_DIR" >&2
    exit 1
fi

echo ""
echo "[Step 4.5] 清理远端执行 bundle..."
# cleanup target = REMOTE_PAYLOAD_DIR directly (the parent of the results dir),
# sourced from runtime.env — no basename/dirname, so a malformed RESULTS_DIR_NAME
# cannot shrink the rm target to ".".
if ! "$DUT_CONTROL_SCRIPT" --config "$CONFIG_FILE" exec --privileged \
    --command "rm -rf \"$REMOTE_PAYLOAD_DIR\""; then
    echo "警告: 清理远端执行 bundle 失败: $REMOTE_PAYLOAD_DIR" >&2
fi

exit 0
