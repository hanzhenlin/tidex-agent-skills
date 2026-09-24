#!/usr/bin/env bash
# ==============================================================================
# det_rule.sh -- 自包含确定性规则分组解析器（纯本地实现）
# ==============================================================================
#
# 目标：从本地工程规范（AGENTS.md、阻断级红线、项目约定）中提取规则，
#       按路径前缀 / 文件扩展名进行分组合并，输出与给定文件清单匹配的规则集。
#
# 铁律（硬约束）：
# - 零外部依赖：仅 git + POSIX shell + find/grep/sed/awk/sort。
# - 绝不调用其它二进制或 Skill；所有解析在本地闭环。
# - 同一事务内使用单一时钟锚点。
# - 输出结构化、易解析；诊断走 stderr。
#
# 用法：
#   det_rule.sh --root <dir> [--files-from - | list.txt] [--format text|ndjson]
#   # 常与 det_scope.sh 串联：
#   ./det_scope.sh --mode workspace | ./det_rule.sh --files-from - --root .
#
# 规则来源发现顺序（就近优先）：
#   1. 每个输入文件的祖先目录中最近的 AGENTS.md（向上回溯）
#   2. 根目录 AGENTS.md
#   3. 本技能内置红线（code-repo-steward/SKILL.md 中的"阻断级工程红线"段落）作为保底
#
# 匹配语义（v1 简化，可演进）：
#   - 默认规则作用域：**（全局）
#   - 若规则正文包含"前端"、"后端"、"Controller"、"*.java"、"*.ts"、"src/main"等关键词，
#     则附加粗粒度匹配器；实际文件路径命中即纳入。
#   - 合并：根 → 最近祖先，相同短语去重（保留最具体来源）。
#
# 输出：
#   text 格式（默认）：
#     ## RULE_PACK root=... files=N rules=M now=...
#     ### file: relative/path.java
#     - [红线] 实体主键防 JS 精度丢失：... (AGENTS.md:21)
#     ...
#
#   ndjson 格式：
#     {"file":"a.java","rule":"实体主键...","source":"AGENTS.md:21"}
#
# 退出码：0 成功；非 0 参数/环境错误。
# ==============================================================================

set -euo pipefail

NOW_ISO="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

ROOT_DIR="."
FILES_FROM=""
FORMAT="text"

print_usage() {
  cat >&2 <<'EOF'
用法:
  det_rule.sh --root <dir> [--files-from -|FILE] [--format text|ndjson]

示例:
  ./det_scope.sh --mode workspace --root . | ./det_rule.sh --root . --files-from -
  ./det_rule.sh --root /path/to/proj --files-from changed.txt --format ndjson
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT_DIR="${2:-.}"; shift 2 ;;
    --files-from) FILES_FROM="${2:-}"; shift 2 ;;
    --format) FORMAT="${2:-text}"; shift 2 ;;
    -h|--help) print_usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; print_usage; exit 2 ;;
  esac
done

cd "$ROOT_DIR" || { echo "错误: 无法进入 $ROOT_DIR" >&2; exit 3; }

# 读取文件列表（相对路径，一行一个）
read_file_list() {
  if [[ -z "$FILES_FROM" ]]; then
    # 无文件输入：仅发现规则源，不绑定具体文件
    echo ""
    return
  fi
  if [[ "$FILES_FROM" == "-" ]]; then
    cat
  else
    cat "$FILES_FROM"
  fi
}

FILE_LIST_RAW="$(read_file_list)"
# 规范化为数组（去空、去重）
declare -a FILE_LIST=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "$line" ]] && continue
  # 清理可能的 ./ 前缀
  line="${line#./}"
  FILE_LIST+=("$line")
done < <(printf '%s\n' "$FILE_LIST_RAW" | sort -u)

# 工具：向上查找最近的 AGENTS.md
find_nearest_agents() {
  local f="$1"
  local dir
  if [[ "$f" == */* ]]; then
    dir="$(dirname "$f")"
  else
    dir="."
  fi
  while true; do
    if [[ -f "${dir}/AGENTS.md" ]]; then
      echo "${dir}/AGENTS.md"
      return 0
    fi
    if [[ "$dir" == "." || "$dir" == "/" ]]; then
      break
    fi
    dir="$(dirname "$dir")"
    [[ "$dir" == "" ]] && dir="."
  done
  # 根 AGENTS.md
  if [[ -f "AGENTS.md" ]]; then
    echo "AGENTS.md"
    return 0
  fi
  echo ""
}

# 收集所有候选规则源（去重）
declare -a RULE_SOURCES=()
add_source() {
  local s="$1"
  [[ -z "$s" ]] && return
  for existing in "${RULE_SOURCES[@]:-}"; do
    [[ "$existing" == "$s" ]] && return
  done
  RULE_SOURCES+=("$s")
}

# 1) 根级 AGENTS.md
if [[ -f "AGENTS.md" ]]; then
  add_source "AGENTS.md"
fi

# 2) 针对每个文件找最近祖先
for f in "${FILE_LIST[@]:-}"; do
  s="$(find_nearest_agents "$f" || true)"
  add_source "$s"
done

# 3) 本技能内置红线作为保底（相对本脚本位置）
#    脚本位于 skills/code-repo-steward/scripts/，内置在同级的 SKILL.md
BUILTIN_RULE_FILE="$(cd "$(dirname "$0")/.." && pwd)/SKILL.md"
if [[ -f "$BUILTIN_RULE_FILE" ]]; then
  add_source "$BUILTIN_RULE_FILE"
fi

	# 解析单个来源中的阻断级红线条目
	# 返回多行： "短语|全文|来源:行号"
	# 铁律：仅使用 POSIX/BSD awk 兼容特性（2-arg match + RSTART/RLENGTH + substr/sub/gsub）。
	# 绝不使用 gawk 3-arg match(..., array) 或其他扩展。
	parse_redlines_from() {
	  local src="$1"
	  # 提取"阻断级...红线"标题到下一个 ## 之间的编号红线条目。
	  # 兼容 AGENTS.md 和 SKILL.md；仅识别以 "N. " 开头的顶层红线（跳过子 bullet）。
		  awk '
		    function trim(s) {
		      gsub(/^[ \t]+|[ \t]+$/, "", s);
		      return s;
		    }
		    BEGIN { in_block=0; line=0; }
		    {
		      line++;
		      # 仅在真正的“阻断级工程红线”定义段落启动块：
		      # - 必须是 ## 级别标题行
		      # - 必须包含确切短语“阻断级工程红线”
		      # - 显式排除含“体检”的子标题（如“阻断级工程红线体检”）
		      if ($0 ~ /^[ \t]*##[ \t]/ && $0 ~ /阻断级工程红线/ && $0 !~ /体检/) {
		        in_block=1; next;
		      }
		      if (in_block && $0 ~ /^##[ #\t]/) { in_block=0; }
		      if (in_block) {
		        s = $0;
		        # 仅匹配以数字开头的顶层红线条目，如 "1. **标题**：描述"
		        if (match(s, /^[ \t]*[0-9]+\.[ \t]+/)) {
		          s = substr(s, RSTART + RLENGTH);
		          s = trim(s);
		          # 提取第一个 **...** 作为 key（标题）
		          if (match(s, /\*\*([^*]+)\*\*/)) {
		            key = substr(s, RSTART + 2, RLENGTH - 4);
		            key = trim(key);
		            # 剩余部分作为 detail（去掉前导 ：: 和空白）
		            after = substr(s, RSTART + RLENGTH);
		            sub(/^[ \t]*[:：]?[ \t]*/, "", after);
		            detail = trim(after);
		            if (length(key) > 0) {
		              full = key (detail ? "：" detail : "");
		              printf "%s|%s|%s:%d\n", key, full, FILENAME, line;
		            }
		          } else {
		            # 兜底：没有 ** 粗体的条目，取前40字
		            txt = trim(s);
		            if (length(txt) > 5) {
		              k = substr(txt, 1, 40);
		              printf "%s|%s|%s:%d\n", k, txt, FILENAME, line;
		            }
		          }
		        }
		      }
		    }
		  ' "$src" 2>/dev/null || true
	}

# 汇总所有规则（去重按 key）---- 便携实现：用普通数组 + 线性 contains 避免 bash 4+ 关联数组
declare -a ALL_RULES=()     # 每项 "key|full|source"
declare -a SEEN_KEYS=()

key_seen() {
  local want="$1"
  local k
  for k in "${SEEN_KEYS[@]:-}"; do
    [[ "$k" == "$want" ]] && return 0
  done
  return 1
}

for src in "${RULE_SOURCES[@]:-}"; do
  while IFS='|' read -r key full loc || [[ -n "$key" ]]; do
    [[ -z "$key" ]] && continue
    if ! key_seen "$key"; then
      SEEN_KEYS+=("$key")
      ALL_RULES+=("$key|$full|$loc")
    fi
  done < <(parse_redlines_from "$src")
done

# 简单匹配器：基于关键词的粗粒度作用域
rule_matches_file() {
  local rule_text="$1"
  local file="$2"
  local lower_rule lower_file
  lower_rule="$(printf '%s' "$rule_text" | tr '[:upper:]' '[:lower:]')"
  lower_file="$(printf '%s' "$file" | tr '[:upper:]' '[:lower:]')"

  # 显式扩展匹配
  if [[ "$lower_rule" == *".java"* && "$lower_file" == *.java ]]; then return 0; fi
  if [[ "$lower_rule" == *".ts"* && "$lower_file" == *.ts ]]; then return 0; fi
  if [[ "$lower_rule" == *".tsx"* && "$lower_file" == *.tsx ]]; then return 0; fi
  if [[ "$lower_rule" == *".js"* && "$lower_file" == *.js ]]; then return 0; fi
  if [[ "$lower_rule" == *".py"* && "$lower_file" == *.py ]]; then return 0; fi

  # 目录/层级关键词
  if [[ "$lower_rule" == *"前端"* && "$lower_file" == *frontend* ]]; then return 0; fi
  if [[ "$lower_rule" == *"前端"* && "$lower_file" == *web* ]]; then return 0; fi
  if [[ "$lower_rule" == *"前端"* && "$lower_file" == *.vue* ]]; then return 0; fi
  if [[ "$lower_rule" == *"前端"* && "$lower_file" == *.tsx* ]]; then return 0; fi
  if [[ "$lower_rule" == *"前端"* && "$lower_file" == *.ts* ]]; then return 0; fi

  if [[ "$lower_rule" == *"后端"* && "$lower_file" == *backend* ]]; then return 0; fi
  if [[ "$lower_rule" == *"后端"* && "$lower_file" == *service* ]]; then return 0; fi
  if [[ "$lower_rule" == *"controller"* && "$lower_file" == *controller* ]]; then return 0; fi
  if [[ "$lower_rule" == *"handler"* && "$lower_file" == *handler* ]]; then return 0; fi

  if [[ "$lower_rule" == *"主键"* || "$lower_rule" == *"精度"* ]]; then
    # 主键规则通常全局生效
    return 0
  fi
  if [[ "$lower_rule" == *"权限"* || "$lower_rule" == *"字面量"* ]]; then
    return 0
  fi
  if [[ "$lower_rule" == *"单轨"* || "$lower_rule" == *"双轨"* ]]; then
    return 0
  fi
  if [[ "$lower_rule" == *"依赖注入"* || "$lower_rule" == *"构造器"* ]]; then
    return 0
  fi

  # 默认：全局规则
  return 0
}

# 组装输出
declare -a PER_FILE_RULES=()  # "file|key|full|loc"

if [[ ${#FILE_LIST[@]} -eq 0 ]]; then
  # 无具体文件：输出全部发现的规则（用于"规范总览"）
  for rule in "${ALL_RULES[@]:-}"; do
    IFS='|' read -r key full loc <<< "$rule"
    PER_FILE_RULES+=("*|${key}|${full}|${loc}")
  done
else
  for f in "${FILE_LIST[@]}"; do
    for rule in "${ALL_RULES[@]:-}"; do
      IFS='|' read -r key full loc <<< "$rule"
      if rule_matches_file "$full" "$f"; then
        PER_FILE_RULES+=("${f}|${key}|${full}|${loc}")
      fi
    done
  done
fi

# 统计
FILE_COUNT=${#FILE_LIST[@]}
RULE_COUNT=${#ALL_RULES[@]}
MATCH_COUNT=${#PER_FILE_RULES[@]}

# 输出
if [[ "$FORMAT" == "ndjson" ]]; then
  echo "{\"root\":\"$(pwd)\",\"files\":${FILE_COUNT},\"rules\":${RULE_COUNT},\"matches\":${MATCH_COUNT},\"now\":\"${NOW_ISO}\"}"
  for entry in "${PER_FILE_RULES[@]:-}"; do
    IFS='|' read -r f key full loc <<< "$entry"
    # 简单转义（够用）
    f_esc=$(printf '%s' "$f" | sed 's/\\/\\\\/g; s/"/\\"/g')
    key_esc=$(printf '%s' "$key" | sed 's/\\/\\\\/g; s/"/\\"/g')
    full_esc=$(printf '%s' "$full" | sed 's/\\/\\\\/g; s/"/\\"/g')
    loc_esc=$(printf '%s' "$loc" | sed 's/\\/\\\\/g; s/"/\\"/g')
    echo "{\"file\":\"${f_esc}\",\"key\":\"${key_esc}\",\"rule\":\"${full_esc}\",\"source\":\"${loc_esc}\"}"
  done
else
  # text 格式
  echo "## RULE_PACK root=$(pwd) files=${FILE_COUNT} rules=${RULE_COUNT} matches=${MATCH_COUNT} now=${NOW_ISO}"
  echo

  if [[ ${#FILE_LIST[@]} -eq 0 ]]; then
    echo "### 发现的全部规则（未绑定具体文件）"
    for entry in "${PER_FILE_RULES[@]:-}"; do
      IFS='|' read -r _ key full loc <<< "$entry"
      echo "- [红线] ${full} (${loc})"
    done
    echo
  else
    # 按文件分组输出
    current=""
    for entry in "${PER_FILE_RULES[@]:-}"; do
      IFS='|' read -r f key full loc <<< "$entry"
      if [[ "$f" != "$current" ]]; then
        [[ -n "$current" ]] && echo
        echo "### file: ${f}"
        current="$f"
      fi
      echo "- [红线] ${full} (${loc})"
    done
    echo
  fi

  # 规则来源摘要
  echo "### 规则来源"
  for s in "${RULE_SOURCES[@]:-}"; do
    echo "- ${s}"
  done
fi

# stderr 诊断
{
  echo "det_rule: root=$(pwd) files=${FILE_COUNT} discovered_rules=${RULE_COUNT} matches=${MATCH_COUNT} now=${NOW_ISO}"
} >&2

exit 0