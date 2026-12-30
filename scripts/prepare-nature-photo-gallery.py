#!/usr/bin/env python3
"""Prepare original-size color/gray photo pairs for the optional Nature panel."""
import argparse
import json
import re
import shutil
import tempfile
import unicodedata
from pathlib import Path

from PIL import Image, ImageOps
from generate_nature_gray_images import SUPPORTED_EXTENSIONS, convert_image

ROOT = Path(__file__).resolve().parents[1]
NATURE = ROOT / "App/Resources/Nature"


def normalized(name):
    return unicodedata.normalize("NFC", name).strip().casefold()


def folder_key(name):
    return normalized(re.sub(r"^\d{3}[_-]\s*", "", name))


def prepare(source, nature=NATURE, allow_partial=False, max_side=None):
    if max_side is not None and max_side < 1:
        raise ValueError("max_side must be positive")
    source = source.expanduser().resolve()
    gallery = (nature / "PhotoGallery").resolve()
    destination = gallery / "Images"

    if not source.is_dir():
        raise ValueError(f"Source is not a directory: {source}")
    if source == gallery or gallery in source.parents or source in gallery.parents:
        raise ValueError("Source must be separate from the generated gallery")

    entries = json.loads((gallery / "species.json").read_text(encoding="utf-8"))
    catalog = {
        row["id"]: row
        for row in json.loads((nature / "bird.json").read_text(encoding="utf-8"))
    }
    directories = {}
    for path in source.iterdir():
        if path.is_dir() and not path.name.startswith("."):
            directories.setdefault(folder_key(path.name), []).append(path)

    batches = []
    missing = []
    used = set()
    for entry in entries:
        sid = entry["id"]
        species = catalog.get(sid)
        if not re.fullmatch(r"(?:inat\.\d+|seed\.[a-z0-9_]+|gallery\.[a-z0-9_]+)", sid):
            raise ValueError(f"Invalid photo group ID: {sid}")
        if species is None:
            if not sid.startswith("gallery.") or not all(
                entry.get(field, "").strip() for field in ("groupEnglish", "groupDescription")
            ):
                raise ValueError(f"Missing Nature data: {entry['name']} ({sid})")
        elif not species.get("description", "").strip():
            raise ValueError(f"Missing Nature description: {entry['name']} ({sid})")
        keys = {normalized(entry["name"]), normalized(sid)}
        # Do not accept a generic White Wagtail folder for the black-backed form.
        if species is not None and not entry.get("catalogNote"):
            keys.update(normalized(species[field]) for field in ("zh", "en", "scientific"))
        candidates = sorted({p for key in keys for p in directories.get(key, [])})
        if len(candidates) > 1:
            raise ValueError(f"{entry['name']}: more than one matching folder: {candidates}")
        if not candidates:
            missing.append(entry["name"])
            continue
        directory = candidates[0]
        prefix = re.match(r"^(\d{3})[_-]", directory.name)
        if prefix and entry.get("number") is not None and int(prefix.group(1)) != entry["number"]:
            raise ValueError(f"{directory.name}: expected directory number {entry['number']:03d}")
        used.add(directory)
        images = sorted(
            (p for p in directory.iterdir()
             if p.is_file() and not p.name.startswith(".")
             and p.suffix.lower() in SUPPORTED_EXTENSIONS),
            key=lambda p: normalized(p.name)
        )
        if not images:
            missing.append(entry["name"])
            continue
        batches.append((entry, images))

    if missing:
        print("Missing species folders/photos: " + "、".join(missing))
        if not allow_partial:
            raise ValueError("Use --allow-partial only for a deliberate partial test")
    if not batches:
        raise ValueError("No usable species folders")
    unused = sorted(p.name for paths in directories.values() for p in paths if p not in used)
    if unused:
        print("Ignored unrelated folders: " + "、".join(unused))

    # Stage every pair before replacing the generated Images directory.
    # Neither the source photographs nor any existing Nature ART are changed.
    with tempfile.TemporaryDirectory(prefix=".photo-gallery-", dir=gallery) as temp:
        staging = Path(temp) / "Images"
        backup = Path(temp) / "previous"
        staging.mkdir()
        total = 0
        for entry, images in batches:
            target = staging / entry["id"]
            target.mkdir()
            for index, path in enumerate(images, 1):
                color = target / f"{index:02d}-color.png"
                gray = target / f"{index:02d}-gray.png"
                with Image.open(path) as original:
                    image = ImageOps.exif_transpose(original).convert("RGBA")
                    # Original photos remain untouched. An optional display-size
                    # limit reduces the app bundle without cropping any content.
                    if max_side is not None:
                        image.thumbnail((max_side, max_side), Image.Resampling.LANCZOS)
                    image.save(color, format="PNG", optimize=True)
                # Reuse the existing full-image grayscale utility.
                # Opacity is applied once, at display time in SwiftUI.
                convert_image(color, gray, 1.0)
                total += 1
            print(f"{entry['name']} ({entry['id']}): {len(images)} photos")

        if destination.is_symlink() or (destination.exists() and not destination.is_dir()):
            raise ValueError(f"Refusing to replace non-directory: {destination}")
        if destination.exists():
            destination.rename(backup)
        try:
            staging.rename(destination)
        except BaseException:
            if backup.exists():
                backup.rename(destination)
            raise
        if backup.exists():
            shutil.rmtree(backup)
    print(f"PASS: {len(batches)} groups, {total} photos, {total} grayscale pairs")
    print(f"Output: {destination}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Directory containing one folder per bird species")
    parser.add_argument("--allow-partial", action="store_true",
                        help="Allow fewer than all configured groups; replaces the entire generated Images directory")
    parser.add_argument("--max-side", type=int,
                        help="Optional maximum side length for app copies (originals unchanged)")
    args = parser.parse_args()
    try:
        prepare(args.source, allow_partial=args.allow_partial, max_side=args.max_side)
    except (ValueError, OSError) as error:
        parser.exit(1, f"ERROR: {error}\n")


if __name__ == "__main__":
    main()
