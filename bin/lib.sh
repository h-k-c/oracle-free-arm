#!/usr/bin/env bash
# 公共库：状态读写、JSON 输出、错误归一化
# 被所有 bin/*.sh source，不单独执行

set -uo pipefail

SKILL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_FILE="${STATE_FILE:-$HOME/.config/oracle-free-arm/state.json}"
STATE_DIR="$(dirname "$STATE_FILE")"
LOG_FILE="${LOG_FILE:-$HOME/.config/oracle-free-arm/run.log}"

export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
export SUPPRESS_LABEL_WARNING=True

# ---------- 状态 ----------

state_init() {
  mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
  if [ ! -f "$STATE_FILE" ]; then
    local tpl="$SKILL_ROOT/state.json"
    if [ -f "$tpl" ]; then
      cp "$tpl" "$STATE_FILE"
    else
      printf '{"version":2,"stage":"env_check","completed":[],"history":[],"counters":{"launch_attempts":0,"rate_limited":0,"shapes_tried":[]}}\n' > "$STATE_FILE"
    fi
    chmod 600 "$STATE_FILE"
  fi
}

state_get() {
  [ -f "$STATE_FILE" ] || { echo ""; return; }
  python3 - "$STATE_FILE" "$1" <<'PY'
import json, sys, functools
path, key = sys.argv[1], sys.argv[2]
try:
    d = json.load(open(path))
except Exception:
    print(""); sys.exit(0)
cur = functools.reduce(
    lambda o, k: (o.get(k) if isinstance(o, dict) else None), key.split("."), d)
if cur is None:
    print("")
elif isinstance(cur, (dict, list)):
    print(json.dumps(cur, ensure_ascii=False))
else:
    print(cur)
PY
}

# state_set <dot.key> <value>   value 会被尝试当成 JSON 解析
state_set() {
  state_init
  python3 - "$STATE_FILE" "$1" "$2" <<'PY'
import json, sys
path, key, raw = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(path))
keys = key.split(".")
cur = d
for k in keys[:-1]:
    cur = cur.setdefault(k, {})
if raw == "null":
    val = None
else:
    try:
        val = json.loads(raw)
    except Exception:
        val = raw
cur[keys[-1]] = val
json.dump(d, open(path, "w"), indent=2, ensure_ascii=False)
PY
}

state_mark_done() {
  state_init
  python3 - "$STATE_FILE" "$1" <<'PY'
import json, sys
path, item = sys.argv[1], sys.argv[2]
d = json.load(open(path))
done = d.setdefault("completed", [])
if item not in done:
    done.append(item)
json.dump(d, open(path, "w"), indent=2, ensure_ascii=False)
PY
}

state_history() {
  state_init
  python3 - "$STATE_FILE" "$1" "$2" <<'PY'
import json, sys, datetime
path, event, detail = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(path))
h = d.setdefault("history", [])
h.append({"ts": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
          "event": event, "detail": detail[:300]})
d["history"] = h[-200:]
json.dump(d, open(path, "w"), indent=2, ensure_ascii=False)
PY
}

# ---------- 输出 ----------

# jesc <string>  → JSON 安全的字符串（不带引号）
jesc() { python3 -c 'import json,sys; print(json.dumps(sys.stdin.read())[1:-1])'; }

# emit_json <json string>
emit_json() { printf '%s\n' "$1"; }

# emit_error <error_code> <message> [suggestions_json]
emit_error() {
  local code="$1" msg="$2" sug="${3:-[]}"
  local esc
  esc=$(printf '%s' "$msg" | jesc)
  emit_json "{\"ok\":false,\"stage\":\"$(state_get stage)\",\"error_code\":\"$code\",\"message\":\"$esc\",\"suggestion\":$sug}"
}

log_line() {
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

# ---------- 错误归一化 ----------

# normalize_error <原始 stderr/stdout>  → 输出错误码
normalize_error() {
  local raw="$1"
  # 顺序很重要：NotFound 必须在 NotAuthorized 之前判。
  # NotAuthorizedOrNotFound 是 OCI 的"看不到即不存在"，绝大多数情况是子网/镜像被删了，
  # 判成 AUTH_ERROR 会让 agent 去翻密钥，白折腾一轮。
  if echo "$raw" | grep -qi "Out of host capacity\|OutOfCapacity\|Out of capacity"; then
    echo "OUT_OF_CAPACITY"
  elif echo "$raw" | grep -qi "TooManyRequests\|too many requests"; then
    echo "RATE_LIMITED"
  elif echo "$raw" | grep -qi "LimitExceeded\|QuotaExceeded\|ServiceLimit"; then
    echo "QUOTA_EXCEEDED"
  elif echo "$raw" | grep -qi "NotFound"; then
    echo "NOT_FOUND"
  elif echo "$raw" | grep -qi "NotAuthenticated\|NotAuthorized\|InvalidParameter.*key\|fingerprint"; then
    echo "AUTH_ERROR"
  elif echo "$raw" | grep -qi "InvalidParameter"; then
    echo "INVALID_PARAM"
  else
    echo "UNKNOWN"
  fi
}

# 每个错误码对应的可执行建议（JSON 数组）
suggestions_for() {
  case "$1" in
    OUT_OF_CAPACITY) echo '["try_lower_shape","try_next_ad","wait","consider_payg"]' ;;
    RATE_LIMITED)    echo '["backoff","reduce_frequency"]' ;;
    QUOTA_EXCEEDED)  echo '["list_existing_instances","delete_unused","check_always_free_limits"]' ;;
    AUTH_ERROR)      echo '["recheck_api_key","verify_fingerprint","rerun_api_setup"]' ;;
    NOT_FOUND)       echo '["rerun_resolve","check_region","check_subnet_id"]' ;;
    INVALID_PARAM)   echo '["check_shape_config","check_image_id","check_subnet_id"]' ;;
    *)               echo '["inspect_raw_error","read_references_07_troubleshooting"]' ;;
  esac
}

# 该错误是否值得重试
is_retryable() {
  case "$1" in
    OUT_OF_CAPACITY|RATE_LIMITED|UNKNOWN) return 0 ;;
    *) return 1 ;;
  esac
}

# resolve_image_id <shape> [tenancy]  → 该形状可用的最新 Oracle Linux 镜像 OCID
# A1.Flex 是 ARM，E2.1.Micro 是 x86 —— 镜像不通用，必须按形状分别解析。
resolve_image_id() {
  local shape="$1" tenancy="${2:-$(state_get tenancy)}"
  [ -n "$tenancy" ] || { echo ""; return; }
  oci compute image list --compartment-id "$tenancy" \
    --operating-system "Oracle Linux" --shape "$shape" \
    --sort-by TIMECREATED --sort-order DESC --limit 20 --output json 2>/dev/null \
  | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin).get("data") or []
except Exception:
    print(""); raise SystemExit
cand = [i for i in d if (i.get("display-name") or "").startswith("Oracle-Linux-9")]
pool = cand or d
print(pool[0]["id"] if pool else "")
'
}

require_oci() {
  if ! command -v oci >/dev/null 2>&1; then
    emit_error "MISSING_DEP" "oci CLI 未安装：brew install oci-cli 或 pip install oci-cli" '["install_oci_cli"]'
    exit 1
  fi
}

require_state() {
  local key="$1" val
  val=$(state_get "$key")
  if [ -z "$val" ]; then
    emit_error "MISSING_STATE" "state 缺少 $key，先跑对应的 setup 脚本" "[\"resolve\",\"net_up\"]"
    exit 1
  fi
  printf '%s' "$val"
}
