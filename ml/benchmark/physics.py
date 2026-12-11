"""GT(Ground Truth) 궤적 물리 계산 및 중력가속도 역산 검증 모듈.

좌표계 기준:
- 입력 포인트는 OpenCV 이미지 픽셀 좌표계(원점: 좌상단, x 오른쪽 증가, y 아래쪽 증가)를 사용한다.
- 물리 계산 시 y축을 위쪽 양수(up-positive)로 변환하고, 국제 규격 림 지름(0.45m)을
  픽셀→미터 변환 척도(meters_per_pixel)로 사용한다.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass
import math
from typing import Iterable, Sequence

import numpy as np

STANDARD_GRAVITY = 9.80665  # m/s^2
STANDARD_RIM_DIAMETER_M = 0.45  # 국제 규격 농구 림 내경 (45cm)


@dataclass(frozen=True)
class BallSample:
    """단일 프레임에서 관측된 농구공 중심 좌표 (OpenCV 좌상단 원점, 픽셀)."""

    frame_index: int
    time_sec: float
    x_px: float
    y_px: float


@dataclass(frozen=True)
class RimAnnotation:
    """영상 내 림 좌우 양 끝점 (OpenCV 좌상단 원점, 픽셀)."""

    left_x: float
    left_y: float
    right_x: float
    right_y: float

    @property
    def center_x(self) -> float:
        return (self.left_x + self.right_x) * 0.5

    @property
    def center_y(self) -> float:
        return (self.left_y + self.right_y) * 0.5

    @property
    def width_px(self) -> float:
        return math.hypot(self.right_x - self.left_x, self.right_y - self.left_y)

    @property
    def meters_per_pixel(self) -> float:
        if self.width_px <= 1e-6:
            raise ValueError("림 폭(width_px)이 0에 가까워 물리 스케일을 계산할 수 없습니다.")
        return STANDARD_RIM_DIAMETER_M / self.width_px


@dataclass(frozen=True)
class TrajectoryPhysicsResult:
    """GT 궤적의 2차 포물선 피팅 및 물리 타당성 검증 결과."""

    # 공간 포물선: y_up = a * x^2 + b * x + c (픽셀 단위, y_up = -y_px)
    poly_a: float
    poly_b: float
    poly_c: float
    spatial_rms_px: float

    # 림 높이 진입 시점의 입사각 (도, 0~90) 및 림 높이 교차 x 좌표(픽셀)
    entry_angle_deg: float
    crossing_x_px: float
    apex_x_px: float
    apex_y_px: float

    # 시간축 기반 중력가속도 역산 검증
    meters_per_pixel: float
    measured_gravity_mps2: float | None
    gravity_error_pct: float | None
    horizontal_speed_mps: float | None
    physics_sanity_valid: bool

    def to_dict(self) -> dict:
        return asdict(self)


def fit_gt_trajectory(
    samples: Sequence[BallSample],
    rim: RimAnnotation,
    gravity_tolerance_pct: float = 15.0,
) -> TrajectoryPhysicsResult:
    """수동 라벨링된 공 중심점으로부터 GT 입사각과 중력가속도 역산 지표를 계산한다.

    Args:
        samples: 시간순 정렬 여부와 무관한 공 중심 샘플 리스트 (최소 4개 권장).
        rim: 림 좌우 양 끝점 어노테이션.
        gravity_tolerance_pct: 역산된 중력가속도가 표준 중력(9.80665) 대비 허용되는 오차(%).
    """
    if len(samples) < 4:
        raise ValueError(f"포물선 및 물리 검증에는 최소 4개 이상의 공 좌표가 필요합니다 (현재 {len(samples)}개).")

    ordered = sorted(samples, key=lambda s: s.time_sec)
    xs = np.array([s.x_px for s in ordered], dtype=np.float64)
    # OpenCV 좌표계(아래로 증가) → 물리 좌표계(위로 증가)로 부호 반전
    ys_up = np.array([-s.y_px for s in ordered], dtype=np.float64)
    ts = np.array([s.time_sec for s in ordered], dtype=np.float64)

    # 1) 공간 포물선 피팅: y_up(x) = a*x^2 + b*x + c
    a, b, c = np.polyfit(xs, ys_up, 2)
    if a >= -1e-9:
        raise ValueError("아래로 볼록한 포물선이 형성되지 않았습니다 (중력 하강 궤적 아님).")

    predicted_y_up = a * xs * xs + b * xs + c
    spatial_rms_px = float(np.sqrt(np.mean((ys_up - predicted_y_up) ** 2)))

    # 꼭짓점 (픽셀 좌표계로 복원)
    apex_x_px = float(-b / (2.0 * a))
    apex_y_up = float(a * apex_x_px * apex_x_px + b * apex_x_px + c)
    apex_y_px = -apex_y_up

    # 2) 림 높이(y_up = -rim.center_y)에서 하강 방향의 교차점 및 입사각 계산
    rim_y_up = -rim.center_y
    direction = 1.0 if (xs[-1] - xs[0]) >= 0 else -1.0

    # a*x^2 + b*x + (c - rim_y_up) = 0
    disc = b * b - 4.0 * a * (c - rim_y_up)
    if disc >= 0:
        sqrt_disc = math.sqrt(disc)
        roots = [(-b + sqrt_disc) / (2.0 * a), (-b - sqrt_disc) / (2.0 * a)]
        # 하강 구간: dy_up/dx * direction < 0
        descending_roots = [r for r in roots if (2.0 * a * r + b) * direction < 0]
        crossing_x_px = float(descending_roots[0]) if descending_roots else float(rim.center_x)
    else:
        # 궤적 최고점이 림보다 낮은 특수 케이스는 림 중심 x에서 기울기 평가
        crossing_x_px = float(rim.center_x)

    slope_at_crossing = 2.0 * a * crossing_x_px + b
    entry_angle_deg = float(math.degrees(math.atan(abs(slope_at_crossing))))

    # 3) 시간축 기반 중력가속도 역산: y_m(t) = -0.5 * g * t^2 + vy0 * t + y0
    mpp = rim.meters_per_pixel
    t_rel = ts - ts[0]
    measured_g: float | None = None
    gravity_error_pct: float | None = None
    horizontal_speed_mps: float | None = None
    sanity_valid = False

    if float(t_rel[-1]) > 0.05 and len(np.unique(t_rel)) >= 4:
        ys_m = ys_up * mpp
        xs_m = xs * mpp
        ay_t, _, _ = np.polyfit(t_rel, ys_m, 2)
        vx_m, _ = np.polyfit(t_rel, xs_m, 1)

        measured_g = float(-2.0 * ay_t)
        horizontal_speed_mps = float(abs(vx_m))
        if measured_g > 0:
            gravity_error_pct = float(abs(measured_g - STANDARD_GRAVITY) / STANDARD_GRAVITY * 100.0)
            sanity_valid = gravity_error_pct <= gravity_tolerance_pct

    return TrajectoryPhysicsResult(
        poly_a=float(a),
        poly_b=float(b),
        poly_c=float(c),
        spatial_rms_px=spatial_rms_px,
        entry_angle_deg=entry_angle_deg,
        crossing_x_px=crossing_x_px,
        apex_x_px=apex_x_px,
        apex_y_px=apex_y_px,
        meters_per_pixel=float(mpp),
        measured_gravity_mps2=measured_g,
        gravity_error_pct=gravity_error_pct,
        horizontal_speed_mps=horizontal_speed_mps,
        physics_sanity_valid=sanity_valid,
    )


def sample_parabola_points(
    result: TrajectoryPhysicsResult,
    start_x: float,
    end_x: float,
    steps: int = 60,
) -> list[tuple[int, int]]:
    """시각화 오버레이용 포물선 픽셀 좌표 리스트를 생성한다."""
    xs = np.linspace(start_x, end_x, max(steps, 2))
    points: list[tuple[int, int]] = []
    for x in xs:
        y_up = result.poly_a * x * x + result.poly_b * x + result.poly_c
        points.append((int(round(float(x))), int(round(float(-y_up)))))
    return points


def compute_angle_metrics(gt_angles: Iterable[float], pred_angles: Iterable[float]) -> dict[str, float]:
    """GT 입사각과 예측 입사각 목록 사이의 오차 지표(MAE, RMSE, Max, ±2° 적중률)를 계산한다."""
    gt = np.array(list(gt_angles), dtype=np.float64)
    pred = np.array(list(pred_angles), dtype=np.float64)
    if len(gt) == 0 or len(gt) != len(pred):
        raise ValueError("GT와 예측 입사각 개수가 비어 있거나 일치하지 않습니다.")

    errors = pred - gt
    abs_errors = np.abs(errors)
    return {
        "count": float(len(gt)),
        "mae_deg": float(np.mean(abs_errors)),
        "rmse_deg": float(np.sqrt(np.mean(errors ** 2))),
        "bias_deg": float(np.mean(errors)),
        "max_error_deg": float(np.max(abs_errors)),
        "within_2deg_rate": float(np.mean(abs_errors <= 2.0)),
    }


def compute_goal_metrics(gt_made: Iterable[bool], pred_made: Iterable[bool]) -> dict[str, float]:
    """골/노골 이진 분류 지표(Accuracy, Precision, Recall, F1, Confusion Matrix)를 계산한다."""
    gt_list = list(gt_made)
    pred_list = list(pred_made)
    if len(gt_list) == 0 or len(gt_list) != len(pred_list):
        raise ValueError("GT와 예측 골 여부 개수가 비어 있거나 일치하지 않습니다.")

    tp = sum(1 for g, p in zip(gt_list, pred_list) if g and p)
    fp = sum(1 for g, p in zip(gt_list, pred_list) if (not g) and p)
    fn = sum(1 for g, p in zip(gt_list, pred_list) if g and (not p))
    tn = sum(1 for g, p in zip(gt_list, pred_list) if (not g) and (not p))

    total = tp + fp + fn + tn
    accuracy = (tp + tn) / total if total else 0.0
    precision = tp / (tp + fp) if (tp + fp) else 0.0
    recall = tp / (tp + fn) if (tp + fn) else 0.0
    f1 = (2 * precision * recall / (precision + recall)) if (precision + recall) else 0.0

    return {
        "count": float(total),
        "tp": float(tp),
        "fp": float(fp),
        "fn": float(fn),
        "tn": float(tn),
        "accuracy": float(accuracy),
        "precision": float(precision),
        "recall": float(recall),
        "f1": float(f1),
    }
