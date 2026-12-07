#!/usr/bin/env bash
# 创建 Always Free 可用的 VCN + Internet Gateway + 路由 + 公网子网
# 幂等：可重复执行，已存在的资源不会重复创建
#
# 用法：
#   export TENANCY=ocid1.tenancy.oc1..xxxx
#   export REGION=ap-singapore-2
#   ./setup-network.sh
set -euo pipefail

: "${TENANCY:?请先设置 TENANCY 环境变量（tenancy OCID）}"
export OCI_CLI_SUPPRESS_FILE_PERMISSIONS_WARNING=True
export SUPPRESS_LABEL_WARNING=True

VCN_NAME="${VCN_NAME:-oci-free-vcn}"
SUBNET_NAME="${SUBNET_NAME:-oci-free-subnet}"
IGW_NAME="${IGW_NAME:-oci-free-igw}"
CIDR_VCN="${CIDR_VCN:-10.0.0.0/16}"
CIDR_SUB="${CIDR_SUB:-10.0.0.0/24}"
ENV_DIR="${HOME}/.config/oracle-free-arm"
ENV_FILE="${ENV_DIR}/env.sh"

mkdir -p "$ENV_DIR" && chmod 700 "$ENV_DIR"

echo "[1/5] 检查 VCN"
VCN_ID=$(oci network vcn list --compartment-id "$TENANCY" --all \
  --query "data[?\"display-name\"=='${VCN_NAME}'].id | [0]" --raw-output 2>/dev/null || true)

if [ -z "$VCN_ID" ] || [ "$VCN_ID" = "null" ]; then
  echo "  创建 VCN ${VCN_NAME}"
  VCN_ID=$(oci network vcn create --compartment-id "$TENANCY" \
    --cidr-block "$CIDR_VCN" --display-name "$VCN_NAME" \
    --dns-label "ocifree" --wait-for-state AVAILABLE \
    --query 'data.id' --raw-output)
fi
echo "  VCN_ID=$VCN_ID"

echo "[2/5] 读取默认路由表 / 安全列表"
RT_ID=$(oci network vcn get --vcn-id "$VCN_ID" --query 'data."default-route-table-id"' --raw-output)
SL_ID=$(oci network vcn get --vcn-id "$VCN_ID" --query 'data."default-security-list-id"' --raw-output)

echo "[3/5] 检查 Internet Gateway"
IGW_ID=$(oci network internet-gateway list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" --all \
  --query "data[?\"display-name\"=='${IGW_NAME}'].id | [0]" --raw-output 2>/dev/null || true)

if [ -z "$IGW_ID" ] || [ "$IGW_ID" = "null" ]; then
  echo "  创建 IGW ${IGW_NAME}"
  IGW_ID=$(oci network internet-gateway create --compartment-id "$TENANCY" \
    --vcn-id "$VCN_ID" --is-enabled true --display-name "$IGW_NAME" \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
echo "  IGW_ID=$IGW_ID"

echo "[4/5] 配置默认路由 0.0.0.0/0 -> IGW"
oci network route-table update --rt-id "$RT_ID" --force \
  --route-rules "[{\"cidrBlock\":\"0.0.0.0/0\",\"networkEntityId\":\"$IGW_ID\"}]" > /dev/null
echo "  完成"

echo "[5/5] 检查子网"
SUB_ID=$(oci network subnet list --compartment-id "$TENANCY" --vcn-id "$VCN_ID" --all \
  --query "data[?\"display-name\"=='${SUBNET_NAME}'].id | [0]" --raw-output 2>/dev/null || true)

if [ -z "$SUB_ID" ] || [ "$SUB_ID" = "null" ]; then
  echo "  创建子网 ${SUBNET_NAME}"
  SUB_ID=$(oci network subnet create --compartment-id "$TENANCY" \
    --vcn-id "$VCN_ID" --cidr-block "$CIDR_SUB" --display-name "$SUBNET_NAME" \
    --route-table-id "$RT_ID" --security-list-ids "[\"$SL_ID\"]" \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
echo "  SUBNET_ID=$SUB_ID"

echo ""
echo "[+] 查询可用域与 ARM 镜像"
AD=$(oci iam availability-domain list --compartment-id "$TENANCY" \
  --query 'data[0].name' --raw-output)

IMAGE_ID=$(oci compute image list --compartment-id "$TENANCY" --all \
  --operating-system "Oracle Linux" --operating-system-version "9" \
  --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC \
  --query 'data[0].id' --raw-output)

cat > "$ENV_FILE" <<ENVEOF
# 由 setup-network.sh 自动生成
TENANCY="$TENANCY"
VCN_ID="$VCN_ID"
SUBNET_ID="$SUB_ID"
AD="$AD"
IMAGE_ID="$IMAGE_ID"
ENVEOF
chmod 600 "$ENV_FILE"

echo ""
echo "✅ 完成"
echo "   AD       = $AD"
echo "   IMAGE_ID = $IMAGE_ID"
echo "   环境文件 = $ENV_FILE"
