# 공·림(`ball`, `rim`) YOLO 데이터셋 구축 & 학습 가이드

## 1. 클래스 ID 규칙 (필수 고정)
모든 데이터셋 라벨 파일(`.txt`)은 반드시 아래 클래스 번호를 따릅니다.

| Class ID | 이름 | 설명 |
| :---: | :--- | :--- |
| `0` | `ball` | 농구공 (공중 비행 중, 손에서 릴리즈 직후, 림 근처 포함) |
| `1` | `rim` | 농구 골대 림 (그물 전체가 아니라 **금속 링 부분**에 타이트하게 라벨링 — 45cm 물리 스케일 기준이 되므로 정확도가 매우 중요) |

---

## 2. 데이터셋 구성 추천 전략 (실전 성능 극대화)

1. **1차 베이스 데이터 (Roboflow Universe 공개 데이터셋 활용)**
   - 키워드: `"basketball hoop ball"`, `"basketball rim ball detection"` (YOLO v11/v8 포맷으로 다운로드)
   - 클래스 번호가 다를 경우 `0=ball`, `1=rim`으로 매핑 통일
   - 권장 규모: train 2,000~5,000장, val 300~500장
2. **2차 도메인 특화 데이터 (직접 촬영 영상 프레임 추가 — 핵심!)**
   - 실제 테스트할 실내 체육관/야외 코트에서 측면 80~90°로 촬영한 영상에서 **200~400장**만 추출해 라벨링하여 학습셋에 섞어 주면 현장 검출률이 비약적으로 상승합니다.
   - 특히 **공이 빠르게 날아가며 모션 블러가 생긴 프레임**과 **림 바로 위/그물 통과 직전 프레임**을 꼭 포함하세요.

---

## 3. Windows RTX 4070 Super 학습 실행 절차

```powershell
# 1. 가상환경 생성 및 활성화
python -m venv .venv
.\.venv\Scripts\Activate.ps1

# 2. PyTorch CUDA 12.4 + Ultralytics 설치
pip install torch torchvision --index-url https://download.pytorch.org/whl/cu124
pip install -r ml/train/requirements-gpu.txt

# 3. 기본 640px 모델 학습 (RTX 4070 Super 12GB 기준 매우 빠름)
python ml/train/train_yolo.py --model yolo11n.pt --imgsz 640 --batch 32 --epochs 100 --name arc45_yolo11n_640

# 4. 원거리 작은 공 검출 성능 비교용 960px 모델 학습 (선택)
python ml/train/train_yolo.py --model yolo11n.pt --imgsz 960 --batch 16 --epochs 100 --name arc45_yolo11n_960
```

---

## 4. MacBook Core ML 변환 절차

Windows에서 학습 완료된 `best.pt`를 `ml/weights/arc45_yolo11n_640.pt`로 옮긴 뒤 MacBook에서 실행합니다.

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install -r ml/export/requirements-export.txt

python3 ml/export/export_coreml.py \
  --weights ml/weights/arc45_yolo11n_640.pt \
  --imgsz 640 \
  --output BasketballShotAnalyzer/Resources/Arc45Detector.mlpackage
```
