import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import Translation

enum AppLanguage: String, CaseIterable {
    case en, es, fr, de, it

    static let initial = Locale.preferredLanguages.compactMap {
        AppLanguage(rawValue: Locale(identifier: $0).language.languageCode?.identifier ?? "")
    }.first ?? .en

    var name: String {
        let locale = Locale(identifier: rawValue)
        return locale.localizedString(forLanguageCode: rawValue)?.capitalized(with: locale) ?? rawValue
    }
}

@main struct BubbleLabApp: App {
    @AppStorage("appLanguage") private var language = AppLanguage.initial
    @AppStorage("darkMode") private var darkMode = false
    init() {
        Comic.recoverInterruptedImports()
        let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "unknown"
        print("BubbleLab startup: version \(version), build \(build)")
    }
    var body: some Scene {
        WindowGroup {
            ComicHome()
                .environment(\.locale, Locale(identifier: language.rawValue))
                .preferredColorScheme(darkMode ? .dark : .light)
                .task { await MobileAdsService.shared.configure() }
        }
    }
}

enum OCRLanguage: String, CaseIterable, Identifiable {
    case english = "en-US", spanish = "es-ES", french = "fr-FR", german = "de-DE", italian = "it-IT"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .english: return "English"
        case .spanish: return "Spanish"
        case .french: return "French"
        case .german: return "German"
        case .italian: return "Italian"
        }
    }
}

@MainActor final class LabStore: ObservableObject {
    @Published var result: LabResult?
    @Published var title = ""
    @Published var busy = false
    @Published var error: String?
    @Published var confidence = 0.50
    @Published var refine = true
    @Published var mode: ComputeMode = .neural
    @Published var ocrMode: OCRMode = .masked
    @Published var language: OCRLanguage = .english
    @Published private(set) var translationConfig: TranslationSession.Configuration?
    @Published private(set) var targets: [BubbleTranslationTarget] = []
    @Published private(set) var targetID = ""
    @Published private(set) var targetsLoading = false
    @Published private(set) var translation: BubbleTranslationBatch?
    @Published private(set) var translationInProgress = false
    @Published private(set) var translationStatus = ""
    @Published private(set) var translationError: String?
    @Published private(set) var firstResponseSeconds: Double?
    @Published private(set) var translationMayDownload = false
    @Published private(set) var translationAttemptID: UUID?
    @Published private(set) var translationSeconds: Double?
    @Published private(set) var typesetResult: BubbleTypesetPage?
    @Published private(set) var typesetting = false
    @Published private(set) var typesetError: String?
    private var targetSource: String?
    private var targetGeneration = UUID()
    private var attempt: TranslationAttempt?
    private var activeSession: TranslationSession?
    private var bookSession: (source: String, target: BubbleTranslationTarget, session: TranslationSession)?
    private var directTask: Task<Void,Never>?
    private var watchdog: Task<Void,Never>?
    private var previousConfiguration: TranslationSession.Configuration?
    private var previousStrategy: BubbleTranslationStrategy?
    private var targetWatchdog: Task<Void,Never>?
    private let worker = LabWorker()
    private var data: Data?
    var isWorking: Bool { busy || translationInProgress || typesetting }
    var canRun: Bool { data != nil && !isWorking }
    var selectedTarget: BubbleTranslationTarget? { targets.first { $0.id == targetID } }
    var canTranslate: Bool {
        !isWorking && !targetsLoading && targetSource == result?.ocr.language && selectedTarget != nil && (result?.ocr.recognizedCount ?? 0) > 0
    }

    func selectTarget(_ id:String) {
        guard !isWorking, id != targetID, targets.contains(where: { $0.id == id }) else { return }
        targetID = id
        clearTranslation()
    }

    private func clearTranslation() {
        translationConfig = nil
        translation = nil
        translationStatus = ""
        translationError = nil
        firstResponseSeconds = nil
        translationMayDownload = false
        translationSeconds = nil
        typesetResult = nil
        typesetError = nil
    }

    func refreshTargets(force:Bool = false) async {
        guard let page = result?.ocr, page.mode != .off else {
            // Preserve installed-language choices between pages of the same book.
            targetsLoading = false
            targetGeneration = UUID()
            targetWatchdog?.cancel()
            return
        }
        let source = page.language
        if !force && targetSource == source && !targets.isEmpty { return }
        let generation = UUID()
        targetGeneration = generation
        targetsLoading = true
        if translationError == "Language availability did not respond. Tap Check again." { translationError = nil }
        if force || targetSource != source { targets = [] }
        targetSource = source
        targetWatchdog?.cancel()
        targetWatchdog = Task { [weak self] in
            try? await Task.sleep(for:.seconds(15))
            guard !Task.isCancelled, let self, self.targetGeneration == generation else { return }
            self.targetGeneration = UUID() // Ignore an eventual late reply.
            self.targetsLoading = false
            self.translationError = "Language availability did not respond. Tap Check again."
        }
        let available = await BubbleTranslationEngine.targets(source:source)
        guard generation == targetGeneration else { return }
        targetWatchdog?.cancel()
        targetsLoading = false
        guard !Task.isCancelled, result?.ocr.language == source else { return }
        targets = available
        print("BubbleLab translation languages: \(available.count) supported for \(source), \(available.filter(\.installed).count) installed")
        if !available.contains(where: { $0.id == targetID }) {
            // Spanish is the initial test target when supported; preserve later deliberate choices.
            targetID = available.first(where: { $0.language.languageCode?.identifier == "es" })?.id ?? available.first?.id ?? ""
        }
    }

    // Only publish a prepared page when the previous page has settled.
    func preparePage(_ url: URL, on processor: LabWorker) -> Task<LabResult, Error> {
        Task(priority: .userInitiated) { [mode, confidence, refine, ocrMode] in
            try await processor.prepareBookPage(url, mode: mode, confidence: Float(confidence),
                                                refine: refine, ocrMode: ocrMode)
        }
    }

    func useBookPage(_ page: Task<LabResult, Error>) async {
        clearTranslation()
        result = nil
        error = nil
        busy = true
        defer { busy = false }
        do { result = try await page.value }
        catch { self.error = error.localizedDescription }
    }

    func endBook() {
        bookSession = nil
    }

    // A book advances only after the current translation and lettering both settle.
    private var pageWaiter: CheckedContinuation<Void, Never>?

    func translateAndLetter() async {
        guard canTranslate else { return }
        beginTranslation(reuseSession: true)
        guard translationInProgress || typesetting else { return }
        await withCheckedContinuation { pageWaiter = $0 }
    }

    private func finishPage() {
        let waiter = pageWaiter
        pageWaiter = nil
        waiter?.resume()
    }

    func beginTranslation(reuseSession: Bool = false) {
        guard canTranslate, let page = result?.ocr, let target = selectedTarget else { return }
        let prior = translation
        clearTranslation()
        do {
            // Retry only missing replies for the same unmodified page and target.
            let batch: BubbleTranslationBatch
            if let prior, !prior.complete, prior.sourceLanguage == page.language, prior.targetLanguage == target.identifier {
                batch = prior
            } else {
                batch = try BubbleTranslationBatch(ocr:page,targetLanguage:target.identifier)
            }
            guard !batch.inputs.isEmpty else { translationError = "No readable text to translate."; return }
            translation = batch
            translationInProgress = true
            let run = TranslationAttempt(now:ProcessInfo.processInfo.systemUptime,mayDownload:!target.installed)
            attempt = run
            translationAttemptID = run.id
            translationMayDownload = run.mayDownload
            translationStatus = run.mayDownload ? "Waiting for language pack or first translation…" : "Starting local translator…"
            let source = Locale.Language(identifier:page.language)
            print("BubbleLab translation start: \(batch.inputs.count) bubbles, installed=\(target.installed), pair \(batch.sourceLanguage)→\(batch.targetLanguage), model=\(target.strategy.rawValue)")
            startWatchdog(run.id)
            if #available(iOS 26.0, *), target.installed {
                // Only directly created sessions can outlive a page's translation task.
                let session: TranslationSession
                if reuseSession, let cached = bookSession, cached.source == page.language, cached.target == target {
                    session = cached.session
                } else {
                    session = BubbleTranslationEngine.installedSession(source:source,target:target.language,strategy:target.strategy)
                    if reuseSession { bookSession = (page.language, target, session) }
                }
                directTask = Task { [weak self] in
                    guard let self else { return }
                    await self.performTranslation(session, attemptID:run.id)
                }
            } else {
                // On older OS versions or for missing packs, let the batch API present
                // Apple's download UI directly. No separate prepare call can trap the UI.
                var config = BubbleTranslationEngine.configuration(source:source,target:target.language,strategy:target.strategy)
                if var previous = previousConfiguration, previous.source == config.source, previous.target == config.target, previousStrategy == target.strategy {
                    previous.invalidate()
                    config = previous
                }
                previousConfiguration = config
                previousStrategy = target.strategy
                translationConfig = config
            }
        } catch { translationError = error.localizedDescription }
    }

    private func startWatchdog(_ id:UUID) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for:.seconds(1))
                guard !Task.isCancelled, let self, let run = self.attempt, run.isCurrent(id) else { return }
                if run.hasExpired(now:ProcessInfo.processInfo.systemUptime) {
                    let message = run.mayDownload && !run.hasResponse
                        ? "No language-pack or translation response. Check the download and retry."
                        : "Apple’s translator stopped responding. Tap Retry translation."
                    self.finishTranslation(id,error:message,stopSession:true)
                    return
                }
            }
        }
    }

    func cancelTranslation() {
        guard let id = attempt?.id else { return }
        finishTranslation(id,error:"Translation cancelled. You can retry without restarting the app.",stopSession:true)
    }

    /// Release controls immediately, even if an Apple async call never returns. Ignore all later
    /// responses from that session. Cancellation is best-effort, not a prerequisite for recovery.
    private func finishTranslation(_ id:UUID,error:String?,stopSession:Bool = false) {
        guard let run = attempt, run.isCurrent(id) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let session = activeSession
        let task = directTask
        translationSeconds = now-run.startedAt
        let completed = translation?.outputs.count ?? 0
        let requested = translation?.inputs.count ?? 0
        translationError = error
        translationStatus = error == nil ? "Translation complete" : (completed == 0 ? "Translation not completed" : "Partial translation")
        // Invalidate the identity BEFORE cancellation so stale callbacks cannot change new results.
        attempt = nil
        translationAttemptID = nil
        activeSession = nil
        directTask = nil
        watchdog?.cancel()
        watchdog = nil
        translationConfig = nil
        translationInProgress = false
        if error == nil, translation?.complete == true { startTypesetting() }
        if !typesetting { finishPage() }
        if stopSession {
            bookSession = nil
            task?.cancel()
            if #available(iOS 26.0, *), let session {
                session.cancel()
            }
        }
        print("BubbleLab translation \(error == nil ? "complete" : "stopped"): \(completed)/\(requested) bubbles, \(Int((now-run.startedAt)*1000)) ms")
    }

    func startTypesetting() {
        guard !typesetting, !translationInProgress, let result, let translation, translation.complete else { return }
        guard result.removal != nil else { typesetError = "Text removal is unavailable; original page retained."; return }
        typesetting = true
        typesetError = nil
        Task {
            defer { typesetting = false; finishPage() }
            do {
                let final = try await worker.typeset(result,translation:translation)
                typesetResult = final
                print("BubbleLab lettering: \(final.printedCount)/\(final.bubbles.count) fitted, \(final.hyphenCount) hyphens, \(Int(final.seconds*1000)) ms")
            } catch { typesetError = error.localizedDescription }
        }
    }

    func performTranslation(_ session:TranslationSession, attemptID id:UUID?) async {
        guard let id, let run = attempt, run.isCurrent(id), activeSession == nil, var batch = translation else { return }
        activeSession = session
        do {
            print("BubbleLab translation session: batch started, \(run.mayDownload ? "download may be needed" : "installed pair")")
            // For installed pairs this starts actual inference immediately. For missing
            // packs Apple's SwiftUI session shows its consent/progress UI when needed.
            if !run.mayDownload { translationStatus = "Translating on device…" }
            let chunks = BubbleTranslationEngine.requestChunks(for:batch)
            for requests in chunks {
                guard !Task.isCancelled, attempt?.isCurrent(id) == true else { return }
                for try await response in session.translate(batch:requests) {
                    guard !Task.isCancelled, var current = attempt, current.isCurrent(id) else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    try batch.accept(identifier:response.clientIdentifier,sourceText:response.sourceText,
                                     translatedText:response.targetText)
                    if !current.hasResponse {
                        firstResponseSeconds = now-current.startedAt
                        translationStatus = "Translating on device…"
                        if let index = targets.firstIndex(where: { $0.id == batch.targetLanguage }) {
                            let target = targets[index]
                            targets[index] = BubbleTranslationTarget(identifier:target.identifier,name:target.name,installed:true,strategy:target.strategy)
                        }
                        print("BubbleLab translation first reply: \(Int((now-current.startedAt)*1000)) ms")
                    }
                    current.receivedResponse(now:now)
                    attempt = current
                    translation = batch
                }
            }
            guard attempt?.isCurrent(id) == true else { return }
            try batch.validateComplete()
            finishTranslation(id,error:nil)
        } catch {
            guard attempt?.isCurrent(id) == true else { return }
            let nsError = error as NSError
            print("BubbleLab translation error: \(nsError.domain) code \(nsError.code)")
            if #available(iOS 26.0, *), TranslationError.notInstalled ~= error,
               let index = targets.firstIndex(where: { $0.id == batch.targetLanguage }) {
                let target = targets[index]
                targets[index] = BubbleTranslationTarget(identifier:target.identifier,name:target.name,installed:false,strategy:target.strategy)
                finishTranslation(id,error:"Language pack is no longer installed. Retry to download it.",stopSession:true)
            } else {
                finishTranslation(id,error:error.localizedDescription,stopSession:true)
            }
        }
    }

    func load(_ data: Data, named title: String) async {
        guard !isWorking else { return }
        self.data = data
        self.title = title
        result = nil
        await run()
    }
    func importFile(_ url: URL, title: String? = nil) async {
        guard !isWorking else { return }
        busy = true
        do {
            let bytes = try await worker.readFile(url)
            busy = false
            await load(bytes,named:title ?? url.lastPathComponent)
        } catch {
            busy = false
            self.error = error.localizedDescription
        }
    }
    func sample(_ name: String, _ ext: String, title: String) async {
        guard !isWorking else { return }
        guard let url = Bundle.main.url(forResource: name, withExtension: ext) else {
            error = DetectorError.unreadableImage.localizedDescription
            return
        }
        await importFile(url, title:title)
    }
    func run() async {
        guard let data, !isWorking else { return }
        clearTranslation()
        busy = true; error = nil
        defer { busy = false }
        do { result = try await worker.process(data: data, mode: mode, confidence: Float(confidence), refine: refine, ocrMode: ocrMode, language: language.rawValue, previous: result) }
        catch { self.error = error.localizedDescription }
    }
    func reportText() -> String {
        guard let r = result else { return "No test result" }
        let transcript = r.ocr.bubbles.map { bubble in
            let score = bubble.confidence.map { String(format:"%.2f",$0) } ?? "n/a"
            let original = "Bubble \(bubble.id) | score \(score) | \(bubble.needsReview ? "REVIEW" : "unverified")\n" + (bubble.error ?? (bubble.text.isEmpty ? "(No text)" : bubble.text))
            var entry = original
            if let removed = r.removal?.bubbles.first(where: { $0.id == bubble.id }) {
                entry += "\nCleanup: \(removed.status.rawValue) • \(removed.changedPixels) pixels changed • \(removed.recoveredComponents) recovered components"
                if removed.usedLocalPaint { entry += " • locally repainted" }
                if removed.interiorRecoveredComponents > 0 { entry += " • \(removed.interiorRecoveredComponents) enclosed ink groups" }
                if let note = removed.note { entry += " • " + note }
            }
            if let translated = translation?.outputs[bubble.id] {
                entry += "\n→ " + translated.translatedText
            }
            if let final = typesetResult?.bubbles.first(where: { $0.id == bubble.id }) {
                entry += "\nLettering: " + (final.printed ? (final.fontVariants?.joined(separator:", ") ?? final.font ?? "Native font") + " · " + String(format:"%.1f px",final.fontSize ?? 0) + " · \(final.hyphens) splits\n" + final.lines.joined(separator:"\n") : "Original retained")
                if let note = final.note { entry += " · " + note }
            }
            return entry
        }.joined(separator:"\n\n")
        var translationReport = "Translation: not run"
        if let t = translation {
            translationReport = "Translation: \(t.sourceLanguage) → \(t.targetLanguage) · \(t.outputs.count)/\(t.inputs.count) translated · \(t.skippedIDs.count) skipped · \(translationStatus)"
            if let first = firstResponseSeconds { translationReport += "\nFirst translation reply: \(Int(first*1000)) ms" }
            if let elapsed = translationSeconds { translationReport += "\nTranslation elapsed (\(translationMayDownload ? "may include download" : "includes startup")): \(Int(elapsed*1000)) ms" }
            if let error = translationError { translationReport += "\nTranslation error: " + error }
        }
        var removalReport = "Text removal: not run"
        if let removal = r.removal {
            removalReport = "Text removal: \(removal.cleanedCount)/\(removal.bubbles.count) cleared by heuristic · \(removal.reviewCount) review/skipped · \(removal.localPaintCount) local repaints · \(removal.recoveredComponents) recovered components · \(removal.interiorRecoveredComponents) enclosed ink groups · \(removal.changedPixels) pixels changed · \(Int(removal.seconds*1000)) ms"
        } else if let error = r.removalError { removalReport = "Text removal: " + error }
        return """
        Comics Translator • \(title)
        Device: \(UIDevice.current.model) • iOS \(UIDevice.current.systemVersion)
        Source: \(r.page.image.width) × \(r.page.image.height) px
        Compute: \(r.mode.rawValue) • Confidence: \(String(format:"%.2f",r.confidence))
        Detections: \(r.page.detections.count) (\(r.page.detections.filter{$0.kind == .speech}.count) speech, \(r.page.detections.filter{$0.kind == .narration}.count) narration)
        Refinement: \(r.refinement)
        Inference: \(Int(r.page.timing.inference*1000)) ms
        Postprocessing: \(Int(r.page.timing.postprocessing*1000)) ms
        OCR: \(r.ocr.mode.rawValue) · \(r.ocr.language) · \(Int(r.ocr.seconds*1000)) ms
        OCR reused: \(r.reusedCount) unchanged crops
        OCR coverage: \(r.ocr.recognizedCount)/\(r.page.detections.count) bubbles, \(r.ocr.lineCount) lines, \(r.ocr.reviewCount) flagged
        Detection + OCR total: \(Int(r.total*1000)) ms (excludes model load)
        \(translationReport)
        \(removalReport)
        Lettering: \(typesetResult.map { "\($0.printedCount)/\($0.bubbles.count) fitted · \($0.hyphenCount) splits · \(Int($0.seconds*1000)) ms" } ?? typesetError ?? "not run")
        Model load: \(Int(r.modelLoad*1000)) ms

        \(transcript)
        """
    }
}
