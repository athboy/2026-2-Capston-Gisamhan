"""측면 촬영(80~90°) 깊이 모호성을 해결하기 위한 하이브리드 골/노골 판정기.

단순 2D 좌표 통과만으로는 림 앞/뒤로 지나간 에어볼을 구분할 수 없으므로,
아래 4가지 물리·시각 단서를 결합한다:
1. 림 통과 기하학 (림 높이 하강 교차 위치 + 림 튕김/반전 여부)
2. 원근 크기 비율 (공 지름 24cm / 림 폭 45cm ≈ 0.533 → 앞/뒤 이탈 필터링)
3. 그물 감속 시그니처 (림 통과 직후 수평 속도 |vx| 급감 + 수직 하강)
4. 림 하단 ROI 그물 흔들림 (경량 프레임 차분 에너지 급증 여부, iOS 60fps 이식 용이)
"""

from __future__ import annotations

from dataclasses import asdict, dataclass
from typing import Sequence

import numpy as np

from physics import RimAnnotation
from tracker import TrackedPoint

STANDARD_BALL_DIAMETER_M = 0.24  # 공인구 7호 지름 (약 24cm)
EXPECTED_BALL_TO_RIM_RATIO = STANDARD_BALL_DIAMETER_M / 0.45  # ≈ 0.533


@dataclass(frozen=True)
class GoalClassifierConfig:
    """하이브리드 골 판정 튜닝 파라미터."""

    # [단서 1] 림 내경 허용 비율 (림 반지름 대비)
    inner_rim_ratio: float = 0.78
    # [단서 2] 공 지름 / 림 폭 허용 구간 (정상 ~0.533)
    min_ball_rim_ratio: float = 0.38
    max_ball_rim_ratio: float = 0.72
    # [단서 3] 그물 통과 시 수평 속도 유지율 상한 (예: 통과 후 |vx|가 통과 전의 70% 이하로 감소)
    max_post_vx_ratio_for_braking: float = 0.72
    # [단서 4] 림 하단 그물 ROI 에너지 급증 배수 (배경 기준 대비)
    min_net_motion_ratio: float = 1.8
    # 최종 점수 임계값 (0.0 ~ 1.0)
    decision_threshold: float = 0.55


@dataclass(frozen=True)
class GoalDecision:
    """골/노골 최종 판정 및 단서별 근거 리포트."""

    made: bool
    score: float
    crossing_frame: int | None
    crossing_x_px: float | None
    rim_crossing_ok: bool
    bounced_out: bool
    ball_to_rim_ratio: float | None
    perspective_size_ok: bool
    post_vx_ratio: float | None
    net_braking_detected: bool
    net_motion_ratio: float | None
    net_motion_detected: bool
    reason: str

    def to_dict(self) -> dict:
        return asdict(self)


class NetMotionAnalyzer:
    """림 바로 아래 그물 영역(ROI)의 경량 프레임 차분 에너지를 측정한다.

    iOS Swift(Accelerate / vDSP)로 그대로 이식할 수 있도록
    복잡한 Dense Optical Flow 대신 그레이스케일 절대 차분 평균을 사용한다.
    """

    def __init__(self, rim: RimAnnotation) -> None:
        self.rim = rim
        self._prev_roi: np.ndarray | None = None
        self.energies: dict[int, float] = {}

    def _extract_net_roi(self, gray_frame: np.ndarray) -> np.ndarray:
        h, w = gray_frame.shape[:2]
        rw = self.rim.width_px
        x0 = max(0, int(round(self.rim.center_x - rw * 0.65)))
        x1 = min(w, int(round(self.rim.center_x + rw * 0.65)))
        y0 = max(0, int(round(self.rim.center_y + rw * 0.05)))
        y1 = min(h, int(round(self.rim.center_y + rw * 1.15)))
        return gray_frame[y0:y1, x0:x1]

    def update(self, frame_index: int, gray_frame: np.ndarray) -> float:
        roi = self._extract_net_roi(gray_frame)
        if roi.size == 0:
            self.energies[frame_index] = 0.0
            return 0.0

        roi_f = roi.astype(np.float32)
        if self._prev_roi is None or self._prev_roi.shape != roi_f.shape:
            self._prev_roi = roi_f
            self.energies[frame_index] = 0.0
            return 0.0

        energy = float(np.mean(np.abs(roi_f - self._prev_roi)))
        self._prev_roi = roi_f
        self.energies[frame_index] = energy
        return energy

    def motion_ratio_around(self, crossing_frame: int, pre_window: int = 12, post_window: int = 10) -> float | None:
        """림 통과 직전 정적 배경 대비 통과 직후 그물 ROI 에너지 급증 비율을 계산한다."""
        pre_vals = [
            e for f, e in self.energies.items()
            if (crossing_frame - pre_window) <= f < (crossing_frame - 2)
        ]
        post_vals = [
            e for f, e in self.energies.items()
            if crossing_frame <= f <= (crossing_frame + post_window)
        ]
        if not post_vals:
            return None
        baseline = max(float(np.median(pre_vals)) if pre_vals else 1.0, 0.5)
        peak_post = float(np.max(post_vals))
        return peak_post / baseline


def classify_goal(
    track: Sequence[TrackedPoint],
    rim: RimAnnotation,
    net_motion_ratio: float | None = None,
    config: GoalClassifierConfig | None = None,
) -> GoalDecision:
    """추적된 공 궤적과 그물 ROI 에너지를 결합해 골/노골을 판정한다."""
    cfg = config or GoalClassifierConfig()
    half_rim = rim.width_px * 0.5
    if len(track) < 4 or half_rim <= 1e-6:
        return GoalDecision(
            made=False,
            score=0.0,
            crossing_frame=None,
            crossing_x_px=None,
            rim_crossing_ok=False,
            bounced_out=False,
            ball_to_rim_ratio=None,
            perspective_size_ok=False,
            post_vx_ratio=None,
            net_braking_detected=False,
            net_motion_ratio=net_motion_ratio,
            net_motion_detected=False,
            reason="궤적 샘플 부족",
        )

    # 1) 림 높이(rim.center_y)를 위→아래(y 증가)로 통과한 지점 찾기
    crossing_idx: int | None = None
    crossing_x: float | None = None
    for i in range(1, len(track)):
        p0, p1 = track[i - 1], track[i]
        if p0.y_px <= rim.center_y < p1.y_px:
            t = (rim.center_y - p0.y_px) / max(p1.y_px - p0.y_px, 1e-6)
            crossing_x = p0.x_px + (p1.x_px - p0.x_px) * t
            crossing_idx = i
            break

    if crossing_idx is None or crossing_x is None:
        return GoalDecision(
            made=False,
            score=0.0,
            crossing_frame=None,
            crossing_x_px=None,
            rim_crossing_ok=False,
            bounced_out=True,
            ball_to_rim_ratio=None,
            perspective_size_ok=False,
            post_vx_ratio=None,
            net_braking_detected=False,
            net_motion_ratio=net_motion_ratio,
            net_motion_detected=False,
            reason="림 높이 하강 통과 미관측",
        )

    crossing_frame = track[crossing_idx].frame_index
    inner_tol = half_rim * cfg.inner_rim_ratio
    rim_crossing_ok = abs(crossing_x - rim.center_x) <= inner_tol

    # 통과 이후 위로 크게 튀거나 림 폭 밖으로 벗어나면 림 튕김(노골)
    after = track[crossing_idx:]
    bounced_out = False
    for i in range(1, len(after)):
        if after[i].y_px < after[i - 1].y_px - rim.width_px * 0.12:
            bounced_out = True
            break
        if abs(after[i].x_px - rim.center_x) > rim.width_px * 0.95:
            bounced_out = True
            break

    if not rim_crossing_ok or bounced_out:
        return GoalDecision(
            made=False,
            score=0.05,
            crossing_frame=crossing_frame,
            crossing_x_px=crossing_x,
            rim_crossing_ok=rim_crossing_ok,
            bounced_out=bounced_out,
            ball_to_rim_ratio=None,
            perspective_size_ok=False,
            post_vx_ratio=None,
            net_braking_detected=False,
            net_motion_ratio=net_motion_ratio,
            net_motion_detected=False,
            reason="림 내경 이탈 또는 림 튕김",
        )

    # 2) 원근 크기 비율 검증 (림 근처 실측 포인트의 공 지름 중앙값 / 림 폭)
    near_window = track[max(0, crossing_idx - 4): min(len(track), crossing_idx + 3)]
    measured_diameters = [p.diameter_px for p in near_window if p.is_measured and p.diameter_px > 0]
    ball_to_rim_ratio: float | None = None
    perspective_size_ok = True
    if measured_diameters:
        ball_to_rim_ratio = float(np.median(measured_diameters)) / rim.width_px
        perspective_size_ok = cfg.min_ball_rim_ratio <= ball_to_rim_ratio <= cfg.max_ball_rim_ratio

    # 3) 수평 속도 감속 검증 (그물 마찰로 통과 직후 |vx|가 급감)
    pre_pts = track[max(0, crossing_idx - 4): crossing_idx]
    post_pts = track[crossing_idx: min(len(track), crossing_idx + 5)]
    post_vx_ratio: float | None = None
    net_braking_detected = False
    if len(pre_pts) >= 2 and len(post_pts) >= 2:
        pre_dt = max(pre_pts[-1].time_sec - pre_pts[0].time_sec, 1e-4)
        post_dt = max(post_pts[-1].time_sec - post_pts[0].time_sec, 1e-4)
        pre_vx = abs((pre_pts[-1].x_px - pre_pts[0].x_px) / pre_dt)
        post_vx = abs((post_pts[-1].x_px - post_pts[0].x_px) / post_dt)
        if pre_vx > 1e-3:
            post_vx_ratio = post_vx / pre_vx
            net_braking_detected = post_vx_ratio <= cfg.max_post_vx_ratio_for_braking

    # 4) 림 하단 그물 흔들림 검증
    net_motion_detected = (
        net_motion_ratio is not None and net_motion_ratio >= cfg.min_net_motion_ratio
    )

    # 종합 점수 산출 (깊이 모호성 해결: 단순 통과만으로는 0.30점 → 추가 단서 필요)
    score = 0.30  # 기본: 림 내경 하강 통과 + 미튕김
    if perspective_size_ok:
        score += 0.20
    else:
        # 림 앞/뒤로 지나가 공 크기가 명백히 다르면 강한 감점
        score -= 0.30

    if net_braking_detected:
        score += 0.25
    if net_motion_detected:
        score += 0.25

    score = max(0.0, min(1.0, score))
    made = score >= cfg.decision_threshold

    if made:
        reason = "골 확정 (림 통과 + 물리/그물 단서 일치)"
    elif not perspective_size_ok:
        reason = "노골 추정 (공 크기 비율 이탈 — 림 앞/뒤 통과 의심)"
    else:
        reason = "노골 추정 (그물 감속/흔들림 단서 부족 — 림 앞/뒤 통과 의심)"

    return GoalDecision(
        made=made,
        score=score,
        crossing_frame=crossing_frame,
        crossing_x_px=crossing_x,
        rim_crossing_ok=rim_crossing_ok,
        bounced_out=bounced_out,
        ball_to_rim_ratio=ball_to_rim_ratio,
        perspective_size_ok=perspective_size_ok,
        post_vx_ratio=post_vx_ratio,
        net_braking_detected=net_braking_detected,
        net_motion_ratio=net_motion_ratio,
        net_motion_detected=net_motion_detected,
        reason=reason,
    )
