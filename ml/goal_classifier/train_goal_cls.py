#!/usr/bin/env python3
"""Windows RTX 4070 Super용 2차 Rim-ROI 골/노골 분류기(YOLO11n-cls) 학습 스크립트.

중요:
- 입력 이미지는 시간순 4×4(384×384) 몽타주이므로 `fliplr`, `flipud`, `degrees`, `erasing`을
  반드시 0으로 꺼서 타일 시간 순서(t0→t15)가 뒤섞이지 않도록 보호한다.
- 좌우 반전 증강은 `label_clips.py`의 타일 단위 반전(`mirror_tile_montage`)으로 이미 적용된다.

사용 예 (Windows):
    python ml/goal_classifier/train_goal_cls.py \
        --data ml/datasets/arc45_goal_cls \
        --epochs 60 --batch 64 --device 0
"""

from __future__ import annotations

import argparse
from pathlib import Path
import sys


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="ARC 45 2차 골/노골 분류기(YOLO11n-cls) 학습")
    parser.add_argument("--model", type=str, default="yolo11n-cls.pt", help="사전학습 분류 백본 (기본: yolo11n-cls.pt)")
    parser.add_argument("--data", type=Path, default=root / "datasets" / "arc45_goal_cls", help="train/val ImageFolder 경로")
    parser.add_argument("--imgsz", type=int, default=384, help="4×4 몽타주 해상도 (기본: 384)")
    parser.add_argument("--epochs", type=int, default=60, help="학습 에폭 수 (기본: 60)")
    parser.add_argument("--batch", type=int, default=64, help="배치 크기 (RTX 4070 Super 12GB 기준 64 권장)")
    parser.add_argument("--device", type=str, default="0", help="학습 장치 ('0'=CUDA GPU, 'mps'=Mac, 'cpu')")
    parser.add_argument("--workers", type=int, default=4, help="데이터 로더 워커 수")
    parser.add_argument("--name", type=str, default="arc45_goal_cls_384", help="실험 이름")
    parser.add_argument("--project", type=Path, default=root / "runs" / "classify", help="결과 저장 폴더")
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
    print(f"- 데이터셋: {args.data}")
    print(f"- 해상도/배치/에폭: {args.imgsz}px / batch={args.batch} / epochs={args.epochs}")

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
        amp=True,
        cos_lr=True,
        patience=20,
        # 4×4 시공간 타일 순서를 보존하기 위해 공간 뒤집기·회전·지우기 증강 금지
        fliplr=0.0,
        flipud=0.0,
        degrees=0.0,
        erasing=0.0,
        scale=0.05,
        translate=0.02,
        hsv_h=0.015,
        hsv_s=0.5,
        hsv_v=0.4,
    )

    best_weights = Path(results.save_dir) / "weights" / "best.pt"
    print(f"\n=== 학습 완료: {best_weights} ===")
    if best_weights.exists():
        best_model = YOLO(str(best_weights))
        metrics = best_model.val(data=str(args.data), imgsz=args.imgsz, device=args.device)
        print(f"- Val Top-1 Accuracy: {metrics.top1:.4f}")
        print(
            "\n[다음 단계 — MacBook Core ML 변환]\n"
            "best.pt를 ml/weights/arc45_goal_cls.pt로 복사한 뒤 MacBook에서 아래 명령을 실행하세요:\n"
            "  .venv/bin/python ml/export/export_coreml.py \\\n"
            "    --weights ml/weights/arc45_goal_cls.pt \\\n"
            "    --imgsz 384 \\\n"
            "    --output BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
