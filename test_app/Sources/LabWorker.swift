import CoreGraphics
import CoreML
import Foundation
import NaturalLanguage

enum ComputeMode: String, CaseIterable, Identifiable, Sendable {
    case neural = "CPU + Neural Engine"
    case cpu = "CPU only"
    case automatic = "Automatic"
    var id: String { rawValue }
    var units: MLComputeUnits {
        switch self {
        case .neural: return .cpuAndNeuralEngine
        case .cpu: return .cpuOnly
        case .automatic: return .all
        }
    }
}

struct LabResult: Sendable {
    let input: Data
    let refine: Bool
    let snapshot: OCRSnapshot
    let reusedCount: Int
    let page: BubblePageResult
    let ocr: OCRPage
    let removal: TextRemovalPage?
    let removalError: String?
    let modelLoad: Double
    let decode: Double
    let mode: ComputeMode
    let confidence: Float
    let refinement: String
    var total: Double { decode + page.timing.total + ocr.seconds }
}

actor LabWorker {
    // Each reader owns its own worker. Use earlier dialogue only for ambiguous pages.
    private var previousLanguage: String?

    private func inferLanguage(_ page: OCRPage) -> OCRPage {
        let text = page.bubbles.flatMap(\.lines).map(\.text).joined(separator: " ").lowercased()
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let best = recognizer.languageHypotheses(withMaximum: 1).first
        let detected = best?.key.rawValue
        let confident = (best?.value ?? 0) >= 0.65 && text.filter(\.isLetter).count >= 8
        if confident { previousLanguage = detected }
        let language = previousLanguage ?? detected ?? "und"
        return OCRPage(bubbles: page.bubbles, seconds: page.seconds, language: language, mode: page.mode)
    }

    private var engine: BubbleDetectorEngine?
    private var currentMode: ComputeMode?
    private let recognizer = BubbleOCREngine()
    private let cleaner = BubbleTextRemovalEngine()
    private lazy var typesetter = BubbleTypesetEngine()
    func typeset(_ result: LabResult, translation: BubbleTranslationBatch) throws -> BubbleTypesetPage {
        guard let clean = result.removal else { throw TextRemovalError.raster }
        return try typesetter.render(result.page, ocr: result.ocr, cleaned: clean, translation: translation)
    }
    func readFile(_ url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        return try Data(contentsOf: url)
    }

    func prepareBookPage(_ url: URL, mode: ComputeMode, confidence: Float, refine: Bool, ocrMode: OCRMode) async throws -> LabResult {
        try Task.checkCancellation()
        return try await process(data: readFile(url), mode: mode, confidence: confidence,
                                 refine: refine, ocrMode: ocrMode, language: "auto", previous: nil)
    }

    func process(
        data: Data, mode: ComputeMode, confidence: Float, refine: Bool, ocrMode: OCRMode, language: String,
        previous: LabResult?
    ) async throws -> LabResult {
        let started = ProcessInfo.processInfo.systemUptime
        // A deliberate repeat with unchanged settings is a fresh measurement.
        // Never reuse a result across images, OCR settings, or compute modes.
        let prior = previous.flatMap { last -> LabResult? in
            guard last.mode == mode, last.ocr.language == language, last.ocr.mode == ocrMode,
                last.confidence != confidence || last.refine != refine, last.input == data
            else { return nil }
            return last
        }
        let image = try prior?.page.image ?? BubbleDetectorEngine.decodePage(data)
        let decoded = ProcessInfo.processInfo.systemUptime
        var load = 0.0
        if engine == nil || mode != currentMode {
            guard let url = Bundle.main.url(forResource: "BubbleDetector", withExtension: "mlmodelc") else {
                throw DetectorError.modelMissing
            }
            let before = ProcessInfo.processInfo.systemUptime
            engine = nil
            engine = try BubbleDetectorEngine(compiledModelURL: url, computeUnits: mode.units)
            currentMode = mode
            load = ProcessInfo.processInfo.systemUptime - before
        }
        guard let engine else { throw DetectorError.modelMissing }
        try Task.checkCancellation()
        let raw = try engine.detect(image, confidence: confidence)
        var result: BubblePageResult
        let refinement: String
        if refine {
            let (page, stats) = try BubbleMaskRefiner.refine(raw)
            result = try DarkBalloonRefiner.refine(CaptionFrameRefiner.refine(page))
            let count = result.detections.filter(\.isFramedCaption).count
            let light = result.detections.filter { $0.lightLettering != nil }.count
            let tinted = result.detections.filter { $0.paperLettering?.lightOnDark == false }.count
            refinement = stats.summary + (count > 0 ? " · \(count) framed captions" : "")
                + (light > 0 ? " · \(light) light-on-dark" : "")
                + (tinted > 0 ? " · \(tinted) dark-on-tint" : "")
        } else {
            result = raw
            refinement = "Bubble and caption refinement off"
        }
        print("BubbleLab detection: \(raw.detections.count) raw · \(refinement)")
        try Task.checkCancellation()
        let (readings, reused) = await recognizer.recognizeChanges(
            result, language: language, mode: ocrMode, previous: prior?.snapshot)
        try Task.checkCancellation()
        let ocr = language == "auto" ? inferLanguage(readings) : readings
        // Cleanup may extend a speech mask, so retain the exact pre-cleanup OCR inputs.
        let snapshot = OCRSnapshot(page: result, ocr: ocr)
        result = try cleaner.fitMaskToInk(result, ocr: ocr)
        // Aggregate diagnostic only; no comic text or source pixels in the debug console.
        print(
            "BubbleLab OCR: \(ocr.recognizedCount)/\(result.detections.count) bubbles, \(reused) reused, \(ocr.lineCount) lines, \(ocr.reviewCount) flagged, \(ocr.bubbles.filter { $0.error != nil }.count) errors, \(Int(ocr.seconds*1000)) ms"
        )
        var removal: TextRemovalPage?
        var removalError: String?
        if ocrMode != .off {
            do {
                let cleaned = try cleaner.remove(result, ocr: ocr)
                removal = cleaned
                print(
                    "BubbleLab removal: \(cleaned.cleanedCount)/\(cleaned.bubbles.count) cleared, \(cleaned.reviewCount) review/skipped, \(cleaned.localPaintCount) local repaints, \(cleaned.recoveredComponents) recovered components, \(cleaned.interiorRecoveredComponents) enclosed ink groups, \(cleaned.changedPixels) changed pixels, \(Int(cleaned.seconds*1000)) ms"
                )
            } catch {
                removalError = error.localizedDescription
            }
        }
        return LabResult(
            input: data, refine: refine, snapshot: snapshot, reusedCount: reused, page: result, ocr: ocr,
            removal: removal, removalError: removalError, modelLoad: load, decode: decoded - started, mode: mode,
            confidence: confidence, refinement: refinement)
    }
}
