import asyncio
import io
import json
import sqlite3
import threading
import unittest
from hashlib import sha256
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

from httpx import ASGITransport, AsyncClient
from PIL import Image

from item_memory.api import MAX_PHOTO_PREVIEW_BYTES, create_app
from item_memory.catalog import CatalogStore
from item_memory.ingest import validate_metadata
from item_memory.jobs import InferenceWorker


CAPTURE_ID = "93CE239D-37FC-4FBE-8F9C-42D186C242B7.heic"
RECEIVED_AT = 1750000155125
CAPTURED_AT = 1750000000125


def jpeg(size=(12, 14), color="green", encoding="JPEG"):
    payload = io.BytesIO()
    Image.new("RGB", size, color).save(payload, format=encoding)
    return payload.getvalue()


def frame_metadata(capture_id=CAPTURE_ID, **changes):
    metadata = {"type": "frame", "sequence": 1, "encoding": "jpeg", "width": 12, "height": 14,
                "receivedAtUnixMilliseconds": RECEIVED_AT}
    if capture_id is not None:
        metadata["client_capture_id"] = capture_id
    return {**metadata, **changes}


async def upload_frame(app, metadata, payload, *, lose_ack=False):
    incoming = iter([
        {"type": "websocket.connect"},
        {"type": "websocket.receive", "text": json.dumps(metadata)},
        {"type": "websocket.receive", "bytes": payload},
        {"type": "websocket.disconnect", "code": 1000},
    ])
    outgoing = []

    async def receive():
        return next(incoming)

    async def send(message):
        if lose_ack and message["type"] == "websocket.send":
            raise OSError("Phone disconnected before receiving ACK")
        outgoing.append(message)

    scope = {"type": "websocket", "path": "/frames", "scheme": "ws", "headers": [], "query_string": b"",
             "subprotocols": [], "server": ("test", 80), "client": ("test", 1)}
    await asyncio.wait_for(app(scope, receive, send), 5)
    return [json.loads(message["text"]) if message["type"] == "websocket.send" else message
            for message in outgoing]


class PhotoMetadataTests(unittest.TestCase):
    def test_filename_capture_id_and_capture_time_are_optional_and_retained(self):
        legacy = frame_metadata(None)
        self.assertEqual(validate_metadata(json.dumps(legacy), 1), legacy)
        metadata = frame_metadata(capturedAtUnixMilliseconds=CAPTURED_AT)
        self.assertEqual(validate_metadata(json.dumps(metadata), 1), metadata)

    def test_capture_ids_and_timestamps_are_validated(self):
        for capture_id in ("", "../secret", ".hidden", "a/b", "a\\b", "a..b", "a b", "a%2fb", "a" * 129, None, 1):
            with self.subTest(capture_id=capture_id), self.assertRaises(ValueError):
                validate_metadata(json.dumps({**frame_metadata(), "client_capture_id": capture_id}), 1)
        for timestamp in (-1, True, None, "1750000000125", float("nan"), float("inf")):
            with self.subTest(timestamp=timestamp), self.assertRaises(ValueError):
                validate_metadata(json.dumps(frame_metadata(capturedAtUnixMilliseconds=timestamp)), 1)


class PhotoPipelineTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()

    def client(self, app):
        return AsyncClient(transport=ASGITransport(app=app), base_url="http://test")

    async def completed(self, client, source_id):
        for _ in range(120):
            response = await client.get(f"/api/sources/{source_id}")
            self.assertEqual(response.status_code, 200)
            source = response.json()
            if source["status"] in {"complete", "failed"}:
                return source
            await asyncio.sleep(0.025)
        self.fail("Photo never finished processing")

    async def test_preview_only_persists_without_sources_or_inference(self):
        detector = Mock(side_effect=AssertionError("Preview must not run inference"))
        processor = Mock(side_effect=AssertionError("Preview must not create video work"))
        app = create_app(self.root, processor, live_detector=detector)
        preview = jpeg((480, 320))
        url = f"/api/photo-previews/{CAPTURE_ID}"
        async with app.router.lifespan_context(app), self.client(app) as client:
            response = await client.put(url, content=preview, headers={"Content-Type": "image/jpeg"})
            self.assertEqual(response.status_code, 200, response.text)
            expected = {"capture_id": CAPTURE_ID, "source_id": None,
                        "preview_url": f"/media/.photo-previews/{CAPTURE_ID}.jpg"}
            self.assertEqual(response.json(), expected)
            self.assertEqual((await client.get(url)).json(), expected)
            media = await client.get(expected["preview_url"])
            self.assertEqual(media.content, preview)
            self.assertEqual(media.headers["content-type"], "image/jpeg")
            self.assertEqual(media.headers["cache-control"], "private, no-cache")
            self.assertEqual((await client.get("/api/sources")).json(), {"sources": []})
            self.assertEqual((await client.get("/api/items")).json()["total"], 0)
            self.assertFalse((self.root / "live").exists())
        detector.assert_not_called()
        processor.assert_not_called()
        restarted = create_app(self.root)
        async with self.client(restarted) as client:
            self.assertEqual((await client.get(url)).json(), expected)
            self.assertEqual((await client.get(expected["preview_url"])).content, preview)
            self.assertEqual((await client.get("/api/photo-previews/unknown")).status_code, 404)
            self.assertEqual((await client.get("/api/sources/unknown")).status_code, 404)
        self.assertEqual((self.root / ".photo-previews").stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.root / ".photo-previews" / f"{CAPTURE_ID}.jpg").stat().st_mode & 0o777, 0o600)

    async def test_preview_bounds_validate_bytes_dimensions_encoding_and_id(self):
        app = create_app(self.root)
        url = f"/api/photo-previews/{CAPTURE_ID}"
        async with self.client(app) as client:
            for body, status in ((b"", 422), (b"not a jpeg", 422), (jpeg(encoding="PNG"), 422),
                                 (jpeg()[:-50], 422), (jpeg((641, 10)), 422), (jpeg((10, 641)), 422),
                                 (b"x" * (MAX_PHOTO_PREVIEW_BYTES + 1), 413)):
                with self.subTest(status=status, length=len(body)):
                    response = await client.put(url, content=body, headers={"Content-Type": "image/jpeg"})
                    self.assertEqual(response.status_code, status, response.text)
            async def oversized():
                yield b"x" * MAX_PHOTO_PREVIEW_BYTES
                yield b"x"

            response = await client.put(url, content=oversized(), headers={"Content-Type": "image/jpeg"})
            self.assertEqual(response.status_code, 413)
            for content_length in ("-1", "invalid"):
                response = await client.put(url, content=jpeg(),
                                            headers={"Content-Type": "image/jpeg", "Content-Length": content_length})
                self.assertEqual(response.status_code, 400)
            self.assertEqual((await client.put(url, content=jpeg(), headers={"Content-Type": "image/png"})).status_code, 415)
            for capture_id in (".hidden", "bad..id", "bad%20id", "bad%5Cid", "a" * 129):
                response = await client.put(f"/api/photo-previews/{capture_id}", content=jpeg(),
                                            headers={"Content-Type": "image/jpeg"})
                self.assertEqual(response.status_code, 422, capture_id)
            self.assertEqual((await client.get(url)).status_code, 404)
            self.assertFalse((self.root / ".photo-previews").exists())
            boundary = jpeg((640, 640)).ljust(MAX_PHOTO_PREVIEW_BYTES, b"\0")
            response = await client.put(url, content=boundary, headers={"Content-Type": "image/jpeg"})
            self.assertEqual(response.status_code, 200, response.text)
            self.assertEqual((await client.get(response.json()["preview_url"])).content, boundary)

    async def test_preview_media_allowlist_and_thumbnail_do_not_expose_other_files(self):
        app = create_app(self.root)
        async with self.client(app) as client:
            response = await client.put(f"/api/photo-previews/{CAPTURE_ID}", content=jpeg(),
                                        headers={"Content-Type": "image/jpeg"})
            url = response.json()["preview_url"]
            preview_directory = self.root / ".photo-previews"
            (preview_directory / "unknown.jpg").write_bytes(jpeg())
            (preview_directory / "staged.tmp").write_bytes(jpeg())
            for forbidden in ("/media/.photo-previews/unknown.jpg", "/media/.photo-previews/staged.tmp",
                              "/media/catalog.sqlite3", "/media/.inference-worker.lock"):
                self.assertEqual((await client.get(forbidden)).status_code, 404)
                self.assertEqual((await client.get(forbidden + "?thumbnail=true")).status_code, 404)
            thumbnail = await client.get(url + "?thumbnail=true")
            self.assertEqual(thumbnail.status_code, 200)
            self.assertEqual(thumbnail.headers["content-type"], "image/webp")
            self.assertEqual((await client.get(url)).content, jpeg())
            registered = preview_directory / f"{CAPTURE_ID}.jpg"
            registered.unlink()
            registered.symlink_to(preview_directory / "unknown.jpg")
            self.assertEqual((await client.get(url)).status_code, 404)
            self.assertEqual((await client.head(url)).status_code, 404)

    async def test_processing_status_zero_count_exact_source_and_capture_time(self):
        started = threading.Event()
        gate = threading.Event()

        def detector(image, output):
            started.set()
            if not gate.wait(5):
                raise RuntimeError("Detector was not released")
            return []

        app = create_app(self.root, live_detector=detector)
        payload = jpeg()
        metadata = frame_metadata(capturedAtUnixMilliseconds=CAPTURED_AT)
        async with app.router.lifespan_context(app), self.client(app) as client:
            try:
                messages = await upload_frame(app, metadata, payload)
                ack = messages[1]
                self.assertEqual((ack["type"], ack["sequence"], ack["queued_for_inference"]), ("stored", 1, True))
                source_id = ack["source_id"]
                self.assertTrue(await asyncio.to_thread(started.wait, 3))
                processing = (await client.get(f"/api/sources/{source_id}")).json()
                self.assertEqual((processing["status"], processing["progress"], processing["item_count"]), ("processing", 0, 0))
                self.assertEqual(processing["client_capture_id"], CAPTURE_ID)
                self.assertEqual(processing["timestamp_provenance"], "capture_time")
                self.assertEqual(processing["recorded_at"], "2025-06-15T15:06:40.125000+00:00")
                self.assertIsNone(processing["error"])
                self.assertIn("?thumbnail=true", processing["preview_url"])
                self.assertEqual((await client.get(processing["preview_url"])).status_code, 200)
                retry = await upload_frame(app, metadata, payload)
                self.assertEqual(retry[1], {**ack, "queued_for_inference": False})
            finally:
                gate.set()
            source = await self.completed(client, source_id)
            self.assertEqual((source["status"], source["progress"], source["processed_frames"], source["item_count"]),
                             ("complete", 1, 1, 0))
            listing = (await client.get("/api/sources")).json()["sources"]
            self.assertEqual(len(listing), 1)
            self.assertNotIn("preview_url", listing[0])
            self.assertNotIn("client_capture_id", listing[0])
            self.assertEqual((await client.get("/api/items")).json()["total"], 0)
            original = self.root / "live" / source_id / "00000001.jpg"
            self.assertEqual(original.read_bytes(), payload)
            record = json.loads(original.with_name("frames.jsonl").read_text())
            self.assertEqual(record["client_capture_id"], CAPTURE_ID)
            self.assertEqual(record["capturedAtUnixMilliseconds"], CAPTURED_AT)
            self.assertEqual((await client.get(f"/media/live/{source_id}/frames.jsonl")).status_code, 404)

    async def test_preview_before_or_after_original_links_exact_source_and_timestamp(self):
        def detector(image, output):
            if image.getpixel((0, 0))[0] > 200:
                return []
            path = output / "crop.png"
            image.save(path)
            return [{"label": "Cup", "category": "Kitchen", "bbox": [0.1, 0.2, 0.4, 0.5],
                     "embedding": [1.0, 0.0], "crop_path": path.relative_to(self.root).as_posix()}]

        app = create_app(self.root, live_detector=detector)
        async with app.router.lifespan_context(app), self.client(app) as client:
            source_ids = []
            for preview_first in (True, False):
                capture_id = f"{preview_first}.heic"
                url = f"/api/photo-previews/{capture_id}"
                if preview_first:
                    response = await client.put(url, content=jpeg(), headers={"Content-Type": "image/jpeg"})
                    self.assertIsNone(response.json()["source_id"])
                metadata = frame_metadata(capture_id)
                if preview_first:
                    metadata["capturedAtUnixMilliseconds"] = CAPTURED_AT
                ack = (await upload_frame(app, metadata, jpeg()))[1]
                source_id = ack["source_id"]
                source_ids.append(source_id)
                captured = (await client.get(url)).json()
                self.assertEqual(captured["source_id"], source_id)
                if not preview_first:
                    self.assertIsNone(captured["preview_url"])
                response = await client.put(url, content=jpeg((480, 320)), headers={"Content-Type": "image/jpeg"})
                self.assertEqual(response.json()["source_id"], source_id)
                source = await self.completed(client, source_id)
                self.assertEqual(source["item_count"], 1)
                self.assertEqual(source["preview_url"], response.json()["preview_url"])
                self.assertEqual(source["timestamp_provenance"], "capture_time" if preview_first else "phone_receipt")
                retry = (await upload_frame(app, metadata, jpeg()))[1]
                self.assertEqual(retry["source_id"], source_id)
                self.assertFalse(retry["queued_for_inference"])
            self.assertNotEqual(*source_ids)
            listing = (await client.get("/api/items")).json()["items"]
            self.assertEqual(len(listing), 1)
            detail = (await client.get(f"/api/items/{listing[0]['id']}")).json()
            self.assertEqual(len(detail["sightings"]), 2)
            evidence = {entry["source_id"]: entry for entry in detail["sightings"]}
            self.assertEqual(evidence[source_ids[0]]["timestamp_provenance"], "capture_time")
            self.assertEqual(evidence[source_ids[0]]["observed_at"], "2025-06-15T15:06:40.125000+00:00")
            self.assertEqual(evidence[source_ids[1]]["timestamp_provenance"], "phone_receipt")
            self.assertEqual(evidence[source_ids[1]]["observed_at"], "2025-06-15T15:09:15.125000+00:00")
            empty = (await upload_frame(app, frame_metadata("empty.heic"), jpeg(color="red")))[1]
            empty_source = await self.completed(client, empty["source_id"])
            self.assertEqual((empty_source["status"], empty_source["item_count"]), ("complete", 0))
            self.assertEqual((await client.get("/api/items")).json()["total"], 1)

    async def test_ack_loss_restart_and_concurrent_retries_do_not_duplicate_ingestion(self):
        detector = Mock(return_value=[])
        app = create_app(self.root, live_detector=detector)
        metadata = frame_metadata()
        async with app.router.lifespan_context(app), self.client(app) as client:
            await upload_frame(app, metadata, jpeg(), lose_ack=True)
            recovery = (await client.get(f"/api/photo-previews/{CAPTURE_ID}")).json()
            source_id = recovery["source_id"]
            self.assertIsNotNone(source_id)
            self.assertEqual((await self.completed(client, source_id))["status"], "complete")
        detector.assert_called_once()
        restarted_detector = Mock(return_value=[])
        restarted = create_app(self.root, live_detector=restarted_detector)
        async with restarted.router.lifespan_context(restarted), self.client(restarted) as client:
            retries = await asyncio.gather(*(upload_frame(restarted, metadata, jpeg()) for _ in range(3)))
            for messages in retries:
                self.assertEqual(messages[1]["source_id"], source_id)
                self.assertFalse(messages[1]["queued_for_inference"])
            fresh = frame_metadata("concurrent.heic")
            uploads = await asyncio.gather(*(upload_frame(restarted, fresh, jpeg()) for _ in range(3)))
            fresh_sources = {messages[1]["source_id"] for messages in uploads}
            self.assertEqual(len(fresh_sources), 1)
            self.assertEqual(sum(messages[1]["queued_for_inference"] for messages in uploads), 1)
            self.assertEqual((await self.completed(client, fresh_sources.pop()))["status"], "complete")
            self.assertEqual(len((await client.get("/api/sources")).json()["sources"]), 2)
            conflict = await upload_frame(restarted, metadata, jpeg(color="red"))
            self.assertEqual(conflict[1]["type"], "websocket.close")
            self.assertEqual(conflict[1]["code"], 1008)
        restarted_detector.assert_called_once()
        self.assertEqual(len(list((self.root / "live").glob("*/00000001.jpg"))), 2)

    async def test_detector_failure_reports_failed_zero_independent_of_live_backlog(self):
        for live_queue_full in (False, True):
            with self.subTest(live_queue_full=live_queue_full), TemporaryDirectory() as root:
                detector = Mock(side_effect=RuntimeError("Fixture inference failure"))
                app = create_app(Path(root), live_detector=detector)
                async with app.router.lifespan_context(app), self.client(app) as client:
                    if live_queue_full:
                        with patch.object(InferenceWorker, "submit_live", return_value=False):
                            ack = (await upload_frame(app, frame_metadata(), jpeg()))[1]
                    else:
                        ack = (await upload_frame(app, frame_metadata(), jpeg()))[1]
                    source = await self.completed(client, ack["source_id"])
                    self.assertEqual((source["status"], source["item_count"], source["processed_frames"]), ("failed", 0, 0))
                    self.assertIsNotNone(source["error"])
                    self.assertTrue(ack["queued_for_inference"])
                    retry = (await upload_frame(app, frame_metadata(), jpeg()))[1]
                    self.assertEqual(retry["source_id"], source["id"])
                    self.assertFalse(retry["queued_for_inference"])
                self.assertEqual(detector.call_count, 1)

    async def test_invalid_original_does_not_create_source_and_legacy_ack_has_source(self):
        app = create_app(self.root, live_detector=lambda image, output: [])
        async with app.router.lifespan_context(app), self.client(app) as client:
            invalid = await upload_frame(app, frame_metadata(), b"not a JPEG")
            self.assertEqual(invalid[1]["code"], 1008)
            self.assertEqual((await client.get("/api/sources")).json()["sources"], [])
            self.assertEqual((await client.get(f"/api/photo-previews/{CAPTURE_ID}")).status_code, 404)
            legacy = (await upload_frame(app, frame_metadata(None), jpeg()))[1]
            source = await self.completed(client, legacy["source_id"])
            self.assertEqual(source["status"], "complete")
            self.assertIsNone(source["client_capture_id"])
            self.assertEqual(source["timestamp_provenance"], "phone_receipt")


class PhotoPersistenceTests(unittest.TestCase):
    def test_existing_database_adds_table_and_preserves_existing_source(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            store = CatalogStore(root)
            source = store.create_source("existing.mov")
            with sqlite3.connect(store.database) as database:
                database.execute("DROP TABLE photo_captures")
            upgraded = CatalogStore(root)
            self.assertEqual(upgraded.list_sources(), [source])
            self.assertIsNone(upgraded.get_photo_capture(CAPTURE_ID))
            self.assertEqual(upgraded.get_source(source["id"])["item_count"], 0)

    def test_restart_recovers_queued_and_processing_photos_without_losing_correlation(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            store = CatalogStore(root)
            digest = sha256(jpeg()).hexdigest()
            for status in ("queued", "processing"):
                store.create_source("photo", source_id=status, kind="live", status=status,
                                    client_capture_id=status, original_path=f"live/{status}/00000001.jpg",
                                    original_sha256=digest)
            video = store.create_source("queued.mov")
            restarted = CatalogStore(root)
            restarted.recover_interrupted_sources()
            for status in ("queued", "processing"):
                source = restarted.get_source(status)
                self.assertEqual((source["status"], source["item_count"]), ("queued", 0))
                self.assertIsNone(source["error"])
                self.assertEqual(restarted.find_photo_source(status, digest), status)
            self.assertEqual(restarted.get_source(video["id"])["status"], "queued")

    def test_binding_an_already_used_capture_rolls_back_new_source(self):
        with TemporaryDirectory() as directory:
            store = CatalogStore(Path(directory))
            options = {"kind": "live", "client_capture_id": CAPTURE_ID, "original_sha256": sha256(jpeg()).hexdigest()}
            first = store.create_source("photo", original_path="live/first.jpg", **options)
            with self.assertRaises(ValueError):
                store.create_source("photo", original_path="live/second.jpg", **options)
            self.assertEqual(len(store.list_sources()), 1)
            self.assertEqual(store.get_photo_capture(CAPTURE_ID)["source_id"], first["id"])
