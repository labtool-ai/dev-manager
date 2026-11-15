#!/usr/bin/env bash
#
# DevManager 一键发版:构建 → Developer ID 签名 → 公证 → staple → 打包 → Sparkle 签名 → 生成 appcast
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
#
# 每次发版:
#   - 先把 project.yml 里的 MARKETING_VERSION 抬一位(如 0.1.0 → 0.2.0)
#   - 跑 ./scripts/release.sh
#   - 把 build/updates/ 里的 appcast.xml 和 DevManager-<版本>.zip 传到 FEED_BASE_URL 对应目录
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
# --------------------

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BUILD="$ROOT/build"
ARCHIVE="$BUILD/$APP_NAME.xcarchive"
EXPORT="$BUILD/export"
UPDATES="$BUILD/updates"           # generate_appcast 扫描这个目录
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

echo "▶ [1/8] 生成工程"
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

echo "▶ [2/8] Archive(Release) $MARKETING_VERSION ($PROJECT_VERSION)"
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

echo "▶ [3/8] 导出 Developer ID 签名 app"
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

echo "▶ [4/8] 预检内嵌组件签名"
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

echo "▶ [5/8] 公证(notarytool,可能几分钟)"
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

echo "▶ [6/8] staple(把公证票据钉进 app)"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl -a -vvv -t exec "$APP" 2>&1 | sed 's/^/   /'

echo "▶ [7/8] 打分发 zip → $UPDATES"
DIST_ZIP="$UPDATES/$APP_NAME-$VERSION.zip"
rm -f "$DIST_ZIP"
/usr/bin/ditto -c -k --keepParent "$APP" "$DIST_ZIP"

echo "▶ [8/8] 生成/更新 appcast(Sparkle 用 keychain 私钥签名)"
GEN_APPCAST="$(find "$HOME/Library/Developer/Xcode/DerivedData" -path '*artifacts*sparkle*' -name generate_appcast 2>/dev/null | head -1)"
if [ -z "$GEN_APPCAST" ]; then
  echo "✗ 找不到 generate_appcast(先在 Xcode 里构建一次以解析 Sparkle SPM)"; exit 1
fi
"$GEN_APPCAST" --download-url-prefix "$FEED_BASE_URL/" "$UPDATES"

echo ""
echo "✅ 完成。上传这两样到 $FEED_BASE_URL/ :"
echo "   - $UPDATES/appcast.xml"
echo "   - $DIST_ZIP"
echo ""
echo "   确认 project.yml 的 SUFeedURL = $FEED_BASE_URL/appcast.xml"
