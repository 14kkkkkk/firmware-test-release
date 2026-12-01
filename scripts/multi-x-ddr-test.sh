#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

print_help() {
    cat <<'HELP'
Usage: multi-x-ddr-test.sh --config <place.json> \
       --node-topology <node.json> --x-values "600,700,800" \
       [--progressive-steps "1,4,8"] [--chart-x-axis OMP_NUM_THREADS] \
       [--chart-y-metric Triad] [--background-mode none]

Multi-x DDR Stream 测试编排器。

每个 x 值对应一次上电循环：
  - 每轮通过公共 DUT control 冷重启并执行 pre-login 交互
  - 本脚本只执行测试 procedure；烧录、最终下电和 release 由
    firmware-test-task.sh 统一负责

必选参数:
  --config <place.json>             Board Farm place/runtime config
  --node-topology <node.json>       Node 拓扑文件
  --x-values "600,700,800"          逗号分隔的 x 值列表

登录前交互 (必选):
  --pre-login-interactions <file.json> 登录前串口交互 JSON 数组文件，每项
        {wait_for, send, send_enter, timeout_seconds, regex}，按序匹配并发送；
        关键字与输入值由规划阶段对话确认，脚本不内置写死任何交互；
        send 支持 {{x}} 占位符(每轮替换为当前 x 值)

可选参数:
  --rounds-spec <rounds_spec.json>  预生成的 rounds_spec (不提供则自动生成)
  --progressive-steps "1,4,8"      每 node 的 progressive 步进 (默认 1,4,8)
  --chart-x-axis <axis>              图表 X 轴 (默认 OMP_NUM_THREADS)
  --chart-y-metric <metric>          图表 Y 轴指标 (默认 Triad)
  --background-mode <mode>           后台执行模式 (默认 none)
  --binary-path <path>               Benchmark 二进制路径
  --workdir <dir>                    工作目录 (默认 tmp/multi-x-ddr-test)

环境变量:
  BOARD_FARM_PLACE_FILE=<path>
  RUNTIME_CONFIG_FILE=<path>
HELP
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    print_help
    exit 0
fi

source "$SCRIPT_DIR/common.sh"

CONFIG_INPUT=""
NODE_TOPOLOGY=""
X_VALUES=""
ROUNDS_SPEC_INPUT=""
PRE_LOGIN_INTERACTIONS_INPUT=""
PROGRESSIVE_STEPS="1,4,8"
CHART_X_AXIS="OMP_NUM_THREADS"
CHART_Y_METRIC="Triad"
BACKGROUND_MODE="none"
BINARY_PATH="ddr_testfile/stream-test.elf"
WORKDIR_BASE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --config)     CONFIG_INPUT="${2:-}"; shift 2 ;;
        --node-topology) NODE_TOPOLOGY="${2:-}"; shift 2 ;;
        --x-values)   X_VALUES="${2:-}"; shift 2 ;;
        --rounds-spec) ROUNDS_SPEC_INPUT="${2:-}"; shift 2 ;;
        --pre-login-interactions) PRE_LOGIN_INTERACTIONS_INPUT="${2:-}"; shift 2 ;;
        --progressive-steps) PROGRESSIVE_STEPS="${2:-}"; shift 2 ;;
        --chart-x-axis) CHART_X_AXIS="${2:-}"; shift 2 ;;
        --chart-y-metric) CHART_Y_METRIC="${2:-}"; shift 2 ;;
        --background-mode) BACKGROUND_MODE="${2:-}"; shift 2 ;;
        --binary-path) BINARY_PATH="${2:-}"; shift 2 ;;
        --workdir) WORKDIR_BASE="${2:-}"; shift 2 ;;
        *)
            echo "错误: 未知参数: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

declare -A REQUIRED_FLAGS=(
    [CONFIG_INPUT]="config"
    [NODE_TOPOLOGY]="node-topology"
    [X_VALUES]="x-values"
    [PRE_LOGIN_INTERACTIONS_INPUT]="pre-login-interactions"
)
for required in CONFIG_INPUT NODE_TOPOLOGY X_VALUES PRE_LOGIN_INTERACTIONS_INPUT; do
    flag="${REQUIRED_FLAGS[$required]}"
    if [[ -z "${!required}" ]]; then
        echo "错误: --$flag 为必选参数（登录前交互由规划对话确认，脚本不写死）" >&2
        print_help >&2
        exit 2
    fi
    if [[ "$required" != "X_VALUES" && ! -f "${!required}" ]]; then
        echo "错误: 文件不存在: ${!required}" >&2
        exit 1
    fi
done

RESOLVED_CONFIG="$CONFIG_INPUT"
if [[ -f "$CONFIG_INPUT" ]]; then
    RESOLVED_CONFIG="$(realpath "$CONFIG_INPUT")"
fi

if [[ "${FIRMWARE_TEST_LIFECYCLE_OWNED:-}" != "1" ]]; then
    echo "错误: multi-x DDR 必须通过 scripts/firmware-test-task.sh 运行" >&2
    exit 1
fi
export BOARD_FARM_PLACE_FILE="$RESOLVED_CONFIG"
export RUNTIME_CONFIG_FILE="$RESOLVED_CONFIG"

WORKDIR_BASE="${WORKDIR_BASE:-$PROJECT_ROOT/tmp/multi-x-ddr-test}"
RUN_TS="${RUN_TS:-$(date -u +"%Y%m%d-%H%M%S")-$$-$(head -c 3 /dev/urandom | od -An -tx1 | tr -d ' \n')}"
WORKDIR="$WORKDIR_BASE/$RUN_TS"
CONFIGS_DIR="$WORKDIR/configs"
SPECS_DIR="$WORKDIR/specs"
mkdir -p "$WORKDIR" "$CONFIGS_DIR" "$SPECS_DIR"

IFS=',' read -r -a X_ARRAY <<< "$X_VALUES"
X_COUNT="${#X_ARRAY[@]}"
if [[ "$X_COUNT" -eq 0 ]]; then
    echo "错误: x-values 列表为空" >&2
    exit 2
fi

echo "============================================================"
echo " Multi-x DDR Stream 测试"
echo "============================================================"
echo "  Config:       $RESOLVED_CONFIG"
echo "  Node 拓扑:    $NODE_TOPOLOGY"
echo "  X 值列表:     ${X_ARRAY[*]}"
echo "  Progressive:  $PROGRESSIVE_STEPS"
echo "  图表 X 轴:    $CHART_X_AXIS"
echo "  图表 Y 指标:  $CHART_Y_METRIC"
echo "  后台模式:     $BACKGROUND_MODE"
echo "  工作目录:     $WORKDIR"
echo "============================================================"

generate_pre_login_config() {
    local base_config="$1"
    local output_config="$2"
    local x_value="$3"
    local interactions_file="$4"

    PYTHON_BIN="$PYTHON_BIN" \
    SCRIPT_DIR="$SCRIPT_DIR" \
    "$PYTHON_BIN" - "$base_config" "$output_config" "$x_value" "$interactions_file" "$SCRIPT_DIR" <<'PY'
import json
import sys
from pathlib import Path

base_path = Path(sys.argv[1])
output_path = Path(sys.argv[2])
x_value = sys.argv[3]
interactions_file = sys.argv[4]
lib_dir = str(Path(sys.argv[5]) / "lib")

sys.path.insert(0, lib_dir)
from runtime_config_loader import load_config_file

data = load_config_file(base_path)

if interactions_file and Path(interactions_file).is_file():
    pre_login = json.loads(Path(interactions_file).read_text(encoding="utf-8"))
    if isinstance(pre_login, dict):
        pre_login = pre_login.get("interactions", [])
    if not isinstance(pre_login, list):
        raise SystemExit("pre-login interactions must be a JSON array")
    # 支持 {{x}} 占位符：每轮替换为当前 x 值，使同一交互文件可覆盖全部 x。
    for item in pre_login:
        if not isinstance(item, dict):
            raise SystemExit("pre-login interaction item must be an object")
        for field in ("wait_for", "send"):
            if isinstance(item.get(field), str):
                item[field] = item[field].replace("{{x}}", x_value)
else:
    # 登录前交互必须通过对话确认并提供交互文件，脚本不再内置写死任何交互。
    raise SystemExit(
        "pre-login interactions are required: pass --pre-login-interactions <file.json> "
        "(keywords and values confirmed during planning; never hardcoded)"
    )

data["pre_login_serial_interactions"] = pre_login

output_path.parent.mkdir(parents=True, exist_ok=True)
with output_path.open("w", encoding="utf-8") as handle:
    json.dump(data, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
print(str(output_path))
PY
}

ROUNDS_SPEC="$ROUNDS_SPEC_INPUT"
if [[ -z "$ROUNDS_SPEC" ]]; then
    ROUNDS_SPEC="$SPECS_DIR/rounds_spec.json"
    echo ""
    echo "[Generate] 生成 rounds_spec.json ..."
    bash "$SCRIPT_DIR/write-rounds-spec.sh" \
        "$NODE_TOPOLOGY" "$ROUNDS_SPEC" \
        --chart-x-axis "$CHART_X_AXIS" \
        --chart-y-metric "$CHART_Y_METRIC" \
        --progressive-steps "$PROGRESSIVE_STEPS" \
        --background-mode "$BACKGROUND_MODE" \
        --binary-path "$BINARY_PATH" \
        --metric Triad
    echo "[Generate] rounds_spec.json -> $ROUNDS_SPEC"
fi

if [[ ! -f "$ROUNDS_SPEC" ]]; then
    echo "错误: rounds_spec 不存在: $ROUNDS_SPEC" >&2
    exit 1
fi

EXIT_CODE=0
DDR_TEST_SCRIPT="$SCRIPT_DIR/ddr-stream-test.sh"
DUT_CONTROL_SCRIPT="${FIRMWARE_DUT_CONTROL_SCRIPT:-$SCRIPT_DIR/dut-control.sh}"

for i in "${!X_ARRAY[@]}"; do
    X="${X_ARRAY[$i]}"
    CONFIG_X="$CONFIGS_DIR/config-x$X.json"

    echo ""
    echo "============================================================"
    echo " 第 $((i + 1))/$X_COUNT 轮: x=$X"
    echo "============================================================"

    echo "[Config] 生成 config-x$X.json (带 pre_login_serial_interactions)..."
    generate_pre_login_config "$RESOLVED_CONFIG" "$CONFIG_X" "$X" "$PRE_LOGIN_INTERACTIONS_INPUT"

    echo "[Reboot] 冷重启 + pre-login + 登录..."
    if bash "$DUT_CONTROL_SCRIPT" --config "$CONFIG_X" reboot --mode cold; then
        :
    else
        echo "错误: 上电/pre-login/登录失败 (x=$X)" >&2
        EXIT_CODE=1
        break
    fi

    echo ""
    echo "[Test] 执行 DDR Stream 测试 (x=$X)..."
    if BOARD_FARM_PLACE_FILE="$CONFIG_X" \
        RUNTIME_CONFIG_FILE="$CONFIG_X" \
        FIRMWARE_TEST_LIFECYCLE_OWNED=1 \
        bash "$DDR_TEST_SCRIPT" "$NODE_TOPOLOGY" "$ROUNDS_SPEC" "$CONFIG_X"; then
        :
    else
        test_rc=$?
        echo "警告: DDR 测试失败 (x=$X); 退出码=$test_rc" >&2
        if [[ "$EXIT_CODE" -eq 0 ]]; then
            EXIT_CODE="$test_rc"
        fi
    fi

done

echo ""
echo "============================================================"
echo " Multi-x DDR Stream 测试完成"
echo " 工作目录: $WORKDIR"
echo " 结果目录: $(dirname "$(dirname "$ROUNDS_SPEC")")/ret"
echo " 退出码:   $EXIT_CODE"
echo "============================================================"

exit "$EXIT_CODE"
