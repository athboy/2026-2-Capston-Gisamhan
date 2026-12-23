# ARC 45 2차 골/노골 분류기 (`Rim-ROI 4×4` + `YOLO11n-cls`) 학습 및 정량 비교 리포트

- **작성일**: 2026-12-23
- **학습 환경**: Windows 데스크톱 · NVIDIA GeForce RTX 4070 SUPER (12GB VRAM) · Python 3.12.10 · PyTorch 2.6.0+cu124 · Ultralytics 8.4.234
- **목적**: 측면 촬영 시 물리 단서만으로 구분이 어려운 **림 맞고 골(Rim-In), 백보드 뱅크샷, 앞/뒤 에어볼, 림 튕김 노골**을 4×4 시공간 몽타주(`384×384` RGB)로 직접 판별하는 2차 경량 분류기를 학습하고, 데이터 누수 없는 1:1 균형 검증 세트에서 정량 성능을 검증한다.

---

## 1. 데이터셋 구성 (`ml/datasets/arc45_goal_cls`)

`ml/goal_classifier/collect_videos.py`로 수집·검증한 공개 고정 카메라 슈팅 영상 10종에서 [`extract_candidates.py`](../ml/goal_classifier/extract_candidates.py)(2-Pass GPU)로 326개 후보를 추출하고, 수동 `G`/`M` 라벨링으로 유효 **259개**(건너뜀 67개)를 확보했다.

- **원본 백업**: `_originals/{made,miss}/` 및 `labels_manifest.json`
- **순수 원본 클래스 분포**: `made` 185개 (71.4%) / `miss` 74개 (28.6%)
- **데이터 누수(Data Leakage) 방지**: [`rebalance_dataset.py`](../ml/goal_classifier/rebalance_dataset.py)로 원본 영상(`source_stem`) 단위 완전 분리 유지

| 분할 | 영상 수 | 구성 영상 | `made` | `miss` | 합계 | 비고 |
| :--- | --: | :--- | --: | --: | --: | :--- |
| **`val` (고정 벤치마크)** | 4개 | `yt_S3BcX4NKVDo`, `yt_SLXPmigATag`, `yt_WExxh_Jq39k`, `yt_Zg-zgCV0kW4` (실내 3 · 야외 1) | 19장 | 19장 | **38장** | 원본만 사용 (50:50 완벽 균형) |
| **`train` (1차 베이스라인)** | 6개 | `sample_avishah3_test5`, `yt_AAJh4cyp6QY`, `yt_CmQMw0WUwgU`, `yt_FFKVkexzTBY`, `yt_miEb072E1eE`, `yt_tk6uZ_AP--c` | 332장 | 332장 | **664장** | 타일 미러 + 소수 클래스 지터 |
| **`train` (교차 배경 치환)** | 6개 | 위와 동일 (실내 4 · 야외 2) | **480장** | **480장** | **960장** | 원본 + 타일 미러 + **교차 영상 정적 배경 치환** + 지터 |

- `train/made` 480장: 원본 166 + 미러 166 + 교차배경 114 + 지터 34
- `train/miss` 480장: 원본 55 + 미러 55 + 교차배경 289 + 지터 81

---

## 2. 핵심 문제 진단 및 해결 기법

1. **Ultralytics 기본 증강(`RandAugment`) 시공간 격자 파괴 차단**
   - Ultralytics 8.4의 분류 기본값 `auto_augment="randaugment"`가 활성화되면 `4×4` 몽타주 전체가 회전·전단되어 시간 순서(`t0 → t15`)가 훼손된다.
   - [`train_goal_cls.py`](../ml/goal_classifier/train_goal_cls.py)에서 `auto_augment=None`, `fliplr=0.0`, `flipud=0.0`, `degrees=0.0`, `scale=0.02`로 고정하고 좌우 반전은 타일 단위 반전(`mirror_tile_montage`)으로만 수행했다.
2. **배경 지름길(Background Shortcut) 제거 — 교차 영상 정적 배경 치환**
   - `train`의 실내 4개 영상은 `made 96 : miss 4`(24:1)이고, 야외 2개 영상이 전체 `miss`의 **93%(51/55)**를 차지한다.
   - 1차 베이스라인 모델은 공·그물 움직임 대신 *"실내 배경 = 골, 야외 배경 = 노골"*을 외워 **실내 `val` 노골 11개를 전부 `made(99.5~100%)`로 오판**하고 `val/loss`가 `1.10 → 5.34`로 발산했다.
   - 모든 타일이 `roi_tile_spec.py`로 동일한 림 중심·상대 크기에 정렬되어 있음을 활용해, 16개 타일의 픽셀별 시간 중앙값(정적 배경+골대)을 타 영상의 배경으로 치환(`swap_static_background`, 30% 그레이스케일 포함)하여 **iOS `384×384` RGB 입력 규격 변경 없이** 배경 의존도를 제거했다.
3. **백본 초반부 동결(`freeze=5`) 및 정규화 강화**
   - 소규모 데이터 과적합 억제를 위해 저수준 텍스처 블록(`model.0~4`)을 동결하고 `AdamW(lr0=0.0003, weight_decay=0.01, dropout=0.35, hsv_h=0.5, erasing=0.1)`를 적용했다.

---

## 3. 정량 비교 결과 (동일 미학습 `val` 38장 — `made 19 : miss 19`)

| 실험 | 설정 요약 | Best Ep | Val Acc | Macro F1 | `made` P / R / F1 | `miss` P / R / F1 | Confusion (`TP/FN/FP/TN`) | `val/loss` 추이 | 추론 (RTX 4070S) |
| :--- | :--- | --: | --: | --: | :---: | :---: | :---: | :---: | --: |
| **1차 Baseline** (`arc45_goal_cls_384`) | 지터만, `freeze=0`, `lr0=1e-3`, `wd=5e-4`, `hsv_h=0.015` | 22 | 0.6842 (26/38) | 0.6607 | 0.621 / 0.947 / 0.750 | 0.889 / 0.421 / 0.571 | `18 / 1 / 11 / 8` | 1.11 → 4.89 (발산) | 6.74 ms |
| **실험 B** (`arc45_goal_cls_384_bgswap_f0`) | 교차배경, `freeze=0`, `lr0=1.5e-4`, `wd=0.02`, `hsv_h=0.5` | 1 | 0.6579 (25/38) | 0.6459 | 0.615 / 0.842 / 0.711 | 0.750 / 0.474 / 0.581 | `16 / 3 / 10 / 9` | 0.67 → 0.99 (조기과적합) | 5.78 ms |
| **실험 A [최종 선정]** (`arc45_goal_cls_384_bgswap_f5`) | **교차배경, `freeze=5`, `lr0=3e-4`, `wd=0.01`, `dropout=0.35`, `hsv_h=0.5`** | **30** | **0.8684 (33/38)** | **0.8683** | **0.850 / 0.895 / 0.872** | **0.889 / 0.842 / 0.865** | **`17 / 2 / 3 / 16`** | **0.71 → 0.53 (안정)** | **5.33 ms** |

### 핵심 성과
1. **정확도 `+18.42%p` (`0.6842 → 0.8684`) · Macro F1 `+20.76%p` (`0.6607 → 0.8683`)** 달성
2. **노골(`miss`) Recall 2배 향상 (`0.4211 → 0.8421`, `+42.10%p`)**: 실내 노골 오분류가 `11건 → 3건`으로 급감
3. **최종 가중치**: [`ml/weights/arc45_goal_cls.pt`](../ml/weights/arc45_goal_cls.pt) (`3.04 MB`, 클래스 매핑 `{0: 'made', 1: 'miss'}`)
4. **잔여 오분류 5건 분석** (`yt_WExxh_Jq39k_shot05`, `yt_Zg-zgCV0kW4_shot15`, `yt_SLXPmigATag_shot01/02`, `yt_Zg-zgCV0kW4_shot09`): 대부분 그물이 뻣뻣하거나 림 위 바운스가 1.0초 창 경계에 걸리는 고난도 컷으로, 향후 iOS `HybridGoalClassifier`의 물리 단서(`32%`)와 융합 시 추가 보정 효과가 기대된다.

---

## 4. MacBook 다음 단계 (Core ML 변환 및 실기기 통합)

> 아래 항목은 **MacBook(macOS / Xcode)** 환경에서 수행해야 하며 현재 미완료 상태다.

1. MacBook에서 GitHub Pull 후 Core ML 변환 (FP16, 분류 모델 자동 NMS 해제):
   ```bash
   .venv/bin/python ml/export/export_coreml.py \
     --weights ml/weights/arc45_goal_cls.pt \
     --imgsz 384 \
     --output BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage
   ```
2. `BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage`를 Xcode 타깃에 추가하면 [`RimGoalClassifierService.swift`](../BasketballShotAnalyzer/Services/RimGoalClassifierService.swift)가 자동으로 로드해 **2차 AI(`68%`) + 물리 단서(`32%`)** 하이브리드 판정을 활성화한다.
3. 실제 코트 30~50슛 GT 영상에서 단독 물리 판정 vs 하이브리드 판정의 Accuracy / F1-Score 전후 비교를 수행하고, 목표치(`0.90+`) 미달 시 실제 코트 촬영 노골(`miss`) 컷을 추가해 2차 파인튜닝한다.
