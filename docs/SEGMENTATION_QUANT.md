# 세그멘테이션 모델 직접 변환 + 양자화 실측 (ML 트랙 ②)

## 무엇을

앱이 쓰던 외부 배포 `DeepLabV3.mlmodel`(Apple 모델 zoo, MobileNetV2 백본, FP32)을
**coremltools로 직접 변환한 모델**로 교체하고, 그 과정에서 **정밀도(FP32/FP16/INT8)별
트레이드오프를 실측**으로 비교했다.

- 변환 파이프라인: `tools/convert_deeplab.py` (torchvision → Core ML mlprogram)
- 벤치마크 하니스: `tools/seg_benchmark.swift` (macOS 네이티브)
- 소비처: `LensNote/Features/Camera/DeepLabV3Service.swift` — **코드 무변경 교체**
  (입력 `image` 513×513 / 출력 `semanticPredictions` [513,513] INT32, VOC 21클래스 인터페이스 유지.
  ImageNet 정규화와 argmax를 변환 그래프에 내장)

## 측정 (2026-12-01, M시리즈 Mac, computeUnits .all, EvalAssets 23장)

재현:

```bash
python3 -m venv .venv && .venv/bin/pip install -r tools/requirements.txt
.venv/bin/python tools/convert_deeplab.py
swiftc -O tools/seg_benchmark.swift -o /tmp/seg_benchmark
/tmp/seg_benchmark DeepLabV3.mlpackage tools/out/*.mlpackage -- EvalAssets/references
```

### 1. 양자화 사다리 — deeplabv3_mobilenet_v3_large 변환본

| 정밀도 | 크기 | 로드+추론 메모리Δ | 지연 p50 / p95 | person IoU vs 구모델 | dominant 일치 |
|---|---|---|---|---|---|
| FP32 | 42.1MB | +121MB | 59.2 / 61.9ms | 0.788 | 23/23 |
| FP16 | 21.1MB | +55MB | 54.8 / 58.5ms | 0.788 | 23/23 |
| **W8 (int8 linear symmetric)** | **10.7MB** | **+5MB** | **24.4 / 25.4ms** | 0.781 | 23/23 |

- FP32→FP16: 크기 절반, 품질 완전 동일(IoU 변화 없음) — FP16은 공짜 점심.
- FP16→W8: 크기 −49%, **지연 −55%**, 메모리 −91%, IoU 손실 0.007뿐.
  int8 가중치가 ANE 캐시 효율을 높여 지연까지 개선되는 전형적 패턴.
- **그러나 교체 기각**: 최적 변형(W8)조차 기존 배포본(p50 7.4ms)보다 3.3배 느림 —
  백본(mobilenet_v3_large)이 기존(MobileNetV2)보다 무겁다. 발열 이슈가 있는 앱에서 역행.

### 2. 경량 아키텍처 교체 — lraspp_mobilenet_v3_large

같은 파이프라인으로 모바일 특화 세그 모델(LRASPP, 동일 VOC 21클래스)을 변환:

| 모델 | 크기 | 메모리Δ | 지연 p50 / p95 | person IoU vs 구모델 | dominant 일치 |
|---|---|---|---|---|---|
| 구모델 (Apple 배포 FP32) | 8.2MB | +39MB | 7.4 / 7.5ms | — | — |
| LRASPP FP16 | 6.3MB | +69MB | 8.7 / 9.0ms | 0.801 | 22/23 |
| **LRASPP W8 (채택)** | **3.3MB** | **+5MB** | 8.7 / 9.1ms | 0.789 | 22/23 |

### 3. 최종 게이트 — 앱 수준 품질 (코칭 정확도 하니스)

IoU는 "구모델과의 일치도"일 뿐 절대 품질이 아니므로, 교체 판정은 앱의 실제 사용처인
**레퍼런스 인식 정확도 하니스**(`ReferenceAccuracyTests`, 23장 × 4축 채점)로 했다:

| 모델 | overall 정확도 |
|---|---|
| 구모델 (Apple 배포 FP32) | 90.2% |
| **LRASPP W8 (채택)** | **91.3% (84/92)** |

## 결정

**LRASPP W8을 `DeepLabV3.mlpackage`로 교체 채택.**

| 축 | 변화 |
|---|---|
| 모델 크기 | 8.2 → 3.3MB (**−60%**) |
| 로드+추론 메모리 | +39 → **+5MB** |
| 추론 지연 (Mac) | 7.4 → 8.7ms (+1.3ms — 0.5s 추론 주기에서 듀티 2% 미만, 무시 가능) |
| 앱 정확도 | 90.2 → **91.3%** (+1.1%p) |
| 번들 이름/인터페이스 | `DeepLabV3` 유지 — `DeepLabV3Service` 코드 무변경 |

- deeplabv3_mobilenet_v3_large 변환본은 양자화 효과는 교과서적이었으나
  베이스라인 대비 지연 3.3배로 **측정이 교체를 기각**시킨 사례로 남긴다.
- 실기기(iPhone 16 Pro) 지연·발열은 사용자 QA로 확인 (Mac 수치는 상대 비교용).

## 한계 / 다음

- IoU는 구모델 기준 일치도 — 절대 품질 지표는 앱 하니스(91.3%)가 담당. 라벨된
  세그 GT가 생기면 mIoU 직접 측정 가능.
- activation quantization(W8A8), 4bit palettization은 미실험 — 추가 압축 여지.
- 실기기 발열 개선 폭은 notice 로그 thermal 필드로 이후 세션에서 추적.
