"""Explicit, single-photo real-model check in a new isolated data directory."""

import argparse
import asyncio
from hashlib import sha256
import io
import json
import os
from pathlib import Path
import time

from httpx import ASGITransport, AsyncClient
from PIL import Image, ImageOps

from item_memory.api import create_app
from item_memory.astra import AstraPhotoDetector, MODEL


async def check(image_path, data_root):
    data_root.mkdir(mode=0o700, parents=True, exist_ok=False)
    original = image_path.read_bytes()
    with Image.open(io.BytesIO(original)) as opened:
        image = ImageOps.exif_transpose(opened).convert("RGB")
    preview = image.copy()
    preview.thumbnail((320, 320))
    buffer = io.BytesIO()
    preview.save(buffer, "JPEG", quality=55)
    app = create_app(data_root, photo_provider="astra")
    headers = {"Content-Type": "image/jpeg", "X-Captured-At-Unix-Milliseconds": "1780000000000"}
    started = time.monotonic()
    async with app.router.lifespan_context(app), AsyncClient(
        transport=ASGITransport(app=app), base_url="http://isolated-smoke"
    ) as client:
        response = await client.put("/api/photo-previews/smoke", content=buffer.getvalue(), headers=headers)
        response.raise_for_status()
        assert response.json()["source_id"] is None
        assert not list((data_root / ".astra").glob("*.json"))
        upload_started = time.monotonic()
        response = await client.post("/api/photos/smoke", content=original, headers=headers)
        response.raise_for_status()
        receipt = response.json()
        assert receipt["queued_for_inference"]
        upload_seconds = time.monotonic() - upload_started
        source_id = receipt["source_id"]
        while True:
            source = (await client.get(f"/api/sources/{source_id}")).json()
            if source["status"] not in ("queued", "processing"):
                break
            if time.monotonic() - started > 285:
                raise RuntimeError("Isolated Astra smoke test exceeded 285 seconds")
            await asyncio.sleep(0.5)
        if source["status"] != "complete":
            raise RuntimeError(source["error"])
        processing_seconds = time.monotonic() - started
        items = (await client.get(f"/api/sources/{source_id}/items")).json()["items"]
        assert len(items) == source["item_count"]
        for item in items:
            detail = (await client.get(f"/api/items/{item['id']}")).json()
            for sighting in detail["sightings"]:
                assert sighting["source_id"] == source_id
                assert sighting["timestamp_provenance"] == "capture_time"
                response = await client.get(f"{sighting['thumbnail_url']}?thumbnail=true")
                response.raise_for_status()
        duplicate = await client.post("/api/photos/smoke", content=original, headers=headers)
        duplicate.raise_for_status()
        assert duplicate.json() == {"source_id": source_id, "queued_for_inference": False}
        assert len((await client.get("/api/sources")).json()["sources"]) == 1
        stored = data_root / "live" / source_id / "00000001.jpg"
        assert sha256(stored.read_bytes()).digest() == sha256(original).digest()
    replay_started = time.monotonic()
    replay = AstraPhotoDetector(data_root, codex_path="/nonexistent/no-second-cloud-call", timeout_seconds=240)
    detections = replay.detect(image, data_root / "live" / source_id / "detections" / "00000001")
    assert len(detections) == len(items)
    result = {"model": MODEL, "image_dimensions": list(image.size), "source_id": source_id,
              "item_count": len(items), "upload_ack_seconds": round(upload_seconds, 3),
              "processing_seconds": round(processing_seconds, 3),
              "cached_replay_seconds": round(time.monotonic() - replay_started, 3),
              "duplicate_upload_created_source": False, "cached_replay_without_codex": True,
              "original_bytes_preserved": True, "all_item_thumbnails_http_200": True,
              "isolated_data_root": str(data_root)}
    (data_root / "smoke-result.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--image", type=Path, required=True)
    parser.add_argument("--new-data-root", type=Path, required=True)
    arguments = parser.parse_args()
    os.environ.setdefault("ITEM_MEMORY_ASTRA_TIMEOUT", "240")
    asyncio.run(check(arguments.image.resolve(), arguments.new_data_root.resolve()))
