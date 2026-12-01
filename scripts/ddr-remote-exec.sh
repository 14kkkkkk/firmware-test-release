#!/bin/bash
# Segment 2 of the DDR stream split.
# Test-specific code owns the bundle and command; dut-control owns transport.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/common.sh"

PAYLOAD_DIR="${1:-}"
CONFIG_FILE="${2:-}"
if [[ -z "$PAYLOAD_DIR" || -z "$CONFIG_FILE" ]]; then
    echo "用法: $0 <payload_dir> <config_file>" >&2
    exit 1
fi

DUT_CONTROL_SCRIPT="${DDR_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"
load_runtime_env_safe "$PAYLOAD_DIR/runtime.env"
: "${REMOTE_PAYLOAD_DIR:?runtime.env missing REMOTE_PAYLOAD_DIR}"
: "${RESULTS_DIR_NAME:?runtime.env missing RESULTS_DIR_NAME}"
WORKDIR_REMOTE="${REMOTE_WORKDIR:-}"

# These values are embedded in adapter commands. Reject shell metadata before
# the request crosses the public DUT boundary.
assert_no_shell_meta "$REMOTE_PAYLOAD_DIR" "REMOTE_PAYLOAD_DIR"
assert_no_shell_meta "$WORKDIR_REMOTE" "WORKDIR_REMOTE"

echo ""
echo "[Step 1] 清理并创建远端工作目录..."
"$DUT_CONTROL_SCRIPT" --config "$CONFIG_FILE" exec --privileged \
    --command "rm -rf \"$REMOTE_PAYLOAD_DIR\" && mkdir -p \"$WORKDIR_REMOTE\" && chown \"\${SUDO_USER:-root}\" \"$WORKDIR_REMOTE\""

echo ""
echo "[Step 2] 拷贝执行 bundle 到服务器..."
"$DUT_CONTROL_SCRIPT" --config "$CONFIG_FILE" push \
    --source "$PAYLOAD_DIR" --target "$WORKDIR_REMOTE/"

echo ""
echo "[Step 3] 执行远端测试调度..."
REMOTE_CMD="cd \"$REMOTE_PAYLOAD_DIR\" && ./run-ddr-stream.sh"
REMOTE_EXIT=0
if "$DUT_CONTROL_SCRIPT" --config "$CONFIG_FILE" exec --privileged --command "$REMOTE_CMD"; then
    :
else
    REMOTE_EXIT=$?
fi

exit "$REMOTE_EXIT"
