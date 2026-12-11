"""ml/benchmark 물리 계산 및 평가기 단위 테스트.

실행:
    python3 -m unittest discover -s ml/benchmark -p "test_*.py" -v
"""

from __future__ import annotations

import json
import math
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

from evaluate import (  # noqa: E402
    evaluate_benchmark,
    load_gt_records,
    load_predictions_from_app_csv,
    load_predictions_from_dir,
)
from physics import (  # noqa: E402
    BallSample,
    RimAnnotation,
    STANDARD_GRAVITY,
    STANDARD_RIM_DIAMETER_M,
    compute_angle_metrics,
    compute_goal_metrics,
    fit_gt_trajectory,
)


class PhysicsAndEvaluatorTest(unittest.TestCase):
    def _make_synthetic_shot(
        self,
        target_entry_angle_deg: float,
        direction: float = 1.0,
        fps: float = 120.0,
        rim_width_px: float = 90.0,
    ) -> tuple[list[BallSample], RimAnnotation]:
        """정확한 물리 포물선(g=9.80665)을 생성해 픽셀 좌표 샘플을 만든다."""
        mpp = STANDARD_RIM_DIAMETER_M / rim_width_px  # 0.005 m/px
        ppm = 1.0 / mpp  # 200 px/m

        rim_cx, rim_cy = 1400.0, 400.0
        rim = RimAnnotation(
            left_x=rim_cx - rim_width_px / 2.0,
            left_y=rim_cy,
            right_x=rim_cx + rim_width_px / 2.0,
            right_y=rim_cy,
        )

        # 림 진입 시점(t=0)에서 수평속도 vx, 수직속도 vy = -|vx| * tan(theta)
        vx_mps = 4.5 * direction
        vy_entry_mps = -abs(vx_mps) * math.tan(math.radians(target_entry_angle_deg))

        # 림 진입 전 -0.80초 ~ -0.05초 구간 샘플 생성
        samples: list[BallSample] = []
        for idx in range(12):
            t_rel_entry = -0.80 + idx * (0.75 / 11.0)
            dx_m = vx_mps * t_rel_entry
            # y_up(t) = vy_entry * t - 0.5 * g * t^2 (t=0에서 림 높이 0)
            dy_up_m = vy_entry_mps * t_rel_entry - 0.5 * STANDARD_GRAVITY * (t_rel_entry ** 2)

            x_px = rim_cx + dx_m * ppm
            y_px = rim_cy - dy_up_m * ppm  # OpenCV 좌상단 원점 변환
            time_sec = t_rel_entry + 1.0
            samples.append(
                BallSample(
                    frame_index=int(round(time_sec * fps)),
                    time_sec=time_sec,
                    x_px=x_px,
                    y_px=y_px,
                )
            )
        return samples, rim

    def test_synthetic_45deg_left_to_right(self) -> None:
        samples, rim = self._make_synthetic_shot(target_entry_angle_deg=45.0, direction=1.0)
        res = fit_gt_trajectory(samples, rim)

        self.assertAlmostEqual(res.entry_angle_deg, 45.0, places=2)
        self.assertIsNotNone(res.measured_gravity_mps2)
        self.assertAlmostEqual(res.measured_gravity_mps2 or 0.0, STANDARD_GRAVITY, places=2)
        self.assertTrue(res.physics_sanity_valid)
        self.assertLess(res.spatial_rms_px, 1e-6)

    def test_synthetic_50deg_right_to_left(self) -> None:
        samples, rim = self._make_synthetic_shot(target_entry_angle_deg=50.0, direction=-1.0)
        res = fit_gt_trajectory(samples, rim)

        self.assertAlmostEqual(res.entry_angle_deg, 50.0, places=2)
        self.assertIsNotNone(res.measured_gravity_mps2)
        self.assertAlmostEqual(res.measured_gravity_mps2 or 0.0, STANDARD_GRAVITY, places=2)
        self.assertTrue(res.physics_sanity_valid)

    def test_angle_and_goal_metrics(self) -> None:
        am = compute_angle_metrics([45.0, 48.0, 42.0], [46.0, 46.5, 45.0])
        # 오차: +1.0, -1.5, +3.0 → MAE = 5.5/3 = 1.8333...
        self.assertAlmostEqual(am["mae_deg"], 5.5 / 3.0, places=4)
        self.assertAlmostEqual(am["within_2deg_rate"], 2.0 / 3.0, places=4)

        gm = compute_goal_metrics([True, True, False, False], [True, False, True, False])
        self.assertEqual(gm["tp"], 1.0)
        self.assertEqual(gm["fp"], 1.0)
        self.assertEqual(gm["fn"], 1.0)
        self.assertEqual(gm["tn"], 1.0)
        self.assertAlmostEqual(gm["accuracy"], 0.5, places=4)
        self.assertAlmostEqual(gm["f1"], 0.5, places=4)

    def test_evaluate_with_app_csv_and_pred_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            gt_dir = tmp_path / "gt"
            pred_dir = tmp_path / "pred"
            gt_dir.mkdir()
            pred_dir.mkdir()

            for i, (angle, made, stype) in enumerate(
                [(45.0, True, "swish"), (41.0, False, "airball_front_back")], start=1
            ):
                shot_id = f"shot_{i:02d}"
                (gt_dir / f"{shot_id}.json").write_text(
                    json.dumps(
                        {
                            "shot_id": shot_id,
                            "made": made,
                            "shot_type": stype,
                            "physics": {
                                "entry_angle_deg": angle,
                                "gravity_error_pct": 2.5,
                                "physics_sanity_valid": True,
                            },
                        }
                    ),
                    encoding="utf-8",
                )
                (pred_dir / f"{shot_id}.json").write_text(
                    json.dumps(
                        {
                            "shot_id": shot_id,
                            "predicted_entry_angle_deg": angle + 1.0,
                            "predicted_made": made,
                        }
                    ),
                    encoding="utf-8",
                )

            app_csv = tmp_path / "session.csv"
            app_csv.write_text(
                "번호,시각,측정 입사각,목표 입사각,차이,판정,골 여부\n"
                "1,2026-12-11T09:00:00Z,46.0,45.0,1.0,안정적,골\n"
                "2,2026-12-11T09:00:10Z,43.0,45.0,-2.0,안정적,골\n",
                encoding="utf-8",
            )

            gt_records = load_gt_records(gt_dir)
            pred_from_dir = load_predictions_from_dir(pred_dir)
            report_dir = evaluate_benchmark(gt_records, pred_from_dir, label="PythonPipeline")
            self.assertIn("MAE (평균 절대 오차) | **1.00°**", report_dir)
            self.assertIn("Accuracy | **100.0%**", report_dir)

            pred_from_csv = load_predictions_from_app_csv(app_csv, gt_records)
            report_csv = evaluate_benchmark(gt_records, pred_from_csv, label="AppBaseline")
            self.assertIn("MAE (평균 절대 오차) | **1.50°**", report_csv)
            self.assertIn("Accuracy | **50.0%**", report_csv)


if __name__ == "__main__":
    unittest.main()
