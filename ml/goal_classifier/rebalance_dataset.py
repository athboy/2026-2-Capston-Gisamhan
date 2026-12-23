#!/usr/bin/env python3
"""2차 Rim-ROI 4×4 골/노골 분류기 데이터셋 영상 단위 균형 재분할 및 교차 배경 치환 보정 스크립트.

처리 내용:
1. 순수 원본 라벨 이미지를 `_originals/{made,miss}/`와 `labels_manifest.json`에 영구 백업한다.
2. 원본 영상(`source_stem`) 단위로 누수(Data Leakage) 없이 `val`의 `made : miss` 비율이
   가장 50:50에 가깝고 실내·야외 다양성이 높은 영상 부분집합을 자동 선택한다.
3. `train`은 타일 단위 좌우 반전(`mirror_tile_montage`)을 적용한 뒤, 배경 지름길(실내=골, 야외=노골)을
   제거하기 위해 양방향 **교차 영상 정적 배경 치환(`swap_static_background`)**과 타일 경계 보존
   미세 지터(`jitter_tile_montage`)로 두 클래스 모두 `target_per_class`까지 균형 증강한다.
4. Ultralytics 이전 캐시(`*.cache`, `*.npy`)를 깨끗이 삭제해 재분할 오염을 방지한다.

사용 예 (Windows):
    python ml/goal_classifier/rebalance_dataset.py \
        --dataset-dir ml/datasets/arc45_goal_cls \
        --target-per-class 480
"""

from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import shutil
import sys
from typing import Any

import numpy as np

from roi_tile_spec import GRID_SIZE, IMAGE_SIZE, TILE_SIZE, mirror_tile_montage

CLASSES = ("made", "miss")


def _is_augmented_stem(stem: str) -> bool:
    return (
        stem.endswith("_mirror")
        or bool(re.search(r"_bal\d+$", stem))
        or bool(re.search(r"_bgswap\d+$", stem))
    )


def _infer_source_stem(clip_id: str, unlabeled_dir: Path) -> str:
    meta_path = unlabeled_dir / f"{clip_id}_meta.json"
    if meta_path.exists():
        try:
            meta = json.loads(meta_path.read_text(encoding="utf-8"))
            stem = meta.get("source_stem")
            if stem:
                return str(stem)
        except (json.JSONDecodeError, OSError):
            pass
    return re.sub(r"_shot\d+$", "", clip_id)


def _split_tiles(montage: np.ndarray) -> np.ndarray:
    """`(384, 384, 3)` 몽타주를 시간순 `(16, 96, 96, 3)` 배열로 분리한다."""
    tiles = np.empty((GRID_SIZE * GRID_SIZE, TILE_SIZE, TILE_SIZE, 3), dtype=np.float32)
    idx = 0
    for row in range(GRID_SIZE):
        y0 = row * TILE_SIZE
        for col in range(GRID_SIZE):
            x0 = col * TILE_SIZE
            tiles[idx] = montage[y0 : y0 + TILE_SIZE, x0 : x0 + TILE_SIZE]
            idx += 1
    return tiles


def _assemble_tiles(tiles: np.ndarray) -> np.ndarray:
    """`(16, 96, 96, 3)` 배열을 `(384, 384, 3)` 몽타주로 조립한다."""
    canvas = np.empty((IMAGE_SIZE, IMAGE_SIZE, 3), dtype=np.uint8)
    idx = 0
    for row in range(GRID_SIZE):
        y0 = row * TILE_SIZE
        for col in range(GRID_SIZE):
            x0 = col * TILE_SIZE
            canvas[y0 : y0 + TILE_SIZE, x0 : x0 + TILE_SIZE] = tiles[idx]
            idx += 1
    return canvas


def extract_static_background(montage: np.ndarray) -> np.ndarray:
    """16개 타일의 픽셀별 시간 중앙값으로 공이 제거된 정적 배경+골대 `(96, 96, 3)`을 추출한다."""
    if montage.shape[:2] != (IMAGE_SIZE, IMAGE_SIZE):
        raise ValueError(f"예상 크기 ({IMAGE_SIZE}, {IMAGE_SIZE}), 실제 {montage.shape[:2]}")
    tiles = _split_tiles(montage)
    return np.median(tiles, axis=0).astype(np.float32)


def swap_static_background(
    montage: np.ndarray,
    target_bg_tile: np.ndarray,
    rng: np.random.Generator,
    max_shift_px: int = 4,
) -> np.ndarray:
    """정적 배경+골대를 다른 영상의 배경으로 치환하고 동적 전경(공·그물 변화)을 합성한다.

    모든 타일이 `roi_tile_spec.py`에 의해 동일한 림 중심·상대 크기로 정렬되어 있으므로,
    실내 골 전경을 야외 배경으로, 야외 노골 전경을 실내 배경으로 교차 합성해
    배경-라벨 간 단축 경로(Background Shortcut)를 무력화할 수 있다.
    """
    import cv2

    if montage.shape[:2] != (IMAGE_SIZE, IMAGE_SIZE):
        raise ValueError(f"예상 크기 ({IMAGE_SIZE}, {IMAGE_SIZE}), 실제 {montage.shape[:2]}")
    if target_bg_tile.shape[:2] != (TILE_SIZE, TILE_SIZE):
        raise ValueError(
            f"target_bg_tile 예상 크기 ({TILE_SIZE}, {TILE_SIZE}), 실제 {target_bg_tile.shape[:2]}"
        )

    self_tiles = _split_tiles(montage)
    self_bg = np.median(self_tiles, axis=0)
    delta = self_tiles - self_bg[None, ...]
    diff_mag = np.max(np.abs(delta), axis=-1, keepdims=True)

    # 소프트 전경 알파 마스크: 작은 노이즈는 배경으로, 큰 공·그물 변화는 전경으로 보존
    alpha_fg = np.clip((diff_mag - 12.0) / 28.0, 0.0, 1.0)

    target_bg = target_bg_tile.astype(np.float32)
    lum_shift = float(np.mean(target_bg) - np.mean(self_bg)) * 0.35
    fg_adapted = np.clip(self_tiles + lum_shift, 0.0, 255.0)
    bg_modulated = np.clip(target_bg[None, ...] + delta * 0.80, 0.0, 255.0)

    composed_tiles = np.clip(
        alpha_fg * fg_adapted + (1.0 - alpha_fg) * bg_modulated, 0.0, 255.0
    ).astype(np.uint8)
    composed = _assemble_tiles(composed_tiles)

    # 30% 확률로 그레이스케일 3채널 복제를 적용해 색상 단서 의존도를 추가 축소
    if float(rng.random()) < 0.30:
        gray = cv2.cvtColor(composed, cv2.COLOR_BGR2GRAY)
        composed = cv2.cvtColor(gray, cv2.COLOR_GRAY2BGR)

    return jitter_tile_montage(composed, rng=rng, max_shift_px=max_shift_px)


def backup_and_load_originals(dataset_dir: Path) -> list[dict[str, str]]:
    """순수 원본 이미지를 `_originals/{made,miss}/`에 백업하고 메타데이터 목록을 반환한다."""
    originals_dir = dataset_dir / "_originals"
    for cls_name in CLASSES:
        (originals_dir / cls_name).mkdir(parents=True, exist_ok=True)

    has_backup = any(
        any((originals_dir / cls_name).glob("*.jpg")) for cls_name in CLASSES
    )
    if not has_backup:
        copied = 0
        for split in ("train", "val"):
            for cls_name in CLASSES:
                src_dir = dataset_dir / split / cls_name
                if not src_dir.exists():
                    continue
                for img_path in sorted(src_dir.glob("*.jpg")):
                    if _is_augmented_stem(img_path.stem):
                        continue
                    dst_path = originals_dir / cls_name / img_path.name
                    if not dst_path.exists():
                        shutil.copy2(img_path, dst_path)
                        copied += 1
        print(f"[백업 완료] 순수 원본 {copied}장 → {originals_dir}")

    unlabeled_dir = dataset_dir / "unlabeled"
    records: list[dict[str, str]] = []
    for cls_name in CLASSES:
        for img_path in sorted((originals_dir / cls_name).glob("*.jpg")):
            clip_id = img_path.stem
            records.append(
                {
                    "clip_id": clip_id,
                    "cls_name": cls_name,
                    "source_stem": _infer_source_stem(clip_id, unlabeled_dir),
                    "filename": img_path.name,
                }
            )

    manifest_path = dataset_dir / "labels_manifest.json"
    manifest_path.write_text(
        json.dumps(records, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )
    return records


def select_balanced_val_sources(
    source_counts: dict[str, tuple[int, int]],
    val_ratio: float = 0.15,
) -> set[str]:
    """영상 단위 분리(누수 0%) 조건 하에 가장 50:50에 가까운 `val` 영상 집합을 찾는다."""
    keys = sorted(source_counts.keys())
    if not keys:
        return set()

    total_made = sum(source_counts[k][0] for k in keys)
    total_miss = sum(source_counts[k][1] for k in keys)
    total = total_made + total_miss
    if total == 0:
        return set()

    min_val_total = max(2, int(np.floor(0.10 * total)))
    max_val_total = max(min_val_total, int(np.ceil(0.25 * total)))
    min_val_made = max(1, min(10, total_made // 4))
    min_val_miss = max(1, min(10, total_miss // 4))

    def _cost(subset_keys: list[str], vm: int, vx: int) -> float:
        vt = vm + vx
        imbalance = abs(vm - vx) / vt
        ratio_err = abs(vt / total - val_ratio)
        diversity_bonus = -0.01 * len(subset_keys)
        return imbalance * 2.0 + ratio_err * 0.5 + diversity_bonus

    if len(keys) <= 20:
        best_cost = float("inf")
        best_subset: list[str] = []
        n = len(keys)
        for mask in range(1, 1 << n):
            subset_keys = [keys[i] for i in range(n) if (mask >> i) & 1]
            vm = sum(source_counts[k][0] for k in subset_keys)
            vx = sum(source_counts[k][1] for k in subset_keys)
            vt = vm + vx
            if not (min_val_total <= vt <= max_val_total):
                continue
            if vm < min_val_made or vx < min_val_miss:
                continue
            c = _cost(subset_keys, vm, vx)
            if c < best_cost:
                best_cost = c
                best_subset = subset_keys
        if best_subset:
            return set(best_subset)

    # K > 20 또는 엄격 조건 미충족 시 그리디 폴백
    remaining = list(keys)
    chosen: list[str] = []
    cur_m, cur_x = 0, 0
    target_total = max(2, int(round(total * val_ratio)))
    while remaining and (cur_m + cur_x) < target_total:
        best_k = None
        best_score = float("inf")
        for k in remaining:
            m, x = source_counts[k]
            nm, nx = cur_m + m, cur_x + x
            nt = nm + nx
            if nt == 0 or (chosen and nt > max_val_total):
                continue
            s = _cost(chosen + [k], nm, nx)
            if s < best_score:
                best_score = s
                best_k = k
        if best_k is None:
            break
        chosen.append(best_k)
        remaining.remove(best_k)
        cur_m += source_counts[best_k][0]
        cur_x += source_counts[best_k][1]

    return set(chosen)


def jitter_tile_montage(
    montage: np.ndarray,
    rng: np.random.Generator,
    max_shift_px: int = 4,
) -> np.ndarray:
    """각 96×96 타일 경계를 침범하지 않도록 개별 패딩·크롭 미세 이동과 밝기/대비 변형을 적용한다."""
    import cv2

    if montage.shape[:2] != (IMAGE_SIZE, IMAGE_SIZE):
        raise ValueError(f"예상 크기 ({IMAGE_SIZE}, {IMAGE_SIZE}), 실제 {montage.shape[:2]}")

    dx = int(rng.integers(-max_shift_px, max_shift_px + 1)) if max_shift_px > 0 else 0
    dy = int(rng.integers(-max_shift_px, max_shift_px + 1)) if max_shift_px > 0 else 0

    out = np.empty_like(montage)
    for row in range(GRID_SIZE):
        y0 = row * TILE_SIZE
        for col in range(GRID_SIZE):
            x0 = col * TILE_SIZE
            tile = montage[y0 : y0 + TILE_SIZE, x0 : x0 + TILE_SIZE]
            if max_shift_px > 0:
                padded = cv2.copyMakeBorder(
                    tile,
                    max_shift_px,
                    max_shift_px,
                    max_shift_px,
                    max_shift_px,
                    borderType=cv2.BORDER_REPLICATE,
                )
                sy = max_shift_px + dy
                sx = max_shift_px + dx
                shifted = padded[sy : sy + TILE_SIZE, sx : sx + TILE_SIZE]
            else:
                shifted = tile
            out[y0 : y0 + TILE_SIZE, x0 : x0 + TILE_SIZE] = shifted

    alpha = float(rng.uniform(0.90, 1.10))
    beta = float(rng.uniform(-10.0, 10.0))
    adjusted = out.astype(np.float32) * alpha + beta
    return np.clip(adjusted, 0.0, 255.0).astype(np.uint8)


def _clear_split_and_caches(dataset_dir: Path) -> None:
    for cache_file in dataset_dir.glob("*.cache"):
        cache_file.unlink(missing_ok=True)
    for split in ("train", "val"):
        split_dir = dataset_dir / split
        if split_dir.exists():
            for cache_file in split_dir.glob("*.cache"):
                cache_file.unlink(missing_ok=True)
        for cls_name in CLASSES:
            cls_dir = split_dir / cls_name
            cls_dir.mkdir(parents=True, exist_ok=True)
            for ext in ("*.jpg", "*.npy"):
                for f in cls_dir.glob(ext):
                    f.unlink(missing_ok=True)


def rebuild_splits(
    dataset_dir: Path,
    val_ratio: float = 0.15,
    balance_train: bool = True,
    target_per_class: int = 480,
    seed: int = 42,
) -> dict[str, Any]:
    """백업된 원본으로부터 누수 방지 `val`(원본) 및 교차 배경 치환 균형 `train`을 재구축한다."""
    import cv2

    records = backup_and_load_originals(dataset_dir)
    if not records:
        raise RuntimeError(f"원본 라벨 이미지를 찾을 수 없습니다: {dataset_dir}")

    source_counts_raw: dict[str, list[int]] = {}
    for rec in records:
        st = rec["source_stem"]
        source_counts_raw.setdefault(st, [0, 0])
        if rec["cls_name"] == "made":
            source_counts_raw[st][0] += 1
        else:
            source_counts_raw[st][1] += 1
    source_counts = {k: (v[0], v[1]) for k, v in source_counts_raw.items()}

    val_sources = select_balanced_val_sources(source_counts, val_ratio=val_ratio)
    if not val_sources:
        raise RuntimeError("적절한 val 영상 부분집합을 찾을 수 없습니다.")

    _clear_split_and_caches(dataset_dir)
    originals_dir = dataset_dir / "_originals"

    train_base: dict[str, list[tuple[str, str, np.ndarray, np.ndarray]]] = {
        "made": [],
        "miss": [],
    }
    bg_by_source: dict[str, list[np.ndarray]] = {}
    clips_by_cls_and_source: dict[str, dict[str, list[tuple[str, np.ndarray]]]] = {
        "made": {},
        "miss": {},
    }

    val_counts = Counter()
    train_orig_counts = Counter()
    train_mirror_counts = Counter()

    for rec in records:
        cls_name = rec["cls_name"]
        clip_id = rec["clip_id"]
        src_stem = rec["source_stem"]
        src_path = originals_dir / cls_name / rec["filename"]

        if src_stem in val_sources:
            dst_path = dataset_dir / "val" / cls_name / rec["filename"]
            shutil.copy2(src_path, dst_path)
            val_counts[cls_name] += 1
        else:
            dst_path = dataset_dir / "train" / cls_name / rec["filename"]
            shutil.copy2(src_path, dst_path)
            train_orig_counts[cls_name] += 1

            img = cv2.imread(str(src_path))
            if img is None:
                continue
            bg_tile = extract_static_background(img)
            bg_by_source.setdefault(src_stem, []).append(bg_tile)

            train_base[cls_name].append((clip_id, src_stem, img, bg_tile))
            clips_by_cls_and_source[cls_name].setdefault(src_stem, []).append((clip_id, img))

            mirrored = mirror_tile_montage(img)
            mirror_path = dataset_dir / "train" / cls_name / f"{clip_id}_mirror.jpg"
            cv2.imwrite(str(mirror_path), mirrored, [int(cv2.IMWRITE_JPEG_QUALITY), 95])
            train_mirror_counts[cls_name] += 1

            mirr_bg_tile = bg_tile[:, ::-1].copy()
            bg_by_source[src_stem].append(mirr_bg_tile)
            train_base[cls_name].append((f"{clip_id}_mirror", src_stem, mirrored, mirr_bg_tile))
            clips_by_cls_and_source[cls_name][src_stem].append((f"{clip_id}_mirror", mirrored))

    train_bal_counts = Counter()
    train_bgswap_counts = Counter()
    if balance_train:
        rng = np.random.default_rng(seed)
        counts_now = {c: len(train_base[c]) for c in CLASSES}
        target = max(target_per_class, max(counts_now.values()))
        all_bg_sources = sorted(bg_by_source.keys())

        for cls_name in CLASSES:
            deficit = target - counts_now[cls_name]
            if deficit <= 0 or not train_base[cls_name]:
                continue
            cls_sources = sorted(clips_by_cls_and_source[cls_name].keys())
            for i in range(deficit):
                # 대형 영상 독점을 막기 위해 해당 클래스를 보유한 영상 중 균등 선택
                chosen_src = str(cls_sources[int(rng.integers(0, len(cls_sources)))])
                src_pool = clips_by_cls_and_source[cls_name][chosen_src]
                stem, base_img = src_pool[int(rng.integers(0, len(src_pool)))]

                other_srcs = [s for s in all_bg_sources if s != chosen_src]
                if other_srcs and float(rng.random()) < 0.80:
                    bg_src = str(other_srcs[int(rng.integers(0, len(other_srcs)))])
                    bg_pool = bg_by_source[bg_src]
                    target_bg = bg_pool[int(rng.integers(0, len(bg_pool)))]
                    aug_img = swap_static_background(base_img, target_bg, rng=rng, max_shift_px=4)
                    aug_path = dataset_dir / "train" / cls_name / f"{stem}_bgswap{i:03d}.jpg"
                    cv2.imwrite(str(aug_path), aug_img, [int(cv2.IMWRITE_JPEG_QUALITY), 95])
                    train_bgswap_counts[cls_name] += 1
                else:
                    aug_img = jitter_tile_montage(base_img, rng=rng, max_shift_px=4)
                    aug_path = dataset_dir / "train" / cls_name / f"{stem}_bal{i:03d}.jpg"
                    cv2.imwrite(str(aug_path), aug_img, [int(cv2.IMWRITE_JPEG_QUALITY), 95])
                    train_bal_counts[cls_name] += 1

    train_sources = sorted(set(source_counts.keys()) - val_sources)
    summary: dict[str, Any] = {
        "originals_total": len(records),
        "originals_made": sum(1 for r in records if r["cls_name"] == "made"),
        "originals_miss": sum(1 for r in records if r["cls_name"] == "miss"),
        "val_sources": sorted(val_sources),
        "train_sources": train_sources,
        "val": {"made": val_counts["made"], "miss": val_counts["miss"]},
        "train": {
            cls_name: {
                "orig": train_orig_counts[cls_name],
                "mirror": train_mirror_counts[cls_name],
                "bg_swap": train_bgswap_counts[cls_name],
                "balanced_jitter": train_bal_counts[cls_name],
                "total": (
                    train_orig_counts[cls_name]
                    + train_mirror_counts[cls_name]
                    + train_bgswap_counts[cls_name]
                    + train_bal_counts[cls_name]
                ),
            }
            for cls_name in CLASSES
        },
        "source_counts": {k: {"made": v[0], "miss": v[1]} for k, v in sorted(source_counts.items())},
        "seed": seed,
        "val_ratio_target": val_ratio,
        "target_per_class": target_per_class,
        "balance_train": balance_train,
    }
    (dataset_dir / "split_summary.json").write_text(
        json.dumps(summary, indent=2, ensure_ascii=False),
        encoding="utf-8",
    )

    print("\n=== 영상 단위 균형 재분할 + 교차 배경 치환 결과 ===")
    print(f"- 순수 원본: {summary['originals_total']}개 (made {summary['originals_made']} / miss {summary['originals_miss']})")
    print(f"- val 영상({len(val_sources)}개): {sorted(val_sources)}")
    print(f"- val 분포: made {summary['val']['made']}장 / miss {summary['val']['miss']}장 (총 {summary['val']['made'] + summary['val']['miss']}장)")
    print(f"- train 영상({len(train_sources)}개): {train_sources}")
    for cls_name in CLASSES:
        t = summary["train"][cls_name]
        print(
            f"- train/{cls_name}: 총 {t['total']}장 "
            f"(원본 {t['orig']} + 미러 {t['mirror']} + 교차배경 {t['bg_swap']} + 지터 {t['balanced_jitter']})"
        )
    return summary


def parse_args(argv: list[str]) -> argparse.Namespace:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description="ARC 45 2차 골/노골 분류기 데이터셋 영상 단위 균형 재분할")
    parser.add_argument(
        "--dataset-dir",
        type=Path,
        default=root / "datasets" / "arc45_goal_cls",
        help="train/val ImageFolder 루트 경로",
    )
    parser.add_argument("--val-ratio", type=float, default=0.15, help="목표 검증 분할 비율 (기본: 0.15)")
    parser.add_argument(
        "--target-per-class",
        type=int,
        default=480,
        help="train 클래스별 목표 증강 수량 (기본: 480)",
    )
    parser.add_argument(
        "--balance-train",
        action=argparse.BooleanOptionalAction,
        default=True,
        help="train 양방향 교차 배경 치환 및 균형 오버샘플링 적용 (기본: True)",
    )
    parser.add_argument("--seed", type=int, default=42, help="난수 시드 (기본: 42)")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])
    rebuild_splits(
        dataset_dir=args.dataset_dir,
        val_ratio=args.val_ratio,
        balance_train=args.balance_train,
        target_per_class=args.target_per_class,
        seed=args.seed,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
