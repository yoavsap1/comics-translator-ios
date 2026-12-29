import Accelerate
import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import ImageIO

public enum BubbleKind: Int, Codable, CaseIterable, Sendable {
    case speech = 0, narration = 1
    public var label: String { self == .speech ? "Speech" : "Narration" }
}

public enum DetectorError: LocalizedError {
    case unreadableImage, imageTooLarge, pixelBuffer, drawingContext, invalidPrediction, modelMissing
    public var errorDescription: String? {
        switch self {
        case .unreadableImage: return "Could not open this image. Choose a comic page in PNG, JPEG, or another supported image format."
        case .imageTooLarge: return "The image has invalid dimensions."
        case .pixelBuffer: return "Could not allocate the model input image."
        case .drawingContext: return "Could not prepare the image for the model."
        case .invalidPrediction: return "The model returned invalid detection data."
        case .modelMissing: return "BubbleDetector.mlmodelc was not found in the app bundle."
        }
    }
}

/// Independently located lines enclosed by a verified colored fill. Rectangles
/// are in original page coordinates, before any OCR magnification.
struct PaperLettering: Equatable, Sendable {
    let rows: [CGRect]
    let paper: SIMD3<UInt8>
    let lightOnDark: Bool
}

public struct BubbleDetection: Identifiable, Sendable {
    public let id: Int
    public let kind: BubbleKind
    public let confidence: Float
    /// Top-left coordinates, measured in the decoded source image's pixels.
    public let box: CGRect
    /// Cropped source-resolution binary mask, 0 = outside, 255 = inside.
    public let maskBounds: CGRect
    public let mask: Data
    public let overlay: CGImage
    public internal(set) var isFramedCaption = false
    var isOverlayCaption = false
    var paperLettering: PaperLettering?
    var lightLettering: PaperLettering? {
        guard let ink = paperLettering, ink.lightOnDark else { return nil }
        return ink
    }
    public var maskPixelCount: Int { mask.reduce(0) { $0 + ($1 == 0 ? 0 : 1) } }
}

public struct DetectionTiming: Sendable {
    public let preprocessing: Double
    public let inference: Double
    public let postprocessing: Double
    public var total: Double { preprocessing + inference + postprocessing }
}

public struct BubblePageResult: Sendable {
    public let image: CGImage
    public let detections: [BubbleDetection]
    public let timing: DetectionTiming
}

struct LetterboxGeometry {
    let sourceWidth: Int
    let sourceHeight: Int
    let resizedWidth: Int
    let resizedHeight: Int
    let left: Int
    let top: Int
    let size: Int

    init(width: Int, height: Int, size: Int = BubbleModelRunner.imageSize) throws {
        self.size = size
        guard width > 0, height > 0 else { throw DetectorError.imageTooLarge }
        let gain = min(Double(size) / Double(width), Double(size) / Double(height))
        sourceWidth = width; sourceHeight = height
        resizedWidth = max(1, Int((Double(width) * gain).rounded(.toNearestOrEven)))
        resizedHeight = max(1, Int((Double(height) * gain).rounded(.toNearestOrEven)))
        left = Int((Double(size - resizedWidth) / 2 - 0.1).rounded(.toNearestOrEven))
        top = Int((Double(size - resizedHeight) / 2 - 0.1).rounded(.toNearestOrEven))
    }

    func sourceBox(_ box: CGRect) -> CGRect {
        let sx = CGFloat(resizedWidth) / CGFloat(sourceWidth), sy = CGFloat(resizedHeight) / CGFloat(sourceHeight)
        let bounds = CGRect(x: 0, y: 0, width: sourceWidth, height: sourceHeight)
        return CGRect(x: (box.minX - CGFloat(left)) / sx, y: (box.minY - CGFloat(top)) / sy,
                      width: box.width / sx, height: box.height / sy).intersection(bounds)
    }
}

private struct Candidate {
    let kind: BubbleKind
    let confidence: Float
    let box: CGRect
    let coefficients: [Float]
}

public final class BubbleDetectorEngine {
    private let runner: BubbleModelRunner
    public init(compiledModelURL: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        runner = try BubbleModelRunner(compiledModelURL: compiledModelURL, computeUnits: computeUnits)
    }

    /// Normalize EXIF orientation; cap extremely large imports to keep preview and masks within mobile memory.
    public static func decodePage(_ data: Data, maximumDimension: Int = 4096) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw DetectorError.unreadableImage }
        return image
    }

    public func detect(_ image: CGImage, confidence: Float = 0.50, iou: Float = 0.70) throws -> BubblePageResult {
        guard (0...1).contains(confidence), (0...1).contains(iou) else { throw DetectorError.invalidPrediction }
        let start = ProcessInfo.processInfo.systemUptime
        let geometry = try LetterboxGeometry(width: image.width, height: image.height)
        let pixelBuffer = try Self.letterbox(image, geometry)
        let prepared = ProcessInfo.processInfo.systemUptime
        let raw = try runner.predict(pixelBuffer)
        let predicted = ProcessInfo.processInfo.systemUptime
        let detections = try Self.decode(raw, geometry: geometry, confidence: confidence, iou: iou)
        let finished = ProcessInfo.processInfo.systemUptime
        return BubblePageResult(image: image, detections: detections,
                                timing: DetectionTiming(preprocessing: prepared - start, inference: predicted - prepared, postprocessing: finished - predicted))
    }

    static func letterbox(_ image: CGImage, _ g: LetterboxGeometry) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, g.size, g.size, kCVPixelFormatType_32BGRA, attributes, &buffer) == kCVReturnSuccess,
              let buffer else { throw DetectorError.pixelBuffer }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw DetectorError.pixelBuffer }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(data: base, width: g.size, height: g.size, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { throw DetectorError.drawingContext }
        context.setFillColor(red: 114.0/255, green: 114.0/255, blue: 114.0/255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: g.size, height: g.size))
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: g.left, y: g.size - g.top - g.resizedHeight, width: g.resizedWidth, height: g.resizedHeight))
        return buffer
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> Float {
        let intersection = a.intersection(b)
        if intersection.isNull || intersection.isEmpty { return 0 }
        let area = intersection.width * intersection.height
        let union = a.width * a.height + b.width * b.height - area
        return union > 0 ? Float(area / union) : 0
    }

    private static func decode(_ raw: BubbleModelOutput, geometry: LetterboxGeometry, confidence: Float, iou: Float) throws -> [BubbleDetection] {
        let array = raw.detections
        let strides = array.strides.map(\.intValue)
        defer { withExtendedLifetime(array) {} }
        let values = array.dataPointer.assumingMemoryBound(to: Float.self)
        func value(_ channel: Int, _ anchor: Int) -> Float { values[channel * strides[1] + anchor * strides[2]] }
        var candidates: [Candidate] = []
        candidates.reserveCapacity(300)
        for anchor in 0..<8400 {
            let speech = value(4, anchor), narration = value(5, anchor)
            guard speech.isFinite, narration.isFinite else { throw DetectorError.invalidPrediction }
            let kind: BubbleKind = speech >= narration ? .speech : .narration
            let score = max(speech, narration)
            guard score > confidence else { continue }
            let x = value(0, anchor), y = value(1, anchor), w = value(2, anchor), h = value(3, anchor)
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { throw DetectorError.invalidPrediction }
            let coef = (6..<38).map { value($0, anchor) }
            guard coef.allSatisfy(\.isFinite) else { throw DetectorError.invalidPrediction }
            candidates.append(Candidate(kind: kind, confidence: score,
                box: CGRect(x: CGFloat(x-w/2), y: CGFloat(y-h/2), width: CGFloat(w), height: CGFloat(h)), coefficients: coef))
        }
        candidates.sort { $0.confidence > $1.confidence }
        var kept: [Candidate] = []
        for candidate in candidates {
            if !kept.contains(where: { $0.kind == candidate.kind && overlap($0.box, candidate.box) > iou }) {
                kept.append(candidate)
                if kept.count == 300 { break }
            }
        }
        guard !kept.isEmpty else { return [] }

        let proto = raw.prototypes
        let pstrides = proto.strides.map(\.intValue)
        let pvalues = proto.dataPointer.assumingMemoryBound(to: Float.self)
        let count = 32 * 160 * 160
        // Core ML normally provides a contiguous prototype tensor. Borrow its
        // storage for the duration of reconstruction, packing only strided data.
        if pstrides[3] == 1 && pstrides[2] == 160 && pstrides[1] == 160*160 {
            return try withExtendedLifetime(proto) {
                try reconstruct(kept, prototypes: pvalues, geometry: geometry)
            }
        }
        var matrix = [Float](repeating: 0, count: count)
        for channel in 0..<32 { for y in 0..<160 { for x in 0..<160 {
            matrix[(channel*160+y)*160+x] = pvalues[channel*pstrides[1]+y*pstrides[2]+x*pstrides[3]]
        } } }
        return try matrix.withUnsafeBufferPointer {
            try reconstruct(kept, prototypes: $0.baseAddress!, geometry: geometry)
        }
    }

    private static func reconstruct(_ kept: [Candidate], prototypes: UnsafePointer<Float>,
                                    geometry: LetterboxGeometry) throws -> [BubbleDetection] {
        var output: [BubbleDetection] = []
        output.reserveCapacity(kept.count)
        var logits = [Float](repeating: 0, count: 160*160)
        for item in kept {
            let sourceBox = geometry.sourceBox(item.box)
            if sourceBox.isNull || sourceBox.isEmpty { continue }
            // beta = 0, so each call completely overwrites the same scratch space.
            cblas_sgemv(CblasRowMajor, CblasTrans, 32, 160*160, 1, prototypes, 160*160,
                        item.coefficients, 1, 0, &logits, 1)
            guard let cropped = try croppedMask(logits, geometry: geometry, box: sourceBox, kind: item.kind) else { continue }
            output.append(BubbleDetection(id: output.count+1, kind: item.kind, confidence: item.confidence, box: sourceBox,
                                          maskBounds: cropped.0, mask: cropped.1, overlay: cropped.2))
        }
        return output
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var a = a, b = b
        while b != 0 { (a,b) = (b,a % b) }
        return a
    }

    private static func sample(_ values: [Float], width: Int, height: Int, x: Float, y: Float) -> Float {
        let x = max(0, min(Float(width-1), x)), y = max(0, min(Float(height-1), y))
        let x0 = Int(x), y0 = Int(y), x1 = min(x0+1,width-1), y1 = min(y0+1,height-1)
        let dx = x-Float(x0), dy = y-Float(y0)
        return (values[y0*width+x0]*(1-dx)+values[y0*width+x1]*dx)*(1-dy)
             + (values[y1*width+x0]*(1-dx)+values[y1*width+x1]*dx)*dy
    }

    /// Reconstruct one mask at a time and store only the cropped source rectangle, avoiding N×H×W allocations.
    private static func croppedMask(_ logits: [Float], geometry g: LetterboxGeometry, box: CGRect,
                                    kind: BubbleKind) throws -> (CGRect, Data, CGImage)? {
        let pad = (640-g.resizedHeight) | (640-g.resizedWidth)
        let factor = 4 / gcd(4, pad | (pad / 2))
        let dim = 160*factor
        let gain = min(Double(dim)/Double(g.sourceWidth), Double(dim)/Double(g.sourceHeight))
        let contentW = max(1,Int((Double(g.sourceWidth)*gain).rounded(.toNearestOrEven)))
        let contentH = max(1,Int((Double(g.sourceHeight)*gain).rounded(.toNearestOrEven)))
        let left = Int((Double(dim-contentW)/2-0.1).rounded(.toNearestOrEven))
        let top = Int((Double(dim-contentH)/2-0.1).rounded(.toNearestOrEven))
        let x0 = max(0,Int(ceil(box.minX))), y0 = max(0,Int(ceil(box.minY)))
        let x1 = min(g.sourceWidth,Int(ceil(box.maxX))), y1 = min(g.sourceHeight,Int(ceil(box.maxY)))
        let width = x1-x0, height = y1-y0
        guard width > 0, height > 0 else { return nil }
        // Preserve both bilinear resampling steps, including their original
        // coordinate rounding. Only the tile covered by this box and its
        // interpolation neighbors can contribute to the final binary mask.
        func axis(_ range: Range<Int>, _ offset: Int, _ content: Int, _ source: Int) -> [Float] {
            range.map {
                Float(offset) + max(0, min(Float(content-1), (Float($0)+0.5)*Float(content)/Float(source)-0.5))
            }
        }
        let xs = axis(x0..<x1, left, contentW, g.sourceWidth)
        let ys = axis(y0..<y1, top, contentH, g.sourceHeight)
        let startX = factor == 1 ? 0 : Int(xs[0])
        let startY = factor == 1 ? 0 : Int(ys[0])
        let tileW = factor == 1 ? dim : min(dim, Int(xs[width-1])+2) - startX
        let tileH = factor == 1 ? dim : min(dim, Int(ys[height-1])+2) - startY
        var tile = logits
        if factor > 1 {
            tile = [Float](repeating: 0, count: tileW*tileH)
            for y in 0..<tileH {
                let sy = (Float(y+startY)+0.5)/Float(factor)-0.5
                for x in 0..<tileW {
                    let sx = (Float(x+startX)+0.5)/Float(factor)-0.5
                    tile[y*tileW+x] = sample(logits, width:160, height:160, x:sx, y:sy)
                }
            }
        }
        var mask = [UInt8](repeating: 0, count: width*height)
        var any = false
        for y in 0..<height {
            let sy = ys[y] - Float(startY)
            for x in 0..<width {
                let sx = xs[x] - Float(startX)
                if sample(tile, width:tileW, height:tileH, x:sx, y:sy) > 0 {
                    mask[y*width+x] = 255
                    any = true
                }
            }
        }
        guard any else {return nil}
        return (CGRect(x:x0,y:y0,width:width,height:height),Data(mask),try makeOverlay(mask,width:width,height:height,kind:kind))
    }

    static func makeOverlay(_ mask:[UInt8],width:Int,height:Int,kind:BubbleKind) throws -> CGImage {
        var overlay = [UInt8](repeating: 0, count: width*height*4)
        let color: (UInt8,UInt8,UInt8) = kind == .speech ? (35,218,151) : (65,151,255)
        let alpha: UInt8 = 94
        for index in mask.indices where mask[index] != 0 {
            overlay[index*4] = UInt8(Int(color.0)*Int(alpha)/255)
            overlay[index*4+1] = UInt8(Int(color.1)*Int(alpha)/255)
            overlay[index*4+2] = UInt8(Int(color.2)*Int(alpha)/255)
            overlay[index*4+3] = alpha
        }
        guard let provider = CGDataProvider(data: Data(overlay) as CFData),
              let image = CGImage(width:width,height:height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:width*4,
                                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                                  provider:provider,decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { throw DetectorError.drawingContext }
        return image
    }
}
