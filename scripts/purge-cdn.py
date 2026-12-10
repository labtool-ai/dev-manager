#!/usr/bin/env python3
"""刷新腾讯云 CDN 上指定 URL 的缓存。

发版时 appcast.xml / changelog.json 是覆盖写，COS 源站立刻就是新的，但 CDN 边缘
还压着旧对象(实测 X-Cache-Lookup: Cache Hit,Last-Modified 停在上个版本),
Sparkle 和应用内更新日志读的都是 CDN,不刷新等于没发。

密钥从 coscmd 的 ~/.cos.conf 读，只用于给这一个请求算签名，不打印、不落盘。
"""
import configparser
import datetime
import hashlib
import hmac
import json
import pathlib
import sys
import urllib.request

HOST = "cdn.tencentcloudapi.com"
SERVICE = "cdn"
ACTION = "PurgeUrlsCache"
VERSION = "2018-06-06"
ALGO = "TC3-HMAC-SHA256"


def load_creds():
    cfg = configparser.ConfigParser()
    cfg.read(pathlib.Path.home() / ".cos.conf")
    c = cfg["common"]
    return c["secret_id"].strip(), c["secret_key"].strip()


def hmac_sha256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def purge(urls):
    secret_id, secret_key = load_creds()
    ts = int(datetime.datetime.now(datetime.timezone.utc).timestamp())
    date = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc).strftime("%Y-%m-%d")
    payload = json.dumps({"Urls": urls})
    ct = "application/json; charset=utf-8"

    # 1 规范请求串
    canonical_headers = f"content-type:{ct}\nhost:{HOST}\nx-tc-action:{ACTION.lower()}\n"
    signed_headers = "content-type;host;x-tc-action"
    canonical_request = "\n".join([
        "POST", "/", "",
        canonical_headers, signed_headers,
        hashlib.sha256(payload.encode("utf-8")).hexdigest(),
    ])

    # 2 待签名串
    scope = f"{date}/{SERVICE}/tc3_request"
    string_to_sign = "\n".join([
        ALGO, str(ts), scope,
        hashlib.sha256(canonical_request.encode("utf-8")).hexdigest(),
    ])

    # 3 派生签名密钥
    k_date = hmac_sha256(("TC3" + secret_key).encode("utf-8"), date)
    k_service = hmac_sha256(k_date, SERVICE)
    k_signing = hmac_sha256(k_service, "tc3_request")
    signature = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()

    auth = (f"{ALGO} Credential={secret_id}/{scope}, "
            f"SignedHeaders={signed_headers}, Signature={signature}")

    req = urllib.request.Request(
        f"https://{HOST}",
        data=payload.encode("utf-8"),
        headers={
            "Authorization": auth,
            "Content-Type": ct,
            "Host": HOST,
            "X-TC-Action": ACTION,
            "X-TC-Version": VERSION,
            "X-TC-Timestamp": str(ts),
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.loads(r.read())["Response"]


if __name__ == "__main__":
    urls = sys.argv[1:] or [
        "https://cdn.xdclab.com/devmanager/appcast.xml",
        "https://cdn.xdclab.com/devmanager/changelog.json",
    ]
    resp = purge(urls)
    if "Error" in resp:
        sys.exit(f"✗ {resp['Error']['Code']}: {resp['Error']['Message']}")
    print(f"✓ 已提交刷新 {len(urls)} 个 URL，任务 {resp.get('TaskId')}")
    for u in urls:
        print(f"  {u}")
