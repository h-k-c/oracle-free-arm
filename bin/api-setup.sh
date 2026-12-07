#!/usr/bin/env bash
# api-setup.sh — OCI API 密钥的准备与验证
#
# 用法：
#   api-setup.sh          检查现状 + 真实调用验证（推荐先跑这个）
#   api-setup.sh --init   没有密钥时生成一对，并打印需要上传的公钥
#
# 输出 JSON：
#   {"ok":bool,"stage":"api_setup","configured":bool,"authenticated":bool,
#    "tenancy":...,"region":...,"fingerprint":...,"public_key":...,
#    "handoff":{...}|null,"error_code":"..."|null}

set -uo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MODE="check"
[ "${1:-}" = "--init" ] && MODE="init"

OCI_CFG="${OCI_CLI_CONFIG_FILE:-$HOME/.oci/config}"
KEY_DIR="${OCI_KEY_DIR:-$HOME/.oci}"
KEY_FILE="$KEY_DIR/oci_api_key.pem"
PUB_FILE="$KEY_DIR/oci_api_key_public.pem"

pretty_fp() {
  # 把 aa:bb:... 或 aabb... 统一成小写冒号分隔
  printf '%s' "$1" | tr -d ' \r\n' | tr 'A-F' 'a-f'
}

# ---------- 1. 生成密钥（--init 且尚无配置时） ----------
if [ "$MODE" = "init" ] && [ ! -f "$OCI_CFG" ]; then
  if ! command -v oci >/dev/null 2>&1; then
    emit_error "MISSING_DEP" "oci CLI 未安装" '["brew install oci-cli","pip install oci-cli"]'
    exit 1
  fi
  mkdir -p "$KEY_DIR" && chmod 700 "$KEY_DIR"
  if [ ! -f "$KEY_FILE" ]; then
    openssl genrsa -out "$KEY_FILE" 2048 2>/dev/null
    chmod 600 "$KEY_FILE"
    openssl rsa -pubout -in "$KEY_FILE" -out "$PUB_FILE" 2>/dev/null
    chmod 644 "$PUB_FILE"
    log_line "generated api key $KEY_FILE"
  fi
fi

# ---------- 2. 读配置 ----------
configured=false
tenancy=""; region=""; fingerprint=""; key_path=""
if [ -f "$OCI_CFG" ]; then
  tenancy=$(grep -i '^tenancy'     "$OCI_CFG" | head -1 | cut -d= -f2- | tr -d ' \r' || true)
  region=$(grep -i '^region'       "$OCI_CFG" | head -1 | cut -d= -f2- | tr -d ' \r' || true)
  fingerprint=$(grep -i '^fingerprint' "$OCI_CFG" | head -1 | cut -d= -f2- | tr -d ' \r' || true)
  key_path=$(grep -i '^key_file'   "$OCI_CFG" | head -1 | cut -d= -f2- | sed 's/^ *//;s/ *$//' || true)
  key_path="${key_path/#\~/$HOME}"
  if [ -n "$tenancy" ] && [ -n "$region" ] && [ -n "$fingerprint" ] && [ -f "$key_path" ]; then
    configured=true
  fi
fi

# ---------- 3. 真实调用验证 ----------
authenticated=false
raw_err=""
if $configured; then
  if out=$(oci iam region list --output json 2>&1); then
    authenticated=true
    state_set tenancy "$tenancy"
    state_set region  "$region"
    state_set fingerprint "$(pretty_fp "$fingerprint")"
    state_set key_file "$key_path"
    state_mark_done api_setup
    state_set stage api_ready
    state_history "api_setup" "authenticated region=$region"
  else
    raw_err="$out"
    code=$(normalize_error "$out")
    # fingerprint 不等于上传的公钥指纹是最常见的原因，单独提示
    if printf '%s' "$out" | grep -qi "NotAuthenticated"; then
      code="AUTH_ERROR"
    fi
    state_history "api_setup_fail" "$code"
  fi
fi

# ---------- 4. 计算本地公钥指纹，便于人工核对 ----------
local_fp=""
if [ -f "$PUB_FILE" ]; then
  local_fp=$(openssl rsa -pubin -in "$PUB_FILE" -outform DER 2>/dev/null \
             | openssl md5 -c 2>/dev/null | sed 's/.*= *//' | tr 'A-F' 'a-f')
elif [ -f "$KEY_FILE" ]; then
  local_fp=$(openssl rsa -in "$KEY_FILE" -pubout -outform DER 2>/dev/null \
             | openssl md5 -c 2>/dev/null | sed 's/.*= *//' | tr 'A-F' 'a-f')
fi

# ---------- 5. 输出 ----------
emit_json "$(python3 - "$MODE" "$configured" "$authenticated" "$tenancy" "$region" \
  "$fingerprint" "$key_path" "$PUB_FILE" "$local_fp" "$raw_err" <<'PY'
import json, sys
(mode, configured, authenticated, tenancy, region, fp, key_path, pub, local_fp, err) = sys.argv[1:11]

handoff = None
error_code = None

if mode == "init" and configured == "false":
    handoff = {
        "actor": "human",
        "reason": "需要把公钥上传到 Oracle 控制台，API 无法自助完成",
        "steps": [
            "打开 https://cloud.oracle.com → 右上头像 → 我的概要信息",
            "左侧 API 密钥 → 添加 API 密钥 → 粘贴公钥内容",
            "复制生成的指纹，与本脚本 local_fingerprint 对比，必须一致",
            "把指纹和 user OCID 填进 ~/.oci/config 的 fingerprint / user 字段",
        ],
        "public_key_path": pub,
    }
elif configured == "true" and authenticated == "false":
    error_code = "AUTH_ERROR"
    handoff = {
        "actor": "human",
        "reason": "配置存在但调用失败，常见原因是公钥没上传或公钥/私钥不配对",
        "steps": [
            "核对 local_fingerprint 与控制台 API 密钥列表里的指纹是否一致",
            "不一致 → 重新上传 %s" % pub,
            "确认 ~/.oci/config 的 user 字段是用户 OCID，不是租户 OCID",
        ],
        "raw_error_first_line": (err.splitlines() or [""])[0][:200],
    }

# ok 表示"这一步的目标达成了"：真调用验证通过才算 True。
# --init 只生成了密钥、把上传公钥的活交给人工，属于这一阶段的正常结束，也算 True。
# 配置存在但调用失败 → False，别让只看 ok 的 agent 误判成"密钥好了，往下走"。
ok = (authenticated == "true") or (mode == "init" and handoff is not None)

out = {
    "ok": ok,
    "stage": "api_ready" if authenticated == "true" else "api_setup",
    "mode": mode,
    "configured": configured == "true",
    "authenticated": authenticated == "true",
    "tenancy": tenancy or None,
    "region": region or None,
    "fingerprint": fp or None,
    "local_fingerprint": local_fp or None,
    "fingerprint_match": (fp.replace(":", "").lower() == local_fp.replace(":", "").lower())
                          if (fp and local_fp) else None,
    "key_file": key_path or None,
    "public_key_path": pub,
    "handoff": handoff,
    "error_code": error_code,
    "next": ["net_up"] if authenticated == "true" else ["api_setup --init", "hand_to_human"],
}
print(json.dumps(out, ensure_ascii=False))
PY
)"
