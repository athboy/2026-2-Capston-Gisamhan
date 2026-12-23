# ARC 45 ML & Benchmark Workspace (`ml/`)

Windows 데스크톱(**RTX 4070 Super 12GB**)과 MacBook 양쪽에서 사용하는 AI 모델 학습, 오프라인 정확도 벤치마크, Core ML 변환 스크립트 공간입니다.

## 디렉터리 구조

- `train/` — 1차 공·림 객체 탐지 모델(YOLO11n 640px / 960px) 학습 및 데이터셋 병합 스크립트 (Windows GPU 중심)
- `goal_classifier/` — **2차 Rim-ROI 4×4 시공간 골/노골 분류기(YOLO11n-cls)** 후보 자동 추출 · 1-Key 라벨링 · 학습 파이프라인 (Windows GPU 중심)
- `benchmark/` — 120fps GT 영상 기반 입사각(MAE/RMSE, 중력가속도 $g$ 역산) 및 골 판정(Precision/Recall/F1) 오프라인 평가 도구
- `export/` — 학습된 `.pt` 가중치를 iOS용 Core ML(`.mlpackage`)로 변환·양자화하는 스크립트 (MacBook 권장, 탐지·분류 모델 모두 지원)

## Windows Pull 직후 다음 작업 순서 (2차 골/노골 AI 모델 학습)

자세한 가이드는 [`goal_classifier/README.md`](goal_classifier/README.md)를 참고하세요.

```powershell
# 1. ml/videos/에 수집한 농구 슈팅 영상 배치 후 슛 후보 4×4 몽타주 자동 추출
python ml/goal_classifier/extract_candidates.py `
  --videos-dir ml/videos `
  --weights ml/weights/arc45_yolo11n_960.pt `
  --out-dir ml/datasets/arc45_goal_cls/unlabeled

# 2. G(골) / M(노골) 1-Key 초고속 라벨링 (train/val 85:15 자동 분할 + 타일 미러 증강)
python ml/goal_classifier/label_clips.py `
  --unlabeled-dir ml/datasets/arc45_goal_cls/unlabeled `
  --dataset-dir ml/datasets/arc45_goal_cls

# 3. RTX 4070 Super로 YOLO11n-cls 학습
python ml/goal_classifier/train_goal_cls.py `
  --data ml/datasets/arc45_goal_cls `
  --imgsz 384 --epochs 60 --batch 64 --device 0

# 4. 최종 best.pt를 ml/weights/arc45_goal_cls.pt로 복사 후 GitHub Desktop으로 푸시
```

## Git 관리 규칙

- 대용량 데이터셋(`datasets/`), 학습 로그(`runs/`), 원본 테스트 영상(`videos/`, `*.mp4`, `*.mov`), 중간 체크포인트(`weights/*.pt`)는 `.gitignore`로 제외됩니다.
- 최종 선정 가중치(`ml/weights/arc45_yolo11n_640.pt`, `arc45_yolo11n_960.pt`, `arc45_goal_cls.pt`)는 `.gitignore` 예외로 허용되어 GitHub Desktop으로 양쪽 OS에서 바로 동기화할 수 있습니다.
- iOS 앱에 탑재하는 최종 Core ML 모델(`.mlpackage`)은 `BasketballShotAnalyzer/Resources/`에서 관리합니다.
