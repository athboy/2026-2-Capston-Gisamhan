# ARC 45 ML & Benchmark Workspace (`ml/`)

Windows 데스크톱(**RTX 4070 Super 12GB**)과 MacBook 양쪽에서 사용하는 AI 모델 학습, 오프라인 정확도 벤치마크, Core ML 변환 스크립트 공간입니다.

## 디렉터리 구조

- `train/` — 공·림(+그물) 객체 탐지 모델(YOLO) 학습 및 평가 스크립트 (Windows GPU 중심)
- `benchmark/` — 120fps GT 영상 기반 입사각(MAE/RMSE, 중력가속도 $g$ 역산) 및 골 판정(Precision/Recall/F1) 오프라인 평가 도구
- `export/` — 학습된 `.pt` 가중치를 iOS용 Core ML(`.mlpackage`)로 변환·양자화하는 스크립트 (MacBook 권장)

## Git 관리 규칙

- 대용량 데이터셋(`datasets/`), 학습 로그(`runs/`), 원본 테스트 영상(`videos/`, `*.mp4`, `*.mov`), 중간 체크포인트(`weights/*.pt`)는 `.gitignore`로 제외됩니다.
- 최종 선정되어 iOS 앱에 탑재하는 모델은 `BasketballShotAnalyzer/Resources/`에서 관리합니다.
