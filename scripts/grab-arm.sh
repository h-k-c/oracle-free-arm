#!/usr/bin/env bash
# Oracle Cloud Always Free ARM (VM.Standard.A1.Flex) 抢机脚本
#
# 设计要点：
#   - 每轮只发 1 个请求（Oracle 的限流是按租户算的，一轮多发必被 429）
#   - 规格轮换 4C24G -> 3C18G -> 2C12G -> 1C6G
#   - 遇 429 自动长退避
#   - 命中即写 id 并退出
#   - 只在 Always Free 额度内操作
#
# 前置：先跑 setup-network.sh 生成 env.sh
# 用法：./grab-arm.sh
#   环境变量：INTERVAL=300 BACKOFF=900 MAX_HOURS=24
set -uo pipefail

ENV_FILE="${HOME}/.config/oracle-free-arm/env.sh"
LOG="${HOME}/.config/oracle-free-arm/grab.log"
PUBKEY="${PUBKEY:-$HOME/.ssh/oracle_free.pub}"
INSTANCE_NAME="${INSTANCE_NAME:-oci-free-arm}"

INTERVAL="${INTERVAL:-300}"
BACKOFF="${BACKOFF:-900}"
MAX_HOURS="${MAX_HOURS:-24}"

export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
export SUPPRESS_LABEL_WARNING=True

if [ ! -f "$ENV_FILE" ]; then
  echo "找不到 $ENV_FILE，请先运行 setup-network.sh" >&2
  exit 1
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

if [ ! -f "$PUBKEY" ]; then
  echo "找不到公钥 $PUBKEY，可用 PUBKEY=... 指定" >&2
  exit 1
fi

# OCPU 内存 组合，按优先级
CONFIGS=("4 24" "3 18" "2 12" "1 6")
IDX=0
START=$(date +%s)

log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }

log "=== 启动抢机 ==="
log "    AD=$AD"
log "    间隔=${INTERVAL}s  429退避=${BACKOFF}s  上限=${MAX_HOURS}h"
log "    规格轮换: 4C24G -> 3C18G -> 2C12G -> 1C6G"

while : ; do
  NOW=$(date +%s)
  if (( NOW - START > MAX_HOURS * 3600 )); then
    log "达到时间上限，退出。"
    exit 1
  fi

  read -r OCPU MEM <<< "${CONFIGS[$IDX]}"
  IDX=$(( (IDX + 1) % ${#CONFIGS[@]} ))

  OUT=$(oci compute instance launch \
    --compartment-id "$TENANCY" \
    --availability-domain "$AD" \
    --shape "VM.Standard.A1.Flex" \
    --shape-config "{\"ocpus\":$OCPU,\"memoryInGBs\":$MEM}" \
    --image-id "$IMAGE_ID" \
    --subnet-id "$SUBNET_ID" \
    --assign-public-ip true \
    --display-name "$INSTANCE_NAME" \
    --metadata "{\"ssh_authorized_keys\":\"$(cat "$PUBKEY")\"}" \
    --query 'data.id' --raw-output 2>&1)

  if [[ "$OUT" == ocid1.instance.* ]]; then
    log "🎉 成功！${OCPU}C${MEM}G  实例: $OUT"
    echo "$OUT" > "${HOME}/.config/oracle-free-arm/instance.id"
    exit 0
  fi

  if echo "$OUT" | grep -qi "TooManyRequests\|too many requests"; then
    log "${OCPU}C${MEM}G 被限流(429)，退避 $((BACKOFF/60)) 分钟"
    sleep "$BACKOFF"
    continue
  elif echo "$OUT" | grep -qi "Out of host capacity\|Out of capacity"; then
    log "${OCPU}C${MEM}G 无容量"
  elif echo "$OUT" | grep -qi "LimitExceeded\|QuotaExceeded"; then
    log "${OCPU}C${MEM}G 超出免费额度（是否已有一台实例？）"
  else
    log "${OCPU}C${MEM}G 其他错误: $(echo "$OUT" | tr '\n' ' ' | cut -c1-200)"
  fi

  sleep "$INTERVAL"
done
