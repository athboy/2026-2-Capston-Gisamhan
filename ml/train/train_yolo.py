#!/usr/bin/env python3
"""Windows RTX 4070 Super (12GB) 최적화 YOLO11 공·림 탐지 모델 학습 스크립트.

사용 예 (Windows PowerShell / cmd):
    python ml/train/train_yolo.py
    python ml/train/train_yolo.py --model yolo11s.pt --imgsz 960 --batch 16 --epochs 120
"""

from __future__ import annotations

import argparse
from pathlib import Path
import sys

import yaml


def resolve_dataset_yaml(yaml_path: Path, output_dir: Path) -> Path:
    """dataset.yaml의 상대 path를 yaml 파일 위치 기준 절대 경로로 해석한다.

    Ultralytics는 상대 path를 yaml 파일 위치가 아니라 전역 settings.json의 datasets_dir
    기준으로 해석하므로, 절대 경로로 정규화한 사본을 ml/runs 아래에 생성해 넘긴다.
    """
    resolved_src = yaml_path.resolve()
    data = yaml.safe_load(resolved_src.read_text(encoding="utf-8"))
    raw_path = data.get("path")
    if not raw_path or Path(raw_path).is_absolute():
        return resolved_src

    abs_dataset_dir = (resolved_src.parent / raw_path).resolve()
    data["path"] = abs_dataset_dir.as_posix()
    output_dir.mkdir(parents=True, exist_ok=True)
    resolved_yaml = output_dir / f"{resolved_src.stem}_resolved.yaml"
    resolved_yaml.write_text(
        yaml.safe_dump(data, sort_keys=False, allow_unicode=True),
        encoding="utf-8",
    )
    return resolved_yaml


def parse_args(argv: list[str]) -> argparse.Namespace:
    default_data = Path(__file__).resolve().parent / "dataset.yaml"
    default_project = Path(__file__).resolve().parents[1] / "runs" / "detect"

    parser = argparse.ArgumentParser(description="ARC 45 공·림 YOLO 학습 스크립트")
    parser.add_argument("--model", type=str, default="yolo11n.pt", help="사전학습 백본 (기본: yolo11n.pt)")
    parser.add_argument("--data", type=Path, default=default_data, help="YOLO dataset.yaml 경로")
    parser.add_argument("--imgsz", type=int, default=640, help="입력 해상도 (기본: 640, 원거리 비교 시 960)")
    parser.add_argument("--epochs", type=int, default=100, help="학습 에폭 수 (기본: 100)")
    parser.add_argument("--batch", type=int, default=32, help="배치 크기 (RTX 4070 Super 12GB 기준 640→32, 960→16 권장)")
    parser.add_argument("--device", type=str, default="0", help="학습 장치 ('0'=CUDA GPU 0, 'mps'=Mac, 'cpu')")
    parser.add_argument("--workers", type=int, default=4, help="데이터 로더 워커 수 (Windows 안정성 기준 4 권장)")
    parser.add_argument("--name", type=str, default="arc45_yolo11n_640", help="실험 이름")
    parser.add_argument("--project", type=Path, default=default_project, help="학습 결과 저장 루트")
    parser.add_argument("--patience", type=int, default=25, help="조기 종료 patience (기본: 25)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])

    if not args.data.exists():
        print(f"[오류] dataset.yaml을 찾을 수 없습니다: {args.data}", file=sys.stderr)
        return 1

    try:
        from ultralytics import YOLO
    except ImportError:
        print(
            "[오류] ultralytics가 설치되어 있지 않습니다.\n"
            "먼저 `pip install -r ml/train/requirements-gpu.txt`를 실행해 주세요.",
            file=sys.stderr,
        )
        return 1

    resolved_data = resolve_dataset_yaml(args.data, args.project)

    print("=== ARC 45 YOLO 학습 시작 ===")
    print(f"- 모델: {args.model}")
    print(f"- 데이터셋: {args.data} (해석 경로: {resolved_data})")
    print(f"- 해상도/배치/에폭: {args.imgsz}px / batch={args.batch} / epochs={args.epochs}")
    print(f"- 장치: {args.device}")

    model = YOLO(args.model)

    # 실내 체육관 + 야외 코트 조명 변화 및 빠른 농구공(작은 객체)에 맞춘 증강 설정
    train_results = model.train(
        data=str(resolved_data),
        imgsz=args.imgsz,
        epochs=args.epochs,
        batch=args.batch,
        device=args.device,
        workers=args.workers,
        project=str(args.project),
        name=args.name,
        patience=args.patience,
        amp=True,         # RTX 4070 Super FP16 Tensor Core 가속
        cos_lr=True,      # Cosine LR 스케줄러
        mosaic=1.0,       # 작은 공 객체 검출률 향상
        close_mosaic=15,  # 마지막 15에폭은 원본 비율로 정밀 미세조정
        scale=0.5,        # 다양한 촬영 거리 대응
        hsv_h=0.015,
        hsv_s=0.6,
        hsv_v=0.45,       # 실내/야외 밝기 차이 대응
        fliplr=0.5,       # 림 좌/우 방향 모두 대응
        flipud=0.0,       # 중력 방향 반전 금지
        degrees=5.0,      # 약간의 카메라 기울기 대응
    )

    best_weights = Path(train_results.save_dir) / "weights" / "best.pt"
    print(f"\n=== 학습 완료: best.pt → {best_weights} ===")

    if best_weights.exists():
        best_model = YOLO(str(best_weights))
        metrics = best_model.val(
            data=str(resolved_data),
            imgsz=args.imgsz,
            device=args.device,
            project=str(args.project),
            name=f"{args.name}_val",
        )
        print("\n=== 검증(Val) 요약 지표 ===")
        print(f"- mAP@50     : {metrics.box.map50:.4f}")
        print(f"- mAP@50-95  : {metrics.box.map:.4f}")
        print(f"- Precision  : {metrics.box.mp:.4f}")
        print(f"- Recall     : {metrics.box.mr:.4f}")
        print(
            "\n[다음 단계] best.pt를 ml/weights/로 복사한 뒤 MacBook에서 "
            "`python ml/export/export_coreml.py --weights ml/weights/best.pt`로 Core ML 변환을 진행하세요."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
