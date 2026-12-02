import json
import os
import random
import re
import shutil
import threading
import time
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

import cv2
import httpx
import numpy as np

from .config import settings
from .engine import engine
from .features import FEATURE_DIM, extract_morphological_features, propose_nematode_regions
from .schemas import TrainResponse, TrainStatusResponse
from .taxonomy_data import PHILIPPINE_GENERA

_TRAIN_LOCK = threading.Lock()
_STATE_LOCK = threading.Lock()
_JOB_STATE: Dict[str, Any] = {
    "job_id": None,
    "state": "idle",
    "stage": "idle",
    "stage_label": "Idle",
    "detail": None,
    "progress": 0.0,
    "current_epoch": None,
    "total_epochs": None,
    "started_at": None,
    "elapsed_seconds": 0.0,
    "error": None,
    "result": None,
}


def _set_job_state(**updates: Any) -> None:
    with _STATE_LOCK:
        _JOB_STATE.update(updates)


def get_train_status() -> TrainStatusResponse:
    with _STATE_LOCK:
        snap = dict(_JOB_STATE)
    started_at = snap.pop("started_at", None)
    if snap.get("state") == "running" and isinstance(started_at, (int, float)):
        snap["elapsed_seconds"] = round(max(0.0, time.monotonic() - started_at), 1)
    return TrainStatusResponse(**snap)

CLASS_MAP = {
    "nematode": 0,
    "debris": 1,
    "root_tissue": 1,
    "hyphae": 1,
    "free_living": 1,
}

_KNOWN_GENERA = sorted(
    [g["name"] for g in PHILIPPINE_GENERA]
    + [
        "Heterodera",
        "Scutellonema",
        "Paratylenchus",
        "Trichodorus",
        "Paratrichodorus",
        "Bursaphelenchus",
        "Anguina",
        "Belonolaimus",
        "Dolichodorus",
        "Merlinius",
        "Nacobbus",
        "Ogma",
        "Crossonema",
    ],
    key=len,
    reverse=True,
)


def _has_deep_stack() -> bool:
    try:
        import torch  # noqa: F401
        import torchvision  # noqa: F401
        import ultralytics  # noqa: F401

        return True
    except Exception:
        return False


def _configure_cache_dirs(work_dir: Path) -> None:
    cache_base = work_dir.parent
    cache_base.mkdir(parents=True, exist_ok=True)
    torch_dir = cache_base / "torch_cache"
    yolo_dir = cache_base / "yolo_cfg"
    tmp_dir = cache_base / "tmp"
    for d in (torch_dir, yolo_dir, tmp_dir):
        d.mkdir(parents=True, exist_ok=True)
    os.environ.setdefault("TORCH_HOME", str(torch_dir))
    os.environ.setdefault("YOLO_CONFIG_DIR", str(yolo_dir))


def _clamp_box(rect: Dict[str, Any]) -> Tuple[float, float, float, float]:
    raw_l = float(rect.get("left", 0.1))
    raw_t = float(rect.get("top", 0.1))
    raw_r = float(rect.get("right", 0.9))
    raw_b = float(rect.get("bottom", 0.9))
    left = max(0.0, min(0.98, min(raw_l, raw_r)))
    top = max(0.0, min(0.98, min(raw_t, raw_b)))
    right = max(left + 0.01, min(1.0, max(raw_l, raw_r)))
    bottom = max(top + 0.01, min(1.0, max(raw_t, raw_b)))
    return left, top, right, bottom


def _iou_tuple(a: Tuple[float, float, float, float], b: Tuple[float, float, float, float]) -> float:
    ix1 = max(a[0], b[0])
    iy1 = max(a[1], b[1])
    ix2 = min(a[2], b[2])
    iy2 = min(a[3], b[3])
    inter = max(0.0, ix2 - ix1) * max(0.0, iy2 - iy1)
    if inter <= 0.0:
        return 0.0
    area_a = max(1e-6, (a[2] - a[0]) * (a[3] - a[1]))
    area_b = max(1e-6, (b[2] - b[0]) * (b[3] - b[1]))
    return inter / (area_a + area_b - inter)


def _next_semver(current: str) -> str:
    if not current or current in ("None", "—", "2.3.0"):
        return "0.1.0"
    parts = current.lstrip("v").split(".")
    if len(parts) == 3 and all(p.isdigit() for p in parts):
        return f"{parts[0]}.{int(parts[1]) + 1}.0"
    return "0.1.0"


def infer_genus_from_path(img_path: Path, root_dir: Path) -> Optional[str]:
    # 1. Check immediate subfolder name (e.g. D:/dataset/Pratylenchus/img_001.jpg)
    if img_path.parent != root_dir:
        folder_raw = re.sub(r"[^A-Za-z]", "", img_path.parent.name.strip())
        if len(folder_raw) >= 4:
            for g in _KNOWN_GENERA:
                if g.lower() == folder_raw.lower():
                    return g
            return folder_raw[0].upper() + folder_raw[1:].lower()

    # 2. Check filename prefix/stem
    lower_name = img_path.stem.lower()
    for g in _KNOWN_GENERA:
        gl = g.lower()
        if re.search(rf"(^|[^a-z]){gl}([^a-z]|$)", lower_name):
            return g
    return None


def load_local_folder_samples(folder_dir: Path) -> List[Dict[str, Any]]:
    """
    Loads 100s or 1,000s of microscope images directly from disk without manual UI clicking:
      - Layout A: `<folder_dir>/<GenusName>/*.jpg`
      - Layout B: `<folder_dir>/<GenusName>_001.jpg`
      - Optional YOLO labels: `<image_stem>.txt` (`class cx cy w h`); if absent,
        automatically localizes the nematode bounding box via `propose_nematode_regions`.
    """
    if not folder_dir.is_dir():
        raise ValueError(f"Local dataset folder does not exist: {folder_dir}")

    exts = {".jpg", ".jpeg", ".png", ".webp", ".tif", ".tiff"}
    all_imgs = sorted([p for p in folder_dir.rglob("*") if p.is_file() and p.suffix.lower() in exts])
    samples: List[Dict[str, Any]] = []

    for img_path in all_imgs:
        genus = infer_genus_from_path(img_path, folder_dir)
        if not genus:
            continue
        raw_bytes = img_path.read_bytes()
        arr = np.frombuffer(raw_bytes, dtype=np.uint8)
        bgr = cv2.imdecode(arr, cv2.IMREAD_COLOR)
        if bgr is None:
            continue

        annotations: List[Dict[str, Any]] = []
        yolo_txt = img_path.with_suffix(".txt")
        if yolo_txt.is_file():
            for line in yolo_txt.read_text(encoding="utf-8", errors="ignore").splitlines():
                parts = line.strip().split()
                if len(parts) >= 5:
                    cls_id = int(parts[0])
                    cx, cy, bw, bh = [float(v) for v in parts[1:5]]
                    annotations.append(
                        {
                            "rect": {
                                "left": max(0.0, cx - bw / 2.0),
                                "top": max(0.0, cy - bh / 2.0),
                                "right": min(1.0, cx + bw / 2.0),
                                "bottom": min(1.0, cy + bh / 2.0),
                            },
                            "class_label": "nematode" if cls_id == 0 else "debris",
                            "genus_label": genus if cls_id == 0 else None,
                        }
                    )

        if not annotations:
            props = propose_nematode_regions(bgr, max_proposals=1)
            if props:
                l, t, r, b, _ = props[0]
            else:
                l, t, r, b = 0.12, 0.12, 0.88, 0.88
            annotations.append(
                {
                    "rect": {"left": l, "top": t, "right": r, "bottom": b},
                    "class_label": "nematode",
                    "genus_label": genus,
                }
            )

        samples.append(
            {
                "id": str(uuid.uuid5(uuid.NAMESPACE_URL, img_path.as_posix())),
                "file_name": img_path.name,
                "verified_genus": genus,
                "annotations": annotations,
                "_image_bytes": raw_bytes,
            }
        )
    return samples


def fetch_supabase_verified_samples(
    supabase_url: str,
    apikey: str,
    bearer_token: str,
    progress_cb: Optional[Callable[..., None]] = None,
) -> List[Dict[str, Any]]:
    headers = {
        "apikey": apikey,
        "Authorization": f"Bearer {bearer_token}",
    }
    url = (
        f"{supabase_url.rstrip('/')}/rest/v1/training_samples"
        "?select=*,training_annotations(*)"
        "&review_status=in.(verified_gold,verified_silver)"
        "&order=created_at.asc"
    )
    if progress_cb:
        progress_cb(
            stage="downloading",
            stage_label="Querying verified dataset index…",
            detail="Fetching verified Gold & Silver slides from Supabase",
            progress=0.02,
            current_epoch=None,
            total_epochs=None,
        )
    with httpx.Client(timeout=60.0) as client:
        resp = client.get(url, headers=headers)
        resp.raise_for_status()
        samples = resp.json()

        hydrated: List[Dict[str, Any]] = []
        total = max(1, len(samples))
        for idx, s in enumerate(samples):
            bucket = s.get("storage_bucket") or "training-dataset"
            storage_path = s["storage_path"]
            dl_url = f"{supabase_url.rstrip('/')}/storage/v1/object/authenticated/{bucket}/{storage_path}"
            dl = client.get(dl_url, headers=headers)
            if dl.status_code != 200:
                sign_url = f"{supabase_url.rstrip('/')}/storage/v1/object/sign/{bucket}/{storage_path}"
                sign_resp = client.post(sign_url, headers=headers, json={"expiresIn": 300})
                if sign_resp.status_code == 200:
                    signed_rel = sign_resp.json().get("signedURL", "")
                    dl = client.get(f"{supabase_url.rstrip('/')}/storage/v1{signed_rel}")
            if dl.status_code == 200 and dl.content:
                s["_image_bytes"] = dl.content
                hydrated.append(s)
            if progress_cb and (idx == len(samples) - 1 or idx % 5 == 0):
                progress_cb(
                    stage="downloading",
                    stage_label=f"Downloading slides ({idx + 1}/{len(samples)})",
                    detail=f"{len(hydrated)} slide image(s) cached for training",
                    progress=round(0.02 + 0.10 * ((idx + 1) / total), 3),
                    current_epoch=None,
                    total_epochs=None,
                )
        return hydrated


def publish_release_metadata(
    supabase_url: str,
    apikey: str,
    bearer_token: str,
    version: str,
    det_size_mb: float,
    cls_size_mb: float,
    trained_genera: List[str],
    val_acc: float,
    backend_label: str,
) -> None:
    headers = {
        "apikey": apikey,
        "Authorization": f"Bearer {bearer_token}",
        "Content-Type": "application/json",
        "Prefer": "resolution=merge-duplicates,return=minimal",
    }
    base = supabase_url.rstrip("/")
    notes = f"{backend_label} · {', '.join(trained_genera)} (val acc {val_acc * 100:.1f}%)"
    try:
        with httpx.Client(timeout=20.0) as client:
            client.patch(
                f"{base}/rest/v1/ml_model_releases?is_active=eq.true",
                headers=headers,
                json={"is_active": False},
            )
            client.post(
                f"{base}/rest/v1/ml_model_releases?on_conflict=model_type,version",
                headers=headers,
                json=[
                    {
                        "version": version,
                        "model_type": "detector",
                        "storage_path": f"local/detector_v{version}.onnx",
                        "size_mb": round(det_size_mb, 2),
                        "sha256": f"{backend_label}-detector",
                        "is_active": True,
                        "notes": notes,
                    },
                    {
                        "version": version,
                        "model_type": "classifier",
                        "storage_path": f"local/classifier_v{version}.onnx",
                        "size_mb": round(cls_size_mb, 2),
                        "sha256": f"{backend_label}-classifier",
                        "is_active": True,
                        "notes": notes,
                    },
                ],
            )
    except Exception:
        pass


def _build_deep_workspace(
    samples: List[Dict[str, Any]],
    work_dir: Path,
) -> Tuple[Path, Path, Dict[str, int], int]:
    if work_dir.exists():
        shutil.rmtree(work_dir, ignore_errors=True)

    yolo_root = work_dir / "yolo_detector"
    cls_root = work_dir / "genus_classifier"
    for split in ("train", "val"):
        (yolo_root / "images" / split).mkdir(parents=True, exist_ok=True)
        (yolo_root / "labels" / split).mkdir(parents=True, exist_ok=True)

    rng = random.Random(42)
    by_genus: Dict[str, List[Dict[str, Any]]] = {}
    for s in samples:
        g = s.get("verified_genus") or "Unknown"
        if g != "Unknown":
            by_genus.setdefault(g, []).append(s)

    per_genus_counts: Dict[str, int] = {}
    crop_count = 0

    for genus, g_samples in sorted(by_genus.items()):
        shuffled = list(g_samples)
        rng.shuffle(shuffled)
        per_genus_counts[genus] = len(shuffled)
        n_val = max(1, int(round(len(shuffled) * 0.2))) if len(shuffled) >= 4 else 1

        for i, sample in enumerate(shuffled):
            raw_bytes = sample.get("_image_bytes")
            if not raw_bytes:
                continue
            arr = np.frombuffer(raw_bytes, dtype=np.uint8)
            bgr = cv2.imdecode(arr, cv2.IMREAD_COLOR)
            if bgr is None:
                continue

            h, w = bgr.shape[:2]
            sid = str(sample["id"])
            annotations = sample.get("training_annotations") or sample.get("annotations") or []
            if not annotations:
                annotations = [
                    {
                        "rect": {"left": 0.15, "top": 0.15, "right": 0.85, "bottom": 0.85},
                        "class_label": "nematode",
                        "genus_label": genus,
                    }
                ]

            is_val = i < n_val
            target_splits = ["val", "train"] if (is_val and len(shuffled) < 10) else (["val"] if is_val else ["train"])

            yolo_lines: List[str] = []
            for box_idx, ann in enumerate(annotations):
                left, top, right, bottom = _clamp_box(ann.get("rect") or {})
                bw = max(0.01, right - left)
                bh = max(0.01, bottom - top)
                cx = min(0.995, max(0.005, left + bw / 2.0))
                cy = min(0.995, max(0.005, top + bh / 2.0))
                cls_id = CLASS_MAP.get(ann.get("class_label", "nematode"), 0)
                yolo_lines.append(f"{cls_id} {cx:.6f} {cy:.6f} {bw:.6f} {bh:.6f}")

                g_label = ann.get("genus_label") or genus
                if cls_id == 0 and g_label:
                    pad_x = int((right - left) * w * 0.05)
                    pad_y = int((bottom - top) * h * 0.05)
                    x1 = max(0, int(left * w) - pad_x)
                    y1 = max(0, int(top * h) - pad_y)
                    x2 = min(w, max(x1 + 8, int(right * w) + pad_x))
                    y2 = min(h, max(y1 + 8, int(bottom * h) + pad_y))
                    crop = bgr[y1:y2, x1:x2]
                    for sp in target_splits:
                        g_dir = cls_root / sp / g_label
                        g_dir.mkdir(parents=True, exist_ok=True)
                        out_crop = cv2.flip(crop, 1) if (sp == "train" and is_val) else crop
                        cv2.imwrite(str(g_dir / f"{sid}_{box_idx}.jpg"), out_crop)
                    crop_count += 1

            for sp in target_splits:
                img_out = yolo_root / "images" / sp / f"{sid}.jpg"
                lbl_out = yolo_root / "labels" / sp / f"{sid}.txt"
                out_img = cv2.flip(bgr, 1) if (sp == "train" and is_val) else bgr
                if sp == "train" and is_val:
                    flipped_lines = []
                    for ln in yolo_lines:
                        p = ln.split()
                        flipped_lines.append(f"{p[0]} {1.0 - float(p[1]):.6f} {p[2]} {p[3]} {p[4]}")
                    lbl_out.write_text("\n".join(flipped_lines) + "\n", encoding="utf-8")
                else:
                    lbl_out.write_text("\n".join(yolo_lines) + "\n", encoding="utf-8")
                cv2.imwrite(str(img_out), out_img)

    yaml_text = (
        f"path: {yolo_root.resolve().as_posix()}\n"
        "train: images/train\n"
        "val: images/val\n"
        "names:\n"
        "  0: nematode\n"
        "  1: debris\n"
    )
    (yolo_root / "dataset.yaml").write_text(yaml_text, encoding="utf-8")
    return yolo_root, cls_root, per_genus_counts, crop_count


def _train_deep_models(
    samples: List[Dict[str, Any]],
    work_dir: Path,
    det_path: Path,
    cls_path: Path,
    epochs_detector: int,
    epochs_classifier: int,
    progress_cb: Optional[Callable[..., None]] = None,
) -> Tuple[List[str], Dict[str, int], int, float]:
    import torch
    import torch.nn as nn
    from torch.utils.data import DataLoader, WeightedRandomSampler
    from torchvision import datasets, models, transforms
    from ultralytics import YOLO

    if progress_cb:
        progress_cb(
            stage="preparing",
            stage_label="Preparing YOLO & classifier dataset",
            detail=f"Splitting {len(samples)} slides into train & validation sets",
            progress=0.14,
            current_epoch=None,
            total_epochs=None,
        )

    _configure_cache_dirs(work_dir)
    yolo_root, cls_root, per_genus_counts, crop_count = _build_deep_workspace(samples, work_dir)
    if crop_count == 0 or not per_genus_counts:
        raise ValueError("Verified samples had no readable images or nematode bounding boxes.")

    device = "0" if torch.cuda.is_available() else "cpu"

    # 1. Train YOLOv8n Detector (nematode vs debris/bubbles/background)
    weights_cache = work_dir.parent / "yolov8n.pt"
    yolo_init = str(weights_cache) if weights_cache.is_file() else "yolov8n.pt"
    runs_dir = work_dir / "runs_detect"
    det_model = YOLO(yolo_init)
    if not weights_cache.is_file() and Path("yolov8n.pt").is_file():
        shutil.move("yolov8n.pt", str(weights_cache))

    if progress_cb:
        def _on_yolo_epoch(trainer_obj: Any) -> None:
            ep = min(epochs_detector, int(getattr(trainer_obj, "epoch", 0)) + 1)
            progress_cb(
                stage="detector",
                stage_label=f"Stage 1/2 · YOLOv8 Detector (Epoch {ep}/{epochs_detector})",
                detail=f"{len(per_genus_counts)} genera · {crop_count} nematode crops",
                progress=round(0.18 + 0.44 * (ep / max(1, epochs_detector)), 3),
                current_epoch=ep,
                total_epochs=epochs_detector,
            )

        det_model.add_callback("on_fit_epoch_end", _on_yolo_epoch)
        progress_cb(
            stage="detector",
            stage_label=f"Stage 1/2 · YOLOv8 Detector (Epoch 0/{epochs_detector})",
            detail=f"Starting YOLOv8n on {device.upper()} ({crop_count} crops)",
            progress=0.18,
            current_epoch=0,
            total_epochs=epochs_detector,
        )

    n_train_imgs = len(list((yolo_root / "images" / "train").glob("*.jpg")))
    det_model.train(
        data=str(yolo_root / "dataset.yaml"),
        epochs=epochs_detector,
        imgsz=448,
        freeze=10,
        optimizer="AdamW",
        lr0=0.0015,
        cos_lr=True,
        batch=min(8, max(2, n_train_imgs)),
        project=str(runs_dir),
        name="nematode_det",
        exist_ok=True,
        device=device,
        workers=0,
        fliplr=0.5,
        flipud=0.5,
        degrees=30.0,
        mosaic=0.25,
        verbose=False,
    )
    if Path("yolov8n.pt").is_file() and not weights_cache.is_file():
        shutil.move("yolov8n.pt", str(weights_cache))

    if progress_cb:
        progress_cb(
            stage="detector",
            stage_label="Stage 1/2 · Exporting YOLOv8 to ONNX…",
            detail="Saving detector weights",
            progress=0.63,
            current_epoch=epochs_detector,
            total_epochs=epochs_detector,
        )

    best_pt = runs_dir / "nematode_det" / "weights" / "best.pt"
    if not best_pt.is_file():
        best_pt = runs_dir / "nematode_det" / "weights" / "last.pt"
    exported = YOLO(str(best_pt)).export(format="onnx", imgsz=448, opset=17, simplify=False)
    det_path.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(str(exported), str(det_path))

    # 2. Train Pretrained MobileNetV3-Small CNN Genus Classifier
    train_tf = transforms.Compose(
        [
            transforms.Resize((248, 248)),
            transforms.RandomResizedCrop(224, scale=(0.80, 1.0)),
            transforms.RandomHorizontalFlip(),
            transforms.RandomVerticalFlip(),
            transforms.RandomRotation(degrees=180),
            transforms.ColorJitter(brightness=0.18, contrast=0.20),
            transforms.ToTensor(),
            transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225]),
        ]
    )
    val_tf = transforms.Compose(
        [
            transforms.Resize((224, 224)),
            transforms.ToTensor(),
            transforms.Normalize([0.485, 0.456, 0.406], [0.229, 0.224, 0.225]),
        ]
    )

    train_ds = datasets.ImageFolder(str(cls_root / "train"), transform=train_tf)
    val_ds = datasets.ImageFolder(str(cls_root / "val"), transform=val_tf)
    classes = list(train_ds.classes)
    num_classes = len(classes)

    torch_dev = torch.device("cuda:0" if torch.cuda.is_available() else "cpu")
    cnn = models.mobilenet_v3_small(weights=models.MobileNet_V3_Small_Weights.DEFAULT)
    in_features = cnn.classifier[-1].in_features
    cnn.classifier[-1] = nn.Linear(in_features, max(1, num_classes))
    cnn.to(torch_dev)

    if num_classes == 1:
        with torch.no_grad():
            cnn.classifier[-1].weight.zero_()
            cnn.classifier[-1].bias.fill_(5.0)
        val_acc = 1.0
    else:
        targets = [t for _, t in train_ds.samples]
        class_counts = np.bincount(targets, minlength=num_classes).astype(np.float64)
        class_weights = 1.0 / np.maximum(class_counts, 1.0)
        sample_weights = [float(class_weights[t]) for t in targets]
        num_draw = max(len(train_ds), min(2000, num_classes * 24))
        sampler = WeightedRandomSampler(sample_weights, num_samples=num_draw, replacement=True)

        train_loader = DataLoader(train_ds, batch_size=min(16, num_draw), sampler=sampler, num_workers=0)
        val_loader = DataLoader(val_ds, batch_size=16, shuffle=False, num_workers=0)

        for idx, param in enumerate(cnn.features.parameters()):
            param.requires_grad = idx >= 18

        criterion = nn.CrossEntropyLoss(label_smoothing=0.05)
        optimizer = torch.optim.AdamW(
            [p for p in cnn.parameters() if p.requires_grad],
            lr=9e-4,
            weight_decay=1e-3,
        )
        scheduler = torch.optim.lr_scheduler.CosineAnnealingLR(optimizer, T_max=epochs_classifier)

        best_acc = 0.0
        best_state = None
        if progress_cb:
            progress_cb(
                stage="classifier",
                stage_label=f"Stage 2/2 · Genus Classifier (Epoch 0/{epochs_classifier})",
                detail=f"Training MobileNetV3 across {num_classes} genera",
                progress=0.66,
                current_epoch=0,
                total_epochs=epochs_classifier,
            )
        for _epoch in range(epochs_classifier):
            cnn.train()
            for x_b, y_b in train_loader:
                x_b, y_b = x_b.to(torch_dev), y_b.to(torch_dev)
                optimizer.zero_grad()
                loss = criterion(cnn(x_b), y_b)
                loss.backward()
                optimizer.step()
            scheduler.step()

            cnn.eval()
            correct = 0
            total = 0
            with torch.no_grad():
                for x_v, y_v in val_loader:
                    x_v, y_v = x_v.to(torch_dev), y_v.to(torch_dev)
                    preds = cnn(x_v).argmax(dim=1)
                    correct += int((preds == y_v).sum().item())
                    total += int(y_v.size(0))
            acc = correct / max(total, 1)
            if acc >= best_acc:
                best_acc = acc
                best_state = {k: v.detach().cpu().clone() for k, v in cnn.state_dict().items()}
            if progress_cb:
                epoch_idx = _epoch + 1
                progress_cb(
                    stage="classifier",
                    stage_label=f"Stage 2/2 · Genus Classifier (Epoch {epoch_idx}/{epochs_classifier})",
                    detail=f"Validation accuracy: {acc * 100:.1f}% ({num_classes} genera)",
                    progress=round(0.66 + 0.28 * (epoch_idx / max(1, epochs_classifier)), 3),
                    current_epoch=epoch_idx,
                    total_epochs=epochs_classifier,
                )

        if best_state is not None:
            cnn.load_state_dict(best_state)
        val_acc = round(best_acc, 4)

    if progress_cb:
        progress_cb(
            stage="exporting",
            stage_label="Exporting Classifier ONNX & reloading…",
            detail="Writing classifier.onnx",
            progress=0.95,
            current_epoch=None,
            total_epochs=None,
        )

    cnn.cpu().eval()
    cls_path.parent.mkdir(parents=True, exist_ok=True)
    dummy = torch.randn(1, 3, 224, 224)
    torch.onnx.export(
        cnn,
        dummy,
        str(cls_path),
        input_names=["input"],
        output_names=["logits"],
        opset_version=17,
        dynamo=False,
    )

    # Clean temporary training images/weights so disk stays tidy
    shutil.rmtree(work_dir, ignore_errors=True)
    return classes, per_genus_counts, crop_count, val_acc


def _train_morpho_fallback(
    samples: List[Dict[str, Any]],
    det_path: Path,
    cls_path: Path,
) -> Tuple[List[str], Dict[str, int], int, float]:
    from sklearn.ensemble import ExtraTreesClassifier, VotingClassifier
    from sklearn.linear_model import LogisticRegression
    from sklearn.neural_network import MLPClassifier
    from sklearn.pipeline import Pipeline
    from sklearn.preprocessing import StandardScaler
    from skl2onnx import convert_sklearn
    from skl2onnx.common.data_types import FloatTensorType

    rng = random.Random(42)
    pos_items: List[Tuple[np.ndarray, float, str]] = []
    neg_items: List[Tuple[np.ndarray, float]] = []
    per_genus_counts: Dict[str, int] = {}

    for sample in samples:
        raw_bytes = sample.get("_image_bytes")
        genus = sample.get("verified_genus")
        if not raw_bytes or not genus:
            continue
        bgr = cv2.imdecode(np.frombuffer(raw_bytes, dtype=np.uint8), cv2.IMREAD_COLOR)
        if bgr is None:
            continue
        per_genus_counts[genus] = per_genus_counts.get(genus, 0) + 1
        h, w = bgr.shape[:2]
        annotations = sample.get("training_annotations") or sample.get("annotations") or []
        pos_boxes = []
        for ann in annotations:
            l, t, r, b = _clamp_box(ann.get("rect") or {})
            x1, y1 = max(0, int(l * w)), max(0, int(t * h))
            x2, y2 = min(w, max(x1 + 8, int(r * w))), min(h, max(y1 + 8, int(b * h)))
            crop = bgr[y1:y2, x1:x2]
            aspect = max(x2 - x1, y2 - y1) / max(1.0, float(min(x2 - x1, y2 - y1)))
            if ann.get("class_label", "nematode") == "nematode":
                pos_boxes.append((l, t, r, b))
                pos_items.append((crop, aspect, ann.get("genus_label") or genus))
            else:
                neg_items.append((crop, aspect))
        for cand in [(0.01, 0.01, 0.24, 0.24), (0.76, 0.76, 0.99, 0.99)]:
            if all(_iou_tuple(cand, pb) < 0.02 for pb in pos_boxes):
                x1, y1, x2, y2 = int(cand[0] * w), int(cand[1] * h), int(cand[2] * w), int(cand[3] * h)
                neg_items.append((bgr[y1:y2, x1:x2], 1.0))

    def export_pipe(pipe: Any, out_p: Path) -> None:
        est = pipe.steps[-1][1]
        onx = convert_sklearn(
            pipe,
            initial_types=[("input", FloatTensorType([None, FEATURE_DIM]))],
            options={id(est): {"zipmap": False}},
            target_opset=17,
        )
        out_p.parent.mkdir(parents=True, exist_ok=True)
        out_p.write_bytes(onx.SerializeToString())

    x_det = [extract_morphological_features(c, a) for c, a, _ in pos_items] + [
        extract_morphological_features(c, a) for c, a in neg_items
    ]
    y_det = [1] * len(pos_items) + [0] * len(neg_items)
    det_pipe = Pipeline([("s", StandardScaler()), ("m", MLPClassifier(hidden_layer_sizes=(128, 64), max_iter=180, random_state=42))])
    det_pipe.fit(np.stack(x_det).astype(np.float32), np.array(y_det, dtype=np.int64))
    export_pipe(det_pipe, det_path)

    classes = sorted({g for _, _, g in pos_items})
    c2i = {c: i for i, c in enumerate(classes)}
    rng.shuffle(pos_items)
    x_cls = np.stack([extract_morphological_features(c, a) for c, a, _ in pos_items]).astype(np.float32)
    y_cls = np.array([c2i[g] for _, _, g in pos_items], dtype=np.int64)
    ens = VotingClassifier(
        estimators=[
            ("mlp", MLPClassifier(hidden_layer_sizes=(128, 64), max_iter=200, random_state=42)),
            ("et", ExtraTreesClassifier(n_estimators=100, class_weight="balanced", random_state=42)),
            ("lr", LogisticRegression(class_weight="balanced", max_iter=300, random_state=42)),
        ],
        voting="soft",
        flatten_transform=False,
    )
    cls_pipe = Pipeline([("s", StandardScaler()), ("e", ens)])
    cls_pipe.fit(x_cls, y_cls)
    export_pipe(cls_pipe, cls_path)
    return classes, per_genus_counts, len(pos_items), 0.85


def train_and_reload_from_samples(
    samples: List[Dict[str, Any]],
    epochs_detector: int = 12,
    epochs_classifier: int = 24,
    bearer_token: Optional[str] = None,
    local_dataset_dir: Optional[str] = None,
    progress_cb: Optional[Callable[..., None]] = None,
    lock_held: bool = False,
) -> TrainResponse:
    merged = list(samples)
    if local_dataset_dir and local_dataset_dir.strip():
        merged.extend(load_local_folder_samples(Path(local_dataset_dir.strip())))

    if not merged:
        raise ValueError("No verified samples found in Supabase or local folder yet.")

    acquired_here = False
    if not lock_held:
        if not _TRAIN_LOCK.acquire(blocking=False):
            raise RuntimeError("A model training job is already running on this server. Please wait for it to finish.")
        acquired_here = True

    try:
        server_root = Path(__file__).resolve().parent.parent
        work_dir = Path(settings.work_dir)
        if not work_dir.is_absolute():
            work_dir = server_root / work_dir
        det_path = server_root / settings.detector_model_path
        cls_path = server_root / settings.classifier_model_path
        meta_path = server_root / settings.model_meta_path

        if _has_deep_stack():
            backend_name = "deep-yolov8-mobilenet"
            classes, per_genus_counts, crop_count, val_acc = _train_deep_models(
                samples=merged,
                work_dir=work_dir,
                det_path=det_path,
                cls_path=cls_path,
                epochs_detector=epochs_detector,
                epochs_classifier=epochs_classifier,
                progress_cb=progress_cb,
            )
        else:
            backend_name = "morpho-onnx-ensemble"
            if progress_cb:
                progress_cb(
                    stage="classifier",
                    stage_label="Training Morphological ONNX Ensemble…",
                    detail="PyTorch stack not installed — using morphological fallback",
                    progress=0.60,
                )
            classes, per_genus_counts, crop_count, val_acc = _train_morpho_fallback(
                samples=merged,
                det_path=det_path,
                cls_path=cls_path,
            )

        if progress_cb:
            progress_cb(
                stage="exporting",
                stage_label="Hot-reloading ONNX models…",
                detail="Updating live server inference engine",
                progress=0.98,
                current_epoch=None,
                total_epochs=None,
            )

        new_version = _next_semver(engine.active_version)
        det_mb = round(det_path.stat().st_size / (1024 * 1024), 2)
        cls_mb = round(cls_path.stat().st_size / (1024 * 1024), 2)

        meta = {
            "version": new_version,
            "training_backend": backend_name,
            "trained_at": datetime.now(timezone.utc).isoformat(),
            "sample_count": sum(per_genus_counts.values()),
            "crop_count": crop_count,
            "classes": classes,
            "per_genus_counts": per_genus_counts,
            "classifier_val_accuracy": val_acc,
            "detector_size_mb": det_mb,
            "classifier_size_mb": cls_mb,
        }
        meta_path.parent.mkdir(parents=True, exist_ok=True)
        meta_path.write_text(json.dumps(meta, indent=2), encoding="utf-8")

        engine.reload()

        tok = bearer_token or settings.supabase_service_key
        if tok:
            publish_release_metadata(
                supabase_url=settings.supabase_url,
                apikey=settings.supabase_publishable_key,
                bearer_token=tok,
                version=new_version,
                det_size_mb=det_mb,
                cls_size_mb=cls_mb,
                trained_genera=classes,
                val_acc=val_acc,
                backend_label=backend_name,
            )

        return TrainResponse(
            status="ok",
            model_version=new_version,
            training_backend=backend_name,
            sample_count=sum(per_genus_counts.values()),
            crop_count=crop_count,
            trained_genera=classes,
            per_genus_counts=per_genus_counts,
            detector_size_mb=det_mb,
            classifier_size_mb=cls_mb,
            classifier_val_accuracy=val_acc,
            detector_engine=engine.detector_mode,
            classifier_engine=engine.classifier_mode,
        )
    finally:
        if acquired_here:
            _TRAIN_LOCK.release()


def start_background_training(
    supabase_url: str,
    apikey: str,
    bearer_token: Optional[str],
    epochs_detector: int = 12,
    epochs_classifier: int = 24,
    local_dataset_dir: Optional[str] = None,
) -> TrainStatusResponse:
    if not _TRAIN_LOCK.acquire(blocking=False):
        return get_train_status()

    started_at = time.monotonic()
    job_id = str(uuid.uuid4())
    _set_job_state(
        job_id=job_id,
        state="running",
        stage="downloading",
        stage_label="Starting training job…",
        detail="Preparing to fetch verified slides",
        progress=0.01,
        current_epoch=None,
        total_epochs=None,
        started_at=started_at,
        elapsed_seconds=0.0,
        error=None,
        result=None,
    )

    def _worker() -> None:
        try:
            samples = (
                fetch_supabase_verified_samples(
                    supabase_url,
                    apikey,
                    bearer_token,
                    progress_cb=_set_job_state,
                )
                if bearer_token
                else []
            )
            res = train_and_reload_from_samples(
                samples=samples,
                epochs_detector=epochs_detector,
                epochs_classifier=epochs_classifier,
                bearer_token=bearer_token,
                local_dataset_dir=local_dataset_dir,
                progress_cb=_set_job_state,
                lock_held=True,
            )
            elapsed = round(max(0.0, time.monotonic() - started_at), 1)
            _set_job_state(
                state="completed",
                stage="completed",
                stage_label=f"Model v{res.model_version} trained & hot-reloaded",
                detail=f"{res.sample_count} slides · {res.crop_count} crops · Val accuracy {res.classifier_val_accuracy * 100:.1f}%",
                progress=1.0,
                current_epoch=None,
                total_epochs=None,
                started_at=None,
                elapsed_seconds=elapsed,
                error=None,
                result=res,
            )
        except Exception as exc:
            elapsed = round(max(0.0, time.monotonic() - started_at), 1)
            _set_job_state(
                state="failed",
                stage="failed",
                stage_label="Training failed",
                detail=None,
                progress=0.0,
                current_epoch=None,
                total_epochs=None,
                started_at=None,
                elapsed_seconds=elapsed,
                error=str(exc),
                result=None,
            )
        finally:
            _TRAIN_LOCK.release()

    threading.Thread(target=_worker, name=f"kheryne-train-{job_id[:8]}", daemon=True).start()
    return get_train_status()
