"""Explicit image and variable-frame-rate movie fixtures for the vision worker."""

import math
import os
import unittest
from contextlib import nullcontext
from datetime import datetime, timedelta, timezone
from fractions import Fraction
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

import av
from PIL import Image, ImageDraw, ImageOps

from item_memory.catalog import CatalogStore
from item_memory.pipeline import process_video
from item_memory.vision import ITEM_LABELS, NEUTRAL, VisionEngine


def item_mask(size):
    width, height = size
    mask = Image.new("L", size)
    draw = ImageDraw.Draw(mask)
    draw.ellipse((width // 4, height // 4, width // 2 - 1, height // 2 - 1), fill=255)
    return mask


class FixtureVision(VisionEngine):
    """Deterministic SAM and SigLIP substitutes at the model boundary."""

    _torch = SimpleNamespace(inference_mode=nullcontext)

    def _segmenter(self, image, **options):
        mask = item_mask(image.size)
        tiny = Image.new("L", image.size)
        tiny.putpixel((0, 0), 255)
        return {
            "masks": [Image.new("L", image.size, 255), tiny, mask, mask.copy()],
            "scores": [0.99, 0.98, 0.95, 0.90],
        }

    def _classify(self, crops):
        self.crops = crops
        index = ITEM_LABELS.index(("mug", "Kitchen"))
        return [(index, 0.30, [1.0, 0.0]) for _ in crops]


def write_video_fixture(path):
    """Write a fixture with variable frame spacing and a nonzero initial PTS."""
    time_base = Fraction(1, 25)
    with av.open(str(path), mode="w") as output:
        stream = output.add_stream("mpeg4", rate=25)
        codec = stream.codec_context
        codec.width, codec.height = 192, 128
        codec.pix_fmt = "yuv420p"
        codec.time_base = time_base
        stream.set_display_rotation(90)
        image = Image.new("RGB", (192, 128), "orange")
        for pts in (25, 44, 68, 78, 100, 135):
            frame = av.VideoFrame.from_image(image)
            frame.time_base = time_base
            frame.pts = pts
            output.mux(stream.encode(frame))
        output.mux(stream.encode())


class VisionTests(unittest.TestCase):
    def test_segment_geometry_neutral_background_and_relative_assets(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            engine = FixtureVision(root)
            image = Image.new("RGB", (192, 128), "red")
            output = root / "fixture"
            results = engine.detect(image, output)
            self.assertEqual(len(results), 1)
            result = results[0]
            self.assertEqual(result["label"], "Mug")
            self.assertEqual(result["category"], "Kitchen")
            self.assertEqual(result["bbox"], [0.25, 0.25, 0.25, 0.25])
            self.assertEqual(result["confidence"], 0.95)
            self.assertEqual(engine.crops[0].getpixel((0, 0)), NEUTRAL)
            self.assertEqual(engine.crops[0].size, (224, 224))
            with Image.open(root / result["mask_path"]) as mask:
                self.assertEqual(mask.mode, "L")
                self.assertEqual(mask.size, image.size)
                self.assertEqual(set(mask.tobytes()), {0, 255})
                with Image.open(root / result["crop_path"]) as crop:
                    self.assertEqual(crop.mode, "RGBA")
                    self.assertEqual(crop.size, (48, 32))
                    self.assertEqual(crop.getpixel((0, 0)), (*NEUTRAL, 0))
                    self.assertEqual(crop.getpixel((24, 16)), (255, 0, 0, 255))
                    self.assertEqual(crop.getchannel("A").tobytes(), mask.crop(mask.getbbox()).tobytes())
            self.assertEqual(engine.detect(image, output), results)

    def test_weak_item_and_background_winners_write_no_evidence(self):
        mug_index = ITEM_LABELS.index(("mug", "Kitchen"))
        background_index = len(ITEM_LABELS)
        for index, score in ((mug_index, 0.29), (background_index, 0.49), (background_index, 0.95)):
            with self.subTest(index=index, score=score), TemporaryDirectory() as directory:
                root = Path(directory)
                engine = FixtureVision(root)
                image = Image.new("RGB", (192, 128), "red")
                with patch.object(engine, "_classify", return_value=[(index, score, [1.0, 0.0])]):
                    self.assertEqual(engine.detect(image, root / "fixture"), [])
                self.assertFalse(list(root.rglob("*.png")))

    def test_exif_orientation_is_normalized_before_segmentation(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            engine = FixtureVision(root)
            image = Image.new("RGB", (128, 192), "red")
            exif = image.getexif()
            exif[274] = 6
            image.info["exif"] = exif.tobytes()
            with patch.object(engine, "_segmenter", wraps=engine._segmenter) as segmenter:
                detections = engine.detect(image, root / "fixture")
            self.assertEqual(segmenter.call_args.args[0].size, (192, 128))
            self.assertNotIn(274, segmenter.call_args.args[0].getexif())
            self.assertEqual(len(detections), 1)
            with Image.open(root / detections[0]["mask_path"]) as mask:
                self.assertEqual(mask.size, (192, 128))
            self.assertEqual(detections[0]["bbox"], [0.25, 0.25, 0.25, 0.25])

    def test_short_edge_is_measured_at_native_resolution(self):
        for native_size, mask_size, mask_width, retained in (
            ((192, 128), (192, 128), 31, False),
            ((1536, 1024), (768, 512), 15, False),
            ((1536, 1024), (768, 512), 16, True),
        ):
            with (
                self.subTest(native_size=native_size, mask_width=mask_width),
                TemporaryDirectory() as directory,
            ):
                root = Path(directory)
                engine = FixtureVision(root)
                image = Image.new("RGB", native_size, "red")
                mask = Image.new("L", mask_size)
                ImageDraw.Draw(mask).rectangle((0, 0, mask_width - 1, 63), fill=255)
                proposals = {"masks": [mask], "scores": [0.95]}
                with (
                    patch.object(engine, "_segmenter", return_value=proposals),
                    patch.object(engine, "_classify", wraps=engine._classify) as classify,
                ):
                    detections = engine.detect(image, root / "fixture")
                if retained:
                    classify.assert_called_once()
                    self.assertEqual(len(detections), 1)
                    with Image.open(root / detections[0]["crop_path"]) as crop:
                        self.assertEqual(crop.size, (32, 128))
                else:
                    classify.assert_not_called()
                    self.assertEqual(detections, [])
                    self.assertFalse(list(root.rglob("*.png")))

    def test_output_cannot_escape_data_root(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            engine = FixtureVision(root / "data")
            with self.assertRaises(ValueError):
                engine.detect(Image.new("RGB", (96, 64)), root)


class PipelineTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.video = self.root / "synthetic-fixture.mov"
        write_video_fixture(self.video)
        self.store = CatalogStore(self.root)
        self.engine = FixtureVision(self.root)

    def run_fixture(self, recorded_at=None, progress_callback=None, **kwargs):
        source = self.store.create_source(
            self.video.name, source_path=self.video.name, recorded_at=recorded_at
        )
        result = process_video(
            self.video, self.root, source["id"], self.store, progress_callback,
            recorded_at, engine=self.engine, **kwargs,
        )
        return source, result

    def sightings(self):
        items = self.store.list_items()["items"]
        self.assertEqual(len(items), 1)
        return self.store.get_item(items[0]["id"])["sightings"]

    def test_vfr_offsets_rotation_progress_and_recorded_time(self):
        progress = []
        start = datetime(2025, 12, 2, 10, 9, tzinfo=timezone(timedelta(hours=8)))
        source, result = self.run_fixture(start, lambda *args: progress.append(args))
        self.assertEqual(result, {"processed_frames": 3, "item_count": 1})
        self.assertEqual(progress[0], (0.0, 0, 0))
        self.assertEqual(progress[-1], (1.0, 3, 1))
        sightings = self.sightings()
        self.assertEqual([entry["video_time_seconds"] for entry in sightings], [4.4, 2.12, 0])
        for entry in sightings:
            offset = entry["video_time_seconds"]
            observed_at = datetime.fromisoformat(entry["observed_at"])
            self.assertEqual(observed_at, start + timedelta(seconds=offset))
            self.assertEqual(observed_at.utcoffset(), timedelta(0))
            self.assertEqual(entry["timestamp_provenance"], "recorded_at")
            self.assertEqual(entry["video_url"], f"/media/{self.video.name}")
            with Image.open(self.root / entry["context_url"].removeprefix("/media/")) as image:
                self.assertEqual(image.size, (128, 192))
        self.assertEqual(
            process_video(self.video, self.root, source["id"], self.store, engine=self.engine),
            result,
        )
        self.assertEqual(len(self.sightings()), 3)

    def test_unknown_capture_time_uses_persisted_import_time(self):
        source, _ = self.run_fixture()
        for entry in self.sightings():
            offset = entry["video_time_seconds"]
            inferred = datetime.fromisoformat(source["created_at"]) + timedelta(seconds=offset)
            self.assertEqual(datetime.fromisoformat(entry["observed_at"]), inferred)
            self.assertEqual(entry["timestamp_provenance"], "import_time")

    def test_cancellation_between_samples(self):
        progress = []

        with self.assertRaises(InterruptedError):
            self.run_fixture(
                progress_callback=lambda *value: progress.append(value),
                cancel_check=lambda: progress[-1][1] > 0,
            )
        self.assertEqual(len(self.sightings()), 1)


@unittest.skipUnless(os.environ.get("ITEM_MEMORY_SMOKE_IMAGE"), "real-model photo fixture required")
class RealModelSmokeTest(unittest.TestCase):
    def test_prepared_models_emit_nonempty_binary_masks_and_unit_embeddings(self):
        path = Path(os.environ["ITEM_MEMORY_SMOKE_IMAGE"])
        device = os.getenv("ITEM_MEMORY_SMOKE_DEVICE", "cuda")
        with TemporaryDirectory() as directory, Image.open(path) as image:
            root = Path(directory)
            detections = VisionEngine(root, device=device).detect(image, root / "evidence")
            self.assertTrue(detections)
            self.assertLessEqual(len(detections), 20)
            for detection in detections:
                self.assertTrue(detection["label"])
                self.assertAlmostEqual(math.hypot(*detection["embedding"]), 1.0, places=4)
                with Image.open(root / detection["mask_path"]) as mask:
                    self.assertEqual(mask.size, ImageOps.exif_transpose(image).size)
                    self.assertEqual(set(mask.tobytes()), {0, 255})
                    self.assertIsNotNone(mask.getbbox())
                with Image.open(root / detection["crop_path"]) as crop:
                    self.assertEqual(crop.mode, "RGBA")
