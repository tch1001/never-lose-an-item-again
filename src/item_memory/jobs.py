"""Run durable photo/video jobs and sampled live inference on one worker thread."""

import fcntl
import json
import logging
import os
import queue
import shutil
import threading
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from hashlib import sha256
from pathlib import Path

from PIL import Image, ImageOps

from .catalog import CatalogStore, utc_datetime
from .ingest import save_frame


_LOG = logging.getLogger(__name__)
_LIVE_BACKLOG = 8
_STOPPED = "Processing stopped when the server shut down."


class ProcessingStopped(Exception):
    pass


@dataclass
class LiveSession:
    source_id: str
    directory: Path
    lock: threading.Lock = field(default_factory=threading.Lock)
    pending: int = 0
    processed_frames: int = 0
    closed: bool = False
    error: str | None = None


@dataclass(frozen=True)
class LiveFrame:
    session: LiveSession
    path: Path
    observed_at: datetime
    timestamp_provenance: str = "phone_receipt"


class InferenceWorker:
    def __init__(self, store: CatalogStore, processor=None, live_detector=None, *,
                 photo_provider: str = "sam2", photo_detector=None):
        if photo_provider not in {"sam2", "astra"}:
            raise ValueError("Photo provider must be sam2 or astra")
        self.store = store
        self.processor = processor
        self.live_detector = live_detector
        self.photo_provider = photo_provider
        self.photo_detector = photo_detector
        self._astra_detector = None
        self._frames: queue.Queue[LiveFrame] = queue.Queue(maxsize=_LIVE_BACKLOG)
        self._wake = threading.Event()
        self._stopping = threading.Event()
        self._thread = None
        self._lease = None
        self._capture_lock = threading.Lock()

    def start(self) -> None:
        if self._thread is not None:
            raise RuntimeError("Inference worker is already running")
        lease = (self.store.data_root / ".inference-worker.lock").open("a")
        try:
            try:
                fcntl.flock(lease, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError("Another inference worker already owns this catalog") from error
            self.store.recover_interrupted_sources()
            self._stopping.clear()
            thread = threading.Thread(target=self._run, name="item-memory-inference")
            thread.start()
        except BaseException:
            lease.close()
            raise
        self._lease = lease
        self._thread = thread

    def stop(self) -> None:
        if self._thread is not None:
            self._stopping.set()
            self._wake.set()
            self._thread.join()
            self._thread = None
            self._lease.close()
            self._lease = None

    def notify_video(self) -> None:
        self._wake.set()

    def start_live(self) -> LiveSession:
        source_id = uuid.uuid4().hex
        directory = self.store.data_root / "live" / source_id
        directory.mkdir(parents=True)
        try:
            self.store.create_source("Live camera", source_id=source_id, kind="live", status="processing")
        except BaseException:
            directory.rmdir()
            raise
        return LiveSession(source_id, directory)

    def store_photo(self, metadata: dict, payload: bytes, observed_at: datetime) -> tuple[str, bool]:
        capture_id = metadata["client_capture_id"]
        digest = sha256(payload).hexdigest()
        with self._capture_lock:
            existing = self.store.find_photo_source(capture_id, digest)
            if existing is not None:
                return existing, False
            source_id = uuid.uuid4().hex
            directory = self.store.data_root / "live" / source_id
            directory.mkdir(parents=True)
            try:
                record = save_frame(directory, metadata, payload)
                path = directory / record["file"]
                self.store.create_source(
                    "Camera photo", source_id=source_id, kind="live", status="queued",
                    client_capture_id=capture_id, original_path=path.relative_to(self.store.data_root).as_posix(),
                    original_sha256=digest,
                    recorded_at=observed_at if "capturedAtUnixMilliseconds" in metadata else None,
                )
            except BaseException:
                shutil.rmtree(directory)
                raise
            self._wake.set()
            return source_id, True

    def submit_live(self, session: LiveSession, path: Path, observed_at: datetime,
                    timestamp_provenance: str = "phone_receipt") -> bool:
        with session.lock:
            if self._stopping.is_set() or session.closed or session.error is not None:
                return False
            try:
                self._frames.put_nowait(LiveFrame(session, path, observed_at, timestamp_provenance))
            except queue.Full:
                return False
            session.pending += 1
        self._wake.set()
        return True

    def close_live(self, session: LiveSession, error: str | None = None) -> None:
        with session.lock:
            session.closed = True
            session.error = session.error or error
            self._publish_live(session)

    def _publish_live(self, session: LiveSession) -> None:
        if session.error is not None:
            self.store.update_source(session.source_id, status="failed", error=session.error,
                                     processed_frames=session.processed_frames)
        elif session.closed and session.pending == 0:
            self.store.update_source(session.source_id, status="complete", progress=1,
                                     processed_frames=session.processed_frames)
        else:
            self.store.update_source(session.source_id, processed_frames=session.processed_frames)

    def _check_running(self) -> None:
        if self._stopping.is_set():
            raise ProcessingStopped(_STOPPED)

    def _run(self) -> None:
        while not self._stopping.is_set():
            self._wake.clear()
            try:
                frame = self._frames.get_nowait()
            except queue.Empty:
                frame = None
            if frame is not None:
                self._run_live(frame)
            if self._stopping.is_set():
                break
            try:
                photo = self.store.claim_photo()
            except Exception:
                _LOG.exception("Could not claim a queued photo")
                self._wake.wait(timeout=1)
                continue
            if photo is not None:
                self._run_photo(*photo)
            if self._stopping.is_set():
                break
            try:
                video = self.store.claim_video()
            except Exception:
                _LOG.exception("Could not claim a queued video")
                self._wake.wait(timeout=1)
                continue
            if video is not None:
                self._run_video(*video)
            elif frame is None and photo is None:
                self._wake.wait(timeout=1)
        while True:
            try:
                frame = self._frames.get_nowait()
            except queue.Empty:
                break
            self._run_live(frame)

    def _run_photo(self, source: dict, original_path: str, original_sha256: str) -> None:
        source_id = source["id"]
        try:
            self._check_running()
            path = self.store.data_root / original_path
            if path.resolve(strict=True) != path or sha256(path.read_bytes()).hexdigest() != original_sha256:
                raise ValueError("Stored photo failed integrity validation")
            if source["recorded_at"]:
                observed_at = utc_datetime(source["recorded_at"])
                provenance = "capture_time"
            else:
                record = json.loads(path.with_name("frames.jsonl").read_text().splitlines()[0])
                if record["file"] != path.name:
                    raise ValueError("Stored photo timestamp belongs to another image")
                observed_at = datetime.fromtimestamp(record["receivedAtUnixMilliseconds"] / 1000, tz=timezone.utc)
                provenance = "phone_receipt"
            output = path.parent / "detections" / path.stem
            output.mkdir(parents=True, exist_ok=True)
            detector = self.photo_detector
            options = {}
            if detector is None and self.photo_provider == "astra":
                from .astra import AstraPhotoDetector

                if self._astra_detector is None:
                    self._astra_detector = AstraPhotoDetector(
                        self.store.data_root,
                        codex_path=os.environ.get("ITEM_MEMORY_CODEX_BIN"),
                        timeout_seconds=float(os.environ.get("ITEM_MEMORY_ASTRA_TIMEOUT", "240")),
                    )
                detector = self._astra_detector.detect
                options["cancel_check"] = self._check_running
            elif detector is None:
                detector = self.live_detector
                if detector is None:
                    from .pipeline import get_vision_engine

                    detector = get_vision_engine(self.store.data_root).detect
            with Image.open(path) as image:
                detections = detector(ImageOps.exif_transpose(image).convert("RGB"), output, **options)
            self._check_running()
            self.store.complete_photo(
                source_id, detections, observed_at=observed_at, context_path=original_path,
                timestamp_provenance=provenance, frame_key=path.stem, cancel_check=self._check_running,
            )
        except ProcessingStopped:
            self.store.update_source(source_id, status="queued", progress=0, error=None)
        except Exception as error:
            if self._stopping.is_set():
                self.store.update_source(source_id, status="queued", progress=0, error=None)
                return
            message = "Could not process this photo. The original is safe on the server. Retry processing."
            if self.photo_provider == "astra":
                from .astra import AstraProcessingError

                if isinstance(error, AstraProcessingError):
                    message = str(error)
                else:
                    message = "Astra processing failed. The original is safe on the server. Retry processing; if it fails again, check the server."
            _LOG.warning("Source %s photo processing failed (%s)", source_id, type(error).__name__)
            self.store.update_source(source_id, status="failed", error=message)

    def _run_video(self, source: dict, source_path: str) -> None:
        source_id = source["id"]

        def progress_callback(progress, processed_frames=None, item_count=None):
            self._check_running()
            counts = {} if processed_frames is None else {"processed_frames": processed_frames}
            self.store.update_source(source_id, progress=progress, **counts)

        try:
            self._check_running()
            processor = self.processor
            options = {}
            if processor is None:
                from .pipeline import process_video

                processor = process_video
                options["cancel_check"] = self._check_running
            recorded = source["recorded_at"]
            result = processor(
                self.store.data_root / source_path, self.store.data_root, source_id, self.store,
                progress_callback=progress_callback, recorded_at=utc_datetime(recorded) if recorded else None,
                **options,
            )
            self._check_running()
            counts = {}
            if isinstance(result, dict) and "processed_frames" in result:
                counts["processed_frames"] = result["processed_frames"]
            self.store.update_source(source_id, status="complete", progress=1, error=None, **counts)
        except Exception:
            if self._stopping.is_set():
                self.store.update_source(source_id, status="failed", error=_STOPPED)
            else:
                _LOG.exception("Source %s failed during video processing", source_id)
                self.store.update_source(source_id, status="failed", error="Could not process this video.")

    def _run_live(self, frame: LiveFrame) -> None:
        session = frame.session
        error = None
        succeeded = False
        try:
            self._check_running()
            with session.lock:
                if session.error is not None:
                    return
            self.store.update_source(session.source_id, status="processing")
            detector = self.live_detector
            if detector is None:
                from .pipeline import get_vision_engine

                detector = get_vision_engine(self.store.data_root).detect
            output = session.directory / "detections" / frame.path.stem
            output.mkdir(parents=True, exist_ok=True)
            with Image.open(frame.path) as image:
                detections = detector(image.convert("RGB"), output)
            self._check_running()
            context = frame.path.relative_to(self.store.data_root)
            for detection in detections:
                self.store.record_sighting(
                    session.source_id, detection, observed_at=frame.observed_at, context_path=context,
                    timestamp_provenance=frame.timestamp_provenance, frame_key=frame.path.stem,
                )
            succeeded = True
        except ProcessingStopped:
            error = _STOPPED
        except Exception:
            _LOG.exception("Source %s failed during live frame processing", session.source_id)
            error = "Could not process a live camera frame."
        finally:
            with session.lock:
                session.pending -= 1
                session.processed_frames += int(succeeded)
                session.error = session.error or error
                self._publish_live(session)
