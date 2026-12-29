import CoreGraphics
import CoreML
import Foundation

struct ReaderPanel: Equatable, Sendable {
    /// Fractions of the displayed page, measured from its top left.
    let bounds: CGRect
    let confidence: Float

    func crop(in image: CGImage) -> CGRect {
        let page = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let rect = bounds.applying(CGAffineTransform(scaleX: page.width, y: page.height))
        // Leave a little space around the frame, including strokes along its edge.
        let extra = min(page.width, page.height) * 0.009
        return rect.insetBy(dx: -extra, dy: -extra).integral.intersection(page)
    }

    /// Split at full-width gutters first. Within each band, a tall panel can
    /// force whole columns to be read together. RTL only reverses horizontal order.
    static func ordered(_ panels: [Self], rightToLeft: Bool) -> [Self] {
        guard panels.count > 1 else { return panels }
        func horizontal(_ p: Self) -> CGFloat { rightToLeft ? -p.bounds.maxX : p.bounds.minX }
        for rows in [true, false] {
            func start(_ p: Self) -> CGFloat { rows ? p.bounds.minY : horizontal(p) }
            let sorted = panels.sorted { start($0) < start($1) }
            var groups: [[Self]] = []
            var end = -CGFloat.infinity
            for panel in sorted {
                let first = start(panel)
                if first >= end + 0.002 { groups.append([]) }
                groups[groups.count - 1].append(panel)
                end = max(end, first + (rows ? panel.bounds.height : panel.bounds.width))
            }
            if groups.count > 1 {
                return groups.flatMap { ordered($0, rightToLeft: rightToLeft) }
            }
        }
        // Insets or overlapping borders can leave no clean gutter. Group by
        // similar top edges without letting a tall panel bridge multiple rows.
        var bands: [[Self]] = []
        for panel in panels.sorted(by: { $0.bounds.minY < $1.bounds.minY }) {
            let b = panel.bounds
            if let row = bands.firstIndex(where: { band in
                band.allSatisfy { abs($0.bounds.minY - b.minY) <= 0.2 * min($0.bounds.height, b.height) }
            }) {
                bands[row].append(panel)
            } else { bands.append([panel]) }
        }
        return bands.flatMap { $0.sorted { horizontal($0) < horizontal($1) } }
    }
}

/// Reader-only YOLO11s head. The Core ML export emits xywh and the single
/// panel score. Mask prototypes are unnecessary for rectangular zoom windows.
final class PanelDetector {
    private let model: MLModel

    init(url: URL, computeUnits: MLComputeUnits = .all) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: config)
    }

    func detect(_ image: CGImage) throws -> [ReaderPanel] {
        let g = try LetterboxGeometry(width: image.width, height: image.height, size: 960)
        let buffer = try BubbleDetectorEngine.letterbox(image, g)
        let input = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: buffer)])
        let result = try model.prediction(from: input)
        guard let data = result.featureValue(for: "panels")?.multiArrayValue,
              data.shape.map(\.intValue) == [1, 5, 18900], data.dataType == .float32 else {
            throw DetectorError.invalidPrediction
        }
        let candidates = data.withUnsafeBufferPointer(ofType: Float.self) { values -> [ReaderPanel] in
            let stride = data.strides.map(\.intValue)
            var boxes = [ReaderPanel]()
            for anchor in 0..<18900 {
                func value(_ channel: Int) -> Float { values[channel * stride[1] + anchor * stride[2]] }
                let score = value(4)
                guard score > 0.25, score.isFinite else { continue }
                let x = value(0), y = value(1), w = value(2), h = value(3)
                guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { continue }
                let rect = CGRect(x: CGFloat(x-w/2), y: CGFloat(y-h/2), width: CGFloat(w), height: CGFloat(h))
                boxes.append(ReaderPanel(bounds: rect, confidence: score))
            }
            return boxes
        }
        var kept = [ReaderPanel]()
        for box in candidates.sorted(by: { $0.confidence > $1.confidence }) {
            guard !kept.contains(where: { BubbleDetectorEngine.overlap($0.bounds, box.bounds) > 0.70 }) else { continue }
            kept.append(box)
            if kept.count >= 300 { break }
        }
        let scale = CGAffineTransform(scaleX: 1 / CGFloat(image.width), y: 1 / CGFloat(image.height))
        return kept.compactMap { panel in
            let visible = g.sourceBox(panel.bounds)
            guard !visible.isNull, visible.width >= 2, visible.height >= 2 else { return nil }
            return ReaderPanel(bounds: visible.applying(scale), confidence: panel.confidence)
        }
    }
}
