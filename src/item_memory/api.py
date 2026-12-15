"""HTTP and live camera interfaces for the native catalog."""

import asyncio
import io
import math
import os
import shutil
import sqlite3
import uuid
from contextlib import aclosing, asynccontextmanager
from datetime import datetime, timezone
from hashlib import sha256
from pathlib import Path
from tempfile import NamedTemporaryFile

from fastapi import FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse
from PIL import Image, ImageOps
from pydantic import BaseModel, ConfigDict, StrictBool, StrictStr
from python_multipart.exceptions import FormParserError
from starlette.concurrency import run_in_threadpool
from starlette.datastructures import UploadFile
from starlette.formparsers import MultiPartException, MultiPartParser
from starlette.requests import ClientDisconnect

from .catalog import CatalogStore, asset_path, utc_datetime, validate_capture_id
from .ingest import save_frame, validate_metadata
from .jobs import InferenceWorker


MAX_UPLOAD_BYTES = 2 * 1024**3
MAX_FRAME_BYTES = 8 * 1024**2
MAX_PHOTO_PREVIEW_BYTES = 256 * 1024
MAX_PHOTO_PREVIEW_DIMENSION = 640
FRAME_RECEIVE_TIMEOUT_SECONDS = 180
MAX_CONCURRENT_PHOTO_UPLOADS = 4
_MAX_SESSION_BYTES = 1024**3
_MULTIPART_OVERHEAD = 64 * 1024
_UPLOAD_TOO_LARGE = "Video exceeds the upload size limit."
_VIDEO_TYPES = {
    ".mp4": "video/mp4", ".mov": "video/quicktime", ".m4v": "video/mp4", ".webm": "video/webm",
    ".mkv": "video/x-matroska", ".avi": "video/x-msvideo", ".mpeg": "video/mpeg", ".mpg": "video/mpeg",
    ".3gp": "video/3gpp", ".mts": "video/mp2t", ".m2ts": "video/mp2t",
}
_MEDIA_TYPES = {**_VIDEO_TYPES, ".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".webp": "image/webp"}


def _thumbnail(path: Path, data_root: Path) -> Path:
    attributes = path.stat()
    key = f"{path.relative_to(data_root)}:{attributes.st_mtime_ns}:{attributes.st_size}:480-v1"
    target = data_root / ".thumbnails" / (sha256(key.encode()).hexdigest() + ".webp")
    if not target.is_file():
        target.parent.mkdir(parents=True, exist_ok=True)
        with Image.open(path) as original:
            preview = ImageOps.exif_transpose(original).convert("RGBA")
            preview.thumbnail((480, 480), Image.Resampling.LANCZOS)
            with NamedTemporaryFile(dir=target.parent, suffix=".tmp", delete=False) as temporary:
                staged = Path(temporary.name)
                try:
                    preview.save(temporary, format="WEBP", quality=85, method=4)
                    temporary.close()
                    staged.replace(target)
                finally:
                    staged.unlink(missing_ok=True)
    return target


class ItemEdit(BaseModel):
    model_config = ConfigDict(extra="forbid")
    name: StrictStr | None = None
    category: StrictStr | None = None
    reviewed: StrictBool | None = None


class ItemMerge(BaseModel):
    model_config = ConfigDict(extra="forbid")
    target_item_id: StrictStr


def _safe_filename(filename: str) -> tuple[str, str]:
    original = filename.replace("\\", "/").rsplit("/", 1)[-1].strip()
    suffix = Path(original).suffix.lower()
    if suffix not in _VIDEO_TYPES:
        raise HTTPException(status_code=415, detail="Choose a supported video file.")
    stem = original[:-len(suffix)]
    stem = "".join(char if char.isalnum() or char in " ._()-" else "_" for char in stem)
    stem = stem[:160].strip(" .") or "video"
    return stem + suffix, suffix


async def _bounded_chunks(request: Request, limit: int, detail: str = _UPLOAD_TOO_LARGE):
    received = 0
    async for chunk in request.stream():
        received += len(chunk)
        if received > limit:
            raise HTTPException(status_code=413, detail=detail)
        yield chunk


def _persist_photo_preview(store: CatalogStore, capture_id: str, payload: bytes) -> dict:
    try:
        with Image.open(io.BytesIO(payload)) as preview:
            if preview.format != "JPEG" or max(preview.size) > MAX_PHOTO_PREVIEW_DIMENSION:
                raise ValueError("Preview must be JPEG with longest side at most 640 pixels")
            preview.load()
    except (ValueError, OSError, Image.DecompressionBombError) as error:
        raise HTTPException(status_code=422, detail="Preview must be a valid JPEG, at most 640 pixels per side.") from error
    directory = store.data_root / ".photo-previews"
    try:
        directory.mkdir(mode=0o700, exist_ok=True)
        if directory.resolve() != directory:
            raise OSError("Invalid preview directory")
        target = directory / f"{capture_id}.jpg"
        with NamedTemporaryFile(dir=directory, suffix=".tmp", delete=False) as temporary:
            staged = Path(temporary.name)
            try:
                temporary.write(payload)
                temporary.flush()
                os.fsync(temporary.fileno())
                temporary.close()
                staged.replace(target)
            finally:
                staged.unlink(missing_ok=True)
        return store.save_photo_preview(capture_id, target.relative_to(store.data_root).as_posix())
    except OSError as error:
        raise HTTPException(status_code=503, detail="Preview storage unavailable.") from error


async def _read_photo_bytes(request: Request, limit: int, detail: str) -> bytes:
    if request.headers.get("content-type", "").split(";", 1)[0].strip().lower() != "image/jpeg":
        raise HTTPException(status_code=415, detail="Send the photo as image/jpeg.")
    length = request.headers.get("content-length")
    if length is not None:
        try:
            length = int(length)
            if length < 0:
                raise ValueError
        except ValueError as error:
            raise HTTPException(status_code=400, detail="Invalid Content-Length header.") from error
        if length > limit:
            raise HTTPException(status_code=413, detail=detail)
    payload = bytearray()
    try:
        async with asyncio.timeout(FRAME_RECEIVE_TIMEOUT_SECONDS):
            async with aclosing(_bounded_chunks(request, limit, detail)) as chunks:
                async for chunk in chunks:
                    payload.extend(chunk)
    except TimeoutError as error:
        raise HTTPException(status_code=408, detail="Photo upload timed out.") from error
    except ClientDisconnect as error:
        raise HTTPException(status_code=400, detail="Incomplete photo upload.") from error
    if length is not None and len(payload) != length:
        raise HTTPException(status_code=400, detail="Incomplete photo upload.")
    return bytes(payload)


async def _read_photo_preview(request: Request, store: CatalogStore, capture_id: str) -> dict:
    payload = await _read_photo_bytes(request, MAX_PHOTO_PREVIEW_BYTES, "Preview exceeds the 256 KiB limit.")
    return await run_in_threadpool(_persist_photo_preview, store, capture_id, bytes(payload))


def _photo_metadata(request: Request, capture_id: str) -> dict:
    metadata = {"type": "frame", "sequence": 1, "encoding": "jpeg", "client_capture_id": capture_id,
                "receivedAtUnixMilliseconds": datetime.now(timezone.utc).timestamp() * 1000}
    captured = request.headers.get("x-captured-at-unix-milliseconds")
    if captured is not None:
        try:
            timestamp = float(captured)
            if not math.isfinite(timestamp) or timestamp < 0:
                raise ValueError
            datetime.fromtimestamp(timestamp / 1000, tz=timezone.utc)
        except (ValueError, OverflowError, OSError) as error:
            raise HTTPException(status_code=422, detail="Invalid photo capture timestamp.") from error
        metadata["capturedAtUnixMilliseconds"] = timestamp
    return metadata


def _persist_photo(worker: InferenceWorker, metadata: dict, payload: bytes) -> dict:
    try:
        with Image.open(io.BytesIO(payload)) as photo:
            if photo.format != "JPEG" or not all(0 < dimension <= 8192 for dimension in photo.size):
                raise ValueError
            photo.load()
            metadata = {**metadata, "width": photo.width, "height": photo.height}
    except (ValueError, OSError, Image.DecompressionBombError) as error:
        raise HTTPException(status_code=422, detail="Photo must be a valid JPEG, at most 8192 pixels per side.") from error
    timestamp = metadata.get("capturedAtUnixMilliseconds", metadata["receivedAtUnixMilliseconds"])
    observed_at = datetime.fromtimestamp(timestamp / 1000, tz=timezone.utc)
    try:
        source_id, queued = worker.store_photo(metadata, payload, observed_at)
    except ValueError as error:
        raise HTTPException(status_code=409, detail=str(error)) from error
    except (OSError, sqlite3.Error) as error:
        raise HTTPException(status_code=503, detail="Photo storage unavailable.") from error
    return {"source_id": source_id, "queued_for_inference": queued}


def _persist_video(store: CatalogStore, upload: UploadFile, filename: str, suffix: str,
                   recorded_at: datetime | None, max_bytes: int) -> dict:
    source_id = uuid.uuid4().hex
    path = store.data_root / "videos" / source_id / f"original{suffix}"
    path.parent.mkdir(parents=True)
    try:
        size = 0
        with path.open("xb") as output:
            while chunk := upload.file.read(1024**2):
                size += len(chunk)
                if size > max_bytes:
                    raise HTTPException(status_code=413, detail=_UPLOAD_TOO_LARGE)
                output.write(chunk)
            if size == 0:
                raise HTTPException(status_code=422, detail="The video file is empty.")
            output.flush()
            os.fsync(output.fileno())
        return store.create_source(
            filename, source_id=source_id, source_path=path.relative_to(store.data_root).as_posix(),
            recorded_at=recorded_at,
        )
    except BaseException:
        shutil.rmtree(path.parent)
        raise


async def _read_upload(request: Request, store: CatalogStore, max_bytes: int) -> dict:
    if request.headers.get("content-type", "").split(";", 1)[0].strip().lower() != "multipart/form-data":
        raise HTTPException(status_code=415, detail="Send the video as multipart form data.")
    body_limit = max_bytes + _MULTIPART_OVERHEAD
    length = request.headers.get("content-length")
    if length is not None:
        try:
            length = int(length)
            if length < 0:
                raise ValueError
        except ValueError as error:
            raise HTTPException(status_code=400, detail="Invalid Content-Length header.") from error
        if length > body_limit:
            raise HTTPException(status_code=413, detail=_UPLOAD_TOO_LARGE)
    try:
        async with aclosing(_bounded_chunks(request, body_limit)) as chunks:
            form = await MultiPartParser(
                request.headers, chunks, max_files=1, max_fields=1, max_part_size=1024,
            ).parse()
    except (ClientDisconnect, FormParserError, MultiPartException) as error:
        raise HTTPException(status_code=400, detail="Invalid or incomplete video upload.") from error
    try:
        upload = form.get("file")
        if not isinstance(upload, UploadFile) or not upload.filename:
            raise HTTPException(status_code=422, detail="A video is required in the file field.")
        if upload.size is not None and upload.size > max_bytes:
            raise HTTPException(status_code=413, detail=_UPLOAD_TOO_LARGE)
        filename, suffix = _safe_filename(upload.filename)
        recorded = form.get("recorded_at")
        try:
            recorded_at = utc_datetime(recorded) if recorded is not None else None
        except (ValueError, OverflowError) as error:
            raise HTTPException(status_code=422, detail="recorded_at must be an ISO 8601 timestamp with a timezone.") from error
        return await run_in_threadpool(_persist_video, store, upload, filename, suffix, recorded_at, max_bytes)
    finally:
        await form.close()


async def _receive_frame_message(websocket: WebSocket) -> dict:
    message = await websocket.receive()
    if message["type"] == "websocket.disconnect":
        raise WebSocketDisconnect(message.get("code", 1000))
    return message


async def _receive_live(websocket: WebSocket, worker: InferenceWorker) -> None:
    await websocket.accept()
    sequence = 1
    bytes_stored = 0
    next_sample = 0.0
    session = None
    error_message = None
    loop = asyncio.get_running_loop()
    try:
        while True:
            text = (await _receive_frame_message(websocket)).get("text")
            if text is None or len(text) > 4096:
                raise ValueError("Expected JSON metadata")
            metadata = validate_metadata(text, sequence)
            timestamp = metadata["receivedAtUnixMilliseconds"]
            if "client_capture_id" in metadata:
                timestamp = metadata.get("capturedAtUnixMilliseconds", timestamp)
            observed_at = datetime.fromtimestamp(timestamp / 1000, tz=timezone.utc)
            payload = (await asyncio.wait_for(_receive_frame_message(websocket), timeout=FRAME_RECEIVE_TIMEOUT_SECONDS)).get("bytes")
            if payload is None:
                raise ValueError("Expected JPEG data")
            if len(payload) > MAX_FRAME_BYTES or bytes_stored + len(payload) > _MAX_SESSION_BYTES:
                error_message = "Live video upload exceeded its storage limit."
                await websocket.close(code=1009, reason=error_message)
                return
            if "client_capture_id" in metadata:
                source_id, queued = await run_in_threadpool(worker.store_photo, metadata, payload, observed_at)
            else:
                if session is None:
                    session = await run_in_threadpool(worker.start_live)
                record = await run_in_threadpool(save_frame, session.directory, metadata, payload)
                source_id = session.source_id
                sample_time = loop.time()
                queued = False
                if sample_time >= next_sample:
                    queued = worker.submit_live(session, session.directory / record["file"], observed_at)
                    if queued:
                        next_sample = sample_time + 2
            bytes_stored += len(payload)
            await websocket.send_json({"type": "stored", "sequence": sequence, "queued_for_inference": queued,
                                       "source_id": source_id})
            sequence += 1
    except WebSocketDisconnect:
        pass
    except (ValueError, TimeoutError, OverflowError, OSError, Image.DecompressionBombError):
        error_message = "Invalid camera frame or storage unavailable."
        await websocket.close(code=1008, reason=error_message)
    finally:
        if session is not None:
            await run_in_threadpool(worker.close_live, session, error_message)


def create_app(data_root: Path, processor=None, *, max_upload_bytes: int = MAX_UPLOAD_BYTES,
               live_detector=None, photo_provider=None, photo_detector=None) -> FastAPI:
    if max_upload_bytes <= 0:
        raise ValueError("max_upload_bytes must be positive")
    store = CatalogStore(data_root)
    worker = InferenceWorker(store, processor, live_detector,
                             photo_provider=photo_provider or os.environ.get("ITEM_MEMORY_PHOTO_PROVIDER", "sam2"),
                             photo_detector=photo_detector)
    photo_upload_slots = asyncio.Semaphore(MAX_CONCURRENT_PHOTO_UPLOADS)

    @asynccontextmanager
    async def photo_upload_slot(capture_id: str):
        try:
            validate_capture_id(capture_id)
        except ValueError as error:
            raise HTTPException(status_code=422, detail=str(error)) from error
        if photo_upload_slots.locked():
            raise HTTPException(status_code=503, detail="Photo uploads are busy. Retry shortly.",
                                headers={"Retry-After": "1"})
        async with photo_upload_slots:
            yield

    @asynccontextmanager
    async def lifespan(_app):
        await run_in_threadpool(worker.start)
        try:
            yield
        finally:
            await run_in_threadpool(worker.stop)

    app = FastAPI(title="Item Memory", lifespan=lifespan)

    @app.get("/health")
    def health():
        return {"status": "ok"}

    @app.get("/api/items")
    def items(q: str | None = None, category: str | None = None, reviewed: bool | None = None):
        return store.list_items(q, category, reviewed)

    @app.get("/api/items/{item_id}")
    def item(item_id: str):
        result = store.get_item(item_id)
        if result is None:
            raise HTTPException(status_code=404, detail="Item not found.")
        return result

    @app.patch("/api/items/{item_id}")
    def edit_item(item_id: str, changes: ItemEdit):
        try:
            return store.edit_item(item_id, **changes.model_dump(exclude_unset=True))
        except KeyError as error:
            raise HTTPException(status_code=404, detail="Item not found.") from error
        except ValueError as error:
            raise HTTPException(status_code=422, detail=str(error)) from error

    @app.post("/api/items/{item_id}/merge")
    def merge_items(item_id: str, merge: ItemMerge):
        try:
            return store.merge_items(item_id, merge.target_item_id)
        except KeyError as error:
            raise HTTPException(status_code=404, detail="Item not found.") from error
        except ValueError as error:
            raise HTTPException(status_code=422, detail=str(error)) from error

    @app.get("/api/sources")
    def sources():
        return {"sources": store.list_sources()}

    @app.get("/api/sources/{source_id}")
    def source(source_id: str):
        result = store.get_source(source_id)
        if result is None:
            raise HTTPException(status_code=404, detail="Source not found.")
        return result

    @app.get("/api/sources/{source_id}/items")
    def source_items(source_id: str):
        result = store.list_source_items(source_id)
        if result is None:
            raise HTTPException(status_code=404, detail="Source not found.")
        return result

    @app.post("/api/sources/{source_id}/retry")
    def retry_photo(source_id: str):
        try:
            result = store.retry_photo(source_id)
        except KeyError as error:
            raise HTTPException(status_code=404, detail="Photo source not found.") from error
        except ValueError as error:
            raise HTTPException(status_code=409, detail=str(error)) from error
        worker.notify_video()
        return result

    @app.get("/api/photo-previews/{capture_id}")
    def photo_preview(capture_id: str):
        try:
            validate_capture_id(capture_id)
        except ValueError as error:
            raise HTTPException(status_code=422, detail=str(error)) from error
        result = store.get_photo_capture(capture_id)
        if result is None:
            raise HTTPException(status_code=404, detail="Photo capture not found.")
        return result

    @app.put("/api/photo-previews/{capture_id}")
    async def upload_photo_preview(capture_id: str, request: Request):
        async with photo_upload_slot(capture_id):
            return await _read_photo_preview(request, store, capture_id)

    @app.post("/api/photos/{capture_id}")
    async def upload_photo(capture_id: str, request: Request):
        async with photo_upload_slot(capture_id):
            metadata = _photo_metadata(request, capture_id)
            payload = await _read_photo_bytes(request, MAX_FRAME_BYTES, "Photo exceeds the 8 MiB limit.")
            return await run_in_threadpool(_persist_photo, worker, metadata, payload)

    @app.post("/api/videos", status_code=202)
    async def upload_video(request: Request):
        result = await _read_upload(request, store, max_upload_bytes)
        worker.notify_video()
        return result

    @app.head("/media/{path:path}", include_in_schema=False)
    @app.get("/media/{path:path}")
    def media(path: str, thumbnail: bool = False):
        try:
            relative = asset_path(path)
            candidate = store.data_root / relative
            content_type = _MEDIA_TYPES.get(candidate.suffix.lower())
            if content_type and store.has_media(relative) and candidate.resolve(strict=True) == candidate and candidate.is_file():
                if thumbnail and content_type.startswith("image/"):
                    return FileResponse(_thumbnail(candidate, store.data_root), media_type="image/webp",
                                        headers={"Cache-Control": "private, max-age=86400"})
                return FileResponse(candidate, media_type=content_type,
                                    headers={"Cache-Control": "private, no-cache" if relative.startswith(".photo-previews/")
                                             else "private, max-age=86400"})
        except (ValueError, OSError, RuntimeError):
            pass
        raise HTTPException(status_code=404, detail="Media not found.")

    @app.websocket("/frames")
    async def frames(websocket: WebSocket):
        await _receive_live(websocket, worker)

    return app
