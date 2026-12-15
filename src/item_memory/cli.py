import argparse
import asyncio
import json
from pathlib import Path


def doctor() -> None:
    import torch
    import torchvision
    from torchvision.ops import nms

    if not torch.cuda.is_available():
        raise SystemExit("CUDA is unavailable in this environment")
    device = torch.device("cuda:0")
    with torch.inference_mode():
        matrix = torch.ones((512, 512), device=device)
        product = matrix @ matrix
        if product[0, 0].item() != 512:
            raise SystemExit("GPU matrix multiplication check failed")
        boxes = torch.tensor([[0, 0, 10, 10], [0, 0, 9, 9]], dtype=torch.float32, device=device)
        scores = torch.tensor([0.9, 0.8], device=device)
        if nms(boxes, scores, 0.5).tolist() != [0]:
            raise SystemExit("torchvision CUDA NMS check failed")
    torch.cuda.synchronize()
    properties = torch.cuda.get_device_properties(device)
    print(json.dumps({
        "torch": torch.__version__,
        "torchvision": torchvision.__version__,
        "cuda_runtime": torch.version.cuda,
        "gpu": properties.name,
        "vram_gib": round(properties.total_memory / 1024**3, 2),
        "cuda_matrix_multiplication": "passed",
        "torchvision_cuda_nms": "passed",
    }, indent=2))


def main() -> None:
    parser = argparse.ArgumentParser(description="Household item-memory workspace")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("doctor", help="Verify PyTorch and torchvision on the GPU")
    commands.add_parser("prepare-models", help="Download the public segmentation and embedding models")
    service = commands.add_parser("serve", help="Run the item catalog API and inference worker")
    service.add_argument("--host", default="127.0.0.1")
    service.add_argument("--port", type=int, default=8765)
    service.add_argument("--data-root", type=Path, default=Path("data"))
    service.add_argument("--photo-provider", choices=("sam2", "astra"), default=None,
                         help="Photo recognition backend (defaults to ITEM_MEMORY_PHOTO_PROVIDER or sam2)")
    receiver = commands.add_parser("receive", help="Save the iPhone JPEG frame stream")
    receiver.add_argument("--host", default="127.0.0.1")
    receiver.add_argument("--port", type=int, default=8765)
    receiver.add_argument("--output", type=Path, default=Path("data/sessions"))
    receiver.add_argument("--max-session-mb", type=int, default=1024)
    arguments = parser.parse_args()
    if arguments.command == "doctor":
        doctor()
    elif arguments.command == "prepare-models":
        from .vision import prepare_models

        prepare_models()
        print("Segmentation and embedding models are ready")
    elif arguments.command == "serve":
        import uvicorn
        from .api import create_app

        uvicorn.run(create_app(arguments.data_root, photo_provider=arguments.photo_provider),
                    host=arguments.host, port=arguments.port)
    else:
        if arguments.max_session_mb <= 0:
            parser.error("--max-session-mb must be positive")
        from .ingest import receive

        try:
            asyncio.run(receive(arguments.host, arguments.port, arguments.output,
                arguments.max_session_mb * 1_000_000))
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
