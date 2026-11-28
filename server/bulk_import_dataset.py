"""
Bulk-imports hundreds or thousands of genus-sorted microscope slides from a local folder
(`<folder>/<GenusName>/*.jpg`) into Supabase (`training-dataset` bucket + `training_samples`
+ `training_annotations`), automatically detecting the nematode bounding box on each image
(or reading adjacent YOLO `<stem>.txt` labels if present).

Usage:
  D:\\kheryne-ml-env\\venv\\Scripts\\python.exe server/bulk_import_dataset.py --dir "D:\\my_nematode_dataset" --token "<your_supabase_jwt_or_service_key>"
"""

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import os
from pathlib import Path
from typing import Any, Dict, Tuple
import uuid

import cv2
import httpx
import numpy as np

from app.config import settings
from app.taxonomy_data import PHILIPPINE_GENERA
from app.trainer import load_local_folder_samples

_GENUS_INFO = {g["name"]: g for g in PHILIPPINE_GENERA}


def _mime_for(name: str) -> str:
    low = name.lower()
    if low.endswith(".png"):
        return "image/png"
    if low.endswith(".webp"):
        return "image/webp"
    if low.endswith(".tif") or low.endswith(".tiff"):
        return "image/tiff"
    return "image/jpeg"


def _resolve_user_id(base_url: str, apikey: str, token: str) -> str:
    with httpx.Client(timeout=15.0) as client:
        r = client.get(
            f"{base_url.rstrip('/')}/auth/v1/user",
            headers={"apikey": apikey, "Authorization": f"Bearer {token}"},
        )
        if r.status_code == 200:
            return str(r.json()["id"])
    raise SystemExit("Could not verify user token against Supabase Auth. Pass a valid Scientist/Owner JWT via --token.")


def _upload_one(
    sample: Dict[str, Any],
    user_id: str,
    base_url: str,
    apikey: str,
    token: str,
    objective: int,
) -> Tuple[bool, str]:
    raw_bytes: bytes = sample["_image_bytes"]
    file_name: str = sample["file_name"]
    genus: str = sample["verified_genus"]
    sample_id = str(uuid.uuid4())
    ext = Path(file_name).suffix.lower() or ".jpg"
    object_path = f"{user_id}/lab_{sample_id}{ext}"

    bgr = cv2.imdecode(np.frombuffer(raw_bytes, dtype=np.uint8), cv2.IMREAD_COLOR)
    h, w = bgr.shape[:2] if bgr is not None else (None, None)

    info = _GENUS_INFO.get(genus, {"order": "Rhabditida", "family": "Pratylenchidae"})
    base = base_url.rstrip("/")
    headers = {
        "apikey": apikey,
        "Authorization": f"Bearer {token}",
    }

    with httpx.Client(timeout=45.0) as client:
        up = client.post(
            f"{base}/storage/v1/object/training-dataset/{object_path}",
            headers={**headers, "Content-Type": _mime_for(file_name), "x-upsert": "true"},
            content=raw_bytes,
        )
        if up.status_code not in (200, 201):
            return False, f"{file_name}: storage {up.status_code}"

        ins = client.post(
            f"{base}/rest/v1/training_samples",
            headers={**headers, "Content-Type": "application/json", "Prefer": "return=minimal"},
            json={
                "id": sample_id,
                "submitted_by": user_id,
                "source_type": "scientist_lab",
                "review_status": "verified_gold",
                "storage_bucket": "training-dataset",
                "storage_path": object_path,
                "file_name": file_name,
                "image_width": w,
                "image_height": h,
                "objective": objective,
                "life_stage": "adult_female",
                "verified_order": info["order"],
                "verified_family": info["family"],
                "verified_genus": genus,
                "reviewed_by": user_id,
                "review_notes": "Bulk folder import",
                "reviewed_at": datetime.now(timezone.utc).isoformat(),
            },
        )
        if ins.status_code not in (200, 201, 204):
            return False, f"{file_name}: sample {ins.status_code}"

        ann_rows = [
            {
                "id": str(uuid.uuid4()),
                "sample_id": sample_id,
                "rect": ann["rect"],
                "class_label": ann.get("class_label", "nematode"),
                "genus_label": ann.get("genus_label") or (genus if ann.get("class_label", "nematode") == "nematode" else None),
                "confidence": 1.0,
                "is_ground_truth": True,
            }
            for ann in sample.get("annotations", [])
        ]
        if ann_rows:
            client.post(
                f"{base}/rest/v1/training_annotations",
                headers={**headers, "Content-Type": "application/json", "Prefer": "return=minimal"},
                json=ann_rows,
            )

    return True, genus


def main() -> None:
    parser = argparse.ArgumentParser(description="Bulk-import 100s or 1,000s of genus-sorted slides to Supabase.")
    parser.add_argument("--dir", required=True, help="Root folder containing <GenusName>/*.jpg subfolders or files")
    parser.add_argument("--token", default=os.environ.get("SUPABASE_KEY", ""), help="Scientist/Owner access token")
    parser.add_argument("--objective", type=int, default=40)
    parser.add_argument("--workers", type=int, default=4)
    args = parser.parse_args()

    if not args.token:
        raise SystemExit("Provide --token <jwt> or set SUPABASE_KEY.")

    folder = Path(args.dir)
    samples = load_local_folder_samples(folder)
    if not samples:
        raise SystemExit(f"No matching nematode images found in {folder}")

    uid = _resolve_user_id(settings.supabase_url, settings.supabase_publishable_key, args.token)
    print(f"Found {len(samples)} slides in {folder}. Uploading with {args.workers} workers...")

    ok_count = 0
    fail_count = 0
    with ThreadPoolExecutor(max_workers=max(1, args.workers)) as pool:
        futs = [
            pool.submit(_upload_one, s, uid, settings.supabase_url, settings.supabase_publishable_key, args.token, args.objective)
            for s in samples
        ]
        for idx, fut in enumerate(as_completed(futs), start=1):
            ok, msg = fut.result()
            if ok:
                ok_count += 1
            else:
                fail_count += 1
                print("Failed:", msg)
            if idx % 25 == 0 or idx == len(samples):
                print(f"Progress: {idx}/{len(samples)} ({ok_count} uploaded, {fail_count} failed)")


if __name__ == "__main__":
    main()
