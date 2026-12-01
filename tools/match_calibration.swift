// macOS 캘리브레이션 하니스 — CompositionMatchEngine과 동일한 Vision feature print(rev2) 파이프라인.
// 시뮬레이터 espresso 불가 환경 우회용. 거리 스케일은 iOS와 동일 모델이므로 캘리브레이션에 사용 가능.
// usage: match_calibration <referencesDir>

import Foundation
import CoreImage
import ImageIO
import Vision
import UniformTypeIdentifiers

let ciContext = CIContext(options: [.useSoftwareRenderer: false])

func makePixelBuffer(from ciImage: CIImage) -> CVPixelBuffer? {
    let w = Int(ciImage.extent.width.rounded(.down)), h = Int(ciImage.extent.height.rounded(.down))
    guard w >= 1, h >= 1 else { return nil }
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer)
    guard let buffer else { return nil }
    ciContext.render(ciImage, to: buffer)
    return buffer
}

func preprocessGrayscale(_ image: CIImage, maxDim: CGFloat = 360) -> CIImage {
    let scale = min(1.0, maxDim / max(image.extent.width, image.extent.height))
    var p = image
        .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.0])
    p = p.transformed(by: CGAffineTransform(translationX: -p.extent.origin.x, y: -p.extent.origin.y))
    return p
}

func featurePrint(data: Data, grayscale: Bool) -> VNFeaturePrintObservation? {
    guard var ciImage = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
    if grayscale { ciImage = preprocessGrayscale(ciImage) }
    guard let buffer = makePixelBuffer(from: ciImage) else { return nil }
    let handler = VNImageRequestHandler(cvPixelBuffer: buffer, options: [:])
    let request = VNGenerateImageFeaturePrintRequest()
    request.revision = VNGenerateImageFeaturePrintRequestRevision2
    request.imageCropAndScaleOption = .scaleFill
    do {
        try handler.perform([request])
        return request.results?.first as? VNFeaturePrintObservation
    } catch {
        FileHandle.standardError.write("feature print 실패: \(error)\n".data(using: .utf8)!)
        return nil
    }
}

/// 88% 중심 크롭 + JPEG 재인코딩 (테스트 하니스와 동일한 intra 프록시)
func augment(data: Data) -> Data? {
    guard let src = CGImageSourceCreateWithData(data as CFData, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let w = CGFloat(cg.width), h = CGFloat(cg.height)
    let rect = CGRect(x: (w*0.06).rounded(), y: (h*0.06).rounded(), width: (w*0.88).rounded(), height: (h*0.88).rounded())
    guard let cropped = cg.cropping(to: rect) else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, cropped, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return out as Data
}

func distance(_ a: VNFeaturePrintObservation, _ b: VNFeaturePrintObservation) -> Float? {
    var d: Float = 0
    do { try a.computeDistance(&d, to: b); return d } catch { return nil }
}

func stats(_ v: [Float]) -> (mean: Float, min: Float, max: Float) {
    (v.reduce(0,+)/Float(v.count), v.min() ?? 0, v.max() ?? 0)
}
func fmt(_ f: Float) -> String { String(format: "%.4f", f) }

// MARK: - main

let args = CommandLine.arguments
guard args.count >= 2 else { print("usage: match_calibration <referencesDir>"); exit(1) }
let dir = URL(fileURLWithPath: args[1])
let exts: Set<String> = ["jpg","jpeg","png","heic"]
let urls = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
    .filter { exts.contains($0.pathExtension.lowercased()) }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }

guard urls.count >= 3 else { print("이미지 부족: \(urls.count)장"); exit(1) }
print("이미지 \(urls.count)장 로드")

for grayscale in [false, true] {
    let mode = grayscale ? "grayscale" : "none"
    var prints: [(name: String, original: VNFeaturePrintObservation, augmented: VNFeaturePrintObservation)] = []
    var latencies: [Double] = []

    for url in urls {
        guard let data = try? Data(contentsOf: url),
              let augData = augment(data: data) else { continue }
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let fp = featurePrint(data: data, grayscale: grayscale) else { continue }
        latencies.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        guard let fpAug = featurePrint(data: augData, grayscale: grayscale) else { continue }
        prints.append((url.lastPathComponent, fp, fpAug))
    }

    var intra: [Float] = []
    var inter: [Float] = []
    for (i, p) in prints.enumerated() {
        if let d = distance(p.original, p.augmented) { intra.append(d) }
        for (j, q) in prints.enumerated() where j > i {
            if let d = distance(p.original, q.original) { inter.append(d) }
        }
    }
    guard !intra.isEmpty, !inter.isEmpty else { print("[\(mode)] 계산 실패"); continue }

    let iS = stats(intra), eS = stats(inter)
    let sortedLat = latencies.sorted()
    let p50 = sortedLat[sortedLat.count/2]
    print("""
    [\(mode)] (n=\(prints.count), intra=\(intra.count), inter=\(inter.count))
      intra: mean=\(fmt(iS.mean)) min=\(fmt(iS.min)) max=\(fmt(iS.max))
      inter: mean=\(fmt(eS.mean)) min=\(fmt(eS.min)) max=\(fmt(eS.max))
      margin(inter.min - intra.max) = \(fmt(eS.min - iS.max))
      feature print 생성 p50=\(String(format: "%.1f", p50))ms (macOS 참고용)
      → 제안: distanceFloor≈\(fmt(iS.max)), distanceCeiling≈\(fmt(eS.mean))
    """)
    // inter 거리 분포 상세 (상/하위 5개)
    let sortedInter = inter.sorted()
    print("      inter 하위5: \(sortedInter.prefix(5).map(fmt).joined(separator: ", "))")
    print("      inter 상위5: \(sortedInter.suffix(5).map(fmt).joined(separator: ", "))")
}
