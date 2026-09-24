#!/usr/bin/env bash
# ==============================================================================
# det_scope.sh — 自包含确定性范围界定（纯本地实现）
# ==============================================================================
#
# 目标：为 code-repo-steward / code-refine-feature 等原生技能提供
#       零外部依赖的“范围界定”能力（scope），支持 workspace / range / commit 三模式。
#
# 铁律（硬约束，脚本自身必须满足）：
# - 仅使用 git + POSIX shell 内置 + 常见 GNU/BSD 工具（find、grep、sed、sort、uniq、xargs）。
# - 绝不调用任何外部二进制（无 open-code-review、无其它 Skill 入口、无网络）。
# - 所有排除必须在本地闭环；默认排除构建产物、依赖目录、同步元数据。
# - 输出仅 stdout 纯文件列表（每行一个相对路径），便于上游解析；诊断信息走 stderr。
# - 同一事务内使用单一时钟锚点（由调用方传入或此处统一获取一次）。
#
# 用法：
#   det_scope.sh --mode workspace [--root <dir>] [--exclude <pat> ...]
#   det_scope.sh --mode range --include <glob> [--root <dir>] [--exclude <pat> ...]
#   det_scope.sh --mode commit --base <commit-ish> [--root <dir>] [--exclude <pat> ...]
#
# 示例：
#   ./det_scope.sh --mode workspace --root . --exclude 'node_modules' --exclude 'target'
#   ./det_scope.sh --mode commit --base HEAD~3 --root /path/to/project
#   ./det_scope.sh --mode range --include 'src/main/**/*.java' --include 'src/test/**/*.java'
#
# 输出：
#   标准输出：每行一个相对路径（已去重、排序、已过滤不存在文件）。
#   标准错误：简要统计（文件数、模式、排除规则摘要）。
#
# 退出码：
#   0 成功；非 0 表示参数错误或 git 不可用等不可恢复情况。
# ==============================================================================

set -euo pipefail

# 单一时钟锚点（同一事务内只取一次）
NOW_ISO="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

MODE=""
ROOT_DIR="."
BASE_COMMIT=""
INCLUDE_PATTERNS=()
EXCLUDE_PATTERNS=()

# 默认排除（构建、依赖、同步元数据、备份）
DEFAULT_EXCLUDES=(
  '.git'
  '.svn'
  'node_modules'
  'target'
  'build'
  'dist'
  'out'
  '.idea'
  '.vscode'
  '__pycache__'
  '.DS_Store'
  '*.bak*'
  '*.tmp'
  '#SyncVersion'
  '.stignore'
  '.stfolder'
)

print_usage() {
  cat >&2 <<'EOF'
用法:
  det_scope.sh --mode workspace [--root <dir>] [--exclude <pat> ...]
  det_scope.sh --mode range --include <glob> [--root <dir>] [--exclude <pat> ...]
  det_scope.sh --mode commit --base <commit-ish> [--root <dir>] [--exclude <pat> ...]

说明:
  --mode     workspace | range | commit（必填）
  --root     项目根目录（默认 .）
  --base     commit 模式下的基线提交（例如 HEAD~1、abc123）
  --include  range 模式下的包含 glob（可多次出现）
  --exclude  额外排除模式（正则或 glob 片段，可多次出现）
EOF
}

# 解析参数
while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="${2:-}"; shift 2 ;;
    --root)
      ROOT_DIR="${2:-.}"; shift 2 ;;
    --base)
      BASE_COMMIT="${2:-}"; shift 2 ;;
    --include)
      INCLUDE_PATTERNS+=("${2:-}"); shift 2 ;;
    --exclude)
      EXCLUDE_PATTERNS+=("${2:-}"); shift 2 ;;
    -h|--help)
      print_usage; exit 0 ;;
    *)
      echo "未知参数: $1" >&2; print_usage; exit 2 ;;
  esac
done

if [[ -z "$MODE" ]]; then
  echo "错误: 必须指定 --mode" >&2
  print_usage
  exit 2
fi

case "$MODE" in
  workspace|range|commit) ;;
  *) echo "错误: --mode 必须是 workspace|range|commit" >&2; exit 2 ;;
esac

if [[ "$MODE" == "commit" && -z "$BASE_COMMIT" ]]; then
  echo "错误: commit 模式必须提供 --base" >&2
  exit 2
fi

if [[ "$MODE" == "range" && ${#INCLUDE_PATTERNS[@]} -eq 0 ]]; then
  echo "错误: range 模式至少需要一个 --include" >&2
  exit 2
fi

# 进入根目录
cd "$ROOT_DIR" || { echo "错误: 无法进入目录 $ROOT_DIR" >&2; exit 3; }

if ! git rev-parse --git-dir >/dev/null 2>&1; then
  echo "警告: 当前目录不是 git 仓库，将退化为纯文件系统扫描（可能包含未跟踪文件）" >&2
  IS_GIT=0
else
  IS_GIT=1
fi

	# 合并排除规则：默认 + 用户指定（安全展开，兼容 set -u + 空数组）
	ALL_EXCLUDES=("${DEFAULT_EXCLUDES[@]}")
	if [[ ${#EXCLUDE_PATTERNS[@]:-0} -gt 0 ]]; then
	  ALL_EXCLUDES+=("${EXCLUDE_PATTERNS[@]}")
	fi

# 构造 find 的排除表达式
build_find_prune_expr() {
  local expr=""
  for pat in "${ALL_EXCLUDES[@]}"; do
    # 将简单目录名转为 -path 模式；支持 */dir 或 dir
    if [[ "$pat" == */* || "$pat" == "*"* ]]; then
      expr+=" -o -path '*/${pat}' -o -path '${pat}'"
    else
      expr+=" -o -path '*/${pat}' -o -path '${pat}' -o -path '*/${pat}/*'"
    fi
  done
  # 去掉开头的 ' -o '
  expr="${expr# -o }"
  echo "$expr"
}

FIND_PRUNE="$(build_find_prune_expr)"

# 便携收集：将命令输出按行读入数组（兼容 bash 3.2 / macOS 默认 bash）
# 用法: collect_lines_into <array_name> <command...>
collect_lines_into() {
  local __arrname="$1"; shift
  local __line
  # 清空目标数组（通过 eval 间接操作命名数组）
  eval "${__arrname}=()"
  while IFS= read -r __line || [[ -n "$__line" ]]; do
    # 跳过空行
    [[ -z "$__line" ]] && continue
    eval "${__arrname}+=(\"\$__line\")"
  done < <("$@" 2>/dev/null || true)
}

# 收集候选文件列表（相对路径），返回到 stdout（每行一个）
collect_files() {
  local files=()

  if [[ "$MODE" == "workspace" ]]; then
    if [[ $IS_GIT -eq 1 ]]; then
      # 工作区模式：已跟踪 + 未跟踪但未忽略的文件
      while IFS= read -r f || [[ -n "$f" ]]; do
        [[ -z "$f" ]] && continue
        files+=("$f")
      done < <(git ls-files --cached --others --exclude-standard 2>/dev/null | sort -u)
    else
      # 非 git：用 find 扫描，排除构建目录（安全构造 prune）
      # 手动构造 prune 表达式，避免 eval 注入
      local prune_args=()
      for pat in "${ALL_EXCLUDES[@]}"; do
        prune_args+=( -o -path "*/${pat}" -o -path "${pat}" -o -path "*/${pat}/*" )
      done
      # 去掉开头的 -o
      if [[ ${#prune_args[@]} -gt 0 ]]; then
        prune_args=("${prune_args[@]:1}")
      fi
      while IFS= read -r f || [[ -n "$f" ]]; do
        [[ -z "$f" ]] && continue
        f="${f#./}"
        files+=("$f")
      done < <(find . -type f \( "${prune_args[@]}" \) -prune -o -type f -print 2>/dev/null | sort -u)
    fi

  elif [[ "$MODE" == "range" ]]; then
    # range 模式：按 glob 展开（git + find 兜底）
    for glob in "${INCLUDE_PATTERNS[@]}"; do
      if [[ $IS_GIT -eq 1 ]]; then
        while IFS= read -r f || [[ -n "$f" ]]; do
          [[ -z "$f" ]] && continue
          files+=("$f")
        done < <(git ls-files --cached --others --exclude-standard -- "$glob" 2>/dev/null | sort -u)
      fi
      # find 兜底
      local prune_args=()
      for pat in "${ALL_EXCLUDES[@]}"; do
        prune_args+=( -o -path "*/${pat}" -o -path "${pat}" -o -path "*/${pat}/*" )
      done
      if [[ ${#prune_args[@]} -gt 0 ]]; then
        prune_args=("${prune_args[@]:1}")
      fi
      while IFS= read -r f || [[ -n "$f" ]]; do
        [[ -z "$f" ]] && continue
        f="${f#./}"
        files+=("$f")
      done < <(find . -type f \( "${prune_args[@]}" \) -prune -o -type f -path "./${glob}" -print 2>/dev/null | sort -u)
    done

  elif [[ "$MODE" == "commit" ]]; then
    if [[ $IS_GIT -eq 0 ]]; then
      echo "错误: commit 模式需要 git 仓库" >&2
      exit 4
    fi
    # 变更文件 + 工作区未提交变更
    while IFS= read -r f || [[ -n "$f" ]]; do
      [[ -z "$f" ]] && continue
      files+=("$f")
    done < <(git diff --name-only --diff-filter=ACMRT "$BASE_COMMIT" -- . 2>/dev/null | sort -u)
    while IFS= read -r f || [[ -n "$f" ]]; do
      [[ -z "$f" ]] && continue
      files+=("$f")
    done < <(git diff --cached --name-only --diff-filter=ACMRT 2>/dev/null | sort -u)
    while IFS= read -r f || [[ -n "$f" ]]; do
      [[ -z "$f" ]] && continue
      files+=("$f")
    done < <(git diff --name-only --diff-filter=ACMRT 2>/dev/null | sort -u)
  fi

  # 去重排序后输出
  printf '%s\n' "${files[@]}" | sort -u
}

# 应用排除过滤（二次保险：对已收集列表做 grep -v）
apply_excludes() {
  local input="$1"
  local output=""
  local regexes=()

  for pat in "${ALL_EXCLUDES[@]}"; do
    # 转义为 grep -E 兼容的片段（简单处理）
    esc="$(printf '%s' "$pat" | sed 's/[.[\^$()+?{}|]/\\&/g' | sed 's/\*/.*/g')"
    regexes+=("$esc")
  done

  if [[ ${#regexes[@]} -eq 0 ]]; then
    echo "$input"
    return
  fi

  local pattern
  pattern="$(IFS='|'; echo "${regexes[*]}")"

  # 过滤掉匹配任一排除规则的行
  echo "$input" | grep -E -v "/($pattern)(/|$)" | grep -E -v "^($pattern)(/|$)" || true
}

# 主流程
RAW_LIST="$(collect_files || true)"

if [[ -z "$RAW_LIST" ]]; then
  echo "0" >&2
  exit 0
fi

FILTERED_LIST="$(apply_excludes "$RAW_LIST")"

# 最终去重 + 排序 + 仅保留真实存在的文件
FINAL_LIST="$(printf '%s\n' "$FILTERED_LIST" | sort -u | while IFS= read -r f; do
  [[ -f "$f" ]] && printf '%s\n' "$f"
done | sort -u)"

COUNT="$(printf '%s\n' "$FINAL_LIST" | grep -c . || true)"

# 诊断输出到 stderr
{
  echo "det_scope: mode=${MODE} root=$(pwd) base=${BASE_COMMIT:-N/A} count=${COUNT} now=${NOW_ISO}"
  if [[ ${#EXCLUDE_PATTERNS[@]} -gt 0 ]]; then
    echo "det_scope: user_excludes: ${EXCLUDE_PATTERNS[*]}"
  fi
} >&2

# 纯文件列表到 stdout（供上游解析）
printf '%s\n' "$FINAL_LIST"