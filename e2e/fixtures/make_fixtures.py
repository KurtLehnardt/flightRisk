"""Writes the synthetic E2E fixtures: three procedural PNGs, MANIFEST.json and the testsrc2 clip.

Nothing here is a photograph. The "mannequin" is a flat-shaded figure drawn from ellipses and rectangles. The
PNGs are deterministic (fixed drawing code, no randomness except a seeded generator), so ``--check`` can
regenerate them in memory and compare hashes of the decoded pixels (the PNG bytes vary with the zlib build). The H.264 clip comes from ffmpeg's ``testsrc2`` pattern and is
committed as a binary, so ``--check`` only verifies its hash against the manifest.

Usage:
    python e2e/fixtures/make_fixtures.py            # write PNGs and the manifest
    python e2e/fixtures/make_fixtures.py --clip     # also regenerate the clip with ffmpeg
    python e2e/fixtures/make_fixtures.py --check    # verify files against the manifest
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import random
import subprocess
import sys
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

HERE = Path(__file__).resolve().parent
MANIFEST = HERE / "MANIFEST.json"
CLIP = "tello_testsrc2.h264"
CLIP_SIZE = (960, 720)
CLIP_FPS = 30
CLIP_SECONDS = 2
IMAGE_SIZE = (600, 900)  # width x height, portrait, like a phone photo of a standing person


def _sky_and_ground(size: tuple[int, int]) -> tuple[Image.Image, ImageDraw.ImageDraw]:
    w, h = size
    img = Image.new("RGB", size, (150, 190, 225))
    d = ImageDraw.Draw(img)
    for y in range(h // 2):
        t = y / (h / 2)
        d.line([(0, y), (w, y)], fill=(int(150 + 60 * t), int(190 + 40 * t), int(225 + 15 * t)))
    d.rectangle([0, int(h * 0.62), w, h], fill=(96, 140, 80))
    return img, d


def mannequin() -> Image.Image:
    """A whole, upright, flat-shaded figure filling about 70 percent of the frame height."""
    w, h = IMAGE_SIZE
    img, d = _sky_and_ground(IMAGE_SIZE)
    cx = w // 2
    top, bottom = int(h * 0.12), int(h * 0.88)
    head_r = int(h * 0.055)
    d.ellipse([cx - head_r, top, cx + head_r, top + 2 * head_r], fill=(222, 184, 150))
    neck = top + 2 * head_r
    torso_bottom = neck + int(h * 0.27)
    d.rectangle([cx - 85, neck, cx + 85, torso_bottom], fill=(200, 40, 40))  # red jacket
    d.rectangle([cx - 135, neck + 8, cx - 85, neck + int(h * 0.24)], fill=(200, 40, 40))  # arms
    d.rectangle([cx + 85, neck + 8, cx + 135, neck + int(h * 0.24)], fill=(200, 40, 40))
    d.rectangle([cx - 135, neck + int(h * 0.24), cx - 85, neck + int(h * 0.28)], fill=(222, 184, 150))  # hands
    d.rectangle([cx + 85, neck + int(h * 0.24), cx + 135, neck + int(h * 0.28)], fill=(222, 184, 150))
    d.rectangle([cx - 80, torso_bottom, cx - 5, bottom - 20], fill=(40, 60, 130))  # blue trousers
    d.rectangle([cx + 5, torso_bottom, cx + 80, bottom - 20], fill=(40, 60, 130))
    d.rectangle([cx - 90, bottom - 20, cx - 5, bottom], fill=(30, 30, 30))  # shoes
    d.rectangle([cx + 5, bottom - 20, cx + 90, bottom], fill=(30, 30, 30))
    return img


def landscape() -> Image.Image:
    """Hills, a path and trees, and no figure of any kind."""
    w, h = IMAGE_SIZE
    img, d = _sky_and_ground(IMAGE_SIZE)
    rng = random.Random(7)
    d.polygon([(0, int(h * 0.62)), (w * 0.3, int(h * 0.45)), (w * 0.6, int(h * 0.6)), (w * 0.85, int(h * 0.48)),
               (w, int(h * 0.62))], fill=(70, 110, 90))
    d.polygon([(w * 0.42, h), (w * 0.58, h), (w * 0.52, int(h * 0.62)), (w * 0.48, int(h * 0.62))],
              fill=(180, 160, 120))
    for _ in range(9):
        x = rng.randint(20, w - 20)
        y = rng.randint(int(h * 0.64), int(h * 0.95))
        s = 14 + (y - int(h * 0.62)) // 8
        d.rectangle([x - 3, y, x + 3, y + s], fill=(90, 60, 40))
        d.ellipse([x - s, y - 2 * s, x + s, y + s // 2], fill=(40, 100, 50))
    return img


def blurred() -> Image.Image:
    return mannequin().filter(ImageFilter.GaussianBlur(radius=18))


IMAGES = {"mannequin.png": mannequin, "landscape.png": landscape, "mannequin_blurred.png": blurred}


def png_bytes(img: Image.Image) -> bytes:
    buf = io.BytesIO()
    img.save(buf, format="PNG", optimize=False)
    return buf.getvalue()


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def make_clip(path: Path) -> None:
    """Encode a short Annex B H.264 clip: baseline profile, an IDR every second, parameter sets repeated."""
    w, h = CLIP_SIZE
    cmd = [
        "ffmpeg", "-y", "-loglevel", "error",
        "-f", "lavfi", "-i", f"testsrc2=size={w}x{h}:rate={CLIP_FPS}:duration={CLIP_SECONDS}",
        "-c:v", "libx264", "-profile:v", "baseline", "-pix_fmt", "yuv420p", "-g", str(CLIP_FPS), "-bf", "0",
        "-x264-params", "repeat-headers=1:threads=1:keyint=%d" % CLIP_FPS, "-f", "h264", str(path),
    ]
    subprocess.run(cmd, check=True)


def pixel_hash(img: Image.Image) -> str:
    """Hash of the decoded pixels. The PNG bytes depend on the zlib build, the pixels do not."""
    rgb = img.convert("RGB")
    return sha256(f"{rgb.width}x{rgb.height}".encode() + rgb.tobytes())


def expected_hashes() -> dict[str, str]:
    """Pixel hashes of a fresh render of every image."""
    return {name: pixel_hash(fn()) for name, fn in IMAGES.items()}


def load_manifest() -> dict:
    return json.loads(MANIFEST.read_text())


def write(with_clip: bool) -> None:
    files: dict[str, dict] = {}
    for name, fn in IMAGES.items():
        data = png_bytes(fn())
        (HERE / name).write_bytes(data)
        files[name] = {"sha256": sha256(data), "pixels_sha256": pixel_hash(Image.open(io.BytesIO(data))),
                       "kind": "image", "synthetic": True}
    clip = HERE / CLIP
    if with_clip or not clip.exists():
        make_clip(clip)
    files[CLIP] = {"sha256": sha256(clip.read_bytes()), "kind": "video", "synthetic": True,
                   "width": CLIP_SIZE[0], "height": CLIP_SIZE[1], "fps": CLIP_FPS}
    MANIFEST.write_text(json.dumps({"files": dict(sorted(files.items()))}, indent=2) + "\n")


def check() -> list[str]:
    problems: list[str] = []
    files = load_manifest()["files"]
    for name, want in expected_hashes().items():
        if files.get(name, {}).get("pixels_sha256") != want:
            problems.append(f"manifest hash for {name} does not match the generator")
    for name, meta in files.items():
        p = HERE / name
        if not p.exists():
            problems.append(f"{name} is listed but missing")
        elif sha256(p.read_bytes()) != meta["sha256"]:
            problems.append(f"{name} differs from its manifest hash")
        elif "pixels_sha256" in meta and pixel_hash(Image.open(p)) != meta["pixels_sha256"]:
            problems.append(f"{name} pixels differ from the manifest")
    return problems


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--clip", action="store_true", help="regenerate the H.264 clip with ffmpeg")
    args = ap.parse_args(argv)
    if args.check:
        problems = check()
        for p in problems:
            print(p, file=sys.stderr)
        return 1 if problems else 0
    write(args.clip)
    return 0


if __name__ == "__main__":
    sys.exit(main())
