import asyncio
from datetime import datetime, timezone
from hashlib import sha256
import io
from pathlib import Path
import threading
import time
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from httpx import ASGITransport, AsyncClient
from PIL import Image

from item_memory.api import create_app
from item_memory.catalog import CatalogStore
from item_memory.jobs import InferenceWorker


def photo_bytes():
    buffer = io.BytesIO()
    Image.new("RGB", (64, 48), "blue").save(buffer, "JPEG")
    return buffer.getvalue()


def metadata(capture_id, *, captured=True):
    values = {"type": "frame", "sequence": 1, "encoding": "jpeg", "width": 64, "height": 48,
              "receivedAtUnixMilliseconds": 1780000000500, "client_capture_id": capture_id}
    if captured:
        values["capturedAtUnixMilliseconds"] = 1780000000000
    return values


def detection(data_root, output, *, valid=True):
    path = output / "object.png"
    Image.new("RGB", (32, 24), "blue").save(path)
    return {"label": "Blue box", "category": "Other", "embedding": [1.0, 0.0],
            "bbox": [0.1, 0.1, 0.5 if valid else 0, 0.5],
            "crop_path": path.relative_to(data_root).as_posix(), "mask_path": None, "confidence": None}


class PersistentPhotoJobsTests(unittest.TestCase):
    def setUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.store = CatalogStore(self.root)

    def store_photo(self, worker, capture_id, *, captured=True):
        data = metadata(capture_id, captured=captured)
        timestamp = data.get("capturedAtUnixMilliseconds", data["receivedAtUnixMilliseconds"])
        return worker.store_photo(data, photo_bytes(), datetime.fromtimestamp(timestamp / 1000, tz=timezone.utc))

    def finish(self, store, count):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            sources = store.list_sources()
            if len(sources) == count and all(source["status"] == "complete" for source in sources):
                return sources
            time.sleep(0.01)
        self.fail(f"Jobs did not complete: {store.list_sources()}")

    def test_burst_larger_than_live_backlog_survives_restart_and_processes_once(self):
        uploader = InferenceWorker(self.store)
        identities = [self.store_photo(uploader, f"capture-{index}") for index in range(14)]
        self.assertTrue(all(queued for _, queued in identities))
        self.assertEqual(uploader._frames.qsize(), 0)
        self.assertTrue(all(source["status"] == "queued" for source in self.store.list_sources()))
        claimed = self.store.claim_photo()
        self.assertEqual(claimed[0]["status"], "processing")
        detector = Mock(return_value=[])
        restarted_store = CatalogStore(self.root)
        worker = InferenceWorker(restarted_store, photo_detector=detector)
        worker.start()
        try:
            self.finish(restarted_store, 14)
            for index, (source_id, _) in enumerate(identities):
                self.assertEqual(self.store_photo(worker, f"capture-{index}"), (source_id, False))
        finally:
            worker.stop()
        self.assertEqual(detector.call_count, 14)
        self.assertEqual(len(list(self.root.glob("live/*/00000001.jpg"))), 14)

    def test_photo_capture_and_receipt_times_survive_durable_queue(self):
        detector = lambda image, output: [detection(self.root, output)]
        worker = InferenceWorker(self.store, photo_detector=detector)
        first, _ = self.store_photo(worker, "capture-time")
        second, _ = self.store_photo(worker, "receipt-time", captured=False)
        worker.start()
        try:
            self.finish(self.store, 2)
        finally:
            worker.stop()
        for source_id, expected, provenance in ((first, 1780000000, "capture_time"),
                                                (second, 1780000000.5, "phone_receipt")):
            items = self.store.list_source_items(source_id)
            detail = self.store.get_item(items["items"][0]["id"])
            sighting = next(row for row in detail["sightings"] if row["source_id"] == source_id)
            self.assertEqual(datetime.fromisoformat(sighting["observed_at"]).timestamp(), expected)
            self.assertEqual(sighting["timestamp_provenance"], provenance)

    def test_interrupted_photo_returns_to_queue_and_completed_photos_stay_complete(self):
        started, release = threading.Event(), threading.Event()

        def detector(image, output):
            started.set()
            release.wait(5)
            return [detection(self.root, output)]

        worker = InferenceWorker(self.store, photo_detector=detector)
        source_id, _ = self.store_photo(worker, "interrupted")
        worker.start()
        self.assertTrue(started.wait(5))
        stopping = threading.Thread(target=worker.stop)
        stopping.start()
        self.assertTrue(worker._stopping.wait(5))
        release.set()
        stopping.join(5)
        self.assertFalse(stopping.is_alive())
        self.assertEqual(self.store.get_source(source_id)["status"], "queued")
        self.assertEqual(self.store.list_items()["total"], 0)
        resumed = InferenceWorker(self.store, photo_detector=lambda image, output: [])
        resumed.start()
        try:
            self.finish(self.store, 1)
        finally:
            resumed.stop()
        self.store.recover_interrupted_sources()
        self.assertEqual(self.store.get_source(source_id)["status"], "complete")

    def test_invalid_second_detection_rolls_back_whole_photo(self):
        worker = InferenceWorker(self.store)
        source_id, _ = self.store_photo(worker, "atomic")
        source, path, digest = self.store.claim_photo()

        def invalid(image, output):
            valid = detection(self.root, output)
            return [valid, {**valid, "crop_path": "different.png", "bbox": [0, 0, 0, 0]}]

        worker.photo_detector = invalid
        worker._run_photo(source, path, digest)
        self.assertEqual(self.store.get_source(source_id)["status"], "failed")
        self.assertEqual(self.store.get_source(source_id)["item_count"], 0)
        self.assertEqual(self.store.list_items()["total"], 0)
        self.store.retry_photo(source_id)
        worker.photo_detector = lambda image, output: [detection(self.root, output)]
        worker._run_photo(*self.store.claim_photo())
        self.assertEqual(self.store.get_source(source_id)["status"], "complete")
        self.assertEqual(self.store.get_source(source_id)["item_count"], 1)

    def test_tampered_original_does_not_reach_model(self):
        detector = Mock(return_value=[])
        worker = InferenceWorker(self.store, photo_detector=detector)
        source_id, _ = self.store_photo(worker, "tampered")
        source, path, digest = self.store.claim_photo()
        (self.root / path).write_bytes(b"different")
        worker._run_photo(source, path, digest)
        detector.assert_not_called()
        self.assertEqual(self.store.get_source(source_id)["status"], "failed")

    def test_provider_selection_is_explicit_and_does_not_change_video_or_stream_detector(self):
        with self.assertRaises(ValueError):
            InferenceWorker(self.store, photo_provider="typo")
        photo_detector = Mock(return_value=[])
        legacy_detector = Mock(side_effect=AssertionError("Astra photo must not call legacy detector"))
        worker = InferenceWorker(self.store, live_detector=legacy_detector,
                                 photo_provider="astra", photo_detector=photo_detector)
        self.store_photo(worker, "astra")
        worker._run_photo(*self.store.claim_photo())
        photo_detector.assert_called_once()
        legacy_detector.assert_not_called()


class PhotoRetryAPITests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()

    async def wait_status(self, client, source_id, expected):
        for _ in range(200):
            source = (await client.get(f"/api/sources/{source_id}")).json()
            if source["status"] == expected:
                return source
            await asyncio.sleep(0.01)
        self.fail(f"Photo never became {expected}: {source}")

    async def test_retry_processing_reuses_original_and_preview_without_new_capture(self):
        attempts = 0
        release = threading.Event()

        def detector(image, output):
            nonlocal attempts
            attempts += 1
            if attempts == 1:
                raise RuntimeError("sensitive internal diagnostic must not escape")
            release.wait(5)
            return [detection(self.root, output)]

        app = create_app(self.root, photo_detector=detector)
        async with app.router.lifespan_context(app), AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            response = await client.post("/api/photos/retry-me", content=photo_bytes(), headers={"Content-Type": "image/jpeg"})
            self.assertEqual(response.status_code, 200)
            source_id = response.json()["source_id"]
            failed = await self.wait_status(client, source_id, "failed")
            self.assertNotIn("sensitive", failed["error"])
            self.assertIn("Retry processing", failed["error"])
            original = next(self.root.glob("live/*/00000001.jpg"))
            digest = sha256(original.read_bytes()).hexdigest()
            try:
                replies = await asyncio.gather(*(client.post(f"/api/sources/{source_id}/retry") for _ in range(4)))
                self.assertTrue(all(reply.status_code == 200 for reply in replies))
                await self.wait_status(client, source_id, "processing")
                self.assertEqual(attempts, 2)
            finally:
                release.set()
            source = await self.wait_status(client, source_id, "complete")
            self.assertEqual(source["item_count"], 1)
            self.assertEqual(sha256(original.read_bytes()).hexdigest(), digest)
            self.assertEqual(len((await client.get("/api/sources")).json()["sources"]), 1)
            self.assertEqual((await client.post(f"/api/sources/{source_id}/retry")).status_code, 409)
            self.assertEqual((await client.post("/api/sources/unknown/retry")).status_code, 404)
            store = CatalogStore(self.root)
            video = store.create_source("video.mp4", status="failed")
            self.assertEqual((await client.post(f"/api/sources/{video['id']}/retry")).status_code, 409)

    async def test_preview_never_calls_astra_and_upload_ack_does_not_wait_for_inference(self):
        started, release = threading.Event(), threading.Event()

        def detector(image, output):
            started.set()
            release.wait(5)
            return []

        app = create_app(self.root, photo_provider="astra", photo_detector=detector)
        async with app.router.lifespan_context(app), AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            preview = await client.put("/api/photo-previews/fast-preview", content=photo_bytes(), headers={"Content-Type": "image/jpeg"})
            self.assertEqual(preview.status_code, 200)
            self.assertFalse(started.is_set())
            try:
                uploaded = await asyncio.wait_for(client.post("/api/photos/fast-preview", content=photo_bytes(),
                                                   headers={"Content-Type": "image/jpeg"}), 2)
                self.assertTrue(uploaded.json()["queued_for_inference"])
                self.assertTrue(await asyncio.to_thread(started.wait, 2))
                self.assertEqual((await client.get(f"/api/sources/{uploaded.json()['source_id']}")).json()["status"], "processing")
                next_preview = await client.put("/api/photo-previews/another", content=photo_bytes(),
                                                headers={"Content-Type": "image/jpeg"})
                self.assertEqual(next_preview.status_code, 200)
            finally:
                release.set()


if __name__ == "__main__":
    unittest.main()
