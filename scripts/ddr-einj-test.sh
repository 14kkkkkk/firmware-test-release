#!/usr/bin/env bash
# EINJ 内存错误注入测试段（测试专有逻辑，生命周期由 firmware-test-task.sh 拥有）。
# 通过 dut-control 的 push/exec 边界推送并执行 ddr-einj.sh，并捕获 dmesg
# 中的 MCE/EDAC 解码输出（card/device/rank/bank_group/bank_address/row/column）。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_FILE="${BOARD_FARM_PLACE_FILE:-${RUNTIME_CONFIG_FILE:-}}"
DUT_CONTROL="${FIRMWARE_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"

if [[ -z "$CONFIG_FILE" || ! -f "$CONFIG_FILE" ]]; then
    echo "错误: 缺少 run-scoped place/runtime config (BOARD_FARM_PLACE_FILE)" >&2
    exit 1
fi

REMOTE_SCRIPT="/tmp/ddr-einj.sh"
EINJ_SRC="$SCRIPT_DIR/../ddr_testfile/ddr-einj.sh"

if [[ ! -f "$EINJ_SRC" ]]; then
    echo "错误: 本地 EINJ 脚本不存在: $EINJ_SRC" >&2
    exit 1
fi

echo "[EINJ] 推送 ddr-einj.sh 到 DUT..."
"$DUT_CONTROL" --config "$CONFIG_FILE" push \
    --source "$EINJ_SRC" --target "$REMOTE_SCRIPT"

echo "[EINJ] 清空 dmesg 并执行注入..."
"$DUT_CONTROL" --config "$CONFIG_FILE" exec --privileged --command \
    "dmesg -C; bash \"$REMOTE_SCRIPT\"; echo '===EINJ_DMESG_BEGIN==='; dmesg; echo '===EINJ_DMESG_END==='"

echo "[EINJ] 测试段完成。"
exit 0
