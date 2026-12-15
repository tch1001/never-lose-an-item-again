# Automatic Astra photo processing

This backend supports `gpt-6.3-astra` for uploaded camera **originals**. Quick previews only update the photo preview; they never trigger recognition or create extra inventory. The iPhone's preview-first upload scheduler is unchanged.

## Processing path

1. Persist the original and its capture ID, then acknowledge upload immediately.
2. Claim photos from the durable SQLite queue, oldest first, with one inference worker at a time. Photo bursts are not limited by the eight-frame live-video queue.
3. Run a bounded, annotation-only Codex request using the server's existing saved ChatGPT login, requesting the exact model `gpt-6.3-astra`. The photo is sent to OpenAI for inference; Astra does not run as local GPU weights. This consumes the account's Codex allowance.
4. Validate the model's structured response, preserve it privately, crop objects at native resolution, and compute local SigLIP embeddings for conservative matching. Astra supplies labels and approximate boxes, not calibrated confidence or native segmentation masks.
5. Commit all photo sightings and the completed source count together. Existing human names, categories and merges are retained. Objects that cannot be confidently matched remain separate candidates.

The model receives a full-dimension JPEG without application-level thumbnailing. Codex/model image preprocessing may still apply; this is not a guarantee that the model uses every source pixel. Stored originals and catalog crops retain native dimensions.

The default remains `sam2` for an unconfigured installation. The deployed drop-in selects Astra for **photos only**; video and legacy live-frame processing keep their existing local model path. Completed catalog photos are never automatically reprocessed.

## Deployment

The server user must already have a working Codex CLI and a saved ChatGPT login, plus the existing local SigLIP weights. Never copy or print authentication tokens. This deployment pins the installed Linux binary for Codex CLI 0.177.3 through `ITEM_MEMORY_CODEX_BIN`, rather than following the auto-updated `current` symlink. Check the binary path before using the supplied drop-in on another machine. Other versions fail closed until their isolation and login-refresh behavior have been verified.

```sh
mkdir -p ~/.config/systemd/user/item-memory.service.d
cp deploy/astra-photos.conf ~/.config/systemd/user/item-memory.service.d/astra-photos.conf
systemctl --user daemon-reload
systemctl --user restart item-memory
```

`ITEM_MEMORY_PHOTO_PROVIDER=astra|sam2` selects the provider; `item-memory serve --photo-provider` overrides it. `ITEM_MEMORY_ASTRA_TIMEOUT` defaults to 240 seconds in the worker. The model is pinned, not silently replaced when unavailable.

The recognition subprocess uses a temporary working directory, isolated temporary `HOME` and `CODEX_HOME`, read-only sandbox, disabled tools/connectors and ignored user configuration/instructions. Its private Codex home links only the existing owner-only saved login; this code never reads or copies credentials. The pinned CLI resolves that symlink before atomically refreshing the original login file. Model-generated paths, commands and SQL are never used. Only schema-validated annotations enter the catalog. Raw model/process output is not included in API error messages. Responses and provenance live under the private, unserved `data/.astra/` directory. The application does not retry failed photos automatically; Codex may make bounded transport retries within the overall deadline.

## Recovery and controls

- A service restart returns interrupted photo work to the queue; originals and capture/source IDs stay unchanged. Valid cached model annotations are reused, including after a later GPU/embedding error.
- Failed photos stop rather than retrying automatically forever. `POST /api/sources/{source_id}/retry` requeues a failed camera photo using the original already on the server. Concurrent retries of queued/running work do not add duplicate jobs. Completed photos reject reprocessing with HTTP 409.
- In the updated iPhone app, use **Retry processing** on a failed photo. This does not upload the photo again. If the app is older, the private server endpoint provides the same operation.
- Authentication errors require signing into Codex again on the server; quota errors require waiting for account availability. Timeouts, invalid/refused output and storage errors leave the original safe and show an actionable failure.
- To stop cloud processing, change this drop-in's provider to `sam2` and restart the service. No catalog database restore is necessary. Do not restore an old database over newer user edits or captures merely to roll back the provider.

## Validation

Deployment receipts and real-model test evidence remain local and are excluded from this repository. Fixture tests must not send private images to a model or write test items to the production catalog. A real smoke test uses an isolated data root and the same upload/queue/catalog API path.

To deliberately run one real photo through Astra, with the existing virtual environment and cached models:

```sh
OMP_NUM_THREADS=4 PYTHONPATH=src .venv/bin/python deploy/smoke_astra.py \
  --image /path/to/authorized-photo.jpg --new-data-root /tmp/new-astra-check
```

The data directory must not already exist. This sends the image to OpenAI once, checks source/crop APIs and duplicate-upload handling, then replays the validated annotation cache with a nonexistent Codex executable to prove no second cloud request is needed. It never adds items to the live catalog.

Official references: [Astra model capabilities](https://developers.openai.com/api/docs/models/gpt-6.3-astra), [Codex non-interactive execution and structured output](https://learn.chatgpt.com/docs/non-interactive-mode).
