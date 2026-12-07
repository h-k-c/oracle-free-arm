# ⑤ 可选：升级 Pay As You Go

## 先讲清楚：要不要升

**不升级**：免费号在 ARM 调度池里的优先级最低。社区反馈里「脚本挂几天都开不出来」是常态，能开出来属于运气好。

**升级后**：额度内依然 0 元，但调度优先级显著提高，社区反馈多在数十分钟到一天内成功。

**升级的代价**：

```
冻结   约 100 美元等值（实际扣新币约 138 SGD / 人民币约 730）
性质   账户从 Promo/Free Trial 变成付费账户
风险   误开付费机型会真扣钱（有预算告警可缓解）
```

**所以：必须由账号本人明确同意后才能操作。** 不要替别人做这个决定。

## 额度内依然免费

| 资源 | 额度 |
|---|---|
| A1.Flex | 4 OCPU / 24 GB 总量（3000 OCPU 小时 + 18000 GB 小时/月） |
| E2.1.Micro | 2 台 |
| 块存储 | 200 GB |
| 出站流量 | 10 TB / 月 |

4 OCPU × 24h × 31 天 = 2976 OCPU 小时，额度 3000 —— **刚好卡在免费线内**，这就是「4C24G 常年开着不花钱」的原理。

## 操作步骤

```
控制台 → 账单与成本管理 → Upgrade and Manage Payment
  → Change Payment Method / Add Payment Method
  → 选 Credit Card，填卡信息
  → 返回点 Upgrade your account
  → 选 Individual
  → 勾选条款
  → 提交
```

## 坑 1：必须先绑卡，升级按钮才会亮

`Payment Method` 显示 `-` 时，「Upgrade your account」是**灰色不可点**的。先加付款方式。

## 坑 2：绑卡表单里的手机号不会自动填充

注册时填过的电话不会带过来，会报 `Phone number is a required field`。手动补上。

## 坑 3：授权金额是 100 美元等值，不是 1 美元

绑卡/升级会做一次约 **138.19 SGD ≈ 100 USD ≈ 730 CNY** 的预授权。

页面原文：

> To complete this upgrade, you may see a temporary authorization on your credit card for verification. This authorization is immediately and automatically reversed.

银行短信会显示「网上交易 138.19 新加坡元」。看到这个金额不用慌，这是正常值。

**被拒的常见原因**（按概率）：

1. 单笔境外交易限额 < 730 元
2. 可用额度不足
3. 银行把甲骨文当高风险商户（部分银行有前科）
4. 3D Secure 验证超时

处理：查银行 App 是否有拦截记录 → 调高限额 → 或换一家银行的卡 → 实在不行打客服报「Oracle Cloud 138.19 新元授权被拒」。

## 坑 4（最隐蔽）：升级时必须关代理

如果提交升级时挂着代理（尤其是云厂商 IP），会直接失败：

```
Something went wrong
We're unable to complete your request. Common errors are due to:
(a) Using prepaid cards.
(b) Intentionally or unintentionally masking one's location or identity
(c) Entering incomplete or inaccurate account details.
```

**(b) 就是给代理准备的。** 账号是中国的、卡是中国的，但从日本机房发起一个涉及 100 美元的授权请求，风控直接判定位置可疑。

**修复：关掉所有代理，用注册时的家庭宽带 IP 重新提交。** 不需要重新绑卡，卡已经存住了。

失败后还有一条：

```
contact oraclehelp_ww@oracle.com
```

可以发邮件说明情况，请求人工核实。

## 坑 5：同一天别反复试

被拒多次会抬高风控评分。建议最多试两次，然后冷却 24 小时。

## 升级后建议做的第一件事

```
控制台 → 成本管理 → 预算（Budgets）
  → 建一个 1 美元预算，阈值 1% 就发邮件
```

这是防止「手滑开了付费资源」的唯一保险。

## 免费试用期说明

注册后 30 天是 Free Trial（带 300 美元储值）。到期后自动降级为 Always Free，**不会自动扣费**，也不会删你的实例——只要都在免费额度内。
