#!/bin/bash
# 构建 SnipSpot.app（arm64 macOS 14+）
set -euo pipefail
cd "$(dirname "$0")"

APP="SnipSpot.app"
BIN="SnipSpot"

rm -rf "$APP" build
mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "==> 编译"
swiftc -O -swift-version 5 \
    -target arm64-apple-macos14.0 \
    -framework AppKit -framework ScreenCaptureKit -framework Carbon \
    -framework CoreImage -framework QuartzCore -framework ApplicationServices \
    Sources/*.swift \
    -o "$APP/Contents/MacOS/$BIN"

cp Info.plist "$APP/Contents/Info.plist"

# 图标：从 assets/icon-1024.png 现场生成 AppIcon.icns
if [ -f assets/icon-1024.png ] && command -v iconutil >/dev/null; then
    SET=build/AppIcon.iconset
    mkdir -p "$SET"
    for s in 16 32 128 256 512; do
        sips -z "$s" "$s" assets/icon-1024.png --out "$SET/icon_${s}x${s}.png" >/dev/null
        sips -z $((s * 2)) $((s * 2)) assets/icon-1024.png --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# 优先用本地自签名证书：TCC 权限绑定证书，重编译不用重新授权
IDENTITY="SnipSpot Local Signing"
if security find-certificate -c "$IDENTITY" ~/Library/Keychains/login.keychain-db >/dev/null 2>&1 \
   && /usr/bin/codesign --force --deep --sign "$IDENTITY" "$APP" 2>/dev/null; then
    echo "==> 已签名：$IDENTITY"
else
    /usr/bin/codesign --force --deep --sign - "$APP" 2>/dev/null || true
    echo "==> 没有自签名证书，已退回 ad-hoc（重编译后要重新授权屏幕录制）；跑 ./make-signing-cert.sh 可生成"
fi

echo "==> 完成：$PWD/$APP"