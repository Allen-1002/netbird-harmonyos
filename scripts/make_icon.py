"""生成鸿蒙分层图标（background/foreground 1024x1024）与启动图标。

设计：橙色渐变底 + 白色网状节点（中心节点连接三个外围节点，外围互相连通），
表达点对点组网。用 4 倍超采样画再缩小，得到抗锯齿边缘。
用法：python make_icon.py <输出目录>
"""
import math
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

SIZE = 1024
SS = 4  # 超采样倍数
TOP = (255, 160, 80)
BOTTOM = (232, 89, 12)


def lerp(a, b, t):
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))


def background():
    img = Image.new("RGB", (SIZE, SIZE))
    px = img.load()
    for y in range(SIZE):
        for x in range(SIZE):
            # 左上到右下的对角渐变
            t = (x * 0.35 + y * 0.65) / SIZE
            px[x, y] = lerp(TOP, BOTTOM, min(1.0, max(0.0, t)))
    # 左上角柔光
    glow = Image.new("L", (SIZE, SIZE), 0)
    ImageDraw.Draw(glow).ellipse((-260, -320, 620, 520), fill=90)
    glow = glow.filter(ImageFilter.GaussianBlur(160))
    white = Image.new("RGB", (SIZE, SIZE), (255, 236, 214))
    return Image.composite(white, img, glow)


def nodes():
    c = SIZE / 2
    r = 250  # 外围节点到中心的距离（落在 2/3 安全区内）
    pts = [(c, c + 18)]
    for k in range(3):
        a = math.radians(-90 + k * 120)
        pts.append((c + r * math.cos(a), c + 18 + r * math.sin(a)))
    return pts


def foreground():
    big = SIZE * SS
    img = Image.new("RGBA", (big, big), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    pts = [(x * SS, y * SS) for x, y in nodes()]
    center, outer = pts[0], pts[1:]
    edge = (255, 255, 255, 235)
    w = 34 * SS
    # 外围三角
    for i in range(3):
        d.line([outer[i], outer[(i + 1) % 3]], fill=(255, 255, 255, 150), width=int(w * 0.8))
    # 中心辐条
    for p in outer:
        d.line([center, p], fill=edge, width=w)
    # 节点：外圈白、内点橙，中心更大
    for i, (x, y) in enumerate(pts):
        R = (96 if i == 0 else 70) * SS
        d.ellipse((x - R, y - R, x + R, y + R), fill=(255, 255, 255, 255))
        r = R * 0.42
        d.ellipse((x - r, y - r, x + r, y + r), fill=BOTTOM + (255,))
    return img.resize((SIZE, SIZE), Image.LANCZOS)


def main(out: Path):
    out.mkdir(parents=True, exist_ok=True)
    bg = background()
    fg = foreground()
    bg.save(out / "background.png")
    fg.save(out / "foreground.png")
    # 启动页图标：合成后裁成圆角方形
    comp = bg.convert("RGBA")
    comp.alpha_composite(fg)
    mask = Image.new("L", (SIZE * SS, SIZE * SS), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, SIZE * SS, SIZE * SS), radius=230 * SS, fill=255)
    comp.putalpha(mask.resize((SIZE, SIZE), Image.LANCZOS))
    comp.resize((288, 288), Image.LANCZOS).save(out / "startIcon.png")
    comp.resize((512, 512), Image.LANCZOS).save(out / "preview.png")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
