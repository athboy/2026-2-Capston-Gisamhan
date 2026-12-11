"""Kalman 추적기 및 하이브리드 골 판정기 합성 시나리오 단위 테스트.

실행:
    python3 -m unittest discover -s ml/benchmark -p "test_*.py" -v
"""

from __future__ import annotations

import math
from pathlib import Path
import sys
import unittest

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))

from goal_classifier import NetMotionAnalyzer, classify_goal  # noqa: E402
from physics import RimAnnotation, STANDARD_GRAVITY, STANDARD_RIM_DIAMETER_M  # noqa: E402
from tracker import BallDetection, BallKalmanTracker, TrackedPoint  # noqa: E402


class TrackerAndGoalClassifierTest(unittest.TestCase):
    def setUp(self) -> None:
        # 림 폭 90px → 0.005 m/px (200 px/m), 정상 공 지름 24cm → 48px
        self.rim = RimAnnotation(left_x=1355.0, left_y=400.0, right_x=1445.0, right_y=400.0)
        self.mpp = STANDARD_RIM_DIAMETER_M / self.rim.width_px

    def test_kalman_bridges_missing_frames_and_rejects_outlier(self) -> None:
        tracker = BallKalmanTracker(meters_per_pixel=self.mpp)
        fps = 60.0
        ppm = 1.0 / self.mpp

        vx_mps = 4.2
        vy0_mps = -6.0  # 위로 발사 (OpenCV y는 아래가 양수이므로 음수)
        x0, y0 = 600.0, 520.0

        for idx in range(20):
            t = idx / fps
            x_px = x0 + vx_mps * t * ppm
            y_px = y0 + (vy0_mps * t + 0.5 * STANDARD_GRAVITY * t * t) * ppm

            # 8, 9번 프레임은 모션 블러로 탐지 누락 시뮬레이션
            if idx in (8, 9):
                dets: list[BallDetection] = []
            else:
                dets = [
                    BallDetection(x_px=x_px, y_px=y_px, width_px=48.0, height_px=48.0, confidence=0.9),
                ]
                if idx >= 1:
                    # 추적 중 멀리 떨어진 고신뢰도 배경 오탐이 등장해도 게이팅으로 차단되어야 함
                    dets.append(
                        BallDetection(x_px=100.0, y_px=100.0, width_px=48.0, height_px=48.0, confidence=0.95)
                    )
            pt = tracker.update(idx, t, dets)
            self.assertIsNotNone(pt)

        history = tracker.history
        self.assertEqual(len(history), 20)
        self.assertFalse(history[8].is_measured)
        self.assertFalse(history[9].is_measured)
        self.assertTrue(history[10].is_measured)
        # 오탐(100, 100)으로 튀지 않고 실제 궤적 근처에 머물러야 함
        self.assertGreater(history[-1].x_px, 800.0)

    def _build_track(
        self,
        diameter_px: float,
        post_vx_factor: float,
        bounce_up: bool = False,
    ) -> list[TrackedPoint]:
        """림 중심(1400, 400)을 45°로 통과하는 합성 궤적을 만든다."""
        pts: list[TrackedPoint] = []
        fps = 60.0
        # 통과 전 5프레임 + 통과 후 5프레임
        x, y = 1320.0, 320.0
        vx = 960.0  # px/s (16px/frame)
        vy = 960.0  # px/s (16px/frame)
        for i in range(10):
            t = i / fps
            if i == 5:
                # 림 통과 시점 이후 거동 분기
                if bounce_up:
                    vy = -700.0
                    vx = 1100.0
                else:
                    vx = vx * post_vx_factor
                    vy = 780.0
            x += vx / fps
            y += vy / fps
            pts.append(
                TrackedPoint(
                    frame_index=i,
                    time_sec=t,
                    x_px=x,
                    y_px=y,
                    vx_px_s=vx,
                    vy_px_s=vy,
                    diameter_px=diameter_px,
                    is_measured=True,
                    confidence=0.9,
                )
            )
        return pts

    def test_swish_made_classified_correctly(self) -> None:
        # 정상 공 크기(48px, 비율 0.533) + 그물 감속(vx 40% 유지) + 그물 흔들림(3.2x)
        track = self._build_track(diameter_px=48.0, post_vx_factor=0.4)
        decision = classify_goal(track, self.rim, net_motion_ratio=3.2)
        self.assertTrue(decision.made)
        self.assertTrue(decision.perspective_size_ok)
        self.assertTrue(decision.net_braking_detected)
        self.assertTrue(decision.net_motion_detected)

    def test_front_airball_rejected_despite_2d_rim_crossing(self) -> None:
        # 측면 2D 좌표는 림 중앙을 통과하지만: 카메라에 가까워 공이 큼(76px, 비율 0.84) + 감속 없음 + 그물 무반응
        track = self._build_track(diameter_px=76.0, post_vx_factor=1.0)
        decision = classify_goal(track, self.rim, net_motion_ratio=1.05)
        self.assertFalse(decision.made)
        self.assertFalse(decision.perspective_size_ok)
        self.assertFalse(decision.net_braking_detected)
        self.assertFalse(decision.net_motion_detected)

    def test_same_size_depth_miss_without_net_clues_rejected(self) -> None:
        # 크기 차이는 작아도 그물 감속·그물 흔들림이 모두 없으면 노골로 보수적 판정
        track = self._build_track(diameter_px=48.0, post_vx_factor=0.98)
        decision = classify_goal(track, self.rim, net_motion_ratio=1.1)
        self.assertFalse(decision.made)

    def test_rim_bounce_out_rejected(self) -> None:
        track = self._build_track(diameter_px=48.0, post_vx_factor=1.0, bounce_up=True)
        decision = classify_goal(track, self.rim, net_motion_ratio=2.0)
        self.assertFalse(decision.made)
        self.assertTrue(decision.bounced_out)

    def test_net_motion_analyzer_detects_roi_spike(self) -> None:
        analyzer = NetMotionAnalyzer(self.rim)
        base = np.full((720, 1920), 40, dtype=np.uint8)
        for f in range(25):
            frame = base.copy()
            if 15 <= f <= 18:
                # 림 바로 아래 그물 ROI 영역에 흔들림(픽셀 변화) 주입
                frame[415:485, 1365:1435] = 160 if (f % 2 == 0) else 70
            analyzer.update(f, frame)

        ratio = analyzer.motion_ratio_around(crossing_frame=14)
        self.assertIsNotNone(ratio)
        self.assertGreater(ratio or 0.0, 5.0)


if __name__ == "__main__":
    unittest.main()
