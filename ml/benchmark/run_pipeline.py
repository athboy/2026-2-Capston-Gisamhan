#!/usr/bin/env python3
"""학습된 YOLO + Kalman 추적기 + 하이브리드 골 판정기 오프라인 실행기.

영상을 분석해 evaluate.py(--pred-dir)와 호환되는 예측 JSON을 생성한다.

사용 예:
    python ml/benchmark/run_pipeline.py \
        --weights ml/weights/arc45_yolo11n_640.pt \
        --video ml/videos/shot_01.mov \
        --output ml/benchmark/pred/shot_01.json
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

import numpy as np

from goal_classifier import NetMotionAnalyzer, classify_goal
from physics import RimAnnotation, fit_gt_trajectory
from tracker import BallDetection, BallKalmanTracker, TrackedPoint

BALL_CLASS_ID = 0
RIM_CLASS_ID = 1


def _estimate_rim_from_boxes(rim_boxes: list[tuple[float, float, float, float]]) -> RimAnnotation | None:
    """초기 프레임에서 탐지된 림 박스들의 중앙값으로 안정된 림 좌표를 산출한다."""
    if not rim_boxes:
        return None
    arr = np.array(rim_boxes, dtype=np.float64)
    x1, y1, x2, y2 = np.median(arr, axis=0)
    cy = (y1 + y2) * 0.5
    return RimAnnotation(left_x=float(x1), left_y=float(cy), right_x=float(x2), right_y=float(cy))


def analyze_video(
    video_path: Path,
    weights_path: Path,
    conf_threshold: float = 0.35,
    imgsz: int = 640,
    fps_override: float | None = None,
    rim_override: RimAnnotation | None = None,
) -> dict:
    try:
        import cv2
        from ultralytics import YOLO
    except ImportError as exc:
        raise RuntimeError(
            "opencv-python 또는 ultralytics가 설치되어 있지 않습니다. "
            "`pip install -r ml/train/requirements-gpu.txt`를 실행하세요."
        ) from exc

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        raise RuntimeError(f"영상을 열 수 없습니다: {video_path}")

    raw_fps = float(cap.get(cv2.CAP_PROP_FPS))
    fps = fps_override if (fps_override and fps_override > 0) else (raw_fps if raw_fps > 0 else 60.0)
    model = YOLO(str(weights_path))

    rim_boxes: list[tuple[float, float, float, float]] = []
    per_frame_balls: list[tuple[int, float, list[BallDetection]]] = []
    gray_frames: list[tuple[int, np.ndarray]] = []

    frame_idx = 0
    try:
        while True:
            ok, frame = cap.read()
            if not ok or frame is None:
                break
            time_sec = frame_idx / fps
            gray_frames.append((frame_idx, cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY)))

            results = model.predict(frame, imgsz=imgsz, conf=conf_threshold, verbose=False)
            balls: list[BallDetection] = []
            if results and results[0].boxes is not None:
                boxes = results[0].boxes
                xyxy = boxes.xyxy.cpu().numpy()
                confs = boxes.conf.cpu().numpy()
                clss = boxes.cls.cpu().numpy().astype(int)

                for (x1, y1, x2, y2), conf, cls_id in zip(xyxy, confs, clss):
                    if cls_id == RIM_CLASS_ID and rim_override is None:
                        rim_boxes.append((float(x1), float(y1), float(x2), float(y2)))
                    elif cls_id == BALL_CLASS_ID:
                        balls.append(
                            BallDetection(
                                x_px=float((x1 + x2) * 0.5),
                                y_px=float((y1 + y2) * 0.5),
                                width_px=float(x2 - x1),
                                height_px=float(y2 - y1),
                                confidence=float(conf),
                            )
                        )
            per_frame_balls.append((frame_idx, time_sec, balls))
            frame_idx += 1
    finally:
        cap.release()

    rim = rim_override or _estimate_rim_from_boxes(rim_boxes)
    if rim is None:
        return {
            "shot_id": video_path.stem,
            "video_file": video_path.name,
            "predicted_entry_angle_deg": None,
            "predicted_made": None,
            "error": "림 미탐지",
        }

    # 그물 ROI 모션 에너지 계산
    net_analyzer = NetMotionAnalyzer(rim)
    for f_idx, gray in gray_frames:
        net_analyzer.update(f_idx, gray)

    # Kalman 추적기로 가장 긴 유효 비행 궤적 추출
    tracker = BallKalmanTracker(meters_per_pixel=rim.meters_per_pixel)
    tracks: list[list[TrackedPoint]] = []
    for f_idx, t_sec, balls in per_frame_balls:
        pt = tracker.update(f_idx, t_sec, balls)
        if pt is None and tracker.history:
            tracks.append(tracker.history)
            tracker.reset()
    if tracker.history:
        tracks.append(tracker.history)

    best_track = max(tracks, key=len) if tracks else []
    measured_before_rim = [
        p.to_ball_sample()
        for p in best_track
        if p.is_measured and p.y_px <= rim.center_y + rim.width_px * 0.15
    ]

    entry_angle: float | None = None
    physics_dict: dict | None = None
    if len(measured_before_rim) >= 4:
        try:
            phys = fit_gt_trajectory(measured_before_rim, rim)
            entry_angle = phys.entry_angle_deg
            physics_dict = phys.to_dict()
        except ValueError:
            pass

    # 1차 통과 프레임 추정 후 그물 모션 비율 연동
    preliminary = classify_goal(best_track, rim, net_motion_ratio=None)
    net_ratio = (
        net_analyzer.motion_ratio_around(preliminary.crossing_frame)
        if preliminary.crossing_frame is not None
        else None
    )
    decision = classify_goal(best_track, rim, net_motion_ratio=net_ratio)

    return {
        "shot_id": video_path.stem,
        "video_file": video_path.name,
        "fps": fps,
        "track_length": len(best_track),
        "predicted_entry_angle_deg": entry_angle,
        "predicted_made": decision.made,
        "physics": physics_dict,
        "goal_decision": decision.to_dict(),
    }


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="ARC 45 오프라인 YOLO+Kalman+하이브리드 골 판정 실행기")
    parser.add_argument("--weights", type=Path, required=True, help="학습된 YOLO .pt 가중치 경로")
    parser.add_argument("--video", type=Path, required=True, help="분석할 영상 파일 경로")
    parser.add_argument("--output", type=Path, required=True, help="저장할 예측 JSON 경로")
    parser.add_argument("--conf", type=float, default=0.35, help="YOLO 탐지 신뢰도 임계값 (기본: 0.35)")
    parser.add_argument("--imgsz", type=int, default=640, help="YOLO 입력 해상도 (기본: 640)")
    parser.add_argument("--fps", type=float, default=None, help="실제 촬영 FPS 강제 지정 (예: 120)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    result = analyze_video(
        video_path=args.video,
        weights_path=args.weights,
        conf_threshold=args.conf,
        imgsz=args.imgsz,
        fps_override=args.fps,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(result, indent=2, ensure_ascii=False), encoding="utf-8")
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
