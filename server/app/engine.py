import json
import os
from typing import Any, Dict, List, Optional, Tuple
import cv2
import numpy as np

try:
    import onnxruntime as ort
except ImportError:
    ort = None

from .config import settings
from .features import extract_morphological_features, propose_nematode_regions
from .schemas import (
    AnalyzeResponse,
    BoxCheckResponse,
    ClassificationPayload,
    DetectionItem,
    NormRect,
    QualityResponse,
    RankScore,
    TraitPayload,
)
from .taxonomy_data import PHILIPPINE_GENERA

_GENUS_LOOKUP: Dict[str, Dict[str, Any]] = {g["name"]: g for g in PHILIPPINE_GENERA}

_IMAGENET_MEAN = np.array([0.485, 0.456, 0.406], dtype=np.float32).reshape(3, 1, 1)
_IMAGENET_STD = np.array([0.229, 0.224, 0.225], dtype=np.float32).reshape(3, 1, 1)


class KheryneMLEngine:
    """Pluggable OpenCV + ONNX Runtime engine supporting Deep YOLOv8 + MobileNetV3 and Morphological-ONNX weights."""

    def __init__(self) -> None:
        self.detector_session = None
        self.classifier_session = None
        self.class_names: List[str] = []
        self.active_version: str = settings.model_version
        self.sample_count: int = 0
        self.reload()

    def reload(self) -> None:
        self.detector_session = self._load_session(settings.detector_model_path)
        self.classifier_session = self._load_session(settings.classifier_model_path)
        self.class_names = []
        self.sample_count = 0
        self.active_version = settings.model_version

        server_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        if self.detector_session is None:
            self.detector_session = self._load_session(os.path.join(server_root, settings.detector_model_path))
        if self.classifier_session is None:
            self.classifier_session = self._load_session(os.path.join(server_root, settings.classifier_model_path))

        for mp in (settings.model_meta_path, os.path.join(server_root, settings.model_meta_path)):
            if os.path.isfile(mp):
                try:
                    with open(mp, "r", encoding="utf-8") as fh:
                        meta = json.load(fh)
                    if isinstance(meta.get("classes"), list):
                        self.class_names = [str(c) for c in meta["classes"]]
                    if meta.get("version"):
                        self.active_version = str(meta["version"])
                    if meta.get("sample_count") is not None:
                        self.sample_count = int(meta["sample_count"])
                    break
                except Exception:
                    pass

        if not self.class_names and self.classifier_session is not None:
            self.class_names = [g["name"] for g in PHILIPPINE_GENERA]

    @staticmethod
    def _load_session(path: str):
        if ort is not None and os.path.isfile(path):
            return ort.InferenceSession(path, providers=["CPUExecutionProvider"])
        return None

    @property
    def detector_mode(self) -> str:
        if self.detector_session is None:
            return "opencv-morphological"
        inp_shape = self.detector_session.get_inputs()[0].shape
        return "yolov8-onnx" if len(inp_shape) == 4 else "onnx"

    @property
    def classifier_mode(self) -> str:
        return "onnx" if self.classifier_session is not None else "untrained"

    @staticmethod
    def decode_image(raw_bytes: bytes) -> np.ndarray:
        arr = np.frombuffer(raw_bytes, dtype=np.uint8)
        img = cv2.imdecode(arr, cv2.IMREAD_COLOR)
        if img is None:
            raise ValueError("Unsupported or corrupted image bytes.")
        return img

    def evaluate_quality(self, bgr: np.ndarray) -> QualityResponse:
        gray = cv2.cvtColor(bgr, cv2.COLOR_BGR2GRAY)
        focus_var = float(cv2.Laplacian(gray, cv2.CV_64F).var())
        mean_lum = float(np.mean(gray))
        return QualityResponse(
            blurry=focus_var < 35.0,
            dark=mean_lum < 50.0,
            focus_score=round(min(focus_var / 250.0, 1.0), 3),
            brightness_score=round(mean_lum / 255.0, 3),
        )

    @staticmethod
    def _crop(bgr: np.ndarray, rect: Optional[NormRect]) -> np.ndarray:
        if rect is None:
            return bgr
        h, w = bgr.shape[:2]
        x1 = max(0, min(w - 2, int(rect.left * w)))
        y1 = max(0, min(h - 2, int(rect.top * h)))
        x2 = max(x1 + 2, min(w, int(rect.right * w)))
        y2 = max(y1 + 2, min(h, int(rect.bottom * h)))
        return bgr[y1:y2, x1:x2]

    @staticmethod
    def _rect_aspect(bgr: np.ndarray, rect: Optional[NormRect]) -> float:
        h, w = bgr.shape[:2]
        if rect is None:
            return float(max(w, h)) / float(max(min(w, h), 1))
        bw = max(1.0, (rect.right - rect.left) * w)
        bh = max(1.0, (rect.bottom - rect.top) * h)
        return float(max(bw, bh)) / float(max(min(bw, bh), 1.0))

    @staticmethod
    def _suppress_nested_detections(items: List[DetectionItem], contain_thresh: float = 0.62) -> List[DetectionItem]:
        """Drops duplicate or smaller interior/nested boxes (e.g. inside a coiled Helicotylenchus)."""
        if len(items) <= 1:
            return items
        ordered = sorted(
            items,
            key=lambda d: d.confidence * (((d.rect.right - d.rect.left) * (d.rect.bottom - d.rect.top)) ** 0.12),
            reverse=True,
        )
        kept: List[DetectionItem] = []
        for cand in ordered:
            ca = max(1e-6, (cand.rect.right - cand.rect.left) * (cand.rect.bottom - cand.rect.top))
            drop = False
            for k in kept:
                ka = max(1e-6, (k.rect.right - k.rect.left) * (k.rect.bottom - k.rect.top))
                ix1 = max(cand.rect.left, k.rect.left)
                iy1 = max(cand.rect.top, k.rect.top)
                ix2 = min(cand.rect.right, k.rect.right)
                iy2 = min(cand.rect.bottom, k.rect.bottom)
                inter = max(0.0, ix2 - ix1) * max(0.0, iy2 - iy1)
                io_min = inter / min(ca, ka)
                iou = inter / (ca + ka - inter + 1e-6)
                if io_min >= contain_thresh or iou >= 0.40:
                    drop = True
                    break
            if not drop:
                kept.append(DetectionItem(id=f"ai-{len(kept)}", rect=cand.rect, kind=cand.kind, confidence=cand.confidence))
        return kept

    def _score_detector_feature_batch(self, feats: np.ndarray) -> np.ndarray:
        inp_name = self.detector_session.get_inputs()[0].name
        outputs = self.detector_session.run(None, {inp_name: feats.astype(np.float32)})
        if len(outputs) >= 2 and isinstance(outputs[1], np.ndarray) and outputs[1].ndim == 2:
            probs = outputs[1]
            return probs[:, 1] if probs.shape[1] > 1 else probs[:, 0]
        arr = np.asarray(outputs[0], dtype=np.float32)
        if arr.ndim == 2 and arr.shape[1] >= 2:
            return arr[:, 1]
        return arr.reshape(-1)

    def _run_yolo_4d_detector(self, bgr: np.ndarray, conf_thresh: float = 0.28) -> List[DetectionItem]:
        inp_meta = self.detector_session.get_inputs()[0]
        raw_dim = inp_meta.shape[2] if len(inp_meta.shape) >= 4 else 448
        img_sz = int(raw_dim) if isinstance(raw_dim, int) and raw_dim > 0 else 448
        resized = cv2.resize(bgr, (img_sz, img_sz))
        blob = resized[:, :, ::-1].transpose(2, 0, 1).astype(np.float32) / 255.0
        raw_out = self.detector_session.run(None, {inp_meta.name: blob[None, ...]})[0]
        preds = np.squeeze(raw_out)
        if preds.ndim != 2:
            return []
        if preds.shape[0] < preds.shape[1] and preds.shape[0] <= 64:
            preds = preds.T
        if preds.shape[1] < 5:
            return []

        xywh = preds[:, :4]
        class_scores = preds[:, 4:]
        nematode_scores = class_scores[:, 0]
        keep_mask = nematode_scores >= conf_thresh
        if class_scores.shape[1] > 1:
            debris_scores = np.max(class_scores[:, 1:], axis=1)
            keep_mask = keep_mask & (nematode_scores > debris_scores * 1.15)

        filtered_xywh = xywh[keep_mask]
        filtered_scores = nematode_scores[keep_mask]
        if len(filtered_scores) == 0:
            return []

        boxes_px = [[int(cx - bw / 2), int(cy - bh / 2), int(bw), int(bh)] for cx, cy, bw, bh in filtered_xywh]
        scores_list = [float(s) for s in filtered_scores]
        indices = cv2.dnn.NMSBoxes(boxes_px, scores_list, conf_thresh, 0.42)
        if len(indices) == 0:
            return []

        raw_items: List[DetectionItem] = []
        scale_f = float(img_sz)
        for rank, idx in enumerate(np.array(indices).flatten()[:10]):
            x, y, bw, bh = boxes_px[int(idx)]
            x1 = max(0.0, min(0.99, x / scale_f))
            y1 = max(0.0, min(0.99, y / scale_f))
            x2 = max(x1 + 0.01, min(1.0, (x + bw) / scale_f))
            y2 = max(y1 + 0.01, min(1.0, (y + bh) / scale_f))
            raw_items.append(
                DetectionItem(
                    id=f"ai-{rank}",
                    rect=NormRect(left=x1, top=y1, right=x2, bottom=y2),
                    kind="ai",
                    confidence=min(0.99, round(scores_list[int(idx)], 3)),
                )
            )
        return self._suppress_nested_detections(raw_items)[:6]

    def detect_candidates(self, bgr: np.ndarray) -> List[DetectionItem]:
        if self.detector_session is not None:
            inp_shape = self.detector_session.get_inputs()[0].shape
            if len(inp_shape) == 4:
                yolo_boxes = self._run_yolo_4d_detector(bgr, conf_thresh=0.28)
                if yolo_boxes:
                    return yolo_boxes
            else:
                proposals = propose_nematode_regions(bgr, max_proposals=8)
                if proposals:
                    feats = []
                    rects = []
                    heuristics = []
                    for l, t, r, b, h_sc in proposals:
                        nr = NormRect(left=l, top=t, right=r, bottom=b)
                        crop = self._crop(bgr, nr)
                        feats.append(extract_morphological_features(crop, self._rect_aspect(bgr, nr)))
                        rects.append(nr)
                        heuristics.append(h_sc)
                    onnx_probs = self._score_detector_feature_batch(np.stack(feats, axis=0))
                    raw_items: List[DetectionItem] = []
                    for rank, (nr, p_onnx, h_sc) in enumerate(zip(rects, onnx_probs, heuristics)):
                        combined = float(0.78 * float(p_onnx) + 0.22 * float(h_sc))
                        if combined >= 0.48:
                            raw_items.append(
                                DetectionItem(
                                    id=f"ai-{rank}",
                                    rect=nr,
                                    kind="ai",
                                    confidence=min(0.99, round(combined, 3)),
                                )
                            )
                    if raw_items:
                        return self._suppress_nested_detections(raw_items)[:5]

        proposals = propose_nematode_regions(bgr, max_proposals=4)
        return self._suppress_nested_detections(
            [
                DetectionItem(
                    id=f"ai-{idx}",
                    rect=NormRect(left=l, top=t, right=r, bottom=b),
                    kind="ai",
                    confidence=round(sc, 2),
                )
                for idx, (l, t, r, b, sc) in enumerate(proposals)
            ]
        )

    @staticmethod
    def _inspect_crop_morphology(crop: np.ndarray) -> Dict[str, Any]:
        """Evaluates whether a cropped ROI contains a complete worm, a truncated/partial worm segment, or debris."""
        ch, cw = crop.shape[:2]
        if ch < 8 or cw < 8:
            return {"tubular": False, "border_cut": False, "continuity": 0.0, "elongation": 1.0}

        gray = cv2.cvtColor(crop, cv2.COLOR_BGR2GRAY).astype(np.float32)
        ksize = max(15, (min(ch, cw) // 3) | 1)
        illum = cv2.GaussianBlur(gray, (ksize, ksize), 0)
        # Also compare against global crop median in case a tight box covers mostly dark worm body
        bg_ref = np.maximum(illum, float(np.percentile(gray, 78)))
        diff = np.clip(bg_ref - gray, 0.0, 255.0)
        if float(diff.max()) <= 4.0:
            return {"tubular": False, "border_cut": False, "continuity": 0.0, "elongation": 1.0}

        norm_u8 = (diff / (float(np.percentile(diff, 99.0)) + 1e-5) * 255.0).clip(0, 255).astype(np.uint8)
        _, raw_bin = cv2.threshold(norm_u8, 0, 255, cv2.THRESH_BINARY + cv2.THRESH_OTSU)
        k_open = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))
        clean = cv2.morphologyEx(raw_bin, cv2.MORPH_OPEN, k_open, iterations=1)

        fg_px = int(np.count_nonzero(clean))
        fg_ratio = fg_px / float(max(1, ch * cw))
        if fg_px < 20 or fg_ratio < 0.02 or fg_ratio > 0.78:
            return {"tubular": False, "border_cut": False, "continuity": 0.0, "elongation": 1.0}

        num_cc, labels, stats, _ = cv2.connectedComponentsWithStats(clean, connectivity=8)
        if num_cc <= 1:
            return {"tubular": False, "border_cut": False, "continuity": 0.0, "elongation": 1.0}

        order_cc = sorted(range(1, num_cc), key=lambda i: int(stats[i, cv2.CC_STAT_AREA]), reverse=True)
        main_idx = order_cc[0]
        top2_area = sum(int(stats[i, cv2.CC_STAT_AREA]) for i in order_cc[:2])
        continuity = float(top2_area) / float(max(fg_px, 1))

        main_mask = (labels == main_idx).astype(np.uint8) * 255
        contours, _ = cv2.findContours(main_mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        if not contours:
            return {"tubular": False, "border_cut": False, "continuity": continuity, "elongation": 1.0}

        cnt = max(contours, key=cv2.contourArea)
        area = float(cv2.contourArea(cnt))
        (_, _), (rw, rh), _ = cv2.minAreaRect(cnt)
        elongation = max(rw, rh) / max(min(rw, rh), 1.0)
        hull_area = max(float(cv2.contourArea(cv2.convexHull(cnt))), 1.0)
        solidity = area / hull_area

        # Count how strongly the main tubular body is sliced off by the crop borders
        margin = max(2, int(min(ch, cw) * 0.025))
        top_cut = int(np.count_nonzero(main_mask[:margin, :]))
        bot_cut = int(np.count_nonzero(main_mask[ch - margin :, :]))
        left_cut = int(np.count_nonzero(main_mask[:, :margin]))
        right_cut = int(np.count_nonzero(main_mask[:, cw - margin :]))
        min_cut_px = max(6, margin * 3)
        cuts = sum(1 for c_px in (top_cut, bot_cut, left_cut, right_cut) if c_px >= min_cut_px)

        tubular = continuity >= 0.42 and elongation >= 1.75 and not (elongation < 2.1 and solidity > 0.84)
        return {
            "tubular": tubular,
            "border_cut": cuts >= 1,
            "double_cut": cuts >= 2,
            "continuity": continuity,
            "elongation": elongation,
        }

    def check_box(self, bgr: np.ndarray, rect: NormRect) -> BoxCheckResponse:
        crop = self._crop(bgr, rect)
        gray = cv2.cvtColor(crop, cv2.COLOR_BGR2GRAY)
        edges = cv2.Canny(gray, 30, 105)
        edge_density = float(np.count_nonzero(edges)) / max(gray.size, 1)
        std_contrast = float(np.std(gray))

        if std_contrast < 5.5 or edge_density < 0.0025:
            return BoxCheckResponse(
                is_nematode=False,
                status="not_nematode",
                confidence=0.88,
                reason="Empty slide / background",
                engine=self.detector_mode,
            )

        if edge_density > 0.45:
            return BoxCheckResponse(
                is_nematode=False,
                status="not_nematode",
                confidence=0.79,
                reason="Dense root tissue",
                engine=self.detector_mode,
            )

        morph = self._inspect_crop_morphology(crop)

        # Gather whole-slide worm candidates (both YOLOv8 if loaded and illumination-invariant worm contours)
        slide_worms: List[Tuple[NormRect, float]] = []
        if self.detector_session is not None and len(self.detector_session.get_inputs()[0].shape) == 4:
            for d in self._run_yolo_4d_detector(bgr, conf_thresh=0.18):
                slide_worms.append((d.rect, d.confidence))
        for l, t, r, b, sc in propose_nematode_regions(bgr, max_proposals=6):
            slide_worms.append((NormRect(left=l, top=t, right=r, bottom=b), sc))

        ra = max(1e-6, (rect.right - rect.left) * (rect.bottom - rect.top))
        best_iou = 0.0
        best_worm_cov = 0.0  # fraction of full worm covered by user's box
        best_box_occ = 0.0   # fraction of user's box overlapping a full worm
        best_sc = 0.0

        for wr, wsc in slide_worms:
            wa = max(1e-6, (wr.right - wr.left) * (wr.bottom - wr.top))
            ix1, iy1 = max(rect.left, wr.left), max(rect.top, wr.top)
            ix2, iy2 = min(rect.right, wr.right), min(rect.bottom, wr.bottom)
            inter = max(0.0, ix2 - ix1) * max(0.0, iy2 - iy1)
            if inter <= 0.0:
                continue
            iou = inter / (ra + wa - inter + 1e-6)
            w_cov = inter / wa
            b_occ = inter / ra
            if iou > best_iou:
                best_iou = iou
                best_sc = wsc
            if w_cov > best_worm_cov:
                best_worm_cov = w_cov
            if b_occ > best_box_occ:
                best_box_occ = b_occ

        # Case 1: Box encloses a complete head-to-tail nematode on the slide
        if (best_iou >= 0.45 or (best_worm_cov >= 0.70 and best_box_occ >= 0.22)) and not morph.get("double_cut", False):
            return BoxCheckResponse(
                is_nematode=True,
                status="nematode",
                confidence=min(0.99, round(max(0.78, best_sc), 2)),
                reason=None,
                engine=self.detector_mode,
            )

        # Case 2: Box captures a partial section of a real worm on the slide (e.g. head-only, mid-body, or tail-tip)
        if (best_box_occ >= 0.14 or best_worm_cov >= 0.10) and best_worm_cov < 0.70 and morph["tubular"]:
            return BoxCheckResponse(
                is_nematode=False,
                status="possible_nematode",
                confidence=0.62,
                reason="Partial nematode view — complete head-to-tail view needed for automatic analysis.",
                engine=self.detector_mode,
            )

        # Case 3: Morphologically tubular nematode structure inside the crop, but truncated by the box border
        if morph["tubular"] and morph["border_cut"]:
            return BoxCheckResponse(
                is_nematode=False,
                status="possible_nematode",
                confidence=0.58,
                reason="Partial nematode view — worm body extends past box edge; full head-to-tail view needed.",
                engine=self.detector_mode,
            )

        # Case 4: 2D feature ONNX detector if loaded
        if self.detector_session is not None and len(self.detector_session.get_inputs()[0].shape) == 2:
            feat = extract_morphological_features(crop, self._rect_aspect(bgr, rect))[None, :]
            prob = float(self._score_detector_feature_batch(feat)[0])
            if prob >= 0.55 and not morph["border_cut"]:
                return BoxCheckResponse(
                    is_nematode=True,
                    status="nematode",
                    confidence=min(0.99, round(prob, 2)),
                    reason=None,
                    engine=self.detector_mode,
                )
            if prob >= 0.32 or morph["tubular"]:
                return BoxCheckResponse(
                    is_nematode=False,
                    status="possible_nematode",
                    confidence=round(max(0.45, prob), 2),
                    reason="Possible nematode — clearer, complete head-to-tail view needed.",
                    engine=self.detector_mode,
                )

        # Case 5: Clean full tubular worm not caught by slide proposer vs scattered debris specks
        if morph["tubular"] and not morph["border_cut"] and morph["elongation"] >= 2.2:
            conf = min(0.92, round(0.74 + min(std_contrast / 180.0, 0.16), 2))
            return BoxCheckResponse(
                is_nematode=True,
                status="nematode",
                confidence=conf,
                reason=None,
                engine=self.detector_mode,
            )

        if morph["continuity"] >= 0.48 and morph["elongation"] >= 1.55:
            return BoxCheckResponse(
                is_nematode=False,
                status="possible_nematode",
                confidence=0.52,
                reason="Possible nematode structure — clearer, complete head-to-tail view needed.",
                engine=self.detector_mode,
            )

        return BoxCheckResponse(
            is_nematode=False,
            status="not_nematode",
            confidence=0.84,
            reason="Not a nematode / debris",
            engine=self.detector_mode,
        )

    @staticmethod
    def _genus_metadata(genus_name: str) -> Dict[str, Any]:
        if genus_name in _GENUS_LOOKUP:
            return _GENUS_LOOKUP[genus_name]
        return {
            "name": genus_name,
            "family": "Criconematidae" if "criconem" in genus_name.lower() else "Pratylenchidae",
            "order": "Rhabditida",
            "vulva_pct": 0.80,
            "similar": [],
            "traits": [],
        }

    def analyze(self, bgr: np.ndarray, rect: Optional[NormRect] = None) -> AnalyzeResponse:
        if self.classifier_session is None or not self.class_names:
            raise RuntimeError(
                "Genus classifier weights (models/classifier.onnx) are not loaded on the server yet. "
                "Open Lab dataset → Dataset stats and click 'Train & Reload AI Model'."
            )

        crop = self._crop(bgr, rect)
        inp_meta = self.classifier_session.get_inputs()[0]

        if len(inp_meta.shape) == 4:
            # Test-time augmentation across original + horizontal flip for CNN stability
            batches = []
            for variant in (crop, cv2.flip(crop, 1)):
                resized = cv2.resize(variant, (224, 224))
                rgb = resized[:, :, ::-1].astype(np.float32) / 255.0
                batches.append((rgb.transpose(2, 0, 1) - _IMAGENET_MEAN) / _IMAGENET_STD)
            logits_list = [
                np.squeeze(self.classifier_session.run(None, {inp_meta.name: b[None, ...]})[0])
                for b in batches
            ]
            logits = np.mean(np.stack(logits_list, axis=0), axis=0)
            if logits.ndim == 0:
                logits = np.array([float(logits)], dtype=np.float32)
            exp = np.exp(logits - np.max(logits))
            probs = exp / np.sum(exp)
        else:
            aspect = self._rect_aspect(bgr, rect)
            f_orig = extract_morphological_features(crop, aspect)
            f_flip = extract_morphological_features(cv2.flip(crop, 1), aspect)
            batch = np.stack([f_orig, f_flip], axis=0).astype(np.float32)
            outputs = self.classifier_session.run(None, {inp_meta.name: batch})
            if len(outputs) >= 2 and isinstance(outputs[1], np.ndarray) and outputs[1].ndim == 2:
                probs = np.mean(outputs[1], axis=0).astype(np.float32)
            else:
                raw = np.mean(np.asarray(outputs[0], dtype=np.float32), axis=0).reshape(-1)
                exp = np.exp(raw - np.max(raw))
                probs = exp / np.sum(exp)

        probs = probs / max(float(np.sum(probs)), 1e-6)
        ranked_indices = np.argsort(probs)[::-1]
        top_idx = int(ranked_indices[0])
        genus_name = self.class_names[top_idx] if top_idx < len(self.class_names) else self.class_names[0]
        genus_conf = round(min(0.99, float(probs[top_idx])), 3)

        info = self._genus_metadata(genus_name)
        family_conf = round(min(0.98, max(genus_conf + 0.08, 0.76)), 2)
        order_conf = round(min(0.99, max(family_conf + 0.04, 0.90)), 2)

        runners: List[RankScore] = []
        for idx in ranked_indices[1:3]:
            idx_int = int(idx)
            if idx_int < len(self.class_names):
                runners.append(
                    RankScore(
                        rank="genus",
                        name=self.class_names[idx_int],
                        confidence=round(max(0.01, float(probs[idx_int])), 3),
                    )
                )

        if len(runners) < 2:
            existing_names = {genus_name, *(r.name for r in runners)}
            rem = max(0.03, 1.0 - genus_conf)
            for sim_name in info.get("similar", []):
                if sim_name not in existing_names and len(runners) < 2:
                    runners.append(
                        RankScore(
                            rank="genus",
                            name=sim_name,
                            confidence=round(max(0.01, rem * 0.25), 3),
                        )
                    )

        v = float(info.get("vulva_pct", 0.80))
        regions = {
            "head": NormRect(left=0.02, top=0.30, right=0.10, bottom=0.70),
            "stylet": NormRect(left=0.05, top=0.38, right=0.16, bottom=0.62),
            "esophagus": NormRect(left=0.15, top=0.30, right=0.33, bottom=0.70),
            "vulva": NormRect(
                left=max(0.0, v * 0.92 - 0.04),
                top=0.34,
                right=min(1.0, v * 0.92 + 0.04),
                bottom=0.72,
            ),
            "tail": NormRect(left=0.86, top=0.32, right=0.99, bottom=0.68),
        }
        return AnalyzeResponse(
            classification=ClassificationPayload(
                order=RankScore(rank="order", name=info["order"], confidence=order_conf),
                family=RankScore(rank="family", name=info["family"], confidence=family_conf),
                genus=RankScore(rank="genus", name=info["name"], confidence=genus_conf),
                runners_up=runners,
            ),
            traits=[TraitPayload(**t) for t in info.get("traits", [])],
            regions=regions,
            engine=self.classifier_mode,
            model_version=self.active_version,
        )


engine = KheryneMLEngine()
