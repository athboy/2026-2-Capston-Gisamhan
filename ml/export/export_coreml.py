#!/usr/bin/env python3
"""학습된 YOLO .pt 가중치를 iOS Core ML (.mlpackage) 모델로 변환하는 스크립트.

macOS(MacBook)에서 실행하는 것을 권장한다 (`coremltools` 호환성 및 Xcode 즉시 검증).

사용 예:
    python ml/export/export_coreml.py \
        --weights ml/weights/arc45_yolo11n_640.pt \
        --imgsz 640 \
        --output BasketballShotAnalyzer/Resources/Arc45Detector.mlpackage
"""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import sys


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="YOLO .pt → iOS Core ML (.mlpackage) 변환기")
    parser.add_argument("--weights", type=Path, required=True, help="학습된 YOLO .pt 파일 경로")
    parser.add_argument("--imgsz", type=int, default=640, help="모델 입력 해상도 (학습 시 해상도와 동일 권장)")
    parser.add_argument("--nms", action=argparse.BooleanOptionalAction, default=True, help="Core ML 모델 내부에 NMS 포함 (기본: True)")
    parser.add_argument("--half", action=argparse.BooleanOptionalAction, default=True, help="FP16 양자화 적용 (Neural Engine 최적화, 기본: True)")
    parser.add_argument("--int8", action="store_true", help="INT8 양자화 적용 (선택)")
    parser.add_argument(
        "--output",
        type=Path,
        default=None,
        help="변환된 .mlpackage를 복사할 최종 경로 (예: BasketballShotAnalyzer/Resources/Arc45Detector.mlpackage)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])

    if not args.weights.exists():
        print(f"[오류] 가중치 파일을 찾을 수 없습니다: {args.weights}", file=sys.stderr)
        return 1

    try:
        from ultralytics import YOLO
    except ImportError:
        print(
            "[오류] ultralytics/coremltools가 설치되어 있지 않습니다.\n"
            "먼저 `pip install -r ml/export/requirements-export.txt`를 실행해 주세요.",
            file=sys.stderr,
        )
        return 1

    print("=== Core ML (.mlpackage) 변환 시작 ===")
    print(f"- 입력 가중치: {args.weights}")
    print(f"- 해상도: {args.imgsz}px | NMS: {args.nms} | FP16: {args.half} | INT8: {args.int8}")

    model = YOLO(str(args.weights))
    is_classifier = getattr(model, "task", None) == "classify"
    use_nms = False if is_classifier else args.nms
    if is_classifier and args.nms:
        print("[안내] 분류(classify) 모델이므로 NMS를 자동으로 비활성화합니다.")

    exported_path = Path(
        model.export(
            format="coreml",
            imgsz=args.imgsz,
            nms=use_nms,
            half=args.half,
            int8=args.int8,
        )
    )
    print(f"[변환 완료] {exported_path}")

    if args.output is not None:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        if args.output.exists():
            if args.output.is_dir():
                shutil.rmtree(args.output)
            else:
                args.output.unlink()
        if exported_path.is_dir():
            shutil.copytree(exported_path, args.output)
        else:
            shutil.copy2(exported_path, args.output)
        print(f"[복사 완료] {args.output}")

    if is_classifier:
        print("\n[확인 사항] iOS 2차 골 분류기 클래스 순서는 `0: made`, `1: miss` (알파벳 순) 입니다.")
    else:
        print("\n[확인 사항] iOS 앱에서 인식할 클래스 라벨은 `0: ball`, `1: rim` 입니다.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
