#!/usr/bin/env bash
# EINJ address-map test procedure.
#
# Lifecycle (flash, power-on/login, safe poweroff, release) is owned by
# scripts/firmware-test-task.sh. This script owns only the test-specific work:
#   push ddr-einj.sh -> run it as root -> capture dmesg -> export sheet3.
#
# Usage: einj-addr-map-test.sh <place.json> <workdir> [xlsx_path]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

CONFIG_FILE="${1:-}"
WORKDIR="${2:-}"
XLSX_INPUT="${3:-ddr_testfile/addr_map_get_results.xlsx}"

if [[ -z "$CONFIG_FILE" || ! -f "$CONFIG_FILE" ]]; then
    echo "错误: 缺少 run-scoped place/runtime config" >&2
    exit 1
fi
if [[ -z "$WORKDIR" ]]; then
    echo "错误: 缺少 workdir 参数" >&2
    exit 1
fi

if [[ "$XLSX_INPUT" = /* ]]; then
    XLSX_PATH="$XLSX_INPUT"
else
    XLSX_PATH="$PROJECT_ROOT/$XLSX_INPUT"
fi

mkdir -p "$WORKDIR"
RAW_LOG="$WORKDIR/einj-raw.log"

export BOARD_FARM_PLACE_FILE="$CONFIG_FILE"

echo "[EINJ] 推送并执行 ddr-einj.sh，原始输出写入: $RAW_LOG"
set +e
bash "$SCRIPT_DIR/ddr-einj-test.sh" 2>&1 | tee "$RAW_LOG"
PIPE_STATUS=("${PIPESTATUS[@]}")
set -e
TEST_EXIT=${PIPE_STATUS[0]:-0}
TEE_EXIT=${PIPE_STATUS[1]:-0}

if [[ "$TEST_EXIT" -ne 0 || "$TEE_EXIT" -ne 0 ]]; then
    echo "错误: EINJ 执行或原始日志写入失败 (test=$TEST_EXIT tee=$TEE_EXIT)，未写入 workbook" >&2
    exit "$TEST_EXIT"
fi

echo "[EINJ] 解析 Hardware Error 并写入 sheet3: $XLSX_PATH"
"${PYTHON_BIN:-python3}" "$SCRIPT_DIR/lib/einj_addr_map.py" \
    --log "$RAW_LOG" \
    --xlsx "$XLSX_PATH" \
    --expect 112
