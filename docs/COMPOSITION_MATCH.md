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
| **revision 2 고정** | OS별 기본 revision이 바뀌면 거리 스케일이 달라져 캘리브레이션이 깨짐. revision 1은 iOS 26 시뮬레이터에서 요청 실패 확인 |
| **셀카 모드 미러 보정 (orientation .upMirrored)** | 전면 카메라 프레임은 미러링(거울 UX)돼 들어옴 → Vision에 `.upMirrored`를 알려 비미러 레퍼런스와 같은 좌표계로 비교 (아래 실측) |
| **스로틀 0.5s + 발열 적응** | `RealTimeInferenceEngine`과 동일 정책(nominal 1x / fair 1.6x / serious 2.8x / critical 중단). 프리뷰 30fps 경로와 분리. 처음 0.3s로 돌렸으나 실기기 QA(2026-12-01)에서 발열 체감 보고 → 0.5s로 완화 |
| **EMA 스무딩 (α=0.45)** | 점수 깜빡임 방지. 라이브 경로에만 적용, 평가 하니스는 원시값 사용 |
| **전처리 모드 (none / grayscale)** | feature print는 색/톤에도 민감 → 그레이스케일 정규화를 실험했으나 **분리 마진이 더 나빠 기각, 기본 .none** (아래 실측) |
| **거리→점수 선형 매핑 (floor=0.37 / ceiling=0.80)** | floor 이하 100%, ceiling 이상 0%. floor는 실기기 핸드헬드 재촬영 쌍 p50으로 캘리브레이션 — 크롭 프록시(0.33)에서 실데이터로 교정 (아래 §1b) |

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

### 1b. 실기기 실페어 재캘리브레이션 (2026-12-01 실내 세션)

크롭 프록시(§1)는 "같은 장면 재촬영"의 하한선일 뿐이다 — 실제 핸드헬드 재촬영은 시점·톤이
달라 거리가 더 크다. 실기기(iPhone 16 Pro)에서 방금 찍은 사진을 레퍼런스로 두고 같은 장면을
핸드헬드로 재조준한 실페어 분포(n=57, 테더드 콘솔 수집):

| 구간 | 거리 |
|---|---|
| 같은 장면 재조준 (n=57) | min 0.280 / **p50 0.372** / p90 0.426 / max 0.615 |
| 다른 장면 (같은 세션 관측) | **0.87 ~ 1.22** |

- 분리 마진 양호(+0.26) → 매핑 **floor 0.33 → 0.37**(실페어 p50)로 교정: "제대로 조준하면 100%".
- 크롭 프록시 intra max(0.332)는 실페어 p50과 거의 일치 — 프록시가 하한으로는 유효했음.
- ⚠️ **야외(저녁) 세션에서는 같은 장면도 점수가 0에 깔리는 문제 보고** — 당시 거리 로그가 없어
  원인 미확정. 유력 가설: 저조도에서 레퍼런스 사진(나이트모드/HDR 보정으로 밝음)과 라이브
  프레임(어두운 원본)의 톤 갭. 검증용으로 notice 주기 로그에 d_p50/d_p90를 추가 —
  다음 야외 사용 후 `log collect`로 분포 확인 예정.

### 2. 셀카 모드 미러 보정 (2026-12-01 실측)

feature print는 좌우 반전에 불변이 아니다. 전면 카메라(`isVideoMirrored=true`) 프레임을
보정 없이 비교하면 **미러 자체만으로 거리 0.16~0.22**(최대 0.2157)가 추가된다 —
floor 0.33 기준 점수 최대 ~46%p 손실. `VNImageRequestHandler`에 `orientation: .upMirrored`를
넘기면 Vision이 정규화해 **거리 0.0000**(23장 전수, 잔차 없음).

| 입력 | 원본과의 거리 (max, 23장) |
|---|---|
| 미러 + `.up` (보정 없음) | 0.2157 |
| 미러 + `.upMirrored` (채택) | **0.0000** |

- 라이브 경로: `captureOutput`이 `connection.isVideoMirrored`를 보고 orientation을 선택.
- 재현: `LensNoteTests.mirroredOrientationNormalizes` (Vision 가용 환경), macOS 검증 스크립트는 세션 스크래치 `mirror_check.swift`.

### 3. 스코어링 패스 지연

**실기기 실측 (2026-12-01, iPhone 16 Pro / iOS 26, DEBUG 빌드, 야외 QA 세션):**

| 지표 | 측정값 (n=120, 60패스 롤링 ×3회 로그) |
|---|---|
| p50 | **9.0 ~ 9.2 ms** |
| p95 | **12.6 ~ 12.8 ms** |

수집: 기기 단독 실행 후 Mac 연결 → `sudo log collect --device-udid … --last 6h` →
`log show --predicate 'subsystem == "com.PTY.LensNote" AND category == "CompositionMatch"'`.

- macOS(M시리즈) feature print 생성 p50 ≈ **11.3ms** — 참고용.
- 시뮬레이터/실기기 수치는 `CompositionMatchEngineTests.latencyBenchmark` + 엔진 os_log로 측정.
- ⚠️ 시뮬레이터 주의(2026-12-01 기록): 이 Mac 환경에서 시뮬레이터의 Vision feature print가
  "Failed to create espresso context"로 실패(CoreSimulator 구버전/GPU 이슈). CPU 강제
  (`setComputeDevice(.cpu)`)는 모든 임베딩이 퇴화(전 쌍 거리 0)해 사용 금지. 테스트는 이 경우
  자동 스킵하며, 캘리브레이션은 위 macOS 하니스로 수행.

### 성능 목표 (게이트)

| 항목 | 목표 | 상태 |
|---|---|---|
| 스코어링 패스 지연 (실기기) | p95 ≤ 20ms | ✅ **p95 12.8ms** (iPhone 16 Pro 실측, 2026-12-01) |
| 프리뷰 fps | 30fps 무영향 | ⬜ 실기기 QA 체감 확인 대기 |
| 발열 적응 | serious에서 간격 2.8x, critical 중단 | ✅ 코드 경로 (RealTimeInferenceEngine과 동일 정책) |
| 발열 체감 | 장시간 사용 시 과열 없음 | ⚠️ QA에서 발열 보고(세션 초반부터 thermal fair) → 주기 0.3→0.5s 완화. 단, 30fps GPU 프리뷰+듀얼 CoreML(기존 부하) 대비 귀속은 미확정 — notice 로그 thermal 필드로 추적 |

실기기 지연 측정: 엔진이 60패스마다 p50/p95를 os_log(`com.PTY.LensNote` / `CompositionMatch`)로
남기고, DEBUG 빌드는 같은 내용을 stdout에도 print한다 — `xcrun devicectl device process launch
--console`은 os_log(unified logging)를 못 받고 stdout만 받기 때문(2026-12-01 확인).
Xcode 콘솔/Console.app, 또는 devicectl --console로 수집.

## 한계 / 다음 단계

- feature print는 **전역 임베딩**이라 "구도만"이 아니라 장면 내용·톤 전체의 유사도다.
  피사체 위치/크기 축의 정밀 코칭은 기존 `LiveCoachingEngine`(DeepLabV3 박스 비교)이 담당 — 역할 분담.
- 거리→점수 매핑은 평가셋(인물 중심 23장) 기준 캘리브레이션. 장면 다양성이 늘면 재캘리브레이션.
- 다음 단계(로드맵 ②): DeepLabV3 coremltools 직접 변환 + FP16/INT8 양자화별 지연·메모리 비교.
