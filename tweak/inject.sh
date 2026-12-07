#!/usr/bin/env bash
#
# 把 ETSInject.dylib 注入 EtsStudent.app 并重新打包成 ipa（macOS）
#
# 用法:
#   ./inject.sh /path/to/EtsStudent.app ./ETSInject.dylib
#
# 需要: brew install optool ldid
#
set -euo pipefail

APP="${1:?用法: ./inject.sh <EtsStudent.app> <ETSInject.dylib>}"
DYLIB="${2:?}"
APP=$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")
DYLIB=$(cd "$(dirname "$DYLIB")" && pwd)/$(basename "$DYLIB")
EXEC="$APP/EtsStudent"

[[ -d "$APP" ]] || { echo "找不到 app: $APP"; exit 1; }
[[ -f "$EXEC" ]] || { echo "找不到可执行文件: $EXEC"; exit 1; }
[[ -f "$DYLIB" ]] || { echo "找不到 dylib: $DYLIB"; exit 1; }

echo "==> 备份原二进制"
cp "$EXEC" "$EXEC.bak"

echo "==> 注入 LC_LOAD_DYLIB"
optool install -c load -p "@executable_path/Frameworks/ETSInject.dylib" -t "$EXEC"

echo "==> 拷贝 dylib"
mkdir -p "$APP/Frameworks"
cp "$DYLIB" "$APP/Frameworks/ETSInject.dylib"

echo "==> 校验"
otool -L "$EXEC" | grep -i ets || true

echo "==> ad-hoc 重签（Sideloadly/AltStore 还会再签一次）"
mkdir -p "$APP/Frameworks"
if command -v ldid >/dev/null; then
  ldid -S"$APP/Frameworks/ETSInject.dylib" || true
fi
codesign --force --deep --sign - "$APP"

echo "==> 打包 ipa"
WORK=$(mktemp -d)
mkdir -p "$WORK/Payload"
cp -R "$APP" "$WORK/Payload/"
OUT="$(dirname "$APP")/EtsStudent-injected.ipa"
(cd "$WORK" && zip -qry "$OUT" Payload)
rm -rf "$WORK"
echo "完成: $OUT"
