import Foundation
import Translation

/// One whole OCR bubble, detached from the image but retaining its page-relative coordinates.
public struct BubbleTranslationInput: Identifiable, Codable, Sendable {
    public var id: Int { bubbleID }
    public let bubbleID: Int
    public let sourceBox: CGRect
    public let originalOCR: String
    public let sourceText: String
    public let needsOCRReview: Bool
}

public struct BubbleTranslationOutput: Identifiable, Codable, Sendable {
    public var id: Int { input.bubbleID }
    public let input: BubbleTranslationInput
    public let translatedText: String
}

public enum BubbleTranslationError: LocalizedError {
    case duplicateInput, unknownResponse, mismatchedSource, duplicateResponse, emptyResponse, missingResponses
    public var errorDescription: String? {
        switch self {
        case .duplicateInput: return "The OCR page contains duplicate bubble IDs."
        case .unknownResponse: return "A translation was returned for an unknown bubble."
        case .mismatchedSource: return "A translation response did not match the original bubble text."
        case .duplicateResponse: return "The same bubble was translated twice."
        case .emptyResponse: return "The translation engine returned empty text."
        case .missingResponses: return "Some bubbles did not receive a translation."
        }
    }
}

/// Pure data mapping, independently testable without downloading a language model.
/// Keeps partial responses as evidence, but never counts an incomplete batch as finished.
public struct BubbleTranslationBatch: Codable, Sendable {
    public let sourceLanguage: String
    public let targetLanguage: String
    public let inputs: [BubbleTranslationInput]
    public let skippedIDs: [Int]
    public private(set) var outputs: [Int: BubbleTranslationOutput] = [:]

    public init(ocr: OCRPage, targetLanguage: String) throws {
        sourceLanguage = ocr.language
        self.targetLanguage = targetLanguage
        var seen = Set<Int>()
        var inputs: [BubbleTranslationInput] = []
        var skipped: [Int] = []
        for bubble in ocr.bubbles {
            guard seen.insert(bubble.id).inserted else { throw BubbleTranslationError.duplicateInput }
            // Printed line wraps are not sentence boundaries. Preserve punctuation and keep
            // the unmodified OCR string separately; do not perform guessed spelling repairs.
            let original = bubble.text
            let text = original.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard bubble.error == nil, !text.isEmpty else { skipped.append(bubble.id); continue }
            inputs.append(BubbleTranslationInput(bubbleID:bubble.id, sourceBox:bubble.cropBox,
                                                 originalOCR:original, sourceText:text, needsOCRReview:bubble.needsReview))
        }
        self.inputs = inputs
        self.skippedIDs = skipped
    }

    public var complete: Bool { outputs.count == inputs.count }

    public mutating func accept(identifier: String?, sourceText: String, translatedText: String) throws {
        guard let identifier, let input = inputs.first(where: { String($0.id) == identifier }) else {
            throw BubbleTranslationError.unknownResponse
        }
        // The client identifier is authoritative; the returned source is an extra safety check.
        guard sourceText == input.sourceText else { throw BubbleTranslationError.mismatchedSource }
        guard outputs[input.id] == nil else { throw BubbleTranslationError.duplicateResponse }
        guard !translatedText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {
            throw BubbleTranslationError.emptyResponse
        }
        outputs[input.id] = BubbleTranslationOutput(input:input, translatedText:translatedText)
    }

    public func validateComplete() throws {
        guard complete else { throw BubbleTranslationError.missingResponses }
    }
}

/// Independent inactivity deadline and attempt identity. A stalled framework call cannot
/// keep the UI permanently busy, and a late response cannot mutate a newer attempt.
public struct TranslationAttempt: Sendable {
    public let id: UUID
    public let startedAt: Double
    public let mayDownload: Bool
    public private(set) var lastProgressAt: Double
    public private(set) var hasResponse = false

    public init(now:Double, mayDownload:Bool, id:UUID = UUID()) {
        self.id = id
        self.startedAt = now
        self.lastProgressAt = now
        self.mayDownload = mayDownload
    }

    public mutating func receivedResponse(now:Double) {
        lastProgressAt = now
        hasResponse = true
    }

    /// Allow additional time for Apple's first-time download/consent, but never wait forever.
    public var inactivityLimit: Double { mayDownload && !hasResponse ? 180 : 30 }
    public func hasExpired(now:Double) -> Bool { now-lastProgressAt >= inactivityLimit }
    public func isCurrent(_ other:UUID?) -> Bool { other == id }
}

public enum BubbleTranslationStrategy: String, Sendable {
    case system, traditional, highFidelity
    public var label: String {
        switch self {
        case .system: return "Apple Translation"
        case .traditional: return "Traditional model"
        case .highFidelity: return "High-fidelity model"
        }
    }
}

@available(iOS 18.0, macOS 15.0, *)
public struct BubbleTranslationTarget: Identifiable, Equatable, Sendable {
    public let identifier: String
    public let name: String
    public let installed: Bool
    public let strategy: BubbleTranslationStrategy
    public var id: String { identifier }
    public var language: Locale.Language { Locale.Language(identifier: identifier) }
}

@available(iOS 18.0, macOS 15.0, *)
public enum BubbleTranslationEngine {
    private static func availability(_ strategy:BubbleTranslationStrategy) -> LanguageAvailability {
        if #available(iOS 26.4, macOS 26.4, *) {
            switch strategy {
            case .traditional: return LanguageAvailability(preferredStrategy:.lowLatency)
            case .highFidelity: return LanguageAvailability(preferredStrategy:.highFidelity)
            case .system: break
            }
        }
        return LanguageAvailability()
    }

    /// Prefer an installed traditional model, then an installed high-fidelity one.
    /// Only prompt for a pack when neither supported route is installed.
    public static func prefer(_ candidate:BubbleTranslationTarget, over existing:BubbleTranslationTarget) -> Bool {
        if candidate.installed != existing.installed { return candidate.installed }
        return candidate.strategy == .traditional && existing.strategy != .traditional
    }

    @MainActor public static func targets(source identifier: String) async -> [BubbleTranslationTarget] {
        let source = Locale.Language(identifier:identifier)
        let strategies: [BubbleTranslationStrategy]
        if #available(iOS 26.4, macOS 26.4, *) { strategies = [.traditional,.highFidelity] }
        else { strategies = [.system] }
        var choices: [String:BubbleTranslationTarget] = [:]
        for strategy in strategies {
            let availability = availability(strategy)
            let candidates = await availability.supportedLanguages
            var seen = Set<String>()
            for candidate in candidates {
                if Task.isCancelled { return [] }
                let code = candidate.minimalIdentifier
                guard candidate.languageCode != source.languageCode || candidate.script != source.script,
                      seen.insert(code).inserted else { continue }
                // No later strategy can outrank an installed low-latency model.
                if let best=choices[code], best.installed && best.strategy == .traditional { continue }
                let status = await availability.status(from:source,to:candidate)
                switch status {
                case .installed, .supported:
                    let name = Locale.current.localizedString(forIdentifier:code) ?? code
                    let target = BubbleTranslationTarget(identifier:code,name:name,installed:status == .installed,strategy:strategy)
                    if let existing = choices[code], !prefer(target,over:existing) { continue }
                    choices[code] = target
                case .unsupported: continue
                @unknown default: continue
                }
            }
        }
        return choices.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func configuration(source:Locale.Language,target:Locale.Language,strategy:BubbleTranslationStrategy) -> TranslationSession.Configuration {
        if #available(iOS 26.4, macOS 26.4, *) {
            switch strategy {
            case .traditional: return TranslationSession.Configuration(source:source,target:target,preferredStrategy:.lowLatency)
            case .highFidelity: return TranslationSession.Configuration(source:source,target:target,preferredStrategy:.highFidelity)
            case .system: break
            }
        }
        return TranslationSession.Configuration(source:source,target:target)
    }

    @available(iOS 26.0, macOS 26.0, *)
    public static func installedSession(source:Locale.Language,target:Locale.Language,strategy:BubbleTranslationStrategy) -> TranslationSession {
        if #available(iOS 26.4, macOS 26.4, *) {
            switch strategy {
            case .traditional: return TranslationSession(installedSource:source,target:target,preferredStrategy:.lowLatency)
            case .highFidelity: return TranslationSession(installedSource:source,target:target,preferredStrategy:.highFidelity)
            case .system: break
            }
        }
        return TranslationSession(installedSource:source,target:target)
    }

    /// The caller owns the SwiftUI translation task/session and obtains permission for any Apple language downloads.
    /// Keep each framework invocation small, and never resubmit an already accepted bubble.
    public static func requestChunks(for batch:BubbleTranslationBatch, limit:Int = 4) -> [[TranslationSession.Request]] {
        let pending = requests(for:batch)
        let size = max(1,limit)
        return stride(from:0,to:pending.count,by:size).map { start in Array(pending[start..<min(start+size,pending.count)]) }
    }

    public static func requests(for batch: BubbleTranslationBatch) -> [TranslationSession.Request] {
        batch.inputs.filter { batch.outputs[$0.id] == nil }.map { TranslationSession.Request(sourceText:$0.sourceText,clientIdentifier:String($0.id)) }
    }
}
