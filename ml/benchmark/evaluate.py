#!/usr/bin/env python3
"""ARC 45 입사각 & 골 판정 정량 벤치마크 평가기.

두 가지 예측 입력 소스를 지원한다:
1. Python ML 파이프라인 예측 JSON 폴더 (--pred-dir)
   - 각 JSON 파일 형식: {"shot_id": "shot_01", "predicted_entry_angle_deg": 45.2, "predicted_made": true}
2. 현재 iOS 앱(SessionStore.csv)에서 내보낸 CSV 파일 (--app-csv)
   - 헤더: 번호,시각,측정 입사각,목표 입사각,차이,판정,골 여부
   - 정렬된 GT JSON 파일 목록과 1:1 순서로 매칭하여 Baseline 정확도를 산출한다.
"""

from __future__ import annotations

import argparse
from collections import defaultdict
import csv
from dataclasses import dataclass
import json
from pathlib import Path
import sys

from physics import compute_angle_metrics, compute_goal_metrics


@dataclass(frozen=True)
class GTRecord:
    shot_id: str
    gt_angle_deg: float
    gt_made: bool
    shot_type: str
    gravity_error_pct: float | None
    physics_sanity_valid: bool


@dataclass(frozen=True)
class PredictionRecord:
    shot_id: str
    pred_angle_deg: float | None
    pred_made: bool | None


def load_gt_records(gt_dir: Path) -> list[GTRecord]:
    records: list[GTRecord] = []
    for path in sorted(gt_dir.glob("*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        physics = data["physics"]
        records.append(
            GTRecord(
                shot_id=str(data.get("shot_id", path.stem)),
                gt_angle_deg=float(physics["entry_angle_deg"]),
                gt_made=bool(data["made"]),
                shot_type=str(data.get("shot_type", "unknown")),
                gravity_error_pct=(
                    float(physics["gravity_error_pct"])
                    if physics.get("gravity_error_pct") is not None
                    else None
                ),
                physics_sanity_valid=bool(physics.get("physics_sanity_valid", False)),
            )
        )
    if not records:
        raise ValueError(f"GT JSON 파일을 찾을 수 없습니다: {gt_dir}")
    return records


def load_predictions_from_dir(pred_dir: Path) -> dict[str, PredictionRecord]:
    preds: dict[str, PredictionRecord] = {}
    for path in sorted(pred_dir.glob("*.json")):
        data = json.loads(path.read_text(encoding="utf-8"))
        shot_id = str(data.get("shot_id", path.stem))
        angle = data.get("predicted_entry_angle_deg")
        made = data.get("predicted_made")
        preds[shot_id] = PredictionRecord(
            shot_id=shot_id,
            pred_angle_deg=float(angle) if angle is not None else None,
            pred_made=bool(made) if made is not None else None,
        )
    return preds


def _parse_korean_goal(value: str) -> bool | None:
    cleaned = value.strip()
    if cleaned in ("골", "true", "True", "1", "made", "MADE"):
        return True
    if cleaned in ("노골", "false", "False", "0", "miss", "MISS"):
        return False
    return None


def load_predictions_from_app_csv(csv_path: Path, gt_records: list[GTRecord]) -> dict[str, PredictionRecord]:
    """iOS 앱 SessionStore.csv 포맷을 읽어 정렬된 GT 목록과 순서대로 매칭한다."""
    rows: list[dict[str, str]] = []
    with csv_path.open("r", encoding="utf-8-sig", newline="") as f:
        reader = csv.DictReader(f)
        for row in reader:
            rows.append(row)

    preds: dict[str, PredictionRecord] = {}
    for idx, gt in enumerate(gt_records):
        if idx >= len(rows):
            break
        row = rows[idx]
        raw_angle = (row.get("측정 입사각") or "").strip()
        raw_goal = (row.get("골 여부") or "").strip()
        preds[gt.shot_id] = PredictionRecord(
            shot_id=gt.shot_id,
            pred_angle_deg=float(raw_angle) if raw_angle else None,
            pred_made=_parse_korean_goal(raw_goal),
        )
    return preds


def evaluate_benchmark(
    gt_records: list[GTRecord],
    predictions: dict[str, PredictionRecord],
    label: str = "Experiment",
) -> str:
    """정량 지표 계산 후 Markdown 형식 리포트 문자열을 반환한다."""
    matched_angle_gt: list[float] = []
    matched_angle_pred: list[float] = []
    matched_goal_gt: list[bool] = []
    matched_goal_pred: list[bool] = []
    per_type_goal: dict[str, list[tuple[bool, bool]]] = defaultdict(list)

    rows_md: list[str] = []
    for gt in gt_records:
        pred = predictions.get(gt.shot_id)
        p_angle = pred.pred_angle_deg if pred else None
        p_made = pred.pred_made if pred else None

        if p_angle is not None:
            matched_angle_gt.append(gt.gt_angle_deg)
            matched_angle_pred.append(p_angle)
            angle_err_str = f"{p_angle - gt.gt_angle_deg:+.2f}°"
            p_angle_str = f"{p_angle:.2f}°"
        else:
            angle_err_str = "미탐지"
            p_angle_str = "-"

        if p_made is not None:
            matched_goal_gt.append(gt.gt_made)
            matched_goal_pred.append(p_made)
            per_type_goal[gt.shot_type].append((gt.gt_made, p_made))
            p_made_str = "골" if p_made else "노골"
            goal_ok = "O" if p_made == gt.gt_made else "X"
        else:
            p_made_str = "-"
            goal_ok = "-"

        g_err_str = f"{gt.gravity_error_pct:.1f}%" if gt.gravity_error_pct is not None else "-"
        rows_md.append(
            f"| `{gt.shot_id}` | {gt.shot_type} | {gt.gt_angle_deg:.2f}° | {p_angle_str} | "
            f"{angle_err_str} | {'골' if gt.gt_made else '노골'} | {p_made_str} | {goal_ok} | {g_err_str} |"
        )

    lines: list[str] = [f"# ARC 45 벤치마크 리포트 — {label}", ""]
    lines.append(f"- **전체 GT 슛 수**: {len(gt_records)}개")
    lines.append(f"- **입사각 검출 성공률**: {len(matched_angle_pred)}/{len(gt_records)} ({len(matched_angle_pred) / len(gt_records) * 100:.1f}%)")

    valid_g = [r.gravity_error_pct for r in gt_records if r.gravity_error_pct is not None]
    if valid_g:
        sanity_pass = sum(1 for r in gt_records if r.physics_sanity_valid)
        lines.append(
            f"- **GT 물리 신뢰도(중력가속도 $g$ 역산 평균 오차)**: "
            f"{sum(valid_g) / len(valid_g):.1f}% (기준 통과 {sanity_pass}/{len(gt_records)})"
        )
    lines.append("")

    # 1) 입사각 요약
    lines.append("## 1. 입사각 정확도 (Entry Angle)")
    if matched_angle_gt:
        am = compute_angle_metrics(matched_angle_gt, matched_angle_pred)
        lines.extend([
            "",
            "| 지표 | 수치 |",
            "| :--- | ---: |",
            f"| MAE (평균 절대 오차) | **{am['mae_deg']:.2f}°** |",
            f"| RMSE | {am['rmse_deg']:.2f}° |",
            f"| Bias (평균 편향) | {am['bias_deg']:+.2f}° |",
            f"| 최대 오차 | {am['max_error_deg']:.2f}° |",
            f"| ±2° 이내 일치율 | {am['within_2deg_rate'] * 100:.1f}% |",
            "",
        ])
    else:
        lines.extend(["", "매칭된 입사각 예측 데이터가 없습니다.", ""])

    # 2) 골 판정 요약
    lines.append("## 2. 골/노골 판정 정확도 (Goal Classification)")
    if matched_goal_gt:
        gm = compute_goal_metrics(matched_goal_gt, matched_goal_pred)
        lines.extend([
            "",
            "| 지표 | 수치 |",
            "| :--- | ---: |",
            f"| Accuracy | **{gm['accuracy'] * 100:.1f}%** |",
            f"| Precision | {gm['precision'] * 100:.1f}% |",
            f"| Recall | {gm['recall'] * 100:.1f}% |",
            f"| F1-Score | **{gm['f1']:.3f}** |",
            f"| Confusion Matrix (TP / FP / FN / TN) | {int(gm['tp'])} / {int(gm['fp'])} / {int(gm['fn'])} / {int(gm['tn'])} |",
            "",
        ])

        if per_type_goal:
            lines.extend([
                "### 슛 유형별 골 판정 정확도",
                "",
                "| 슛 유형 | 정탐 / 전체 | 정확도 |",
                "| :--- | ---: | ---: |",
            ])
            for stype, pairs in sorted(per_type_goal.items()):
                correct = sum(1 for g, p in pairs if g == p)
                lines.append(f"| `{stype}` | {correct}/{len(pairs)} | {correct / len(pairs) * 100:.1f}% |")
            lines.append("")
    else:
        lines.extend(["", "매칭된 골 판정 예측 데이터가 없습니다.", ""])

    # 3) 개별 슛 상세 표
    lines.extend([
        "## 3. 슛별 상세 비교",
        "",
        "| Shot ID | 유형 | GT 각도 | 예측 각도 | 오차 | GT 결과 | 예측 결과 | 일치 | GT $g$ 오차 |",
        "| :--- | :--- | ---: | ---: | ---: | :---: | :---: | :---: | ---: |",
        *rows_md,
        "",
    ])

    return "\n".join(lines)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="ARC 45 입사각·골 판정 정량 벤치마크 평가기")
    parser.add_argument("--gt-dir", type=Path, required=True, help="GT JSON 폴더 경로")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--pred-dir", type=Path, help="Python 예측 JSON 폴더 경로")
    group.add_argument("--app-csv", type=Path, help="iOS 앱에서 내보낸 SessionStore CSV 경로")
    parser.add_argument("--label", type=str, default="Baseline", help="리포트 제목 라벨 (예: Baseline, YOLO11n+Kalman)")
    parser.add_argument("--report", type=Path, default=None, help="Markdown 리포트 저장 경로 (선택)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    gt_records = load_gt_records(args.gt_dir)

    if args.pred_dir is not None:
        predictions = load_predictions_from_dir(args.pred_dir)
    else:
        predictions = load_predictions_from_app_csv(args.app_csv, gt_records)

    report_md = evaluate_benchmark(gt_records, predictions, label=args.label)
    print(report_md)

    if args.report is not None:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(report_md, encoding="utf-8")
        print(f"\n[저장 완료] {args.report}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
