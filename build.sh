#!/bin/bash
# 构建 SnipSpot.app（通用二进制：arm64 + x86_64，macOS 14+）
#   ./build.sh            本地构建（用本地自签名证书签名，TCC 不用反复授权）
#   DIST=1 ./build.sh     分发构建（ad-hoc 签名，给别人的机器用）
set -euo pipefail
cd "$(dirname "$0")"

APP="${APP_OUT:-$(pwd)/SnipSpot.app}"
BIN="SnipSpot"
TARGET_MIN="14.0"
ARCHS="${ARCHS:-arm64 x86_64}"

rm -rf "$APP" build
mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources"

FRAMEWORKS=(-framework AppKit -framework ScreenCaptureKit -framework Carbon
            -framework CoreImage -framework QuartzCore -framework ApplicationServices)

echo "==> 编译（${ARCHS}）"
SLICES=()
for arch in $ARCHS; do
    OUT="build/$BIN-$arch"
    swiftc -O -wmo -swift-version 5 \
        -target "${arch}-apple-macos${TARGET_MIN}" \
        "${FRAMEWORKS[@]}" \
        Sources/*.swift \
        -o "$OUT"
    SLICES+=("$OUT")
done

if [ ${#SLICES[@]} -gt 1 ]; then
    lipo -create "${SLICES[@]}" -output "$APP/Contents/MacOS/$BIN"
else
    cp "${SLICES[0]}" "$APP/Contents/MacOS/$BIN"
fi
# 去掉符号表，体积更小（崩溃栈会少行号，本地调试时把下面这行注释掉）
strip -x "$APP/Contents/MacOS/$BIN" 2>/dev/null || true
echo "==> 架构：$(lipo -archs "$APP/Contents/MacOS/${BIN}")，主程序 $(du -h "$APP/Contents/MacOS/$BIN" | cut -f1)"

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

IDENTITY="SnipSpot Local Signing"
if [ "${DIST:-0}" = "1" ]; then
    /usr/bin/codesign --force --deep --sign - "$APP" 2>/dev/null || true
    echo "==> 已签名：ad-hoc（分发用，别人首次打开需右键 → 打开）"
else
    # 本地构建必须用固定的自签名证书：ad-hoc 签名的 designated requirement 是 cdhash，
    # 每编译一次就变成"另一个 App"，macOS 于是每次都要重新授权屏幕录制/辅助功能。
    if [ ! -f signing/cert.pem ]; then
        ./make-signing-cert.sh || true
    fi
    if /usr/bin/codesign --force --deep --sign "$IDENTITY" "$APP" 2>/dev/null; then
        REQ="$(/usr/bin/codesign -d -r- "$APP" 2>&1 | grep designated || true)"
        echo "==> 已签名：$IDENTITY"
        echo "    $REQ"
        case "$REQ" in
            *cdhash*) echo "    ⚠️ 拿到的是 ad-hoc 式要求，权限可能还会反复要" ;;
        esac
    else
        /usr/bin/codesign --force --deep --sign - "$APP" 2>/dev/null || true
        echo "==> ⚠️ 证书签名失败，已退回 ad-hoc（重编译后要重新授权屏幕录制）；跑 ./make-signing-cert.sh 可修"
    fi
fi

echo "==> 完成：${APP}（$(du -sh "$APP" | cut -f1)）"