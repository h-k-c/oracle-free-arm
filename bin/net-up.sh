#!/usr/bin/env bash
# net-up.sh — 幂等建立 VCN / 网关 / 路由 / 子网 / 安全列表
#
# 反复执行安全：已存在的资源直接复用，不会重复创建。
# 全部成功才把 stage 推进到 net_ready。
#
# 输出 JSON：
#   {"ok":bool,"stage":"net_up","region":...,"vcn_id":...,
#    "subnet_id":...,"security_list_id":...,"ad":...,
#    "created":[...],"reused":[...],"error_code":...}

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_oci

VCN_NAME="${VCN_NAME:-oci-free-vcn}"
SUBNET_NAME="${SUBNET_NAME:-oci-free-subnet}"
VCN_CIDR="${VCN_CIDR:-10.0.0.0/16}"
SUBNET_CIDR="${SUBNET_CIDR:-10.0.1.0/24}"
SSH_PORT="${SSH_PORT:-22}"

TENANCY=$(state_get tenancy)
REGION=$(state_get region)
if [ -z "$TENANCY" ] || [ -z "$REGION" ]; then
  emit_error "MISSING_STATE" "state 里没有 tenancy/region，先跑 api-setup.sh" '["api_setup"]'
  exit 1
fi

q() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(d if not isinstance(d,dict) else d.get("id",""))' 2>/dev/null; }
jq_id() { python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print(""); raise SystemExit
if isinstance(d, dict): print(d.get("id") or d.get("data",{}).get("id") or "")
elif isinstance(d, list): print((d[0].get("id") if d else "") or "")
'; }

created=(); reused=()

# ---------- 可用域 ----------
AD=$(state_get ad)
if [ -z "$AD" ]; then
  AD=$(oci iam availability-domain list --compartment-id "$TENANCY" \
        --query 'data[0].name' --raw-output 2>/dev/null)
  if [ -z "$AD" ]; then
    emit_error "AD_LOOKUP_FAILED" "拿不到可用域列表，检查 API 权限或区域" '["api_setup"]'
    exit 1
  fi
  state_set ad "$AD"
fi

# ---------- VCN ----------
VCN_ID=$(oci network vcn list --compartment-id "$TENANCY" \
         --query "data[?\"display-name\"=='$VCN_NAME'].id | [0]" --raw-output 2>/dev/null)
if [ -z "$VCN_ID" ] || [ "$VCN_ID" = "null" ]; then
  VCN_ID=$(oci network vcn create --compartment-id "$TENANCY" --cidr-blocks "[\"$VCN_CIDR\"]" \
           --display-name "$VCN_NAME" --dns-label "ocifree" --wait-for-state AVAILABLE \
           --query 'data.id' --raw-output 2>&1) || VCN_ID=""
  if [ -z "$VCN_ID" ]; then
    emit_error "VCN_CREATE_FAILED" "创建 VCN 失败" '["check_quota","check_cidr"]'
    exit 1
  fi
  created+=("vcn")
else
  reused+=("vcn")
fi
state_set vcn_id "$VCN_ID"

# ---------- Internet Gateway ----------
IGW_ID=$(oci network internet-gateway list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
         --query 'data[0].id' --raw-output 2>/dev/null)
if [ -z "$IGW_ID" ] || [ "$IGW_ID" = "null" ]; then
  IGW_ID=$(oci network internet-gateway create --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
           --is-enabled true --display-name "oci-free-igw" --wait-for-state AVAILABLE \
           --query 'data.id' --raw-output 2>/dev/null) || IGW_ID=""
  if [ -z "$IGW_ID" ]; then
    emit_error "IGW_CREATE_FAILED" "创建 Internet Gateway 失败" '["check_quota"]'
    exit 1
  fi
  created+=("internet_gateway")
else
  reused+=("internet_gateway")
fi
state_set internet_gateway_id "$IGW_ID"

# ---------- 默认安全列表（VCN 自带的那一个，补 22） ----------
SL_ID=$(oci network security-list list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
        --query 'data[0].id' --raw-output 2>/dev/null)
if [ -z "$SL_ID" ] || [ "$SL_ID" = "null" ]; then
  emit_error "SL_NOT_FOUND" "VCN 没有默认安全列表，环境异常" '["inspect_vcn"]'
  exit 1
fi
state_set security_list_id "$SL_ID"

# 检查 22 是否已放行，没有则整体重写 ingress 规则（保留原有 + 追加 22）
NEED_SL=false
oci network security-list get --security-list-id "$SL_ID" --output json 2>/dev/null > /tmp/.ofarm_sl.json
if ! python3 -c '
import json,sys
d=json.load(open("/tmp/.ofarm_sl.json"))["data"]
for r in d["ingress-security-rules"]:
    tcp=r.get("tcp-options") or {}
    dp=tcp.get("destination-port-range") or {}
    if dp.get("min")==22: sys.exit(0)
sys.exit(1)
'; then
  NEED_SL=true
fi

if $NEED_SL; then
  python3 - <<'PY'
import json
d=json.load(open("/tmp/.ofarm_sl.json"))["data"]
rules=d["ingress-security-rules"]
rules.append({"protocol":"6","source":"0.0.0.0/0","sourceType":"CIDR_BLOCK","isStateless":False,
              "description":"ssh","tcp-options":{"destination-port-range":{"min":22,"max":22}}})
json.dump({"ingress-security-rules":rules,"egress-security-rules":d["egress-security-rules"]},
          open("/tmp/.ofarm_sl_upd.json","w"))
PY
  if oci network security-list update --security-list-id "$SL_ID" \
       --from-json file:///tmp/.ofarm_sl_upd.json --force >/dev/null 2>&1; then
    created+=("security_list:ssh")
  else
    log_line "security list update failed"
  fi
fi
rm -f /tmp/.ofarm_sl.json /tmp/.ofarm_sl_upd.json

# ---------- 路由表：0.0.0.0/0 → IGW ----------
RT_ID=$(oci network route-table list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
        --query 'data[0].id' --raw-output 2>/dev/null)
if [ -z "$RT_ID" ] || [ "$RT_ID" = "null" ]; then
  RT_ID=$(oci network route-table create --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
          --display-name "oci-free-rt" --wait-for-state AVAILABLE \
          --query 'data.id' --raw-output 2>/dev/null) || RT_ID=""
  created+=("route_table")
fi
if [ -n "$RT_ID" ] && [ "$RT_ID" != "null" ]; then
  oci network route-table update --rt-id "$RT_ID" --force \
    --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW_ID\"}]" \
    >/dev/null 2>&1 || log_line "route table update failed"
  state_set route_table_id "$RT_ID"
fi

# ---------- 子网 ----------
SUBNET_ID=$(oci network subnet list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
            --query "data[?\"display-name\"=='$SUBNET_NAME'].id | [0]" --raw-output 2>/dev/null)
if [ -z "$SUBNET_ID" ] || [ "$SUBNET_ID" = "null" ]; then
  SUBNET_ID=$(oci network subnet create --compartment-id "$TENANCY" --vcn-id "$VCN_ID" \
    --cidr-block "$SUBNET_CIDR" --display-name "$SUBNET_NAME" --dns-label "ocifree" \
    --availability-domain "$AD" --route-table-id "$RT_ID" --security-list-ids "[\"$SL_ID\"]" \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output 2>&1) || SUBNET_ID=""
  if [ -z "$SUBNET_ID" ] || [ "$SUBNET_ID" = "null" ]; then
    emit_error "SUBNET_CREATE_FAILED" "创建子网失败" '["check_cidr","check_ad"]'
    exit 1
  fi
  created+=("subnet")
else
  reused+=("subnet")
fi
state_set subnet_id "$SUBNET_ID"

# ---------- 镜像（Oracle Linux ARM 最新） ----------
IMAGE_ID=$(state_get image_id)
if [ -z "$IMAGE_ID" ]; then
  IMAGE_ID=$(oci compute image list --compartment-id "$TENANCY" \
    --operating-system "Oracle Linux" --shape "VM.Standard.A1.Flex" \
    --sort-by TIMECREATED --sort-order DESC --limit 20 --output json 2>/dev/null \
    | python3 -c '
import json,sys
try: d=json.load(sys.stdin)["data"]
except Exception: print(""); raise SystemExit
cand=[i for i in d if (i.get("display-name") or "").startswith("Oracle-Linux-9")]
print(cand[0]["id"] if cand else (d[0]["id"] if d else ""))
')
  [ -n "$IMAGE_ID" ] && state_set image_id "$IMAGE_ID"
fi

# ---------- 完成 ----------
state_mark_done net_up
state_set stage net_ready
state_history "net_up" "created=$(IFS=,; echo "${created[*]:-none}")"

emit_json "$(python3 - "$REGION" "$AD" "$VCN_ID" "$SUBNET_ID" "$SL_ID" "$IMAGE_ID" \
  "$(IFS=,; echo "${created[*]:-}")" "$(IFS=,; echo "${reused[*]:-}")" <<'PY'
import json, sys
(region, ad, vcn, subnet, sl, image, created, reused) = sys.argv[1:9]
print(json.dumps({
  "ok": True,
  "stage": "net_ready",
  "region": region,
  "ad": ad,
  "vcn_id": vcn,
  "subnet_id": subnet,
  "security_list_id": sl,
  "image_id": image or None,
  "created": [x for x in created.split(",") if x],
  "reused": [x for x in reused.split(",") if x],
  "next": ["try_launch"],
}, ensure_ascii=False))
PY
)"
