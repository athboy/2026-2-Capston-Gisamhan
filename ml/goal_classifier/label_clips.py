#!/usr/bin/env python3
"""Rim-ROI 슛 후보 1-Key 초고속 라벨러 (G = 골, M = 노골, S = 건너뛰기, U = 취소).

- 같은 원본 영상에서 추출된 슛들은 해시 기반으로 동일한 분할(train 85% / val 15%)에 배치되어
  데이터 누수(Data Leakage)를 방지한다.
- train 분할에 대해서는 각 96×96 타일 내부만 좌우 반전하는 미러 증강을 자동 생성한다.

사용 예:
    python ml/goal_classifier/label_clips.py \
        --unlabeled-dir ml/datasets/arc45_goal_cls/unlabeled \
        --dataset-dir ml/datasets/arc45_goal_cls
"""

from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import shutil
import sys

import numpy as np

from roi_tile_spec import mirror_tile_montage


def _assign_split(source_stem: str, val_ratio: float = 0.15) -> str:
    digest = hashlib.md5(source_stem.encode("utf-8")).hexdigest()
    bucket = int(digest[:8], 16) / 0xFFFFFFFF
    return "val" if bucket < val_ratio else "train"


def _load_preview_frames(preview_path: Path) -> list[np.ndarray]:
    import cv2

    if not preview_path.exists():
        return []
    cap = cv2.VideoCapture(str(preview_path))
    frames: list[np.ndarray] = []
    while cap.isOpened():
        ok, frame = cap.read()
        if not ok or frame is None:
            break
        frames.append(cv2.resize(frame, (384, 384), interpolation=cv2.INTER_NEAREST))
    cap.release()
    return frames


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="ARC 45 2차 골/노골 1-Key 라벨러")
    parser.add_argument(
        "--unlabeled-dir",
        type=Path,
        default=root / "datasets" / "arc45_goal_cls" / "unlabeled",
        help="extract_candidates.py 출력 폴더",
    )
    parser.add_argument(
        "--dataset-dir",
        type=Path,
        default=root / "datasets" / "arc45_goal_cls",
        help="train/{made,miss}, val/{made,miss} 저장 루트",
    )
    parser.add_argument("--val-ratio", type=float, default=0.15, help="검증 분할 비율 (기본: 0.15)")
    parser.add_argument("--mirror", action=argparse.BooleanOptionalAction, default=True, help="train 타일 단위 좌우 반전 증강 생성")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    import cv2

    args = parse_args(argv if argv is not None else sys.argv[1:])
    montages = sorted(args.unlabeled_dir.glob("*_montage.jpg"))
    if not montages:
        print(f"[안내] 라벨링할 후보가 없습니다: {args.unlabeled_dir}")
        return 0

    for split in ("train", "val"):
        for cls_name in ("made", "miss"):
            (args.dataset_dir / split / cls_name).mkdir(parents=True, exist_ok=True)
    skipped_dir = args.unlabeled_dir / "_skipped"
    skipped_dir.mkdir(parents=True, exist_ok=True)

    print(
        "\n[조작 키 안내]\n"
        "  g : 골 (MADE)\n"
        "  m : 노골 (MISS)\n"
        "  s : 슛 아님 / 건너뛰기 (SKIP)\n"
        "  u : 직전 라벨 취소 (UNDO)\n"
        "  q / ESC : 종료\n"
    )

    window = "ARC 45 Goal Labeler [G:Made | M:Miss | S:Skip | U:Undo | Q:Quit]"
    cv2.namedWindow(window, cv2.WINDOW_NORMAL)

    history: list[tuple[Path, list[Path]]] = []
    idx = 0
    try:
        while 0 <= idx < len(montages):
            montage_path = montages[idx]
            if not montage_path.exists():
                idx += 1
                continue

            clip_id = montage_path.name.replace("_montage.jpg", "")
            meta_path = montage_path.with_name(f"{clip_id}_meta.json")
            preview_path = montage_path.with_name(f"{clip_id}_preview.mp4")

            source_stem = clip_id
            if meta_path.exists():
                meta = json.loads(meta_path.read_text(encoding="utf-8"))
                source_stem = str(meta.get("source_stem", clip_id))

            montage = cv2.imread(str(montage_path))
            if montage is None:
                idx += 1
                continue
            preview_frames = _load_preview_frames(preview_path)
            frame_cursor = 0

            while True:
                left = preview_frames[frame_cursor % len(preview_frames)] if preview_frames else montage
                combined = np.hstack([left, montage])
                cv2.rectangle(combined, (0, 0), (combined.shape[1], 34), (15, 15, 20), -1)
                cv2.putText(
                    combined,
                    f"[{idx + 1}/{len(montages)}] {clip_id} | [G] MADE  [M] MISS  [S] SKIP  [U] UNDO",
                    (10, 23),
                    cv2.FONT_HERSHEY_SIMPLEX,
                    0.55,
                    (0, 225, 255),
                    2,
                )
                cv2.imshow(window, combined)
                key = cv2.waitKey(50) & 0xFF
                frame_cursor += 1

                if key in (ord("q"), 27):
                    return 0
                if key in (ord("g"), ord("m")):
                    cls_name = "made" if key == ord("g") else "miss"
                    split = _assign_split(source_stem, val_ratio=args.val_ratio)
                    dst = args.dataset_dir / split / cls_name / f"{clip_id}.jpg"
                    shutil.copy2(montage_path, dst)
                    created = [dst]
                    if args.mirror and split == "train":
                        mirror_dst = args.dataset_dir / split / cls_name / f"{clip_id}_mirror.jpg"
                        cv2.imwrite(str(mirror_dst), mirror_tile_montage(montage), [int(cv2.IMWRITE_JPEG_QUALITY), 95])
                        created.append(mirror_dst)
                    done_dir = args.unlabeled_dir / "_labeled"
                    done_dir.mkdir(exist_ok=True)
                    moved = done_dir / montage_path.name
                    shutil.move(str(montage_path), str(moved))
                    history.append((moved, created))
                    print(f"[{idx + 1}/{len(montages)}] {clip_id} → {split}/{cls_name}")
                    idx += 1
                    break
                if key == ord("s"):
                    moved = skipped_dir / montage_path.name
                    shutil.move(str(montage_path), str(moved))
                    history.append((moved, []))
                    print(f"[{idx + 1}/{len(montages)}] {clip_id} → skipped")
                    idx += 1
                    break
                if key == ord("u") and history:
                    moved_src, created_files = history.pop()
                    for cf in created_files:
                        if cf.exists():
                            cf.unlink()
                    restored = args.unlabeled_dir / moved_src.name
                    if moved_src.exists():
                        shutil.move(str(moved_src), str(restored))
                    idx = max(0, idx - 1)
                    print(f"[취소] {restored.name} 복원")
                    break
    finally:
        cv2.destroyAllWindows()

    print("\n=== 라벨링 세션 종료 ===")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
