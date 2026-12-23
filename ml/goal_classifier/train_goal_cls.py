#!/usr/bin/env python3
"""Windows RTX 4070 Super용 2차 Rim-ROI 골/노골 분류기(YOLO11n-cls) 학습 및 정량 검증 스크립트.

중요:
- 입력 이미지는 시간순 4×4(384×384) 몽타주이므로 `auto_augment=None`, `fliplr=0.0`, `flipud=0.0`,
  `degrees=0.0`, `erasing=0.0`, `scale=0.02`로 설정해 타일 시간 순서(t0→t15)가 파괴되지 않도록 보호한다.
  (Ultralytics 기본값 `auto_augment="randaugment"`가 켜지면 회전·전단으로 격자가 무너짐!)
- 좌우 반전 증강은 `rebalance_dataset.py` / `label_clips.py`의 타일 단위 반전(`mirror_tile_montage`)으로만 적용된다.

사용 예 (Windows):
    python ml/goal_classifier/train_goal_cls.py \
        --model ml/weights/yolo11n-cls.pt \
        --data ml/datasets/arc45_goal_cls \
        --imgsz 384 --epochs 60 --batch 64 --device 0
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import sys
import time
from typing import Any


def _safe_div(num: float, den: float) -> float:
    return float(num / den) if den > 0 else 0.0


def evaluate_best_model(
    weights_path: Path,
    val_dir: Path,
    imgsz: int,
    device: str,
) -> dict[str, Any]:
    """학습된 최적 가중치로 검증 세트 전체의 정량 지표(Confusion Matrix / Macro F1)를 계산한다."""
    from ultralytics import YOLO

    model = YOLO(str(weights_path))
    names = {int(k): str(v) for k, v in model.names.items()}
    if names != {0: "made", 1: "miss"}:
        raise ValueError(f"클래스 매핑 불일치! 예상={{0: 'made', 1: 'miss'}}, 실제={names}")

    samples: list[tuple[Path, int]] = []
    for cls_idx, cls_name in ((0, "made"), (1, "miss")):
        cls_dir = val_dir / cls_name
        for img_path in sorted(cls_dir.glob("*.jpg")):
            samples.append((img_path, cls_idx))

    if not samples:
        raise RuntimeError(f"검증 이미지가 없습니다: {val_dir}")

    # GPU 워밍업 1회 (추론 시간 측정 안정화)
    _ = model.predict(str(samples[0][0]), imgsz=imgsz, device=device, verbose=False)

    tp = tn = fp = fn = 0
    infer_times_ms: list[float] = []
    misclassified: list[dict[str, Any]] = []

    for img_path, true_idx in samples:
        t0 = time.perf_counter()
        results = model.predict(str(img_path), imgsz=imgsz, device=device, verbose=False)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        infer_times_ms.append(elapsed_ms)

        probs = results[0].probs
        p_made = float(probs.data[0].item())
        p_miss = float(probs.data[1].item())
        pred_idx = 0 if p_made >= 0.5 else 1

        if true_idx == 0 and pred_idx == 0:
            tp += 1
        elif true_idx == 1 and pred_idx == 1:
            tn += 1
        elif true_idx == 1 and pred_idx == 0:
            fp += 1
            misclassified.append(
                {
                    "file": img_path.name,
                    "true": "miss",
                    "pred": "made",
                    "p_made": round(p_made, 4),
                    "p_miss": round(p_miss, 4),
                }
            )
        else:
            fn += 1
            misclassified.append(
                {
                    "file": img_path.name,
                    "true": "made",
                    "pred": "miss",
                    "p_made": round(p_made, 4),
                    "p_miss": round(p_miss, 4),
                }
            )

    total = len(samples)
    accuracy = _safe_div(tp + tn, total)
    made_precision = _safe_div(tp, tp + fp)
    made_recall = _safe_div(tp, tp + fn)
    made_f1 = _safe_div(2 * made_precision * made_recall, made_precision + made_recall)

    miss_precision = _safe_div(tn, tn + fn)
    miss_recall = _safe_div(tn, tn + fp)
    miss_f1 = _safe_div(2 * miss_precision * miss_recall, miss_precision + miss_recall)

    macro_f1 = (made_f1 + miss_f1) * 0.5
    avg_ms = sum(infer_times_ms) / len(infer_times_ms)

    metrics: dict[str, Any] = {
        "weights": str(weights_path),
        "names": names,
        "val_total": total,
        "val_made": tp + fn,
        "val_miss": tn + fp,
        "confusion_matrix": {
            "tp_made_as_made": tp,
            "fn_made_as_miss": fn,
            "fp_miss_as_made": fp,
            "tn_miss_as_miss": tn,
        },
        "accuracy": round(accuracy, 4),
        "made": {
            "precision": round(made_precision, 4),
            "recall": round(made_recall, 4),
            "f1": round(made_f1, 4),
        },
        "miss": {
            "precision": round(miss_precision, 4),
            "recall": round(miss_recall, 4),
            "f1": round(miss_f1, 4),
        },
        "macro_f1": round(macro_f1, 4),
        "avg_inference_ms": round(avg_ms, 2),
        "misclassified": misclassified,
    }
    return metrics


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    local_backbone = root / "weights" / "yolo11n-cls.pt"
    default_model = str(local_backbone) if local_backbone.exists() else "yolo11n-cls.pt"

    parser = argparse.ArgumentParser(description="ARC 45 2차 골/노골 분류기(YOLO11n-cls) 학습 및 검증")
    parser.add_argument("--model", type=str, default=default_model, help="사전학습 분류 백본 경로")
    parser.add_argument("--data", type=Path, default=root / "datasets" / "arc45_goal_cls", help="train/val ImageFolder 경로")
    parser.add_argument("--imgsz", type=int, default=384, help="4×4 몽타주 해상도 (기본: 384)")
    parser.add_argument("--epochs", type=int, default=60, help="학습 에폭 수 (기본: 60)")
    parser.add_argument("--batch", type=int, default=64, help="배치 크기 (RTX 4070 Super 12GB 기준 64 권장)")
    parser.add_argument("--optimizer", type=str, default="AdamW", help="옵티마이저 (기본: AdamW)")
    parser.add_argument("--freeze", type=int, default=5, help="동결할 백본 초반 레이어 수 (0=동결 없음, 기본: 5)")
    parser.add_argument("--lr0", type=float, default=0.0003, help="초기 학습률 (기본: 0.0003)")
    parser.add_argument("--weight-decay", type=float, default=0.01, help="가중치 감쇠 (기본: 0.01)")
    parser.add_argument("--dropout", type=float, default=0.35, help="분류 헤드 드롭아웃 비율 (기본: 0.35)")
    parser.add_argument("--hsv-h", type=float, default=0.5, help="색조 회전 증강 강도 (기본: 0.5)")
    parser.add_argument("--erasing", type=float, default=0.1, help="RandomErasing 비율 (기본: 0.1)")
    parser.add_argument("--device", type=str, default="0", help="학습 장치 ('0'=CUDA GPU, 'mps'=Mac, 'cpu')")
    parser.add_argument("--workers", type=int, default=4, help="데이터 로더 워커 수")
    parser.add_argument("--name", type=str, default="arc45_goal_cls_384", help="실험 이름")
    parser.add_argument("--project", type=Path, default=root / "runs" / "classify", help="결과 저장 폴더")
    parser.add_argument(
        "--export-weights",
        type=Path,
        default=root / "weights" / "arc45_goal_cls.pt",
        help="최종 best.pt 복사 대상 경로",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])

    if not (args.data / "train").exists() or not (args.data / "val").exists():
        print(f"[오류] train/val 폴더가 없습니다: {args.data}", file=sys.stderr)
        return 1

    try:
        from ultralytics import YOLO
    except ImportError:
        print("[오류] ultralytics가 설치되어 있지 않습니다.", file=sys.stderr)
        return 1

    print("=== ARC 45 2차 골/노골 분류기(YOLO11n-cls) 학습 시작 ===")
    print(f"- 백본: {args.model}")
    print(f"- 데이터셋: {args.data}")
    print(f"- 해상도/배치/에폭: {args.imgsz}px / batch={args.batch} / epochs={args.epochs}")
    print(f"- 옵티마이저/freeze/lr0/wd/dropout: {args.optimizer} / {args.freeze} / {args.lr0} / {args.weight_decay} / {args.dropout}")
    print(f"- 증강 보호: auto_augment=None, fliplr=0.0, flipud=0.0, degrees=0.0, erasing={args.erasing}, scale=0.02, hsv_h={args.hsv_h}")

    model = YOLO(args.model)
    results = model.train(
        data=str(args.data),
        imgsz=args.imgsz,
        epochs=args.epochs,
        batch=args.batch,
        device=args.device,
        workers=args.workers,
        project=str(args.project),
        name=args.name,
        optimizer=args.optimizer,
        freeze=args.freeze if args.freeze > 0 else None,
        lr0=args.lr0,
        weight_decay=args.weight_decay,
        dropout=args.dropout,
        amp=True,
        cos_lr=True,
        patience=20,
        exist_ok=True,
        # 4×4 시공간 타일 순서를 보존하기 위해 RandAugment·공간 뒤집기·회전 증강 금지
        auto_augment=None,
        fliplr=0.0,
        flipud=0.0,
        degrees=0.0,
        erasing=args.erasing,
        scale=0.02,
        hsv_h=args.hsv_h,
        hsv_s=0.6,
        hsv_v=0.4,
    )

    save_dir = Path(results.save_dir)
    best_weights = save_dir / "weights" / "best.pt"
    print(f"\n=== 학습 완료: {best_weights} ===")
    if not best_weights.exists():
        print("[오류] best.pt가 생성되지 않았습니다.", file=sys.stderr)
        return 1

    metrics = evaluate_best_model(best_weights, args.data / "val", args.imgsz, args.device)
    metrics_path = save_dir / "val_metrics.json"
    metrics_path.write_text(json.dumps(metrics, indent=2, ensure_ascii=False), encoding="utf-8")

    args.export_weights.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(best_weights, args.export_weights)
    size_mb = args.export_weights.stat().st_size / (1024 * 1024)

    cm = metrics["confusion_matrix"]
    print("\n=== 검증 세트 정량 평가 (val_metrics.json) ===")
    print(f"- 클래스 매핑: {metrics['names']}")
    print(f"- Accuracy : {metrics['accuracy']:.4f} ({cm['tp_made_as_made'] + cm['tn_miss_as_miss']}/{metrics['val_total']})")
    print(f"- Macro F1 : {metrics['macro_f1']:.4f}")
    print(f"- made     : P={metrics['made']['precision']:.4f}  R={metrics['made']['recall']:.4f}  F1={metrics['made']['f1']:.4f}")
    print(f"- miss     : P={metrics['miss']['precision']:.4f}  R={metrics['miss']['recall']:.4f}  F1={metrics['miss']['f1']:.4f}")
    print(f"- Confusion: TP(made→made)={cm['tp_made_as_made']}, FN(made→miss)={cm['fn_made_as_miss']}, "
          f"FP(miss→made)={cm['fp_miss_as_made']}, TN(miss→miss)={cm['tn_miss_as_miss']}")
    print(f"- 평균 추론 시간: {metrics['avg_inference_ms']:.2f} ms / 이미지")
    print(f"- 최종 가중치 저장: {args.export_weights} ({size_mb:.2f} MB)")
    print(
        "\n[다음 단계 — MacBook Core ML 변환]\n"
        "  .venv/bin/python ml/export/export_coreml.py \\\n"
        "    --weights ml/weights/arc45_goal_cls.pt \\\n"
        "    --imgsz 384 \\\n"
        "    --output BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
