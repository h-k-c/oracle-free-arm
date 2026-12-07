# oracle-free-arm

一个把 **Oracle Cloud Always Free（永久免费）** 从注册走到「抢到 ARM 实例」的开源 Skill。

面向 AI Agent（Claude Code / Codex / Cursor / Alma 等）使用，也可以当人工操作手册读。

```
注册账号 → 绑定 MFA → 打通 API → 建 VCN/公网子网 → 轮询抢 VM.Standard.A1.Flex
```

---

## ⚠️ 先读这段：这个项目不保证你能开出来

**这不是「一键过审」工具，也不是「保证成功」的教程。**

它只是把已知的坑按阶段整理好，让你少走弯路。**能不能成，取决于 Oracle 的风控和当时的库存。**

### 已知的失败情形

作者本人在跑通这条流程时，实际遇到过这些：

| 阶段 | 现象 | 是否解决 |
|---|---|---|
| 注册 | 多次 `Something went wrong`（ABC） | 换环境后通过 |
| 开实例 | `Out of capacity`，4C24G / 2C12G 都试过 | ❌ 当时未解决，仍在轮询 |
| 抢机 | `TooManyRequests`（租户级 429 限流） | ✅ 改成单请求 + 长间隔 |
| 升级 PAYG | 银行拒付 138.19 SGD | ✅ 重试一次后绑卡成功 |
| 升级 PAYG | `masking one's location` | ⚠️ 疑似挂代理导致，未完全验证 |

**所以：有人一次过，也有人折腾几个月。本项目无法保证任何时间点上的成功率。**

### 明确不做的事

- ❌ **不保证**注册一定通过
- ❌ **不保证**能抢到 ARM 实例（热门区域可能长期无货）
- ❌ **不保证**升级 PAYG 一定成功（取决于银行和风控）
- ❌ **不建议**用伪造信息过审（违反条款，封号会连坐实名信息）
- ❌ **不建议**多开免费账号套额度（明确禁止）

### 合规红线

使用本项目时，你必须：

1. 使用**真实的**姓名、地址、手机号和银行卡
2. 遵守「一人一个免费账户」的限制
3. 只创建 Always Free 额度内的资源
4. 自己承担升级 PAYG 带来的账户性质变化和资金风险

本项目与 Oracle 公司无任何关联。作者不对因使用本项目造成的账号封禁、资金损失或数据丢失负责。

### 时效性

Oracle 的免费额度、风控策略和页面流程会变。文档里写的内容可能在你读到的时候已经过时——**以控制台实际显示为准**，本项目只提供方法论。

---

## 为什么需要这个

甲骨文的免费 ARM 实例（最高 **4 OCPU / 24 GB**）是真的免费，也是真的难拿：

- 注册阶段有大量不写在文档里的坑（地址格式、邮箱验证跳转、captcha、主区域不可改）
- 注册成功后，热门区域长期 `Out of capacity`，手点没用，只能 API 轮询
- 论坛经验分散，且夹带「伪造信息」「多开小号」这类会让你被封号的做法

这个仓库把这些坑按阶段整理成可执行的流程，并且**明确标出哪些事不能做**。

---

## 内容

```
SKILL.md                    Skill 主体（决策树 + 状态机 + 人机交接协议）
state.json                  状态模板（stage / completed / counters）
bin/                        可执行脚本，全部输出结构化 JSON
  lib.sh                    公共库：状态读写、JSON 输出、错误归一化
  doctor.sh                 环境体检：出口 IP 分类、OCI CLI、配置、SSH
  api-setup.sh              生成/验证 API 密钥，真调用一次确认可用
  net-up.sh                 幂等建 VCN / IGW / 路由 / 子网 / 安全列表
  try-launch.sh             发「一次」创建请求，绝不内部循环
  poll.sh                   有节奏重试：退避 + 换规格 + 正确处理 429
  status.sh                 一句话说清现在到哪一步
  totp.py                   无依赖的 TOTP 生成器（RFC 6238 向量已验证）
references/
  01-environment.md         环境自查：IP、代理、浏览器
  02-signup.md              注册全流程，逐字段的坑
  03-mfa.md                 MFA 绑定 + TOTP 密钥管理
  04-api-and-network.md     OCI CLI、API 密钥、VCN 建网
  05-payg.md                可选：升级 PAYG 的代价与失败处理
  06-grab.md                抢机策略与限流退避
  07-troubleshooting.md     报错对照表
examples/
  config.example            OCI CLI 配置模板
```

### 为什么改成 bin/ + JSON

旧版脚本只打印人话，Agent 得解析自然语言才知道发生了什么。新版每个脚本都吐一行 JSON：

```json
{"ok":false,"stage":"launch_failed","error_code":"OUT_OF_CAPACITY",
 "retryable":true,"suggestion":["try_lower_shape","wait"],"next":["poll"]}
```

Agent 只需要看 `ok` / `error_code` / `retryable` / `next` 四个字段就能决策。
配合 `state.json`，跑一半断了重跑也不会重复建资源。

---

## 快速开始

### 0. 一条命令走完（推荐）

前提：已经注册好账号、装好 `oci` CLI。剩下的全自动：

```bash
cd oracle-free-arm

bin/doctor.sh            # 体检：出口 IP 是不是住宅、CLI 和配置齐不齐
bin/api-setup.sh         # API 密钥：检查并真调用验证
bin/net-up.sh            # 组网：VCN / IGW / 路由 / 子网（幂等）
bin/poll.sh --ramp       # 抢机：4C24 → 3C18 → 2C12 逐级降，最久 30 分钟
bin/status.sh --refresh  # 结果：实例状态 + 公网 IP + SSH 命令
```

每一步都会打印一行 JSON，看 `next` 字段决定下一条命令。

`bin/api-setup.sh` 返回 `handoff` 时说明需要人工介入（上传公钥），按里面的 `steps` 做，做完再跑一次验证。

下面 1~5 是同样的流程，但写给人看，解释每一步在干什么。

### 1. 环境自查（**最重要**）

```bash
curl -s https://ipinfo.io/json | grep org
```

必须是**家庭宽带/手机流量**的 ASN。出现 `Microsoft` / `Amazon` / `Cloudflare` 等机房 ASN，就先换成家宽再来。

**全程关闭代理。**

### 2. 注册

```
https://signup.cloud.oracle.com/
```

细节见 [`references/02-signup.md`](references/02-signup.md)。三个最容易翻车的点：

- 姓名是**拼音大写、名在前**
- 邮箱验证链接会跳到「系统默认浏览器」，要把 URL 复制回原窗口
- 主区域**选完永久不可改**，要按扣款币种选

### 3. 装 OCI CLI 并配置凭证

```bash
brew install oci-cli          # 或 pip install oci-cli

mkdir -p ~/.oci && chmod 700 ~/.oci
openssl genrsa -out ~/.oci/oci_api_key.pem 2048
chmod 600 ~/.oci/oci_api_key.pem
openssl rsa -pubout -in ~/.oci/oci_api_key.pem -out ~/.oci/oci_api_key_public.pem

cp examples/config.example ~/.oci/config   # 填入 user / tenancy / fingerprint / key_file
chmod 600 ~/.oci/config

oci iam region list                        # 有输出就通了

# 上面这套手工流程也可以让脚本代劳：
bin/api-setup.sh --init                    # 生成密钥 + 打印需上传的公钥
bin/api-setup.sh                           # 上传后验证
```

### 4. 建网络

```bash
bin/net-up.sh
```

脚本从 `state.json` 读 tenancy/region，自己拿可用域、建 VCN/IGW/路由/子网/安全列表，全程幂等。

### 5. 抢机

```bash
bin/poll.sh --ramp
tail -f ~/.config/oracle-free-arm/run.log
```

想调节奏：

```bash
bin/poll.sh --ramp --base-delay 60 --max-delay 900 \
             --rate-limit-delay 1800 --max-minutes 1440
```

只想固定抢 4C24G（不降级）：

```bash
bin/poll.sh --shapes VM.Standard.A1.Flex:4:24 --max-minutes 720
```

A1 一直没货，想兜一台 E2.1.Micro（AMD，1C1G，独立额度不占 A1 份额）先用着：

```bash
bin/poll.sh --ramp --with-micro --max-minutes 720
```

`--with-micro` 会在 4C24 → 3C18 → 2C12 之后再加一档 `VM.Standard.E2.1.Micro`，
镜像按形状自动选 x86 版，不会拿 ARM 镜像去开。

---

## 关键设计：一轮只发 1 个请求

Oracle 的限流是**按租户**算的。早期版本一轮把 4 种规格全试一遍，几秒内就吃到：

```json
{"code": "TooManyRequests", "message": "Too many requests for the tenant", "status": 429}
```

所以这里改成**单请求 + 规格轮换 + 长间隔**。慢一点，但不会整段时间都在退避。

---

## 成功率说清楚

- **不升级 PAYG**：可能几天到几周都开不出来。脚本提高命中概率，**不保证成功**。
- **升级 PAYG 后**：社区反馈多在数十分钟到一天内成功，因为调度池优先级更高。
- 冻结约 **100 美元等值**（新币约 138），额度内长期 0 元。

是否升级由账号本人决定，见 [`references/05-payg.md`](references/05-payg.md)。

---

## 这个项目不做什么

- ❌ 不代填银行卡号 / CVV
- ❌ 不绕过 hCaptcha / MFA
- ❌ 不建议多开免费账号套额度
- ❌ 不提供「保证开出来」的承诺
- ❌ 不伪造姓名、地址、手机号

论坛里确实有靠伪造信息过注册的教程，但那会让你的实名信息进入黑名单，且违反条款。用真实信息过的比例并不低。

---

## 安全提醒

`~/.oci/oci_api_key.pem` 等于账号的 API 完全控制权。

- 已经通过 `.gitignore` 排除，**不要强行提交**
- 要放到别的机器跑脚本，只传这把私钥，**不要传账号密码和 MFA 密钥**
- 一旦泄露，立刻去控制台删除该 API 密钥

---

## License

MIT
