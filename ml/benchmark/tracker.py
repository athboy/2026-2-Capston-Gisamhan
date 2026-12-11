"""물리(중력) 기반 2D Kalman Filter 농구공 추적기.

좌표계 기준:
- OpenCV 이미지 픽셀 좌표계 (원점: 좌상단, x 오른쪽 증가, y 아래쪽 증가).
- 중력 가속도는 y 아래쪽 양수 방향(+g_px)으로 작용한다.
"""

from __future__ import annotations

from dataclasses import dataclass
import math
from typing import Sequence

import numpy as np

from physics import BallSample, STANDARD_GRAVITY


@dataclass(frozen=True)
class BallDetection:
    """단일 프레임에서 YOLO 등이 탐지한 공 바운딩박스."""

    x_px: float
    y_px: float
    width_px: float
    height_px: float
    confidence: float

    @property
    def diameter_px(self) -> float:
        return (self.width_px + self.height_px) * 0.5


@dataclass(frozen=True)
class TrackedPoint:
    """추적기가 확정한 프레임별 공 상태 (측정값 또는 예측 보간값)."""

    frame_index: int
    time_sec: float
    x_px: float
    y_px: float
    vx_px_s: float
    vy_px_s: float
    diameter_px: float
    is_measured: bool
    confidence: float

    def to_ball_sample(self) -> BallSample:
        return BallSample(
            frame_index=self.frame_index,
            time_sec=self.time_sec,
            x_px=self.x_px,
            y_px=self.y_px,
        )


class BallKalmanTracker:
    """단일 비행 공을 추적하는 중력 반영 2D Kalman Filter.

    상태 벡터: x = [px, py, vx, vy]^T (OpenCV 픽셀 좌표계, y 아래쪽 양수)
    제어 입력: u = [0, +g_px]^T (림 스케일로 환산된 픽셀 중력가속도)
    """

    def __init__(
        self,
        meters_per_pixel: float,
        max_gate_px: float = 110.0,
        max_missed_frames: int = 4,
        process_noise: float = 40.0,
        measurement_noise: float = 12.0,
    ) -> None:
        if meters_per_pixel <= 0:
            raise ValueError("meters_per_pixel은 양수여야 합니다.")
        self.meters_per_pixel = meters_per_pixel
        self.gravity_px_s2 = STANDARD_GRAVITY / meters_per_pixel
        self.max_gate_px = max_gate_px
        self.max_missed_frames = max_missed_frames
        self.process_noise = process_noise
        self.measurement_noise = measurement_noise

        self._state: np.ndarray | None = None  # shape (4,)
        self._cov: np.ndarray | None = None    # shape (4, 4)
        self._last_time: float | None = None
        self._last_diameter: float = 0.0
        self._missed_streak: int = 0
        self._history: list[TrackedPoint] = []

    @property
    def is_active(self) -> bool:
        return self._state is not None

    @property
    def history(self) -> list[TrackedPoint]:
        return list(self._history)

    def reset(self) -> None:
        self._state = None
        self._cov = None
        self._last_time = None
        self._last_diameter = 0.0
        self._missed_streak = 0
        self._history.clear()

    def _predict(self, dt: float) -> tuple[np.ndarray, np.ndarray]:
        assert self._state is not None and self._cov is not None
        F = np.array(
            [
                [1.0, 0.0, dt, 0.0],
                [0.0, 1.0, 0.0, dt],
                [0.0, 0.0, 1.0, 0.0],
                [0.0, 0.0, 0.0, 1.0],
            ],
            dtype=np.float64,
        )
        # 중력 항: y_next = y + vy*dt + 0.5*g*dt^2, vy_next = vy + g*dt
        B_u = np.array(
            [
                0.0,
                0.5 * self.gravity_px_s2 * dt * dt,
                0.0,
                self.gravity_px_s2 * dt,
            ],
            dtype=np.float64,
        )
        q = self.process_noise
        Q = np.diag([q * dt * dt, q * dt * dt, q * dt * 4.0, q * dt * 4.0])

        pred_state = F @ self._state + B_u
        pred_cov = F @ self._cov @ F.T + Q
        return pred_state, pred_cov

    def update(
        self,
        frame_index: int,
        time_sec: float,
        detections: Sequence[BallDetection],
    ) -> TrackedPoint | None:
        """현재 프레임 탐지 결과로 추적 상태를 갱신한다."""
        if self._state is None:
            if not detections:
                return None
            best = max(detections, key=lambda d: d.confidence)
            self._state = np.array([best.x_px, best.y_px, 0.0, 0.0], dtype=np.float64)
            # 초기 속도는 미지이므로 속도 분산을 크게 설정
            self._cov = np.diag([25.0, 25.0, 4000.0, 4000.0])
            self._last_time = time_sec
            self._last_diameter = best.diameter_px
            self._missed_streak = 0
            point = TrackedPoint(
                frame_index=frame_index,
                time_sec=time_sec,
                x_px=best.x_px,
                y_px=best.y_px,
                vx_px_s=0.0,
                vy_px_s=0.0,
                diameter_px=best.diameter_px,
                is_measured=True,
                confidence=best.confidence,
            )
            self._history.append(point)
            return point

        assert self._last_time is not None
        dt = max(time_sec - self._last_time, 1e-4)
        pred_state, pred_cov = self._predict(dt)

        # 두 번째 프레임은 아직 속도 추정이 없으므로 게이트를 넉넉하게 허용
        gate = self.max_gate_px * (2.5 if len(self._history) == 1 else 1.0 + 0.35 * self._missed_streak)

        matched: BallDetection | None = None
        best_dist = float("inf")
        for det in detections:
            dist = math.hypot(det.x_px - float(pred_state[0]), det.y_px - float(pred_state[1]))
            if dist <= gate and dist < best_dist:
                best_dist = dist
                matched = det

        if matched is not None:
            H = np.array([[1.0, 0.0, 0.0, 0.0], [0.0, 1.0, 0.0, 0.0]], dtype=np.float64)
            R = np.diag([self.measurement_noise ** 2, self.measurement_noise ** 2])
            z = np.array([matched.x_px, matched.y_px], dtype=np.float64)
            y_innov = z - (H @ pred_state)
            S = H @ pred_cov @ H.T + R
            K = pred_cov @ H.T @ np.linalg.inv(S)

            self._state = pred_state + K @ y_innov
            self._cov = (np.eye(4) - K @ H) @ pred_cov
            self._last_diameter = 0.7 * self._last_diameter + 0.3 * matched.diameter_px
            self._missed_streak = 0
            self._last_time = time_sec

            point = TrackedPoint(
                frame_index=frame_index,
                time_sec=time_sec,
                x_px=float(self._state[0]),
                y_px=float(self._state[1]),
                vx_px_s=float(self._state[2]),
                vy_px_s=float(self._state[3]),
                diameter_px=matched.diameter_px,
                is_measured=True,
                confidence=matched.confidence,
            )
            self._history.append(point)
            return point

        # 탐지 누락 시 단기 예측 유지 (모션 블러 / 그물 가림 대응)
        self._missed_streak += 1
        if self._missed_streak > self.max_missed_frames:
            self._state = None
            self._cov = None
            return None

        self._state = pred_state
        self._cov = pred_cov
        self._last_time = time_sec
        point = TrackedPoint(
            frame_index=frame_index,
            time_sec=time_sec,
            x_px=float(self._state[0]),
            y_px=float(self._state[1]),
            vx_px_s=float(self._state[2]),
            vy_px_s=float(self._state[3]),
            diameter_px=self._last_diameter,
            is_measured=False,
            confidence=0.0,
        )
        self._history.append(point)
        return point
