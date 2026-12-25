# ARC 45 환경 간 작업 인수인계서 (`MacBook ↔ Windows` 공용)

- **최종 갱신일**: 2026-12-25
- **현재 기준**: **MacBook Core ML 3종 통합 및 다중 슛·림 바운스 실기기 안정화 완료**
- **목적**: MacBook과 Windows 데스크톱(RTX 4070 Super) 어느 환경에서 저장소를 Pull하더라도 맥락 손실 없이 즉시 다음 단계(GT 정량 벤치마크, Phase 2 시연/코칭 기능, 추가 파인튜닝)를 이어갈 수 있도록 최신 상태를 정리합니다.

---

## 1. 현재 기준 프로젝트 상태

### 1-1. iOS 앱 (MacBook 실기기 검증 및 안정화 완료)
- **Core ML 온디바이스 AI 모델 3종 탑재 완료** (`PBXSourcesBuildPhase` 컴파일 등록):
  - `Arc45Detector640.mlpackage` (`5.2 MB`, FP16 + NMS) — **실시간 60fps 기본 주력 모델** (`16.6 ms` 예산 내 무드롭 추적 및 높은 Precision)
  - `Arc45Detector960.mlpackage` (`5.2 MB`, FP16 + NMS) — 원거리 정적 보조 옵션 (실기기 평균 `19.6 ms / 51 fps`, 1배속 스트리밍 시 프레임 드롭 분석 완료 — [`docs/YOLO_TRAINING_REPORT.md`](YOLO_TRAINING_REPORT.md))
  - `Arc45GoalClassifier.mlpackage` (`3.0 MB`, `384×384` RGB FP16) — 2차 Rim-ROI 4×4 시공간 골/노골 분류기 (`+1.00초` 창 수집 후 추론, `Tuning.aiGoalWeight` 기본 `0.70`)
- **실시간 추적 · 물리 · 골 판정 파이프라인 안정화 완료**:
  - **중력 기반 Kalman 추적기** ([`BallKalmanTracker.swift`](../BasketballShotAnalyzer/Services/BallKalmanTracker.swift)): 구간별 적응형 관성(림 24f / 공중 12f / 바닥 4f), 2공 바닥 고착 전환, 장기 연속 추적 시 외력 가속 공분산 확장(Maneuver Adaptation) 및 실측 속도 재정렬 적용
  - **연속 다중 슛 릴리즈 역추적 슬라이싱 & 림 충돌 분리** ([`LiveShotAnalyzer.swift`](../BasketballShotAnalyzer/Services/LiveShotAnalyzer.swift)):
    - `extractLatestShotSegment`: 리바운드 → 패스/드리블 → 캐치/딥 → 후속 슛이 끊기지 않고 이어져도 슈터 릴리즈 구간만 자동 분리 (상공 천장 조명 지터로 정점이 잘리는 현상 차단)
    - `incomingFlightPoints` & `shouldFinalizeEarlyTrack`: 림/백보드 충돌 변곡점에서 포물선 피팅을 즉시 절단하고, 림 충돌 후 외곽 이탈 노골도 누락 없이 조기 확정
    - `buildDisplayTrajectoryPath`: 골은 매끄러운 진입 포물선, 림/백보드 맞고 나간 노골은 **진입 포물선 + 충돌 후 꺾여 나가는 반발 꼬리**를 표시
  - **하이브리드 물리 + 2차 AI 골 판정** ([`HybridGoalClassifier.swift`](../BasketballShotAnalyzer/Services/HybridGoalClassifier.swift), [`NetMotionAnalyzer.swift`](../BasketballShotAnalyzer/Services/NetMotionAnalyzer.swift)): 16:9 세로 스케일(`rwY`) 반영, 거시적 림 바운스(`≥ 0.20×rwY`)·코트 외곽 이탈(`≥ 0.92×림폭` / `≥ 1.55×림폭`) 하드 물리 비토(Hard Veto) 적용으로 림 맞고 나간 노골의 AI 오판 차단 및 정상 골 감도 보존
- **테스트 현황**:
  - iOS 단위 테스트 (`BasketballShotAnalyzerTests/ShotAccuracyTests.swift`): **XCTest 18/18 전원 통과**
  - Python 단위 테스트 (`ml/benchmark` + `ml/goal_classifier`): **18/18 전원 통과**

### 1-2. Windows (RTX 4070 Super) 학습 완료 자산
- **1차 공·림 탐지기**: `ml/weights/arc45_yolo11n_640.pt` (Test mAP@50 `0.932`) · `ml/weights/arc45_yolo11n_960.pt` (Test mAP@50 `0.949`)
- **2차 Rim-ROI 골/노골 분류기**: `ml/weights/arc45_goal_cls.pt` (`3.04 MB`, 미학습 1:1 `val` 38장 기준 **Accuracy `0.8684`, Macro F1 `0.8683`, `miss` Recall `0.842`** — 상세: [`docs/GOAL_CLASSIFIER_REPORT.md`](GOAL_CLASSIFIER_REPORT.md))

---

## 2. 직전 MacBook 통합 체크리스트 (전 항목 완료)

- [x] `ml/export/export_coreml.py`로 `Arc45GoalClassifier.mlpackage` 변환 및 Xcode `Compile Sources` 등록
- [x] `RimGoalClassifierService` 16:9 종횡비 크롭 보정, `+1.00초` `PendingShot` 대기창, `Tuning.aiGoalWeight` 슬라이더 연동
- [x] iPhone 실기기 다중 슛 영상 검증: 연속 슛 카운트 누락, 공중 2중 판정, 림 바운스 노골 미집계/오판, 상공 정점 절단(`27.8°` 직선) 전 항목 수정 및 `XCTest 18/18` 통과 확인

---

## 3. 차순위 작업 백로그 (다음 세션 선택지)

1. **[Phase 1 마무리] 실전 코트 30~50슛 GT 정량 벤치마크 (2027 SW페스티벌 객관적 증명 자료)**
   - 직접 촬영한 실내·야외 영상(60~120fps)으로 입사각 **MAE ±2.0° 이내**, 중력 $g$ 역산 일치도, 골 판정 **Precision / Recall / F1-Score(목표 0.90+)** 정량 리포트 산출 (`ml/benchmark/annotate_gt.py`, `run_pipeline.py`, `evaluate.py` 활용)
   - 단독 물리 판정(`aiGoalWeight = 0.0`) vs 하이브리드(`0.70`) vs AI 단독(`1.0`) 전후 비교표 작성
2. **[Phase 2 시연 안정화 & 분석 기능 확장]**
   - **원클릭 내장 데모 시연 모드**: 전시장 부스에서 실제 골대·사진첩 선택 없이 샘플 영상으로 실시간 분석 HUD 시연
   - **슈팅 폼 분석(`PoseEstimator`) 고도화**: 어깨·팔꿈치·무릎 관절 추출 및 릴리즈 높이·팔꿈치 각도와 입사각 상관관계 표시
   - **개인화 목표 입사각(`ShotPhysics.dynamicEstimate`)**: 슈터 거리·릴리즈 높이 기반 맞춤형 이상적 입사각 제안 (고정 45°와 토글)
3. **[Phase 3 실전 코칭 UX & 아키텍처 리팩토링]**
   - 실시간 음성(TTS) 코칭 피드백 (삼각대 원거리 연습 지원)
   - 슛 직후 궤적 오버레이 슬로우모션 리플레이 클립
   - `LiveCameraView.swift`(933줄) 하위 컴포넌트 분리 (권장 300줄 이하) 및 세션 저장소 안정화

---

## 4. 추후 Windows로 다시 넘어갈 때의 작업 포인터

- **1차 공·림 탐지기(`arc45_yolo11n_640.pt` / `960.pt`) 도메인 파인튜닝**: 직접 촬영한 측면 코트 영상에서 모션 블러·천장 조명·림 통과 직전 프레임 200~400장을 추가 라벨링해 2차 미세조정
- **2차 골/노골 분류기(`arc45_goal_cls.pt`) 2차 파인튜닝**:
  - 기존 259장 원본은 Windows 로컬 `ml/datasets/arc45_goal_cls/_originals/`에 백업되어 있음 (`.gitignore` 제외)
  - 실전 코트 오판 영상에서 후보 추출·`G/M` 라벨링 추가 후 `rebalance_dataset.py` → `train_goal_cls.py` 재실행만으로 즉시 갱신 가능

> 참고: Windows 환경의 대용량 로컬 자산(`ml/videos/`, `ml/datasets/`, `ml/runs/`, `ml/weights/yolo11n*.pt`)은 `.gitignore`로 제외되어 Git에 올라가지 않으며, 최종 선정 가중치 3종(`arc45_yolo11n_640.pt`, `arc45_yolo11n_960.pt`, `arc45_goal_cls.pt`)과 iOS Core ML 모델 3종만 Git으로 동기화됩니다.
