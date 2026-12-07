#!/usr/bin/env bash
# status.sh — 一句话说清"现在到哪一步了"
#
# 用法：
#   status.sh            读本地 state，不打 API
#   status.sh --refresh  打 API 刷新实例状态与公网 IP
#
# 输出 JSON：
#   {"ok":true,"stage":...,"instance":{...}|null,"ssh":{...}|null,"next":[...]}

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REFRESH=false
[ "${1:-}" = "--refresh" ] && REFRESH=true
# --refresh 要打 API，没装 CLI 的话静默返回旧 state 比报错更误导人
$REFRESH && require_oci

STAGE=$(state_get stage)
REGION=$(state_get region)
IID=$(state_get instance_id)
IP=$(state_get public_ip)
SHAPE=$(state_get shape)
SSH_KEY=$(state_get ssh_key)
LC_STATE=""; SHAPE_DETAIL=""; USER_NAME=""

if $REFRESH && [ -n "$IID" ]; then
  INFO=$(oci compute instance get --instance-id "$IID" --output json 2>&1)
  if printf '%s' "$INFO" | grep -q '"lifecycle-state"'; then
    read -r LC_STATE SHAPE_DETAIL <<EOF
$(printf '%s' "$INFO" | python3 -c '
import json,sys
d=json.load(sys.stdin)["data"]
sc=d.get("shape-config") or {}
det=f"{sc.get(\"ocpus\",\"\")}C/{sc.get(\"memoryInGBs\",\"\")}G" if sc else (d.get("shape") or "")
print(d.get("lifecycle-state",""), det.replace(" ",""))
')
EOF
    # 公网 IP —— 刚起来的实例 VNIC 可能还没分配好，重试几次比报空强
    NEWIP=""
    tries=0
    while [ -z "$NEWIP" ] && [ "$tries" -lt 3 ]; do
      NEWIP=$(oci compute instance list-vnics --instance-id "$IID" --output json 2>/dev/null \
        | python3 -c '
import json,sys
try: d=json.load(sys.stdin)["data"]
except Exception: print(""); raise SystemExit
for v in d:
    ip=v.get("public-ip")
    if ip: print(ip); break
else: print("")
')
      tries=$((tries + 1))
      [ -z "$NEWIP" ] && [ "$tries" -lt 3 ] && sleep 5
    done
    if [ -n "$NEWIP" ]; then
      IP="$NEWIP"
      state_set public_ip "$NEWIP"
    fi
    # 镜像决定登录用户：Oracle Linux = opc，Ubuntu = ubuntu
    IMG=$(printf '%s' "$INFO" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"].get("image-id") or "")')
    if [ -n "$IMG" ]; then
      OSNAME=$(oci compute image get --image-id "$IMG" --query 'data."operating-system"' --raw-output 2>/dev/null || echo "")
      case "$(printf '%s' "$OSNAME" | tr 'A-Z' 'a-z')" in
        *ubuntu*) USER_NAME="ubuntu" ;;
        *oracle*|*linux*) USER_NAME="opc" ;;
        *) USER_NAME="opc" ;;
      esac
      [ -n "$USER_NAME" ] && state_set ssh_user "$USER_NAME"
    fi
    [ -n "$LC_STATE" ] && [ "$LC_STATE" = "RUNNING" ] && state_set stage running
  fi
fi

# 是否已具备 SSH 条件
ssh_ready=false
[ -n "$IP" ] && [ -n "$SSH_KEY" ] && ssh_ready=true
SSH_KEY_PATH="${SSH_KEY%.pub}"

emit_json "$(python3 - "$STAGE" "$REGION" "$IID" "$IP" "$SHAPE" "$LC_STATE" "$SHAPE_DETAIL" \
  "$SSH_KEY_PATH" "${USER_NAME:-opc}" "$ssh_ready" "$(state_get counters.launch_attempts)" \
  "$(state_get counters.rate_limited)" "$(state_get completed)" <<'PY'
import json, sys
(stage, region, iid, ip, shape, lc, detail, keypath, user, ready, attempts, rl, completed) = sys.argv[1:14]

instance = None
ssh = None
if iid:
    instance = {
        "id": iid,
        "state": lc or "unknown",
        "shape": shape or None,
        "spec": detail or None,
        "public_ip": ip or None,
    }
if ip and ready == "true":
    ssh = {
        "user": user,
        "host": ip,
        "key": keypath,
        "command": f"ssh -i {keypath} {user}@{ip}",
        "note": "中国大陆直连常见不通，需要走代理端口转发",
    }

nxt = []
if not iid:
    nxt = ["poll"]
elif not ip:
    nxt = ["status --refresh"]
elif lc and lc != "RUNNING":
    nxt = ["status --refresh"]
else:
    nxt = ["ssh_check", "install_panel"]

try:
    done = json.loads(completed)
except Exception:
    done = []

print(json.dumps({
    "ok": True,
    "stage": stage or "unknown",
    "region": region or None,
    "instance": instance,
    "ssh": ssh,
    "completed": done,
    "counters": {"launch_attempts": int(attempts or 0), "rate_limited": int(rl or 0)},
    "next": nxt,
}, ensure_ascii=False))
PY
)"
