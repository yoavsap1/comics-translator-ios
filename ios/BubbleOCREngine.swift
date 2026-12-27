import CoreGraphics
import Foundation
import Vision

/// Source coordinates are always in orientation-normalized page pixels, origin top-left.
public struct OCRWord: Codable, Sendable {
    public let text: String
    public let box: CGRect
}

public struct OCRLine: Codable, Sendable {
    public let text: String
    public let confidence: Float
    public let box: CGRect
    public let words: [OCRWord]
}

public enum OCRMode: String, CaseIterable, Codable, Sendable {
    case masked = "Masked · Auto"
    case rectangle = "Rectangle · 2×"
    case off = "Off"
}

public struct BubbleOCR: Identifiable, Codable, Sendable {
    public var id: Int { bubbleID }
    public let bubbleID: Int
    public let lines: [OCRLine]
    public let cropBox: CGRect
    public let seconds: Double
    public let error: String?
    public var text: String { lines.map(\.text).joined(separator: "\n") }
    public var confidence: Float? { lines.map(\.confidence).min() }
    /// Scores are uncalibrated; high confidence is not proof that the text is correct.
    public var needsReview: Bool {
        error != nil || lines.isEmpty || lines.contains { $0.confidence < 0.90 }
    }
}

public struct OCRPage: Codable, Sendable {
    public let bubbles: [BubbleOCR]
    public let seconds: Double
    public let language: String
    public let mode: OCRMode
    public var recognizedCount: Int { bubbles.filter { !$0.lines.isEmpty }.count }
    public var reviewCount: Int { bubbles.filter(\.needsReview).count }
    public var lineCount: Int { bubbles.reduce(0) { $0 + $1.lines.count } }
}

public enum OCRError: LocalizedError {
    case invalidCrop, imagePreparation, unsupportedLanguage
    public var errorDescription: String? {
        switch self {
        case .invalidCrop: return "The bubble crop is empty."
        case .imagePreparation: return "Could not prepare the OCR crop."
        case .unsupportedLanguage: return "The selected language is not supported by this device's OCR."
        }
    }
}

/// Apple Vision reads crops locally. Masking and enlargement affect only the
/// OCR input. Language correction is limited to small English lettering and row retries.
public final class BubbleOCREngine: Sendable {
    public init() {}

    public func recognize(_ page: BubblePageResult, language: String = "en-US", mode: OCRMode = .masked) -> OCRPage {
        let start = ProcessInfo.processInfo.systemUptime
        guard mode != .off else { return OCRPage(bubbles: [], seconds: 0, language: language, mode: mode) }
        let reads = page.detections.map { bubble in
            autoreleasepool { read(bubble, in: page.image, language: language, mode: mode) }
        }
        return OCRPage(
            bubbles: reads, seconds: ProcessInfo.processInfo.systemUptime - start, language: language, mode: mode)
    }

    /// Limit concurrent Vision work to two crops. A separate request and
    /// autorelease pool per crop keep intermediate images local to that job.
    public func recognizeConcurrently(
        _ page: BubblePageResult, language: String = "en-US",
        mode: OCRMode = .masked
    ) async -> OCRPage {
        let info = ProcessInfo.processInfo
        guard mode != .off, page.detections.count > 1, !info.isLowPowerModeEnabled,
            info.thermalState != .serious, info.thermalState != .critical
        else {
            return recognize(page, language: language, mode: mode)
        }
        let start = info.systemUptime
        let reads = await withTaskGroup(of: (Int, BubbleOCR).self) { group in
            var results = [(Int, BubbleOCR)]()
            results.reserveCapacity(page.detections.count)
            for (index, bubble) in page.detections.enumerated() {
                if index >= 2, let completed = await group.next() { results.append(completed) }
                group.addTask { [image = page.image] in
                    let result = autoreleasepool { self.read(bubble, in: image, language: language, mode: mode) }
                    return (index, result)
                }
            }
            for await completed in group { results.append(completed) }
            // IDs need not be consecutive. Preserve the original ordering even on failure.
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
        return OCRPage(bubbles: reads, seconds: info.systemUptime - start, language: language, mode: mode)
    }

    private func read(_ bubble: BubbleDetection, in image: CGImage, language: String, mode: OCRMode) -> BubbleOCR {
        let began = ProcessInfo.processInfo.systemUptime
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let box = bubble.box.integral.intersection(bounds)
        do {
            guard !box.isNull, !box.isEmpty, let cropped = image.cropping(to: box) else { throw OCRError.invalidCrop }
            let prepared = mode == .masked ? try Self.maskedCrop(cropped, sourceBox: box, bubble: bubble) : cropped
            // Small framed quotes often contain just two tightly packed lines.
            let smallCaption = mode == .masked && bubble.isFramedCaption && box.height < 110
            let lettering = mode == .masked ? bubble.paperLettering : nil
            let smallType = lettering.map { $0.rows.allSatisfy { $0.height < 22 } } ?? false
            // Avoid blowing up compression artifacts around small white strokes.
            // Very short isolated words give Vision little context. Use
            // an extra step of enlargement for those and for tiny type.
            let tinyType = lettering.map { item in
                item.rows.allSatisfy { $0.height < 10 } ||
                (item.rows.count <= 2 && item.rows.allSatisfy {
                    $0.height < 22 && $0.width < 5.5 * $0.height
                })
            } ?? false
            let scale: CGFloat
            if smallCaption && box.height < 30 {
                scale = 4
            } else if smallCaption || tinyType || lettering?.lightOnDark == false {
                scale = 3
            } else {
                scale = 2
            }
            var lines = try recognizeCrop(
                prepared, sourceBox: box, language: language, enlargement: scale,
                correction: (smallCaption || smallType) && language == "en-US")
            // One tiny word can disappear in a multi-line request. Retry
            // just missing lines, keeping page geometry and successful reads.
            if let lettering, lettering.rows.count <= 16 {
                for row in lettering.rows {
                    let matches = lines.indices.filter { i in
                        let rect = lines[i].box
                        return abs(rect.midY - row.midY) <= max(rect.height, row.height) * 0.52 && rect.intersects(row)
                    }
                    if let i = matches.first {
                        if matches.count == 1, !lettering.lightOnDark,
                            let retry = checkEnding(lines[i], row: row, in: prepared, box: box, language: language) {
                            lines[i] = retry
                        }
                        continue
                    }
                    let area = row.insetBy(dx:-2,dy:-1).integral.intersection(box)
                    if let strip = prepared.cropping(to:area.offsetBy(dx:-box.minX,dy:-box.minY)),
                        let retry = try? recognizeCrop(strip, sourceBox:area, language:language, enlargement:4,
                            correction:language == "en-US") {
                        if retry.isEmpty, row.width <= row.height * 1.25,
                           let character = repeatedCharacter(strip, row: row, language: language) {
                            lines.append(character)
                        } else {
                            lines.append(contentsOf:retry)
                        }
                    }
                }
                lines = Self.readingOrder(lines)
            }
            return BubbleOCR(
                bubbleID: bubble.id, lines: lines, cropBox: box,
                seconds: ProcessInfo.processInfo.systemUptime - began, error: nil)
        } catch {
            return BubbleOCR(
                bubbleID: bubble.id, lines: [], cropBox: box.isNull ? .zero : box,
                seconds: ProcessInfo.processInfo.systemUptime - began, error: error.localizedDescription)
        }
    }

    // A terminal dot can blur into the stem on small lettering. Only
    // change an ambiguous ending when two isolated reads agree on the
    // punctuation and preserve every other character in the line.
    private func checkEnding(_ line: OCRLine, row: CGRect, in prepared: CGImage,
                             box: CGRect, language: String) -> OCRLine? {
        let text = line.text
        guard row.height <= 18, row.width <= row.height * 9, text.count >= 2,
              let last = text.last, "IP1l".contains(last),
              text.dropLast().last?.isLetter == true else { return nil }
        // The alternate crop can distort a real stem. Do not challenge
        // confident words that end in a broad letter.
        guard last != "P" || line.confidence < 0.9 else { return nil }
        let area = row.insetBy(dx: -2, dy: -1).integral.intersection(box)
        guard let strip = prepared.cropping(to: area.offsetBy(dx: -box.minX, dy: -box.minY)) else { return nil }
        func read(_ image: CGImage, _ scale: CGFloat) -> OCRLine? {
            guard let result = try? recognizeCrop(image, sourceBox: area, language: language,
                    enlargement: scale, correction: language == "en-US"),
                  result.count == 1, let candidate = result.first,
                  candidate.text.dropLast() == text.dropLast(),
                  candidate.confidence >= 0.5 else { return nil }
            return candidate
        }
        // The gray ramp targets different features. Preserve the broad
        // hook of a possible question mark. For a thin stem keep only
        // the darkest strokes, separating a dot blurred into the stem.
        let w = strip.width, h = strip.height
        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let data = c.data else { return nil }
        c.draw(strip, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let blackPoint = last == "P" ? 96 : 32
        for k in 0..<(w*h) { pixels[k] = UInt8(clamping: (Int(pixels[k]) - blackPoint) * 6) }
        guard let sample = c.makeImage(), let a = read(sample, 3), let b = read(sample, 4),
              a.text == b.text, a.text.last == (last == "P" ? "?" : "!") else { return nil }
        return OCRLine(text: a.text, confidence: min(0.89,a.confidence,b.confidence), box: row, words: a.words)
    }

    // Vision may suppress a line containing just one letter. A short
    // repeated sample gives the recognizer a word-sized crop. Accept it
    // only if it returns the same letter for all three copies.
    private func repeatedCharacter(_ strip: CGImage, row: CGRect, language: String) -> OCRLine? {
        let n = 3, w = strip.width, h = strip.height
        guard w <= 96, h <= 96,
              let c = CGContext(data: nil, width: n*w, height: h, bitsPerComponent: 8,
                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        for j in 0..<n { c.draw(strip, in: CGRect(x:j*w,y:0,width:w,height:h)) }
        guard let sample = c.makeImage(),
              let result = try? recognizeCrop(sample, language: language, enlargement: 4) else { return nil }
        let symbols = result.flatMap { $0.text.filter { !$0.isWhitespace } }
        guard symbols.count == n, let first = symbols.first, first.isLetter,
              symbols.allSatisfy({ $0 == first }), let score = result.map(\.confidence).min(), score >= 0.5
        else { return nil }
        return OCRLine(text: String(first), confidence: min(score,0.89), box:row,
                       words: [OCRWord(text:String(first),box:row)])
    }

    /// Exposed for repeatable crop-level benchmarks. sourceBox maps the supplied image to page coordinates.
    public func recognizeCrop(
        _ crop: CGImage, sourceBox: CGRect? = nil, language: String = "en-US",
        enlargement: CGFloat = 2, whitePadding: Int = 12, correction: Bool = false
    ) throws -> [OCRLine] {
        let source = sourceBox ?? CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
        guard crop.width > 0, crop.height > 0, source.width > 0, source.height > 0,
            enlargement > 0, whitePadding >= 0
        else { throw OCRError.invalidCrop }
        let scale = min(enlargement, 2400 / CGFloat(max(crop.width, crop.height)))
        let w = max(1, Int((CGFloat(crop.width) * scale).rounded()))
        let h = max(1, Int((CGFloat(crop.height) * scale).rounded()))
        let pad = whitePadding
        let cw = w + pad * 2
        let ch = h + pad * 2
        let image: CGImage
        if w == crop.width, h == crop.height, pad == 0 {
            image = crop
        } else {
            guard
                let context = CGContext(
                    data: nil, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else {
                throw OCRError.imagePreparation
            }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: cw, height: ch))
            context.interpolationQuality = .high
            context.draw(crop, in: CGRect(x: pad, y: pad, width: w, height: h))
            guard let rendered = context.makeImage() else { throw OCRError.imagePreparation }
            image = rendered
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Keep dialogue, sound effects and unmasked crops free of dictionary substitutions.
        request.usesLanguageCorrection = correction
        if language == "auto" {
            if #available(iOS 16, macOS 13, *) {
                request.automaticallyDetectsLanguage = true
            }
        } else {
            guard try request.supportedRecognitionLanguages().contains(language) else { throw OCRError.unsupportedLanguage }
            request.recognitionLanguages = [language]
        }
        try VNImageRequestHandler(cgImage: image, orientation: .up, options: [:]).perform([request])

        func map(_ rect: CGRect) -> CGRect? {
            Self.sourceRect(
                rect, source: source, inputWidth: cw, inputHeight: ch,
                scaledWidth: w, scaledHeight: h, padding: pad)
        }
        let lines: [OCRLine] = (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first,
                !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let box = map(observation.boundingBox)
            else { return nil }
            let text = candidate.string
            var words = [OCRWord]()
            // Word rectangles are derived from the recognized text range; they are
            // approximate regions, not a pixel-precise text-removal mask.
            var index = text.startIndex
            while index < text.endIndex {
                if text[index].isWhitespace {
                    index = text.index(after: index)
                    continue
                }
                let start = index
                while index < text.endIndex && !text[index].isWhitespace { index = text.index(after: index) }
                let range = start..<index
                if let word = try? candidate.boundingBox(for: range), let wordBox = map(word.boundingBox) {
                    words.append(OCRWord(text: String(text[range]), box: wordBox))
                }
            }
            return OCRLine(text: text, confidence: candidate.confidence, box: box, words: words)
        }
        return Self.readingOrder(lines)
    }

    /// Transform Vision's normalized bottom-left rectangle back to the visible source pixels.
    static func sourceRect(
        _ rect: CGRect, source: CGRect, inputWidth: Int, inputHeight: Int,
        scaledWidth: Int, scaledHeight: Int, padding: Int
    ) -> CGRect? {
        guard !rect.isNull, !rect.isEmpty, scaledWidth > 0, scaledHeight > 0 else { return nil }
        let x = (rect.minX * CGFloat(inputWidth) - CGFloat(padding)) * source.width / CGFloat(scaledWidth) + source.minX
        let y =
            ((1 - rect.maxY) * CGFloat(inputHeight) - CGFloat(padding)) * source.height / CGFloat(scaledHeight)
            + source.minY
        let box = CGRect(
            x: x, y: y, width: rect.width * CGFloat(inputWidth) * source.width / CGFloat(scaledWidth),
            height: rect.height * CGFloat(inputHeight) * source.height / CGFloat(scaledHeight)
        ).intersection(source)
        return box.isNull || box.isEmpty ? nil : box
    }

    /// Use fixed row anchors to keep slightly slanted fragments on the same printed line.
    /// This is an intra-bubble, top-to-bottom/left-to-right heuristic, not panel reading order.
    private static func readingOrder(_ lines: [OCRLine]) -> [OCRLine] {
        var rows: [[OCRLine]] = []
        for line in lines.sorted(by: { ($0.box.midY, $0.box.minX) < ($1.box.midY, $1.box.minX) }) {
            if let i = rows.firstIndex(where: { row in
                guard let anchor = row.first else { return false }
                return abs(anchor.box.midY - line.box.midY) <= 0.4 * min(anchor.box.height, line.box.height)
            }) {
                rows[i].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.box.minX < $1.box.minX } }
    }

    /// Explicit top-left row indexing matches BubbleDetectorEngine's mask representation.
    static func maskedCrop(_ crop: CGImage, sourceBox: CGRect, bubble: BubbleDetection) throws -> CGImage {
        let w = crop.width
        let h = crop.height
        let mw = Int(bubble.maskBounds.width)
        let mh = Int(bubble.maskBounds.height)
        guard mw > 0, mh > 0, bubble.mask.count == mw * mh,
            let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            let data = context.data
        else { throw OCRError.imagePreparation }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        let offsetX = Int(sourceBox.minX) - Int(bubble.maskBounds.minX)
        let offsetY = Int(sourceBox.minY) - Int(bubble.maskBounds.minY)
        let darkLevel = bubble.lightLettering.map { item in
            let c = item.paper
            return (Int(c.x)*3 + Int(c.y)*6 + Int(c.z)) / 10
        }
        bubble.mask.withUnsafeBytes { buffer in
            let mask = buffer.bindMemory(to: UInt8.self)
            for y in 0..<h {
                let my = y + offsetY
                for x in 0..<w {
                    let mx = x + offsetX
                    if mx < 0 || my < 0 || mx >= mw || my >= mh || mask[my * mw + mx] == 0 {
                        let i = (y * w + x) * 4
                        pixels[i] = 255
                        pixels[i + 1] = 255
                        pixels[i + 2] = 255
                        pixels[i + 3] = 255
                    } else if let level = darkLevel {
                        // Only the Vision input changes polarity. Suppress color
                        // compression artifacts and keep antialiased stroke edges.
                        let i = (y*w+x)*4
                        let value = (Int(pixels[i])*3 + Int(pixels[i+1])*6 + Int(pixels[i+2])) / 10
                        let gray = UInt8(clamping:255 - (value-level-15)*255/max(55,210-level))
                        pixels[i] = gray
                        pixels[i+1] = gray
                        pixels[i+2] = gray
                    }
                }
            }
        }
        guard let image = context.makeImage() else { throw OCRError.imagePreparation }
        return image
    }
}

/// A single page's successful reads. Retain byte masks, never the preview
/// overlays. A detector may renumber every bubble when its cutoff changes.
struct OCRSnapshot: Sendable {
    private struct Entry: Sendable {
        let mask: Data
        let bounds: CGRect
        let framed: Bool
        let lettering: PaperLettering?
        let read: BubbleOCR
    }
    private let image: CGImage
    private let language: String
    private let mode: OCRMode
    private let entries: [Entry]

    init(page: BubblePageResult, ocr: OCRPage) {
        image = page.image
        language = ocr.language
        mode = ocr.mode
        entries = zip(page.detections, ocr.bubbles).compactMap { d, read in
            guard d.id == read.id, read.error == nil, !read.lines.isEmpty else { return nil }
            return Entry(mask: d.mask, bounds: d.maskBounds, framed: d.isFramedCaption, lettering: d.paperLettering, read: read)
        }
    }

    func lookup(_ bubble: BubbleDetection, image: CGImage, language: String, mode: OCRMode) -> BubbleOCR? {
        guard image === self.image, self.language == language, self.mode == mode, mode != .off else { return nil }
        let box = bubble.box.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard
            let match = entries.first(where: {
                $0.read.cropBox == box && $0.bounds == bubble.maskBounds && $0.framed == bubble.isFramedCaption
                    && $0.lettering == bubble.paperLettering && $0.mask == bubble.mask
            })
        else { return nil }
        return BubbleOCR(bubbleID: bubble.id, lines: match.read.lines, cropBox: box, seconds: 0, error: nil)
    }
}

extension BubbleOCREngine {
    func recognizeChanges(
        _ page: BubblePageResult, language: String, mode: OCRMode,
        previous: OCRSnapshot?
    ) async -> (OCRPage, Int) {
        guard let previous, mode != .off else {
            return (await recognizeConcurrently(page, language: language, mode: mode), 0)
        }
        let start = ProcessInfo.processInfo.systemUptime
        var ordered = page.detections.map {
            previous.lookup($0, image: page.image, language: language, mode: mode)
        }
        let missing = ordered.indices.filter { ordered[$0] == nil }
        let subset = BubblePageResult(
            image: page.image, detections: missing.map { page.detections[$0] }, timing: page.timing)
        let fresh = await recognizeConcurrently(subset, language: language, mode: mode)
        for (index, read) in zip(missing, fresh.bubbles) { ordered[index] = read }
        let reads = ordered.compactMap { $0 }
        guard reads.count == page.detections.count else {
            return (await recognizeConcurrently(page, language: language, mode: mode), 0)
        }
        let result = OCRPage(
            bubbles: reads, seconds: ProcessInfo.processInfo.systemUptime - start, language: language, mode: mode)
        return (result, reads.count - missing.count)
    }
}
