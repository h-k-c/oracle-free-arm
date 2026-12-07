#!/usr/bin/env bash
# doctor.sh — 环境体检，输出结构化 JSON
#
# 用途：在任何操作前跑一次，判断"现在这台机器、这条出口 IP 能不能干活"。
# 关键结论只有一个：出口 IP 是住宅还是机房。注册必须住宅，API 调用无所谓。
#
# 输出：
#   {"ok":bool,"stage":"env_check","checks":{...},"next":[...],"blocking":[...]}

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
state_init

TIMEZONE=$(date '+%Z %z' 2>/dev/null || echo "unknown")
TZ_NAME=$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||' || echo "")

# ---------- OCI CLI ----------
oci_ok=false; oci_version=""
if command -v oci >/dev/null 2>&1; then
  oci_ok=true
  oci_version=$(oci --version 2>/dev/null | head -1 | tr -d '\r')
fi

# ---------- ~/.oci/config ----------
cfg_ok=false; cfg_tenancy=""; cfg_region=""; cfg_fingerprint=""; cfg_key=""
OCI_CFG="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
if [ -f "$OCI_CFG" ]; then
  cfg_ok=true
  cfg_tenancy=$(grep -i '^tenancy' "$OCI_CFG" | head -1 | cut -d= -f2- | tr -d ' ' || true)
  cfg_region=$(grep -i '^region'  "$OCI_CFG" | head -1 | cut -d= -f2- | tr -d ' ' || true)
  cfg_fingerprint=$(grep -i '^fingerprint' "$OCI_CFG" | head -1 | cut -d= -f2- | tr -d ' \r' || true)
  cfg_key=$(grep -i '^key_file' "$OCI_CFG" | head -1 | cut -d= -f2- | sed 's/^ *//;s/ *$//' || true)
  cfg_key="${cfg_key/#\~/$HOME}"
  [ -f "$cfg_key" ] || cfg_key=""
fi

# ---------- SSH 公钥 ----------
ssh_ok=false; ssh_path=""
for k in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_rsa.pub"; do
  if [ -f "$k" ]; then ssh_ok=true; ssh_path="$k"; break; fi
done

# ---------- 代理 ----------
proxy_env=""
for v in HTTP_PROXY http_proxy ALL_PROXY all_proxy; do
  val="${!v:-}"
  if [ -n "$val" ]; then proxy_env="$val"; break; fi
done

# macOS 的系统代理不在环境变量里，用 scutil 读
if [ -z "$proxy_env" ] && command -v scutil >/dev/null 2>&1; then
  _p=$(scutil --proxy 2>/dev/null)
  _h=$(printf '%s' "$_p" | awk '/HTTPProxy/{print $3}')
  _pt=$(printf '%s' "$_p" | awk '/HTTPPort/{print $3}')
  if [ -n "$_h" ] && [ -n "$_pt" ]; then
    proxy_env="http://$_h:$_pt"
  else
    _h=$(printf '%s' "$_p" | awk '/SOCKSProxy/{print $3}')
    _pt=$(printf '%s' "$_p" | awk '/SOCKSPort/{print $3}')
    [ -n "$_h" ] && [ -n "$_pt" ] && proxy_env="socks5://$_h:$_pt"
  fi
fi
proxy_reachable=false
if [ -n "$proxy_env" ]; then
  local_host=$(printf '%s' "$proxy_env" | sed -E 's|^[a-z]+://||; s|/.*$||; s|.*@||')
  ph=${local_host%%:*}; pp=${local_host##*:}
  [ "$pp" = "$ph" ] && pp=80
  # -w 在 BSD nc 和 GNU netcat 上都表示超时；-G 只有 BSD（macOS）认，别用
  if nc -z -w 3 "$ph" "$pp" >/dev/null 2>&1; then proxy_reachable=true; fi
fi

# ---------- 出口 IP 归属 ----------
# 依次尝试：直连 → 走代理。任一成功即记录。
fetch_ipinfo() {
  local extra="$1"
  # shellcheck disable=SC2086
  curl -s $extra --max-time 8 "http://ip-api.com/json/?fields=status,country,countryCode,as,isp,query" 2>/dev/null
}

IP_JSON=""; IP_MODE="direct"
if ! IP_JSON=$(fetch_ipinfo ""); then IP_JSON=""; fi
if [ -z "$IP_JSON" ] || ! printf '%s' "$IP_JSON" | grep -q '"status":"success"'; then
  if [ -n "$proxy_env" ]; then
    IP_JSON=$(fetch_ipinfo "--proxy $proxy_env") || IP_JSON=""
    [ -n "$IP_JSON" ] && IP_MODE="proxy"
  fi
fi

ip=""; ip_country=""; ip_cc=""; ip_asn=""; ip_isp=""; egress_class="unknown"
if [ -n "$IP_JSON" ] && printf '%s' "$IP_JSON" | grep -q '"status":"success"'; then
  read -r ip ip_country ip_cc ip_asn ip_isp <<EOF
$(printf '%s' "$IP_JSON" | python3 -c '
import json,sys
d=json.load(sys.stdin)
asn=(d.get("as") or "").split(" ")[0]
print(d.get("query","-"), d.get("country","-"), d.get("countryCode","-"), asn or "-", (d.get("isp") or "-").replace(" ","_"))
')
EOF
fi

# 判定机房 / 住宅 —— 只看 ASN 关键词，保守判：命中即机房
case "$(printf '%s' "$ip_isp $ip_asn" | tr 'A-Z' 'a-z')" in
  *microsoft*|*amazon*|*google*|*alibaba*|*tencent*|*cloudflare*|*digitalocean*|\
  *vultr*|*linode*|*ovh*|*hetzner*|*oracle*|*leaseweb*|*choopa*|*m247*|*datacamp*|*contabo*)
    egress_class="datacenter" ;;
  *unicom*|*telecom*|*mobile*|*broadband*|*comcast*|*verizon*|*charter*|*dtag*|*ntt*)
    egress_class="residential" ;;
  "")
    egress_class="unknown" ;;
  *)
    egress_class="likely_residential" ;;
esac

# ---------- 决策 ----------
blocking=(); next=()

$oci_ok        || blocking+=("oci_cli_missing")
$cfg_ok        || next+=("api_setup")
$ssh_ok        || next+=("ssh_keygen")
[ "$egress_class" = "datacenter" ] && next+=("warn_datacenter_ip")

# 阶段推进：环境齐了就能往下走
if $oci_ok && $cfg_ok; then
  if [ -z "$(state_get vcn_id)" ] || [ -z "$(state_get subnet_id)" ]; then
    next+=("net_up")
  elif [ -z "$(state_get instance_id)" ]; then
    next+=("try_launch")
  else
    next+=("status")
  fi
fi

state_set stage env_check
state_history "doctor" "egress=$egress_class ip=$ip mode=$IP_MODE"

# ---------- 输出 ----------
# bash 3.2（macOS 自带）在 set -u 下对空数组展开很挑剔，先拼成字符串再传
blocking_raw=""; [ ${#blocking[@]} -gt 0 ] && blocking_raw=$(printf '%s\n' "${blocking[@]}")
next_raw="";     [ ${#next[@]} -gt 0 ]     && next_raw=$(printf '%s\n' "${next[@]}")

python3 - "$oci_ok" "$oci_version" "$cfg_ok" "$cfg_tenancy" "$cfg_region" "$cfg_fingerprint" "$ssh_ok" "$ssh_path" \
         "$proxy_env" "$proxy_reachable" "$IP_MODE" "$ip" "$ip_country" "$ip_cc" "$ip_asn" "$ip_isp" "$egress_class" \
         "$TIMEZONE" "$TZ_NAME" "$blocking_raw" "$next_raw" <<'PY'
import json, sys
(a_ok, a_ver, c_ok, c_ten, c_reg, c_fp, s_ok, s_path,
 px_env, px_up, m_mode, i_ip, i_ctry, i_cc, i_asn, i_isp, e_class,
 tz, tz_name, blocking, nxt) = sys.argv[1:22]

def lst(raw):
    return [x for x in raw.split("\n") if x.strip()]

out = {
    "ok": True,
    "stage": "env_check",
    "checks": {
        "oci_cli":   {"ok": a_ok == "true", "version": a_ver or None},
        "oci_config":{"ok": c_ok == "true", "tenancy": c_ten or None,
                      "region": c_reg or None, "fingerprint": c_fp or None},
        "ssh_key":   {"ok": s_ok == "true", "path": s_path or None},
        "proxy":     {"env": px_env or None, "reachable": px_up == "true"},
        "egress":    {"mode": m_mode, "ip": i_ip or None, "country": i_ctry or None,
                      "country_code": i_cc or None, "asn": i_asn or None,
                      "isp": i_isp or None, "class": e_class},
        "locale":    {"tz": tz, "tz_name": tz_name or None},
    },
    "blocking": lst(blocking),
    "next": lst(nxt),
    "verdict": (
        "ready" if a_ok == "true" and c_ok == "true" and not lst(blocking)
        else "needs_fix"
    ),
    "note": (
        "注册页必须住宅 IP，API 调用可走代理"
        if e_class == "datacenter"
        else None
    ),
}
print(json.dumps(out, ensure_ascii=False))
PY
