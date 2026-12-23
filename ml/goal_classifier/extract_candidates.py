#!/usr/bin/env python3
"""농구 영상들에서 슛 순간의 림 주변(Rim-ROI) 4×4 몽타주와 1.5초 미리보기 클립을 자동 추출하는 스크립트.

긴 연습 영상에서도 메모리 부족(OOM) 없이 고속으로 추출할 수 있도록 2-Pass 스트리밍 구조를 사용한다:
- Pass 1: GPU 배치 추론으로 프레임을 메모리에 쌓지 않고 림 좌표 시계열과 공 궤적만 고속 스캔
- Pass 2: 순차 `grab()/retrieve()` 슬라이딩 윈도우로 필요한 1.5초 구간만 디코딩해 몽타주·미리보기 생성

사용 예 (Windows RTX 4070 Super 권장):
    python ml/goal_classifier/extract_candidates.py \
        --videos-dir ml/videos \
        --weights ml/weights/arc45_yolo11n_960.pt \
        --out-dir ml/datasets/arc45_goal_cls/unlabeled \
        --device 0 --batch 16
"""

from __future__ import annotations

import argparse
from bisect import bisect_left, bisect_right
from collections import deque
from dataclasses import dataclass
import json
import math
from pathlib import Path
import sys
from typing import Sequence

import numpy as np

from roi_tile_spec import (
    TIME_OFFSETS_SEC,
    build_tile_montage,
    crop_rim_roi,
    rim_top_plane_center,
)

BALL_CLASS_ID = 0
RIM_CLASS_ID = 1
RIM_CONF_THRESHOLD = 0.45
VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".avi", ".mkv"}

PRE_CLIP_MARGIN_SEC = 0.12
POST_CLIP_MARGIN_SEC = 0.22


@dataclass(frozen=True)
class ShotAnchor:
    anchor_time_sec: float
    rim_cx_px: float
    rim_cy_px: float
    rim_width_px: float
    t_start: float
    t_end: float


def estimate_local_rim(
    rim_timeline: Sequence[tuple[float, float, float, float]],
    target_t: float,
    window_sec: float = 2.5,
    stability_window: tuple[float, float] = (-0.25, 1.05),
    min_samples: int = 4,
    max_drift_ratio: float = 0.40,
    _timestamps: Sequence[float] | None = None,
) -> tuple[float, float, float] | None:
    """`target_t` 주변 구간의 로컬 림 좌표 중앙값을 구하고, 컷 전환/급격한 패닝을 걸러낸다.

    `rim_timeline` 원소는 `(t_sec, rim_cx, rim_cy, rim_w)` 형식의 시간순 시퀀스여야 한다.
    """
    if not rim_timeline:
        return None

    times = _timestamps if _timestamps is not None else [s[0] for s in rim_timeline]
    lo = bisect_left(times, target_t - window_sec)
    hi = bisect_right(times, target_t + window_sec)
    if hi - lo < min_samples:
        return None

    local_arr = np.array([s[1:4] for s in rim_timeline[lo:hi]], dtype=np.float64)
    med_cx, med_cy, med_w = [float(v) for v in np.median(local_arr, axis=0)]
    if med_w <= 1.0:
        return None

    stab_lo = bisect_left(times, target_t + stability_window[0])
    stab_hi = bisect_right(times, target_t + stability_window[1])
    if stab_hi - stab_lo >= 2:
        max_drift = max(
            math.hypot(s[1] - med_cx, s[2] - med_cy)
            for s in rim_timeline[stab_lo:stab_hi]
        )
        if max_drift > max_drift_ratio * med_w:
            return None

    return med_cx, med_cy, med_w


def find_shot_anchors(
    ball_tracks: Sequence[tuple[float, Sequence[tuple[float, float]]]],
    rim_timeline: Sequence[tuple[float, float, float, float]],
    duration_sec: float,
    min_gap_sec: float = 2.0,
    max_shots: int = 120,
) -> list[tuple[float, tuple[float, float, float]]]:
    """iOS `LiveShotAnalyzer.anchorTime` 기준과 정렬된 슛 후보 시각과 로컬 림 좌표를 탐색한다.

    OpenCV 좌상단 원점 좌표계 기준(`y`가 아래로 증가):
    - 현재 프레임 공이 `|bx - rim_cx| <= 1.4 * rw` 및 `|by - rim_cy| <= 1.4 * rw` 안에 진입
    - 직전 구간 `[t - 0.75, t + 0.10]`에 림 상단 근처/위쪽 공중 검출이 2프레임 이상이며
      최소 1프레임은 `by <= rim_cy - 0.15 * rw`(림 위)여야 드리블·수평 패스를 배제할 수 있다.
    """
    if not ball_tracks or not rim_timeline or max_shots <= 0:
        return []

    max_anchor_t = duration_sec - 1.05
    if max_anchor_t < 0.25:
        return []

    rim_times = [s[0] for s in rim_timeline]
    ball_times = [entry[0] for entry in ball_tracks]

    anchors: list[tuple[float, tuple[float, float, float]]] = []
    last_anchor = -10.0

    for t_sec, balls in ball_tracks:
        if t_sec < 0.25:
            continue
        if t_sec > max_anchor_t:
            break
        if t_sec - last_anchor < min_gap_sec or not balls:
            continue

        local_rim = estimate_local_rim(rim_timeline, t_sec, _timestamps=rim_times)
        if local_rim is None:
            continue
        rim_cx, rim_cy, rim_w = local_rim

        near_rim = any(
            abs(bx - rim_cx) <= 1.4 * rim_w and abs(by - rim_cy) <= 1.4 * rim_w
            for bx, by in balls
        )
        if not near_rim:
            continue

        # 공중 슈팅 사전 필터 (골밑 드리블·수평 패스 제거)
        pre_lo = bisect_left(ball_times, t_sec - 0.75)
        pre_hi = bisect_right(ball_times, t_sec + 0.10)
        elevated_frames = 0
        above_rim_seen = False
        for k in range(pre_lo, pre_hi):
            _, prev_balls = ball_tracks[k]
            frame_elevated = False
            for bx, by in prev_balls:
                if abs(bx - rim_cx) <= 2.5 * rim_w and by <= rim_cy + 0.15 * rim_w:
                    frame_elevated = True
                    if by <= rim_cy - 0.15 * rim_w:
                        above_rim_seen = True
            if frame_elevated:
                elevated_frames += 1

        if elevated_frames < 2 or not above_rim_seen:
            continue

        anchors.append((t_sec, local_rim))
        last_anchor = t_sec
        if len(anchors) >= max_shots:
            break

    return anchors


def _has_existing_outputs(video_stem: str, out_dir: Path) -> bool:
    pattern = f"{video_stem}_shot*_montage.jpg"
    for folder in (out_dir, out_dir / "_labeled", out_dir / "_skipped"):
        if folder.exists() and any(folder.glob(pattern)):
            return True
    return False


def _resolve_device(requested_device: str) -> str:
    if requested_device.lower() == "cpu":
        return "cpu"
    try:
        import torch

        if requested_device.isdigit() and not torch.cuda.is_available():
            print("[안내] CUDA를 사용할 수 없어 CPU로 폴백합니다.")
            return "cpu"
    except ImportError:
        return "cpu"
    return requested_device


def _save_anchor_clip(
    anchor: ShotAnchor,
    clip_id: str,
    video_path: Path,
    fps: float,
    duration_sec: float,
    buffer_frames: Sequence[tuple[float, np.ndarray]],
    out_dir: Path,
) -> bool:
    import cv2

    slice_frames = [
        (t, f) for t, f in buffer_frames if anchor.t_start <= t <= anchor.t_end
    ]
    if not slice_frames:
        return False

    montage = build_tile_montage(
        slice_frames,
        anchor.anchor_time_sec,
        anchor.rim_cx_px,
        anchor.rim_cy_px,
        anchor.rim_width_px,
    )
    montage_path = out_dir / f"{clip_id}_montage.jpg"
    cv2.imwrite(str(montage_path), montage, [int(cv2.IMWRITE_JPEG_QUALITY), 95])

    # 사람 라벨링 확인용 1.5초 미리보기 영상 (192×192)
    preview_path = out_dir / f"{clip_id}_preview.mp4"
    clip_frames = [
        crop_rim_roi(f, anchor.rim_cx_px, anchor.rim_cy_px, anchor.rim_width_px, out_size=192)
        for _, f in slice_frames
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
        "anchor_time_sec": round(anchor.anchor_time_sec, 3),
        "rim_cx_px": round(anchor.rim_cx_px, 1),
        "rim_cy_px": round(anchor.rim_cy_px, 1),
        "rim_width_px": round(anchor.rim_width_px, 1),
        "fps": round(fps, 2),
        "duration_sec": round(duration_sec, 2),
    }
    (out_dir / f"{clip_id}_meta.json").write_text(
        json.dumps(meta, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )
    return True


def _run_batch_predict(
    model: object,
    batch_frames: list[np.ndarray],
    batch_times: list[float],
    imgsz: int,
    conf: float,
    device: str,
    rim_timeline: list[tuple[float, float, float, float]],
    ball_tracks: list[tuple[float, list[tuple[float, float]]]],
) -> None:
    if not batch_frames:
        return

    results = model.predict(  # type: ignore[attr-defined]
        batch_frames,
        imgsz=imgsz,
        conf=conf,
        device=device,
        verbose=False,
    )
    for t_sec, res in zip(batch_times, results):
        balls_in_frame: list[tuple[float, float]] = []
        best_rim_score = -1.0
        best_rim: tuple[float, float, float] | None = None

        if res.boxes is not None and len(res.boxes) > 0:
            boxes = res.boxes
            xyxy = boxes.xyxy.cpu().numpy()
            confs = boxes.conf.cpu().numpy()
            clss = boxes.cls.cpu().numpy().astype(int)

            for (x1, y1, x2, y2), c, cls_id in zip(xyxy, confs, clss):
                if cls_id == RIM_CLASS_ID and c >= RIM_CONF_THRESHOLD:
                    w = max(float(x2 - x1), 1.0)
                    score = float(c) * w
                    if score > best_rim_score:
                        best_rim_score = score
                        best_rim = rim_top_plane_center(
                            float(x1), float(y1), float(x2), float(y2)
                        )
                elif cls_id == BALL_CLASS_ID:
                    balls_in_frame.append(
                        ((float(x1) + float(x2)) * 0.5, (float(y1) + float(y2)) * 0.5)
                    )

        if best_rim is not None:
            rim_timeline.append((t_sec, best_rim[0], best_rim[1], best_rim[2]))
        ball_tracks.append((t_sec, balls_in_frame))


def _detect_video_candidates(
    video_path: Path,
    model: object,
    out_dir: Path,
    imgsz: int,
    conf: float,
    min_gap_sec: float,
    device: str,
    batch_size: int,
    max_shots: int,
    overwrite: bool,
) -> int:
    import cv2

    if not overwrite and _has_existing_outputs(video_path.stem, out_dir):
        print(f"[건너뜀] 이미 추출된 후보가 있습니다: {video_path.name}")
        return 0

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        print(f"[경고] 영상을 열 수 없습니다: {video_path}")
        return 0

    raw_fps = float(cap.get(cv2.CAP_PROP_FPS))
    fps = raw_fps if raw_fps > 0 else 60.0
    stride = max(1, int(round(fps / 30.0))) if fps > 45.0 else 1

    rim_timeline: list[tuple[float, float, float, float]] = []
    ball_tracks: list[tuple[float, list[tuple[float, float]]]] = []
    batch_frames: list[np.ndarray] = []
    batch_times: list[float] = []

    # Pass 1: 프레임을 RAM에 적재하지 않고 GPU 배치 추론으로 림·공 좌표만 고속 스캔
    frame_idx = 0
    try:
        while True:
            ok = cap.grab()
            if not ok:
                break
            if frame_idx % stride == 0:
                ret, frame = cap.retrieve()
                if ret and frame is not None:
                    t_sec = frame_idx / fps
                    batch_frames.append(frame)
                    batch_times.append(t_sec)
                    if len(batch_frames) >= batch_size:
                        _run_batch_predict(
                            model,
                            batch_frames,
                            batch_times,
                            imgsz,
                            conf,
                            device,
                            rim_timeline,
                            ball_tracks,
                        )
                        batch_frames.clear()
                        batch_times.clear()
            frame_idx += 1

        if batch_frames:
            _run_batch_predict(
                model,
                batch_frames,
                batch_times,
                imgsz,
                conf,
                device,
                rim_timeline,
                ball_tracks,
            )
            batch_frames.clear()
            batch_times.clear()
    finally:
        cap.release()

    duration_sec = frame_idx / fps if frame_idx > 0 else 0.0
    if not rim_timeline or duration_sec <= 0:
        print(f"[건너뜀] 림이 탐지되지 않았습니다: {video_path.name}")
        return 0

    raw_anchors = find_shot_anchors(
        ball_tracks=ball_tracks,
        rim_timeline=rim_timeline,
        duration_sec=duration_sec,
        min_gap_sec=min_gap_sec,
        max_shots=max_shots,
    )
    if not raw_anchors:
        print(f"[건너뜀] 조건을 만족하는 슛 후보가 없습니다: {video_path.name}")
        return 0

    anchors = [
        ShotAnchor(
            anchor_time_sec=at,
            rim_cx_px=rcx,
            rim_cy_px=rcy,
            rim_width_px=rw,
            t_start=max(0.0, at + TIME_OFFSETS_SEC[0] - PRE_CLIP_MARGIN_SEC),
            t_end=min(duration_sec, at + TIME_OFFSETS_SEC[-1] + POST_CLIP_MARGIN_SEC),
        )
        for at, (rcx, rcy, rw) in raw_anchors
    ]

    # Pass 2: 순차 grab()/retrieve() 슬라이딩 윈도우로 필요한 1.5초 구간만 정확히 디코딩
    out_dir.mkdir(parents=True, exist_ok=True)
    cap2 = cv2.VideoCapture(str(video_path))
    if not cap2.isOpened():
        print(f"[경고] Pass 2에서 영상을 다시 열 수 없습니다: {video_path}")
        return 0

    saved = 0
    next_save_idx = 0
    buffer: deque[tuple[float, np.ndarray]] = deque()
    frame_idx = 0
    try:
        while next_save_idx < len(anchors):
            ok = cap2.grab()
            if not ok:
                break
            t_sec = frame_idx / fps

            # 종료된 앵커 즉시 저장 및 불필요한 과거 프레임 메모리 해제
            while next_save_idx < len(anchors) and t_sec > anchors[next_save_idx].t_end:
                anchor = anchors[next_save_idx]
                clip_id = f"{video_path.stem}_shot{next_save_idx + 1:02d}"
                if _save_anchor_clip(anchor, clip_id, video_path, fps, duration_sec, buffer, out_dir):
                    saved += 1
                next_save_idx += 1

            if next_save_idx >= len(anchors):
                break

            min_needed_t = anchors[next_save_idx].t_start
            while buffer and buffer[0][0] < min_needed_t:
                buffer.popleft()

            need_decode = False
            for k in range(next_save_idx, len(anchors)):
                a = anchors[k]
                if a.t_start > t_sec:
                    break
                if a.t_start <= t_sec <= a.t_end:
                    need_decode = True
                    break

            if need_decode:
                ret, frame = cap2.retrieve()
                if ret and frame is not None:
                    buffer.append((t_sec, frame))

            frame_idx += 1

        # 영상 끝 도달 시 남은 앵커 저장
        while next_save_idx < len(anchors):
            anchor = anchors[next_save_idx]
            clip_id = f"{video_path.stem}_shot{next_save_idx + 1:02d}"
            if _save_anchor_clip(anchor, clip_id, video_path, fps, duration_sec, buffer, out_dir):
                saved += 1
            next_save_idx += 1
    finally:
        cap2.release()
        buffer.clear()

    print(
        f"[추출 완료] {video_path.name} ({duration_sec:.1f}s, {fps:.1f}fps, stride={stride}) "
        f"→ 슛 후보 {saved}개"
    )
    return saved


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="농구 영상에서 Rim-ROI 4×4 골 분류 후보 자동 추출 (2-Pass GPU)")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--video", type=Path, help="단일 영상 파일 경로")
    group.add_argument("--videos-dir", type=Path, help="영상 폴더 경로 (재귀 탐색)")
    parser.add_argument("--weights", type=Path, default=root / "weights" / "arc45_yolo11n_960.pt", help="YOLO 공·림 가중치")
    parser.add_argument("--out-dir", type=Path, default=root / "datasets" / "arc45_goal_cls" / "unlabeled", help="후보 출력 폴더")
    parser.add_argument("--imgsz", type=int, default=960, help="YOLO 추론 해상도 (기본: 960)")
    parser.add_argument("--conf", type=float, default=0.30, help="공 탐지 최소 신뢰도 (기본: 0.30)")
    parser.add_argument("--min-gap", type=float, default=2.0, help="슛 후보 간 최소 간격(초, 기본: 2.0)")
    parser.add_argument("--device", type=str, default="0", help="추론 장치 ('0'=CUDA GPU, 'cpu'=CPU)")
    parser.add_argument("--batch", type=int, default=16, help="Pass 1 GPU 배치 크기 (기본: 16)")
    parser.add_argument("--max-shots-per-video", type=int, default=120, help="영상당 최대 후보 수 (기본: 120)")
    parser.add_argument("--overwrite", action="store_true", help="기존 추출된 영상도 다시 처리")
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

    device = _resolve_device(args.device)
    model = YOLO(str(args.weights))
    total = 0
    for vp in videos:
        total += _detect_video_candidates(
            vp,
            model,
            args.out_dir,
            args.imgsz,
            args.conf,
            args.min_gap,
            device=device,
            batch_size=max(1, args.batch),
            max_shots=max(1, args.max_shots_per_video),
            overwrite=args.overwrite,
        )

    print(f"\n=== 총 {len(videos)}개 영상에서 슛 후보 {total}개 추출 완료 → {args.out_dir} ===")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
