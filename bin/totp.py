#!/usr/bin/env python3
"""用 base32 密钥生成 TOTP 验证码（Oracle Cloud MFA 用）。

用法：
    python3 totp.py "XXXX XXXX XXXX XXXX"
    python3 totp.py "XXXX XXXX XXXX XXXX" --watch   # 每秒刷新，Ctrl-C 退出

无第三方依赖，只用标准库。Oracle 的 TOTP 参数是
HMAC-SHA1 / 6 位 / 30 秒周期，这是 RFC 6238 的默认值。
"""
import base64
import hashlib
import hmac
import struct
import sys
import time


def base32_decode(secret: str) -> bytes:
    s = secret.replace(" ", "").replace("-", "").upper()
    s += "=" * (-len(s) % 8)
    return base64.b32decode(s, casefold=True)


def totp(secret: str, digits: int = 6, period: int = 30) -> str:
    key = base32_decode(secret)
    counter = int(time.time()) // period
    msg = struct.pack(">Q", counter)
    digest = hmac.new(key, msg, hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = struct.unpack(">I", digest[offset:offset + 4])[0] & 0x7FFFFFFF
    return str(code % (10 ** digits)).zfill(digits)


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    if not args:
        print(__doc__)
        return 1

    secret = args[0]
    watch = "--watch" in sys.argv

    if not watch:
        code = totp(secret)
        remaining = 30 - int(time.time()) % 30
        print(f"{code}   (剩余 {remaining}s)")
        return 0

    try:
        while True:
            remaining = 30 - int(time.time()) % 30
            print(f"\r{totp(secret)}   剩余 {remaining:2d}s  ", end="", flush=True)
            time.sleep(1)
    except KeyboardInterrupt:
        print()
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
