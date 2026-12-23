# ARC 45 2차 골/노골 분류기 (`Rim-ROI 4×4 시공간 몽타주` + `YOLO11n-cls`)

단일 카메라 측면 촬영에서 물리 규칙만으로 구분하기 어려운 **림 맞고 들어간 골(Rim-In), 백보드 뱅크샷, 림 앞/뒤 스친 에어볼, 뻣뻣한 야외 그물**을 시각적 가림 순서(Occlusion)와 그물 변형 패턴으로 직접 판별하는 2차 경량 AI 파이프라인입니다.

- **입력 규격**: 첫 림 접근 시각 기준 `-0.20s ~ +1.00s` 16프레임의 림 주변 패치(`96×96`)를 `4×4`로 합친 `384×384` 이미지
- **출력 클래스**: `0: made` (골), `1: miss` (노골) *(PyTorch/Ultralytics ImageFolder 알파벳 순)*
- **iOS 실시간 부하**: 슛 종료 시 **딱 1회 추론(~1.2ms)** → 60fps 성능 저하 0%

---

## Windows RTX 4070 Super 실행 순서

### 1. 농구 영상에서 슛 후보 자동 추출 (박스 라벨링 불필요)
`ml/videos/` 폴더에 수집한 실내·야외 농구 슈팅 영상들을 넣고 실행합니다.
```powershell
python ml/goal_classifier/extract_candidates.py `
  --videos-dir ml/videos `
  --weights ml/weights/arc45_yolo11n_960.pt `
  --out-dir ml/datasets/arc45_goal_cls/unlabeled
```

### 2. 1-Key 초고속 라벨링 (`G` = 골, `M` = 노골)
1.5초 미리보기 영상과 4×4 몽타주를 보면서 키보드 한 번으로 라벨링합니다.
*(원본 영상 단위 85/15 train/val 자동 분할 + train 타일 단위 좌우 반전 증강 자동 생성)*
```powershell
python ml/goal_classifier/label_clips.py `
  --unlabeled-dir ml/datasets/arc45_goal_cls/unlabeled `
  --dataset-dir ml/datasets/arc45_goal_cls
```
- **권장 수량**: 초기 검증 `made 150+ / miss 150+` (증강 포함 600장+), 앱스토어 출시 목표 `made 400+ / miss 400+`

### 3. YOLO11n-cls 학습 (RTX 4070 Super 약 3~10분)
```powershell
python ml/goal_classifier/train_goal_cls.py `
  --data ml/datasets/arc45_goal_cls `
  --imgsz 384 --epochs 60 --batch 64 --device 0
```

### 4. MacBook에서 Core ML 변환 & 앱 자동 활성화
학습된 `best.pt`를 `ml/weights/arc45_goal_cls.pt`로 옮긴 뒤 MacBook에서 변환합니다.
```bash
.venv/bin/python ml/export/export_coreml.py \
  --weights ml/weights/arc45_goal_cls.pt \
  --imgsz 384 \
  --output BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage
```
변환된 `Arc45GoalClassifier.mlpackage`를 Xcode 프로젝트에 추가하면 [RimGoalClassifierService.swift](../../BasketballShotAnalyzer/Services/RimGoalClassifierService.swift)가 자동으로 모델을 로드해 **물리 단서(32%) + 2차 AI 확률(68%)**을 융합하고, 화면 디버그 줄에 `AI(94%)` 확률이 바로 표시됩니다.
