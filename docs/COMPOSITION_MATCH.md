# 실시간 구도 일치도 점수 (Composition Match Score)

## 무엇을

레퍼런스 사진과 현재 카메라 프레임의 **전역 유사도를 0~100% 점수로 실시간 표시**한다.
사용자가 "레퍼런스와 같은 장면에 도달했는지"를 텍스트 코칭보다 즉각적으로 피드백받는다.

- 엔진: `LensNote/Features/Camera/CompositionMatchEngine.swift`
- UI: 라이브 뷰 REF 썸네일 둘레 **링 게이지** + 뱃지 퍼센트 (`CameraLiveStepView`)
- 평가/벤치마크: `LensNoteTests/CompositionMatchEngineTests.swift`

## 어떻게

Vision의 이미지 임베딩(`VNGenerateImageFeaturePrintRequest`)으로 레퍼런스와 라이브 프레임을
각각 feature print로 변환하고, 두 벡터의 거리(`computeDistance`)를 0~1 점수로 선형 매핑한다.

```
레퍼런스 확정 시(1회, 백그라운드):  imageData → feature print 보관
라이브 프레임(스로틀 0.3s):        pixelBuffer → [전처리] → feature print → 거리 → 점수 → EMA
```

### 설계 결정

| 결정 | 이유 |
|---|---|
| **revision 1 고정** | OS별 기본 revision이 바뀌면 거리 스케일이 달라져 캘리브레이션이 깨짐 |
| **스로틀 0.3s + 발열 적응** | `RealTimeInferenceEngine`과 동일 정책(nominal 1x / fair 1.6x / serious 2.8x / critical 중단). 프리뷰 30fps 경로와 분리 |
| **EMA 스무딩 (α=0.45)** | 점수 깜빡임 방지. 라이브 경로에만 적용, 평가 하니스는 원시값 사용 |
| **전처리 모드 (none / grayscale)** | feature print는 색/톤에도 민감 → 그레이스케일 정규화를 실험했으나 **분리 마진이 더 나빠 기각, 기본 .none** (아래 실측) |
| **거리→점수 선형 매핑 (floor=0.33 / ceiling=0.80)** | floor 이하 100%, ceiling 이상 0%. intra 거리 최대값 / inter 거리 평균값으로 캘리브레이션 (아래 실측) |

## 측정

### 1. 장면 분리도 — 캘리브레이션 근거 (2026-12-01 실측)

EvalAssets 레퍼런스 **23장 전체**. intra = 같은 장면 프록시(원본 vs 88% 중심 크롭+JPEG 재인코딩, n=23),
inter = 서로 다른 장면 쌍(n=253). feature print revision 2 거리.

| 전처리 | intra mean / max | inter min / mean | 분리 마진 (inter.min − intra.max) |
|---|---|---|---|
| **none (채택)** | 0.227 / **0.332** | **0.598** / 0.805 | **+0.267 ✅** |
| grayscale (기각) | 0.247 / 0.348 | 0.516 / 0.809 | +0.169 |

- 두 분포가 겹치지 않음 → 거리 기반 점수가 "같은 장면 도달"을 신뢰성 있게 구분.
- 그레이스케일 정규화는 가설(색 불변 → 구도 중심)과 달리 **분리를 악화**시키고 전처리 비용만 추가 → 기각.
- 매핑: `floor=0.33`(intra max), `ceiling=0.80`(inter mean) → 같은 장면 ≈ 100%, 무관한 장면 ≤ ~40%.

재현 (macOS 네이티브 하니스 — 시뮬레이터 espresso 불가 환경에서도 동작):

```bash
swiftc -O tools/match_calibration.swift -o /tmp/match_calibration
/tmp/match_calibration EvalAssets/references
```

### 2. 스코어링 패스 지연

- macOS(M시리즈) feature print 생성 p50 ≈ **11.3ms** — 참고용.
- 시뮬레이터/실기기 수치는 `CompositionMatchEngineTests.latencyBenchmark` + 엔진 os_log로 측정.
- ⚠️ 시뮬레이터 주의(2026-12-01 기록): 이 Mac 환경에서 시뮬레이터의 Vision feature print가
  "Failed to create espresso context"로 실패(CoreSimulator 구버전/GPU 이슈). CPU 강제
  (`setComputeDevice(.cpu)`)는 모든 임베딩이 퇴화(전 쌍 거리 0)해 사용 금지. 테스트는 이 경우
  자동 스킵하며, 캘리브레이션은 위 macOS 하니스로 수행.

### 성능 목표 (게이트)

| 항목 | 목표 | 상태 |
|---|---|---|
| 스코어링 패스 지연 (실기기) | p95 ≤ 20ms | ⬜ 실기기 QA 대기 |
| 프리뷰 fps | 30fps 무영향 | ⬜ 실기기 QA 대기 |
| 발열 적응 | serious에서 간격 2.8x, critical 중단 | ✅ 코드 경로 (RealTimeInferenceEngine과 동일 정책) |

실기기 지연 측정: 엔진이 60패스마다 p50/p95를 os_log(`com.PTY.LensNote` / `CompositionMatch`)로
남긴다. Xcode 콘솔 또는 Console.app에서 수집.

## 한계 / 다음 단계

- feature print는 **전역 임베딩**이라 "구도만"이 아니라 장면 내용·톤 전체의 유사도다.
  피사체 위치/크기 축의 정밀 코칭은 기존 `LiveCoachingEngine`(DeepLabV3 박스 비교)이 담당 — 역할 분담.
- 거리→점수 매핑은 평가셋(인물 중심 23장) 기준 캘리브레이션. 장면 다양성이 늘면 재캘리브레이션.
- 다음 단계(로드맵 ②): DeepLabV3 coremltools 직접 변환 + FP16/INT8 양자화별 지연·메모리 비교.
