"""Rim-ROI 4×4 시공간 몽타주 규격 및 타일 단위 미러 증강 단위 테스트."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))

from roi_tile_spec import (  # noqa: E402
    GRID_SIZE,
    IMAGE_SIZE,
    TILE_SIZE,
    TIME_OFFSETS_SEC,
    build_tile_montage,
    crop_rim_roi,
    mirror_tile_montage,
    rim_top_plane_center,
)


class RoiTileSpecTest(unittest.TestCase):
    def test_rim_top_plane_center_adjusts_net_box(self) -> None:
        cx, cy, w = rim_top_plane_center(100.0, 200.0, 160.0, 300.0)
        self.assertAlmostEqual(cx, 130.0)
        self.assertAlmostEqual(w, 60.0)
        # 그물 포함 박스(h=100 > 0.65*60)는 상단 y1=200 근처로 보정
        self.assertLess(cy, 225.0)
        self.assertGreater(cy, 205.0)

        _, tight_cy, _ = rim_top_plane_center(100.0, 200.0, 160.0, 220.0)
        self.assertAlmostEqual(tight_cy, 210.0)

    def test_build_montage_shape_and_chronological_mirror(self) -> None:
        # 16개 시점마다 타일 왼쪽 절반에 고유한 시점 값(idx*10+10)을 칠한 합성 프레임 생성
        timed_frames: list[tuple[float, np.ndarray]] = []
        for idx, dt in enumerate(TIME_OFFSETS_SEC):
            frame = np.zeros((360, 640, 3), dtype=np.uint8)
            # 림 중심 (320, 160), 폭 60 → ROI 가로 [224..416] 중 왼쪽 절반 [224..319]에만 값 주입
            val = (idx + 1) * 12
            frame[80:280, 224:318] = val
            timed_frames.append((2.0 + dt, frame))

        montage = build_tile_montage(timed_frames, anchor_time_sec=2.0, rim_cx_px=320.0, rim_cy_px=160.0, rim_width_px=60.0)
        self.assertEqual(montage.shape, (IMAGE_SIZE, IMAGE_SIZE, 3))

        mirrored = mirror_tile_montage(montage)
        self.assertEqual(mirrored.shape, (IMAGE_SIZE, IMAGE_SIZE, 3))

        # 각 타일 (row, col)의 시간 순서(idx)가 바뀌지 않고, 타일 내부 좌↔우만 반전되어야 함
        for idx in range(GRID_SIZE * GRID_SIZE):
            row = idx // GRID_SIZE
            col = idx % GRID_SIZE
            y0, x0 = row * TILE_SIZE, col * TILE_SIZE
            orig_tile = montage[y0: y0 + TILE_SIZE, x0: x0 + TILE_SIZE]
            mirr_tile = mirrored[y0: y0 + TILE_SIZE, x0: x0 + TILE_SIZE]

            expected_val = (idx + 1) * 12
            # 원본은 왼쪽이 밝고 오른쪽이 0, 미러는 왼쪽이 0이고 오른쪽이 밝아야 함
            self.assertGreater(int(orig_tile[48, 12, 0]), expected_val - 5)
            self.assertEqual(int(orig_tile[48, TILE_SIZE - 12, 0]), 0)
            self.assertEqual(int(mirr_tile[48, 12, 0]), 0)
            self.assertGreater(int(mirr_tile[48, TILE_SIZE - 12, 0]), expected_val - 5)

    def test_crop_rim_roi_handles_edge_padding(self) -> None:
        frame = np.full((120, 160, 3), 120, dtype=np.uint8)
        crop = crop_rim_roi(frame, rim_cx_px=10.0, rim_cy_px=15.0, rim_width_px=40.0)
        self.assertEqual(crop.shape, (TILE_SIZE, TILE_SIZE, 3))


if __name__ == "__main__":
    unittest.main()
