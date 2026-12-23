# ARC 45 디벨롭 로드맵 (2027 강원 SW페스티벌 & App Store 출시)

- **작성일**: 2026-12-11
- **목표 일정**: 2027년 7월 (2027 강원 SW페스티벌 출품 및 작품 제출)
- **최종 품질 기준**: 실제 농구 연습에 믿고 사용할 수 있는 **App Store 출시 수준**
- **핵심 전략**: **하이브리드 물리 + AI 방식 (Option 1)** — 정확도 확보 및 객관적 검증 최우선

> 📌 **현재 OS 간 작업 인수인계 (Windows → MacBook)**: 직전 완료 내역과 MacBook 즉시 실행 체크리스트는 [`docs/HANDOFF.md`](HANDOFF.md)를 참고하세요.

---

## 개발 환경 역할 분담

| 환경 | 주요 역할 |
| :--- | :--- |
| **Windows 데스크톱** (RTX 4070 Super 12GB) | 공·림·그물 YOLO 모델 학습, 120fps GT 영상 기반 입사각·골 판정 Python 벤치마크, 문서 작성 |
| **MacBook** (macOS / Xcode) | Core ML(`.mlpackage`) 변환·최적화, iOS SwiftUI 앱 개발, 실기기(iPhone) 60fps 실시간 테스트, App Store 배포 |

---

## Phase 1. 검증 기반 구축 & 정확도 혁명 *(최우선)*

> 목표: "45°가 진짜 45°인가?"와 "골/노골 판정이 믿을 만한가?"에 데이터와 물리로 답할 수 있는 상태 달성

### 1-1. Ground Truth(GT) 벤치마크 데이터셋 구축
- [ ] 실내·야외 다양한 조명/거리에서 촬영한 **테스트 영상 세트** 확보 (최소 30~50슛 이상: 스위치 골, 림 맞고 골, 림 튕김 노골, 앞/뒤 에어볼 노골 포함)
- [ ] 가능하면 120fps 고속 촬영 영상으로 공 중심점을 프레임별 수동 라벨링하여 **실제 입사각(GT) 및 골 여부(GT)** 메타데이터 작성
- [x] Python 오프라인 평가 스크립트(`ml/benchmark/`) 구축 → 알고리즘 수정 시 MAE / 골 판정 F1-Score 자동 산출 (단위 테스트 10/10 통과)

### 1-2. 공·림 전용 AI 탐지기 + 추적기(Kalman) 교체
- [x] Windows RTX 4070 Super에서 경량 객체 탐지 모델(YOLO11n 640px / 960px) 1차 학습 및 정량 비교 완료 ([`docs/YOLO_TRAINING_REPORT.md`](YOLO_TRAINING_REPORT.md) — Test mAP@50: 640px `0.932` / 960px `0.949`)
  - 탐지 클래스: `ball`, `rim` (직접 촬영 200~400장 추가 파인튜닝 예정)
- [x] Core ML(`.mlpackage`, FP16 + NMS) 변환 및 iPhone 실기기 추론 속도 검증 완료 (`Arc45Detector640` / `Arc45Detector960`, 실기기 960px 평균 **`19.6ms / 51fps`**, 공 검출률 `93%`)
- [x] 기존 `VNDetectTrajectoriesRequest` 단독 의존 구조에서 **Core ML 공·림 탐지(`Arc45ObjectDetector`) + `BallKalmanTracker` 추적기** 실시간 파이프라인으로 전면 전환 (림 상단 평면 자동 보정 · 림 구간 24프레임 가림 생존 적용)
- [x] 기존 코드 정리: 중복 파일(`RimDetector.swift` vs `RimAutoDetector.swift`) 및 빈 파일(`Untitled.swift`) 정리

### 1-3. 입사각 정확도 개선 & 물리적 신뢰도 증명
- [ ] 백보드/림 규격(림 지름 45cm, 백보드 내부 사각형 59×45cm) 기반 원근/기울기 보정 정밀화
- [x] **중력가속도($g \approx 9.81\text{ m/s}^2$) 역산 검증** 구현: 궤적 곡률과 타임스탬프로 역산한 $g$ 값의 오차를 계산해 각 측정의 **물리 신뢰도(Physics Sanity Score)** 산출 (`ShotPhysics` + XCTest 12/12 통과, 실기기 영상 `g` 오차 `12.4%` 검증 통과 확인)
- [ ] GT 영상 대비 앱 산출 입사각 **MAE ±2.0° 이내** 달성 및 벤치마크 리포트 기록

### 1-4. 측면 촬영 골/노골 판정 고도화 (하이브리드 물리 + 2차 AI 융합)
- [x] 단일 2D 좌표 통과 판정의 한계(림 앞/뒤 깊이 모호성, 바닥 바운스, 림 맞고 골, 뱅크샷) 해결을 위한 다중 단서 구현 완료 (`HybridGoalClassifier` + `NetMotionAnalyzer`):
  1. **다중 하강 통과 & 그물 중심 관통**: 바닥 바운스 구간 분리 + 림 맞고 튕겨 오른 뒤 2차 통과(Rim-In) 및 뱅크샷 실측점 교차 보간
  2. **수평 속도 감속 패턴**: 림 통과 직후 그물 마찰로 $v_x$가 급감하는 시그니처 감지
  3. **림 하단 ROI 그물 흔들림 감지**: 20×20 고정 격자·앵커 안정화 + 회전 방향 대응 프레임 차분 에너지
  4. **원근 크기 비율 검증**: 림 폭(45cm) 대비 공 바운딩박스 직경(24cm, 정상 비율 ≈ 0.53)으로 림 앞/뒤 이탈 필터링
- [x] **2차 Rim-ROI 4×4 시공간 골/노골 분류기(`YOLO11n-cls`) Windows 1차 학습 완료**:
  - 공개 고정 카메라 10개 영상(유효 259슛) 수집·라벨링 + 교차 영상 정적 배경 치환(`train` `480:480`, `val` `19:19`) + `freeze=5` 학습으로 **`ml/weights/arc45_goal_cls.pt` (3.04 MB) 생성** ([`docs/GOAL_CLASSIFIER_REPORT.md`](GOAL_CLASSIFIER_REPORT.md) — 미학습 `val` **Accuracy `0.8684`, Macro F1 `0.8683`, `miss` Recall `0.421 → 0.842`**)
  - *MacBook 다음 작업*: `ml/export/export_coreml.py`로 `Arc45GoalClassifier.mlpackage` 변환 후 Xcode 프로젝트 탑재 및 실기기 검증
- [ ] GT 테스트셋 기준 골 판정 **정확도 90%+ / F1-Score 0.90+** 목표

---

## Phase 2. 분석 기능 확장 & 시연 안정화

> 목표: SW페스티벌 심사·부스 시연에서 끊김 없이 기술력을 보여줄 수 있는 완성도 확보

- [x] **앨범 녹화 영상 실시간 스트리밍 분석 모드** 구축 및 `LiveShotAnalyzer` 단일 파이프라인 통합 (`ContentView`, `VideoAnalysisView`, `VideoRealtimeStreamEngine`, 누적 슛 로그 + 640/960px 실시간 전환)
- [ ] **원클릭 내장 데모 시연 모드**: 전시장에서 실제 골대 없이도 샘플 영상으로 실시간 분석 HUD 시연 가능
- [ ] **슈팅 폼 분석(`PoseEstimator`) 고도화**: 손목 외 팔꿈치·어깨·무릎 관절 추출 → 릴리즈 높이·팔꿈치 각도와 입사각의 상관관계 표시
- [ ] **개인화 목표 입사각(`ShotPhysics.dynamicEstimate`)** 적용: 슈터 거리·릴리즈 높이에 따른 맞춤형 이상적 입사각 제안 (고정 45°와 전환 가능)

---

## Phase 3. 실전 코칭 UX & 앱스토어 퀄리티

> 목표: 코트에서 혼자 연습할 때도 실제로 켜고 쓰고 싶은 완성도 높은 iOS 앱

- [ ] **실시간 음성(TTS) 코칭 피드백**: 슛 직후 각도·판정·교정 팁을 음성 안내 (삼각대 원거리 연습 지원)
- [ ] **슛 리플레이 클립**: 방금 쏜 슛의 궤적 오버레이 슬로우모션 다시보기 및 저장
- [ ] **장기 성장 대시보드 & 인사이트**: 기간별 추이, *"44~47° 구간에서 성공률 최고"* 같은 데이터 기반 코칭 요약
- [ ] **아키텍처 리팩토링 & 안정화**:
  - `LiveCameraView.swift`(927줄) 하위 컴포넌트로 분리
  - 세션 저장소 안정화(SwiftData 또는 구조화된 저장소 마이그레이션)
  - [x] 물리·추적·골 판정·Core ML 번들 로드 단위 테스트 12종 구축 (`BasketballShotAnalyzerTests`)
  - 온보딩 가이드, 권한 처리, 크래시/발열/배터리 최적화

---

## Phase 4. App Store 출시 & SW페스티벌 패키징

- [ ] TestFlight 베타 테스트 (실제 실내/야외 코트 필드 테스트)
- [ ] App Store 심사 준비 (개인정보 처리방침, 스크린샷, 앱 미리보기 영상) 및 출시
- [ ] **2027 강원 SW페스티벌 제출 패키지** 완성:
  - 정확도 검증 리포트 (입사각 MAE, 중력가속도 검증 그래프, 골 판정 Confusion Matrix)
  - 시스템 아키텍처 문서 & 부스 시연 시나리오
