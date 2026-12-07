# ① 环境自查

注册前先把环境弄对。**这一步做砸了，后面怎么试都是 ABC。**

## 判定标准

| 项目 | 要什么 | 不要什么 |
|---|---|---|
| 出口 IP | 家庭宽带 / 手机流量，运营商 ASN | 机房 IP、云厂商 IP、数据中心 IP |
| 代理 | **全程关闭** | 任何形式的代理（Clash / V2Ray / 机场 / 浏览器扩展） |
| 浏览器 | 干净的无痕窗口，或用新装的浏览器 | 登录着一堆账号的日常浏览器 |
| 语言/时区 | 与所在地一致（不要伪装） | 为了"像海外用户"改成英文 + 美国时区 |
| 设备 | 本人常用设备 | 指纹伪装工具、批量注册环境 |

## 检查出口 IP

```bash
curl -s https://ipinfo.io/json
```

判读：

```
"org": "AS4134 CHINANET BACKBONE"        → 家宽，✅
"org": "AS140726 UNICOM AnHui province"  → 家宽，✅
"org": "AS8075 Microsoft Corporation"    → 微软机房，❌
"org": "AS16509 Amazon.com"              → AWS，❌
"org": "AS13335 Cloudflare"              → 代理，❌
```

**云厂商 ASN 一律不行。** 机房里薅号的人太多，IP 段早就被标记了。

## 检查系统代理

macOS：

```bash
scutil --proxy | grep -E "HTTPEnable|HTTPSEnable|SOCKSEnable"
```

三个都是 `0` 才算关干净。有 `1` 就说明还有代理。

**注意**：curl 不一定读系统代理，但 Chrome/Chromium 会。所以 `curl` 显示国内 IP 而浏览器走代理，是很常见的误判。**必须用浏览器本体测**：

```javascript
// 在浏览器控制台执行
fetch("https://ipinfo.io/json").then(r => r.json()).then(console.log)
```

## 浏览器建议

- **无痕模式**是底线（不继承历史 Cookie 和登录态）
- 用 Edge / Chrome 都行，社区成功案例两种都有
- 如果浏览器长期在登录各种服务，先清 Cookie 或换一个干净的浏览器
- 浏览器内置的"AI 助手""翻译"等扩展建议关掉，少一层变量

## 一个常见误区

> 「我 IP 很干净啊，为什么还是 ABC」

ABC 有多重含义，先分清死在哪个环节：

- **注册时报 ABC** → 信息/环境/卡的问题，见 `02-signup.md`
- **注册成功但开不出实例（Out of capacity）** → 纯容量问题，跟环境无关，见 `06-grab.md`

这两件事的处置方式完全不同，不要混。
