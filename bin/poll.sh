#!/usr/bin/env bash
# poll.sh — 有节奏地反复尝试创建，直到成功或超时
#
# 节奏设计（来自实测教训）：
#   · 一轮只发一个请求，绝不并发
#   · OUT_OF_CAPACITY → 指数退避（20s → 40s → … 上限 max-delay）
#   · RATE_LIMITED    → 强制长退避（默认 900s），这是租户级惩罚，硬顶会更久
#   · 每轮可以换一个更小的规格（--ramp），小规格更容易抢到
#
# 用法：
#   poll.sh                            # 2C12G，最久 30 分钟
#   poll.sh --ramp                     # 4C24G → 3C18G → 2C12G 逐级降
#   poll.sh --max-minutes 120 --stream # 每轮打一行 JSON
#
# 输出：单行 JSON 汇总（--stream 时每轮一行，最后一行是 summary）

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MAX_MINUTES=30
BASE_DELAY=20
MAX_DELAY=600
RATE_LIMIT_DELAY=900
STREAM=false
RAMP=false
SHAPES=()

while [ $# -gt 0 ]; do
  case "$1" in
    --max-minutes) MAX_MINUTES="$2"; shift 2 ;;
    --base-delay)  BASE_DELAY="$2"; shift 2 ;;
    --max-delay)   MAX_DELAY="$2"; shift 2 ;;
    --rate-limit-delay) RATE_LIMIT_DELAY="$2"; shift 2 ;;
    --stream) STREAM=true; shift ;;
    --ramp)   RAMP=true; shift ;;
    --shapes) shift; while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do SHAPES+=("$1"); shift; done ;;
    *) shift ;;
  esac
done

# 若已有实例，直接返回，避免开第二台
EXISTING=$(state_get instance_id)
if [ -n "$EXISTING" ]; then
  emit_json "{\"ok\":true,\"stage\":\"already_launched\",\"instance_id\":\"$EXISTING\",\"next\":[\"status\"]}"
  exit 0
fi

# 默认阶梯：从大到小。用户只想一台时可以只给 2C12G。
if [ ${#SHAPES[@]} -eq 0 ]; then
  if $RAMP; then
    SHAPES=("VM.Standard.A1.Flex:4:24" "VM.Standard.A1.Flex:3:18" "VM.Standard.A1.Flex:2:12")
  else
    SHAPES=("VM.Standard.A1.Flex:2:12")
  fi
fi

DEADLINE=$(( $(date +%s) + MAX_MINUTES * 60 ))
round=0
delay=$BASE_DELAY
idx=0
last_code="NONE"

state_set stage polling
state_history "poll_start" "shapes=${SHAPES[*]} max=${MAX_MINUTES}m"

while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  round=$((round + 1))
  spec="${SHAPES[$idx]}"
  IFS=':' read -r sh oc mu <<< "$spec"
  if [ -z "$mu" ]; then mu=0; fi

  if [ "$sh" = "VM.Standard.A1.Flex" ]; then
    RES=$(bash "$SKILL_ROOT/bin/try-launch.sh" --shape "$sh" --ocpu "$oc" --mem "$mu")
  else
    RES=$(bash "$SKILL_ROOT/bin/try-launch.sh" --shape "$sh")
  fi

  okflag=$(printf '%s' "$RES" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("ok"))
except Exception: print("False")')

  $STREAM && printf '%s\n' "{\"round\":$round,\"delay_next\":$delay,\"result\":$RES}"

  if [ "$okflag" = "True" ]; then
    bash "$SKILL_ROOT/bin/status.sh" --refresh >/dev/null 2>&1 || true
    emit_json "$(python3 - "$round" "$sh" "$oc" "$mu" "$RES" <<'PY'
import json, sys
round_, sh, oc, mu, res = sys.argv[1:6]
r = json.loads(res)
print(json.dumps({
  "ok": True, "stage": "launched", "rounds": int(round_),
  "shape": sh, "ocpu": int(oc), "memory_gb": int(mu),
  "instance_id": r.get("instance_id"),
  "next": ["status"],
}, ensure_ascii=False))
PY
)"
    exit 0
  fi

  last_code=$(printf '%s' "$RES" | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("error_code","UNKNOWN"))
except Exception: print("UNKNOWN")')

  # 换小规格：只在 A1 阶梯里轮换
  if $RAMP && [ "$sh" = "VM.Standard.A1.Flex" ] && [ $((idx + 1)) -lt ${#SHAPES[@]} ]; then
    idx=$((idx + 1))
  elif $RAMP; then
    idx=0   # 到底了从头再来
  fi

  case "$last_code" in
    RATE_LIMITED)
      delay=$RATE_LIMIT_DELAY
      idx=0   # 429 后退回大规格区，重新排队
      ;;
    OUT_OF_CAPACITY)
      delay=$(( delay * 2 ))
      [ "$delay" -gt "$MAX_DELAY" ] && delay=$MAX_DELAY
      ;;
    QUOTA_EXCEEDED|AUTH_ERROR|NOT_FOUND|INVALID_PARAM)
      emit_json "$(python3 - "$last_code" "$round" "$RES" <<'PY'
import json, sys
code, round_, res = sys.argv[1:4]
print(json.dumps({
  "ok": False, "stage": "poll_aborted", "rounds": int(round_),
  "error_code": code, "retryable": False,
  "reason": "这一类错误重试无意义，需要人工处理",
  "next": ["read_references_07_troubleshooting"], "last_result": json.loads(res),
}, ensure_ascii=False))
PY
)"
      exit 1
      ;;
    *)
      delay=$(( delay * 2 ))
      [ "$delay" -gt "$MAX_DELAY" ] && delay=$MAX_DELAY
      ;;
  esac

  # 剩余时间不够就不要再睡
  remain=$(( DEADLINE - $(date +%s) ))
  [ "$delay" -gt "$remain" ] && break
  log_line "poll round=$round code=$last_code sleep=${delay}s"
  sleep "$delay"
done

state_history "poll_timeout" "rounds=$round last=$last_code"
emit_json "$(python3 - "$round" "$last_code" "$MAX_MINUTES" <<'PY'
import json, sys
round_, code, mx = sys.argv[1:4]
print(json.dumps({
  "ok": False, "stage": "poll_timeout", "rounds": int(round_),
  "minutes": int(mx), "error_code": code, "retryable": True,
  "suggestion": ["extend_max_minutes", "switch_to_amd_micro",
                 "try_other_region_but_only_home_region_is_free", "consider_payg"],
  "next": ["poll_again"],
}, ensure_ascii=False))
PY
)"
exit 1
