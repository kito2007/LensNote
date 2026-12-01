//
//  CompositionMatchEngineTests.swift
//  LensNoteTests
//
//  구도 일치도 엔진(CompositionMatchEngine) 단위 테스트 + 평가/벤치마크 하니스.
//
//  - 단위: 거리→점수 매핑, 레퍼런스 미설정 시 nil, 스로틀 동작.
//  - separationReport: EvalAssets/references 이미지로 "같은 장면 쌍 vs 다른 장면 쌍"
//    feature print 거리 분포를 전처리 모드(none/grayscale)별로 출력 —
//    distanceFloor/Ceiling 캘리브레이션과 기본 전처리 모드 선정 근거.
//  - latencyBenchmark: 카메라 해상도 픽셀버퍼로 스코어링 패스 지연 p50/p95 출력.
//    (시뮬레이터 수치는 참고용 — 실기기 게이트는 별도 QA)
//
//  시뮬레이터 테스트는 호스트 Mac의 EvalAssets/를 직접 읽는다(ReferenceAccuracyTests와 동일).
//

import Testing
import Foundation
import UIKit
import CoreImage
@testable import LensNote

struct CompositionMatchEngineTests {

    // MARK: - 경로 (ReferenceAccuracyTests와 동일 규약)

    private static var evalDir: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // LensNoteTests/
            .deletingLastPathComponent()   // <repo>/
            .appendingPathComponent("EvalAssets")
    }
    private static var referencesDir: URL { evalDir.appendingPathComponent("references") }
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic"]

    /// Vision feature print 인프라 가용성 프로브. 시뮬레이터 환경에 따라 espresso 컨텍스트
    /// 생성이 실패할 수 있다("Failed to create espresso context" — CoreSimulator/GPU 이슈).
    /// 그 경우 데이터 의존 테스트는 실패 대신 스킵한다. 캘리브레이션은 tools/match_calibration.swift(macOS)로 가능.
    private static func visionAvailable() -> Bool {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
        let image = renderer.image { ctx in
            UIColor.gray.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        }
        guard let data = image.jpegData(compressionQuality: 0.9) else { return false }
        return CompositionMatchEngine().setReference(imageData: data)
    }

    private static func evalImageURLs(limit: Int) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: referencesDir, includingPropertiesForKeys: nil
        )) ?? []
        return urls
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .prefix(limit)
            .map { $0 }
    }

    // MARK: - 단위: 거리 → 점수 매핑

    @Test("거리→점수 매핑: floor 이하 1.0, ceiling 이상 0.0, 사이 구간 단조감소")
    func distanceToScoreMapping() {
        let engine = CompositionMatchEngine(preprocessing: .none, distanceFloor: 10, distanceCeiling: 30)
        #expect(engine.mapDistanceToScore(0) == 1.0)
        #expect(engine.mapDistanceToScore(10) == 1.0)
        #expect(engine.mapDistanceToScore(30) == 0.0)
        #expect(engine.mapDistanceToScore(45) == 0.0)
        let mid = engine.mapDistanceToScore(20)
        #expect(abs(mid - 0.5) < 0.001)
        #expect(engine.mapDistanceToScore(15) > engine.mapDistanceToScore(25))
    }

    @Test("레퍼런스 미설정이면 스코어링은 nil")
    func noReferenceReturnsNil() throws {
        let engine = CompositionMatchEngine()
        let buffer = try #require(Self.makePixelBuffer(width: 320, height: 240))
        #expect(engine.scoreNow(pixelBuffer: buffer) == nil)
        #expect(engine.hasReference == false)
    }

    @Test("레퍼런스 설정 후 동일 이미지 스코어링은 만점에 가깝다")
    func identicalImageScoresHigh() async throws {
        guard Self.visionAvailable() else {
            print("[MatchEval] Vision feature print 인프라 불가(espresso) — 스킵")
            return
        }
        let urls = Self.evalImageURLs(limit: 1)
        guard let url = urls.first, let data = try? Data(contentsOf: url) else {
            print("[MatchEval] EvalAssets 이미지 없음 — 스킵")
            return
        }
        let engine = CompositionMatchEngine()
        #expect(engine.setReference(imageData: data))
        let result = try #require(engine.scoreNow(imageData: data))
        // 동일 입력 → 거리 ~0 → 점수 ~1.0
        #expect(result.score > 0.95, "동일 이미지 점수가 낮음: \(result.score) (d=\(result.rawDistance))")
    }

    // MARK: - 셀카 모드: 미러 보정

    /// 전면 카메라 프레임(isVideoMirrored=true, 수평 미러)을 orientation .upMirrored로 넘기면
    /// Vision이 정규화해 비미러 레퍼런스와 같은 거리가 나와야 한다.
    /// macOS 실측(2026-12-01): 보정 시 거리 0.0000, 미보정 시 0.16~0.22 잔차.
    @Test("미러 프레임 + .upMirrored 보정은 원본과 같은 거리")
    func mirroredOrientationNormalizes() async throws {
        guard Self.visionAvailable() else {
            print("[MatchEval] Vision feature print 인프라 불가(espresso) — 스킵")
            return
        }
        let urls = Self.evalImageURLs(limit: 1)
        guard let url = urls.first, let data = try? Data(contentsOf: url) else {
            print("[MatchEval] EvalAssets 이미지 없음 — 스킵")
            return
        }
        let engine = CompositionMatchEngine()
        #expect(engine.setReference(imageData: data))

        let original = try #require(Self.makeCameraLikePixelBuffer(from: data))
        let mirrored = try #require(Self.makeMirroredPixelBuffer(from: data))

        let baseline = try #require(engine.scoreNow(pixelBuffer: original))
        let corrected = try #require(engine.scoreNow(pixelBuffer: mirrored, orientation: .upMirrored))
        let uncorrected = try #require(engine.scoreNow(pixelBuffer: mirrored))

        print("[MatchEval] mirror d: baseline=\(baseline.rawDistance.f1) corrected=\(corrected.rawDistance.f1) uncorrected=\(uncorrected.rawDistance.f1)")
        #expect(abs(corrected.rawDistance - baseline.rawDistance) < 0.05,
                "미러 보정 후 거리가 원본과 다름: \(corrected.rawDistance) vs \(baseline.rawDistance)")
        #expect(uncorrected.rawDistance >= corrected.rawDistance,
                "보정 없는 미러 거리가 보정보다 작음 — 보정이 무의미해짐")
    }

    // MARK: - 평가: 장면 분리도 리포트 (캘리브레이션 근거)

    /// 같은 장면 쌍(원본 vs 88% 크롭+재인코딩)과 다른 장면 쌍의 feature print 거리 분포를
    /// 전처리 모드별로 출력한다. 분리가 좋을수록(두 분포 간격이 클수록) 점수가 신뢰 가능.
    @Test("구도 일치도 분리도 리포트 (none vs grayscale)")
    func separationReport() async throws {
        guard Self.visionAvailable() else {
            print("[MatchEval] Vision feature print 인프라 불가(espresso) — 스킵")
            return
        }
        let urls = Self.evalImageURLs(limit: 8)
        guard urls.count >= 3 else {
            print("[MatchEval] EvalAssets 이미지 3장 미만 — 스킵")
            return
        }

        var images: [(name: String, original: Data, augmented: Data)] = []
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                  let augmented = Self.augment(data: data) else { continue }
            images.append((url.lastPathComponent, data, augmented))
        }
        guard images.count >= 3 else {
            print("[MatchEval] 증강 가능한 이미지 부족 — 스킵")
            return
        }

        print("=== Composition Match Separation Report (n=\(images.count)) ===")
        for mode in [CompositionMatchPreprocessing.none, .grayscale] {
            let engine = CompositionMatchEngine(preprocessing: mode)

            // intra: 원본 vs (88% 중심 크롭 + JPEG 재인코딩) — "거의 같은 구도" 프록시
            var intra: [Float] = []
            // inter: 서로 다른 장면 쌍
            var inter: [Float] = []

            for (i, item) in images.enumerated() {
                guard engine.setReference(imageData: item.original) else { continue }
                if let r = engine.scoreNow(imageData: item.augmented) {
                    intra.append(r.rawDistance)
                }
                for (j, other) in images.enumerated() where j > i {
                    if let r = engine.scoreNow(imageData: other.original) {
                        inter.append(r.rawDistance)
                    }
                }
            }

            guard !intra.isEmpty, !inter.isEmpty else {
                print("  [\(mode.rawValue)] 거리 계산 실패 — 스킵")
                continue
            }

            let intraStats = Self.stats(intra)
            let interStats = Self.stats(inter)
            // 분리 마진: 다른 장면 최소 거리 − 같은 장면 최대 거리 (클수록 좋음)
            let margin = interStats.min - intraStats.max
            print("""
              [\(mode.rawValue)]
                intra(같은 장면, n=\(intra.count)):  mean=\(intraStats.mean.f1) min=\(intraStats.min.f1) max=\(intraStats.max.f1)
                inter(다른 장면, n=\(inter.count)):  mean=\(interStats.mean.f1) min=\(interStats.min.f1) max=\(interStats.max.f1)
                separation margin = \(margin.f1)  \(margin > 0 ? "✅" : "⚠️ 분포 겹침")
                → 캘리브레이션 제안: distanceFloor≈\(intraStats.max.f1), distanceCeiling≈\(interStats.mean.f1)
            """)

            // 최소한의 sanity: 같은 장면 평균이 다른 장면 평균보다 가까워야 한다.
            #expect(intraStats.mean < interStats.mean, "[\(mode.rawValue)] intra mean ≥ inter mean — feature print가 장면을 분리하지 못함")
        }
    }

    // MARK: - 벤치마크: 스코어링 패스 지연

    /// 카메라 프레임 해상도(1440x1920)의 픽셀버퍼로 스코어링 패스 지연을 측정한다.
    /// 시뮬레이터 수치는 참고용 — 목표(실기기 ≤20ms)는 실기기에서 게이트.
    @Test("스코어링 패스 지연 벤치마크")
    func latencyBenchmark() async throws {
        guard Self.visionAvailable() else {
            print("[MatchBench] Vision feature print 인프라 불가(espresso) — 스킵")
            return
        }
        let urls = Self.evalImageURLs(limit: 2)
        guard urls.count >= 2,
              let refData = try? Data(contentsOf: urls[0]),
              let liveData = try? Data(contentsOf: urls[1]),
              let liveBuffer = Self.makeCameraLikePixelBuffer(from: liveData) else {
            print("[MatchBench] EvalAssets 이미지 부족 — 스킵")
            return
        }

        print("=== Composition Match Latency Benchmark (1440x1920 입력, 30회) ===")
        for mode in [CompositionMatchPreprocessing.none, .grayscale] {
            let engine = CompositionMatchEngine(preprocessing: mode)
            guard engine.setReference(imageData: refData) else { continue }

            // 워밍업(Vision 모델 로드 등 1회 비용 제외)
            _ = engine.scoreNow(pixelBuffer: liveBuffer)

            var latencies: [Double] = []
            for _ in 0..<30 {
                if let r = engine.scoreNow(pixelBuffer: liveBuffer) {
                    latencies.append(r.latencyMs)
                }
            }
            guard !latencies.isEmpty else { continue }
            let sorted = latencies.sorted()
            let p50 = sorted[sorted.count / 2]
            let p95 = sorted[min(Int(Double(sorted.count - 1) * 0.95), sorted.count - 1)]
            print("  [\(mode.rawValue)] p50=\(p50.f1)ms p95=\(p95.f1)ms (n=\(latencies.count))")

            // 환경 무관 sanity 상한 — 실기기 목표(≤20ms)는 별도 QA 게이트.
            #expect(p95 < 500, "[\(mode.rawValue)] 스코어링 패스가 비정상적으로 느림: p95=\(p95)ms")
        }
    }

    // MARK: - Helpers

    private static func stats(_ values: [Float]) -> (mean: Float, min: Float, max: Float) {
        let mean = values.reduce(0, +) / Float(values.count)
        return (mean, values.min() ?? 0, values.max() ?? 0)
    }

    /// 88% 중심 크롭 + JPEG 재인코딩 — "같은 장면을 조금 다르게 찍은" 프록시.
    private static func augment(data: Data) -> Data? {
        guard let image = UIImage(data: data), let cgImage = image.cgImage else { return nil }
        let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
        let cropRect = CGRect(
            x: (w * 0.06).rounded(), y: (h * 0.06).rounded(),
            width: (w * 0.88).rounded(), height: (h * 0.88).rounded()
        )
        guard let cropped = cgImage.cropping(to: cropRect) else { return nil }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
            .jpegData(compressionQuality: 0.7)
    }

    /// 빈 픽셀버퍼 생성 (레퍼런스 미설정 테스트용).
    private static func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        return buffer
    }

    /// 이미지 파일을 카메라 비디오 프레임 해상도(1440x1920 세로)의 BGRA 버퍼로 렌더한다.
    private static func makeCameraLikePixelBuffer(from data: Data) -> CVPixelBuffer? {
        guard let ciImage = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let targetW: CGFloat = 1440, targetH: CGFloat = 1920
        let scaleX = targetW / ciImage.extent.width
        let scaleY = targetH / ciImage.extent.height
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        guard let buffer = makePixelBuffer(width: Int(targetW), height: Int(targetH)) else { return nil }
        CIContext(options: [.useSoftwareRenderer: false]).render(scaled, to: buffer)
        return buffer
    }

    /// makeCameraLikePixelBuffer의 수평 미러 버전 — 전면 카메라(isVideoMirrored) 프레임 프록시.
    private static func makeMirroredPixelBuffer(from data: Data) -> CVPixelBuffer? {
        guard let ciImage = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let targetW: CGFloat = 1440, targetH: CGFloat = 1920
        let scaleX = targetW / ciImage.extent.width
        let scaleY = targetH / ciImage.extent.height
        let scaled = ciImage
            .transformed(by: CGAffineTransform(scaleX: -scaleX, y: scaleY))
            .transformed(by: CGAffineTransform(translationX: targetW, y: 0))
        guard let buffer = makePixelBuffer(width: Int(targetW), height: Int(targetH)) else { return nil }
        CIContext(options: [.useSoftwareRenderer: false]).render(scaled, to: buffer)
        return buffer
    }
}

// MARK: - 출력 포맷

private extension Float {
    var f1: String { String(format: "%.4f", self) }
}
private extension Double {
    var f1: String { String(format: "%.1f", self) }
}
