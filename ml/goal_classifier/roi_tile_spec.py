"""2차 골/노골 분류기용 Rim-ROI 4×4 시공간 몽타주 규격 모듈.

iOS `RimGoalClassifierService.swift`와 100% 동일한 규격을 공유한다:
- 단일 타일 크기: 96×96 RGB/BGR
- 그리드 구성: 4×4 (총 16프레임 → 384×384 이미지)
- 시간 오프셋: 첫 림 접근 시각 기준 -0.20초 ~ +1.00초 (림 맞고 튕긴 뒤 골 포함)
- 림 주변 크롭(OpenCV 좌상단 원점 픽셀 기준):
  - 가로: [rim_cx - 1.60 * rw, rim_cx + 1.60 * rw]
  - 세로: [rim_cy - 1.30 * rw (림 위), rim_cy + 1.90 * rw (그물 아래)]
"""

from __future__ import annotations

from typing import Sequence

import cv2
import numpy as np

TILE_SIZE = 96
GRID_SIZE = 4
IMAGE_SIZE = TILE_SIZE * GRID_SIZE  # 384

TIME_OFFSETS_SEC: tuple[float, ...] = (
    -0.20, -0.12, -0.06, 0.00,
     0.05,  0.10,  0.16, 0.22,
     0.30,  0.38,  0.48, 0.58,
     0.68,  0.78,  0.88, 1.00,
)


def rim_top_plane_center(x1: float, y1: float, x2: float, y2: float) -> tuple[float, float, float]:
    """YOLO `rim` 박스(OpenCV 좌상단 원점)를 철제 림 평면 중심 (cx, cy, width)으로 보정한다."""
    w = max(x2 - x1, 1.0)
    h = max(y2 - y1, 1.0)
    cx = (x1 + x2) * 0.5
    if h > w * 0.65:
        top_offset = min(h * 0.16, w * 0.28)
        cy = y1 + top_offset
    else:
        cy = (y1 + y2) * 0.5
    return cx, cy, w


def crop_rim_roi(
    frame_bgr: np.ndarray,
    rim_cx_px: float,
    rim_cy_px: float,
    rim_width_px: float,
    out_size: int = TILE_SIZE,
) -> np.ndarray:
    """림 주변 정사각형 ROI를 안전하게 크롭하고 `out_size × out_size`로 리사이즈한다."""
    h, w = frame_bgr.shape[:2]
    rw = max(float(rim_width_px), 8.0)

    x0 = int(round(rim_cx_px - rw * 1.60))
    x1 = int(round(rim_cx_px + rw * 1.60))
    y0 = int(round(rim_cy_px - rw * 1.30))
    y1 = int(round(rim_cy_px + rw * 1.90))

    pad_left = max(0, -x0)
    pad_top = max(0, -y0)
    pad_right = max(0, x1 - w)
    pad_bottom = max(0, y1 - h)

    cx0 = max(0, x0)
    cy0 = max(0, y0)
    cx1 = min(w, x1)
    cy1 = min(h, y1)

    crop = frame_bgr[cy0:cy1, cx0:cx1]
    if crop.size == 0:
        return np.zeros((out_size, out_size, 3), dtype=np.uint8)

    if pad_left or pad_top or pad_right or pad_bottom:
        crop = cv2.copyMakeBorder(
            crop,
            pad_top,
            pad_bottom,
            pad_left,
            pad_right,
            borderType=cv2.BORDER_REPLICATE,
        )

    return cv2.resize(crop, (out_size, out_size), interpolation=cv2.INTER_AREA)


def build_tile_montage(
    timed_frames: Sequence[tuple[float, np.ndarray]],
    anchor_time_sec: float,
    rim_cx_px: float,
    rim_cy_px: float,
    rim_width_px: float,
) -> np.ndarray:
    """16개 시점 오프셋에 가장 가까운 프레임들을 4×4(384×384) 시공간 몽타주로 합성한다."""
    if not timed_frames:
        raise ValueError("timed_frames가 비어 있습니다.")

    times = np.array([t for t, _ in timed_frames], dtype=np.float64)
    canvas = np.zeros((IMAGE_SIZE, IMAGE_SIZE, 3), dtype=np.uint8)

    for idx, dt in enumerate(TIME_OFFSETS_SEC):
        target_t = anchor_time_sec + dt
        nearest_idx = int(np.argmin(np.abs(times - target_t)))
        _, frame = timed_frames[nearest_idx]
        tile = crop_rim_roi(frame, rim_cx_px, rim_cy_px, rim_width_px, out_size=TILE_SIZE)

        row = idx // GRID_SIZE
        col = idx % GRID_SIZE
        y0 = row * TILE_SIZE
        x0 = col * TILE_SIZE
        canvas[y0: y0 + TILE_SIZE, x0: x0 + TILE_SIZE] = tile

    return canvas


def mirror_tile_montage(montage: np.ndarray) -> np.ndarray:
    """4×4 시간 순서(t0→t15)는 유지한 채 각 96×96 타일 내부만 좌우 반전한다.

    전체 이미지를 fliplr하면 t0..t3 순서가 뒤집히므로 반드시 타일 단위 반전을 사용해야 한다.
    """
    if montage.shape[:2] != (IMAGE_SIZE, IMAGE_SIZE):
        raise ValueError(f"예상 크기 ({IMAGE_SIZE}, {IMAGE_SIZE}), 실제 {montage.shape[:2]}")

    mirrored = montage.copy()
    for row in range(GRID_SIZE):
        y0 = row * TILE_SIZE
        for col in range(GRID_SIZE):
            x0 = col * TILE_SIZE
            tile = mirrored[y0: y0 + TILE_SIZE, x0: x0 + TILE_SIZE]
            mirrored[y0: y0 + TILE_SIZE, x0: x0 + TILE_SIZE] = tile[:, ::-1]
    return mirrored
