# Never lose an item again

An experimental item-memory system for Meta smart glasses: capture photos, upload through an iPhone, and browse a catalog showing what was seen and when.

## What it does

- **Camera:** arm the glasses, capture with the physical button, and follow a stable preview/original upload pipeline.
- **Catalog:** review object candidates, rename or recategorize them, merge duplicates, and inspect timestamped visual evidence.
- **Asynchronous recognition:** uploaded originals enter a persistent queue; quick previews do not run inference or create duplicate items.
- **Astra photo processing:** exact `gpt-6.3-astra` annotations produce native-resolution object crops, with local SigLIP embeddings for conservative matching.
- **Local processing:** SAM2.1 and SigLIP2 remain available for photos, videos and sampled live streams.

Labels and matches are suggestions, not verified inventory. Astra returns approximate object boxes, not pixel-accurate segmentation masks. Source blur remains visible in native-resolution crops. Dual-capture quick previews are separate exposures paired with an original, not an instant thumbnail of the same exposure.

## Repository layout

| Path | Purpose |
| --- | --- |
| `src/item_memory/` | Python API, storage, queues and recognition |
| `tests/` | Backend regression tests |
| `ios/GlassesVision/` | Native Swift iPhone app and XcodeGen project |
| `deploy/` | User-service templates and Astra operations guide |
| `scripts/check-staged-secrets.sh` | Local, redacted staged-file secret scan |

## Backend setup

The GPU path targets Linux with an NVIDIA CUDA-capable GPU. The project pins Python 3.12 and CUDA 12.6 PyTorch wheels in `pyproject.toml` and `uv.lock`.

```sh
uv sync --group dev
uv run item-memory doctor
uv run item-memory prepare-models
uv run item-memory serve --host 127.0.0.1 --port 8765 --data-root data
```

The default photo provider is local `sam2`. Originals, previews, the SQLite catalog, thumbnails and model caches remain local and are excluded from Git.

### Astra photos

```sh
ITEM_MEMORY_PHOTO_PROVIDER=astra uv run item-memory serve \
  --host 127.0.0.1 --port 8765 --data-root data
```

This uses the server's existing saved Codex ChatGPT login and sends images to OpenAI. **Astra does not run as local weights on the GPU.** It consumes the account's Codex allowance; the GPU computes the local visual embeddings. No OpenAI API key is stored in this repository.

The adapter currently requires the verified Codex CLI **0.177.3**. It runs one bounded, tool-disabled recognition request at a time, validates structured output, caches valid annotations privately and writes each photo's results atomically. Failed jobs remain available for manual retry; completed photos are not automatically reprocessed. See [Astra setup, recovery and rollback](deploy/ASTRA.md) before enabling the supplied service drop-in.

## iPhone app

Follow [the iOS setup guide](ios/GlassesVision/README.md). Put Apple/Meta developer settings only in ignored `ios/GlassesVision/Config/Local.xcconfig`, generated from the empty example. Configure your own server address in the app. Use a physical iPhone, never a simulator.

The app has two main tabs, Camera and Catalog. Original uploads, processing and catalog updates are asynchronous. Naming and merging do not require a separate review website.

## API overview

- `GET /health`, `GET /api/items`, `GET /api/items/{id}`
- `PATCH /api/items/{id}`, `POST /api/items/{id}/merge`
- `GET /api/sources`, `GET /api/sources/{id}`, `GET /api/sources/{id}/items`
- `PUT /api/photo-previews/{capture_id}`, `POST /api/photos/{capture_id}`
- `POST /api/sources/{id}/retry` — processing-only retry using the stored original
- `POST /api/videos`, WebSocket `/frames`, and authorized catalog media under `/media/`

The development API has **no application-level authentication**. Bind it to loopback and use a private authenticated network or an appropriately secured reverse proxy. Do not expose it directly to the public internet. API receipt acknowledges storage, not completed recognition.

## Tests

```sh
uv run pytest -q tests
```

Fixture tests cover durable queues, upload receipts, preview priority, retries, atomic catalog updates, matching and Astra isolation/cache behavior. Optional real-model tests are separate. `deploy/smoke_astra.py` deliberately sends one supplied image to OpenAI and requires a new, isolated data root; never use the production catalog for this test.

## Before committing

Install Gitleaks locally, then enable the included staged-file guard:

```sh
git config core.hooksPath .githooks
scripts/check-staged-secrets.sh
```

The guard scans the exact staged file snapshot, not just the working directory, and redacts findings. Treat it as a safeguard, not a guarantee: review staged changes yourself. Never commit API keys, client tokens, `.env` files, Codex login files, local xcconfig settings, certificates, footage, model outputs, catalog databases, logs or device backups. `.gitignore` excludes these artifacts; do not force-add them.

The existing repository license is in [LICENSE](LICENSE).
