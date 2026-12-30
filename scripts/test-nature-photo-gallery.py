#!/usr/bin/env python3
"""Offline tests using synthetic images; no application or real photos required."""
import importlib.util
import json
import shutil
import tempfile
import unittest
from pathlib import Path

from PIL import Image

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("prepare_gallery", SCRIPTS / "prepare-nature-photo-gallery.py")
gallery = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gallery)


class GalleryTest(unittest.TestCase):
    def test_catalog_mapping(self):
        entries = json.loads((gallery.NATURE / "PhotoGallery/species.json").read_text())
        rows = {row["id"]: row for row in json.loads((gallery.NATURE / "bird.json").read_text())}
        self.assertEqual(len(entries), 19)
        self.assertEqual(len({entry["id"] for entry in entries}), 19)
        for entry in entries:
            if entry["id"].startswith("gallery."):
                self.assertNotIn(entry["id"], rows)
                self.assertTrue(entry["groupEnglish"])
                self.assertTrue(entry["groupDescription"])
            else:
                self.assertTrue(rows[entry["id"]]["description"].strip())
                self.assertEqual(rows[entry["id"]]["descriptionQuality"], "complete")
        self.assertNotIn("具体物种未确定", next(entry for entry in entries if entry["id"] == "gallery.geese")["groupDescription"])
        self.assertEqual({entry["number"] for entry in entries}, set(range(1, 20)))
        self.assertEqual(next(entry for entry in entries if entry["id"] == "inat.13695")["name"], "白鹡鸰")
        self.assertGreater(len(next(entry for entry in entries if entry["id"] == "inat.199")["alternateNames"]), 1)

    def test_import_and_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            nature = root / "Nature"
            (nature / "PhotoGallery").mkdir(parents=True)
            shutil.copyfile(gallery.NATURE / "bird.json", nature / "bird.json")
            shutil.copyfile(gallery.NATURE / "PhotoGallery/species.json",
                            nature / "PhotoGallery/species.json")
            source = root / "photos"
            for name in ("001_矶鹬", "015_小白鹭"):
                (source / name).mkdir(parents=True)
                Image.new("RGBA", (23, 17), (100, 180, 40, 123)).save(source / name / "01.png")

            with self.assertRaises(ValueError):
                gallery.prepare(source, nature=nature)

            gallery.prepare(source, nature=nature, allow_partial=True)
            output = nature / "PhotoGallery/Images"
            self.assertEqual(len(list(output.rglob("*.png"))), 4)
            color = output / "inat.3978/01-color.png"
            gray = output / "inat.3978/01-gray.png"
            with Image.open(color) as original, Image.open(gray) as converted:
                self.assertEqual(original.size, (23, 17))
                self.assertEqual(converted.size, original.size)
                self.assertEqual(original.getpixel((0, 0)), (100, 180, 40, 123))
                r, g, b, a = converted.getpixel((0, 0))
                self.assertEqual(r, g)
                self.assertEqual(g, b)
                self.assertEqual(a, 123)
            previous = color.read_bytes()
            for index in range(2, 12):
                Image.new("RGB", (2, 2)).save(source / "001_矶鹬" / f"{index:02}.png")
            (source / "019_大雁群").mkdir()
            Image.new("RGB", (3, 2)).save(source / "019_大雁群" / "01.png")
            gallery.prepare(source, nature=nature, allow_partial=True)
            self.assertEqual(color.read_bytes(), previous)
            self.assertEqual(len(list(output.rglob("*.png"))), 26)
            self.assertTrue((output / "inat.3978/11-gray.png").is_file())
            self.assertTrue((output / "gallery.geese/01-gray.png").is_file())
            self.assertTrue((source / "001_矶鹬/01.png").exists())
            for index in range(2, 12):
                (source / "001_矶鹬" / f"{index:02}.png").unlink()
            gallery.prepare(source, nature=nature, allow_partial=True, max_side=10)
            with Image.open(color) as resized:
                self.assertEqual(resized.size, (10, 7))
            with Image.open(source / "001_矶鹬/01.png") as original:
                self.assertEqual(original.size, (23, 17))


if __name__ == "__main__":
    unittest.main()
