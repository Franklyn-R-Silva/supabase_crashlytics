#!/usr/bin/env python3
"""Builds the README dashboard screenshots and GIF from rendered frames.

1. Render the frames (from example/dashboard):
       flutter test tool/capture_media_test.dart
2. Assemble them (from the repository root):
       python3 tool/build_media.py

Requires Pillow. Frames are read from screenshots/frames/<scene>/ and the
results are written to screenshots/. The banner is not built here: see the
header of tool/banner.html.
"""

from __future__ import annotations

from pathlib import Path

from PIL import Image, ImageChops

ROOT = Path(__file__).resolve().parent.parent
FRAMES = ROOT / "screenshots" / "frames"
OUT = ROOT / "screenshots"

# pub.dev refuses screenshots over 4 MB; a README GIF past 2 MB or 8 s loads
# slowly and loses the reader before it loops.
MAX_STILL_BYTES = 4_000_000
MAX_GIF_BYTES = 2_000_000
MAX_GIF_MS = 8_000


def _frames(scene: str) -> tuple[list[Path], list[int]]:
    directory = FRAMES / scene
    files = sorted(directory.glob("*.png"))
    durations_file = directory / "durations.txt"
    # Every capture writes durations.txt when it finishes; without it the
    # capture stopped partway and the frames are incomplete.
    if not files or not durations_file.exists():
        raise SystemExit(f"{scene}: no finished capture in {directory}")
    durations = [int(x) for x in durations_file.read_text().split()]
    if len(durations) != len(files):
        raise SystemExit(f"{scene}: {len(files)} frames, {len(durations)} durations")
    return files, durations


def _resize(image: Image.Image, width: int) -> Image.Image:
    height = round(image.height * width / image.width)
    return image.resize((width, height), Image.LANCZOS)


def build_gif(scene: str, width: int, rest: int) -> None:
    files, durations = _frames(scene)
    frames: list[Image.Image] = []
    times: list[int] = []
    previous = None
    for file, duration in zip(files, durations):
        image = _resize(Image.open(file).convert("RGB"), width)
        # Merge frames identical to the previous one into a longer frame.
        if previous is not None and ImageChops.difference(image, previous).getbbox() is None:
            times[-1] += duration
            continue
        frames.append(image)
        times.append(duration)
        previous = image
    times[-1] += rest  # rest on the last frame before looping

    # One palette for the whole animation, sampled across it, so colours do not
    # shift from frame to frame. No dithering: flat UI compresses far better.
    # Octree, not median cut: median cut merges small saturated marks (the red
    # fatal icons, the chart legend) into the greys around them.
    step = max(1, len(frames) // 16)
    sample = frames[::step]
    strip = Image.new("RGB", (width, frames[0].height * len(sample)))
    for i, frame in enumerate(sample):
        strip.paste(frame, (0, i * frames[0].height))
    palette = strip.quantize(colors=256, method=Image.Quantize.FASTOCTREE)
    quantized = [f.quantize(palette=palette, dither=Image.Dither.NONE) for f in frames]

    target = OUT / f"{scene}.gif"
    quantized[0].save(
        target,
        save_all=True,
        append_images=quantized[1:],
        duration=times,
        loop=0,
        optimize=True,
        disposal=1,
    )
    size, total = target.stat().st_size, sum(times)
    print(f"{target.name}: {len(quantized)} frames, {total / 1000:.1f} s, {size / 1e6:.2f} MB")
    if size > MAX_GIF_BYTES or total > MAX_GIF_MS:
        raise SystemExit(f"{target.name}: over {MAX_GIF_BYTES / 1e6} MB or {MAX_GIF_MS / 1000} s")


def build_still(scene: str, width: int, name: str) -> None:
    files, _ = _frames(scene)
    image = _resize(Image.open(files[-1]).convert("RGB"), width)
    target = OUT / f"{name}.png"
    image.save(target, optimize=True)
    size = target.stat().st_size
    print(f"{target.name}: {image.width}x{image.height}, {size / 1e6:.2f} MB")
    if size > MAX_STILL_BYTES:
        raise SystemExit(f"{target.name}: over {MAX_STILL_BYTES / 1e6} MB")


def main() -> None:
    OUT.mkdir(exist_ok=True)
    build_still("still_overview", 1600, "overview")
    build_still("still_issue", 1600, "issue")
    build_still("still_performance", 1600, "performance")
    build_gif("tour", 800, rest=1000)


if __name__ == "__main__":
    main()
