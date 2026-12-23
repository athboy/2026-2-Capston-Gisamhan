#!/usr/bin/env python3
"""공개 고정 카메라 농구 슈팅 연습 영상을 수집하고 YOLO 림 안정성으로 자동 검증하는 스크립트.

특징:
- `ffmpeg` 없이도 OpenCV가 네이티브 디코딩할 수 있도록 H.264(`avc1`) 단일 MP4 스트림을 우선 다운로드한다.
- Windows OpenCV 한글/이모지 경로 인코딩 오류를 방지하기 위해 순수 ASCII 파일명(`yt_{video_id}.mp4`)으로 저장한다.
- 다운로드 직후 1차 YOLO11n(960px)으로 림 검출률과 프레임 간 림 이동량(카메라 고정 여부)을 검증해
  중계방송이나 림이 안 잡히는 영상을 자동으로 삭제·거부 기록한다.

사용 예 (Windows):
    python ml/goal_classifier/collect_videos.py \
        --out-dir ml/videos \
        --weights ml/weights/arc45_yolo11n_960.pt \
        --target-videos 8
"""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
import math
from pathlib import Path
import re
import sys
from typing import Any
import urllib.request

import numpy as np

from roi_tile_spec import rim_top_plane_center

RIM_CLASS_ID = 1
RIM_CONF_THRESHOLD = 0.45

# 공개 오픈소스 슛 트래커 샘플 영상
DIRECT_SAMPLE_URLS: tuple[tuple[str, str], ...] = (
    (
        "sample_avishah3_test5",
        "https://raw.githubusercontent.com/avishah3/AI-Basketball-Shot-Detection-Tracker/master/video_test_5.mp4",
    ),
)

# 고정 삼각대·슈팅 머신·연속 자유투/3점슛 연습 영상 타겟팅 검색어
DEFAULT_QUERIES: tuple[str, ...] = (
    "100 free throws in a row basketball",
    "100 3 pointers basketball shooting workout",
    "basketball shooting machine workout 100 shots",
    "shooting 100 shots basketball practice",
    "outdoor basketball free throw practice 50",
    "basketball Dr Dish shooting workout",
    "basketball gun shooting session 3 pointers",
    "make 100 three pointers basketball practice",
)

EXCLUDED_TITLE_KEYWORDS: tuple[str, ...] = (
    "2k",
    "nba 2k",
    "full game",
    "podcast",
    "reaction",
    "vs.",
    " vs ",
    "top 10",
    "mixtape",
    "compilation",
    "roblox",
    "vr ",
)

# ffmpeg 없는 환경에서 OpenCV 호환성이 가장 높은 H.264 단일 MP4 스트림 우선 선택 (AV1 회피)
YTDLP_FORMAT = (
    "bv[vcodec^=avc1][height>=480][height<=1080][ext=mp4]/"
    "b[vcodec^=avc1][height>=480][height<=1080][ext=mp4]/"
    "b[vcodec^=avc1][ext=mp4]/"
    "bv[ext=mp4]/"
    "b[ext=mp4]"
)


@dataclass
class CollectedVideo:
    video_id: str
    filename: str
    title: str
    source: str
    url: str
    duration_sec: float
    width: int
    height: int
    fps: float
    rim_hits: int
    sampled_frames: int
    median_rim_drift: float


def _sanitize_id(raw_id: str) -> str:
    return re.sub(r"[^A-Za-z0-9_-]", "_", raw_id)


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


def _load_json(path: Path, default: Any) -> Any:
    if not path.exists():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError):
        return default


def _save_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False), encoding="utf-8")


def _title_is_excluded(title: str) -> bool:
    lower = title.lower()
    return any(kw in lower for kw in EXCLUDED_TITLE_KEYWORDS)


def verify_video_suitability(
    video_path: Path,
    model: object,
    device: str,
    imgsz: int = 960,
    conf: float = 0.35,
    num_samples: int = 24,
    min_rim_hits: int = 8,
    max_median_drift: float = 0.06,
) -> tuple[bool, str, dict[str, float | int]]:
    """영상이 고정/준고정 카메라에서 림이 안정적으로 검출되는지 검증한다."""
    import cv2

    cap = cv2.VideoCapture(str(video_path))
    if not cap.isOpened():
        return False, "opencv_open_failed", {}

    try:
        total_frames = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
        raw_fps = float(cap.get(cv2.CAP_PROP_FPS))
        fps = raw_fps if raw_fps > 0 else 30.0
        width = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH))
        height = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))

        if total_frames < 90 or width <= 0 or height <= 0:
            return False, f"invalid_metadata(frames={total_frames}, {width}x{height})", {}

        start_idx = int(total_frames * 0.10)
        end_idx = max(start_idx + 1, int(total_frames * 0.90))
        sample_indices = np.linspace(start_idx, end_idx - 1, num=num_samples, dtype=int)

        frames: list[np.ndarray] = []
        for idx in sample_indices:
            cap.set(cv2.CAP_PROP_POS_FRAMES, int(idx))
            ok, frame = cap.read()
            if ok and frame is not None:
                frames.append(frame)
    finally:
        cap.release()

    if len(frames) < max(8, num_samples // 2):
        return False, f"decode_too_few_frames({len(frames)})", {}

    rim_centers_norm: list[tuple[float, float]] = []
    chunk_size = 8
    for i in range(0, len(frames), chunk_size):
        chunk = frames[i : i + chunk_size]
        results = model.predict(  # type: ignore[attr-defined]
            chunk, imgsz=imgsz, conf=conf, device=device, verbose=False
        )
        for res in results:
            best_score = -1.0
            best_rim: tuple[float, float, float] | None = None
            if res.boxes is not None and len(res.boxes) > 0:
                xyxy = res.boxes.xyxy.cpu().numpy()
                confs = res.boxes.conf.cpu().numpy()
                clss = res.boxes.cls.cpu().numpy().astype(int)
                for (x1, y1, x2, y2), c, cls_id in zip(xyxy, confs, clss):
                    if cls_id == RIM_CLASS_ID and c >= RIM_CONF_THRESHOLD:
                        rw = max(float(x2 - x1), 1.0)
                        score = float(c) * rw
                        if score > best_score:
                            best_score = score
                            best_rim = rim_top_plane_center(
                                float(x1), float(y1), float(x2), float(y2)
                            )
            if best_rim is not None:
                rim_centers_norm.append((best_rim[0] / width, best_rim[1] / height))

    rim_hits = len(rim_centers_norm)
    duration_sec = total_frames / fps
    stats: dict[str, float | int] = {
        "width": width,
        "height": height,
        "fps": round(fps, 2),
        "duration_sec": round(duration_sec, 2),
        "rim_hits": rim_hits,
        "sampled_frames": len(frames),
        "median_rim_drift": 1.0,
    }

    if rim_hits < min_rim_hits:
        return False, f"low_rim_hits({rim_hits}/{len(frames)})", stats

    drifts = [
        math.hypot(
            rim_centers_norm[k][0] - rim_centers_norm[k - 1][0],
            rim_centers_norm[k][1] - rim_centers_norm[k - 1][1],
        )
        for k in range(1, len(rim_centers_norm))
    ]
    median_drift = float(np.median(drifts)) if drifts else 0.0
    stats["median_rim_drift"] = round(median_drift, 4)

    if median_drift > max_median_drift:
        return False, f"unstable_camera(median_drift={median_drift:.4f})", stats

    return True, "ok", stats


def _download_direct_sample(sample_id: str, url: str, out_dir: Path) -> Path | None:
    dest = out_dir / f"{_sanitize_id(sample_id)}.mp4"
    if dest.exists() and dest.stat().st_size > 10_000:
        return dest
    print(f"[다운로드] 공개 샘플 MP4: {sample_id}")
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
        with urllib.request.urlopen(req, timeout=30) as resp, dest.open("wb") as fp:
            fp.write(resp.read())
        return dest
    except Exception as exc:
        print(f"[경고] 공개 샘플 다운로드 실패 ({sample_id}): {exc}")
        if dest.exists():
            dest.unlink()
        return None


def _download_youtube_video(video_id: str, url: str, out_dir: Path) -> Path | None:
    import yt_dlp

    safe_id = _sanitize_id(video_id)
    target_mp4 = out_dir / f"yt_{safe_id}.mp4"
    if target_mp4.exists() and target_mp4.stat().st_size > 100_000:
        return target_mp4

    ydl_opts = {
        "format": YTDLP_FORMAT,
        "outtmpl": str(out_dir / f"yt_{safe_id}.%(ext)s"),
        "quiet": True,
        "no_warnings": True,
        "noprogress": True,
        "retries": 2,
        "socket_timeout": 20,
        "noplaylist": True,
        "merge_output_format": None,
    }
    try:
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            ydl.download([url])
    except Exception as exc:
        print(f"[경고] 다운로드 실패 ({video_id}): {exc}")
        for leftover in out_dir.glob(f"yt_{safe_id}.*"):
            leftover.unlink(missing_ok=True)
        return None

    if target_mp4.exists() and target_mp4.stat().st_size > 100_000:
        return target_mp4

    matches = sorted(out_dir.glob(f"yt_{safe_id}.mp4"))
    return matches[0] if matches else None


def _search_youtube_candidates(
    query: str,
    max_results: int,
    min_duration: int,
    max_duration: int,
) -> list[dict[str, Any]]:
    import yt_dlp

    ydl_opts = {
        "quiet": True,
        "no_warnings": True,
        "extract_flat": "in_playlist",
        "noplaylist": True,
    }
    candidates: list[dict[str, Any]] = []
    try:
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            info = ydl.extract_info(f"ytsearch{max_results}:{query}", download=False)
    except Exception as exc:
        print(f"[경고] 검색 실패 ('{query}'): {exc}")
        return []

    for entry in (info or {}).get("entries") or []:
        if not entry:
            continue
        vid = entry.get("id")
        title = str(entry.get("title") or "")
        duration = entry.get("duration")
        is_live = bool(entry.get("is_live")) or entry.get("live_status") == "is_live"
        if not vid or is_live:
            continue
        if duration is not None and not (min_duration <= float(duration) <= max_duration):
            continue
        if _title_is_excluded(title):
            continue
        url = entry.get("url") or f"https://www.youtube.com/watch?v={vid}"
        if not str(url).startswith("http"):
            url = f"https://www.youtube.com/watch?v={vid}"
        candidates.append(
            {
                "video_id": str(vid),
                "title": title,
                "url": str(url),
                "duration": float(duration) if duration is not None else 0.0,
                "source": f"ytsearch:{query}",
            }
        )
    return candidates


def _resolve_direct_url_meta(url: str) -> dict[str, Any] | None:
    import yt_dlp

    ydl_opts = {"quiet": True, "no_warnings": True, "noplaylist": True}
    try:
        with yt_dlp.YoutubeDL(ydl_opts) as ydl:
            info = ydl.extract_info(url, download=False)
    except Exception as exc:
        print(f"[경고] URL 메타데이터 조회 실패 ({url}): {exc}")
        return None
    if not info or not info.get("id"):
        return None
    return {
        "video_id": str(info["id"]),
        "title": str(info.get("title") or info["id"]),
        "url": url,
        "duration": float(info.get("duration") or 0.0),
        "source": "direct_url",
    }


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="공개 고정 카메라 농구 슈팅 영상 수집 및 YOLO 검증")
    parser.add_argument("--out-dir", type=Path, default=root / "videos", help="영상 저장 폴더")
    parser.add_argument("--weights", type=Path, default=root / "weights" / "arc45_yolo11n_960.pt", help="검증용 YOLO 가중치")
    parser.add_argument("--target-videos", type=int, default=8, help="목표 합격 영상 수 (기본: 8)")
    parser.add_argument("--min-duration", type=int, default=60, help="최소 영상 길이(초, 기본: 60)")
    parser.add_argument("--max-duration", type=int, default=900, help="최대 영상 길이(초, 기본: 900)")
    parser.add_argument("--max-per-query", type=int, default=6, help="검색어당 후보 수 (기본: 6)")
    parser.add_argument("--urls", nargs="*", default=[], help="추가로 수집할 직접 영상 URL")
    parser.add_argument("--device", type=str, default="0", help="검증 추론 장치 ('0'=CUDA, 'cpu'=CPU)")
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

    try:
        import yt_dlp  # noqa: F401
    except ImportError:
        print("[오류] yt-dlp가 설치되어 있지 않습니다. `pip install yt-dlp`를 실행하세요.", file=sys.stderr)
        return 1

    args.out_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = args.out_dir / "collection_manifest.json"
    rejected_path = args.out_dir / "rejected_ids.json"

    manifest_list: list[dict[str, Any]] = _load_json(manifest_path, [])
    rejected: dict[str, str] = _load_json(rejected_path, {})

    accepted_ids = {
        str(item["video_id"])
        for item in manifest_list
        if (args.out_dir / str(item.get("filename", ""))).exists()
    }
    manifest_list = [
        item for item in manifest_list if str(item["video_id"]) in accepted_ids
    ]

    # manifest에 누락된 기존 yt_*.mp4 / sample_*.mp4도 카운트해 중복 수집 방지
    for existing in sorted(args.out_dir.glob("yt_*.mp4")):
        vid = existing.stem[3:]
        if vid not in accepted_ids:
            accepted_ids.add(vid)

    device = _resolve_device(args.device)
    model = YOLO(str(args.weights))

    print(f"=== 공개 고정 카메라 농구 슈팅 영상 수집 시작 (현재 {len(accepted_ids)} / 목표 {args.target_videos}) ===")

    # 1) 공개 GitHub 샘플 MP4 시도
    for sample_id, sample_url in DIRECT_SAMPLE_URLS:
        if len(accepted_ids) >= args.target_videos:
            break
        if sample_id in accepted_ids or sample_id in rejected:
            continue
        video_path = _download_direct_sample(sample_id, sample_url, args.out_dir)
        if video_path is None:
            continue
        ok, reason, stats = verify_video_suitability(video_path, model, device=device)
        if ok:
            accepted_ids.add(sample_id)
            manifest_list.append(
                asdict(
                    CollectedVideo(
                        video_id=sample_id,
                        filename=video_path.name,
                        title=sample_id,
                        source="github_sample",
                        url=sample_url,
                        duration_sec=float(stats["duration_sec"]),
                        width=int(stats["width"]),
                        height=int(stats["height"]),
                        fps=float(stats["fps"]),
                        rim_hits=int(stats["rim_hits"]),
                        sampled_frames=int(stats["sampled_frames"]),
                        median_rim_drift=float(stats["median_rim_drift"]),
                    )
                )
            )
            _save_json(manifest_path, manifest_list)
            print(
                f"[합격] {video_path.name} | 림 {stats['rim_hits']}/{stats['sampled_frames']} "
                f"| 이동량 중앙값 {stats['median_rim_drift']:.4f}"
            )
        else:
            print(f"[탈락] {sample_id}: {reason}")
            video_path.unlink(missing_ok=True)
            rejected[sample_id] = reason
            _save_json(rejected_path, rejected)

    # 2) 사용자 직접 지정 URL + YouTube 검색 후보
    def _process_candidate(cand: dict[str, Any]) -> None:
        vid = str(cand["video_id"])
        if vid in accepted_ids or vid in rejected:
            return
        print(f"\n[시도] {vid} | {cand['title']} ({cand['duration']:.0f}s)")
        video_path = _download_youtube_video(vid, cand["url"], args.out_dir)
        if video_path is None:
            rejected[vid] = "download_failed"
            _save_json(rejected_path, rejected)
            return

        ok, reason, stats = verify_video_suitability(video_path, model, device=device)
        if ok:
            accepted_ids.add(vid)
            manifest_list.append(
                asdict(
                    CollectedVideo(
                        video_id=vid,
                        filename=video_path.name,
                        title=cand["title"],
                        source=cand["source"],
                        url=cand["url"],
                        duration_sec=float(stats["duration_sec"]),
                        width=int(stats["width"]),
                        height=int(stats["height"]),
                        fps=float(stats["fps"]),
                        rim_hits=int(stats["rim_hits"]),
                        sampled_frames=int(stats["sampled_frames"]),
                        median_rim_drift=float(stats["median_rim_drift"]),
                    )
                )
            )
            _save_json(manifest_path, manifest_list)
            print(
                f"[합격 {len(accepted_ids)}/{args.target_videos}] {video_path.name} | "
                f"{stats['width']}x{stats['height']} {stats['fps']}fps {stats['duration_sec']:.0f}s | "
                f"림 {stats['rim_hits']}/{stats['sampled_frames']} | 이동량 {stats['median_rim_drift']:.4f}"
            )
        else:
            print(f"[탈락] {vid}: {reason}")
            video_path.unlink(missing_ok=True)
            rejected[vid] = reason
            _save_json(rejected_path, rejected)

    for url in args.urls:
        if len(accepted_ids) >= args.target_videos:
            break
        meta = _resolve_direct_url_meta(url)
        if meta is not None:
            _process_candidate(meta)

    seen_query_ids: set[str] = set()
    for query in DEFAULT_QUERIES:
        if len(accepted_ids) >= args.target_videos:
            break
        print(f"\n[검색] '{query}'")
        found = _search_youtube_candidates(
            query,
            max_results=args.max_per_query,
            min_duration=args.min_duration,
            max_duration=args.max_duration,
        )
        for cand in found:
            if len(accepted_ids) >= args.target_videos:
                break
            vid = str(cand["video_id"])
            if vid in seen_query_ids or vid in accepted_ids or vid in rejected:
                continue
            seen_query_ids.add(vid)
            _process_candidate(cand)

    _save_json(manifest_path, manifest_list)
    _save_json(rejected_path, rejected)

    print(
        f"\n=== 수집 완료: 합격 {len(accepted_ids)}개 (manifest {len(manifest_list)}개), "
        f"거부 {len(rejected)}개 → {args.out_dir} ==="
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
