#!/usr/bin/env python3
"""生成 SnipSpot 的 1024 应用图标：紫 squircle + 四角裁剪框 + 正中间图钉。
用法：python3 tools/make-icon.py assets/icon-1024.png
"""
import sys, math
from PIL import Image, ImageDraw

S = 4                      # 超采样倍数
SIZE = 1024
INSET = 100                # macOS 图标内容内边距（内容 824）
SS = SIZE * S

def squircle_mask(size, inset, radius_ratio=0.2246):
    """近似 macOS 圆角矩形（squircle）。"""
    img = Image.new("L", (size, size), 0)
    d = ImageDraw.Draw(img)
    m = inset
    w = size - 2 * m
    r = w * radius_ratio
    d.rounded_rectangle([m, m, m + w, m + w], radius=r, fill=255)
    return img

def diagonal_gradient(size, c_bright, c_dark):
    """右上亮、左下暗的对角线性渐变。"""
    img = Image.new("RGB", (size, size))
    px = img.load()
    for y in range(size):
        for x in range(size):
            t = ((size - x) + y) / (2.0 * size)
            t = min(1.0, max(0.0, (t - 0.18) / 0.64))
            px[x, y] = tuple(int(c_bright[i] + (c_dark[i] - c_bright[i]) * t) for i in range(3))
    return img

def rounded_bar(d, x0, y0, x1, y1, width, fill):
    """任意方向的粗线，两端圆头。"""
    r = width / 2.0
    dx, dy = x1 - x0, y1 - y0
    L = math.hypot(dx, dy)
    if L < 1e-6:
        d.ellipse([x0 - r, y0 - r, x0 + r, y0 + r], fill=fill)
        return
    ux, uy = dx / L, dy / L
    px, py = -uy * r, ux * r
    d.polygon([(x0 + px, y0 + py), (x1 + px, y1 + py),
               (x1 - px, y1 - py), (x0 - px, y0 - py)], fill=fill)
    d.ellipse([x0 - r, y0 - r, x0 + r, y0 + r], fill=fill)
    d.ellipse([x1 - r, y1 - r, x1 + r, y1 + r], fill=fill)

def main(out):
    canvas = Image.new("RGBA", (SS, SS), (0, 0, 0, 0))
    mask = squircle_mask(SS, INSET * S)
    grad = diagonal_gradient(SS, (146, 66, 208), (66, 28, 128))
    canvas.paste(grad, (0, 0), mask)

    d = ImageDraw.Draw(canvas)
    s = S
    # 裁剪框四角：内容框 100..924，内缩到 200..824 的视觉框
    box_l, box_t, box_r, box_b = 216 * s, 216 * s, 808 * s, 808 * s
    arm = 128 * s          # 角臂长度
    stroke = 42 * s        # 线宽
    white = (255, 255, 255, 255)
    for cx, cy, sx, sy in [(box_l, box_t, 1, 1), (box_r, box_t, -1, 1),
                           (box_l, box_b, 1, -1), (box_r, box_b, -1, -1)]:
        rounded_bar(d, cx, cy, cx + sx * arm, cy, stroke, white)   # 横臂
        rounded_bar(d, cx, cy, cx, cy + sy * arm, stroke, white)   # 竖臂

    # 正中间图钉：正交画一枚图钉，旋 45° 指向左下，再把包围盒缩到目标尺寸
    P = 480                      # 留足旋转余量，避免裁角
    pin = Image.new("RGBA", (P, P), (0, 0, 0, 0))
    pd = ImageDraw.Draw(pin)
    cx = P / 2
    head_cy, head_r = 128, 60          # 圆头
    disc_top, disc_bot, disc_hw = 160, 196, 66   # 图钉盘
    tip_y = 352                        # 针尖
    pd.polygon([(cx - 13, disc_bot - 6), (cx + 13, disc_bot - 6), (cx, tip_y)], fill=white)
    pd.rounded_rectangle([cx - disc_hw, disc_top, cx + disc_hw, disc_bot], radius=20, fill=white)
    pd.ellipse([cx - head_r, head_cy - head_r, cx + head_r, head_cy + head_r], fill=white)
    pin = pin.rotate(-45, resample=Image.BICUBIC, expand=True)
    pin = pin.crop(pin.getbbox())

    target = 300 * s
    ratio = target / max(pin.width, pin.height)
    pin = pin.resize((max(1, int(pin.width * ratio)), max(1, int(pin.height * ratio))),
                     Image.LANCZOS)
    canvas.alpha_composite(pin, (int(514 * s - pin.width / 2), int(498 * s - pin.height / 2)))

    canvas = canvas.resize((SIZE, SIZE), Image.LANCZOS)
    canvas.save(out)
    print("wrote", out)

if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "assets/icon-1024.png")