---
name: oracle-free-arm
description: 从零拿到 Oracle Cloud Always Free ARM 实例（A1.Flex）。覆盖环境体检、API 密钥、VCN 组网、容量抢注、状态查询全流程。所有脚本输出结构化 JSON，Agent 按 `error_code` 决策，支持中断续跑。当用户说"甲骨文免费服务器/白嫖 ARM/Oracle 云 ABC/Out of capacity"时使用。
---

# Oracle Always Free ARM

把"注册甲骨文 → 拿到 4C24G 免费 ARM 机器"这件事拆成可断点续跑的状态机，每一步都吐 JSON，让 Agent 不用猜。

## 先说清楚：什么保证不了

这个 skill 能做的：

- ✅ 把 90% 的机械劳动脚本化（组网、密钥、抢机、重试节奏）
- ✅ 把每次失败的原始错误归一化成可决策的错误码
- ✅ 中断之后接着跑，不重复建资源

这个 skill 做不到：

- ❌ 保证一定注册成功（hCaptcha、风控、ABC 都可能挡你）
- ❌ 保证一定抢到容量（热门区域常年 `OutOfCapacity`，这是 Oracle 的问题不是脚本的问题）
- ❌ 绕过任何验证码、跳过 MFA、伪造身份
- ❌ 保证免费（错配规格/错选区域/超额会真扣钱）

**承诺不了的事一开始就说明白，比事后解释强。**

---

## 四条铁律

违反其中任何一条，账号大概率活不过一周。

### 1. 注册必须用住宅 IP

注册页会检测 `masking one's location or identity`。机房 IP（AWS、Azure、任何 VPS、任何公共代理）当场被拦。

```bash
# 先体检，看出口 IP 分类
bin/doctor.sh | jq '.checks.egress'
```

`class` 必须是 `residential` 或 `likely_residential`。是 `datacenter` 就**先关代理**再继续。

**但 API 调用无所谓** —— 后面所有 `oci` 命令走代理完全没问题，甚至更快。

### 2. 主区域选完不能改，且只有主区域免费

注册时选的那个区域（Home Region）是永久的。Always Free 额度**只在主区域生效**，跨区建实例 = 真扣钱。

主流选择：

| 区域 | 抢到 A1 的难度 | 说明 |
|---|---|---|
| Singapore West | 中 | 中国用户常见选择，延迟可接受 |
| Tokyo / Osaka | 高 | 抢的人多 |
| Frankfurt / Zurich | 中高 | |
| Ashburn / Phoenix | 低 | 但延迟 200ms+ |
| Mumbai | 低 | 延迟尚可 |

不要为了"好抢"去改主区域 —— 改不了。

### 3. 不绕验证

hCaptcha 由**人手点**。自动化刷注册页会直接进黑名单，且违反 Oracle ToS。脚本到这里就停，把活交给人。

### 4. 额度是算出来的，不是猜的

Always Free 的 A1 额度（每租户）：

```
4 OCPU × 730 小时 = 2920 OCPU·小时  < 3000  ← 上限
24 GB 内存 × 730 小时 = 17520 GB·小时 < 18000
200 GB 块存储
```

换算成"同时跑几台"：

| 配置 | 能否同时跑 | 说明 |
|---|---|---|
| 1 台 4C24G | ✅ 刚好用满 | 最省管理成本 |
| 2 台 2C12G | ✅ 刚好用满 | 冗余好，单台挂了不影响 |
| 1 台 4C24G + 1 台 2C12G | ❌ 超额 | 会开始计费 |
| 3 台 2C12G | ❌ 超额 | 36GB 内存超标 |

另外 `VM.Standard.E2.1.Micro`（AMD，1C1G）有**独立的 2 台额度**，不占 A1 的份额。抢不到 A1 时可以拿它顶着。

---

## 快速开始

```bash
cd oracle-free-arm

bin/doctor.sh          # ① 体检：IP 分类、OCI CLI、配置、SSH 密钥
bin/api-setup.sh       # ② API 密钥：检查并真调用验证
bin/net-up.sh          # ③ 组网：VCN / IGW / 路由 / 子网（幂等）
bin/poll.sh --ramp     # ④ 抢机：4C24 → 3C18 → 2C12 逐级降，最久 30 分钟
bin/status.sh --refresh  # ⑤ 查结果：实例状态 + 公网 IP + SSH 命令
```

每一步都会打印一行 JSON。把 `next` 字段当下一条命令，就是完整流程。

---

## 状态机

`state.json` 记录进度，默认在 `~/.config/oracle-free-arm/state.json`（权限 600）。中断后重跑不会重复建资源。

```
env_check ──► api_ready ──► net_ready ──► polling ──► launched ──► running
    │             │             │            │
    └── doctor    └── api-setup └── net-up   └── poll/try-launch
```

`stage` 只能前进，`completed` 记录已完成的关键节点：

```json
{
  "stage": "running",
  "completed": ["api_setup", "net_up", "launch"],
  "counters": { "launch_attempts": 137, "rate_limited": 2 }
}
```

**续跑规则**：任何时候直接跑 `status.sh`，看 `next` 数组，从那里继续。

---

## JSON 协议

所有脚本统一信封：

```json
{
  "ok": true,
  "stage": "net_ready",
  ...各脚本自己的字段...,
  "next": ["try_launch"]
}
```

失败时：

```json
{
  "ok": false,
  "stage": "launch_failed",
  "error_code": "OUT_OF_CAPACITY",
  "retryable": true,
  "suggestion": ["try_lower_shape", "try_next_ad", "wait"]
}
```

**Agent 只需要看 `ok` / `error_code` / `retryable` / `next` 四个字段**，其余是给人看细节的。

### 错误码表

| error_code | 含义 | retryable | 该怎么办 |
|---|---|---|---|
| `OUT_OF_CAPACITY` | 该 AD 没容量 | ✅ | 退避重试，或换小规格 |
| `RATE_LIMITED` | 租户级 429 | ✅ | **强退避 900s**，别硬顶 |
| `QUOTA_EXCEEDED` | 超过免费额度 | ❌ | 列出现有实例，删掉不用的 |
| `AUTH_ERROR` | 密钥/指纹不对 | ❌ | 核对指纹，重跑 `api-setup` |
| `NOT_FOUND` | 资源被删了 | ❌ | 重跑 `net-up` 补 |
| `INVALID_PARAM` | 参数错误 | ❌ | 查 image/subnet/shape 配置 |
| `MISSING_STATE` | state 缺字段 | ❌ | 跑上一个阶段的脚本 |
| `MISSING_DEP` | 缺 oci CLI | ❌ | `pip install oci-cli` |

---

## 决策树

抢机失败时，按这个顺序想，不要乱试：

```
拿到 error_code
│
├─ OUT_OF_CAPACITY
│   ├─ 一轮只发一个请求（脚本已保证）
│   ├─ 退避：20s → 40s → 80s → … → 600s 封顶
│   ├─ 换小规格：4C24 → 3C18 → 2C12（更容易抢到）
│   ├─ 换 AD：新加坡西只有 AD-1，没法换
│   └─ 实在抢不到 → `bin/poll.sh --ramp --with-micro`
│      E2.1.Micro（AMD 1C1G）有独立的 2 台免费额度，不占 A1 份额。
│      想只开它：`bin/poll.sh --shapes VM.Standard.E2.1.Micro`
│
├─ RATE_LIMITED  ← 这个最容易被忽略
│   └─ 说明前面发太快了。强制睡 900s，别缩短
│
├─ QUOTA_EXCEEDED
│   ├─ oci compute instance list 看现有实例
│   ├─ 有没有忘了关的？删掉
│   └─ 算一下是不是超过 4C24G / 200GB
│
└─ AUTH_ERROR
    ├─ 比对 bin/api-setup.sh 输出的 local_fingerprint
    └─ 不一致 → 公钥没上传对，或 ~/.oci/config 的 user 填成 tenancy 了
```

---

## 人机交接协议

有些步骤脚本做不了，必须交给人。交接时**说清楚三件事**：交给谁、做什么、做完怎么验证。

### 必须人工的环节

| 环节 | 为什么 | 交给谁 |
|---|---|---|
| hCaptcha | 反自动化，脚本解=违规 | 真人点 |
| 手机/邮箱验证码 | 设备持有者 | 真人 |
| 信用卡预授权 | 支付凭证 | 真人 |
| 上传 API 公钥 | 无凭证时鸡生蛋 | 真人粘贴 |
| MFA 绑定 | 需要物理设备 | 真人扫码 |

`api-setup.sh --init` 会返回 `handoff` 对象：

```json
{
  "handoff": {
    "actor": "human",
    "reason": "需要把公钥上传到 Oracle 控制台，API 无法自助完成",
    "steps": ["打开控制台 → 我的概要信息 → API 密钥 → 添加", "..."],
    "public_key_path": "/Users/xxx/.oci/oci_api_key_public.pem"
  }
}
```

**Agent 的行为准则**：看到 `handoff` 就立刻停下来输出 `steps`，不要试图自己绕过去。交接完等用户回话，再跑 `api-setup.sh` 验证。

---

## 脚本清单

| 脚本 | 干什么 | 幂等 |
|---|---|---|
| `bin/lib.sh` | 状态读写、JSON 输出、错误归一化 | — |
| `bin/doctor.sh` | 环境体检，判断出口 IP 能不能干活 | ✅ |
| `bin/api-setup.sh` | 生成/验证 API 密钥，真调用一次确认可用 | ✅ |
| `bin/net-up.sh` | VCN / IGW / 路由 / 子网 / 安全列表 | ✅ |
| `bin/try-launch.sh` | 发**一次**创建请求，绝不内部循环 | 会新建实例 |
| `bin/poll.sh` | 有节奏地反复试，处理 429 与退避（`--ramp --with-micro` 可兜 AMD） | 有实例就跳过 |
| `bin/status.sh` | 一句话说清现在到哪一步 | ✅ |

### 常用命令

```bash
# 只看结果不要日志
bin/poll.sh 2>/dev/null | jq -r '.stage'

# 边跑边看每轮结果
bin/poll.sh --stream --max-minutes 120

# 抢到之后拿 SSH 命令
bin/status.sh --refresh | jq -r '.ssh.command'

# 想看历史上试过多少次
jq '.counters, .history[-5:]' ~/.config/oracle-free-arm/state.json
```

---

## 抢到之后

拿到 `public_ip` 和 SSH 命令，接下来按需装东西：

```bash
# 云面板（3x-ui 之类）
# Web 控制台（Cockpit）
# 建站、Docker、网盘……
```

**大陆直连海外实例常见不通**，SSH 走代理：

```
Host my-arm
    HostName <public_ip>
    User opc
    IdentityFile ~/.ssh/oci_free_ed25519
    ProxyCommand nc -X 5 -x 127.0.0.1:10808 %h %p
```

---

## 长期存活须知

免费不等于安全。社区反馈里最常见的封号原因：

| 行为 | 后果 |
|---|---|
| 长期 0 负载空跑 | 被判定囤积资源 |
| 发垃圾邮件 | 直接封号，申诉无效 |
| 跑扫描/爆破 | 直接封号 |
| 跨区建实例 | 静默计费 |
| 同一张卡多开号 | 全部封 |

**别放唯一重要的数据。** Always Free 的机器随时可能被回收，做好备份。

---

## 长尾知识

细节都拆到 `references/`，按需查：

| 文件 | 内容 |
|---|---|
| `01-environment.md` | 本地环境、代理、CLI 安装 |
| `02-signup.md` | 注册流程逐屏说明、地址格式、ABC 的成因 |
| `03-mfa.md` | MFA 绑定、TOTP 手动密钥、按钮失焦才可点 |
| `04-api-and-network.md` | API 密钥、指纹算法、VCN 结构 |
| `05-payg.md` | 升级 PAYG 的利弊、预授权、额度是否变化 |
| `06-grab.md` | 抢机时序、429 成因、退避曲线实测 |
| `07-troubleshooting.md` | 错误码 → 原始报错 → 处置 |

---

## 一句话总结

```bash
bin/doctor.sh && bin/api-setup.sh && bin/net-up.sh && bin/poll.sh --ramp && bin/status.sh --refresh
```

跑完看最后一行 JSON 的 `ok`。成功就 `jq -r '.ssh.command'`，失败按 `error_code` 查决策树。
