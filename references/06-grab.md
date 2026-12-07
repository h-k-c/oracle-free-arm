# ⑥ 抢 ARM 实例

## 报错长什么样

```
Out of capacity for shape VM.Standard.A1.Flex in availability domain AD-1.
Create the instance in a different availability domain or try again later.
```

**这不是配置错误，是真的没宿主机容量。** 改配置没用，只能重试或者等。

## 策略

```bash
bin/poll.sh --ramp --max-minutes 30
```

行为（`poll.sh` + `try-launch.sh`）：

```
每轮发 1 个请求（不是一轮发 4 个）
规格轮换：4C24G → 3C18G → 2C12G → 回到 4C24G
退避曲线：20s → 40s → 80s → … → 600s 封顶
遇 429（TooManyRequests）：强制 900s，并回退到阶梯顶端重排
命中：写 state.json 并退出
上限：--max-minutes 控制（默认 30）
```

想看每轮发生了什么：

```bash
bin/poll.sh --ramp --stream --max-minutes 120
```

## 为什么一轮只发 1 个请求

早期版本一轮把 4 种规格全试一遍，结果被租户级限流：

```json
{"code": "TooManyRequests", "message": "Too many requests for the tenant", "status": 429}
```

Oracle 的限流是**按租户**算的，不是按请求内容。一轮 4 个请求瞬间就能触发。

单请求 + 长间隔更稳，命中率并不差。

## 间隔到底设多少

社区有说 5 秒也能跑的（单请求、只抢 4C24G）。但那是运气好没撞上限制窗口。

保守配置：

| 场景 | 建议间隔 |
|---|---|
| 单请求轮换规格 | 300 秒 |
| 单请求固定 4C24G | 60~120 秒 |
| 被 429 之后 | 900 秒起 |

**宁可慢一点，不要被限流。** 被 429 之后整段时间都白等。

## 多可用域

很多区域只有 1 个 AD（例如某些新加坡/日本区域），那就没得换。有多 AD 的区域可以把 AD 也加进轮换。

```bash
oci iam availability-domain list --compartment-id "$TENANCY" --query "data[].name"
```

## 规格降级的取舍

- **4C24G**：最想要，也最难抢
- **2C12G**：命中率明显更高，但社区反馈「先抢低配再升级到 4C24」经常卡在容量上，升级同样要抢
- **1C6G**：最容易命中，适合先占坑

如果目标只是「有个 ARM 机器用」，1C6G/2C12G 更实际。

## 把脚本放到别处跑

本机跑意味着电脑不能关。更稳的做法是**先开一台免费的 E2.1.Micro，把脚本放上去跑**：

```
优点：甲骨文机房内网 → 延迟低、不掉线、24 小时不停
代价：要把 API 私钥传过去（只传私钥，不传密码和 MFA 密钥）
```

也可以放任何一台常开的服务器上。脚本只依赖 `oci` CLI 和 bash。

## 常驻运行

macOS（launchd）或 Linux（systemd）都行。关键是：

- 崩溃自动重启
- 输出重定向到日志文件
- 抢到后脚本自己 exit 0，不要再拉起（`poll.sh` 已有实例时直接跳过）

```bash
nohup bin/poll.sh --ramp --max-minutes 1440 > /dev/null 2>&1 &
tail -f ~/.config/oracle-free-arm/run.log
```

## 抢到之后

不用手敲 `oci`，一条命令拿全部：

```bash
bin/status.sh --refresh | jq
```

```json
{
  "instance": {"state": "RUNNING", "spec": "2C/12G", "public_ip": "..."},
  "ssh": {"user": "opc", "command": "ssh -i ~/.ssh/oci_free_ed25519 opc@..."}
}
```

Oracle Linux 默认用户是 `opc`，Ubuntu 镜像默认用户是 `ubuntu`。

## 不要做的事

- 不要为了提高命中率开多个免费账号（明确禁止，且会连坐封号）
- 不要在免费号上试图开第二台 4C24G（超额，除非已升级 PAYG）
- 不要把块存储撑过 200 GB
