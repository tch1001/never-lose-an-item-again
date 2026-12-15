"""Persistent sources, visual item identities, and their evidence."""

import json
import math
import re
import sqlite3
import uuid
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path, PurePosixPath
from urllib.parse import quote


_UNSET = object()
_MIN_SIMILARITY = 0.975
_MIN_MARGIN = 0.035
_RECENT_WINDOW = timedelta(seconds=8)
_MIN_OVERLAP = 0.5
_MIN_OVERLAP_MARGIN = 0.15
_SOURCE_STATUSES = {"queued", "processing", "complete", "failed"}

_SCHEMA = """
BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS sources (
    id TEXT PRIMARY KEY,
    filename TEXT NOT NULL,
    kind TEXT NOT NULL,
    source_path TEXT UNIQUE,
    recorded_at TEXT,
    created_at TEXT NOT NULL,
    status TEXT NOT NULL,
    progress REAL NOT NULL DEFAULT 0 CHECK (progress BETWEEN 0 AND 1),
    error TEXT,
    processed_frames INTEGER NOT NULL DEFAULT 0,
    item_count INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS sources_work ON sources(kind, status, created_at);
CREATE TABLE IF NOT EXISTS photo_captures (
    capture_id TEXT PRIMARY KEY,
    source_id TEXT UNIQUE REFERENCES sources(id),
    original_path TEXT UNIQUE,
    original_sha256 TEXT,
    preview_path TEXT UNIQUE
);
CREATE TABLE IF NOT EXISTS items (
    id TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    suggested_name TEXT NOT NULL,
    category TEXT NOT NULL,
    reviewed INTEGER NOT NULL DEFAULT 0,
    match_label TEXT NOT NULL,
    embedding TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS items_match ON items(match_label);
CREATE TABLE IF NOT EXISTS sightings (
    id TEXT PRIMARY KEY,
    item_id TEXT NOT NULL REFERENCES items(id),
    source_id TEXT NOT NULL REFERENCES sources(id),
    frame_key TEXT NOT NULL,
    observed_at TEXT NOT NULL,
    timestamp_provenance TEXT NOT NULL,
    video_time_seconds REAL,
    crop_path TEXT,
    context_path TEXT,
    mask_path TEXT,
    bbox TEXT NOT NULL,
    confidence REAL,
    UNIQUE (source_id, crop_path)
);
CREATE INDEX IF NOT EXISTS sightings_item_time ON sightings(item_id, observed_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS sightings_frame ON sightings(source_id, frame_key, item_id);
CREATE INDEX IF NOT EXISTS sightings_source_item_time ON sightings(source_id, item_id, observed_at DESC, id DESC);
CREATE INDEX IF NOT EXISTS sightings_crop ON sightings(crop_path);
CREATE INDEX IF NOT EXISTS sightings_context ON sightings(context_path);
CREATE INDEX IF NOT EXISTS sightings_mask ON sightings(mask_path);
COMMIT;
"""

_ITEM_QUERY = """
SELECT items.id, name, suggested_name, category, reviewed,
       MIN(observed_at) AS first_seen, MAX(observed_at) AS last_seen,
       COUNT(*) AS sighting_count,
       (SELECT timestamp_provenance FROM sightings AS latest WHERE latest.item_id = items.id
        ORDER BY observed_at DESC, id DESC LIMIT 1) AS timestamp_provenance,
       (SELECT crop_path FROM sightings AS evidence WHERE evidence.item_id = items.id
        AND evidence.crop_path IS NOT NULL ORDER BY observed_at DESC, id DESC LIMIT 1) AS crop_path
FROM items JOIN sightings ON sightings.item_id = items.id
"""
_SIGHTING_QUERY = """
SELECT sightings.*, sources.source_path FROM sightings
JOIN sources ON sources.id = sightings.source_id
"""


def utc_datetime(value: datetime | str) -> datetime:
    if isinstance(value, str):
        value = datetime.fromisoformat(value)
    if not isinstance(value, datetime) or value.utcoffset() is None:
        raise ValueError("Timestamp must include a timezone")
    return value.astimezone(timezone.utc)


def _timestamp(value: datetime | str) -> str:
    return utc_datetime(value).isoformat(timespec="microseconds")


def asset_path(value: str | Path | None) -> str | None:
    if value is None:
        return None
    raw = str(value)
    path = PurePosixPath(raw)
    if (not raw or path.is_absolute() or "\\" in raw or any(ord(char) < 32 for char in raw)
            or any(part in {"", ".", ".."} for part in raw.split("/"))):
        raise ValueError("Asset path must be relative to the data directory")
    return path.as_posix()


def _media_url(path: str | None) -> str | None:
    return f"/media/{quote(path)}" if path is not None else None


def validate_capture_id(value: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", value) or ".." in value:
        raise ValueError("Capture ID must be a safe filename token of 1 to 128 characters")
    return value


def _photo_capture(row: sqlite3.Row) -> dict:
    return {"capture_id": row["capture_id"], "source_id": row["source_id"],
            "preview_url": _media_url(row["preview_path"])}


def _source(row: sqlite3.Row) -> dict:
    result = {key: row[key] for key in (
        "id", "filename", "status", "progress", "error", "created_at",
        "processed_frames", "item_count", "recorded_at",
    )}
    result["timestamp_provenance"] = (
        ("capture_time" if row["recorded_at"] else "phone_receipt") if row["kind"] == "live"
        else "recorded_at" if row["recorded_at"] else "import_time"
    )
    return result


def _item(row: sqlite3.Row) -> dict:
    result = dict(row)
    result["reviewed"] = bool(result["reviewed"])
    result["thumbnail_url"] = _media_url(result.pop("crop_path"))
    return result


def _sighting(row: sqlite3.Row) -> dict:
    result = {key: row[key] for key in (
        "id", "item_id", "source_id", "observed_at", "video_time_seconds", "confidence", "timestamp_provenance",
    )}
    result["bbox"] = json.loads(row["bbox"])
    result["thumbnail_url"] = _media_url(row["crop_path"])
    result["context_url"] = _media_url(row["context_path"])
    result["mask_url"] = _media_url(row["mask_path"])
    result["video_url"] = _media_url(row["source_path"])
    return result


def _normalize_embedding(values: list[float]) -> list[float]:
    vector = [float(value) for value in values]
    norm = math.hypot(*vector)
    if not math.isfinite(norm):
        raise ValueError("Embedding must contain finite numbers")
    return [value / norm for value in vector] if norm else []


def _iou(bbox: list[float], previous: list[float]) -> float:
    x, y, width, height = bbox
    prev_x, prev_y, prev_width, prev_height = previous
    overlap_width = max(0, min(x + width, prev_x + prev_width) - max(x, prev_x))
    overlap_height = max(0, min(y + height, prev_y + prev_height) - max(y, prev_y))
    intersection = overlap_width * overlap_height
    return intersection / (width * height + prev_width * prev_height - intersection)


class CatalogStore:
    def __init__(self, data_root: Path):
        self.data_root = Path(data_root).resolve()
        self.data_root.mkdir(parents=True, exist_ok=True)
        self.database = self.data_root / "catalog.sqlite3"
        with self._connect(write=None) as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.executescript(_SCHEMA)

    @contextmanager
    def _connect(self, *, write: bool | None = False):
        db = sqlite3.connect(self.database, timeout=10, isolation_level=None)
        db.row_factory = sqlite3.Row
        try:
            db.execute("PRAGMA foreign_keys=ON")
            if write is not None:
                db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
            yield db
            db.commit()
        except BaseException:
            db.rollback()
            raise
        finally:
            db.close()

    def create_source(
        self, filename: str, *, source_id: str | None = None, source_path: str | None = None,
        recorded_at: datetime | str | None = None, kind: str = "video", status: str = "queued",
        client_capture_id: str | None = None, original_path: str | None = None, original_sha256: str | None = None,
    ) -> dict:
        if kind not in {"video", "live"} or status not in _SOURCE_STATUSES:
            raise ValueError("Invalid source kind or status")
        source_id = source_id or uuid.uuid4().hex
        if client_capture_id is not None:
            validate_capture_id(client_capture_id)
            if kind != "live" or original_path is None or original_sha256 is None:
                raise ValueError("A photo capture requires a live source and stored original")
        with self._connect(write=True) as db:
            row = db.execute(
                """INSERT INTO sources (id, filename, kind, source_path, recorded_at, created_at, status)
                   VALUES (?, ?, ?, ?, ?, ?, ?) RETURNING *""",
                (source_id, filename, kind, asset_path(source_path),
                 _timestamp(recorded_at) if recorded_at is not None else None,
                 _timestamp(datetime.now(timezone.utc)), status),
            ).fetchone()
            if client_capture_id is not None:
                linked = db.execute(
                    """INSERT INTO photo_captures (capture_id, source_id, original_path, original_sha256)
                       VALUES (?, ?, ?, ?) ON CONFLICT(capture_id) DO UPDATE SET
                       source_id = excluded.source_id, original_path = excluded.original_path,
                       original_sha256 = excluded.original_sha256 WHERE photo_captures.source_id IS NULL""",
                    (client_capture_id, source_id, asset_path(original_path), original_sha256),
                )
                if not linked.rowcount:
                    raise ValueError("Capture ID is already linked to an original")
            return _source(row)

    def get_source(self, source_id: str) -> dict | None:
        with self._connect() as db:
            row = db.execute(
                """SELECT sources.*, capture_id, preview_path, original_path FROM sources
                   LEFT JOIN photo_captures ON sources.id = photo_captures.source_id WHERE sources.id = ?""",
                (source_id,),
            ).fetchone()
            if row is None:
                return None
            preview = _media_url(row["preview_path"])
            if preview is None and row["original_path"] is not None:
                preview = _media_url(row["original_path"]) + "?thumbnail=true"
            return {**_source(row), "client_capture_id": row["capture_id"], "preview_url": preview}

    def get_photo_capture(self, capture_id: str) -> dict | None:
        with self._connect() as db:
            row = db.execute("SELECT * FROM photo_captures WHERE capture_id = ?", (capture_id,)).fetchone()
            return _photo_capture(row) if row else None

    def find_photo_source(self, capture_id: str, original_sha256: str) -> str | None:
        with self._connect() as db:
            row = db.execute("SELECT * FROM photo_captures WHERE capture_id = ?", (capture_id,)).fetchone()
            if row is None or row["source_id"] is None:
                return None
            if row["original_sha256"] != original_sha256:
                raise ValueError("Capture ID is already linked to different JPEG bytes")
            return row["source_id"]

    def save_photo_preview(self, capture_id: str, path: str) -> dict:
        validate_capture_id(capture_id)
        with self._connect(write=True) as db:
            row = db.execute(
                """INSERT INTO photo_captures (capture_id, preview_path) VALUES (?, ?)
                   ON CONFLICT(capture_id) DO UPDATE SET preview_path = excluded.preview_path RETURNING *""",
                (capture_id, asset_path(path)),
            ).fetchone()
            return _photo_capture(row)

    def list_sources(self) -> list[dict]:
        with self._connect() as db:
            return [_source(row) for row in db.execute("SELECT * FROM sources ORDER BY created_at DESC, id DESC")]

    def update_source(
        self, source_id: str, *, status=_UNSET, progress=_UNSET, error=_UNSET,
        processed_frames=_UNSET, item_count=_UNSET, recorded_at=_UNSET,
    ) -> dict:
        if status is not _UNSET and status not in _SOURCE_STATUSES:
            raise ValueError("Invalid source status")
        if progress is not _UNSET and not 0 <= progress <= 1:
            raise ValueError("Progress must be between 0 and 1")
        for count in (processed_frames, item_count):
            if count is not _UNSET and (type(count) is not int or count < 0):
                raise ValueError("Source counts must be nonnegative integers")
        if recorded_at is not _UNSET and recorded_at is not None:
            recorded_at = _timestamp(recorded_at)
        fields = {
            "status": status, "progress": progress, "error": error, "processed_frames": processed_frames,
            "item_count": item_count, "recorded_at": recorded_at,
        }
        with self._connect(write=True) as db:
            self._update(db, "sources", source_id, fields)
            return _source(db.execute("SELECT * FROM sources WHERE id = ?", (source_id,)).fetchone())

    @staticmethod
    def _update(db: sqlite3.Connection, table: str, row_id: str, fields: dict) -> None:
        values = {key: value for key, value in fields.items() if value is not _UNSET}
        if not values:
            if db.execute(f"SELECT 1 FROM {table} WHERE id = ?", (row_id,)).fetchone() is None:
                raise KeyError(row_id)
            return
        assignments = ", ".join(f"{key} = ?" for key in values)
        if not db.execute(f"UPDATE {table} SET {assignments} WHERE id = ?", (*values.values(), row_id)).rowcount:
            raise KeyError(row_id)

    def recover_interrupted_sources(self) -> None:
        with self._connect(write=True) as db:
            db.execute(
                """UPDATE sources SET status = 'queued', progress = 0, error = NULL
                   WHERE status = 'processing' AND id IN
                   (SELECT source_id FROM photo_captures WHERE original_path IS NOT NULL)""",
            )
            db.execute(
                """UPDATE sources SET status = 'failed', error = ?
                   WHERE status = 'processing' OR (kind = 'live' AND status = 'queued'
                   AND NOT EXISTS (SELECT 1 FROM photo_captures WHERE source_id = sources.id
                                   AND original_path IS NOT NULL))""",
                ("Processing was interrupted by a server restart.",),
            )

    def claim_photo(self) -> tuple[dict, str, str] | None:
        with self._connect(write=True) as db:
            row = db.execute(
                """UPDATE sources SET status = 'processing', error = NULL
                   WHERE id = (SELECT sources.id FROM sources JOIN photo_captures
                       ON photo_captures.source_id = sources.id
                       WHERE sources.kind = 'live' AND sources.status = 'queued'
                       AND photo_captures.original_path IS NOT NULL
                       ORDER BY sources.created_at, sources.id LIMIT 1)
                   RETURNING *""",
            ).fetchone()
            if row is None:
                return None
            capture = db.execute("SELECT original_path, original_sha256 FROM photo_captures WHERE source_id = ?",
                                 (row["id"],)).fetchone()
            return _source(row), capture["original_path"], capture["original_sha256"]

    def retry_photo(self, source_id: str) -> dict:
        with self._connect(write=True) as db:
            row = db.execute("SELECT * FROM sources WHERE id = ?", (source_id,)).fetchone()
            if row is None:
                raise KeyError(source_id)
            capture = db.execute("SELECT original_path FROM photo_captures WHERE source_id = ?", (source_id,)).fetchone()
            if row["kind"] != "live" or capture is None or not capture["original_path"]:
                raise ValueError("Only uploaded camera photos support processing retry.")
            if row["status"] == "complete":
                raise ValueError("This photo is already processed. Its catalog items have not been changed.")
            if row["status"] == "failed":
                db.execute("""UPDATE sources SET status = 'queued', progress = 0, error = NULL
                              WHERE id = ?""", (source_id,))
            return _source(db.execute("SELECT * FROM sources WHERE id = ?", (source_id,)).fetchone())

    def complete_photo(self, source_id: str, detections: list[dict], *, observed_at,
                       context_path: str, timestamp_provenance: str, frame_key: str,
                       cancel_check=None) -> None:
        with self._connect(write=True) as db:
            row = db.execute("SELECT status FROM sources WHERE id = ?", (source_id,)).fetchone()
            if row is None or row["status"] != "processing":
                raise ValueError("Photo is no longer being processed")
            transaction = _TransactionCatalogStore(self, db)
            for detection in detections:
                if cancel_check is not None:
                    cancel_check()
                transaction.record_sighting(source_id, detection, observed_at=observed_at,
                                            context_path=context_path, timestamp_provenance=timestamp_provenance,
                                            frame_key=frame_key)
            if cancel_check is not None:
                cancel_check()
            self._refresh_source_count(db, source_id)
            db.execute("""UPDATE sources SET status = 'complete', progress = 1, error = NULL,
                          processed_frames = 1 WHERE id = ?""", (source_id,))

    def claim_video(self) -> tuple[dict, str] | None:
        with self._connect(write=True) as db:
            row = db.execute(
                """UPDATE sources SET status = 'processing'
                   WHERE id = (SELECT id FROM sources WHERE kind = 'video' AND status = 'queued'
                               AND source_path IS NOT NULL ORDER BY created_at, id LIMIT 1)
                   RETURNING *"""
            ).fetchone()
            return (_source(row), row["source_path"]) if row else None

    def has_media(self, path: str) -> bool:
        with self._connect() as db:
            if path.startswith(".photo-previews/"):
                return db.execute("SELECT 1 FROM photo_captures WHERE preview_path = ?", (path,)).fetchone() is not None
            return bool(db.execute(
                """SELECT EXISTS (SELECT 1 FROM sources WHERE kind = 'video' AND source_path = ?)
                       OR EXISTS (SELECT 1 FROM sightings WHERE crop_path = ? OR context_path = ? OR mask_path = ?)
                       OR EXISTS (SELECT 1 FROM photo_captures WHERE preview_path = ? OR original_path = ?)""",
                (path, path, path, path, path, path),
            ).fetchone()[0])

    def list_items(self, q: str | None = None, category: str | None = None, reviewed: bool | None = None) -> dict:
        filters = []
        args = []
        if q and q.strip():
            cleaned = q.strip().casefold()
            filters.append("(instr(casefold(name), ?) OR instr(casefold(suggested_name), ?) OR instr(casefold(category), ?))")
            args.extend((cleaned, cleaned, cleaned))
        if category is not None:
            filters.append("category = ?")
            args.append(category)
        if reviewed is not None:
            filters.append("reviewed = ?")
            args.append(reviewed)
        where = (" WHERE " + " AND ".join(filters)) if filters else ""
        with self._connect() as db:
            db.create_function("casefold", 1, str.casefold, deterministic=True)
            rows = db.execute(_ITEM_QUERY + where + " GROUP BY items.id ORDER BY last_seen DESC, items.id", args)
            items = [_item(row) for row in rows]
            categories = [row[0] for row in db.execute("SELECT DISTINCT category FROM items ORDER BY casefold(category), category")]
            return {"items": items, "categories": categories, "total": len(items)}

    def list_source_items(self, source_id: str) -> dict | None:
        with self._connect() as db:
            if db.execute("SELECT 1 FROM sources WHERE id = ?", (source_id,)).fetchone() is None:
                return None
            rows = db.execute(
                _ITEM_QUERY + """ WHERE items.id IN (SELECT item_id FROM sightings WHERE source_id = ?)
                    GROUP BY items.id ORDER BY last_seen DESC, items.id""",
                (source_id,),
            )
            items = [_item(row) for row in rows]
            categories = sorted({item["category"] for item in items}, key=lambda value: (value.casefold(), value))
            return {"items": items, "categories": categories, "total": len(items)}

    @staticmethod
    def _get_item(db: sqlite3.Connection, item_id: str) -> dict | None:
        row = db.execute(_ITEM_QUERY + " WHERE items.id = ? GROUP BY items.id", (item_id,)).fetchone()
        return _item(row) if row else None

    def get_item(self, item_id: str) -> dict | None:
        with self._connect() as db:
            item = self._get_item(db, item_id)
            if item is None:
                return None
            rows = db.execute(
                _SIGHTING_QUERY + " WHERE item_id = ? ORDER BY observed_at DESC, sightings.id DESC", (item_id,),
            )
            return {"item": item, "sightings": [_sighting(row) for row in rows]}

    def edit_item(self, item_id: str, *, name=_UNSET, category=_UNSET, reviewed=_UNSET) -> dict:
        fields = {"name": name, "category": category, "reviewed": reviewed}
        for field in ("name", "category"):
            if fields[field] is not _UNSET:
                value = fields[field]
                if not isinstance(value, str) or not value.strip() or len(value.strip()) > 200:
                    raise ValueError(f"{field.capitalize()} must contain 1 to 200 characters")
                fields[field] = value.strip()
        if reviewed is not _UNSET and type(reviewed) is not bool:
            raise ValueError("Reviewed must be a boolean")
        with self._connect(write=True) as db:
            self._update(db, "items", item_id, fields)
            return self._get_item(db, item_id)

    def merge_items(self, item_id: str, target_item_id: str) -> dict:
        if item_id == target_item_id:
            raise ValueError("Choose a different item as the merge target")
        with self._connect(write=True) as db:
            for identity in (item_id, target_item_id):
                if db.execute("SELECT 1 FROM items WHERE id = ?", (identity,)).fetchone() is None:
                    raise KeyError(identity)
            source_ids = db.execute("SELECT DISTINCT source_id FROM sightings WHERE item_id = ?", (item_id,)).fetchall()
            db.execute("UPDATE sightings SET item_id = ? WHERE item_id = ?", (target_item_id, item_id))
            db.execute("DELETE FROM items WHERE id = ?", (item_id,))
            for (source_id,) in source_ids:
                self._refresh_source_count(db, source_id)
            return self._get_item(db, target_item_id)

    @staticmethod
    def _refresh_source_count(db: sqlite3.Connection, source_id: str) -> None:
        db.execute(
            """UPDATE sources SET item_count = (SELECT COUNT(DISTINCT item_id) FROM sightings WHERE source_id = ?)
               WHERE id = ?""", (source_id, source_id),
        )

    @staticmethod
    def _match_item(db: sqlite3.Connection, label: str, embedding: list[float], bbox: list[float],
                    source_id: str, frame_key: str, observed_at: datetime) -> str | None:
        if not embedding:
            return None
        earliest = datetime.min.replace(tzinfo=timezone.utc)
        recent_since = observed_at - min(_RECENT_WINDOW, observed_at - earliest)
        rows = db.execute(
            """SELECT items.id, embedding,
                      (SELECT bbox FROM sightings WHERE source_id = ? AND item_id = items.id
                       AND observed_at BETWEEN ? AND ? ORDER BY observed_at DESC, id DESC LIMIT 1) AS recent_bbox
               FROM items WHERE match_label = ? AND NOT EXISTS (
                   SELECT 1 FROM sightings WHERE source_id = ? AND frame_key = ? AND item_id = items.id
               )""",
            (source_id, _timestamp(recent_since), _timestamp(observed_at), label, source_id, frame_key),
        )
        candidates = []
        for row in rows:
            anchor = json.loads(row["embedding"])
            if len(anchor) == len(embedding):
                similarity = math.fsum(left * right for left, right in zip(embedding, anchor))
                if similarity >= _MIN_SIMILARITY - _MIN_MARGIN:
                    previous = row["recent_bbox"]
                    overlap = _iou(bbox, json.loads(previous)) if previous is not None else None
                    candidates.append((similarity, row["id"], overlap))
        candidates.sort(reverse=True)
        if not candidates or candidates[0][0] < _MIN_SIMILARITY:
            return None
        score, item_id, overlap = candidates[0]
        visually_distinct = len(candidates) == 1 or score - candidates[1][0] >= _MIN_MARGIN
        if visually_distinct and (overlap is None or overlap >= _MIN_OVERLAP):
            return item_id
        spatial = sorted(
            ((overlap, item_id) for score, item_id, overlap in candidates if score >= _MIN_SIMILARITY and overlap is not None),
            reverse=True,
        )
        if spatial and spatial[0][0] >= _MIN_OVERLAP:
            if len(spatial) == 1 or spatial[0][0] - spatial[1][0] >= _MIN_OVERLAP_MARGIN:
                return spatial[0][1]
        return None

    def record_sighting(
        self, source_id: str, detection: dict, *, observed_at: datetime | str | None = None,
        video_time_seconds: float | None = None, context_path: str | Path | None = None,
        timestamp_provenance: str | None = None, frame_key: str | None = None,
    ) -> dict:
        bbox = [float(value) for value in detection["bbox"]]
        if (len(bbox) != 4 or not all(0 <= value <= 1 for value in bbox) or min(bbox[2:]) <= 0
                or bbox[0] + bbox[2] > 1.000001 or bbox[1] + bbox[3] > 1.000001):
            raise ValueError("Bounding box must be normalized [x, y, width, height]")
        if video_time_seconds is not None:
            video_time_seconds = float(video_time_seconds)
            if not math.isfinite(video_time_seconds) or video_time_seconds < 0:
                raise ValueError("Video offset must be a finite nonnegative number")
        confidence = detection.get("confidence")
        if confidence is not None:
            confidence = float(confidence)
            if not math.isfinite(confidence):
                raise ValueError("Confidence must be finite")
        label = detection["label"].strip()
        category = detection["category"].strip()
        embedding = _normalize_embedding(detection["embedding"])
        crop = asset_path(detection.get("crop_path"))
        context = asset_path(context_path)
        mask = asset_path(detection.get("mask_path"))
        with self._connect(write=True) as db:
            source = db.execute("SELECT * FROM sources WHERE id = ?", (source_id,)).fetchone()
            if source is None:
                raise KeyError(source_id)
            if crop is not None:
                previous = db.execute(_SIGHTING_QUERY + " WHERE source_id = ? AND crop_path = ?", (source_id, crop)).fetchone()
                if previous is not None:
                    return _sighting(previous)
            if observed_at is None:
                start = utc_datetime(source["recorded_at"] or source["created_at"])
                observed_at = start + timedelta(seconds=video_time_seconds or 0)
            observed_at = utc_datetime(observed_at)
            observed = _timestamp(observed_at)
            provenance = timestamp_provenance or _source(source)["timestamp_provenance"]
            if frame_key is None:
                frame_key = str(video_time_seconds) if video_time_seconds is not None else context or observed
            match_label = label.casefold()
            item_id = self._match_item(db, match_label, embedding, bbox, source_id, frame_key, observed_at)
            if item_id is None:
                item_id = uuid.uuid4().hex
                db.execute(
                    """INSERT INTO items (id, name, suggested_name, category, match_label, embedding)
                       VALUES (?, ?, ?, ?, ?, ?)""",
                    (item_id, label or "Unidentified item", label or "Unidentified item", category or "Other",
                     match_label, json.dumps(embedding)),
                )
            sighting_id = uuid.uuid4().hex
            db.execute(
                """INSERT INTO sightings (id, item_id, source_id, frame_key, observed_at, timestamp_provenance,
                                          video_time_seconds, crop_path, context_path, mask_path, bbox, confidence)
                   VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)""",
                (sighting_id, item_id, source_id, frame_key, observed, provenance,
                 video_time_seconds, crop, context, mask, json.dumps(bbox), confidence),
            )
            self._refresh_source_count(db, source_id)
            row = db.execute(_SIGHTING_QUERY + " WHERE sightings.id = ?", (sighting_id,)).fetchone()
            return _sighting(row)


class _TransactionCatalogStore(CatalogStore):
    def __init__(self, store: CatalogStore, connection: sqlite3.Connection):
        self.data_root = store.data_root
        self.database = store.database
        self.connection = connection

    @contextmanager
    def _connect(self, *, write=False):
        yield self.connection
