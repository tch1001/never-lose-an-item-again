import copy
import io
import json
from pathlib import Path
import sqlite3
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

from PIL import Image

from item_memory import astra_import as importer
from item_memory.catalog import CatalogStore


class AstraImportTests(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory(prefix="astra-import-test-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.experiment = self.root / "experiment"
        self.data = self.root / "data"
        for directory in ("images", "originals", "predictions"):
            (self.experiment / directory).mkdir(parents=True)
        self.store = CatalogStore(self.data)
        self.results = self.experiment / "combined-results.json"
        self.manifest = {"day": "2026-12-15", "timezone": "Asia/Singapore", "model": importer.MODEL, "photos": []}
        self.report = {"schema_version": 1, "complete": True, "expected_photos": 2, "completed_photos": 2,
                       "model": importer.MODEL, "errors": [], "missing_photo_ids": [], "invalid_photo_ids": [],
                       "counts": {"astra_observations_completed_photos": 4}, "photos": []}
        for index in range(2):
            identifier = f"photo-{index}"
            image = Image.new("RGB", (160, 120), (20 + index, 90, 140))
            image_path = self.experiment / "images" / f"{identifier}.jpg"
            image.save(image_path, "JPEG", quality=100)
            original_path = self.experiment / "originals" / f"{identifier}.heic"
            original_path.write_bytes(f"opaque original camera bytes {index}".encode())
            server_path = self.data / f"server-{index}.jpg"
            image.save(server_path, "JPEG", quality=85)
            source = self.store.create_source(
                f"{identifier}.heic", source_id=f"source-{index}", kind="live", status="complete",
                client_capture_id=identifier + (".heic" if index else ""), original_path=server_path.name,
                original_sha256=importer.digest_file(server_path),
                recorded_at="2026-12-15T02:46:01+08:00" if index else None,
            )
            photo = {
                "photo_id": identifier, "baseline_source_id": source["id"], "baseline_item_count": 0,
                "image_path": f"images/{identifier}.jpg", "original_filename": original_path.name,
                "input_jpeg_sha256": importer.digest_file(image_path), "input_jpeg_bytes": image_path.stat().st_size,
                "original_sha256": importer.digest_file(original_path), "original_bytes": original_path.stat().st_size,
                "width": 160, "height": 120, "captured_local": "2026:12:15 02:46:01",
                "capture_time_basis": "EXIF wall time assuming Asia/Singapore",
            }
            self.manifest["photos"].append(photo)
            prediction = {
                "photo_id": identifier, "model": importer.MODEL, "image_width": 160, "image_height": 120,
                "scene_summary": "Synthetic fixture", "quality_notes": [], "coverage_notes": "Fixture only",
                "objects": [{
                    "object_id": str(position), "label": "Astra bottle", "category": "Kitchen", "confidence": "low",
                    "bbox_xyxy_1000": [50 + position * 450, 100, 400 + position * 450, 900],
                    "polygon_1000": [], "notes": "Uncertain outline; use rectangle", "occluded": False,
                    "boundary_quality": "coarse_visual_estimate", "location_description": "on counter",
                    "appearance": "plain bottle",
                } for position in range(2)],
            }
            self.report["photos"].append({
                "photo_id": identifier, "source": photo, "status": "complete", "errors": [], "batch": "A",
                "prediction": prediction, "prediction_file": f"predictions/{identifier}.json",
                "manifest_index": index, "observation_count": 2,
            })
        self.save_inputs()
        for name, value in (("EXPECTED_PHOTOS", 2), ("EXPECTED_OBSERVATIONS", 4)):
            mock = patch.object(importer, name, value)
            mock.start()
            self.addCleanup(mock.stop)
        self.embedder = Mock(side_effect=lambda crops: [[1.0, 0.0] for crop in crops])

    def save_inputs(self):
        (self.experiment / "manifest.json").write_text(json.dumps(self.manifest))
        self.report["manifest_sha256"] = importer.digest_file(self.experiment / "manifest.json")
        for photo in self.report["photos"]:
            path = self.experiment / photo["prediction_file"]
            path.write_text(json.dumps(photo["prediction"]))
            photo["prediction_sha256"] = importer.digest_file(path)
        self.results.write_text(json.dumps(self.report))

    def rows(self, table):
        with sqlite3.connect(self.store.database) as connection:
            connection.row_factory = sqlite3.Row
            return [dict(row) for row in connection.execute(f"SELECT * FROM {table} ORDER BY rowid")]

    def prepare(self):
        return importer.prepare(self.results, self.data, embedder=self.embedder)

    def test_dry_run_validates_different_compressions_without_writes_or_models(self):
        def persistent_files():
            return {str(path): importer.digest_file(path) for path in self.data.rglob("*")
                    if path.is_file() and path.name not in ("catalog.sqlite3-shm", "catalog.sqlite3-wal")}

        tables = ("sources", "photo_captures", "items", "sightings")
        before_rows = {table: self.rows(table) for table in tables}
        before = persistent_files()
        with patch.dict(sys.modules, {"item_memory.vision": None}):
            batch = importer.load_batch(self.results, self.data)
        self.assertEqual(before, persistent_files())
        wal = self.data / "catalog.sqlite3-wal"
        self.assertTrue(not wal.exists() or wal.stat().st_size == 0)
        self.assertEqual(before_rows, {table: self.rows(table) for table in tables})
        self.assertNotEqual(batch["photos"][0]["source_binding"]["original_sha256"], batch["photos"][0]["source"]["input_jpeg_sha256"])
        self.assertEqual(batch["photos"][0]["timestamp_provenance"], "exif_assumed_asia_singapore")
        self.assertEqual(batch["photos"][0]["observed_at"], "2026-12-14T18:46:01.000000+00:00")
        self.assertEqual(batch["photos"][1]["timestamp_provenance"], "capture_time")

    def test_all_original_input_and_server_hashes_are_required(self):
        paths = [self.experiment / "images/photo-1.jpg", self.experiment / "originals/photo-1.heic", self.data / "server-1.jpg"]
        for path in paths:
            original = path.read_bytes()
            path.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "SHA-256"):
                self.prepare()
            self.assertEqual(self.rows("sightings"), [])
            self.assertFalse((self.data / "imports").exists())
            path.write_bytes(original)
        self.embedder.assert_not_called()

    def test_mapping_requires_capture_id_source_and_own_server_hash(self):
        with sqlite3.connect(self.store.database) as connection:
            connection.execute("UPDATE photo_captures SET capture_id='unrelated' WHERE source_id='source-1'")
        with self.assertRaisesRegex(ValueError, "Capture ID/source mismatch"):
            self.prepare()
        self.embedder.assert_not_called()

    def test_combined_primary_prediction_and_manifest_must_agree(self):
        changed = copy.deepcopy(self.report)
        changed["photos"][0]["prediction"]["objects"][0]["label"] = "Different label"
        self.results.write_text(json.dumps(changed))
        with self.assertRaisesRegex(ValueError, "Primary prediction differs"):
            self.prepare()
        self.assertFalse((self.data / "imports").exists())

    def test_wrong_model_and_incomplete_batch_refused(self):
        for change in ({"model": "other"}, {"complete": False}, {"completed_photos": 1}):
            self.results.write_text(json.dumps({**self.report, **change}))
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.prepare()
        self.embedder.assert_not_called()

    def test_schema_geometry_and_duplicate_objects_refused_before_preparation(self):
        original = copy.deepcopy(self.report)
        for change in ({"bbox_xyxy_1000": [0, 0, 0, 1]}, {"bbox_xyxy_1000": [0, 0, float("nan"), 1]},
                       {"object_id": "1"}, {"category": "imaginary"}, {"confidence": 0.9}):
            self.report = copy.deepcopy(original)
            self.report["photos"][0]["prediction"]["objects"][0].update(change)
            self.save_inputs()
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.prepare()
        self.embedder.assert_not_called()

    def test_preparation_is_native_rgb_rectangles_and_exact_context_without_db_writes(self):
        sources = self.rows("sources")
        plan = self.prepare()
        self.assertEqual(self.rows("sightings"), [])
        self.assertEqual(self.rows("sources"), sources)
        for photo in plan["input"]["photos"]:
            self.assertEqual(importer.digest_file(self.data / photo["context_path"]), photo["source"]["input_jpeg_sha256"])
            with Image.open(self.experiment / photo["source"]["image_path"]) as image:
                for entry in photo["objects"]:
                    with Image.open(self.data / entry["crop_path"]) as crop:
                        self.assertEqual(crop.mode, "RGB")
                        self.assertEqual(crop.size, (56, 96))
                        self.assertEqual(crop.tobytes(), image.convert("RGB").crop(entry["pixel_box"]).tobytes())
        self.assertEqual(self.embedder.call_count, 2)
        for call in self.embedder.call_args_list:
            self.assertTrue(all(crop.size == (224, 224) for crop in call.args[0]))
        self.embedder.reset_mock()
        self.assertEqual(self.prepare(), plan)
        self.embedder.assert_not_called()

    def test_classifier_indices_and_scores_do_not_change_astra_labels_or_admission(self):
        engine = SimpleNamespace(_classify=Mock(side_effect=lambda crops: [(99999, -100, [1, 0]) for crop in crops]))
        vision = SimpleNamespace(VisionEngine=Mock(return_value=engine))
        with patch.dict(sys.modules, {"item_memory.vision": vision}):
            importer.prepare(self.results, self.data)
        receipt = importer.apply(self.results, self.data)
        self.assertEqual(len(receipt["observations"]), 4)
        self.assertTrue(all(row["name"] == "Astra bottle" for row in self.rows("items")))
        self.assertTrue(all(row["reviewed"] == 0 for row in self.rows("items")))
        self.assertTrue(all(row["confidence"] is None and row["mask_path"] is None for row in self.rows("sightings")))

    def test_empty_nan_or_zero_embeddings_refuse_preparation(self):
        for vector in ([], [float("nan")], [0, 0]):
            with self.subTest(vector=vector), self.assertRaises(ValueError):
                importer.prepare(self.results, self.data, embedder=lambda crops: [vector for crop in crops])
        self.assertFalse((self.data / "imports" / importer.BATCH / "prepared.json").exists())
        self.assertEqual(self.rows("sightings"), [])

    def test_apply_requires_preparation_and_never_loads_a_model(self):
        with self.assertRaises(FileNotFoundError):
            importer.apply(self.results, self.data)
        self.prepare()
        with patch.dict(sys.modules, {"item_memory.vision": None}):
            receipt = importer.apply(self.results, self.data)
        self.assertEqual(len(receipt["observations"]), 4)
        self.assertTrue(all(entry["astra"]["confidence"] == "low" for entry in receipt["observations"]))
        self.assertTrue(all(entry["mask_path"] is None for entry in receipt["observations"]))

    def test_same_label_same_frame_stays_separate_and_counts_update(self):
        self.prepare()
        importer.apply(self.results, self.data)
        for source in self.rows("sources"):
            rows = [row for row in self.rows("sightings") if row["source_id"] == source["id"]]
            self.assertEqual(len({row["item_id"] for row in rows}), 2)
            self.assertEqual(source["item_count"], 2)

    def test_matching_preserves_human_names_categories_reviewed_and_all_baseline_sightings(self):
        first = self.store.record_sighting("source-0", {
            "label": "Astra bottle", "category": "Kitchen", "embedding": [1, 0],
            "bbox": [0.05, 0.1, 0.35, 0.8], "crop_path": "baseline.png", "confidence": 0.99,
        }, observed_at="2026-12-14T18:46:01+00:00", frame_key="baseline")
        self.store.edit_item(first["item_id"], name="My special bottle", category="Keep forever", reviewed=True)
        baseline_item = self.rows("items")[0]
        baseline_sighting = self.rows("sightings")[0]
        source_metadata = [{key: value for key, value in row.items() if key != "item_count"} for row in self.rows("sources")]
        self.prepare()
        importer.apply(self.results, self.data)
        self.assertIn(baseline_item, self.rows("items"))
        self.assertIn(baseline_sighting, self.rows("sightings"))
        self.assertEqual(len(self.rows("sightings")), 5)
        imported = [row for row in self.rows("sightings") if row["source_id"] == "source-0" and row["id"] != first["id"]]
        self.assertEqual(imported[0]["item_id"], first["item_id"])
        self.assertEqual(source_metadata, [{key: value for key, value in row.items() if key != "item_count"} for row in self.rows("sources")])

    def test_same_label_without_embedding_similarity_does_not_merge(self):
        baseline = self.store.record_sighting("source-0", {
            "label": "Astra bottle", "category": "Kitchen", "embedding": [0, 1],
            "bbox": [0.05, 0.1, 0.35, 0.8], "crop_path": "baseline.png",
        })
        self.prepare()
        receipt = importer.apply(self.results, self.data)
        self.assertNotIn(baseline["item_id"], {entry["item_id"] for entry in receipt["observations"]})

    def test_retry_preserves_human_merges_and_refreshes_receipt_item_ids(self):
        self.prepare()
        receipt = importer.apply(self.results, self.data)
        first, second = receipt["observations"][:2]
        self.store.merge_items(second["item_id"], first["item_id"])
        self.store.edit_item(first["item_id"], name="Human merged item", reviewed=True)
        before_items = self.rows("items")
        before_sightings = self.rows("sightings")
        repeated = importer.apply(self.results, self.data)
        self.assertEqual(self.rows("items"), before_items)
        self.assertEqual(self.rows("sightings"), before_sightings)
        self.assertEqual(repeated["observations"][1]["item_id"], first["item_id"])
        self.assertEqual([entry["sighting_id"] for entry in receipt["observations"]],
                         [entry["sighting_id"] for entry in repeated["observations"]])

    def test_failure_mid_batch_rolls_back_every_sighting_item_and_source_count(self):
        self.prepare()
        before = {name: self.rows(name) for name in ("sources", "items", "sightings")}
        record = CatalogStore.record_sighting
        calls = 0

        def fail_second(store, *args, **kwargs):
            nonlocal calls
            calls += 1
            if calls == 2:
                raise RuntimeError("simulated interruption")
            return record(store, *args, **kwargs)

        with patch.object(importer._BatchStore, "record_sighting", fail_second):
            with self.assertRaisesRegex(RuntimeError, "simulated interruption"):
                importer.apply(self.results, self.data)
        self.assertEqual(before, {name: self.rows(name) for name in before})
        self.assertFalse((self.data / "imports" / importer.BATCH / "receipt.json").exists())
        self.assertEqual(len(importer.apply(self.results, self.data)["observations"]), 4)

    def test_crash_after_commit_before_receipt_resumes_without_duplicates(self):
        self.prepare()
        with patch.object(importer, "atomic_json", side_effect=OSError("receipt unavailable")):
            with self.assertRaises(OSError):
                importer.apply(self.results, self.data)
        first = self.rows("sightings")
        self.assertEqual(len(first), 4)
        importer.apply(self.results, self.data)
        self.assertEqual(self.rows("sightings"), first)

    def test_changed_inputs_or_assets_after_preparation_refuse_apply(self):
        plan = self.prepare()
        crop = self.data / plan["objects"][0]["crop_path"]
        original = crop.read_bytes()
        crop.write_bytes(b"corrupted")
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            importer.apply(self.results, self.data)
        self.assertEqual(self.rows("sightings"), [])
        crop.write_bytes(original)
        self.report["photos"][0]["prediction"]["objects"][0]["label"] = "Revised label"
        self.save_inputs()
        with self.assertRaisesRegex(ValueError, "Prepared input differs"):
            importer.apply(self.results, self.data)
        self.assertEqual(self.rows("sightings"), [])


if __name__ == "__main__":
    unittest.main()
