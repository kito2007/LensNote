//
//  CompositionMatchEngine.swift
//  LensNote
//
//  Created by LensNote Engineer on 2026-12-01.
//

import Foundation
import CoreImage
import CoreML
import CoreVideo
import ImageIO
import Vision
import os

/// 한 번의 구도 일치도 스코어링 패스 결과.
struct CompositionMatchResult {
    /// 0~1 매칭 점수 (1 = 레퍼런스와 동일 장면).
    let score: Double
    /// Vision feature print 원시 거리 (캘리브레이션/로깅용).
    let rawDistance: Float
    /// 이 패스의 추론 지연(전처리 + feature print 생성 + 거리 계산), ms.
    let latencyMs: Double
}

/// 스코어링 전 프레임 전처리 방식.
/// feature print는 색/톤에도 민감하므로 그레이스케일 정규화를 실험했으나, EvalAssets 23장
/// 실측(2026-12-01)에서 분리 마진이 원본보다 나빠(+0.17 vs +0.27) **기본값은 .none**.
/// 비교 하니스: CompositionMatchEngineTests.separationReport / tools/match_calibration.swift.
enum CompositionMatchPreprocessing: String {
    /// 원본 그대로 Vision에 전달.
    case none
    /// 그레이스케일 변환 + 최대 360px 다운스케일 후 전달(렌더 비용 절감 겸용).
    case grayscale
}

/// 레퍼런스 사진과 라이브 프레임의 유사도를 Vision 이미지 feature print(임베딩) 거리로
/// 계산하는 엔진. RealTimeInferenceEngine과 동일하게 sampleBufferQueue에서 직접 호출한다.
///
/// - 레퍼런스 설정은 백그라운드 Task에서 1회(setReference), 라이브 스코어링은 프레임마다
///   스로틀을 거쳐 실행된다(score). 발열 단계에 따라 간격이 늘어나고 critical이면 중단한다.
/// - feature print revision은 2로 고정한다(iOS 17+, 배포 타깃 26.1이라 항상 가용) —
///   OS 기본 revision 변화로 거리 스케일(distanceFloor/Ceiling 캘리브레이션)이 깨지지 않게.
///   revision 1은 iOS 26 시뮬레이터에서 요청이 실패해 사용 불가 확인(2026-12-01).
final class CompositionMatchEngine: @unchecked Sendable {

    // MARK: - Tunables

    /// 거리 → 점수 매핑 하한. 이 거리 이하면 1.0.
    /// 값은 CompositionMatchEngineTests.separationReport 실측(동일 장면 쌍 거리 분포)으로 캘리브레이션.
    private let distanceFloor: Float
    /// 거리 → 점수 매핑 상한. 이 거리 이상이면 0.0.
    private let distanceCeiling: Float
    /// 라이브 점수 EMA 스무딩 계수(새 값 반영 비율). 깜빡임 방지.
    private let emaAlpha: Double = 0.45
    /// 스로틀 기본 간격. CoreML 듀얼 추론과 같은 0.5s — 0.3s로 돌렸더니 실기기 QA(2026-12-01)에서
    /// 발열이 체감돼(세션 초반부터 thermal fair 지속) 완화. 점수는 초당 2회 갱신으로 충분.
    private let baseInterval: TimeInterval = 0.5
    /// 그레이스케일 전처리 시 다운스케일 최대 변 길이(px).
    private static let grayscaleMaxDimension: CGFloat = 360

    let preprocessing: CompositionMatchPreprocessing

    // MARK: - State

    /// referencePrint는 백그라운드 Task(설정)와 sampleBufferQueue(스코어링)에서 접근 — lock으로 보호.
    private let lock = NSLock()
    private var referencePrint: VNFeaturePrintObservation?

    private var lastRunTime: Date = .distantPast
    private var smoothedScore: Double?

    // MARK: - Latency stats (rolling)

    /// 최근 스코어링 패스들의 지연(ms). p50/p95 산출용 롤링 버퍼.
    private var recentLatencies: [Double] = []
    /// 최근 패스들의 원시 거리. 실세계 거리 분포를 기기 단독 실행에서도 notice 로그로
    /// 남겨 사후 log collect로 분석하기 위한 롤링 버퍼 (야외 정확도 이슈 조사, 2026-12-01).
    private var recentDistances: [Double] = []
    private static let latencyWindow = 120
    /// 이 횟수마다 p50/p95를 로그로 남긴다(실기기 측정 수집용).
    private static let latencyLogEvery = 60
    private var passCount = 0

    private static let logger = Logger(subsystem: "com.PTY.LensNote", category: "CompositionMatch")

    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])
    /// 전처리 렌더 타깃 재사용 버퍼(엔진은 단일 큐에서 순차 호출되므로 1개면 충분).
    private var reusableBuffer: CVPixelBuffer?
    private var reusableBufferSize: CGSize = .zero

    // MARK: - Init

    /// 기본값 캘리브레이션:
    /// - preprocessing .none — grayscale은 분리 마진이 더 나빠(+0.17 vs +0.27) 기각
    ///   (2026-12-01, EvalAssets 23장, macOS 하니스 tools/match_calibration.swift).
    /// - floor 0.37 = 실기기 핸드헬드 재촬영 쌍 거리 p50 (2026-12-01 실내 세션 n=57:
    ///   p50 0.372 / p90 0.426 / max 0.615). 크롭 프록시 기반 0.33에서 실데이터로 상향 —
    ///   "제대로 조준하면 100%"가 나오게. 다른 장면 실측 거리는 ≥0.87이라 마진 유지.
    /// - ceiling 0.80 = inter(다른 장면 쌍, n=253) 거리 평균값. 실기기 다른 장면 실측(0.87~1.22)과 정합.
    init(
        preprocessing: CompositionMatchPreprocessing = .none,
        distanceFloor: Float = 0.37,
        distanceCeiling: Float = 0.80
    ) {
        self.preprocessing = preprocessing
        self.distanceFloor = distanceFloor
        self.distanceCeiling = distanceCeiling
    }

    // MARK: - Reference

    var hasReference: Bool {
        lock.lock(); defer { lock.unlock() }
        return referencePrint != nil
    }

    /// 레퍼런스 이미지의 feature print를 1회 계산해 보관한다. 성공 시 true.
    /// 무거운 작업이므로 백그라운드에서 호출할 것(@MainActor 금지).
    @discardableResult
    func setReference(imageData: Data) -> Bool {
        guard let print = featurePrint(fromImageData: imageData) else {
            Self.logger.error("레퍼런스 feature print 생성 실패")
            clearReference()
            return false
        }
        lock.lock()
        referencePrint = print
        smoothedScore = nil
        recentDistances.removeAll()   // 거리 분포는 레퍼런스별 — 교체 시 리셋(지연 통계는 유지).
        lock.unlock()
        return true
    }

    func clearReference() {
        lock.lock()
        referencePrint = nil
        smoothedScore = nil
        recentDistances.removeAll()
        lock.unlock()
    }

    // MARK: - Live scoring

    /// 라이브 프레임을 스코어링한다(스로틀 + 발열 적응 + EMA 스무딩).
    /// 레퍼런스 미설정 / 스로틀 미도달 / thermal critical / 실패 시 nil.
    /// - Parameter orientation: 버퍼의 실제 방향. 전면 카메라(isVideoMirrored=true) 프레임은
    ///   `.upMirrored`를 넘겨야 Vision이 미러를 정규화해 레퍼런스와 같은 좌표계로 비교한다.
    ///   macOS 실측(2026-12-01): 미러 보정 시 거리 0.0000, 미보정 시 0.16~0.22 오차.
    func score(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .up) -> CompositionMatchResult? {
        guard hasReference else { return nil }

        let thermalState = ProcessInfo.processInfo.thermalState
        if thermalState == .critical { return nil }

        let now = Date()
        guard now.timeIntervalSince(lastRunTime) >= currentInterval(for: thermalState) else { return nil }
        lastRunTime = now

        guard let raw = scoreOnce(pixelBuffer: pixelBuffer, orientation: orientation) else { return nil }

        // EMA 스무딩 — 라이브 경로에서만 적용(평가 하니스는 scoreNow의 원시값 사용).
        lock.lock()
        let smoothed: Double
        if let prev = smoothedScore {
            smoothed = prev + emaAlpha * (raw.score - prev)
        } else {
            smoothed = raw.score
        }
        smoothedScore = smoothed
        lock.unlock()

        recordPass(latencyMs: raw.latencyMs, distance: raw.rawDistance)

        #if DEBUG
        // 재캘리브레이션용 패스별 계측(테더드 devicectl --console로 수집) —
        // 실세계 거리 분포 + 발열 단계 진행을 함께 남긴다. 스로틀(0.3s+) 주기라 과하지 않음.
        print(String(format: "[CompositionMatch] d=%.4f score=%.2f ema=%.2f thermal=%d",
                     raw.rawDistance, raw.score, smoothed, thermalState.rawValue))
        #endif

        return CompositionMatchResult(score: smoothed, rawDistance: raw.rawDistance, latencyMs: raw.latencyMs)
    }

    /// 스로틀/스무딩 없이 1회 스코어링한다 — 평가 하니스·벤치마크 전용.
    func scoreNow(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation = .up) -> CompositionMatchResult? {
        guard hasReference else { return nil }
        return scoreOnce(pixelBuffer: pixelBuffer, orientation: orientation)
    }

    /// 이미지 파일 데이터를 1회 스코어링한다 — 평가 하니스 전용.
    func scoreNow(imageData: Data) -> CompositionMatchResult? {
        guard hasReference else { return nil }
        let start = CFAbsoluteTimeGetCurrent()
        guard let livePrint = featurePrint(fromImageData: imageData),
              let distance = distanceToReference(from: livePrint) else { return nil }
        let latencyMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return CompositionMatchResult(
            score: mapDistanceToScore(distance),
            rawDistance: distance,
            latencyMs: latencyMs
        )
    }

    /// 최근 스코어링 패스 지연 요약(개수, p50, p95 ms). 패스가 없으면 nil.
    func latencySummary() -> (count: Int, p50: Double, p95: Double)? {
        lock.lock(); defer { lock.unlock() }
        guard !recentLatencies.isEmpty else { return nil }
        let sorted = recentLatencies.sorted()
        return (
            count: sorted.count,
            p50: Self.percentile(sorted, 0.5),
            p95: Self.percentile(sorted, 0.95)
        )
    }

    // MARK: - Core pass

    private func scoreOnce(pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CompositionMatchResult? {
        let start = CFAbsoluteTimeGetCurrent()
        let signpostID = OSSignpostID(log: .default)
        os_signpost(.begin, log: .default, name: "CompositionMatchPass", signpostID: signpostID)
        defer { os_signpost(.end, log: .default, name: "CompositionMatchPass", signpostID: signpostID) }

        let livePrint: VNFeaturePrintObservation?
        switch preprocessing {
        case .none:
            livePrint = featurePrint(fromPixelBuffer: pixelBuffer, orientation: orientation)
        case .grayscale:
            // 미러/회전을 픽셀에 먼저 굽고(oriented) 전처리 — 이후 경로는 .up으로 취급.
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
            livePrint = preprocessedCIImage(ciImage).flatMap { featurePrint(fromPixelBuffer: $0, orientation: .up) }
        }

        guard let livePrint, let distance = distanceToReference(from: livePrint) else { return nil }

        let latencyMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return CompositionMatchResult(
            score: mapDistanceToScore(distance),
            rawDistance: distance,
            latencyMs: latencyMs
        )
    }

    private func distanceToReference(from livePrint: VNFeaturePrintObservation) -> Float? {
        lock.lock()
        let reference = referencePrint
        lock.unlock()
        guard let reference else { return nil }
        var distance: Float = 0
        do {
            try reference.computeDistance(&distance, to: livePrint)
            return distance
        } catch {
            Self.logger.error("feature print 거리 계산 실패: \(error.localizedDescription)")
            return nil
        }
    }

    /// 거리 → 0~1 점수 선형 매핑. floor 이하 1.0, ceiling 이상 0.0.
    func mapDistanceToScore(_ distance: Float) -> Double {
        guard distanceCeiling > distanceFloor else { return 0 }
        let normalized = (distance - distanceFloor) / (distanceCeiling - distanceFloor)
        return Double(max(0, min(1, 1 - normalized)))
    }

    // MARK: - Feature print generation

    private func featurePrint(
        fromPixelBuffer pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation = .up
    ) -> VNFeaturePrintObservation? {
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        return performFeaturePrint(with: handler)
    }

    /// 이미지 파일 데이터에서 feature print를 만든다. EXIF 방향을 적용하고,
    /// 전처리 모드에 따라 그레이스케일/다운스케일을 거친다(라이브 경로와 동일 조건 비교).
    private func featurePrint(fromImageData data: Data) -> VNFeaturePrintObservation? {
        switch preprocessing {
        case .none:
            let orientation = Self.cgOrientation(fromImageData: data)
            let handler = VNImageRequestHandler(data: data, orientation: orientation, options: [:])
            return performFeaturePrint(with: handler)
        case .grayscale:
            guard let ciImage = CIImage(data: data, options: [.applyOrientationProperty: true]),
                  let buffer = preprocessedCIImage(ciImage) else { return nil }
            return featurePrint(fromPixelBuffer: buffer)
        }
    }

    private func performFeaturePrint(with handler: VNImageRequestHandler) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        // revision 고정 — OS 기본 revision 변화로 거리 스케일(캘리브레이션)이 깨지지 않게.
        // revision 1은 iOS 26 시뮬레이터에서 perform이 실패한다(미지원) — revision 2 사용.
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        request.imageCropAndScaleOption = .scaleFill
        // 주의: setComputeDevice(.cpu)로 강제하면 시뮬레이터에서 모든 임베딩이 퇴화
        // (모든 이미지 쌍 거리 0)하는 것을 확인(2026-12-01) — 연산 장치는 자동 선택에 맡긴다.
        // 시뮬레이터 "Failed to create espresso context"는 이 Mac 환경에서 미해결 —
        // 테스트는 visionAvailable() 프로브로 스킵하고 캘리브레이션은 macOS 하니스로 수행.
        do {
            try handler.perform([request])
            return request.results?.first as? VNFeaturePrintObservation
        } catch {
            Self.logger.error("feature print 요청 실패: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Preprocessing (grayscale + downscale)

    /// 그레이스케일 + 최대 360px 다운스케일한 CIImage를 재사용 버퍼에 렌더해 반환한다.
    private func preprocessedCIImage(_ image: CIImage) -> CVPixelBuffer? {
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }

        let maxDim = max(extent.width, extent.height)
        let scale = min(1.0, Self.grayscaleMaxDimension / maxDim)

        var processed = image
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
        // 원점 보정 — transformed 결과의 extent origin이 0이 아닐 수 있다.
        processed = processed.transformed(by: CGAffineTransform(
            translationX: -processed.extent.origin.x,
            y: -processed.extent.origin.y
        ))

        let targetSize = CGSize(
            width: processed.extent.width.rounded(.down),
            height: processed.extent.height.rounded(.down)
        )
        guard targetSize.width >= 1, targetSize.height >= 1 else { return nil }
        guard let buffer = makeReusableBuffer(size: targetSize) else { return nil }
        ciContext.render(processed, to: buffer)
        return buffer
    }

    private func makeReusableBuffer(size: CGSize) -> CVPixelBuffer? {
        if let buffer = reusableBuffer, reusableBufferSize == size { return buffer }
        var output: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &output)
        reusableBuffer = output
        reusableBufferSize = size
        return output
    }

    // MARK: - Thermal adaptation (RealTimeInferenceEngine과 동일 정책)

    private func currentInterval(for state: ProcessInfo.ThermalState) -> TimeInterval {
        switch state {
        case .nominal: return baseInterval
        case .fair:    return baseInterval * 1.6
        case .serious: return baseInterval * 2.8
        case .critical: return baseInterval * 4.0
        @unknown default: return baseInterval
        }
    }

    // MARK: - Latency stats

    private func recordPass(latencyMs ms: Double, distance: Float) {
        lock.lock()
        recentLatencies.append(ms)
        if recentLatencies.count > Self.latencyWindow {
            recentLatencies.removeFirst(recentLatencies.count - Self.latencyWindow)
        }
        recentDistances.append(Double(distance))
        if recentDistances.count > Self.latencyWindow {
            recentDistances.removeFirst(recentDistances.count - Self.latencyWindow)
        }
        passCount += 1
        let shouldLog = passCount % Self.latencyLogEvery == 0
        let sorted = shouldLog ? recentLatencies.sorted() : []
        let sortedDistances = shouldLog ? recentDistances.sorted() : []
        lock.unlock()

        if shouldLog, !sorted.isEmpty {
            let p50 = Self.percentile(sorted, 0.5)
            let p95 = Self.percentile(sorted, 0.95)
            // notice 레벨 — info는 기기 로그 저장소에 영속되지 않아 사후 log collect로 수집 불가.
            // 야외 QA(기기 단독 실행) 후 Mac에 연결해 수집하는 시나리오를 지원한다.
            // thermal 단계(nominal 0→fair 1→serious 2→critical 3)와 거리 분포(실세계
            // 캘리브레이션 검증용)를 함께 남긴다.
            let thermal = ProcessInfo.processInfo.thermalState.rawValue
            let dP50 = Self.percentile(sortedDistances, 0.5)
            let dP90 = Self.percentile(sortedDistances, 0.9)
            Self.logger.notice("CompositionMatch latency p50=\(p50, format: .fixed(precision: 1))ms p95=\(p95, format: .fixed(precision: 1))ms (n=\(sorted.count)) thermal=\(thermal) d_p50=\(dP50, format: .fixed(precision: 3)) d_p90=\(dP90, format: .fixed(precision: 3))")
            #if DEBUG
            // devicectl --console은 os_log(unified logging)를 못 받고 stdout만 받는다 —
            // 실기기 지연 수집용으로 DEBUG 빌드에서만 stdout에도 남긴다.
            print(String(format: "[CompositionMatch] latency p50=%.1fms p95=%.1fms (n=%d)", p50, p95, sorted.count))
            #endif
        }
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = Int((Double(sorted.count - 1) * p).rounded())
        return sorted[min(max(idx, 0), sorted.count - 1)]
    }

    // MARK: - Orientation

    private static func cgOrientation(fromImageData data: Data) -> CGImagePropertyOrientation {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let raw = props[kCGImagePropertyOrientation] as? UInt32,
              let orientation = CGImagePropertyOrientation(rawValue: raw) else {
            return .up
        }
        return orientation
    }
}
