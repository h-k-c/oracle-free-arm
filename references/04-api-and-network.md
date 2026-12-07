# ④ API 通道与网络初始化

抢机必须走 API。控制台点一次要十几秒，脚本一轮只要一秒。

## 1. 装 OCI CLI

```bash
# macOS
brew install oci-cli

# 通用
pip install oci-cli

oci --version
```

## 2. 生成 API 密钥对

```bash
mkdir -p ~/.oci && chmod 700 ~/.oci
openssl genrsa -out ~/.oci/oci_api_key.pem 2048
chmod 600 ~/.oci/oci_api_key.pem
openssl rsa -pubout -in ~/.oci/oci_api_key.pem -out ~/.oci/oci_api_key_public.pem

# 指纹（上传公钥后会显示，用来核对）
openssl rsa -pubout -outform DER -in ~/.oci/oci_api_key.pem 2>/dev/null | openssl md5 -c
```

## 3. 上传公钥

```
控制台 → 右上角用户菜单 → 我的概要信息
  → Tokens and keys 标签 → API keys → Add API key
  → 选「Paste a public key」
  → 粘贴 oci_api_key_public.pem 的全部内容（含 BEGIN/END 行）
  → Add
```

添加成功后，列表里会出现指纹 + 创建时间。**核对指纹是否和你本地算的一致。**

## 4. 拿 OCID

| 需要什么 | 在哪拿 |
|---|---|
| User OCID | 我的概要信息页面的 `OCID` 字段 |
| Tenancy OCID | `https://cloud.oracle.com/tenancy` 页面上的 OCID |
| 主区域标识 | 页面 URL 里的 `region=` 参数，如 `ap-singapore-2` |

## 5. 写配置

```ini
# ~/.oci/config
[DEFAULT]
user=ocid1.user.oc1..xxxxxxxx
fingerprint=aa:bb:cc:dd:...
key_file=/Users/YOU/.oci/oci_api_key.pem
tenancy=ocid1.tenancy.oc1..xxxxxxxx
region=ap-singapore-2
```

```bash
chmod 600 ~/.oci/config
oci iam region list    # 能返回数据就说明鉴权通了
```

常见报错：

- `Permissions on ~/.oci/config are too open` → 忘了 chmod 600，实际能跑但会警告
- `ServiceError`（无 message）→ 多数是权限问题被警告挡住，先 chmod 再重试
- `NotAuthenticated` → 指纹或公钥不匹配，重新上传

## 6. 建网络

Always Free 的 VCN 免费，但**不建就开不了有公网 IP 的实例**。

```bash
bin/net-up.sh
```

脚本是幂等的，重复跑不会重复创建（返回 `created` / `reused` 两个数组，一眼看出哪些是新建的）。它会做：

```
VCN (10.0.0.0/16)
  → Internet Gateway
  → 默认路由表 0.0.0.0/0 → IGW
  → 公网子网 (10.0.0.0/24)
  → 把 TENANCY / SUBNET_ID / AD / IMAGE_ID 写进环境文件
```

跑完会生成 `~/.config/oracle-free-arm/env.sh`，后续脚本都 source 它。

## 7. 确认可用域与镜像

```bash
source ~/.config/oracle-free-arm/env.sh

# 可用域（很多区域只有一个 AD）
oci iam availability-domain list --compartment-id "$TENANCY" --query "data[].name"

# ARM 镜像
oci compute image list --compartment-id "$TENANCY" \
  --operating-system "Oracle Linux" --operating-system-version "9" \
  --shape VM.Standard.A1.Flex \
  --sort-by TIMECREATED --sort-order DESC \
  --query "data[0].{name:\"display-name\",id:id}"
```

镜像 OCID 是**区域相关**的，换区域必须重新查。

## 8. SSH 密钥

```bash
ssh-keygen -t ed25519 -f ~/.ssh/oracle_free -N "" -C "oracle-free"
```

公钥在开实例时通过 metadata 注入：

```json
{"ssh_authorized_keys": "ssh-ed25519 AAAA... comment"}
```

## 注意

- **API 私钥等于账号的完全控制权**（除 MFA 外的所有 API 操作）。不要提交到 git，不要放到不可信的机器上
- 如果要把抢机脚本放到另一台机器上跑，只传私钥，不传密码和 MFA 密钥
- `.gitignore` 里务必排除 `*.pem`、`*.key`、`config`、`env.sh`
