"""Decode sampled, timestamped video frames into catalog evidence."""

from collections.abc import Callable
from datetime import datetime, timedelta, timezone
from fractions import Fraction
from functools import lru_cache
from pathlib import Path
from typing import Protocol

from PIL import Image

from .vision import VisionEngine, _save_image


class _Store(Protocol):
    def record_sighting(self, source_id: str, detection: dict, **kwargs) -> dict: ...


class _Detector(Protocol):
    def detect(self, image: Image.Image, output_dir: Path) -> list[dict]: ...


@lru_cache(maxsize=1)
def get_vision_engine(data_root: Path) -> VisionEngine:
    """Reuse one model pair for the serialized video and live-frame worker."""
    return VisionEngine(data_root)


def _frame_image(frame) -> Image.Image:
    image = frame.to_image()
    if frame.rotation:
        image = image.rotate(frame.rotation, expand=True)
    image.thumbnail((1440, 1440), Image.Resampling.LANCZOS)
    return image


def process_video(
    source_path: Path,
    data_root: Path,
    source_id: str,
    store: _Store,
    progress_callback: Callable[[float, int, int], None] | None = None,
    recorded_at: datetime | None = None,
    *,
    engine: _Detector | None = None,
    cancel_check: Callable[[], bool] | None = None,
) -> dict[str, int]:
    """Process one frame per roughly two seconds on the playback timeline.

    Frame selection compares rational PTS values. When the container clock is
    rounded to microseconds, use the exact stream start if the two agree.
    The worker can cancel through the cancellation predicate or by raising in a
    progress callback. The store supplies the import-time estimate when capture
    time is unavailable.
    """
    import av

    if not source_id or source_id in (".", "..") or Path(source_id).name != source_id:
        raise ValueError("Invalid video source ID")
    if recorded_at is not None:
        if recorded_at.utcoffset() is None:
            raise ValueError("recorded_at must include a time zone")
        recorded_at = recorded_at.astimezone(timezone.utc)

    root = Path(data_root).resolve()
    evidence_dir = root / "evidence" / source_id
    detector = engine if engine is not None else get_vision_engine(root)
    item_ids: set[str] = set()
    frame_count = 0
    next_sample = Fraction(0)
    progress = 0.0
    if progress_callback is not None:
        progress_callback(progress, frame_count, len(item_ids))

    with av.open(str(source_path)) as video:
        stream = next((
            stream for stream in video.streams.video
            if not stream.disposition & stream.disposition.attached_pic
        ), None)
        if stream is None:
            raise ValueError("The source has no playable video stream")

        origin = None
        if video.start_time is not None:
            origin = Fraction(video.start_time, av.time_base)
        if stream.start_time is not None and stream.time_base is not None:
            stream_start = stream.start_time * stream.time_base
            if origin is None or abs(stream_start - origin) < Fraction(1, av.time_base):
                origin = stream_start

        duration = None
        if video.duration is not None and video.duration > 0:
            duration = Fraction(video.duration, av.time_base)
        elif stream.duration is not None and stream.duration > 0 and stream.time_base is not None:
            duration = stream.duration * stream.time_base

        for frame in video.decode(stream):
            if cancel_check is not None and cancel_check():
                raise InterruptedError("Video processing cancelled")
            if frame.pts is None or frame.time_base is None:
                continue
            timestamp = frame.pts * frame.time_base
            if origin is None:
                origin = timestamp
            offset = timestamp - origin
            if offset < next_sample:
                continue

            next_sample = offset + 2
            frame_key = f"pts-{offset.numerator}-{offset.denominator}"
            frame_dir = evidence_dir / frame_key
            frame_dir.mkdir(parents=True, exist_ok=True)
            context_path = frame_dir / "context.jpg"
            image = _frame_image(frame)
            _save_image(image, context_path, "JPEG", quality=88)
            detections = detector.detect(image, frame_dir)
            if cancel_check is not None and cancel_check():
                raise InterruptedError("Video processing cancelled")
            seconds = float(offset)
            observed_at = None if recorded_at is None else recorded_at + timedelta(seconds=seconds)
            for detection in detections:
                sighting = store.record_sighting(
                    source_id,
                    detection,
                    observed_at=observed_at,
                    video_time_seconds=seconds,
                    context_path=context_path.relative_to(root).as_posix(),
                    timestamp_provenance="recorded_at" if recorded_at is not None else None,
                    frame_key=frame_key,
                )
                item_ids.add(sighting["item_id"])
            frame_count += 1
            if duration is not None:
                progress = min(0.99, float(offset / duration))
            if progress_callback is not None:
                progress_callback(progress, frame_count, len(item_ids))

    if not frame_count:
        raise ValueError("The source has no video frames with usable presentation timestamps")
    if progress_callback is not None:
        progress_callback(1.0, frame_count, len(item_ids))
    return {"processed_frames": frame_count, "item_count": len(item_ids)}
