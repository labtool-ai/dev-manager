#!/usr/bin/env python3
"""把 release/changelog.json 里某个版本的条目转成 GitHub Release 的正文。

应用内「更新日志」页和 GitHub Release 以前是各写一遍的，内容难免漂移。
现在两边都从 changelog.json 出：这里取英文，应用里按 locale 取中英。

用法: changelog-to-md.py <版本号>
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "release" / "changelog.json"

# changelog.json 的 kind → Release 里的小标题。顺序即呈现顺序。
SECTIONS = [("new", "New"), ("improved", "Changed"), ("fixed", "Fixed")]
FOOTER = "Signed & notarized (Developer ID). Requires macOS 14+."


def main() -> int:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    version = sys.argv[1]

    data = json.loads(SRC.read_text(encoding="utf-8"))
    entry = next((r for r in data if r["version"] == version), None)
    if entry is None:
        sys.exit(f"✗ {SRC} 里没有 {version}")

    out = []
    for kind, title in SECTIONS:
        lines = [e for e in entry["entries"] if e.get("kind") == kind]
        if not lines:
            continue
        out.append(f"### {title}")
        for e in lines:
            text = e.get("text_en") or e.get("text") or ""
            out.append(f"- {text}")
        out.append("")

    # kind 写了别的值时不要默默丢掉
    known = {k for k, _ in SECTIONS}
    other = [e for e in entry["entries"] if e.get("kind") not in known]
    if other:
        out.append("### Other")
        for e in other:
            out.append(f"- {e.get('text_en') or e.get('text') or ''}")
        out.append("")

    out.append(FOOTER)
    print("\n".join(out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
