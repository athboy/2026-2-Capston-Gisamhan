#!/usr/bin/env python3
"""농구 영상들에서 슛 순간의 림 주변(Rim-ROI) 4×4 몽타주와 1.5초 미리보기 클립을 자동 추출하는 스크립트.

사용 예 (Windows RTX 4070 Super 권장):
    python ml/goal_classifier/extract_candidates.py \
        --videos-dir ml/videos \
        --weights ml/weights/arc45_yolo11n_960.pt \
        --out-dir ml/datasets/arc45_goal_cls/unlabeled
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

import numpy as np

from roi_tile_spec import (
    TIME_OFFSETS_SEC,
    build_tile_montage,
    crop_rim_roi,
    rim_top_plane_center,
)

BALL_CLASS_ID = 0
RIM_CLASS_ID = 1
VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".avi", ".mkv"}


def _detect_video_candidates(
    video_path: Path,
    model: object,
    out_dir: Path,
    imgsz: int,
    conf: float,
    min_gap_sec: float,
) -> int:
    import cv2

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        print(f"[경고] 영상을 열 수 없습니다: {video_path}")
        return 0

    raw_fps = float(cap.get(cv2.CAP_PROP_FPS))
    fps = raw_fps if raw_fps > 0 else 60.0

    rim_samples: list[tuple[float, float, float]] = []
    timed_frames: list[tuple[float, np.ndarray]] = []
    ball_tracks: list[tuple[float, list[tuple[float, float]]]] = []

    frame_idx = 0
    try:
        while True:
            ok, frame = cap.read()
            if not ok or frame is None:
                break
            t_sec = frame_idx / fps
            timed_frames.append((t_sec, frame))

            results = model.predict(frame, imgsz=imgsz, conf=conf, verbose=False)  # type: ignore[attr-defined]
            balls_in_frame: list[tuple[float, float]] = []
            best_rim_score = -1.0
            best_rim: tuple[float, float, float] | None = None

            if results and results[0].boxes is not None:
                boxes = results[0].boxes
                xyxy = boxes.xyxy.cpu().numpy()
                confs = boxes.conf.cpu().numpy()
                clss = boxes.cls.cpu().numpy().astype(int)

                for (x1, y1, x2, y2), c, cls_id in zip(xyxy, confs, clss):
                    if cls_id == RIM_CLASS_ID and c >= 0.45:
                        w = max(float(x2 - x1), 1.0)
                        score = float(c) * w
                        if score > best_rim_score:
                            best_rim_score = score
                            best_rim = rim_top_plane_center(float(x1), float(y1), float(x2), float(y2))
                    elif cls_id == BALL_CLASS_ID:
                        balls_in_frame.append(((float(x1) + float(x2)) * 0.5, (float(y1) + float(y2)) * 0.5))

            if best_rim is not None:
                rim_samples.append(best_rim)
            ball_tracks.append((t_sec, balls_in_frame))
            frame_idx += 1
    finally:
        cap.release()

    if not rim_samples or not timed_frames:
        print(f"[건너뜀] 림이 탐지되지 않았습니다: {video_path.name}")
        return 0

    arr = np.array(rim_samples, dtype=np.float64)
    rim_cx, rim_cy, rim_w = [float(v) for v in np.median(arr, axis=0)]

    # 공이 림 위쪽/근처(가로 ±1.5*rw, 세로 -2.0*rw ~ +0.8*rw)에 진입한 슛 후보 시점 탐색
    anchor_times: list[float] = []
    last_anchor = -10.0
    for t_sec, balls in ball_tracks:
        if t_sec - last_anchor < min_gap_sec:
            continue
        near = any(
            abs(bx - rim_cx) <= rim_w * 1.5 and (rim_cy - rim_w * 2.0) <= by <= (rim_cy + rim_w * 0.8)
            for bx, by in balls
        )
        if near:
            anchor_times.append(t_sec)
            last_anchor = t_sec

    out_dir.mkdir(parents=True, exist_ok=True)
    saved = 0
    for idx, anchor_t in enumerate(anchor_times, start=1):
        clip_id = f"{video_path.stem}_shot{idx:02d}"
        montage = build_tile_montage(timed_frames, anchor_t, rim_cx, rim_cy, rim_w)
        montage_path = out_dir / f"{clip_id}_montage.jpg"
        cv2.imwrite(str(montage_path), montage, [int(cv2.IMWRITE_JPEG_QUALITY), 95])

        # 사람 라벨링 확인용 1.5초 미리보기 영상 (192×192)
        preview_path = out_dir / f"{clip_id}_preview.mp4"
        t_start = anchor_t + TIME_OFFSETS_SEC[0] - 0.10
        t_end = anchor_t + TIME_OFFSETS_SEC[-1] + 0.20
        clip_frames = [
            crop_rim_roi(f, rim_cx, rim_cy, rim_w, out_size=192)
            for t, f in timed_frames
            if t_start <= t <= t_end
        ]
        if clip_frames:
            fourcc = cv2.VideoWriter_fourcc(*"mp4v")
            writer = cv2.VideoWriter(str(preview_path), fourcc, min(fps, 30.0), (192, 192))
            for cf in clip_frames:
                writer.write(cf)
            writer.release()

        meta = {
            "clip_id": clip_id,
            "source_video": video_path.name,
            "source_stem": video_path.stem,
            "anchor_time_sec": round(anchor_t, 3),
            "rim_cx_px": round(rim_cx, 1),
            "rim_cy_px": round(rim_cy, 1),
            "rim_width_px": round(rim_w, 1),
        }
        (out_dir / f"{clip_id}_meta.json").write_text(
            json.dumps(meta, indent=2, ensure_ascii=False),
            encoding="utf-8",
        )
        saved += 1

    print(f"[추출 완료] {video_path.name} → 슛 후보 {saved}개")
    return saved


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="농구 영상에서 Rim-ROI 4×4 골 분류 후보 자동 추출")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--video", type=Path, help="단일 영상 파일 경로")
    group.add_argument("--videos-dir", type=Path, help="영상 폴더 경로 (재귀 탐색)")
    parser.add_argument("--weights", type=Path, default=root / "weights" / "arc45_yolo11n_960.pt", help="YOLO 공·림 가중치")
    parser.add_argument("--out-dir", type=Path, default=root / "datasets" / "arc45_goal_cls" / "unlabeled", help="후보 출력 폴더")
    parser.add_argument("--imgsz", type=int, default=960, help="YOLO 추론 해상도 (기본: 960)")
    parser.add_argument("--conf", type=float, default=0.30, help="공 탐지 최소 신뢰도 (기본: 0.30)")
    parser.add_argument("--min-gap", type=float, default=2.0, help="슛 후보 간 최소 간격(초, 기본: 2.0)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    if not args.weights.exists():
        print(f"[오류] YOLO 가중치를 찾을 수 없습니다: {args.weights}", file=sys.stderr)
        return 1

    try:
        from ultralytics import YOLO
    except ImportError:
        print("[오류] ultralytics가 설치되어 있지 않습니다.", file=sys.stderr)
        return 1

    videos: list[Path] = []
    if args.video is not None:
        videos = [args.video]
    else:
        videos = sorted(p for p in args.videos_dir.rglob("*") if p.suffix.lower() in VIDEO_EXTS)

    if not videos:
        print("[안내] 처리할 영상 파일이 없습니다.")
        return 0

    model = YOLO(str(args.weights))
    total = 0
    for vp in videos:
        total += _detect_video_candidates(vp, model, args.out_dir, args.imgsz, args.conf, args.min_gap)

    print(f"\n=== 총 {len(videos)}개 영상에서 슛 후보 {total}개 추출 완료 → {args.out_dir} ===")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
