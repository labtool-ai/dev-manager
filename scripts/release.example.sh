#!/usr/bin/env bash
#
# DevManager 一键发版:构建 → Developer ID 签名 → 公证 → staple → Sparkle 签名 →
# 打 dmg → 传 CDN → 刷 CDN 缓存 → 发 GitHub Release → 按用户视角验收
#
# 公开示例:复制为 scripts/release.sh(已被 .gitignore 忽略),填入你自己的
# TEAM_ID / SIGN_IDENTITY / FEED_BASE_URL 后使用。也可用环境变量覆盖:
#   TEAM_ID=XXXX FEED_BASE_URL=https://you.example.com/devmanager ./scripts/release.sh
#
# 前置(一次性):
#   1. 装了完整 Xcode(只有 Command Line Tools 时 xcodebuild 不可用,脚本会自动指回 Xcode.app)
#      干净检出还需要 xcodegen(DevManager.xcodeproj 被 .gitignore 忽略,不在库里)
#   2. keychain 里已装 "Developer ID Application: <Your Name> (<YOUR_TEAM_ID>)"
#   3. 已跑 `xcrun notarytool store-credentials "devmanager-notary" ...`(见下 NOTARY_PROFILE)
#      凭据存在 login keychain,之后不用再输密码;重装系统 / 换机器要重来一次
#   4. 已跑 Sparkle 的 generate_keys(私钥在 keychain,公钥已写进 project.yml 的 SUPublicEDKey)
#   5. 把下面 FEED_BASE_URL 改成你放 appcast/安装包的公网目录
#   6. 传 CDN 要 cosput(腾讯云 COS);发 Release 要 gh 且已 gh auth login
#
# 每次发版:
#   - project.yml 的 MARKETING_VERSION 抬一位,CURRENT_PROJECT_VERSION 也 +1
#     (Sparkle 比的是后者,不加它客户端不认为有新版)
#   - 在 release/changelog.json 最前面加一条该版本的双语条目
#   - 跑 ./scripts/release.sh
#
# 开关:
#   --skip-cdn      不传 CDN、不刷缓存(本地验证用)
#   --skip-github   不发 GitHub Release
#   --skip-dmg      不打 dmg(GitHub Release 需要它,两个一起跳)
#
# 注:导出用的 ExportOptions 由本脚本按 SIGN_IDENTITY 动态生成(build/ExportOptions-release.plist),
#    scripts/ExportOptions.plist 已不再被读取,可以删掉。
#
set -euo pipefail

# ------- 配置 -------
APP_NAME="DevManager"
SCHEME="DevManager"
TEAM_ID="${TEAM_ID:-YOUR_TEAM_ID}"
# 签名身份用证书全名,不要用 hash:证书续期后 hash 会变,全名不变
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application: <Your Name> ($TEAM_ID)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-devmanager-notary}"
FEED_BASE_URL="${FEED_BASE_URL:-https://updates.example.com/devmanager}"   # ← appcast.xml 和 zip 的公网目录,必须和 project.yml 的 SUFeedURL 目录一致
COS_PREFIX="${COS_PREFIX:-devmanager}"      # cosput 的 key 前缀,要和 FEED_BASE_URL 的路径一致
# --------------------

SKIP_CDN=0; SKIP_GITHUB=0; SKIP_DMG=0
for a in "$@"; do
  case "$a" in
    --skip-cdn) SKIP_CDN=1 ;;
    --skip-github) SKIP_GITHUB=1 ;;
    --skip-dmg) SKIP_DMG=1; SKIP_GITHUB=1 ;;
    *) echo "✗ 不认识的参数: $a"; exit 2 ;;
  esac
done

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BUILD="$ROOT/build"
ARCHIVE="$BUILD/$APP_NAME.xcarchive"
EXPORT="$BUILD/export"
UPDATES="$BUILD/updates"           # generate_appcast 扫描这个目录
CHANGELOG_JSON="$ROOT/release/changelog.json"
mkdir -p "$UPDATES"

# ------- 前置检查(都是跑完几分钟才失败的坑,提前拦) -------

# xcode-select 指向 Command Line Tools 时 xcodebuild 用不了,本次运行指回 Xcode.app
if ! xcodebuild -version >/dev/null 2>&1; then
  if [ -d /Applications/Xcode.app ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    echo "ℹ xcode-select 当前指向 Command Line Tools,本次改用 $DEVELOPER_DIR"
  else
    echo "✗ xcodebuild 不可用,且找不到 /Applications/Xcode.app"; exit 1
  fi
fi

if ! security find-identity -v -p codesigning | grep -qF "$SIGN_IDENTITY"; then
  echo "✗ 钥匙串里找不到签名身份: $SIGN_IDENTITY"
  echo "  当前可用的是:"
  security find-identity -v -p codesigning | sed 's/^/    /'
  exit 1
fi

# 版本号一律以 project.yml 为准,用命令行覆盖传进 xcodebuild:
# 没装 xcodegen 时 .xcodeproj 里的值可能还是旧的,这样产物版本不会和 project.yml 对不上
MARKETING_VERSION="$(awk -F'"' '/MARKETING_VERSION:/ {print $2; exit}' project.yml)"
PROJECT_VERSION="$(awk -F'"' '/CURRENT_PROJECT_VERSION:/ {print $2; exit}' project.yml)"
if [ -z "$MARKETING_VERSION" ] || [ -z "$PROJECT_VERSION" ]; then
  echo "✗ 没能从 project.yml 读出 MARKETING_VERSION / CURRENT_PROJECT_VERSION"; exit 1
fi

# Sparkle 私钥:以前跑到第 8 步(archive + 公证都做完、好几分钟过去了)才报 -25300,
# 而且只说"run the generate_keys tool"——照做会生成新密钥对,老用户就再也验不过
# 签名了。这里提前拦,并且比对公钥,确保是"对的那把"而不只是"有一把"。
GEN_KEYS="$(find "$HOME/Library/Developer/Xcode/DerivedData" -path '*artifacts*sparkle*' -name generate_keys 2>/dev/null | head -1)"
EXPECTED_PUBKEY="$(awk -F'"' '/SUPublicEDKey:/ {print $2; exit}' project.yml)"
if [ -z "$GEN_KEYS" ]; then
  echo "✗ 找不到 generate_keys(先在 Xcode 里构建一次以解析 Sparkle SPM)"; exit 1
fi
ACTUAL_PUBKEY="$("$GEN_KEYS" -p 2>/dev/null | tr -d '[:space:]')" || true
# 没有私钥时 generate_keys 往 stdout 打 "ERROR: No existing signing key found!",
# 别把这句当成公钥原样显示
case "$ACTUAL_PUBKEY" in ERROR*) ACTUAL_PUBKEY="" ;; esac
if [ "$ACTUAL_PUBKEY" != "$EXPECTED_PUBKEY" ]; then
  echo "✗ 本机钥匙串里的 Sparkle 私钥不是这个项目的那把。"
  echo "    project.yml 要求: ${EXPECTED_PUBKEY:-(没读到)}"
  echo "    本机实际:         ${ACTUAL_PUBKEY:-(钥匙串里没有这把钥匙)}"
  echo ""
  echo "  不要跑 generate_keys 重新生成 —— 公钥换掉后,已装旧版本的用户"
  echo "  验不过新 appcast 的签名,自动更新会永久失效。"
  echo "  正确做法是从持有私钥的机器导出再导入:"
  echo "    那台:  <generate_keys 路径> -x ~/sparkle-key.txt   # 远程 ssh 的话前面加 sudo launchctl asuser \$(id -u)"
  echo "    这台:  $GEN_KEYS -f ~/sparkle-key.txt"
  exit 1
fi

# changelog.json 要先更新,不然发完了用户在「更新日志」页看不到这个版本
if [ ! -f "$CHANGELOG_JSON" ]; then
  echo "✗ 找不到 $CHANGELOG_JSON"; exit 1
fi
CL_TOP="$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[0]['version'])" "$CHANGELOG_JSON")"
if [ "$CL_TOP" != "$MARKETING_VERSION" ]; then
  echo "✗ release/changelog.json 最前面是 $CL_TOP,但要发的是 $MARKETING_VERSION"
  echo "  先在它最前面加一条 $MARKETING_VERSION 的双语条目(格式照已有的抄)"
  exit 1
fi

# 要用到的外部命令,也提前拦
if [ "$SKIP_CDN" -eq 0 ] && ! command -v cosput >/dev/null 2>&1; then
  echo "✗ 没有 cosput(传 CDN 用),或者加 --skip-cdn 跳过"; exit 1
fi
if [ "$SKIP_GITHUB" -eq 0 ]; then
  command -v gh >/dev/null 2>&1 || { echo "✗ 没有 gh(发 Release 用),或者加 --skip-github 跳过"; exit 1; }
  gh auth status >/dev/null 2>&1 || { echo "✗ gh 没登录,先跑 gh auth login"; exit 1; }
fi
if git rev-parse "v$MARKETING_VERSION" >/dev/null 2>&1 && [ "$SKIP_GITHUB" -eq 0 ]; then
  echo "✗ tag v$MARKETING_VERSION 已存在,说明这个版本发过了"; exit 1
fi

echo "ℹ 准备发 $MARKETING_VERSION (build $PROJECT_VERSION)"

echo "▶ [1/13] 生成工程"
if command -v xcodegen >/dev/null 2>&1; then
  xcodegen generate >/dev/null
elif [ -d "$APP_NAME.xcodeproj" ]; then
  echo "   ⚠ 没装 xcodegen(brew install xcodegen),沿用已有的 $APP_NAME.xcodeproj"
  echo "     版本号由命令行覆盖,不受影响;但 project.yml 的其他改动不会生效"
else
  echo "✗ 没装 xcodegen,且 $APP_NAME.xcodeproj 不存在"
  echo "  .xcodeproj 被 .gitignore 忽略,干净检出必须先 brew install xcodegen"
  exit 1
fi

echo "▶ [2/13] Archive(Release) $MARKETING_VERSION ($PROJECT_VERSION)"
rm -rf "$ARCHIVE"
# 必须 Manual + 显式证书:自动签名会去找 "Mac Development" 证书,
# 而发版机器上通常只有 Developer ID,会以 "No signing certificate" 失败
xcodebuild archive \
  -project "$APP_NAME.xcodeproj" \
  -scheme "$SCHEME" \
  -configuration Release \
  -archivePath "$ARCHIVE" \
  -destination 'generic/platform=macOS' \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY="$SIGN_IDENTITY" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  MARKETING_VERSION="$MARKETING_VERSION" \
  CURRENT_PROJECT_VERSION="$PROJECT_VERSION" \
  -quiet

echo "▶ [3/13] 导出 Developer ID 签名 app"
# 这一步不能跳过去直接用 archive 里的 .app:
# Sparkle 的 Autoupdate / Updater.app / XPCServices 是 ad-hoc 签名的,
# 只有 exportArchive 会把它们重签成 Developer ID 并打上安全时间戳
rm -rf "$EXPORT"
EXPORT_PLIST="$BUILD/ExportOptions-release.plist"
cat > "$EXPORT_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>$TEAM_ID</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>$SIGN_IDENTITY</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT" \
  -exportOptionsPlist "$EXPORT_PLIST" \
  -quiet
APP="$EXPORT/$APP_NAME.app"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
echo "   版本: $VERSION"

echo "▶ [4/13] 预检内嵌组件签名"
# 公证对每个内嵌可执行文件都要求 Developer ID + 安全时间戳。
# 注意 `codesign --verify --deep --strict` 查不出这个问题:ad-hoc 签名也算"有效签名",
# 它会报 valid on disk,然后公证返回 Invalid。只能逐个看 Authority / Timestamp。
SPARKLE_FW="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE_FW" ]; then
  while IFS= read -r f; do
    [ -e "$f" ] || continue
    info="$(codesign -dvv "$f" 2>&1)"
    if ! grep -qF "Authority=$SIGN_IDENTITY" <<<"$info"; then
      echo "✗ 未用 Developer ID 签名: ${f#$APP/}"; exit 1
    fi
    if ! grep -q '^Timestamp=' <<<"$info"; then
      echo "✗ 缺安全时间戳: ${f#$APP/}"; exit 1
    fi
    echo "   ✓ ${f#$APP/}"
  done < <(find "$SPARKLE_FW/Versions" -maxdepth 3 \
             \( -name Autoupdate -o -name 'Updater.app' -o -name '*.xpc' \) 2>/dev/null)
fi

echo "▶ [5/13] 公证(notarytool,可能几分钟)"
NOTARIZE_ZIP="$BUILD/$APP_NAME-notarize.zip"
SUBMIT_LOG="$BUILD/notarize-submit.log"
rm -f "$NOTARIZE_ZIP"
/usr/bin/ditto -c -k --keepParent "$APP" "$NOTARIZE_ZIP"
# notarytool 即使判 Invalid 也以 0 退出,只能看 status 行
xcrun notarytool submit "$NOTARIZE_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 \
  | tee "$SUBMIT_LOG"
if ! grep -q 'status: Accepted' "$SUBMIT_LOG"; then
  SUB_ID="$(awk '/^  id: / {print $2; exit}' "$SUBMIT_LOG")"
  echo ""
  echo "✗ 公证未通过。失败详情:"
  if [ -n "$SUB_ID" ]; then
    xcrun notarytool log "$SUB_ID" --keychain-profile "$NOTARY_PROFILE" || true
  fi
  exit 1
fi
rm -f "$NOTARIZE_ZIP"

echo "▶ [6/13] staple(把公证票据钉进 app)"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl -a -vvv -t exec "$APP" 2>&1 | sed 's/^/   /'

echo "▶ [7/13] 打分发 zip → $UPDATES"
DIST_ZIP="$UPDATES/$APP_NAME-$VERSION.zip"
rm -f "$DIST_ZIP"
/usr/bin/ditto -c -k --keepParent "$APP" "$DIST_ZIP"

echo "▶ [8/13] 生成/更新 appcast(Sparkle 用 keychain 私钥签名)"
GEN_APPCAST="$(find "$HOME/Library/Developer/Xcode/DerivedData" -path '*artifacts*sparkle*' -name generate_appcast 2>/dev/null | head -1)"
if [ -z "$GEN_APPCAST" ]; then
  echo "✗ 找不到 generate_appcast(先在 Xcode 里构建一次以解析 Sparkle SPM)"; exit 1
fi
"$GEN_APPCAST" --download-url-prefix "$FEED_BASE_URL/" "$UPDATES"
grep -q "<sparkle:shortVersionString>$VERSION<" "$UPDATES/appcast.xml" \
  || { echo "✗ appcast 里没有 $VERSION"; exit 1; }

DMG="$BUILD/$APP_NAME-$VERSION.dmg"
if [ "$SKIP_DMG" -eq 1 ]; then
  echo "▶ [9/13] 打 dmg —— 跳过(--skip-dmg)"
else
  # GitHub Release 发的是 dmg,CDN 上给 Sparkle 的是 zip,两套产物。
  # app 里的公证票据只管 app 自己,dmg 还要单独签名 + 公证 + staple 一次,
  # 否则用户下载的镜像会被 Gatekeeper 拦。
  echo "▶ [9/13] 打 dmg 并单独公证"
  STAGE="$BUILD/dmg-stage"
  rm -rf "$STAGE" "$DMG"; mkdir -p "$STAGE"
  cp -R "$APP" "$STAGE/"
  ln -s /Applications "$STAGE/Applications"
  hdiutil create -volname "$APP_NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
  rm -rf "$STAGE"
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
  DMG_OUT="$(xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" || true
  if ! echo "$DMG_OUT" | grep -q "status: Accepted"; then
    echo "$DMG_OUT" | sed 's/^/   /'
    SUB_ID="$(echo "$DMG_OUT" | awk '/id:/ {print $2; exit}')"
    [ -n "$SUB_ID" ] && xcrun notarytool log "$SUB_ID" --keychain-profile "$NOTARY_PROFILE" || true
    echo "✗ dmg 公证未通过"; exit 1
  fi
  xcrun stapler staple "$DMG" >/dev/null
  xcrun stapler validate "$DMG" >/dev/null
  echo "   ✓ $DMG ($(du -h "$DMG" | cut -f1))"
fi

if [ "$SKIP_CDN" -eq 1 ]; then
  echo "▶ [10/13] 传 CDN —— 跳过(--skip-cdn)"
  echo "▶ [11/13] 刷 CDN 缓存 —— 跳过"
else
  echo "▶ [10/13] 传 CDN"
  for PAIR in "$DIST_ZIP:$APP_NAME-$VERSION.zip" \
              "$UPDATES/appcast.xml:appcast.xml" \
              "$CHANGELOG_JSON:changelog.json"; do
    SRC="${PAIR%%:*}"; NAME="${PAIR##*:}"
    cosput "$SRC" --key "$COS_PREFIX/$NAME" --cdn "${FEED_BASE_URL%/$COS_PREFIX}" >/dev/null
    echo "   ✓ $NAME"
  done

  # 覆盖写的对象在 CDN 边缘还是旧的(实测 X-Cache-Lookup: Cache Hit,
  # Last-Modified 停在上个版本)。源站对了不代表用户拉到的是对的,必须刷。
  echo "▶ [11/13] 刷 CDN 缓存"
  python3 "$ROOT/scripts/purge-cdn.py" \
    "$FEED_BASE_URL/appcast.xml" "$FEED_BASE_URL/changelog.json" | sed 's/^/   /'
  echo "   等缓存生效..."
  for _ in $(seq 1 20); do
    LIVE="$(curl -s "$FEED_BASE_URL/appcast.xml" | grep -m1 -oE '<sparkle:shortVersionString>[^<]*' | cut -d'>' -f2 || true)"
    [ "$LIVE" = "$VERSION" ] && break
    sleep 15
  done
fi

if [ "$SKIP_GITHUB" -eq 1 ]; then
  echo "▶ [12/13] 发 GitHub Release —— 跳过(--skip-github)"
else
  echo "▶ [12/13] 发 GitHub Release v$VERSION"
  NOTES="$(python3 "$ROOT/scripts/changelog-to-md.py" "$VERSION")"
  gh release create "v$VERSION" "$DMG" \
    --title "$APP_NAME $VERSION" --notes "$NOTES" | sed 's/^/   /'
fi

echo "▶ [13/13] 按用户视角验收(全部从公网读)"
if [ "$SKIP_CDN" -eq 1 ]; then
  echo "   跳过(--skip-cdn 时线上还是旧版)"
else
  python3 "$ROOT/scripts/verify-release.py" "$VERSION" --feed "$FEED_BASE_URL"
fi

echo ""
echo "✅ $VERSION 发完了"
[ "$SKIP_GITHUB" -eq 0 ] && echo "   GitHub: $(gh release view "v$VERSION" --json url -q .url 2>/dev/null)"
[ "$SKIP_CDN" -eq 0 ]    && echo "   更新源: $FEED_BASE_URL/appcast.xml"
exit 0
