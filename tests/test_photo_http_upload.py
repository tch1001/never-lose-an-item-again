import asyncio
import io
import json
from datetime import datetime, timezone
from unittest.mock import patch

import pytest
from httpx import ASGITransport, AsyncClient
from PIL import Image

from item_memory.api import MAX_CONCURRENT_PHOTO_UPLOADS, MAX_FRAME_BYTES, create_app
from item_memory.jobs import InferenceWorker
from test_photo_pipeline import frame_metadata, upload_frame


def jpeg(size=(12, 14), color="green", encoding="JPEG"):
    output = io.BytesIO()
    Image.new("RGB", size, color).save(output, format=encoding)
    return output.getvalue()


def client(app):
    return AsyncClient(transport=ASGITransport(app=app), base_url="http://test")


def test_receipt_retry_conflict_restart_and_websocket_dedup(tmp_path):
    async def check():
        app = create_app(tmp_path, live_detector=lambda image, output: [])
        payload = jpeg()
        headers = {"Content-Type": "image/jpeg", "X-Captured-At-Unix-Milliseconds": "1750000000125"}
        async with app.router.lifespan_context(app), client(app) as connection:
            preview = await connection.put("/api/photo-previews/photo.heic", content=jpeg(), headers=headers)
            assert preview.json()["source_id"] is None
            first = await connection.post("/api/photos/photo.heic", content=payload, headers=headers)
            assert first.status_code == 200, first.text
            receipt = first.json()
            assert set(receipt) == {"source_id", "queued_for_inference"}
            assert receipt["queued_for_inference"] is True
            source_id = receipt["source_id"]
            source = (await connection.get(f"/api/sources/{source_id}")).json()
            assert source["timestamp_provenance"] == "capture_time"
            assert source["recorded_at"] == "2025-06-15T15:06:40.125000+00:00"
            assert (await connection.get("/api/photo-previews/photo.heic")).json()["source_id"] == source_id
            retries = await asyncio.gather(*[
                connection.post("/api/photos/photo.heic", content=payload, headers={"Content-Type": "image/jpeg"})
                for _ in range(3)
            ])
            assert all(response.json() == {**receipt, "queued_for_inference": False} for response in retries)
            conflict = await connection.post("/api/photos/photo.heic", content=jpeg(color="red"), headers=headers)
            assert conflict.status_code == 409
            assert "different JPEG bytes" in conflict.json()["detail"]
            ack = (await upload_frame(app, frame_metadata("photo.heic"), payload))[1]
            assert ack["source_id"] == source_id and ack["queued_for_inference"] is False
            ws_first = (await upload_frame(app, frame_metadata("ws.heic"), payload))[1]
            http_retry = await connection.post("/api/photos/ws.heic", content=payload, headers=headers)
            assert http_retry.json() == {"source_id": ws_first["source_id"], "queued_for_inference": False}
            assert len((await connection.get("/api/sources")).json()["sources"]) == 2
            original = tmp_path / "live" / source_id / "00000001.jpg"
            assert original.read_bytes() == payload
            manifest = json.loads(original.with_name("frames.jsonl").read_text())
            assert manifest["capturedAtUnixMilliseconds"] == 1750000000125
        async with client(create_app(tmp_path)) as connection:
            retry = await connection.post("/api/photos/photo.heic", content=payload, headers=headers)
            assert retry.json() == {**receipt, "queued_for_inference": False}
    asyncio.run(check())


def test_receipt_without_capture_time_ignores_live_queue_capacity(tmp_path):
    async def check():
        app = create_app(tmp_path)
        before = datetime.now(timezone.utc).timestamp() * 1000
        with patch.object(InferenceWorker, "submit_live", return_value=False):
            async with client(app) as connection:
                response = await connection.post("/api/photos/no-date", content=jpeg(), headers={"Content-Type": "image/jpeg"})
                assert response.status_code == 200
                receipt = response.json()
                assert receipt["queued_for_inference"] is True
                source = (await connection.get(f"/api/sources/{receipt['source_id']}")).json()
                assert source["timestamp_provenance"] == "phone_receipt"
                assert source["recorded_at"] is None
                assert source["status"] == "queued"
                capture = (await connection.get("/api/photo-previews/no-date")).json()
                assert capture["source_id"] == receipt["source_id"] and capture["preview_url"] is None
                preview = await connection.put("/api/photo-previews/no-date", content=jpeg(),
                                               headers={"Content-Type": "image/jpeg"})
                assert preview.status_code == 200
                assert preview.json()["source_id"] == receipt["source_id"]
                assert preview.json()["preview_url"] is not None
                assert len((await connection.get("/api/sources")).json()["sources"]) == 1
                manifest = json.loads((tmp_path / "live" / receipt["source_id"] / "frames.jsonl").read_text())
                assert "capturedAtUnixMilliseconds" not in manifest
                assert before <= manifest["receivedAtUnixMilliseconds"] <= datetime.now(timezone.utc).timestamp() * 1000
    asyncio.run(check())


@pytest.mark.parametrize("timestamp", ["", "bad", "true", "-1", "NaN", "inf", "1e300", "253402300800000"])
def test_rejects_bad_timestamps_before_reading(tmp_path, timestamp):
    async def check():
        async def unread():
            raise AssertionError("Invalid metadata must not consume the body")
            yield b""
        async with client(create_app(tmp_path)) as connection:
            response = await connection.post("/api/photos/photo", content=unread(), headers={
                "Content-Type": "image/jpeg", "X-Captured-At-Unix-Milliseconds": timestamp,
            })
            assert response.status_code == 422
    asyncio.run(check())


@pytest.mark.parametrize("capture_id", [".hidden", "bad..id", "bad%20id", "bad%5Cid", "a" * 129])
def test_rejects_bad_capture_ids(tmp_path, capture_id):
    async def check():
        async with client(create_app(tmp_path)) as connection:
            response = await connection.post(f"/api/photos/{capture_id}", content=jpeg(), headers={"Content-Type": "image/jpeg"})
            assert response.status_code == 422
            assert (await connection.get("/api/sources")).json() == {"sources": []}
    asyncio.run(check())


def test_jpeg_validation_and_exact_size_limit(tmp_path):
    async def check():
        async with client(create_app(tmp_path)) as connection:
            for payload in (b"", b"invalid", jpeg(encoding="PNG"), jpeg()[:-50], jpeg(size=(8193, 1))):
                response = await connection.post("/api/photos/photo", content=payload, headers={"Content-Type": "image/jpeg"})
                assert response.status_code == 422, response.text
            response = await connection.post("/api/photos/photo", content=jpeg(), headers={"Content-Type": "image/png"})
            assert response.status_code == 415
            response = await connection.post("/api/photos/photo", content=jpeg().ljust(MAX_FRAME_BYTES, b"\0"),
                                             headers={"Content-Type": "image/jpeg; charset=binary"})
            assert response.status_code == 200, response.text
            assert (tmp_path / "live" / response.json()["source_id"] / "00000001.jpg").stat().st_size == MAX_FRAME_BYTES
    asyncio.run(check())


@pytest.mark.parametrize("length,status", [("-1", 400), ("invalid", 400), ("1", 400), (str(MAX_FRAME_BYTES + 1), 413)])
def test_content_length_validation(tmp_path, length, status):
    async def check():
        async with client(create_app(tmp_path)) as connection:
            response = await connection.post("/api/photos/photo", content=jpeg(), headers={
                "Content-Type": "image/jpeg", "Content-Length": length,
            })
            assert response.status_code == status
            assert not (tmp_path / "live").exists()
    asyncio.run(check())


def test_unknown_length_stops_at_limit_without_draining(tmp_path):
    async def check():
        async def oversized():
            yield b"x" * MAX_FRAME_BYTES
            yield b"x"
            raise AssertionError("Oversized body must not be drained")
        async with client(create_app(tmp_path)) as connection:
            response = await connection.post("/api/photos/photo", content=oversized(), headers={"Content-Type": "image/jpeg"})
            assert response.status_code == 413
            assert not (tmp_path / "live").exists()
    asyncio.run(check())


def test_backpressure_covers_receiving_unknown_length_and_releases_slots(tmp_path):
    async def check():
        started = [asyncio.Event() for _ in range(MAX_CONCURRENT_PHOTO_UPLOADS)]
        release = asyncio.Event()
        async def held(index):
            started[index].set()
            await release.wait()
            yield jpeg()
        async def unread():
            raise AssertionError("Busy uploads must not consume the body")
            yield b""
        async with client(create_app(tmp_path)) as connection:
            uploads = [asyncio.create_task(connection.post(f"/api/photos/held-{index}", content=held(index),
                       headers={"Content-Type": "image/jpeg"})) for index in range(len(started))]
            try:
                await asyncio.wait_for(asyncio.gather(*(event.wait() for event in started)), 3)
                for method, path in (("POST", "/api/photos/busy"), ("PUT", "/api/photo-previews/busy")):
                    response = await connection.request(method, path, content=unread(), headers={"Content-Type": "image/jpeg"})
                    assert response.status_code == 503 and response.headers["Retry-After"] == "1"
                uploads[0].cancel()
                with pytest.raises(asyncio.CancelledError):
                    await uploads[0]
                response = await connection.put("/api/photo-previews/available", content=jpeg(), headers={"Content-Type": "image/jpeg"})
                assert response.status_code == 200
            finally:
                release.set()
                await asyncio.gather(*uploads, return_exceptions=True)
    asyncio.run(check())


@pytest.mark.parametrize("method,path", [("POST", "/api/photos/photo"), ("PUT", "/api/photo-previews/photo")])
def test_receive_timeout_and_disconnect_release_slots(tmp_path, method, path):
    async def check():
        from starlette.requests import ClientDisconnect
        async def stalled():
            await asyncio.sleep(1)
            yield jpeg()
        async def disconnected():
            raise ClientDisconnect
            yield b""
        async with client(create_app(tmp_path)) as connection:
            with patch("item_memory.api.FRAME_RECEIVE_TIMEOUT_SECONDS", 0.01):
                response = await connection.request(method, path, content=stalled(), headers={"Content-Type": "image/jpeg"})
                assert response.status_code == 408
            response = await connection.request(method, path, content=disconnected(), headers={"Content-Type": "image/jpeg"})
            assert response.status_code == 400
            response = await connection.request(method, path, content=jpeg(), headers={"Content-Type": "image/jpeg"})
            assert response.status_code == 200
    asyncio.run(check())


def test_storage_error_returns_503_without_receipt(tmp_path):
    async def check():
        with patch.object(InferenceWorker, "store_photo", side_effect=OSError("disk unavailable")):
            async with client(create_app(tmp_path)) as connection:
                response = await connection.post("/api/photos/photo", content=jpeg(), headers={"Content-Type": "image/jpeg"})
                assert response.status_code == 503
                assert (await connection.get("/api/photo-previews/photo")).status_code == 404
    asyncio.run(check())
