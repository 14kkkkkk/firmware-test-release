#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT_DEFAULT="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="${DDR_CLEANUP_ROOT:-$REPO_ROOT_DEFAULT}"
CUSTOM_STATE_ROOT="${OMX_MULTI_TASK_STATE_ROOT:-}"
DRY_RUN=0
INCLUDE_TASK_PLANS=0

is_safe_custom_state_root() {
    local path="$1"
    local resolved_repo_root resolved_target
    resolved_repo_root="$(readlink -f "$REPO_ROOT")"
    resolved_target="$(readlink -f "$path" 2>/dev/null || true)"

    if [[ -z "$resolved_target" ]]; then
        echo "错误: 无法解析 OMX_MULTI_TASK_STATE_ROOT: $path" >&2
        return 1
    fi
    if [[ "$resolved_target" == "/" ]]; then
        echo "错误: 拒绝清理根目录: $path" >&2
        return 1
    fi
    if [[ "$resolved_target" == "$resolved_repo_root" ]]; then
        echo "错误: 拒绝清理整个仓库根目录: $path" >&2
        return 1
    fi
    case "$resolved_target" in
        "$resolved_repo_root"/.omx/ddr-stream/*|"$resolved_repo_root"/tmp/ddr-stream-results/*|"$resolved_repo_root"/.tmp/ddr-stream-results/*|"$resolved_repo_root"/ret/*)
            return 0
            ;;
    esac
    case "$resolved_target" in
        /tmp/*ddr-stream*|/var/tmp/*ddr-stream*|/private/tmp/*ddr-stream*|/tmp/*task-runs*|/var/tmp/*task-runs*|/private/tmp/*task-runs*)
            return 0
            ;;
    esac
    echo "错误: OMX_MULTI_TASK_STATE_ROOT 必须位于 DDR 专属状态目录下: $path" >&2
    return 1
}

print_help() {
    cat <<'HELP'
Usage: cleanup-ddr-artifacts.sh [OPTIONS]

Remove stale DDR planning, runtime, scratch, and result artifacts that can
pollute subsequent single-task or multi-task sessions.

The cleanup scope is intentionally limited to DDR-specific paths:
  - .omx/ddr-stream/task-runs/
  - $OMX_MULTI_TASK_STATE_ROOT (when explicitly set for multi-task runs)
  - tmp/ddr-stream-results/
  - .tmp/ddr-stream-results/
  - ret/
  - .claude/skills/ddr-stream-test/references/rounds_spec.json
  - .claude/skills/ddr-stream-test/references/approved.json

Options:
  --dry-run             Show what would be removed without deleting anything.
  --include-task-plans  Also remove .omx/ddr-stream/tasks/.
  --help, -h            Show this help message and exit.

Exit codes:
  0   Cleanup completed successfully (or nothing needed removal).
  2   Invalid arguments.
HELP
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --include-task-plans)
            INCLUDE_TASK_PLANS=1
            shift
            ;;
        --help|-h)
            print_help
            exit 0
            ;;
        *)
            echo "错误: 未知参数: $1" >&2
            print_help >&2
            exit 2
            ;;
    esac
done

TARGETS=(
    "$REPO_ROOT/.omx/ddr-stream/task-runs"
    "$REPO_ROOT/tmp/ddr-stream-results"
    "$REPO_ROOT/.tmp/ddr-stream-results"
    "$REPO_ROOT/ret"
    "$REPO_ROOT/.claude/skills/ddr-stream-test/references/rounds_spec.json"
    "$REPO_ROOT/.claude/skills/ddr-stream-test/references/approved.json"
)

if [[ "$INCLUDE_TASK_PLANS" == "1" ]]; then
    TARGETS+=("$REPO_ROOT/.omx/ddr-stream/tasks")
fi

if [[ -n "$CUSTOM_STATE_ROOT" ]]; then
    is_safe_custom_state_root "$CUSTOM_STATE_ROOT" || exit 2
    TARGETS+=("$CUSTOM_STATE_ROOT")
fi

FOUND=0
REMOVED=0

for target in "${TARGETS[@]}"; do
    if [[ ! -e "$target" ]]; then
        continue
    fi

    FOUND=$((FOUND + 1))
    if [[ "$DRY_RUN" == "1" ]]; then
        echo "[DRY-RUN] $target"
        continue
    fi

    rm -rf "$target"
    echo "[REMOVED] $target"
    REMOVED=$((REMOVED + 1))
done

if [[ "$FOUND" == "0" ]]; then
    echo "没有发现需要清理的 DDR 中间文件。"
    exit 0
fi

if [[ "$DRY_RUN" == "1" ]]; then
    echo "DDR 中间文件清理预览完成: $FOUND 个候选路径。"
else
    echo "DDR 中间文件清理完成: 已删除 $REMOVED 个路径。"
fi
