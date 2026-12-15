"""Prepare and explicitly apply the annotated Astra batch without running SAM.

python -m item_memory.astra_import --results PATH --data-root DATA --dry-run
python -m item_memory.astra_import --results PATH --data-root DATA --prepare
python -m item_memory.astra_import --results PATH --data-root DATA --apply

Dry-run is the default and reads the existing database without initializing it.
Preparation writes immutable native RGB crops, context JPEGs and embeddings under
DATA/imports/astra-2026-12-15. Apply uses that plan without loading any model and
commits all sightings in one transaction through CatalogStore.record_sighting.
"""

import argparse
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import sqlite3
import tempfile
from zoneinfo import ZoneInfo

from PIL import Image, ImageOps

from .catalog import CatalogStore, asset_path, utc_datetime


MODEL = "gpt-6.3-astra"
EMBEDDING_MODEL = "google/siglip2-base-patch16-224"
BATCH = "astra-2026-12-15"
EXPECTED_PHOTOS = 24
EXPECTED_OBSERVATIONS = 480
CATEGORIES = {"Electronics", "Keys & wallets", "Kitchen", "Clothing", "Tools", "Personal", "Furniture", "Other"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def digest_file(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_document(path):
    def reject(value):
        raise ValueError(f"Non-finite JSON value: {value}")

    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, f"Duplicate JSON key: {key}")
            result[key] = value
        return result

    content = path.read_bytes()
    return json.loads(content, parse_constant=reject, object_pairs_hook=unique), hashlib.sha256(content).hexdigest()


def within(root, relative):
    path = root / asset_path(relative)
    require(path.resolve().is_relative_to(root.resolve()), f"Path escapes its root: {relative}")
    return path


@contextmanager
def database(data_root, *, write=False):
    path = Path(data_root).resolve() / "catalog.sqlite3"
    connection = sqlite3.connect(path.as_uri() + ("?mode=rw" if write else "?mode=ro"), uri=True,
                                 timeout=30, isolation_level=None)
    connection.row_factory = sqlite3.Row
    try:
        connection.execute("PRAGMA foreign_keys=ON")
        connection.execute("BEGIN IMMEDIATE" if write else "BEGIN")
        yield connection
        connection.commit()
    except BaseException:
        connection.rollback()
        raise
    finally:
        connection.close()


def source_binding(connection, photo):
    source_id = photo["baseline_source_id"]
    row = connection.execute(
        """SELECT sources.id AS source_id, kind, status, recorded_at,
                  capture_id, original_path, original_sha256
           FROM sources JOIN photo_captures ON photo_captures.source_id = sources.id
           WHERE sources.id = ?""", (source_id,),
    ).fetchone()
    require(row is not None, f"No photo capture mapping for source {source_id}")
    require(row["kind"] == "live" and row["status"] == "complete", f"Source {source_id} is not a completed photo")
    require(row["capture_id"] in (photo["photo_id"], photo["photo_id"] + ".heic"),
            f"Capture ID/source mismatch for {photo['photo_id']}")
    return dict(row)


def validate_annotation(item):
    require(isinstance(item, dict), "Object must be a JSON object")
    identifier = item.get("object_id")
    require(isinstance(identifier, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}", identifier), "Invalid object ID")
    for name in ("label", "location_description", "appearance"):
        require(isinstance(item.get(name), str) and item[name].strip(), f"Missing object {name}")
    require(len(item["label"].strip()) <= 200, "Label is longer than the catalog limit")
    require(item.get("category") in CATEGORIES, "Invalid Astra category")
    require(item.get("confidence") in ("high", "medium", "low"), "Invalid qualitative confidence")
    require(type(item.get("occluded")) is bool, "occluded must be boolean")
    require(item.get("boundary_quality") == "coarse_visual_estimate", "Only coarse visual geometry is supported")
    require(isinstance(item.get("notes"), str), "Object notes must be text")
    box = item.get("bbox_xyxy_1000")
    require(isinstance(box, list) and len(box) == 4, "Expected four box coordinates")
    polygon = item.get("polygon_1000")
    require(isinstance(polygon, list), "Polygon must be an array")
    values = list(box)
    for point in polygon:
        require(isinstance(point, list) and len(point) == 2, "Invalid polygon vertex")
        values.extend(point)
    require(all(type(value) in (int, float) and 0 <= value <= 1000 and math.isfinite(value) for value in values),
            "Geometry must be finite and within 0..1000")
    require(box[0] < box[2] and box[1] < box[3], "Degenerate box")
    if polygon:
        vertices = polygon[:-1] if polygon[0] == polygon[-1] else polygon
        require(3 <= len(vertices) <= 24 and len({tuple(point) for point in vertices}) == len(vertices), "Degenerate polygon vertices")
        area = sum(start[0] * end[1] - end[0] * start[1] for start, end in zip(vertices, vertices[1:] + vertices[:1]))
        require(abs(area) > 1e-6, "Degenerate polygon area")
    else:
        require(bool(item["notes"].strip()), "An empty polygon needs an explanation")


def verify_file(path, expected_hash, expected_bytes=None):
    require(isinstance(expected_hash, str) and re.fullmatch(r"[a-f0-9]{64}", expected_hash), f"Invalid SHA-256 for {path.name}")
    if expected_bytes is not None:
        require(type(expected_bytes) is int and path.stat().st_size == expected_bytes, f"Byte count mismatch: {path}")
    require(digest_file(path) == expected_hash, f"SHA-256 mismatch: {path}")


def load_batch(results_path, data_root):
    results_path = Path(results_path).resolve()
    root = results_path.parent
    data_root = Path(data_root).resolve()
    results, results_hash = read_document(results_path)
    manifest, manifest_hash = read_document(root / "manifest.json")
    require(results.get("schema_version") == 1 and results.get("complete") is True, "Results must be a complete schema-version-1 review")
    require(results.get("model") == manifest.get("model") == MODEL, "Exact Astra model metadata is required")
    require(manifest.get("day") == "2026-12-15" and manifest.get("timezone") == "Asia/Singapore", "Wrong experiment day or timezone")
    require(results.get("manifest_sha256") == manifest_hash, "Combined results refer to a different manifest")
    require(not any(results.get(key) for key in ("errors", "missing_photo_ids", "invalid_photo_ids")), "Results contain missing or invalid photos")
    photos = manifest.get("photos")
    records = results.get("photos")
    require(isinstance(photos, list) and isinstance(records, list) and len(photos) == len(records) == EXPECTED_PHOTOS,
            f"Expected {EXPECTED_PHOTOS} photos")
    require(results.get("expected_photos") == results.get("completed_photos") == EXPECTED_PHOTOS, "Incorrect completed coverage")
    by_id = {record["photo_id"]: record for record in records}
    require(len(by_id) == EXPECTED_PHOTOS and set(by_id) == {photo["photo_id"] for photo in photos}, "Photo IDs differ from the manifest")
    require(len({photo["baseline_source_id"] for photo in photos}) == EXPECTED_PHOTOS, "Sources must be unique per photo")
    batch = {"batch": BATCH, "model": MODEL, "results_sha256": results_hash,
             "manifest_sha256": manifest_hash, "photos": []}
    with database(data_root) as connection:
        for index, photo in enumerate(photos):
            identifier = photo["photo_id"]
            require(isinstance(identifier, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,79}", identifier), "Unsafe photo ID")
            record = by_id[identifier]
            require(record.get("source") == photo and record.get("status") == "complete" and not record.get("errors"), f"Source association mismatch: {identifier}")
            require(record.get("batch") == ("A" if index < 12 else "B"), f"Wrong annotation batch: {identifier}")
            prediction_path = f"{'predictions' if index < 12 else 'batch-b/predictions'}/{identifier}.json"
            require(record.get("prediction_file") == prediction_path and record.get("manifest_index") == index,
                    f"Wrong prediction file/manifest index: {identifier}")
            primary_prediction, prediction_hash = read_document(within(root, prediction_path))
            prediction = record.get("prediction", {})
            require(primary_prediction == prediction and prediction_hash == record.get("prediction_sha256"),
                    f"Primary prediction differs from combined results: {identifier}")
            require(prediction.get("photo_id") == identifier and prediction.get("model") == MODEL, f"Wrong prediction identity/model: {identifier}")
            for dimension, name in (("width", "image_width"), ("height", "image_height")):
                require(type(photo.get(dimension)) is int and photo[dimension] > 0 and type(prediction.get(name)) is int
                        and prediction[name] == photo[dimension], f"Invalid dimensions: {identifier}")
            input_path = within(root, photo["image_path"])
            require(input_path.resolve().is_relative_to((root / "images").resolve()), "Expected input under images/")
            original_name = photo["original_filename"]
            require(Path(original_name).name == original_name, "Original filename must not contain directories")
            verify_file(input_path, photo["input_jpeg_sha256"], photo["input_jpeg_bytes"])
            verify_file(within(root, "originals/" + original_name), photo["original_sha256"], photo["original_bytes"])
            with Image.open(input_path) as image:
                require(image.format == "JPEG" and image.size == (photo["width"], photo["height"])
                        and image.getexif().get(274, 1) == 1, f"Input JPEG dimensions/orientation mismatch: {identifier}")
                image.verify()
            binding = source_binding(connection, photo)
            server_path = within(data_root, binding["original_path"])
            verify_file(server_path, binding["original_sha256"])
            with Image.open(server_path) as image:
                require(image.format == "JPEG" and ImageOps.exif_transpose(image).size == (photo["width"], photo["height"]),
                        f"Server JPEG dimensions mismatch: {identifier}")
            if binding["recorded_at"] is not None:
                observed_at = utc_datetime(binding["recorded_at"])
                provenance = "capture_time"
            else:
                require(photo.get("capture_time_basis") == "EXIF wall time assuming Asia/Singapore", "Missing supported EXIF time provenance")
                observed_at = datetime.strptime(photo["captured_local"], "%Y:%m:%d %H:%M:%S").replace(tzinfo=ZoneInfo("Asia/Singapore")).astimezone(timezone.utc)
                provenance = "exif_assumed_asia_singapore"
            objects = prediction.get("objects")
            require(isinstance(objects, list) and len(objects) <= 40 and record.get("observation_count") == len(objects), "Invalid object count")
            seen = set()
            entries = []
            prefix = f"imports/{BATCH}/{identifier}"
            for annotation in objects:
                validate_annotation(annotation)
                object_id = annotation["object_id"]
                require(object_id.casefold() not in seen, f"Duplicate object ID: {identifier}/{object_id}")
                seen.add(object_id.casefold())
                left, top, right, bottom = annotation["bbox_xyxy_1000"]
                pixels = [math.floor(left * photo["width"] / 1000), math.floor(top * photo["height"] / 1000),
                          math.ceil(right * photo["width"] / 1000), math.ceil(bottom * photo["height"] / 1000)]
                entries.append({"annotation": annotation, "pixel_box": pixels,
                                "bbox": [left / 1000, top / 1000, (right - left) / 1000, (bottom - top) / 1000],
                                "crop_path": f"{prefix}/object-{hashlib.sha256(object_id.encode()).hexdigest()}.png"})
            batch["photos"].append({"photo_id": identifier, "source": photo, "source_binding": binding,
                                     "observed_at": observed_at.isoformat(timespec="microseconds"),
                                     "timestamp_provenance": provenance, "frame_key": f"astra:{identifier}",
                                     "context_path": f"{prefix}/context.jpg", "objects": entries})
    total = sum(len(photo["objects"]) for photo in batch["photos"])
    require(total == EXPECTED_OBSERVATIONS and results.get("counts", {}).get("astra_observations_completed_photos") == total,
            f"Expected exactly {EXPECTED_OBSERVATIONS} Astra observations")
    return batch


def immutable_write(path, content):
    require(not path.is_symlink(), f"Refusing asset symlink: {path}")
    if path.exists():
        require(digest_file(path) == hashlib.sha256(content).hexdigest(), f"Existing import asset differs: {path}")
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
            stream.close()
            os.link(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def atomic_json(path, value):
    require(not path.is_symlink(), f"Refusing receipt symlink: {path}")
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False, encoding="utf-8") as stream:
        temporary = Path(stream.name)
        try:
            json.dump(value, stream, indent=2, allow_nan=False)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
            stream.close()
            temporary.replace(path)
        finally:
            temporary.unlink(missing_ok=True)


@contextmanager
def import_lock(data_root):
    directory = within(data_root, f"imports/{BATCH}")
    directory.mkdir(parents=True, exist_ok=True)
    lock_path = within(data_root, f"imports/{BATCH}/.lock")
    require(not lock_path.is_symlink(), "Refusing lock symlink")
    with lock_path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield directory


def normalized_embedding(values):
    require(isinstance(values, list) and values and all(type(value) in (int, float) and math.isfinite(value) for value in values),
            "Embedding must be a nonempty finite numeric vector")
    norm = math.hypot(*values)
    require(math.isfinite(norm) and norm > 0, "Embedding has zero or invalid norm")
    return [value / norm for value in values]


def validate_preparation(data_root, batch, prepared):
    require(prepared.get("input") == batch and prepared.get("embedding_model") == EMBEDDING_MODEL,
            "Prepared input differs; refusing to change an existing import")
    entries = prepared.get("objects")
    expected = [entry for photo in batch["photos"] for entry in photo["objects"]]
    require(isinstance(entries, list) and len(entries) == len(expected), "Prepared object coverage differs")
    dimension = None
    for photo in batch["photos"]:
        verify_file(within(data_root, photo["context_path"]), photo["source"]["input_jpeg_sha256"])
    for entry, definition in zip(entries, expected, strict=True):
        require(entry["crop_path"] == definition["crop_path"], "Prepared object identity differs")
        verify_file(within(data_root, entry["crop_path"]), entry["crop_sha256"])
        vector = normalized_embedding(entry["embedding"])
        if dimension is None:
            dimension = len(vector)
        require(len(vector) == dimension, "Inconsistent embedding dimensions")


def prepare(results_path, data_root, *, embedder=None, device="cuda"):
    data_root = Path(data_root).resolve()
    batch = load_batch(results_path, data_root)
    with import_lock(data_root) as directory:
        plan_path = directory / "prepared.json"
        if plan_path.exists():
            prepared, _ = read_document(plan_path)
            validate_preparation(data_root, batch, prepared)
            return prepared
        if embedder is None:
            from .vision import VisionEngine

            engine = VisionEngine(data_root, device=device, local_files_only=True)

            def embedder(crops):
                return [classification[2] for classification in engine._classify(crops)]

        prepared = {"input": batch, "embedding_model": EMBEDDING_MODEL, "objects": []}
        for photo in batch["photos"]:
            input_path = within(Path(results_path).resolve().parent, photo["source"]["image_path"])
            context_bytes = input_path.read_bytes()
            require(hashlib.sha256(context_bytes).hexdigest() == photo["source"]["input_jpeg_sha256"], "Input changed during preparation")
            immutable_write(within(data_root, photo["context_path"]), context_bytes)
            with Image.open(io.BytesIO(context_bytes)) as original:
                image = original.convert("RGB")
            embedding_crops = []
            crop_hashes = []
            for entry in photo["objects"]:
                crop = image.crop(entry["pixel_box"])
                content = io.BytesIO()
                crop.save(content, "PNG")
                immutable_write(within(data_root, entry["crop_path"]), content.getvalue())
                crop_hashes.append(hashlib.sha256(content.getvalue()).hexdigest())
                embedding_crops.append(ImageOps.pad(crop, (224, 224), color=(127, 127, 127)))
            vectors = embedder(embedding_crops) if embedding_crops else []
            require(len(vectors) == len(photo["objects"]), "Embedding count differs from Astra observations")
            for entry, crop_hash, vector in zip(photo["objects"], crop_hashes, vectors, strict=True):
                prepared["objects"].append({"crop_path": entry["crop_path"], "crop_sha256": crop_hash,
                                            "embedding": normalized_embedding(vector)})
        validate_preparation(data_root, batch, prepared)
        atomic_json(plan_path, prepared)
        return prepared


class _BatchStore(CatalogStore):
    """Reuse catalog methods inside one caller-owned transaction, without DDL."""

    def __init__(self, data_root, connection):
        self.data_root = data_root
        self.database = data_root / "catalog.sqlite3"
        self.connection = connection

    @contextmanager
    def _connect(self, *, write=False):
        yield self.connection


def apply(results_path, data_root):
    data_root = Path(data_root).resolve()
    batch = load_batch(results_path, data_root)
    with import_lock(data_root) as directory:
        prepared, prepared_hash = read_document(directory / "prepared.json")
        validate_preparation(data_root, batch, prepared)
        assets = {entry["crop_path"]: entry for entry in prepared["objects"]}
        receipt = {"batch": BATCH, "model": MODEL, "results_sha256": batch["results_sha256"],
                   "manifest_sha256": batch["manifest_sha256"], "prepared_sha256": prepared_hash,
                   "applied_at_utc": datetime.now(timezone.utc).isoformat(),
                   "native_pixel_masks": False, "confidence_calibrated": False, "observations": []}
        with database(data_root, write=True) as connection:
            store = _BatchStore(data_root, connection)
            for photo in batch["photos"]:
                require(source_binding(connection, photo["source"]) == photo["source_binding"], "Source mapping changed before apply")
            for photo in batch["photos"]:
                source_id = photo["source_binding"]["source_id"]
                for entry in photo["objects"]:
                    annotation = entry["annotation"]
                    detection = {"label": annotation["label"], "category": annotation["category"],
                                 "embedding": assets[entry["crop_path"]]["embedding"], "bbox": entry["bbox"],
                                 "crop_path": entry["crop_path"], "mask_path": None, "confidence": None}
                    sighting = store.record_sighting(
                        source_id, detection, observed_at=photo["observed_at"], context_path=photo["context_path"],
                        timestamp_provenance=photo["timestamp_provenance"], frame_key=photo["frame_key"],
                    )
                    receipt["observations"].append({
                        "photo_id": photo["photo_id"], "object_id": annotation["object_id"], "source_id": source_id,
                        "sighting_id": sighting["id"], "item_id": sighting["item_id"], "astra": annotation,
                        "observed_at": photo["observed_at"], "timestamp_provenance": photo["timestamp_provenance"],
                        "capture_time_basis": photo["source"]["capture_time_basis"], "timezone": "Asia/Singapore",
                        "source_binding": photo["source_binding"], "input_jpeg_sha256": photo["source"]["input_jpeg_sha256"],
                        "original_sha256": photo["source"]["original_sha256"], "native_pixel_box": entry["pixel_box"],
                        "crop_path": entry["crop_path"], "context_path": photo["context_path"], "mask_path": None,
                    })
        atomic_json(directory / "receipt.json", receipt)
        return receipt


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--results", type=Path, required=True)
    parser.add_argument("--data-root", type=Path, required=True)
    parser.add_argument("--device", default="cuda")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--dry-run", action="store_true")
    modes.add_argument("--prepare", action="store_true")
    modes.add_argument("--apply", action="store_true")
    args = parser.parse_args(argv)
    try:
        if args.apply:
            result = apply(args.results, args.data_root)
            print(json.dumps({"status": "applied", "observations": len(result["observations"]),
                              "receipt": str(args.data_root / "imports" / BATCH / "receipt.json")}))
        elif args.prepare:
            result = prepare(args.results, args.data_root, device=args.device)
            print(json.dumps({"status": "prepared_no_database_writes", "observations": len(result["objects"])}))
        else:
            batch = load_batch(args.results, args.data_root)
            print(json.dumps({"status": "validated_no_writes_no_models", "photos": len(batch["photos"]),
                              "observations": sum(len(photo["objects"]) for photo in batch["photos"]),
                              "sources": [{"photo_id": photo["photo_id"], "source_id": photo["source_binding"]["source_id"],
                                           "timestamp_provenance": photo["timestamp_provenance"]} for photo in batch["photos"]]}))
    except (ValueError, OSError, KeyError, TypeError, sqlite3.Error) as error:
        parser.exit(2, f"Import refused: {error}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
