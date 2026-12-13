#!/usr/bin/env python3
"""Roboflow Universe 공개 데이터셋을 내려받아 ARC 45 `ball`/`rim` YOLO 데이터셋으로 병합한다.

처리 순서:
1. 소스별 Roboflow 버전을 YOLO 포맷으로 다운로드 (`ml/datasets/raw/<alias>/`, 이미 있으면 재사용)
2. 소스마다 클래스 이름이 제각각(`basketball`, `Basketball Hoop` 등)이므로
   이름 기준으로 `0=ball`, `1=rim`에 매핑하고 나머지(person, made, shoot, backboard …)는 버린다.
3. 이미지 바이트 MD5로 소스 간 중복 이미지를 제거한다.
4. 소스의 원래 train/valid/test 분할을 그대로 유지한다.
   (같은 영상에서 뽑은 인접 프레임이 train과 val에 섞이면 검증 지표가 부풀려지므로 재분할하지 않는다.)

API 키는 코드에 하드코딩하지 않는다. 환경변수 `ROBOFLOW_API_KEY` 또는 저장소 루트 `.env`에서 읽는다.

사용 예 (Windows PowerShell):
    .\\.venv\\Scripts\\python.exe ml/train/prepare_dataset.py
    .\\.venv\\Scripts\\python.exe ml/train/prepare_dataset.py --skip-download   # 이미 받은 raw만 재병합
"""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import sys
from collections import Counter
from dataclasses import dataclass
from pathlib import Path

import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
ML_ROOT = REPO_ROOT / "ml"

# ARC 45 고정 클래스 ID (dataset.yaml / DATASET_GUIDE.md와 반드시 일치)
BALL_ID = 0
RIM_ID = 1

# 소스 클래스 이름(소문자, 공백/하이픈/밑줄 정규화) → ARC 45 클래스 ID.
# rim은 45cm 물리 스케일 기준이므로 '림(금속 링)'을 뜻하는 이름만 매핑하고,
# backboard / net / hoop-and-pole 같은 큰 영역 라벨은 의도적으로 제외한다.
CLASS_NAME_MAP: dict[str, int] = {
    "ball": BALL_ID,
    "basketball": BALL_ID,
    "rim": RIM_ID,
    "hoop": RIM_ID,
    "basketball hoop": RIM_ID,
    "basketball rim": RIM_ID,
    "basket ball rim": RIM_ID,
    "hoop rim": RIM_ID,
}

SPLIT_ALIASES = {"train": "train", "valid": "val", "val": "val", "test": "test"}
IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".bmp", ".webp"}


@dataclass(frozen=True)
class Source:
    alias: str
    workspace: str
    project: str
    version: int


# 옵션 B (2026-12-12 선정): 대형 베이스 + 촬영 각도/환경이 다른 소형 데이터셋 2종
# 원본 v1에서 클래스가 빠지거나(ua_robot: rim만 존재) 일부만 내보내진(muji: 51장) 문제를 해결하기 위해
# 사용자 워크스페이스(hyun-s-workspace)로 포크 후 전체 클래스·원본 비율 유지 버전(v1)을 생성해 사용한다.
DEFAULT_SOURCES: tuple[Source, ...] = (
    Source("ua_robot", "hyun-s-workspace", "basketball-shooting-robot-sidow", 1),
    Source("jushoop", "jushoop", "basketball-shot", 2),
    Source("muji", "hyun-s-workspace", "basketball-shot-tracker-lp9hm-3ttoo", 1),
)


def normalize_name(name: str) -> str:
    return " ".join(name.lower().replace("-", " ").replace("_", " ").split())


def load_api_key() -> str | None:
    key = os.environ.get("ROBOFLOW_API_KEY")
    if key:
        return key.strip()
    env_file = REPO_ROOT / ".env"
    if env_file.exists():
        for line in env_file.read_text(encoding="utf-8").splitlines():
            if line.strip().startswith("ROBOFLOW_API_KEY="):
                return line.split("=", 1)[1].strip().strip('"').strip("'")
    return None


def download_source(src: Source, raw_root: Path, api_key: str, fmt: str) -> Path:
    target = raw_root / src.alias
    if (target / "data.yaml").exists():
        print(f"[skip] {src.alias}: 이미 다운로드됨 → {target}")
        return target

    from roboflow import Roboflow

    print(f"[download] {src.workspace}/{src.project} v{src.version} → {target}")
    rf = Roboflow(api_key=api_key)
    version = rf.workspace(src.workspace).project(src.project).version(src.version)
    version.download(fmt, location=str(target), overwrite=True)
    return target


def read_class_names(data_yaml: Path) -> list[str]:
    data = yaml.safe_load(data_yaml.read_text(encoding="utf-8"))
    names = data.get("names", [])
    if isinstance(names, dict):
        return [names[k] for k in sorted(names)]
    return list(names)


def build_id_map(names: list[str]) -> dict[int, int]:
    return {
        idx: CLASS_NAME_MAP[normalize_name(n)]
        for idx, n in enumerate(names)
        if normalize_name(n) in CLASS_NAME_MAP
    }


def remap_label_lines(label_path: Path, id_map: dict[int, int]) -> list[str]:
    if not label_path.exists():
        return []
    out: list[str] = []
    for line in label_path.read_text(encoding="utf-8").splitlines():
        parts = line.split()
        if len(parts) < 5:
            continue
        cls = int(float(parts[0]))
        if cls not in id_map:
            continue
        # 세그멘테이션 폴리곤으로 내보내진 라벨은 bbox(cx, cy, w, h)로 축약한다.
        if len(parts) > 5:
            xs = [float(v) for v in parts[1::2]]
            ys = [float(v) for v in parts[2::2]]
            x0, x1, y0, y1 = min(xs), max(xs), min(ys), max(ys)
            coords = [(x0 + x1) / 2, (y0 + y1) / 2, x1 - x0, y1 - y0]
        else:
            coords = [float(v) for v in parts[1:5]]
        out.append(f"{id_map[cls]} " + " ".join(f"{v:.6f}" for v in coords))
    return out


def merge(sources: list[Source], raw_root: Path, out_root: Path, keep_empty: bool) -> None:
    if out_root.exists():
        shutil.rmtree(out_root)
    for split in ("train", "val", "test"):
        (out_root / "images" / split).mkdir(parents=True, exist_ok=True)
        (out_root / "labels" / split).mkdir(parents=True, exist_ok=True)

    seen_hashes: set[str] = set()
    image_counts: Counter[tuple[str, str]] = Counter()
    box_counts: Counter[tuple[str, int]] = Counter()
    dup_count = 0
    empty_count = 0

    for src in sources:
        src_root = raw_root / src.alias
        names = read_class_names(src_root / "data.yaml")
        id_map = build_id_map(names)
        mapped = {names[k]: ("ball" if v == BALL_ID else "rim") for k, v in id_map.items()}
        dropped = [n for i, n in enumerate(names) if i not in id_map]
        print(f"\n[{src.alias}] 클래스 매핑: {mapped}")
        print(f"[{src.alias}] 제외 클래스: {dropped}")
        if RIM_ID not in id_map.values() or BALL_ID not in id_map.values():
            print(f"[경고] {src.alias}: ball 또는 rim 매핑이 없습니다. CLASS_NAME_MAP을 확인하세요.")

        for split_dir in sorted(p for p in src_root.iterdir() if p.is_dir()):
            split = SPLIT_ALIASES.get(split_dir.name)
            if split is None:
                continue
            img_dir = split_dir / "images"
            lbl_dir = split_dir / "labels"
            for img in sorted(img_dir.iterdir()):
                if img.suffix.lower() not in IMAGE_EXTS:
                    continue
                digest = hashlib.md5(img.read_bytes()).hexdigest()
                if digest in seen_hashes:
                    dup_count += 1
                    continue
                seen_hashes.add(digest)

                lines = remap_label_lines(lbl_dir / f"{img.stem}.txt", id_map)
                if not lines and not keep_empty:
                    empty_count += 1
                    continue

                # Roboflow 파일명은 매우 길어 Windows MAX_PATH에 걸릴 수 있으므로 해시 기반으로 짧게 만든다.
                stem = f"{src.alias}_{digest[:16]}"
                shutil.copy2(img, out_root / "images" / split / f"{stem}{img.suffix.lower()}")
                (out_root / "labels" / split / f"{stem}.txt").write_text(
                    "\n".join(lines) + ("\n" if lines else ""), encoding="utf-8"
                )
                image_counts[(src.alias, split)] += 1
                for line in lines:
                    box_counts[(split, int(line.split()[0]))] += 1

    print("\n=== 병합 결과 ===")
    # Ultralytics가 CWD/settings.json과 무관하게 데이터셋을 찾을 수 있도록 절대 경로 data.yaml도 함께 생성한다.
    resolved_yaml = out_root / "data.yaml"
    resolved_yaml.write_text(
        f"path: {out_root.resolve().as_posix()}\n"
        "train: images/train\n"
        "val: images/val\n"
        "test: images/test\n\n"
        "names:\n"
        "  0: ball\n"
        "  1: rim\n",
        encoding="utf-8",
    )
    print(f"- 출력 경로: {out_root}")
    print(f"- YOLO 설정: {resolved_yaml}")
    print(f"- 중복 제거: {dup_count}장, 라벨 없음 제외: {empty_count}장")
    total_by_split = Counter()
    for (alias, split), n in sorted(image_counts.items()):
        print(f"  {alias:10s} {split:5s}: {n:6d}장")
        total_by_split[split] += n
    total = sum(total_by_split.values())
    for split in ("train", "val", "test"):
        n = total_by_split[split]
        ratio = 100 * n / total if total else 0
        print(
            f"- {split:5s}: {n:6d}장 ({ratio:4.1f}%) | "
            f"ball 박스 {box_counts[(split, BALL_ID)]:6d}, rim 박스 {box_counts[(split, RIM_ID)]:6d}"
        )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="ARC 45 ball/rim 데이터셋 다운로드·병합")
    parser.add_argument("--raw-root", type=Path, default=ML_ROOT / "datasets" / "raw")
    parser.add_argument("--out", type=Path, default=ML_ROOT / "datasets" / "arc45_ball_rim")
    parser.add_argument("--format", type=str, default="yolov11", help="Roboflow export 포맷")
    parser.add_argument("--skip-download", action="store_true", help="raw 폴더만 사용해 재병합")
    parser.add_argument(
        "--keep-empty",
        action="store_true",
        help="ball/rim 박스가 없는 이미지도 배경(negative) 샘플로 유지",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    sources = list(DEFAULT_SOURCES)

    if not args.skip_download:
        api_key = load_api_key()
        if not api_key:
            print("[오류] ROBOFLOW_API_KEY 환경변수 또는 저장소 루트 .env가 필요합니다.", file=sys.stderr)
            return 1
        args.raw_root.mkdir(parents=True, exist_ok=True)
        for src in sources:
            download_source(src, args.raw_root, api_key, args.format)

    merge(sources, args.raw_root, args.out, args.keep_empty)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
