// DeepLabV3 변환본 벤치마크 — macOS 네이티브 (시뮬레이터 불요).
//
// 각 모델에 대해 측정:
//   - 추론 지연 p50/p95 (워밍업 3회 후 30회, 513×513 입력)
//   - 모델 크기 (소스 파일/패키지)
//   - 로드+첫 추론의 phys_footprint 증가 (피크 메모리 근사)
//   - person(15) 마스크 IoU vs 베이스라인 모델 (EvalAssets 이미지별)
//   - dominant 클래스 일치율 vs 베이스라인
//
// 사용:
//   swiftc -O tools/seg_benchmark.swift -o /tmp/seg_benchmark
//   /tmp/seg_benchmark DeepLabV3.mlmodel tools/out/DeepLabV3_fp16.mlpackage ... -- EvalAssets/references
//   (첫 번째 모델이 베이스라인. "--" 뒤는 이미지 디렉터리.)

import Foundation
import CoreML
import CoreImage
import AppKit

let GRID = 513
let PERSON_CLASS: Int32 = 15
let LATENCY_RUNS = 30

// MARK: - 유틸

func physFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return 0 }
    return Double(info.phys_footprint) / 1024 / 1024
}

func fileSizeMB(_ url: URL) -> Double {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
    if isDir.boolValue {
        let files = (try? fm.subpathsOfDirectory(atPath: url.path)) ?? []
        let total = files.reduce(Int64(0)) { acc, sub in
            let p = url.appendingPathComponent(sub).path
            let attrs = try? fm.attributesOfItem(atPath: p)
            return acc + ((attrs?[.size] as? Int64) ?? 0)
        }
        return Double(total) / 1024 / 1024
    }
    let attrs = try? fm.attributesOfItem(atPath: url.path)
    return Double((attrs?[.size] as? Int64) ?? 0) / 1024 / 1024
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = Int((Double(sorted.count - 1) * p).rounded())
    return sorted[min(max(idx, 0), sorted.count - 1)]
}

/// 이미지 파일 → 513×513 BGRA 픽셀버퍼 (DeepLabV3Service.resize와 동일하게 scaleFill).
func makeInputBuffer(from url: URL, context: CIContext) -> CVPixelBuffer? {
    guard let ciImage = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
    let scaleX = CGFloat(GRID) / ciImage.extent.width
    let scaleY = CGFloat(GRID) / ciImage.extent.height
    var scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
    scaled = scaled.transformed(by: CGAffineTransform(translationX: -scaled.extent.origin.x,
                                                      y: -scaled.extent.origin.y))
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, GRID, GRID, kCVPixelFormatType_32BGRA, nil, &buffer)
    guard let out = buffer else { return nil }
    context.render(scaled, to: out)
    return out
}

/// 모델 로드 (.mlmodel / .mlpackage 는 컴파일, .mlmodelc 는 직접).
func loadModel(_ url: URL) throws -> MLModel {
    let config = MLModelConfiguration()
    config.computeUnits = .all
    if url.pathExtension == "mlmodelc" {
        return try MLModel(contentsOf: url, configuration: config)
    }
    let compiled = try MLModel.compileModel(at: url)
    return try MLModel(contentsOf: compiled, configuration: config)
}

func predictClasses(_ model: MLModel, _ buffer: CVPixelBuffer) -> MLMultiArray? {
    guard let input = try? MLDictionaryFeatureProvider(
        dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)]
    ) else { return nil }
    guard let output = try? model.prediction(from: input) else { return nil }
    return output.featureValue(for: "semanticPredictions")?.multiArrayValue
}

/// MLMultiArray → [Int32] (GRID*GRID). shape 끝 2차원이 [513,513]인지 검증.
func classGrid(_ array: MLMultiArray) -> [Int32]? {
    let dims = array.shape.suffix(2).map(\.intValue)
    guard dims == [GRID, GRID] else {
        print("  ⚠️ shape mismatch: \(array.shape)")
        return nil
    }
    let count = GRID * GRID
    var grid = [Int32](repeating: 0, count: count)
    for i in 0..<count { grid[i] = array[i].int32Value }
    return grid
}

func personIoU(_ a: [Int32], _ b: [Int32]) -> Double? {
    var inter = 0, union = 0
    for i in 0..<a.count {
        let pa = a[i] == PERSON_CLASS, pb = b[i] == PERSON_CLASS
        if pa && pb { inter += 1 }
        if pa || pb { union += 1 }
    }
    guard union > 0 else { return nil }   // 양쪽 다 사람 없음 — IoU 정의 불가
    return Double(inter) / Double(union)
}

func dominantClass(_ grid: [Int32]) -> Int32 {
    var counts = [Int32: Int]()
    for c in grid where c != 0 { counts[c, default: 0] += 1 }
    return counts.max(by: { $0.value < $1.value })?.key ?? 0
}

// MARK: - 메인

let args = Array(CommandLine.arguments.dropFirst())
guard let sep = args.firstIndex(of: "--"), sep >= 1, args.count > sep + 1 else {
    print("사용법: seg_benchmark <베이스라인모델> [비교모델...] -- <이미지디렉터리>")
    exit(1)
}
let modelPaths = args[..<sep].map { URL(fileURLWithPath: $0) }
let imageDir = URL(fileURLWithPath: args[sep + 1])

let imageURLs = ((try? FileManager.default.contentsOfDirectory(at: imageDir, includingPropertiesForKeys: nil)) ?? [])
    .filter { ["jpg", "jpeg", "png", "heic"].contains($0.pathExtension.lowercased()) }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
guard !imageURLs.isEmpty else { print("이미지 없음: \(imageDir.path)"); exit(1) }

let ciContext = CIContext(options: [.useSoftwareRenderer: false])
let buffers = imageURLs.compactMap { makeInputBuffer(from: $0, context: ciContext) }
print("이미지 \(buffers.count)장, 모델 \(modelPaths.count)개\n")

var baselineGrids: [[Int32]] = []

for (mi, url) in modelPaths.enumerated() {
    let name = url.lastPathComponent
    let srcSize = fileSizeMB(url)
    let memBefore = physFootprintMB()

    let model: MLModel
    do { model = try loadModel(url) } catch {
        print("[\(name)] 로드 실패: \(error.localizedDescription)"); continue
    }

    // 워밍업 + 첫 추론 메모리
    guard let first = buffers.first else { exit(1) }
    for _ in 0..<3 { _ = predictClasses(model, first) }
    let memAfter = physFootprintMB()

    // 지연
    var latencies: [Double] = []
    for i in 0..<LATENCY_RUNS {
        let buf = buffers[i % buffers.count]
        let t0 = CFAbsoluteTimeGetCurrent()
        _ = predictClasses(model, buf)
        latencies.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
    }
    let sorted = latencies.sorted()

    // 품질: 이미지별 클래스 그리드
    var grids: [[Int32]] = []
    for buf in buffers {
        guard let arr = predictClasses(model, buf), let grid = classGrid(arr) else {
            grids.append([]); continue
        }
        grids.append(grid)
    }

    print("[\(name)]")
    print(String(format: "  크기 %.1fMB | 로드+추론 메모리 +%.0fMB | 지연 p50 %.1fms p95 %.1fms (n=%d)",
                 srcSize, memAfter - memBefore, percentile(sorted, 0.5), percentile(sorted, 0.95), sorted.count))

    if mi == 0 {
        baselineGrids = grids
        print("  (베이스라인)")
    } else {
        var ious: [Double] = []
        var domAgree = 0, domTotal = 0
        for (gi, grid) in grids.enumerated() where !grid.isEmpty && !baselineGrids[gi].isEmpty {
            if let iou = personIoU(grid, baselineGrids[gi]) { ious.append(iou) }
            domTotal += 1
            if dominantClass(grid) == dominantClass(baselineGrids[gi]) { domAgree += 1 }
        }
        let meanIoU = ious.isEmpty ? 0 : ious.reduce(0, +) / Double(ious.count)
        print(String(format: "  vs 베이스라인: person IoU 평균 %.3f (n=%d) | dominant 일치 %d/%d",
                     meanIoU, ious.count, domAgree, domTotal))
    }
    print("")
}
