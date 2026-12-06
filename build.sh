#!/usr/bin/env bash
#
# 构建 EtsAnswerInjector.ipa（在 macOS + Xcode 上运行）
#
#   ./build.sh              # 未签名 .ipa，用 TrollStore 安装
#   ./build.sh --sign-only  # 只重签现有 Payload（自定义证书时用）
#
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="EtsAnswerInjector"
CONFIG="Release"

if ! command -v xcodegen >/dev/null 2>&1; then
  echo "缺少 xcodegen：brew install xcodegen"
  exit 1
fi

echo "==> 生成 Xcode 工程"
xcodegen generate

echo "==> 编译 (device, Release, 不签名)"
xcodebuild \
  -project "$APP_NAME.xcodeproj" \
  -scheme "$APP_NAME" \
  -configuration "$CONFIG" \
  -sdk iphoneos \
  -derivedDataPath build \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  build | tail -n 25

APP="build/Build/Products/$CONFIG-iphoneos/$APP_NAME.app"
[ -d "$APP" ] || { echo "构建产物不存在: $APP"; exit 1; }

echo "==> 打包"
rm -rf Payload "$APP_NAME.ipa"
mkdir -p Payload
cp -R "$APP" Payload/

if command -v ldid >/dev/null 2>&1; then
  echo "==> ldid 注入 entitlements（App Group）"
  ldid -S"$APP_NAME.entitlements" "Payload/$APP_NAME.app/$APP_NAME"
else
  echo "!! 没装 ldid：brew install ldid"
  echo "!! 未签名的包交给 TrollStore 安装时，它会自动带上 App Group entitlement"
fi

zip -qry "$APP_NAME.ipa" Payload
rm -rf Payload Payload.tmp

echo
echo "完成：$(pwd)/$APP_NAME.ipa"
echo "安装：TrollStore / Sideloadly(需把 group.com.ets.injector 写进 App ID 与描述文件)"
