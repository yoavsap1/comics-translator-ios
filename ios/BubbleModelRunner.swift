import CoreML
import CoreVideo
import Foundation

/// Raw YOLO11n segmentation tensors; coordinates are in the 640 × 640 input image.
/// Consumers must perform class-aware NMS, undo the letterbox and reconstruct masks.
public struct BubbleModelOutput {
    public let detections: MLMultiArray // [1, 38, 8400]: xywh, 2 scores, 32 mask coefficients
    public let prototypes: MLMultiArray // [1, 32, 160, 160]
}

public enum BubbleModelError: Error {
    case incorrectInputSize(width: Int, height: Int)
    case unexpectedOutput
}

/// Offline Core ML inference. Construct once and reuse it for consecutive comic pages.
public final class BubbleModelRunner {
    public static let imageSize = 640
    private let model: MLModel

    /// Xcode compiles an included BubbleDetector.mlpackage to BubbleDetector.mlmodelc.
    public init(compiledModelURL: URL, computeUnits: MLComputeUnits = .cpuAndNeuralEngine) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        model = try MLModel(contentsOf: compiledModelURL, configuration: configuration)
    }

    /// Accept an already letterboxed, orientation-normalized 640 × 640 RGB/BGRA image.
    public func predict(_ image: CVPixelBuffer) throws -> BubbleModelOutput {
        let width = CVPixelBufferGetWidth(image)
        let height = CVPixelBufferGetHeight(image)
        guard width == Self.imageSize, height == Self.imageSize else {
            throw BubbleModelError.incorrectInputSize(width: width, height: height)
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: image)])
        let result = try model.prediction(from: features)
        let arrays = result.featureNames.compactMap { result.featureValue(for: $0)?.multiArrayValue }
        guard let detections = arrays.first(where: { $0.shape.map(\.intValue) == [1, 38, 8400] }),
              let prototypes = arrays.first(where: { $0.shape.map(\.intValue) == [1, 32, 160, 160] }),
              detections.dataType == .float32, prototypes.dataType == .float32 else {
            throw BubbleModelError.unexpectedOutput
        }
        return BubbleModelOutput(detections: detections, prototypes: prototypes)
    }
}
