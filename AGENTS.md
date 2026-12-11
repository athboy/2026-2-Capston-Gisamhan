# ARC 45 (BasketballShotAnalyzer) 에이전트 협업 및 코딩 규칙서

이 문서는 **ARC 45** 프로젝트(2027 강원 SW페스티벌 출품 및 App Store 출시 목표)를 개발할 때 AI 에이전트와 개발자가 반드시 준수해야 하는 규칙서입니다.

---

## 1. 작업 진행 프로토콜 (최우선 규칙)

1. **선(先) 제안 · 후(後) 수정 원칙**
   - 소스 코드, 설정 파일, 프로젝트 파일을 생성·수정·삭제하기 전에 **반드시 작업 방향과 구체적인 실행 계획을 선택지(옵션) 형태로 제시**한다.
   - 사용자의 명시적인 선택과 승인 이후에만 실제 코드 작성 및 수정을 진행한다.
   - 단순 질문 답변, 코드 조사·분석, 읽기 전용 탐색은 사전 승인 없이 수행할 수 있다.
2. **단계별 검증 보고**
   - 작업 완료 후 변경한 파일, 핵심 변경 사유, 검증 방법(빌드·테스트·수치 비교)을 간결하게 보고한다.
   - 추측으로 동작을 단정하지 않고, 확인하지 못한 항목(예: 실기기 테스트 필요)은 명확히 구분해 알린다.

---

## 2. 언어 및 커뮤니케이션

- **대화·문서·주석·커밋 메시지**: 한국어를 기본으로 작성한다.
- **코드 심볼(타입, 함수, 변수, 파일명)**: 명확한 영어를 사용한다.
- **주석 원칙**: 코드를 그대로 번역하는 주석 대신 **물리적 가정, 좌표계 기준(Vision bottom-left vs UIKit top-left), 튜닝 상수의 근거** 등 "왜 이렇게 구현했는지"를 설명한다.

---

## 3. 아키텍처 및 코드 스타일 (iOS / Swift)

- **타깃 환경**: iOS 18.0+, Swift 6, SwiftUI, AVFoundation, Vision, Core ML, Core Motion, Swift Charts.
- **Swift 6 동시성 준수**:
  - `Sendable` 및 `@MainActor` 경계를 명확히 지킨다.
  - `@unchecked Sendable`은 불가피한 경우에만 사용하고, 내부 상태 접근은 반드시 동기화(`NSLock`, actor 등)로 보호한다.
- **MVVM 역할 분리**:
  - `Models/`: 순수 데이터 구조, 좌표계/물리/보정 도메인 모델 (UI 의존 최소화).
  - `Services/`: 카메라, Core ML 추론, 추적기(Kalman), 물리 연산, 오디오(TTS), 저장소 등 비즈니스·파이프라인 로직.
  - `ViewModels/`: `@MainActor` 상태 관리 및 View-Service 연결.
  - `Views/`: UI 렌더링에만 집중. 단일 View 파일이 비대해지지 않도록(권장 300줄 이하) 하위 컴포넌트로 분리한다.
- **파일 위생**:
  - 빈 파일, 사용하지 않는 중복 파일(예: 동일 타입을 중복 정의한 파일)을 남기지 않는다.
  - 하드코딩된 매직 넘버 대신 의미 있는 상수 또는 `Tuning` 설정으로 관리한다.

---

## 4. 정확도 및 검증 원칙 (핵심 경쟁력)

- **측정 가능성 우선**:
  - 공 궤적 탐지, 입사각 계산, 골/노골 판정 알고리즘을 변경할 때는 **반드시 정량 지표로 전후를 비교**한다.
  - 핵심 지표:
    - 입사각 오차: **MAE(평균 절대 오차)**, **RMSE**, **중력가속도($g \approx 9.81\text{ m/s}^2$) 역산 일치도**
    - 공/림 탐지: **mAP@50**, 프레임별 검출률(Recall)
    - 골 판정: **Precision / Recall / F1-Score / Accuracy**
- **회귀 테스트 유지**:
  - 물리 연산(`ShotPhysics`), 보정(`CameraCalibration`), 추적기, 골 판정 규칙은 단위 테스트(Swift Testing / XCTest)로 검증한다.
- **좌표계 명시**:
  - 정규화 좌표계(0~1)와 픽셀/미터 변환 시 원점 위치(Vision: 좌하단, SwiftUI/UIKit: 좌상단) 및 종횡비(`heightToWidthRatio`) 보정 여부를 항상 명시한다.

---

## 5. 멀티 OS & Git 워크플로우

이 프로젝트는 **MacBook(iOS 앱 개발)**과 **Windows 데스크톱(RTX 4070 Super 12GB — AI 모델 학습·벤치마크)** 양쪽에서 GitHub Desktop으로 동기화하며 1인 개발한다.

### 디렉터리 경계
- `BasketballShotAnalyzer/` & `BasketballShotAnalyzer.xcodeproj/`: **macOS(Xcode) 전용** (SwiftUI, Core ML 통합, 실기기 빌드/테스트)
- `ml/`: **Windows(GPU) 중심 / 크로스 플랫폼** (데이터셋 스크립트, YOLO 학습 코드, Python 오프라인 궤적·골 판정 벤치마크)
- `docs/`: **공용** (로드맵, 벤치마크 리포트, 아키텍처·발표 자료)

### 모델 변환 파이프라인
1. Windows (RTX 4070 Super)에서 PyTorch/Ultralytics로 모델 학습 및 평가 (`.pt` 생성)
2. 대용량 원본 데이터셋·중간 체크포인트·학습 로그(`runs/`, `datasets/`, 대용량 영상)는 Git에 커밋하지 않고 `.gitignore`로 제외
3. 최종 선정된 경량 가중치(`.pt` 또는 `.mlpackage`)만 관리하며, Core ML 변환 호환성 이슈 시 MacBook에서 `coremltools`로 `.mlpackage` 최종 변환

### Git 규칙
- 기본 브랜치: `main` (항상 빌드 가능한 상태 유지)
- 작업 브랜치: 기능/실험 단위로 생성 (`feature/<주제>`, `fix/<주제>`, `ml/<주제>`, `refactor/<주제>`)
- 커밋 메시지: `[종류] 간결한 변경 요약` (예: `[feat] 공+림 YOLO Core ML 탐지기 연동`, `[ml] 120fps GT 입사각 검증 스크립트 추가`)
- OS 잡파일(`.DS_Store`, `Thumbs.db`, Python 가상환경 `.venv/`, `__pycache__/`)은 커밋하지 않는다.
