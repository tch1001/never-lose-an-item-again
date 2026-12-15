"""Local automatic segmentation and visual features for the item catalog."""

import math
from dataclasses import dataclass
from functools import cached_property
from hashlib import sha256
from pathlib import Path
from tempfile import NamedTemporaryFile

import numpy as np
from PIL import Image, ImageOps


SAM_MODEL = "facebook/sam2.1-hiera-small"
SIGLIP_MODEL = "google/siglip2-base-patch16-224"
DEFAULT_CACHE = Path(__file__).resolve().parents[2] / "models" / "cache"
NEUTRAL = (127, 127, 127)
_MIN_NATIVE_CROP_SHORT_EDGE = 32
_MIN_ITEM_SCORE = 0.30

LABEL_GROUPS = {
    "Electronics": (
        "phone", "tablet", "laptop", "computer monitor", "keyboard", "computer mouse",
        "remote control", "headphones", "earbuds case", "charger", "power bank",
        "cable", "camera", "game controller", "speaker",
    ),
    "Keys & wallets": ("keys", "key case", "wallet", "card holder", "coin purse"),
    "Kitchen": (
        "mug", "drinking glass", "water bottle", "bowl", "plate", "cutlery",
        "saucepan", "frying pan", "kettle", "cutting board", "food container",
    ),
    "Clothing": (
        "shirt", "jacket", "trousers", "hat", "pair of shoes", "sock",
        "scarf", "glove", "belt",
    ),
    "Tools": (
        "hammer", "screwdriver", "pliers", "wrench", "tape measure",
        "scissors", "flashlight", "drill",
    ),
    "Personal": (
        "eyeglasses", "sunglasses", "watch", "backpack", "handbag", "umbrella",
        "comb", "toothbrush", "tissue box", "towel",
    ),
    "Furniture": (
        "chair", "table", "sofa", "desk", "lamp", "shelf", "cabinet",
        "stool", "pillow",
    ),
    "Other": (
        "book", "notebook", "pen", "pencil", "storage box", "toy",
        "plant pot", "basket", "ball", "picture frame",
    ),
}
ITEM_LABELS = tuple(
    (label, category) for category, labels in LABEL_GROUPS.items() for label in labels
)
BACKGROUND = ("a bare wall", "a floor surface", "a ceiling", "an area of shadow")


def _model_snapshot(model_id: str, cache_dir: Path, *, local_files_only: bool) -> str:
    from huggingface_hub import snapshot_download

    return snapshot_download(
        repo_id=model_id,
        cache_dir=str(cache_dir),
        allow_patterns=["*.json", "*.safetensors", "*.model", "*.txt"],
        local_files_only=local_files_only,
        token=False,
    )


def prepare_models(cache_dir: Path = DEFAULT_CACHE) -> None:
    """Download public safetensors and processor files without allocating GPU memory."""
    for model_id in (SAM_MODEL, SIGLIP_MODEL):
        _model_snapshot(model_id, cache_dir, local_files_only=False)


@dataclass
class _Proposal:
    mask: Image.Image
    box: tuple[int, int, int, int]
    area: int
    score: float


def _mask_overlap(a: _Proposal, b: _Proposal) -> float:
    left = max(a.box[0], b.box[0])
    top = max(a.box[1], b.box[1])
    right = min(a.box[2], b.box[2])
    bottom = min(a.box[3], b.box[3])
    if right <= left or bottom <= top:
        return 0.0
    overlap_box = (left, top, right, bottom)
    intersection = np.count_nonzero(
        np.asarray(a.mask.crop(overlap_box)) & np.asarray(b.mask.crop(overlap_box))
    )
    return intersection / (a.area + b.area - intersection)


def _select_proposals(
    result: dict, size: tuple[int, int], native_size: tuple[int, int], limit: int
) -> list[_Proposal]:
    """Require a 32-pixel short edge in the source image before model crop resizing."""
    width, height = size
    frame_area = width * height
    ranked = sorted(
        zip(result["masks"], map(float, result["scores"]), strict=True),
        key=lambda pair: pair[1],
        reverse=True,
    )
    proposals: list[_Proposal] = []
    for raw_mask, score in ranked:
        if not math.isfinite(score):
            continue
        foreground = np.asarray(raw_mask, dtype=bool)
        if foreground.shape != (height, width):
            raise ValueError("SAM2 mask dimensions do not match the inference image")
        area = np.count_nonzero(foreground)
        if not max(64, frame_area * 0.001) <= area <= frame_area * 0.65:
            continue
        mask = Image.fromarray(foreground.astype(np.uint8) * 255)
        box = mask.getbbox()
        left, top, right, bottom = box
        box_width, box_height = right - left, bottom - top
        if box_width * box_height >= frame_area * 0.85:
            continue
        if min(box_width, box_height) < _MIN_NATIVE_CROP_SHORT_EDGE:
            native_box = box if size == native_size else mask.resize(
                native_size, Image.Resampling.NEAREST
            ).getbbox()
            left, top, right, bottom = native_box
            if min(right - left, bottom - top) < _MIN_NATIVE_CROP_SHORT_EDGE:
                continue
        candidate = _Proposal(mask, box, area, min(1.0, max(0.0, score)))
        if any(_mask_overlap(candidate, chosen) >= 0.75 for chosen in proposals):
            continue
        proposals.append(candidate)
        if len(proposals) == limit:
            break
    return proposals


def _pooled_features(result):
    """Read pooled features from both tensor and structured model outputs."""
    return getattr(result, "pooler_output", result).float()


def _save_image(image: Image.Image, path: Path, image_format: str, **options) -> None:
    with NamedTemporaryFile(dir=path.parent, prefix=".", suffix=".tmp", delete=False) as file:
        temporary_path = Path(file.name)
        try:
            image.save(file, format=image_format, **options)
            file.close()
            temporary_path.replace(path)
        finally:
            temporary_path.unlink(missing_ok=True)


class VisionEngine:
    """A reusable engine for the serialized worker. Models load on first use."""

    def __init__(
        self,
        data_root: Path,
        *,
        cache_dir: Path = DEFAULT_CACHE,
        device: str = "cuda",
        max_candidates: int = 20,
        local_files_only: bool = True,
    ) -> None:
        if not 1 <= max_candidates <= 20:
            raise ValueError("max_candidates must be between 1 and 20")
        self.data_root = Path(data_root).resolve()
        self.cache_dir = Path(cache_dir)
        self.device = device
        self.max_candidates = max_candidates
        self.local_files_only = local_files_only

    @cached_property
    def _torch(self):
        import torch

        if torch.device(self.device).type == "cuda" and not torch.cuda.is_available():
            raise RuntimeError("CUDA is unavailable. Use a GPU-enabled worker for item inference.")
        return torch

    def _model_path(self, model_id: str) -> str:
        return _model_snapshot(model_id, self.cache_dir, local_files_only=self.local_files_only)

    @cached_property
    def _segmenter(self):
        device = self._torch.device(self.device)
        from transformers import AutoImageProcessor, AutoModelForMaskGeneration, pipeline

        path = self._model_path(SAM_MODEL)
        processor = AutoImageProcessor.from_pretrained(
            path, use_fast=True, local_files_only=True, trust_remote_code=False
        )
        model = AutoModelForMaskGeneration.from_pretrained(
            path, use_safetensors=True, local_files_only=True, trust_remote_code=False
        ).eval()
        return pipeline("mask-generation", model=model, image_processor=processor, device=device)

    @cached_property
    def _classifier(self):
        torch = self._torch
        from transformers import AutoModel, AutoProcessor

        path = self._model_path(SIGLIP_MODEL)
        model = AutoModel.from_pretrained(
            path, use_safetensors=True, local_files_only=True, trust_remote_code=False
        )
        model = model.to(self.device).eval()
        processor = AutoProcessor.from_pretrained(path, local_files_only=True, trust_remote_code=False)
        prompts = [f"this is a photo of the {label}." for label, _ in ITEM_LABELS]
        prompts.extend(f"this is a photo of {label}." for label in BACKGROUND)
        text = processor(
            text=prompts, padding="max_length", max_length=64, truncation=True, return_tensors="pt"
        ).to(self.device)
        with torch.inference_mode():
            text_features = torch.nn.functional.normalize(
                _pooled_features(model.get_text_features(**text)), dim=-1
            )
        return model, processor, text_features

    def _classify(self, crops: list[Image.Image]) -> list[tuple[int, float, list[float]]]:
        torch = self._torch
        model, processor, text_features = self._classifier
        classifications = []
        with torch.inference_mode():
            for start in range(0, len(crops), 8):
                inputs = processor(images=crops[start : start + 8], return_tensors="pt")
                inputs = inputs.to(self.device)
                embeddings = torch.nn.functional.normalize(
                    _pooled_features(model.get_image_features(**inputs)), dim=-1
                )
                logits = embeddings @ text_features.T * model.logit_scale.exp() + model.logit_bias
                scores, indices = logits.sigmoid().max(dim=1)
                classifications.extend(zip(
                    indices.tolist(), scores.tolist(), embeddings.tolist(), strict=True
                ))
        return classifications

    def detect(self, image: Image.Image, output_dir: Path) -> list[dict]:
        """Return crops and full-context masks for admitted item proposals.

        The top SigLIP2 class must be an item label with a score of at least 0.30.
        The returned confidence field continues to carry the SAM2 proposal score.
        """
        directory = Path(output_dir).resolve()
        directory.relative_to(self.data_root)
        image = ImageOps.exif_transpose(image).convert("RGB")
        inference_image = image.copy()
        inference_image.thumbnail((768, 768), Image.Resampling.LANCZOS)
        with self._torch.inference_mode():
            result = self._segmenter(
                inference_image,
                points_per_crop=16,
                points_per_batch=16,
                pred_iou_thresh=0.82,
                stability_score_thresh=0.90,
                crops_nms_thresh=0.8,
            )
        proposals = _select_proposals(result, inference_image.size, image.size, self.max_candidates)
        if not proposals:
            return []

        crops = []
        for proposal in proposals:
            crop = inference_image.crop(proposal.box)
            background = Image.new("RGB", crop.size, NEUTRAL)
            neutral_crop = Image.composite(crop, background, proposal.mask.crop(proposal.box))
            crops.append(ImageOps.pad(neutral_crop, (224, 224), color=NEUTRAL))

        directory.mkdir(parents=True, exist_ok=True)
        detections = []
        width, height = image.size
        for proposal, (index, score, embedding) in zip(
            proposals, self._classify(crops), strict=True
        ):
            if not (0 <= index < len(ITEM_LABELS) and score >= _MIN_ITEM_SCORE):
                continue
            label, category = ITEM_LABELS[index]
            mask = proposal.mask.resize(image.size, Image.Resampling.NEAREST)
            box = mask.getbbox()
            left, top, right, bottom = box
            cropped_image = image.crop(box)
            alpha = mask.crop(box)
            crop = Image.composite(cropped_image, Image.new("RGB", alpha.size, NEUTRAL), alpha)
            crop.putalpha(alpha)
            identifier = sha256(f"{width}x{height}".encode())
            identifier.update(mask.tobytes())
            identifier.update(crop.tobytes())
            name = identifier.hexdigest()
            crop_path = directory / f"{name}-crop.png"
            mask_path = directory / f"{name}-mask.png"
            _save_image(crop, crop_path, "PNG")
            _save_image(mask, mask_path, "PNG")
            detections.append({
                "label": label.capitalize(),
                "category": category,
                "confidence": proposal.score,
                "bbox": [left / width, top / height, (right - left) / width, (bottom - top) / height],
                "embedding": embedding,
                "crop_path": crop_path.relative_to(self.data_root).as_posix(),
                "mask_path": mask_path.relative_to(self.data_root).as_posix(),
            })
        return detections
