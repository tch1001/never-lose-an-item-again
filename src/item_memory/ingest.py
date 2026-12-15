import asyncio
import io
import json
import math
import uuid
from datetime import datetime, timezone
from pathlib import Path

from PIL import Image
from websockets.asyncio.server import ServerConnection, serve
from websockets.exceptions import ConnectionClosed

from .catalog import validate_capture_id


def validate_metadata(message: str, expected_sequence: int) -> dict:
    metadata = json.loads(message)
    if not isinstance(metadata, dict):
        raise ValueError("Frame metadata must be an object")
    if metadata.get("type") != "frame" or metadata.get("encoding") != "jpeg":
        raise ValueError("Expected JPEG frame metadata")
    sequence = metadata.get("sequence")
    if type(sequence) is not int or sequence != expected_sequence:
        raise ValueError("Unexpected frame sequence")
    for dimension in ("width", "height"):
        value = metadata.get(dimension)
        if type(value) is not int or not 0 < value <= 8192:
            raise ValueError("Invalid frame dimensions")
    timestamp = metadata.get("receivedAtUnixMilliseconds")
    if type(timestamp) not in (int, float) or not math.isfinite(timestamp) or timestamp < 0:
        raise ValueError("Invalid phone receipt timestamp")
    result = {key: metadata[key] for key in (
        "type", "sequence", "encoding", "width", "height", "receivedAtUnixMilliseconds"
    )}
    if "client_capture_id" in metadata:
        result["client_capture_id"] = validate_capture_id(metadata["client_capture_id"])
    if "capturedAtUnixMilliseconds" in metadata:
        captured = metadata["capturedAtUnixMilliseconds"]
        if type(captured) not in (int, float) or not math.isfinite(captured) or captured < 0:
            raise ValueError("Invalid photo capture timestamp")
        result["capturedAtUnixMilliseconds"] = captured
    return result


def save_frame(directory: Path, metadata: dict, payload: bytes) -> dict:
    with Image.open(io.BytesIO(payload)) as image:
        if image.format != "JPEG" or image.size != (metadata["width"], metadata["height"]):
            raise ValueError("JPEG dimensions do not match metadata")
        image.verify()
    filename = f"{metadata['sequence']:08d}.jpg"
    (directory / filename).write_bytes(payload)
    record = {
        **metadata,
        "file": filename,
        "bytes": len(payload),
        "serverReceivedAt": datetime.now(timezone.utc).isoformat(),
    }
    with (directory / "frames.jsonl").open("a", encoding="utf-8") as manifest:
        manifest.write(json.dumps(record) + "\n")
    return record


async def handle_connection(connection: ServerConnection, output: Path, max_bytes: int) -> None:
    if connection.request is None or connection.request.path != "/frames":
        await connection.close(code=1008, reason="Use /frames")
        return
    session_name = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8]
    directory = output / session_name
    directory.mkdir(parents=True, exist_ok=False)
    expected_sequence = 1
    total_bytes = 0
    print(f"Session: {directory}", flush=True)
    try:
        async for message in connection:
            if not isinstance(message, str):
                raise ValueError("Expected JSON metadata before JPEG bytes")
            metadata = validate_metadata(message, expected_sequence)
            payload = await asyncio.wait_for(connection.recv(), timeout=10)
            if not isinstance(payload, bytes):
                raise ValueError("Expected binary JPEG bytes")
            if total_bytes + len(payload) > max_bytes:
                await connection.close(code=1008, reason="Session storage limit reached")
                return
            record = await asyncio.to_thread(save_frame, directory, metadata, payload)
            total_bytes += len(payload)
            expected_sequence += 1
            await connection.send(json.dumps({"type": "stored", "sequence": record["sequence"]}))
    except (ValueError, OSError, asyncio.TimeoutError) as error:
        print(f"Session ended: {error}", flush=True)
        await connection.close(code=1008, reason="Invalid frame or storage unavailable")
    except ConnectionClosed:
        pass
    finally:
        print(f"Stored {expected_sequence - 1} frames / {total_bytes} JPEG bytes", flush=True)


async def receive(host: str, port: int, output: Path, max_bytes: int) -> None:
    async def handler(connection: ServerConnection) -> None:
        await handle_connection(connection, output, max_bytes)

    async with serve(handler, host, port, max_size=8 * 1024 * 1024, max_queue=2, compression=None):
        print(f"Listening on ws://{host}:{port}/frames", flush=True)
        await asyncio.Future()
