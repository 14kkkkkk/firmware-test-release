#!/bin/bash
# Write an approval marker for a task's rounds_spec.json.
# Usage: ./write-rounds-approval.sh <rounds_spec.json> --confirm <token>
#
# --confirm is a REQUIRED hard gate. The token must be extracted from the user's
# explicit confirmation message (e.g. a timestamp or session-unique marker).
# The script refuses to write approved.json without it, preventing models from
# silently approving plans without user interaction.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

PLAN_FILE=""
CONFIRM_TOKEN=""

usage() {
    echo "用法: $0 <rounds_spec.json> --confirm <token>" >&2
    echo "" >&2
    echo "  --confirm <token>  必选。从用户确认消息中提取的唯一标记。" >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --confirm)
            shift
            if [[ $# -eq 0 ]]; then
                echo "错误: 缺少 --confirm <token>" >&2
                usage
                exit 1
            fi
            CONFIRM_TOKEN="${1:-}"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        -*)
            echo "错误: 未知选项 $1" >&2
            usage
            exit 1
            ;;
        *)
            if [[ -z "$PLAN_FILE" ]]; then
                PLAN_FILE="$1"
                shift
            else
                echo "错误: 多余参数 $1" >&2
                usage
                exit 1
            fi
            ;;
    esac
done

if [[ -z "$PLAN_FILE" ]]; then
    echo "错误: 缺少 rounds_spec.json 路径" >&2
    usage
    exit 1
fi

if [[ -z "$CONFIRM_TOKEN" ]]; then
    echo "错误: 缺少 --confirm <token>" >&2
    echo "该参数是硬门禁——必须从用户的显式确认消息中提取，不能由模型自行填充。" >&2
    usage
    exit 1
fi

if [[ -z "${CONFIRM_TOKEN//[[:space:]]/}" ]]; then
    echo "错误: --confirm <token> 不能只包含空白字符" >&2
    usage
    exit 1
fi

if [[ ! -f "$PLAN_FILE" ]]; then
    echo "错误: round 规格文件不存在: $PLAN_FILE" >&2
    exit 1
fi

require_command() {
    local cmd="$1"
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "错误: $cmd 未安装" >&2
        exit 1
    fi
}

require_command python3

python3 - "$SCRIPT_DIR" "$PLAN_FILE" "$CONFIRM_TOKEN" <<'PY'
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

script_dir = Path(sys.argv[1]).resolve()
plan_path = Path(sys.argv[2]).resolve()
confirm_token = sys.argv[3]
sys.path.insert(0, str((script_dir / "lib").resolve()))

from ddr_schema_validator import ValidationError, load_json_file, validate_rounds_spec_payload  # noqa: E402

plan_payload = load_json_file(plan_path)
try:
    validate_rounds_spec_payload(plan_payload, str(plan_path))
except ValidationError as exc:
    raise SystemExit(str(exc))

approval_path = plan_path.parent / "approved.json"

payload = {
    "schema_version": 1,
    "approved": True,
    "approved_at": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "rounds_spec_path": str(plan_path),
    "confirm_token": confirm_token,
}

approval_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
print(approval_path)
PY
