# ③ MFA 与控制台首次登录

## MFA 是强制的

新账号首次登录控制台会被拦到「启用安全验证」页面，**没有跳过按钮**。

这写在身份域（Default domain）的登录策略里。理论上有管理员权限可以改，但：

- 绕开安全策略违反条款
- 容易被判定为高风险账号，触发复核甚至封号

**结论：老老实实绑，然后想办法让它不烦。**

## 登录入口

```
https://cloud.oracle.com/
  → Cloud Account Name 填「Cloud 账户名称」（注册时自动生成的那串）
  → 用户名填注册邮箱
  → 密码
```

## 选择验证方式

两个选项：

| 方式 | 特点 |
|---|---|
| **移动应用程序（TOTP）** | 任何验证器 App 都行，码可备份可迁移，换设备不丢 |
| FIDO 验证程序 | Touch ID / 安全密钥，一次触碰，但换设备要重绑 |

**推荐 TOTP** —— 因为密钥可以存下来，换手机也能恢复。

## 绑定时的一个实操坑

TOTP 页面通常有「无法扫描二维码？手动输入密钥」，点开会显示 base32 密钥（形如 `XXXX XXXX XXXX XXXX`）。

**把这个密钥当场记下来。** 它是这个 MFA 的唯一凭证，丢了就只能走账号恢复流程。

保存建议：

```bash
# 存进系统钥匙串（macOS）
security add-generic-password -a "<account-email>" -s "OracleCloud-TOTP" -w "<BASE32_SECRET>" -U

# 或存进密码管理器（1Password / Bitwarden 都支持 TOTP）
```

## 用密钥直接生成验证码

绑定时如果不想掏手机，可以用密钥本地算一个（标准 TOTP：HMAC-SHA1 / 6 位 / 30 秒）：

```bash
pip install pyotp
python3 -c "import pyotp; print(pyotp.TOTP('YOURBASE32SECRET').now())"
```

或者用仓库里零依赖的 `bin/totp.py`（不用装 pyotp）：

```bash
python3 bin/totp.py "XXXX XXXX XXXX XXXX"           # 输出当前验证码 + 剩余秒数
python3 bin/totp.py "XXXX XXXX XXXX XXXX" --watch   # 持续刷新（Ctrl-C 退出）
```

## 输入验证码的坑

网页的「验证」按钮经常在**输入框失焦后才变可用**。

```
输入 6 位码 → 按 Tab（或点空白处）→ 按钮才亮 → 点「验证」
```

直接输入就点，按钮还是灰的，会白等。

另外验证码 30 秒一换，**尽量在周期刚开始时输入**。

## 绑定成功

页面显示 `已成功注册：<设备名>` → 点「完成」→ 进入控制台。

之后每次登录都要输一次 TOTP 码（6 位），或者用 FIDO 触碰一次。

## 忘记/丢失 MFA 怎么办

- 绑定完成后可以再加一个备用验证方式（FIDO 或第二台设备）
- 全丢了只能走 Oracle 账号恢复，需要提供账号信息和身份证明，流程很慢
- **所以密钥一定要单独留档**
