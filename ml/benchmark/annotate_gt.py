#!/usr/bin/env python3
"""ARC 45 인터랙티브 GT(Ground Truth) 라벨링 및 물리 검증 도구.

사용 예:
    python ml/benchmark/annotate_gt.py \
        --video ml/videos/shot_01.mov \
        --output ml/benchmark/gt/shot_01.json

iPhone 슬로우모션(120fps) 영상이 30fps로 디코딩되는 경우 --fps 120 옵션을 지정하세요.
"""

from __future__ import annotations

import argparse
from dataclasses import asdict
import json
from pathlib import Path
import sys

import cv2
import numpy as np

from physics import (
    BallSample,
    RimAnnotation,
    STANDARD_GRAVITY,
    fit_gt_trajectory,
    sample_parabola_points,
)

SHOT_TYPES = {
    "1": "swish",
    "2": "rim_in",
    "3": "rim_out",
    "4": "airball_front_back",
    "5": "short_long",
}


class GTAnnotator:
    def __init__(
        self,
        video_path: Path,
        output_path: Path,
        fps_override: float | None = None,
        step_frames: int = 2,
        max_display_width: int = 1280,
    ) -> None:
        self.video_path = video_path
        self.output_path = output_path
        self.step_frames = max(1, step_frames)
        self.max_display_width = max_display_width

        self.cap = cv2.VideoCapture(str(video_path))
        if not self.cap.isOpened():
            raise RuntimeError(f"영상을 열 수 없습니다: {video_path}")

        self.frame_count = int(self.cap.get(cv2.CAP_PROP_FRAME_COUNT))
        raw_fps = float(self.cap.get(cv2.CAP_PROP_FPS))
        self.fps = fps_override if (fps_override and fps_override > 0) else (raw_fps if raw_fps > 0 else 60.0)
        self.width = int(self.cap.get(cv2.CAP_PROP_FRAME_WIDTH))
        self.height = int(self.cap.get(cv2.CAP_PROP_FRAME_HEIGHT))

        self.scale = min(1.0, self.max_display_width / max(self.width, 1))
        self.current_frame_idx = 0
        self.current_frame: np.ndarray | None = None

        self.rim_points: list[tuple[float, float]] = []
        self.samples: dict[int, BallSample] = {}
        self.made: bool | None = None
        self.shot_type: str = "swish"
        self.window_name = "ARC 45 GT Annotator"

    def _read_frame(self, idx: int) -> np.ndarray:
        clamped = max(0, min(idx, max(self.frame_count - 1, 0)))
        self.cap.set(cv2.CAP_PROP_POS_FRAMES, clamped)
        ok, frame = self.cap.read()
        if not ok or frame is None:
            if self.current_frame is not None:
                return self.current_frame
            raise RuntimeError(f"프레임 {clamped}을(를) 읽지 못했습니다.")
        self.current_frame_idx = clamped
        self.current_frame = frame
        return frame

    def _on_mouse(self, event: int, x: int, y: int, flags: int, param: object) -> None:
        if event != cv2.EVENT_LBUTTONDOWN:
            return

        orig_x = x / self.scale
        orig_y = y / self.scale

        if len(self.rim_points) < 2:
            self.rim_points.append((orig_x, orig_y))
            if len(self.rim_points) == 2 and self.rim_points[0][0] > self.rim_points[1][0]:
                # 왼쪽→오른쪽 순서 정규화
                self.rim_points.reverse()
            return

        # 공 중심 기록 후 자동으로 step_frames 만큼 다음 프레임으로 이동
        sample = BallSample(
            frame_index=self.current_frame_idx,
            time_sec=self.current_frame_idx / self.fps,
            x_px=orig_x,
            y_px=orig_y,
        )
        self.samples[self.current_frame_idx] = sample
        self._read_frame(self.current_frame_idx + self.step_frames)

    def _current_rim(self) -> RimAnnotation | None:
        if len(self.rim_points) != 2:
            return None
        (lx, ly), (rx, ry) = self.rim_points
        return RimAnnotation(left_x=lx, left_y=ly, right_x=rx, right_y=ry)

    def _render(self) -> np.ndarray:
        assert self.current_frame is not None
        canvas = self.current_frame.copy()

        # 림 표시
        for pt in self.rim_points:
            cv2.circle(canvas, (int(pt[0]), int(pt[1])), 6, (0, 215, 255), -1)
        rim = self._current_rim()
        if rim is not None:
            cv2.line(
                canvas,
                (int(rim.left_x), int(rim.left_y)),
                (int(rim.right_x), int(rim.right_y)),
                (0, 215, 255),
                2,
            )

        # 공 샘플 점 표시
        ordered_samples = sorted(self.samples.values(), key=lambda s: s.frame_index)
        for s in ordered_samples:
            color = (0, 255, 0) if s.frame_index == self.current_frame_idx else (255, 160, 0)
            cv2.circle(canvas, (int(s.x_px), int(s.y_px)), 5, color, -1)

        # 4점 이상이면 실시간 포물선 프리뷰 및 물리 지표 표시
        status_physics = "Points < 4 (need >= 4 ball clicks)"
        if rim is not None and len(ordered_samples) >= 4:
            try:
                res = fit_gt_trajectory(ordered_samples, rim)
                pts = sample_parabola_points(
                    res,
                    start_x=ordered_samples[0].x_px,
                    end_x=res.crossing_x_px,
                )
                if len(pts) >= 2:
                    cv2.polylines(canvas, [np.array(pts, dtype=np.int32)], False, (0, 255, 255), 2)
                g_str = (
                    f"{res.measured_gravity_mps2:.2f} m/s^2 ({res.gravity_error_pct:.1f}% err)"
                    if res.measured_gravity_mps2 is not None and res.gravity_error_pct is not None
                    else "N/A"
                )
                status_physics = f"GT Angle: {res.entry_angle_deg:.2f} deg | g: {g_str} | RMS: {res.spatial_rms_px:.1f}px"
            except ValueError as exc:
                status_physics = f"Fit pending: {exc}"

        # 상단 HUD 배너 (OpenCV 기본 폰트는 ASCII 영문만 정상 출력)
        overlay = canvas.copy()
        cv2.rectangle(overlay, (0, 0), (self.width, 108), (15, 15, 20), -1)
        canvas = cv2.addWeighted(overlay, 0.72, canvas, 0.28, 0)

        step_msg = (
            "STEP 1: Click RIM LEFT & RIGHT ends"
            if len(self.rim_points) < 2
            else f"STEP 2: Click BALL center (points={len(self.samples)}) | [G] Made / [M] Miss | [S] Save"
        )
        made_str = "MADE" if self.made is True else ("MISS" if self.made is False else "UNSET")

        cv2.putText(
            canvas,
            f"Frame {self.current_frame_idx}/{self.frame_count - 1} ({self.fps:.1f} fps) | Result: {made_str} | Type: {self.shot_type}",
            (16, 28),
            cv2.FONT_HERSHEY_SIMPLEX,
            0.65,
            (255, 255, 255),
            2,
        )
        cv2.putText(canvas, step_msg, (16, 58), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (0, 220, 255), 2)
        cv2.putText(canvas, status_physics, (16, 88), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (120, 255, 160), 2)

        if self.scale < 1.0:
            canvas = cv2.resize(
                canvas,
                (int(self.width * self.scale), int(self.height * self.scale)),
                interpolation=cv2.INTER_AREA,
            )
        return canvas

    def _save(self) -> bool:
        rim = self._current_rim()
        if rim is None:
            print("[안내] 먼저 림 양끝 2점을 클릭해 주세요.")
            return False
        if len(self.samples) < 4:
            print(f"[안내] 공 중심을 최소 4개 프레임 이상 클릭해 주세요 (현재 {len(self.samples)}개).")
            return False
        if self.made is None:
            print("[안내] 골(g) 또는 노골(m) 여부를 먼저 지정해 주세요.")
            return False

        ordered_samples = sorted(self.samples.values(), key=lambda s: s.frame_index)
        physics_res = fit_gt_trajectory(ordered_samples, rim)

        payload = {
            "shot_id": self.output_path.stem,
            "video_file": self.video_path.name,
            "width_px": self.width,
            "height_px": self.height,
            "fps": self.fps,
            "made": self.made,
            "shot_type": self.shot_type,
            "rim": asdict(rim),
            "ball_samples": [asdict(s) for s in ordered_samples],
            "physics": physics_res.to_dict(),
        }

        self.output_path.parent.mkdir(parents=True, exist_ok=True)
        self.output_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False), encoding="utf-8")

        # 포물선 검증 오버레이 PNG 함께 저장
        overlay_path = self.output_path.with_suffix(".png")
        self._read_frame(ordered_samples[-1].frame_index)
        cv2.imwrite(str(overlay_path), self._render())

        print("\n=== GT 저장 완료 ===")
        print(f"- JSON: {self.output_path}")
        print(f"- 검증 이미지: {overlay_path}")
        print(f"- GT 입사각: {physics_res.entry_angle_deg:.2f}° (포물선 RMS 오차: {physics_res.spatial_rms_px:.2f} px)")
        if physics_res.measured_gravity_mps2 is not None and physics_res.gravity_error_pct is not None:
            validity = "통과" if physics_res.physics_sanity_valid else "주의 (스케일/FPS 확인 필요)"
            print(
                f"- 중력가속도 역산: {physics_res.measured_gravity_mps2:.2f} m/s² "
                f"(기준 {STANDARD_GRAVITY:.2f}, 오차 {physics_res.gravity_error_pct:.1f}% → {validity})"
            )
        print(f"- 골 여부: {'골' if self.made else '노골'} ({self.shot_type})")
        return True

    def run(self) -> None:
        self._read_frame(0)
        cv2.namedWindow(self.window_name, cv2.WINDOW_NORMAL)
        cv2.setMouseCallback(self.window_name, self._on_mouse)

        print(
            "\n[조작 키 안내]\n"
            "  마우스 좌클릭 : (1~2회) 림 좌·우 끝점 지정 → (이후) 공 중심점 지정\n"
            "  a / d         : 이전 / 다음 프레임 (1프레임)\n"
            "  z / c         : 이전 / 다음 5프레임\n"
            "  u             : 마지막 공 좌표 취소\n"
            "  r             : 림 좌표 초기화\n"
            "  g / m         : 골(Made) / 노골(Miss) 설정\n"
            "  1~5           : 슛 유형 (1:swish, 2:rim_in, 3:rim_out, 4:airball_front_back, 5:short_long)\n"
            "  s             : GT JSON & 검증 이미지 저장 후 종료\n"
            "  q / ESC       : 저장하지 않고 종료\n"
        )

        try:
            while True:
                cv2.imshow(self.window_name, self._render())
                key = cv2.waitKey(20) & 0xFF
                if key == 255:
                    continue
                if key in (ord("q"), 27):
                    break
                elif key == ord("a"):
                    self._read_frame(self.current_frame_idx - 1)
                elif key == ord("d"):
                    self._read_frame(self.current_frame_idx + 1)
                elif key == ord("z"):
                    self._read_frame(self.current_frame_idx - 5)
                elif key == ord("c"):
                    self._read_frame(self.current_frame_idx + 5)
                elif key == ord("u"):
                    if self.samples:
                        last_key = max(self.samples.keys())
                        self.samples.pop(last_key)
                elif key == ord("r"):
                    self.rim_points.clear()
                elif key == ord("g"):
                    self.made = True
                elif key == ord("m"):
                    self.made = False
                elif chr(key) in SHOT_TYPES:
                    self.shot_type = SHOT_TYPES[chr(key)]
                elif key == ord("s"):
                    if self._save():
                        break
        finally:
            self.cap.release()
            cv2.destroyAllWindows()


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="ARC 45 GT 궤적·골 여부 라벨링 도구")
    parser.add_argument("--video", type=Path, required=True, help="분석할 농구 슈팅 영상 경로")
    parser.add_argument("--output", type=Path, required=True, help="저장할 GT JSON 파일 경로")
    parser.add_argument("--fps", type=float, default=None, help="영상 실제 촬영 FPS 강제 지정 (예: 120)")
    parser.add_argument("--step", type=int, default=2, help="공 클릭 후 자동 이동할 프레임 간격 (기본: 2)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    annotator = GTAnnotator(
        video_path=args.video,
        output_path=args.output,
        fps_override=args.fps,
        step_frames=args.step,
    )
    annotator.run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
