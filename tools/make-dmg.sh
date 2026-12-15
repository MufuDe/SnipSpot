#!/bin/bash
# 打 DMG 安装包：./tools/make-dmg.sh [版本号]
# 产物：/tmp/SnipSpot-<版本>-universal.dmg（拖拽安装布局）
set -euo pipefail
cd "$(dirname "$0")/.."

VER="${1:-$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)}"
VOL="SnipSpot"
DMG_RW="/tmp/SnipSpot-rw.dmg"
DMG_OUT="/tmp/SnipSpot-${VER}-universal.dmg"
STAGE="/tmp/SnipSpot-dmg-stage"

# 分发用 ad-hoc 签名，但**不能**覆盖本地那份证书签名的 App：
# 本地 App 一旦变成 ad-hoc，TCC 的 designated requirement 就退回 cdhash，
# 于是每次重编译 macOS 都要重新要一遍屏幕录制权限。
echo "==> 分发构建（ad-hoc 签名，产物落在 /tmp，不动本地 SnipSpot.app）"
DIST=1 APP_OUT=/tmp/SnipSpot-dist/SnipSpot.app ./build.sh >/dev/null
rm -rf /tmp/SnipSpot-dist/Applications

echo "==> 准备素材"
rm -rf "$STAGE" "$DMG_RW" "$DMG_OUT"
mkdir -p "$STAGE/.background"
cp -R /tmp/SnipSpot-dist/SnipSpot.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"

# 背景图：浅色 + 一句提示（没有字体的机器上跳过，不影响安装）
if python3 - <<'PY' 2>/dev/null
from PIL import Image, ImageDraw, ImageFont
W, H = 660, 420
img = Image.new("RGB", (W, H), (247, 247, 250))
d = ImageDraw.Draw(img)
for y in range(H):                     # 一点点竖向渐变
    d.line([(0, y), (W, y)], fill=(247 - y // 28, 247 - y // 28, 252 - y // 30))
font = paths = None
for p in ["/System/Library/Fonts/PingFang.ttc", "/System/Library/Fonts/STHeiti Light.ttc"]:
    try:
        font = ImageFont.truetype(p, 20, index=0); break
    except Exception:
        continue
if font:
    text = "把左边的 SnipSpot 拖到右边的 Applications 里，就装好了"
    w = d.textlength(text, font=font)
    d.text(((W - w) / 2, 348), text, font=font, fill=(120, 120, 132))
img.save("/tmp/SnipSpot-dmg-stage/.background/bg.png")
PY
then echo "    背景图已生成"; else echo "    跳过背景图"; fi

# 卷图标也用 App 图标，Finder 侧栏里看着统一
cp /tmp/SnipSpot-dist/SnipSpot.app/Contents/Resources/AppIcon.icns "$STAGE/.VolumeIcon.icns" 2>/dev/null || true

echo "==> 创建磁盘镜像"
hdiutil create -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ \
    -format UDRW -ov "$DMG_RW" >/dev/null

echo "==> 设置窗口布局"
MOUNT_DIR="$(hdiutil attach "$DMG_RW" -nobrowse -readwrite | awk -F'\t' '/\/Volumes\//{print $NF; exit}')"
echo "    挂载于：$MOUNT_DIR"
osascript <<APPLESCRIPT >/dev/null 2>&1 || echo "    （布局脚本跳过，图标位置用系统默认）"
tell application "Finder"
    tell disk "$VOL"
        open
        set current view of container window to icon view
        set theViewOptions to the icon view options of container window
        set arrangement of theViewOptions to not arranged
        set icon size of theViewOptions to 128
        set text size of theViewOptions to 13
        try
            set background picture of theViewOptions to file ".background:bg.png"
        end try
        set the bounds of container window to {200, 140, 860, 560}
        set position of item "SnipSpot.app" of container window to {170, 190}
        set position of item "Applications" of container window to {490, 190}
        close
        open
        update without registering applications
        delay 1
        close
    end tell
end tell
APPLESCRIPT
sync
sleep 1
# Finder 有时会顺手清掉 .VolumeIcon.icns，这里补一次再打自定义图标标记
cp /tmp/SnipSpot-dist/SnipSpot.app/Contents/Resources/AppIcon.icns "$MOUNT_DIR/.VolumeIcon.icns" 2>/dev/null || true
if [ -f "$MOUNT_DIR/.VolumeIcon.icns" ] && command -v SetFile >/dev/null; then
    SetFile -a C "$MOUNT_DIR" && echo "    卷图标已设置"
fi
hdiutil detach "$MOUNT_DIR" -quiet || hdiutil detach "$MOUNT_DIR" -force -quiet

echo "==> 压缩"
hdiutil convert "$DMG_RW" -format UDZO -imagekey zlib-level=9 -o "$DMG_OUT" >/dev/null
rm -rf "$DMG_RW" "$STAGE"
echo "==> 完成：${DMG_OUT}（$(du -h "$DMG_OUT" | cut -f1)）"