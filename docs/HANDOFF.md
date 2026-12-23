# ARC 45 환경 간 작업 인수인계서 (`Windows → MacBook`)

- **최종 갱신일**: 2026-12-23
- **인계 방향**: **Windows 데스크톱 (RTX 4070 Super)** → **MacBook (macOS / Xcode)**
- **목적**: MacBook에서 저장소를 Pull한 직후 개발자 또는 AI 에이전트가 맥락 손실 없이 바로 Core ML 변환, Xcode 타깃 통합, 실기기 검증, 후속 개발을 이어갈 수 있도록 현재 상태와 다음 단계를 정리합니다.

---

## 1. 현재 기준 프로젝트 상태

### 1-1. iOS 앱 (MacBook 이전 완료분)
- **1차 공·림 AI 탐지기 통합 완료**: `Arc45Detector640.mlpackage` / `Arc45Detector960.mlpackage` (YOLO11n FP16 + NMS) 탑재 및 iPhone 실기기 검증 완료 (`960px` 평균 **`19.6ms / 51fps`**, 공 검출률 `93%`, 중력가속도 `g` 역산 오차 `12.4%`)
- **물리 기반 추적 & 판정 파이프라인 완료**:
  - 중력 반영 `BallKalmanTracker` (림·그물 가림 구간 최대 24프레임 생존)
  - 5대 물리·시각 단서 `HybridGoalClassifier` + 20×20 고정 격자 `NetMotionAnalyzer`
  - 앨범 영상 1배속 실시간 스트리밍 분석 화면(`VideoAnalysisView`, `LiveShotAnalyzer` 단일 파이프라인)
  - **2차 골/노골 AI 분류기 핫플러그 서비스** [`RimGoalClassifierService.swift`](../BasketballShotAnalyzer/Services/RimGoalClassifierService.swift) 구현 완료 (현재 번들에 `.mlmodelc`가 없어 `isAvailable == false` 대기 상태)
- **iOS 단위 테스트**: `BasketballShotAnalyzerTests/ShotAccuracyTests.swift` (**XCTest 12/12 통과**)

### 1-2. 이번 Windows(RTX 4070 Super) 세션 완료 사항
1. **공개 고정 카메라 슈팅 영상 자동 수집 & 2-Pass GPU 후보 추출 파이프라인 구축**
   - [`ml/goal_classifier/collect_videos.py`](../ml/goal_classifier/collect_videos.py): `ffmpeg` 없이 OpenCV 네이티브 디코딩 가능한 H.264(`avc1`) 단일 MP4 연습 영상을 수집하고, 1차 YOLO11n(960px)으로 림 검출률(≥ 8/24)·카메라 고정 여부(이동량 중앙값 ≤ 0.06)를 자동 검증 (합격 11개 / 거부 26개)
   - [`ml/goal_classifier/extract_candidates.py`](../ml/goal_classifier/extract_candidates.py): 전체 프레임 RAM 적재 → **Pass 1 GPU 배치 스캔 + Pass 2 `grab()/retrieve()` 슬라이딩 윈도우 디코딩**으로 리팩토링 (컷 전환 배제, iOS `LiveShotAnalyzer.anchorTime` `±1.4 * rim_w` 기준 정렬, 증분 추출 지원) → 총 **326개** 후보 추출
   - [`ml/goal_classifier/label_clips.py`](../ml/goal_classifier/label_clips.py): 대소문자 키 입력 허용 및 누적 원본 라벨 수 HUD 표시 보완 → 수동 `G`/`M` 라벨링으로 유효 **259개**(`made` 185, `miss` 74; 건너뜀 67) 확보
2. **배경 지름길(Background Shortcut) 제거 및 2차 골/노골 분류기 학습 완료**
   - [`ml/goal_classifier/rebalance_dataset.py`](../ml/goal_classifier/rebalance_dataset.py):
     - 순수 원본 259장을 `_originals/`에 백업하고 영상 단위 누수 방지 **1:1 검증 분할(`val` 4개 독립 영상, `made 19 : miss 19` = 38장)** 구성
     - 실내 영상이 골에 편중(`made 96 : miss 4`)되어 발생한 배경 암기 문제를 해결하기 위해 **양방향 교차 영상 정적 배경 치환(`swap_static_background`, 30% 그레이스케일 포함)**으로 `train`을 **`480 : 480` (960장)**으로 재구축
   - [`ml/goal_classifier/train_goal_cls.py`](../ml/goal_classifier/train_goal_cls.py):
     - Ultralytics 8.4 기본값 `auto_augment="randaugment"`가 `4×4` 시공간 격자를 파괴하는 문제를 차단(`auto_augment=None`)
     - 백본 초반 동결(`freeze=5`) + 정규화(`AdamW, lr0=0.0003, weight_decay=0.01, dropout=0.35, hsv_h=0.5, erasing=0.1`) 비교 실험 수행
3. **정량 검증 결과 (동일 미학습 `val` 38장 기준 — 상세: [`docs/GOAL_CLASSIFIER_REPORT.md`](GOAL_CLASSIFIER_REPORT.md))**
   - 1차 Baseline(`arc45_goal_cls_384`): Accuracy `0.6842` / Macro F1 `0.6607` / `miss` Recall `0.4211` (`val/loss` `1.11 → 4.89` 발산)
   - 실험 B(`bgswap_f0`, 동결 없음): Accuracy `0.6579` / Macro F1 `0.6459` / `miss` Recall `0.4737`
   - **최종 선정 · 실험 A(`bgswap_f5`, `freeze=5`)**: **Accuracy `0.8684 (33/38, +18.42%p)`** · **Macro F1 `0.8683 (+20.76%p)`** · **`made` P `0.850` / R `0.895` / F1 `0.872`** · **`miss` P `0.889` / R `0.842 (+42.10%p)` / F1 `0.865`** (`TP=17, FN=2, FP=3, TN=16`, 평균 추론 `5.24~5.33 ms` on RTX 4070S)
4. **산출 가중치 및 테스트 상태**
   - 최종 가중치: [`ml/weights/arc45_goal_cls.pt`](../ml/weights/arc45_goal_cls.pt) (`3.04 MB`, 입력 `384×384` RGB, 클래스 매핑 **`{0: 'made', 1: 'miss'}`**)
   - Python 단위 테스트: **18/18 통과** (`ml/benchmark` 10/10 + `ml/goal_classifier` 8/8)

---

## 2. MacBook Pull 직후 즉시 실행 체크리스트

### 1단계. Core ML (`.mlpackage`) 변환
```bash
.venv/bin/python ml/export/export_coreml.py \
  --weights ml/weights/arc45_goal_cls.pt \
  --imgsz 384 \
  --output BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage
```
- [`ml/export/export_coreml.py`](../ml/export/export_coreml.py)는 분류(`classify`) 모델을 자동 감지해 `nms=False`, `half=True`(FP16)로 내보냅니다.
- **필수 확인(라벨 매칭 버그 예방)**:
  - [`RimGoalClassifierService.swift`](../BasketballShotAnalyzer/Services/RimGoalClassifierService.swift)는 (1) `VNClassificationObservation` (`identifier.lowercased() == "made"`)과 (2) `VNCoreMLFeatureValueObservation` (`MLMultiArray` `[made, miss]` 확률/로짓)을 모두 처리합니다.
  - 변환 직후 모델 출력 스펙의 `classLabels`를 확인하세요. 만약 `VNClassificationObservation`으로 나오면서 라벨 문자열이 `"made"`가 아니라 `"0"` 또는 `"class_0"`으로 기록되어 있다면 `madeObs`가 `nil`이 되므로, `RimGoalClassifierService.swift`에서 `"made"` 외 `"0"` 매칭 폴백을 보강하세요.

### 2단계. Xcode 프로젝트 (`project.pbxproj`) 타깃 등록
- 이 프로젝트는 폴더 자동 동기화가 아닌 명시적 `PBXFileReference` + `PBXBuildFile` 구조입니다.
- 기존 `Arc45Detector640.mlpackage` / `Arc45Detector960.mlpackage`와 동일하게 `BasketballShotAnalyzer/Resources/Arc45GoalClassifier.mlpackage`를 **`BasketballShotAnalyzer` 앱 타깃의 `Compile Sources` (`PBXSourcesBuildPhase`)**에 추가해야 빌드 시 `Arc45GoalClassifier.mlmodelc`로 컴파일됩니다.
  > ⚠️ **`Copy Bundle Resources`가 아니라 `Compile Sources`**에 등록해야 합니다. 잘못 등록하면 번들에 `.mlmodelc`가 생성되지 않아 `isAvailable == false`로 조용히 비활성화됩니다.

### 3단계. XCTest 단위 테스트 추가 및 전체 검증
- [`BasketballShotAnalyzerTests/ShotAccuracyTests.swift`](../BasketballShotAnalyzerTests/ShotAccuracyTests.swift)에 `testRimGoalClassifierLoadsAndPredictsProbability` 테스트를 추가합니다:
  1. `RimGoalClassifierService().isAvailable == true` 검증
  2. 더미 `CVPixelBuffer` 프레임을 `recordFrame`으로 기록한 뒤 `predictMadeProbability(anchorTime:)`가 `nil`이 아닌 `0.0...1.0` 범위의 유한 실수인지 검증
- `xcodebuild test` 실행 → 기존 12개 + 신규 1개(**13/13 전체 통과**) 확인

### 4단계. iPhone 실기기 검증 (`VideoAnalysisView` & `LiveCameraView`)
- 앨범 농구 슈팅 영상을 실시간 스트리밍 재생했을 때 슛 로그의 `debugSummary` 끝에 **`· AI(XX%)`**가 표시되는지 확인
- 슛 종료 시점에만 딱 1회 추론(~1~2ms 예상)하므로 `960px` 실시간 스트리밍 FPS(`~51fps`) 저하가 없는지 `DetectorTelemetryBadge`로 확인
- 스위치 골, 림 맞고 골(Rim-In), 백보드 뱅크샷, 림 튕김 노골, 앞/뒤 에어볼에서 기존 물리 단독 대비 **`0.68 * AI + 0.32 * Physics`** 융합 판정의 체감 정확도 및 오판 사례 기록

---

## 3. 통합 완료 후 MacBook 차순위 작업 백로그

1. **[Phase 1 마무리] 실전 코트 30~50슛 GT 벤치마크**
   - 직접 촬영한 실내·야외 영상(가능하면 60~120fps)으로 입사각 **MAE ±2.0° 이내**, 중력 `g` 역산 오차, 골 판정 **Accuracy 90%+ / F1 0.90+** 달성 여부 측정
   - 특정 코트(뻣뻣한 그물, 야간 역광, 강한 림 흔들림 등)에서 오판이 나오면 원본 영상을 Windows로 넘겨 파인튜닝 재료로 활용
2. **[Phase 2 시연 안정화 & 기능 확장]**
   - **원클릭 내장 데모 시연 모드**: 전시장 부스에서 실제 골대 없이도 샘플 영상으로 실시간 분석 HUD 시연
   - **슈팅 폼 분석(`PoseEstimator`) 고도화**: 어깨·팔꿈치·무릎 관절 추출 및 입사각 상관관계 표시
   - **개인화 목표 입사각(`ShotPhysics.dynamicEstimate`)**: 슈터 거리·릴리즈 높이 기반 추천 입사각 (고정 45°와 토글)
3. **[Phase 3 코칭 UX & 리팩토링]**
   - 실시간 TTS 음성 코칭 피드백
   - 슛 직후 궤적 오버레이 슬로우모션 리플레이 클립
   - `LiveCameraView.swift` (927줄) 하위 컴포넌트 분리 (권장 300줄 이하)

---

## 4. 추후 Windows로 다시 넘어올 때의 작업 포인터

- **1차 공·림 탐지기(`arc45_yolo11n_960.pt`) 도메인 파인튜닝**: 직접 촬영한 측면 코트 영상에서 모션 블러·림 통과 직전 프레임 200~400장을 추가 라벨링해 공 검출률(`93%` → `96%+`) 개선
- **2차 골/노골 분류기(`arc45_goal_cls.pt`) 2차 파인튜닝**:
  - 기존 259장 원본은 Windows 로컬 `ml/datasets/arc45_goal_cls/_originals/`에 백업되어 있음 (`.gitignore` 제외)
  - 실전 코트 오판 영상에서 후보 추출·`G/M` 라벨링 추가 후 `rebalance_dataset.py` → `train_goal_cls.py` 재실행만으로 즉시 갱신 가능

> 참고: Windows 환경의 대용량 로컬 자산(`ml/videos/`, `ml/datasets/`, `ml/runs/`, `ml/weights/yolo11n*.pt`)은 `.gitignore`로 제외되어 Git에 올라가지 않으며, 최종 선정 가중치 3종(`arc45_yolo11n_640.pt`, `arc45_yolo11n_960.pt`, `arc45_goal_cls.pt`)만 Git으로 동기화됩니다.
