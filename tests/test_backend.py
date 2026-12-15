import asyncio
import io
import json
import threading
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory

from httpx import ASGITransport, AsyncClient
from PIL import Image

from item_memory.api import create_app
from item_memory.catalog import CatalogStore


def detection(path, embedding=(1.0, 0.0), label="Cup"):
    return {
        "label": label,
        "category": "Kitchen",
        "confidence": 0.83,
        "bbox": [0.1, 0.2, 0.4, 0.5],
        "embedding": list(embedding),
        "crop_path": path,
        "mask_path": path.removesuffix(".png") + "-mask.png",
    }


class CatalogTests(unittest.TestCase):
    def test_same_label_items_track_separately_by_recent_overlap(self):
        with TemporaryDirectory() as root:
            store = CatalogStore(Path(root))
            source_id = store.create_source("two-cups.mov")["id"]

            def record(side, x, offset, embedding=(1.0, 0.0)):
                return store.record_sighting(
                    source_id,
                    {**detection(f"evidence/{offset}-{side}.png", embedding), "bbox": [x, 0.2, 0.2, 0.3]},
                    video_time_seconds=offset,
                )["item_id"]

            left = record("left", 0.05, 0)
            right = record("right", 0.65, 0)
            self.assertNotEqual(left, right)
            self.assertEqual(record("right", 0.67, 2), right)
            self.assertEqual(record("left", 0.07, 2), left)
            self.assertEqual(record("left", 0.09, 4), left)
            self.assertEqual(record("right", 0.65, 4), right)
            self.assertEqual(store.list_items()["total"], 2)
            self.assertNotIn(record("different-appearance", 0.09, 6, (0.0, 1.0)), {left, right})
            self.assertNotIn(record("outside-time-window", 0.65, 20), {left, right})

    def test_identity_matching_and_transactional_merge_preserve_edits(self):
        with TemporaryDirectory() as root:
            store = CatalogStore(Path(root))
            source = store.create_source("fixture.mov", source_path="videos/fixture.mov", recorded_at="2026-10-01T12:00:00+08:00")
            source_id = source["id"]
            cup = detection("evidence/one.png")
            first = store.record_sighting(source_id, cup, video_time_seconds=0.0)
            self.assertEqual(store.record_sighting(source_id, cup, video_time_seconds=0.0), first)
            edited = store.edit_item(first["item_id"], name="My café mug", category="Favorites", reviewed=True)
            observed_again = store.record_sighting(source_id, detection("evidence/two.png", (0.99, 0.01)), video_time_seconds=2.125)
            self.assertEqual(edited["id"], observed_again["item_id"])
            distinct_cup = store.record_sighting(source_id, detection("evidence/three.png", (0.99, 0.01)), video_time_seconds=2.125)
            self.assertNotEqual(edited["id"], distinct_cup["item_id"])
            self.assertEqual(store.get_source(source_id)["item_count"], 2)
            self.assertEqual(store.list_items(q="CAFÉ", category="Favorites", reviewed=True)["total"], 1)
            with self.assertRaises(KeyError):
                store.merge_items(distinct_cup["item_id"], "missing")
            self.assertIsNotNone(store.get_item(distinct_cup["item_id"]))
            result = store.merge_items(distinct_cup["item_id"], first["item_id"])
            self.assertEqual((result["name"], result["category"], result["reviewed"], result["sighting_count"]),
                             ("My café mug", "Favorites", True, 3))
            self.assertEqual(result["timestamp_provenance"], "recorded_at")
            store = CatalogStore(Path(root))
            detail = store.get_item(result["id"])
            self.assertEqual([s["video_time_seconds"] for s in detail["sightings"]], [2.125, 2.125, 0])
            self.assertEqual(detail["item"]["last_seen"], "2026-10-01T04:00:02.125000+00:00")
            self.assertEqual(store.get_source(source_id)["item_count"], 1)


class APITests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def make_client(self, app):
        return AsyncClient(transport=ASGITransport(app=app), base_url="http://test")

    async def wait_for_source(self, client, source_id):
        for _ in range(120):
            result = (await client.get("/api/sources")).json()["sources"]
            source = next((source for source in result if source_id is None or source["id"] == source_id), None)
            if source is not None and source["status"] in {"complete", "failed"}:
                return source
            await asyncio.sleep(0.025)
        self.fail("Source never finished processing")

    async def test_video_upload_queue_evidence_and_catalog_routes(self):
        gate = threading.Event()
        started = threading.Event()
        incoming = b"explicit processor fixture"

        def fixture_processor(path, data_root, source_id, store, progress_callback, recorded_at):
            self.assertEqual(path.read_bytes(), incoming)
            self.assertIsNone(recorded_at)
            progress_callback(0.25, 1)
            started.set()
            if not gate.wait(5):
                raise RuntimeError("Fixture was never released")
            folder = data_root / "evidence" / source_id
            folder.mkdir(parents=True)
            Image.new("RGB", (16, 16), "red").save(folder / "context.jpg")
            for index, embedding in enumerate(((1.0, 0.0), (0.0, 1.0))):
                name = f"crop {index}.png"
                Image.new("RGBA", (16, 16), (255, 0, 0, 120)).save(folder / name)
                Image.new("L", (16, 16), 255).save(folder / f"crop {index}-mask.png")
                store.record_sighting(source_id, detection((folder / name).relative_to(data_root).as_posix(), embedding),
                                      video_time_seconds=1.375, context_path=(folder / "context.jpg").relative_to(data_root))
            return {"processed_frames": 1}

        app = create_app(self.root, fixture_processor)
        async with app.router.lifespan_context(app), self.make_client(app) as client:
            response = await client.post("/api/videos", files={"file": ("../fixture.MOV", incoming)})
            self.assertEqual(response.status_code, 202, response.text)
            source = response.json()
            self.assertEqual((source["filename"], source["status"]), ("fixture.mov", "queued"))
            try:
                self.assertTrue(await asyncio.to_thread(started.wait, 3))
                self.assertEqual((await client.get("/health")).json(), {"status": "ok"})
                processing = (await client.get("/api/sources")).json()["sources"][0]
                self.assertEqual((processing["status"], processing["progress"]), ("processing", 0.25))
            finally:
                gate.set()
            complete = await self.wait_for_source(client, source["id"])
            self.assertEqual((complete["status"], complete["progress"], complete["item_count"]), ("complete", 1, 2))
            listing = (await client.get("/api/items")).json()
            target, duplicate = listing["items"]
            self.assertEqual(target["timestamp_provenance"], "import_time")
            item_url = f"/api/items/{target['id']}"
            evidence = (await client.get(item_url)).json()["sightings"][0]
            self.assertEqual(evidence["timestamp_provenance"], "import_time")
            self.assertEqual(evidence["video_time_seconds"], 1.375)
            self.assertEqual(datetime.fromisoformat(evidence["observed_at"]),
                             datetime.fromisoformat(source["created_at"]) + timedelta(seconds=1.375))
            for field, mime in (("thumbnail_url", "image/png"), ("mask_url", "image/png"), ("context_url", "image/jpeg")):
                self.assertEqual((await client.get(evidence[field])).headers["content-type"], mime)
            video_head = await client.head(evidence["video_url"])
            self.assertEqual(video_head.headers["content-length"], str(len(incoming)))
            video = await client.get(evidence["video_url"], headers={"Range": "bytes=2-6"})
            self.assertEqual((video.status_code, video.content), (206, incoming[2:7]))
            for unsafe in ("/media/catalog.sqlite3", "/media/%2e%2e/catalog.sqlite3", "/media/evidence/other.png"):
                self.assertEqual((await client.get(unsafe)).status_code, 404)
            self.assertEqual((await client.patch(item_url, json={"name": None})).status_code, 422)
            edit = await client.patch(item_url, json={"name": "Breakfast cup", "category": "Mine", "reviewed": True})
            self.assertEqual(edit.status_code, 200)
            merge_url = f"/api/items/{duplicate['id']}/merge"
            merged = (await client.post(merge_url, json={"target_item_id": target["id"]})).json()
            self.assertEqual((merged["name"], merged["category"], merged["sighting_count"]), ("Breakfast cup", "Mine", 2))
            filtered = (await client.get("/api/items", params={"reviewed": "true", "q": "breakfast"})).json()
            self.assertEqual(filtered["total"], 1)

    async def test_catalog_thumbnails_are_small_cached_and_preserve_original(self):
        store = CatalogStore(self.root)
        source = store.create_source("photo", kind="live", status="complete")
        original = self.root / "evidence" / "crop.png"
        original.parent.mkdir()
        Image.new("RGBA", (3000, 1800), (200, 60, 20, 120)).save(original)
        original_bytes = original.read_bytes()
        sighting = store.record_sighting(source["id"], detection("evidence/crop.png"))
        app = create_app(self.root)
        async with self.make_client(app) as client:
            url = sighting["thumbnail_url"] + "?thumbnail=true"
            preview = await client.get(url)
            self.assertEqual(preview.status_code, 200)
            self.assertEqual(preview.headers["content-type"], "image/webp")
            self.assertIn("max-age=86400", preview.headers["cache-control"])
            with Image.open(io.BytesIO(preview.content)) as image:
                self.assertEqual(image.size, (480, 288))
                self.assertEqual(image.mode, "RGBA")
            self.assertLess(len(preview.content), len(original_bytes))
            self.assertEqual((await client.get(url)).content, preview.content)
            self.assertEqual(original.read_bytes(), original_bytes)
            self.assertEqual((await client.get(sighting["thumbnail_url"])).content, original_bytes)
            self.assertEqual(len(list((self.root / ".thumbnails").iterdir())), 1)
            self.assertEqual((await client.get("/media/catalog.sqlite3?thumbnail=true")).status_code, 404)

    async def test_invalid_uploads_do_not_enter_queue(self):
        app = create_app(self.root, max_upload_bytes=32)
        async with self.make_client(app) as client:
            too_large = await client.post("/api/videos", files={"file": ("large.mp4", b"a" * 33)})
            self.assertEqual(too_large.status_code, 413)
            bad_date = await client.post("/api/videos", files={"file": ("valid.mp4", b"x")}, data={"recorded_at": "2026-01-01"})
            self.assertEqual(bad_date.status_code, 422)
            wrong_type = await client.post("/api/videos", files={"file": ("../bad.sqlite3", b"x")})
            self.assertEqual(wrong_type.status_code, 415)
            async def oversized_stream():
                yield b"--fixture\r\nContent-Disposition: form-data; name=\"file\"; filename=\"fixture.mov\"\r\n\r\n"
                yield b"a" * (70 * 1024)

            too_large = await client.post("/api/videos", content=oversized_stream(),
                                          headers={"Content-Type": "multipart/form-data; boundary=fixture"})
            self.assertEqual(too_large.status_code, 413)
            self.assertEqual((await client.get("/api/sources")).json(), {"sources": []})

    async def test_websocket_uses_phone_timestamp_and_archives_unsampled_frames(self):
        def fixture_detector(image, output):
            path = output / "fixture.png"
            image.convert("RGBA").save(path)
            Image.new("L", image.size, 255).save(output / "fixture-mask.png")
            return [detection(path.relative_to(self.root).as_posix(), label="Fixture key")]

        app = create_app(self.root, live_detector=fixture_detector)
        image = io.BytesIO()
        Image.new("RGB", (12, 14), "green").save(image, format="JPEG")
        metadata = {"type": "frame", "encoding": "jpeg", "width": 12, "height": 14,
                    "receivedAtUnixMilliseconds": 1750000000125}
        events = [{"type": "websocket.connect"}]
        for sequence in (1, 2):
            events.append({"type": "websocket.receive", "text": json.dumps({**metadata, "sequence": sequence})})
            events.append({"type": "websocket.receive", "bytes": image.getvalue()})
        events.append({"type": "websocket.disconnect", "code": 1000})
        incoming = iter(events)
        outgoing = []

        async def receive():
            return next(incoming)

        async def send(message):
            outgoing.append(message)

        scope = {"type": "websocket", "path": "/frames", "scheme": "ws", "headers": [], "query_string": b"",
                 "subprotocols": [], "server": ("test", 80), "client": ("test", 1)}
        async with app.router.lifespan_context(app), self.make_client(app) as client:
            await asyncio.wait_for(app(scope, receive, send), 5)
            self.assertEqual(outgoing[0]["type"], "websocket.accept")
            self.assertEqual([json.loads(message["text"])["queued_for_inference"] for message in outgoing[1:]], [True, False])
            source = await self.wait_for_source(client, None)
            self.assertEqual((source["status"], source["processed_frames"], source["item_count"]), ("complete", 1, 1))
            frames = self.root / "live" / source["id"]
            self.assertTrue((frames / "00000002.jpg").exists())
            item = (await client.get("/api/items")).json()["items"][0]
            sighting = (await client.get(f"/api/items/{item['id']}")).json()["sightings"][0]
            self.assertEqual(sighting["observed_at"], "2025-06-15T15:06:40.125000+00:00")
            self.assertEqual(item["timestamp_provenance"], "phone_receipt")
            self.assertEqual(sighting["timestamp_provenance"], "phone_receipt")
            self.assertIsNone(sighting["video_time_seconds"])
            self.assertEqual((await client.get(sighting["context_url"])).content, image.getvalue())
