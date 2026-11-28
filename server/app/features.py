from typing import List, Tuple
import cv2
import numpy as np


_HOG = cv2.HOGDescriptor((64, 64), (16, 16), (8, 8), (8, 8), 9) if hasattr(cv2, "HOGDescriptor") else None
FEATURE_DIM = 1860


def _compute_hog_1764(patch_64: np.ndarray) -> np.ndarray:
    if _HOG is not None:
        return _HOG.compute(patch_64).reshape(-1).astype(np.float32)
    # Pure OpenCV 4/5 compatible 7x7 overlapping 16x16 blocks x 4 cells x 9 orientation bins = 1764 dims
    f = patch_64.astype(np.float32) / 255.0
    gx = cv2.Sobel(f, cv2.CV_32F, 1, 0, ksize=1)
    gy = cv2.Sobel(f, cv2.CV_32F, 0, 1, ksize=1)
    mag, ang = cv2.cartToPolar(gx, gy, angleInDegrees=True)
    ang = ang % 180.0
    cells = np.zeros((8, 8, 9), dtype=np.float32)
    for cy in range(8):
        for cx in range(8):
            m_cell = mag[cy * 8 : (cy + 1) * 8, cx * 8 : (cx + 1) * 8].reshape(-1)
            a_cell = ang[cy * 8 : (cy + 1) * 8, cx * 8 : (cx + 1) * 8].reshape(-1)
            hist, _ = np.histogram(a_cell, bins=9, range=(0.0, 180.0), weights=m_cell)
            cells[cy, cx] = hist
    blocks = []
    for by in range(7):
        for bx in range(7):
            blk = cells[by : by + 2, bx : bx + 2].reshape(-1)
            blocks.append(blk / (np.linalg.norm(blk) + 1e-5))
    return np.concatenate(blocks).astype(np.float32)


def propose_nematode_regions(bgr: np.ndarray, max_proposals: int = 8) -> List[Tuple[float, float, float, float, float]]:
    """
    Illumination-invariant brightfield microscope region proposer with
    droplet/bubble-trail rejection and nested-contour filtering.
    """
    h, w = bgr.shape[:2]
    scale = 640.0 / max(h, w)
    if scale < 1.0:
        work = cv2.resize(bgr, (max(32, int(w * scale)), max(32, int(h * scale))))
    else:
        work = bgr
    wh, ww = work.shape[:2]

    gray = cv2.cvtColor(work, cv2.COLOR_BGR2GRAY).astype(np.float32)
    ksize = max(31, (min(wh, ww) // 7) | 1)
    illum = cv2.GaussianBlur(gray, (ksize, ksize), 0)
    diff = np.clip(illum - gray, 0.0, 255.0)
    if float(diff.max()) > 1.0:
        norm_diff = (diff / (float(np.percentile(diff, 99.5)) + 1e-5) * 255.0).clip(0, 255).astype(np.uint8)
    else:
        norm_diff = diff.astype(np.uint8)

    gx = cv2.Sobel(gray, cv2.CV_32F, 1, 0, ksize=3)
    gy = cv2.Sobel(gray, cv2.CV_32F, 0, 1, ksize=3)
    grad = cv2.magnitude(gx, gy)
    grad_u8 = np.clip(grad / (float(np.percentile(grad, 99.2)) + 1e-5) * 255.0, 0, 255).astype(np.uint8)

    fused = cv2.addWeighted(norm_diff, 0.68, grad_u8, 0.32, 0)
    blurred = cv2.GaussianBlur(fused, (5, 5), 0)
    _, raw_binary = cv2.threshold(blurred, 0, 255, cv2.THRESH_BINARY + cv2.THRESH_OTSU)

    # Remove 1-2px isolated dust/droplet specks BEFORE morphological closing
    k_despeckle = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))
    clean_raw = cv2.morphologyEx(raw_binary, cv2.MORPH_OPEN, k_despeckle, iterations=1)

    # Close across coarse annules of ring nematodes
    k_close = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (9, 9))
    k_open = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (5, 5))
    mask = cv2.morphologyEx(clean_raw, cv2.MORPH_CLOSE, k_close, iterations=2)
    mask = cv2.morphologyEx(mask, cv2.MORPH_OPEN, k_open, iterations=1)

    contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
    img_area = float(wh * ww)
    raw_proposals: List[Tuple[float, float, float, float, float, float]] = []

    for c in contours:
        area = float(cv2.contourArea(c))
        if area < img_area * 0.0012 or area > img_area * 0.70:
            continue
        x, y, bw, bh = cv2.boundingRect(c)

        # Reject corner vignette artifacts hugging outer borders
        touches_x = x <= 2 or (x + bw) >= (ww - 2)
        touches_y = y <= 2 or (y + bh) >= (wh - 2)
        if touches_x and touches_y and (bw * bh) < img_area * 0.14:
            continue
        # Reject tiny strips cut off at a single border (e.g. top-edge glare/droplet)
        if (y <= 1 or (y + bh) >= ww - 1) and (bw * bh) < img_area * 0.015:
            continue

        # Continuity check on pre-closed mask:
        # A real nematode body has 1-2 dominant connected components before closing;
        # a water-droplet / bubble streak is a scatter of many tiny disconnected dots.
        roi_raw = clean_raw[y : y + bh, x : x + bw]
        total_raw_fg = int(np.count_nonzero(roi_raw))
        bbox_px = max(1, bw * bh)
        if total_raw_fg < max(24, int(img_area * 0.0004)):
            continue
        if (total_raw_fg / float(bbox_px)) < 0.032:
            continue

        num_cc, _, stats, _ = cv2.connectedComponentsWithStats(roi_raw, connectivity=8)
        if num_cc <= 1:
            continue
        cc_areas = sorted([int(stats[i, cv2.CC_STAT_AREA]) for i in range(1, num_cc)], reverse=True)
        top2_sum = sum(cc_areas[:2])
        continuity = float(top2_sum) / float(max(total_raw_fg, 1))
        # Droplet chains have low continuity (< 0.35) and many tiny specks
        if continuity < 0.38 or cc_areas[0] < max(20, int(img_area * 0.0003)):
            continue

        rect_min = cv2.minAreaRect(c)
        rw, rh = rect_min[1]
        short_side = max(min(rw, rh), 1.0)
        long_side = max(rw, rh)
        elongation = long_side / short_side
        # Coiled spiral nematodes (Helicotylenchus) can have compact outer bounding boxes (~1.15+),
        # but compact dark dirt chunks have high solid fill (> 0.65) and low perimeter-to-area complexity.
        solidity = area / max(float(cv2.contourArea(cv2.convexHull(c))), 1.0)
        if elongation < 1.35 and solidity > 0.78:
            # Compact solid blob = soil/root debris chunk rather than a coiled tubular worm
            continue

        pad_x = int(bw * 0.05) + 3
        pad_y = int(bh * 0.05) + 3
        l = max(0.0, (x - pad_x) / ww)
        t = max(0.0, (y - pad_y) / wh)
        r = min(1.0, (x + bw + pad_x) / ww)
        b = min(1.0, (y + bh + pad_y) / wh)

        roi_diff = float(np.mean(norm_diff[y : y + bh, x : x + bw])) / 255.0
        score = min(
            0.96,
            0.40 + min(elongation / 14.0, 0.22) + min(continuity * 0.22, 0.20) + min(roi_diff * 0.35, 0.16),
        )
        rank_weight = area * continuity * (0.5 + min(elongation, 4.0) * 0.25) * (0.4 + roi_diff)
        raw_proposals.append((rank_weight, l, t, r, b, score))

    raw_proposals.sort(key=lambda item: item[0], reverse=True)

    # Suppress nested / contained boxes (e.g. droplet artifact inside the coil of Helicotylenchus)
    kept: List[Tuple[float, float, float, float, float]] = []
    for _, l, t, r, b, sc in raw_proposals:
        area_cur = max(1e-6, (r - l) * (b - t))
        nested = False
        for kl, kt, kr, kb, _ in kept:
            ix1, iy1 = max(l, kl), max(t, kt)
            ix2, iy2 = min(r, kr), min(b, kb)
            inter = max(0.0, ix2 - ix1) * max(0.0, iy2 - iy1)
            area_k = max(1e-6, (kr - kl) * (kb - kt))
            io_min = inter / min(area_cur, area_k)
            iou = inter / (area_cur + area_k - inter + 1e-6)
            if io_min >= 0.60 or iou >= 0.40:
                nested = True
                break
        if not nested:
            kept.append((l, t, r, b, sc))
            if len(kept) >= max_proposals:
                break

    return kept


def extract_morphological_features(crop_bgr: np.ndarray, rect_aspect: float = 1.0) -> np.ndarray:
    if crop_bgr is None or crop_bgr.size == 0:
        return np.zeros(FEATURE_DIM, dtype=np.float32)

    ch, cw = crop_bgr.shape[:2]
    raw_ratio = float(max(cw, ch)) / float(max(min(cw, ch), 1))

    if cw > ch:
        oriented = cv2.rotate(crop_bgr, cv2.ROTATE_90_CLOCKWISE)
    else:
        oriented = crop_bgr

    gray = cv2.cvtColor(oriented, cv2.COLOR_BGR2GRAY)
    clahe = cv2.createCLAHE(clipLimit=2.2, tileGridSize=(4, 4)).apply(gray)

    hog_patch = cv2.resize(clahe, (64, 64), interpolation=cv2.INTER_AREA)
    hog_vec = _compute_hog_1764(hog_patch)

    tex_patch = cv2.resize(clahe, (64, 128), interpolation=cv2.INTER_AREA).astype(np.float32) / 255.0
    axial_profile = np.mean(tex_patch[:, 16:48], axis=1) - np.mean(tex_patch[:, 16:48])
    fft_mag = np.abs(np.fft.rfft(axial_profile))[1:17]
    fft_mag = fft_mag / (np.linalg.norm(fft_mag) + 1e-6)

    gx = cv2.Sobel(tex_patch, cv2.CV_32F, 1, 0, ksize=3)
    gy = cv2.Sobel(tex_patch, cv2.CV_32F, 0, 1, ksize=3)
    mag, ang = cv2.cartToPolar(gx, gy, angleInDegrees=True)
    ang_hist, _ = np.histogram(ang, bins=16, range=(0.0, 360.0), weights=mag)
    ang_hist = (ang_hist / (np.sum(ang_hist) + 1e-6)).astype(np.float32)

    lap = np.abs(cv2.Laplacian(tex_patch, cv2.CV_32F, ksize=3))
    lap_hist, _ = np.histogram(lap, bins=16, range=(0.0, 1.5))
    lap_hist = (lap_hist / (np.sum(lap_hist) + 1e-6)).astype(np.float32)

    inv_u8 = 255 - cv2.resize(clahe, (96, 96), interpolation=cv2.INTER_AREA)
    _, mask = cv2.threshold(inv_u8, 0, 255, cv2.THRESH_BINARY + cv2.THRESH_OTSU)
    occupancy = float(np.count_nonzero(mask)) / float(mask.size)
    moments = cv2.moments(mask)
    hu = cv2.HuMoments(moments).reshape(-1)
    hu_log = (-np.sign(hu) * np.log10(np.abs(hu) + 1e-12)).astype(np.float32)

    slice_widths = []
    for s_idx in range(5):
        r0 = int(s_idx * 96 / 5)
        r1 = int((s_idx + 1) * 96 / 5)
        row_occ = np.mean(mask[r0:r1, :] > 0, axis=1)
        slice_widths.append(float(np.percentile(row_occ, 75)))

    grid_std = []
    grid_mean = []
    for gy_i in range(4):
        for gx_i in range(4):
            cell = tex_patch[gy_i * 32 : (gy_i + 1) * 32, gx_i * 16 : (gx_i + 1) * 16]
            grid_mean.append(float(np.mean(cell)))
            grid_std.append(float(np.std(cell)))

    geom = np.array(
        [
            min(raw_ratio / 10.0, 2.0),
            min(float(rect_aspect) / 10.0, 2.0),
            occupancy,
            float(np.std(tex_patch)),
            *slice_widths,
            *hu_log.tolist(),
            *grid_mean,
            *grid_std,
        ],
        dtype=np.float32,
    )

    vec = np.concatenate([hog_vec, fft_mag.astype(np.float32), ang_hist, lap_hist, geom]).astype(np.float32)
    return np.nan_to_num(vec, nan=0.0, posinf=2.0, neginf=-2.0)
