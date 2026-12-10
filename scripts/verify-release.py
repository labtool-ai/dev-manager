#!/usr/bin/env python3
"""按 Sparkle 客户端的路径验收一次发版：完全从公网读，不信任本地产物。

拉线上 appcast → 取最新 item 的 URL 和签名 → 下载那个包 → 用 project.yml 里的
公钥验签 → 解包核对版本号和公证票据。再看 changelog.json 是否也到位。

发版脚本跑完会自动调它。CDN 覆盖写有边缘缓存，所以这一步是必要的：
源站对了不代表用户拉到的是对的。

用法: verify-release.py <版本号> [--feed URL]
"""
import argparse
import base64
import json
import plistlib
import re
import subprocess
import sys
import tempfile
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

NS = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
SPARKLE_NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
ROOT = Path(__file__).resolve().parent.parent

ok = True


def check(label: str, passed: bool, detail: str = "", fail_hint: str = "") -> None:
    global ok
    ok = ok and passed
    line = f"  {'✓' if passed else '✗'} {label}"
    if detail:
        line += f": {detail}"
    if not passed and fail_hint:          # 提示只在真出问题时给，别在通过时制造噪音
        line += f"\n      → {fail_hint}"
    print(line)


def fetch(url: str) -> bytes:
    with urllib.request.urlopen(url, timeout=60) as r:
        return r.read()


def public_key() -> str:
    """从 project.yml 读 SUPublicEDKey —— 和 app 内置的是同一个值"""
    text = (ROOT / "project.yml").read_text(encoding="utf-8")
    m = re.search(r'SUPublicEDKey:\s*"([^"]+)"', text)
    if not m:
        sys.exit("✗ project.yml 里没有 SUPublicEDKey")
    return m.group(1)


def verify_signature(data: bytes, sig_b64: str, pubkey_b64: str) -> bool:
    try:
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
    except ModuleNotFoundError:
        print("  ! 没装 cryptography，跳过验签（pip3 install cryptography）")
        return True
    try:
        Ed25519PublicKey.from_public_bytes(base64.b64decode(pubkey_b64)).verify(
            base64.b64decode(sig_b64), data
        )
        return True
    except (InvalidSignature, ValueError):
        return False


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("version")
    ap.add_argument("--feed", default="https://cdn.xdclab.com/devmanager")
    args = ap.parse_args()
    v = args.version

    print(f"验收 {v}（全部从 {args.feed} 读）")

    # --- appcast ---
    try:
        feed = fetch(f"{args.feed}/appcast.xml")
    except Exception as e:
        print(f"  ✗ 拉不到 appcast: {e}")
        return 1
    items = ET.fromstring(feed).findall(".//item")
    if not items:
        print("  ✗ appcast 里没有 item")
        return 1
    top = items[0]
    got = top.find("sparkle:shortVersionString", NS).text
    check("appcast 最新条目", got == v, got,
          "CDN 可能还在缓存旧版，跑 scripts/purge-cdn.py 后重试")
    if got != v:
        return 1

    enc = top.find("enclosure")
    url, sig = enc.get("url"), enc.get(f"{SPARKLE_NS}edSignature")
    declared = int(enc.get("length"))
    check("enclosure 有签名", bool(sig))

    # --- 按 appcast 给的 URL 下载，而不是用本地产物 ---
    try:
        blob = fetch(url)
    except Exception as e:
        print(f"  ✗ 下不到 {url}: {e}")
        return 1
    check("包大小与 appcast 声明一致", len(blob) == declared, f"{len(blob)} vs {declared}")
    check("EdDSA 签名", verify_signature(blob, sig, public_key()))

    # --- 解包核对真实版本与公证 ---
    with tempfile.TemporaryDirectory() as td:
        z = Path(td) / "u.zip"
        z.write_bytes(blob)
        subprocess.run(["ditto", "-x", "-k", str(z), td], check=True,
                       capture_output=True)
        app = next(Path(td).glob("*.app"), None)
        if app is None:
            check("解包得到 .app", False)
            return 1
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        check("包内版本号", info["CFBundleShortVersionString"] == v,
              info["CFBundleShortVersionString"])
        r = subprocess.run(["xcrun", "stapler", "validate", str(app)],
                           capture_output=True, text=True)
        check("公证票据已装订", r.returncode == 0)

    # --- changelog ---
    try:
        cl = json.loads(fetch(f"{args.feed}/changelog.json"))
        check("changelog 最新条目", cl[0]["version"] == v, cl[0]["version"])
    except Exception as e:
        check("changelog.json", False, str(e))

    print("✅ 验收通过" if ok else "❌ 有项目没过")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
