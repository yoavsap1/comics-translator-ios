import Foundation
import ImageIO
import UniformTypeIdentifiers
import ZIPFoundation
import Unrar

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
    }

    static func removeBook(at directory: URL) throws {
        try FileManager.default.removeItem(at: directory)
        for key in ["page-", "opened-", "bookTarget-", "bookSource-"] {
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

    func export(version: String?) throws -> URL {
        let fm = FileManager.default
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let clean = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
                .joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            let base = (clean.isEmpty ? "Comic" : String(clean.unicodeScalars.prefix(45))) + (version.map { " - " + $0 } ?? "")
            let output = directory.appending(path: base + ".cbz")
            let archive: ZIPFoundation.Archive?
            if count > 1 {
                let writer: ZIPFoundation.Archive = try ZIPFoundation.Archive(url: output, accessMode: .create)
                archive = writer
            } else { archive = nil }
            for index in 0..<count {
                try Task.checkCancellation()
                var input = page(index)
                if let version {
                    let rendered = folder.appending(path: "\(index)-\(version).png")
                    if fm.fileExists(atPath: rendered.path) { input = rendered }
                }
                guard let source = CGImageSourceCreateWithURL(input as CFURL, nil),
                      let type = CGImageSourceGetType(source),
                      let ext = UTType(type as String)?.preferredFilenameExtension else { throw ComicIssue.invalid }
                if let archive {
                    try archive.addEntry(with: String(format: "%04d.", index+1) + ext, fileURL: input)
                } else {
                    let image = directory.appending(path: base + "." + ext)
                    try fm.copyItem(at: input, to: image)
                    return image
                }
            }
            return output
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    static func library() throws -> [Comic] {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .compactMap { url in
                guard let data = try? Data(contentsOf: url.appending(path: "book.json")) else { return nil }
                return try? JSONDecoder().decode(Comic.self, from: data)
            }
    }
}

enum ComicIssue: String, LocalizedError {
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

    mutating func append(_ data: Data) throws {
        try Task.checkCancellation()
        bytes += data.count
        guard count < 2000, data.count <= Self.pageLimit, bytes <= 2_147_483_648 else { throw ComicIssue.limit }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 64_000_000 / h else { throw ComicIssue.invalid }
        try data.write(to: staging.appending(path: String(count)))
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

    static func archive(_ url: URL) throws -> Comic {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var job = try ComicImport()
        defer { job.discard() }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 4) ?? Data()
        if magic == Data("Rar!".utf8) {
            let rar = try Unrar.Archive(fileURL: url)
            guard !rar.isVolume, !rar.isHeaderEncrypted else { throw ComicIssue.protectedFile }
            let entries = try rar.entries().filter { !$0.directory && image($0.fileName) }
                .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
            for entry in entries {
                guard !entry.encrypted else { throw ComicIssue.protectedFile }
                guard entry.uncompressedSize <= pageLimit else { throw ComicIssue.limit }
                var data = Data()
                try rar.extract(entry) { chunk, progress in
                    if data.count + chunk.count > pageLimit { progress.cancel() }
                    else { data.append(chunk) }
                }
                guard data.count == entry.uncompressedSize else { throw ComicIssue.invalid }
                try job.append(data)
            }
        } else {
            let zip = try ZIPFoundation.Archive(url: url, accessMode: .read)
            let entries = zip.filter { $0.type == .file && image($0.path) }
                .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            for entry in entries {
                guard entry.uncompressedSize <= pageLimit else { throw ComicIssue.limit }
                var data = Data()
                let checksum = try zip.extract(entry) { chunk in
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
