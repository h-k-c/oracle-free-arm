#!/usr/bin/env bash
# try-launch.sh — 发起"一次"创建请求，绝不在内部循环
#
# 为什么只发一次：同一租户连续发多规格请求会触发租户级 429（TooManyRequests），
# 反而拖慢整体。重试节奏交给 poll.sh 统一控制。
#
# 用法：
#   try-launch.sh                       默认 VM.Standard.A1.Flex 2 OCPU / 12 GB
#   try-launch.sh --shape VM.Standard.A1.Flex --ocpu 4 --mem 24
#   try-launch.sh --shape VM.Standard.E2.1.Micro
#
# 输出 JSON：
#   {"ok":true,"stage":"made","instance_id":...,"public_ip":...}
#   {"ok":false,"error_code":"OUT_OF_CAPACITY","retryable":true,...}

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_oci

SHAPE="VM.Standard.A1.Flex"
OCPU=2
MEM=12
NAME_PREFIX="${NAME_PREFIX:-oci-arm-free}"

while [ $# -gt 0 ]; do
  case "$1" in
    --shape) SHAPE="$2"; shift 2 ;;
    --ocpu)  OCPU="$2";  shift 2 ;;
    --mem)   MEM="$2";   shift 2 ;;
    --name)  NAME_PREFIX="$2"; shift 2 ;;
    *) shift ;;
  esac
done

TENANCY=$(state_get tenancy)
SUBNET_ID=$(state_get subnet_id)
AD=$(state_get ad)
SSH_PUB=$(state_get ssh_key)

if [ -z "$SUBNET_ID" ] || [ -z "$AD" ]; then
  emit_error "MISSING_STATE" "子网/可用域缺失，先跑 net-up.sh" '["net_up"]'
  exit 1
fi

# ---------- 是否 Flex 形状 ----------
# Flex 需要 --shape-config 且镜像必须是 ARM；E2.1.Micro 是 x86，绝不能复用 ARM 镜像。
FLEX=false
case "$SHAPE" in
  *Flex*) FLEX=true ;;
esac

# ---------- 镜像：按形状取，别拿 ARM 镜像去开 x86 ----------
if $FLEX; then
  IMAGE_ID=$(state_get image_id)
  IMAGE_KEY="image_id"
else
  IMAGE_ID=$(state_get image_id_x86)
  IMAGE_KEY="image_id_x86"
fi
if [ -z "$IMAGE_ID" ] || [ "$IMAGE_ID" = "null" ]; then
  IMAGE_ID=$(resolve_image_id "$SHAPE" "$TENANCY")
  [ -n "$IMAGE_ID" ] && state_set "$IMAGE_KEY" "$IMAGE_ID"
fi
if [ -z "$IMAGE_ID" ]; then
  emit_error "INVALID_PARAM" "拿不到 $SHAPE 的镜像，检查 region 与 API 权限" '["rerun_net_up","check_image_id"]'
  exit 1
fi

# ---------- SSH 公钥 ----------
if [ -z "$SSH_PUB" ] || [ ! -f "$SSH_PUB" ]; then
  KEY="${SSH_KEY:-$HOME/.ssh/oci_free_ed25519}"
  if [ ! -f "$KEY" ]; then
    mkdir -p "$(dirname "$KEY")"
    ssh-keygen -t ed25519 -N "" -C "oracle-free-arm" -f "$KEY" >/dev/null 2>&1
    chmod 600 "$KEY"
  fi
  SSH_PUB="$KEY.pub"
  state_set ssh_key "$SSH_PUB"
fi

# ---------- 构造规格 ----------
if $FLEX; then
  SHAPE_CFG="{\"ocpus\":$OCPU,\"memoryInGBs\":$MEM}"
  HUMAN="$SHAPE ${OCPU}C/${MEM}G"
else
  SHAPE_CFG=""
  OCPU=0; MEM=0
  HUMAN="$SHAPE"
fi

# 名称带时间戳，避免重名冲突
NAME="${NAME_PREFIX}-$(date '+%m%d%H%M%S')"

# ---------- 复用守卫：别再开第二台 ----------
# 上一轮可能已经创建成功，只是没来得及把 id 写进 state（断网/被杀/超时）。
# 轮询的第一次尝试先看一眼有没有同名前缀的活实例，有就直接认领，
# 否则白开一台就是真超额计费。
attempts=$(state_get counters.launch_attempts)
if [ "${attempts:-0}" -eq 0 ]; then
  ADOPT=$(oci compute instance list --compartment-id "$TENANCY" --output json 2>/dev/null \
    | python3 -c '
import json, sys
prefix = sys.argv[1]
try:
    d = json.load(sys.stdin).get("data") or []
except Exception:
    print(""); raise SystemExit
alive = [i for i in d if (i.get("display-name") or "").startswith(prefix)
         and (i.get("lifecycle-state") or "") not in ("TERMINATED", "TERMINATING")]
print(alive[0]["id"] if alive else "")
' "${NAME_PREFIX}-")
  if [ -n "$ADOPT" ]; then
    state_set instance_id "$ADOPT"
    state_set stage launched
    state_history "launch_adopted" "id=$ADOPT"
    emit_json "$(python3 - "$ADOPT" <<'PY'
import json, sys
print(json.dumps({"ok": True, "stage": "launched", "adopted": True,
                  "instance_id": sys.argv[1],
                  "note": "发现已存在的实例，直接认领，没有重复创建",
                  "next": ["status"]}, ensure_ascii=False))
PY
)"
    exit 0
  fi
fi

# ---------- 计数 ----------
attempts=$(( ${attempts:-0} + 1 ))
state_set counters.launch_attempts "$attempts"
state_set shape "$SHAPE"
state_history "launch_try" "$HUMAN attempt=$attempts ad=$AD"

# ---------- 发一次请求 ----------
# 注意：这里绝对不要加 --wait-for-state。
# 创建请求一旦被接受，实例就已经在开了；等 PROVISIONING 超时只会让我们把
# "已经创建" 误判成 "创建失败"，于是下一轮再开一台 —— 免费额度直接超额计费。
LAUNCH_ARGS=(--compartment-id "$TENANCY"
             --availability-domain "$AD"
             --shape "$SHAPE"
             --image-id "$IMAGE_ID"
             --subnet-id "$SUBNET_ID"
             --display-name "$NAME"
             --assign-public-ip true
             --metadata "{\"ssh_authorized_keys\":\"$(cat "$SSH_PUB")\"}"
             --output json)
$FLEX && LAUNCH_ARGS+=(--shape-config "$SHAPE_CFG")

OUT=$(oci compute instance launch "${LAUNCH_ARGS[@]}" 2>&1)

if IID=$(printf '%s' "$OUT" | python3 -c '
import json,sys
try: print((json.load(sys.stdin).get("data") or {}).get("id") or "")
except Exception: print("")
') && [ -n "$IID" ]; then
  state_set instance_id "$IID"
  state_set stage launched
  state_mark_done launch
  state_history "launch_ok" "$HUMAN id=$IID"
  emit_json "$(python3 - "$SHAPE" "$OCPU" "$MEM" "$IID" "$NAME" "$AD" <<'PY'
import json, sys
shape, ocpu, mem, iid, name, ad = sys.argv[1:7]
print(json.dumps({
  "ok": True, "stage": "launched", "shape": shape,
  "ocpu": int(ocpu) or None,
  "memory_gb": int(mem) or None,
  "instance_id": iid, "display_name": name, "ad": ad,
  "note": "creation accepted; lifecycle-state 需要跑 status.sh --refresh 查",
  "next": ["status"],
}, ensure_ascii=False))
PY
)"
  exit 0
fi

# ---------- 失败归一化 ----------
CODE=$(normalize_error "$OUT")
if [ "$CODE" = "RATE_LIMITED" ]; then
  rl=$(state_get counters.rate_limited)
  state_set counters.rate_limited $(( ${rl:-0} + 1 ))
fi
SUG=$(suggestions_for "$CODE")
RETRY=false
is_retryable "$CODE" && RETRY=true
FIRST_LINE=$(printf '%s' "$OUT" | grep -v '^$' | head -1 | cut -c1-200)
state_history "launch_fail" "$CODE $HUMAN"

emit_json "$(python3 - "$CODE" "$RETRY" "$SUG" "$SHAPE" "$OCPU" "$MEM" "$FIRST_LINE" <<'PY'
import json, sys
code, retry, sug, shape, ocpu, mem, line = sys.argv[1:8]
print(json.dumps({
  "ok": False,
  "stage": "launch_failed",
  "shape": shape,
  "ocpu": int(ocpu) or None,
  "memory_gb": int(mem) or None,
  "error_code": code,
  "retryable": retry == "true",
  "suggestion": json.loads(sug),
  "raw_first_line": line,
  "next": ["poll"] if retry == "true" else ["read_references_07"],
}, ensure_ascii=False))
PY
)"
exit 1
