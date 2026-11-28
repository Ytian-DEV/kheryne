"""
CLI trainer for Kheryne's 2-stage nematode vision pipeline:
1. YOLOv8n candidate nematode vs. debris detector -> `server/models/detector.onnx`
2. MobileNetV3-Small CNN genus classifier -> `server/models/classifier.onnx` + `model_meta.json`

Supports any combination of:
- Live Supabase fetch (`SUPABASE_KEY`),
- Direct 1,000+ image local disk folder (`--local-folder "D:\\my_1000_nematodes"`), OR
- Offline pre-exported manifest (`--manifest <samples.json>` + `--local-cache-dir <specimens_dir>`).
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
from typing import Any, Dict, List

from app.config import settings
from app.trainer import fetch_supabase_verified_samples, train_and_reload_from_samples


def load_samples_from_manifest(manifest_path: Path, cache_dir: Path) -> List[Dict[str, Any]]:
    raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    by_md5: Dict[str, Path] = {}
    for img_file in cache_dir.glob("*"):
        if img_file.is_file():
            digest = hashlib.md5(img_file.read_bytes()).hexdigest()
            by_md5[digest] = img_file

    hydrated: List[Dict[str, Any]] = []
    for item in raw:
        etag = (item.get("etag") or "").strip('"')
        match = by_md5.get(etag)
        if match is not None:
            item["_image_bytes"] = match.read_bytes()
            hydrated.append(item)
    return hydrated


def main() -> None:
    parser = argparse.ArgumentParser(description="Train Kheryne detector.onnx and classifier.onnx")
    parser.add_argument("--epochs-detector", type=int, default=22)
    parser.add_argument("--epochs-classifier", type=int, default=30)
    parser.add_argument("--local-folder", type=str, default="", help="Folder of <GenusName>/*.jpg slides (100s or 1,000s of images)")
    parser.add_argument("--manifest", type=str, default="")
    parser.add_argument("--local-cache-dir", type=str, default="")
    args = parser.parse_args()

    os.chdir(Path(__file__).resolve().parent)

    samples: List[Dict[str, Any]] = []
    supabase_key = os.environ.get("SUPABASE_KEY") or settings.supabase_service_key
    if args.manifest and args.local_cache_dir:
        samples = load_samples_from_manifest(Path(args.manifest), Path(args.local_cache_dir))
    elif supabase_key:
        samples = fetch_supabase_verified_samples(
            settings.supabase_url,
            settings.supabase_publishable_key,
            supabase_key,
        )
    elif not args.local_folder:
        raise SystemExit("Provide --local-folder <path>, SUPABASE_KEY, or --manifest + --local-cache-dir.")

    res = train_and_reload_from_samples(
        samples=samples,
        epochs_detector=args.epochs_detector,
        epochs_classifier=args.epochs_classifier,
        bearer_token=supabase_key or None,
        local_dataset_dir=args.local_folder or None,
    )
    print(json.dumps(res.model_dump(), indent=2))


if __name__ == "__main__":
    main()
