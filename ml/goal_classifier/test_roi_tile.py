"""Rim-ROI 4×4 시공간 몽타주 규격 및 타일 단위 미러 증강 단위 테스트."""

from __future__ import annotations

from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))

from extract_candidates import estimate_local_rim, find_shot_anchors  # noqa: E402
from rebalance_dataset import (  # noqa: E402
    jitter_tile_montage,
    select_balanced_val_sources,
    swap_static_background,
)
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

    def test_estimate_local_rim_filters_camera_cut(self) -> None:
        # 고정 구간: 중앙값 (640, 220, 50)을 정확히 반환해야 함
        stable = [
            (1.0 + i * 0.2, 640.0 + (i % 2), 220.0, 50.0)
            for i in range(12)
        ]
        est = estimate_local_rim(stable, target_t=2.0)
        self.assertIsNotNone(est)
        assert est is not None
        self.assertAlmostEqual(est[0], 640.5, places=1)
        self.assertAlmostEqual(est[1], 220.0, places=1)
        self.assertAlmostEqual(est[2], 50.0, places=1)

        # 몽타주 구간 [1.75, 3.05] 내 컷 전환(급격한 x 이동)이 발생하면 None 반환
        with_cut = list(stable)
        with_cut[7] = (2.4, 720.0, 220.0, 50.0)
        self.assertIsNone(estimate_local_rim(with_cut, target_t=2.0))

    def test_find_shot_anchors_matches_airborne_and_ignores_ground_pass(self) -> None:
        rim_timeline = [(i * 0.2, 640.0, 240.0, 50.0) for i in range(40)]
        ball_tracks: list[tuple[float, list[tuple[float, float]]]] = []

        # 1) 1.0~2.0초: 림 아래로만 수평 이동하는 드리블/패스 (무시되어야 함)
        for i in range(10):
            t = 1.0 + i * 0.1
            ball_tracks.append((t, [(560.0 + i * 18.0, 320.0)]))

        # 2) 4.0~4.8초: 림 위쪽 포물선 접근 후 ±1.4*rw(±70px)에 진입하는 정상 슛
        ball_tracks.extend([
            (4.0, [(520.0, 210.0)]),  # rim_cy - 30 (림 위)
            (4.1, [(545.0, 185.0)]),  # apex
            (4.2, [(565.0, 200.0)]),  # 아직 x 거리 75 > 70
            (4.3, [(590.0, 225.0)]),  # x 거리 50 <= 70, y 거리 15 <= 70 → 앵커!
            (4.4, [(625.0, 245.0)]),  # min_gap 내부
            (4.5, [(640.0, 290.0)]),
        ])

        anchors = find_shot_anchors(
            ball_tracks=ball_tracks,
            rim_timeline=rim_timeline,
            duration_sec=8.0,
            min_gap_sec=2.0,
        )
        self.assertEqual(len(anchors), 1)
        anchor_t, rim_est = anchors[0]
        self.assertAlmostEqual(anchor_t, 4.3, places=2)
        self.assertAlmostEqual(rim_est[0], 640.0, places=1)
        self.assertAlmostEqual(rim_est[1], 240.0, places=1)
        self.assertAlmostEqual(rim_est[2], 50.0, places=1)

    def test_select_balanced_val_sources_prevents_leakage_and_balances(self) -> None:
        source_counts = {
            "sample_avishah3_test5": (28, 0),
            "yt_AAJh4cyp6QY": (70, 33),
            "yt_CmQMw0WUwgU": (15, 0),
            "yt_FFKVkexzTBY": (9, 0),
            "yt_S3BcX4NKVDo": (8, 2),
            "yt_SLXPmigATag": (3, 2),
            "yt_WExxh_Jq39k": (1, 4),
            "yt_Zg-zgCV0kW4": (7, 11),
            "yt_miEb072E1eE": (44, 4),
            "yt_tk6uZ_AP--c": (0, 18),
        }
        val_sources = select_balanced_val_sources(source_counts, val_ratio=0.15)
        train_sources = set(source_counts.keys()) - val_sources

        self.assertGreater(len(val_sources), 0)
        self.assertEqual(val_sources & train_sources, set())

        val_made = sum(source_counts[s][0] for s in val_sources)
        val_miss = sum(source_counts[s][1] for s in val_sources)
        self.assertEqual(val_made, 19)
        self.assertEqual(val_miss, 19)

    def test_jitter_tile_montage_preserves_grid_boundaries(self) -> None:
        montage = np.zeros((IMAGE_SIZE, IMAGE_SIZE, 3), dtype=np.uint8)
        for row in range(GRID_SIZE):
            for col in range(GRID_SIZE):
                val = 20 if (row + col) % 2 == 0 else 220
                y0, x0 = row * TILE_SIZE, col * TILE_SIZE
                montage[y0 : y0 + TILE_SIZE, x0 : x0 + TILE_SIZE] = val

        rng = np.random.default_rng(123)
        for _ in range(10):
            aug = jitter_tile_montage(montage, rng=rng, max_shift_px=4)
            self.assertEqual(aug.shape, (IMAGE_SIZE, IMAGE_SIZE, 3))
            # 각 타일 네 모서리 픽셀이 인접 타일 색과 섞이지 않아야 함
            for row in range(GRID_SIZE):
                for col in range(GRID_SIZE):
                    y0, x0 = row * TILE_SIZE, col * TILE_SIZE
                    y1, x1 = y0 + TILE_SIZE - 1, x0 + TILE_SIZE - 1
                    corners = [
                        int(aug[y0, x0, 0]),
                        int(aug[y0, x1, 0]),
                        int(aug[y1, x0, 0]),
                        int(aug[y1, x1, 0]),
                    ]
                    if (row + col) % 2 == 0:
                        for c in corners:
                            self.assertLess(c, 60)
                    else:
                        for c in corners:
                            self.assertGreater(c, 160)

    def test_swap_static_background_replaces_bg_and_keeps_foreground(self) -> None:
        # 어두운 배경(30) 위에서 타일 idx=5 중앙에만 밝은 공(230)이 존재하는 합성 몽타주
        montage = np.full((IMAGE_SIZE, IMAGE_SIZE, 3), 30, dtype=np.uint8)
        row, col = 5 // GRID_SIZE, 5 % GRID_SIZE
        y0, x0 = row * TILE_SIZE, col * TILE_SIZE
        montage[y0 + 36 : y0 + 60, x0 + 36 : x0 + 60] = 230

        # 밝은 새 배경(180)으로 교차 치환
        target_bg = np.full((TILE_SIZE, TILE_SIZE, 3), 180, dtype=np.float32)
        rng = np.random.default_rng(7)
        swapped = swap_static_background(montage, target_bg, rng=rng, max_shift_px=0)
        self.assertEqual(swapped.shape, (IMAGE_SIZE, IMAGE_SIZE, 3))

        # 배경 영역(다른 타일 중앙)은 180 근처(지터 밝기·대비 범위 내)로 치환되어야 함
        bg_sample = float(swapped[48, 48, 0])
        self.assertGreater(bg_sample, 140.0)
        self.assertLess(bg_sample, 220.0)

        # 공 위치(idx=5 중앙)는 배경과 뚜렷하게 구별되는 전경 특성을 유지해야 함
        fg_sample = float(swapped[y0 + 48, x0 + 48, 0])
        self.assertGreater(abs(fg_sample - bg_sample), 30.0)


if __name__ == "__main__":
    unittest.main()
