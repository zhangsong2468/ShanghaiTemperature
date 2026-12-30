#!/usr/bin/env python3

import argparse
from pathlib import Path
from PIL import Image, ImageOps

SUPPORTED_EXTENSIONS = {
    ".jpg", ".jpeg", ".png",
    ".webp", ".bmp", ".tif", ".tiff"
}


def convert_image(source, destination, opacity):
    with Image.open(source) as original:
        image = ImageOps.exif_transpose(original)
        image = image.convert("RGBA")

        # 保留原始透明通道
        alpha = image.getchannel("A")

        # 整张图片转换为灰度
        gray = ImageOps.grayscale(
            image.convert("RGB")
        )

        # 设置透明度，保留原始透明关系
        alpha = alpha.point(
            lambda value: round(value * opacity)
        )

        # 生成支持透明度的灰度图片
        result = Image.merge(
            "RGBA",
            (gray, gray, gray, alpha)
        )

        destination.parent.mkdir(
            parents=True,
            exist_ok=True
        )

        result.save(
            destination,
            format="PNG",
            optimize=True
        )

        print(
            f"[OK] {source.name} "
            f"-> {destination.name} "
            f"({result.width}x{result.height})"
        )


def main():
    parser = argparse.ArgumentParser(
        description="Generate grayscale Nature photos"
    )

    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)

    parser.add_argument(
        "--opacity",
        type=float,
        default=0.85
    )

    args = parser.parse_args()

    source = args.source.expanduser().resolve()
    destination = args.destination.expanduser().resolve()

    if not source.is_dir():
        parser.error("Source directory does not exist")

    if not 0 <= args.opacity <= 1:
        parser.error("Opacity must be between 0 and 1")

    if source == destination or source in destination.parents:
        parser.error("Destination must be outside source")

    images = sorted(
        path for path in source.rglob("*")
        if path.is_file()
        and path.suffix.lower() in SUPPORTED_EXTENSIONS
        and not any(
            part.startswith(".")
            for part in path.relative_to(source).parts
        )
    )

    targets = set()
    success = 0
    failed = 0

    for path in images:
        relative = path.relative_to(source)

        target = (
            destination / relative
        ).with_suffix(".png")

        if target in targets:
            print(f"[FAIL] Duplicate output: {target}")
            failed += 1
            continue

        targets.add(target)

        try:
            convert_image(
                path,
                target,
                args.opacity
            )
            success += 1

        except Exception as error:
            print(f"[FAIL] {path}: {error}")
            failed += 1

    print("\n" + "=" * 50)
    print(f"Total:   {len(images)}")
    print(f"Success: {success}")
    print(f"Failed:  {failed}")
    print(f"Opacity: {args.opacity:.0%}")
    print(f"Output:  {destination}")

    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
