import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
import ZIPFoundation
import Cunrar

struct Comic: Codable, Identifiable, Sendable {
    let id: UUID
    var title: String
    var coverIndex: Int?
    var isRead: Bool?
    var cropBlackEdges: Bool?
    var trimsEdges: Bool { cropBlackEdges ?? true }
    let count: Int
    static var root: URL { URL.applicationSupportDirectory.appending(path: "Comics") }
    var folder: URL { Self.root.appending(path: id.uuidString) }
    func page(_ index: Int) -> URL { folder.appending(path: String(index)) }

    var cover: Int { min(max(0, coverIndex ?? 0), count - 1) }

    // Only book.json is visible to the library. Rename it atomically after success.
    private var pending: URL { folder.appending(path: "pending.json") }
    var isPending: Bool { FileManager.default.fileExists(atPath: pending.path) }

    func commitImport() throws {
        guard isPending else { return }
        try FileManager.default.moveItem(at: pending, to: folder.appending(path: "book.json"))
        recordOpened()
    }

    func recordOpened() {
        UserDefaults.standard.set(Date.now.timeIntervalSince1970, forKey: "opened-" + id.uuidString)
    }

    static func removeBook(at directory: URL) throws {
        try FileManager.default.removeItem(at: directory)
        for key in ["page-", "opened-", "bookTarget-", "bookSource-", "bookDetected-", "panelReader-", "readerRTL-", "panelPosition-"] {
            UserDefaults.standard.removeObject(forKey: key + directory.lastPathComponent)
        }
    }

    static func discardPending(at directory: URL) {
        let fm = FileManager.default
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              fm.fileExists(atPath: directory.appending(path: "pending.json").path),
              !fm.fileExists(atPath: directory.appending(path: "book.json").path) else { return }
        try? removeBook(at: directory)
    }

    static func recoverInterruptedImports() {
        guard let folders = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for folder in folders { discardPending(at: folder) }
    }

    func saveDetails() throws {
        try JSONEncoder().encode(self).write(to: folder.appending(path: "book.json"), options: .atomic)
    }

    static func ordered(_ lhs: Comic, _ rhs: Comic) -> Bool {
        let order = lhs.title.compare(rhs.title, options: [.numeric, .caseInsensitive, .diacriticInsensitive], locale: .current)
        return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
    }

    // Saved pages are named <index>-<OCR locale>-<target>.png.
    func versions() throws -> [String: Int] {
        var result: [String: Int] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(".png") {
            let parts = name.dropLast(4).split(separator: "-", maxSplits: 1)
            guard parts.count == 2, let index = Int(parts[0]), (0..<count).contains(index) else { continue }
            result[String(parts[1]), default: 0] += 1
        }
        return result
    }

    enum ExportFormat: String, Sendable {
        case cbz, pdf, zip, image, png, jpeg
    }

    func export(version: String?, format: ExportFormat, pageIndex: Int? = nil) throws -> URL {
        guard count > 0, (0..<count).contains(pageIndex ?? 0) else { throw ComicIssue.invalid }
        let indices = pageIndex.map { $0..<($0 + 1) } ?? 0..<count
        let fm = FileManager.default
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let clean = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
                .joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            let base = (clean.isEmpty ? "Comic" : String(clean.unicodeScalars.prefix(45)))
                + (version.map { " - " + $0 } ?? "")
                + (pageIndex.map { String(format: " - %04d", $0 + 1) } ?? "")
            func input(_ index: Int) -> URL {
                if let version {
                    let rendered = folder.appending(path: "\(index)-\(version).png")
                    if fm.fileExists(atPath: rendered.path) { return rendered }
                }
                return page(index)
            }
            func fileExtension(_ url: URL) throws -> String {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let type = CGImageSourceGetType(source),
                      let ext = UTType(type as String)?.preferredFilenameExtension else { throw ComicIssue.invalid }
                return ext
            }

            try Task.checkCancellation()
            let output = directory.appending(path: base + "." + format.rawValue)
            switch format {
            case .cbz, .zip:
                let archive = try ZIPFoundation.Archive(url: output, accessMode: .create)
                for index in indices {
                    try Task.checkCancellation()
                    let url = input(index)
                    let name = try String(format: "%04d.", index + 1) + fileExtension(url)
                    try archive.addEntry(with: name, fileURL: url)
                }
            case .pdf:
                guard let pdf = CGContext(output as CFURL, mediaBox: nil, nil) else { throw ComicIssue.exportFailed }
                for index in indices {
                    try Task.checkCancellation()
                    // Bound decoded image memory to one page even for long books.
                    try autoreleasepool {
                        let image = try Self.exportImage(input(index))
                        var bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                        let box = Data(bytes: &bounds, count: MemoryLayout<CGRect>.size)
                        pdf.beginPDFPage([kCGPDFContextMediaBox: box] as CFDictionary)
                        pdf.draw(image, in: bounds)
                        pdf.endPDFPage()
                    }
                }
                pdf.closePDF()
                guard CGPDFDocument(output as CFURL)?.numberOfPages == indices.count else { throw ComicIssue.exportFailed }
            case .image, .png, .jpeg:
                guard indices.count == 1 else { throw ComicIssue.invalid }
                let url = input(indices.lowerBound)
                let ext = try fileExtension(url)
                if format == .image || (format == .jpeg && ["jpg", "jpeg"].contains(ext)) || (format == .png && ext == "png") {
                    let copy = directory.appending(path: base + "." + ext)
                    try fm.copyItem(at: url, to: copy)
                    return copy
                }
                let type: UTType = format == .png ? .png : .jpeg
                let image = try Self.exportImage(url)
                guard let writer = CGImageDestinationCreateWithURL(output as CFURL, type.identifier as CFString, 1, nil)
                else { throw ComicIssue.exportFailed }
                let options = [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
                CGImageDestinationAddImage(writer, image, format == .jpeg ? options : nil)
                guard CGImageDestinationFinalize(writer) else { throw ComicIssue.exportFailed }
            }
            return output
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    private static func exportImage(_ url: URL) throws -> CGImage {
        // Apply EXIF orientation at full resolution without the reader's display crop.
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw ComicIssue.invalid }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        if (info?[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
           let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return image
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { throw ComicIssue.invalid }
        return image
    }

    static func library() throws -> [Comic] {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        // Take one timestamp per book before sorting. Renaming a book rewrites
        // book.json, so use its folder's creation date for older imports.
        let entries = folders.compactMap { url -> (book: Comic, recent: TimeInterval)? in
            guard let data = try? Data(contentsOf: url.appending(path: "book.json")),
                  let book = try? JSONDecoder().decode(Comic.self, from: data) else { return nil }
            let opened = UserDefaults.standard.double(forKey: "opened-" + book.id.uuidString)
            let imported = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate
            return (book, max(opened, imported?.timeIntervalSince1970 ?? 0))
        }
        return entries.sorted {
            $0.recent == $1.recent ? ordered($0.book, $1.book) : $0.recent > $1.recent
        }.map(\.book)
    }
}

enum ComicIssue: String, LocalizedError {
    case exportFailed = "Couldn’t save the export. Check available storage and try again."
    case invalid = "This comic contains an unreadable page or no supported images."
    case limit = "Import up to 2,000 pages, 64 MB per page and 2 GB per book."
    case protectedFile = "Use a single archive without password protection."
    var errorDescription: String? { rawValue }
}

struct ComicImport {
    private let id = UUID()
    private let staging: URL
    private var count = 0
    private var bytes = 0
    private static let pageLimit = 64 * 1024 * 1024

    init() throws {
        staging = URL.temporaryDirectory.appending(path: id.uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    }
    func discard() { try? FileManager.default.removeItem(at: staging) }

    mutating func append(_ data: Data, prefix: String = "") throws {
        try Task.checkCancellation()
        bytes += data.count
        guard count < 2000, data.count <= Self.pageLimit, bytes <= 2_147_483_648 else { throw ComicIssue.limit }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 64_000_000 / h else { throw ComicIssue.invalid }
        try data.write(to: staging.appending(path: prefix + String(count)))
        count += 1
    }

    func finish(title: String) throws -> Comic {
        guard count > 0 else { throw ComicIssue.invalid }
        let book = Comic(id: id, title: title, count: count)
        try JSONEncoder().encode(book).write(to: staging.appending(path: "pending.json"))
        try FileManager.default.createDirectory(at: Comic.root, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: staging, to: book.folder)
        return book
    }

    private static func image(_ path: String) -> Bool {
        let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
        return !parts.contains { $0.hasPrefix(".") || $0 == "__MACOSX" }
            && ["jpg","jpeg","png","webp","gif","bmp","heic","avif","tif","tiff"].contains((path as NSString).pathExtension.lowercased())
    }

    private final class RARBuffer {
        var data = Data()
        let size: Int
        init(size: Int) {
            self.size = size
            data.reserveCapacity(size)
        }
    }

    // Unrar.Archive.extract starts a new scan per page. Keep one native cursor
    // and sort the staged files afterwards, including for solid archives.
    private mutating func readRAR(_ url: URL) throws {
        var flags = RAROpenArchiveDataEx()
        flags.OpenMode = UInt32(RAR_OM_EXTRACT)
        let handle = url.withUnsafeFileSystemRepresentation { path in
            flags.ArcName = UnsafeMutablePointer(mutating: path)
            return RAROpenArchiveEx(&flags)
        }
        guard let handle else { throw ComicIssue.invalid }
        defer { RARCloseArchive(handle) }
        guard flags.Flags & UInt32(ROADF_VOLUME | ROADF_ENCHEADERS) == 0 else { throw ComicIssue.protectedFile }

        var names: [String] = []
        var header = RARHeaderDataEx()
        while true {
            try Task.checkCancellation()
            let status = RARReadHeaderEx(handle, &header)
            if status == ERAR_END_ARCHIVE { break }
            guard status == ERAR_SUCCESS else { throw ComicIssue.invalid }
            let name = withUnsafePointer(to: &header.FileName.0) { String(cString: $0) }
            guard header.Flags & UInt32(RHDF_DIRECTORY) == 0, Self.image(name) else {
                guard RARProcessFile(handle, RAR_SKIP, nil, nil) == ERAR_SUCCESS else { throw ComicIssue.invalid }
                continue
            }
            guard header.Flags & UInt32(RHDF_ENCRYPTED) == 0 else { throw ComicIssue.protectedFile }
            guard header.UnpSizeHigh == 0, header.UnpSize <= Self.pageLimit,
                  count < 2000, bytes + Int(header.UnpSize) <= 2_147_483_648 else { throw ComicIssue.limit }
            let buffer = RARBuffer(size: Int(header.UnpSize))
            // TEST verifies the checksum and delivers bytes without writing archive paths.
            RARSetCallback(handle, { message, context, address, length in
                guard message == UCM_PROCESSDATA.rawValue,
                      let pointer = UnsafeRawPointer(bitPattern: context),
                      let chunk = UnsafePointer<UInt8>(bitPattern: address) else { return -1 }
                let buffer = Unmanaged<RARBuffer>.fromOpaque(pointer).takeUnretainedValue()
                guard length >= 0, length <= buffer.size - buffer.data.count else { return -1 }
                buffer.data.append(chunk, count: length)
                return 0
            }, Int(bitPattern: Unmanaged.passUnretained(buffer).toOpaque()))
            let result = RARProcessFile(handle, RAR_TEST, nil, nil)
            RARSetCallback(handle, nil, 0)
            guard result == ERAR_SUCCESS, buffer.data.count == buffer.size else { throw ComicIssue.invalid }
            try append(buffer.data, prefix: "rar-")
            names.append(name)
        }
        let order = names.indices.sorted { names[$0].localizedStandardCompare(names[$1]) == .orderedAscending }
        for (index, original) in order.enumerated() {
            try FileManager.default.moveItem(at: staging.appending(path: "rar-\(original)"),
                                             to: staging.appending(path: String(index)))
        }
    }

    static func archive(_ url: URL) throws -> Comic {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var job = try ComicImport()
        defer { job.discard() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 4) ?? Data()
        if magic == Data("Rar!".utf8) {
            try job.readRAR(url)
        } else {
            let zip = try ZIPFoundation.Archive(url: url, accessMode: .read)
            let entries = zip.filter { $0.type == .file && image($0.path) }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            for entry in entries {
                guard entry.uncompressedSize <= pageLimit else { throw ComicIssue.limit }
                var data = Data()
                data.reserveCapacity(Int(entry.uncompressedSize))
                let checksum = try zip.extract(entry, bufferSize: 256 * 1024) { chunk in
                    guard data.count + chunk.count <= pageLimit else { throw ComicIssue.limit }
                    data.append(chunk)
                }
                guard checksum == entry.checksum, data.count == entry.uncompressedSize else { throw ComicIssue.invalid }
                try job.append(data)
            }
        }
        return try job.finish(title: url.deletingPathExtension().lastPathComponent)
    }
}
