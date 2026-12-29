import SwiftUI
import NaturalLanguage
import Vision
import os
import StoreKit
import Translation
import PhotosUI
import UniformTypeIdentifiers

private func themed(_ light: UIColor, _ dark: UIColor) -> Color {
    Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? dark : light })
}
private let paper = themed(UIColor(red: 1, green: 0.974, blue: 0.92, alpha: 1), UIColor(white: 0.085, alpha: 1))
private let card = themed(.white, UIColor(white: 0.155, alpha: 1))
private let previewPaper = themed(UIColor(red: 1, green: 0.93, blue: 0.74, alpha: 1), UIColor(white: 0.19, alpha: 1))
private let outline = themed(.black, UIColor(white: 0.39, alpha: 1))
private let sunshine = Color(red: 1, green: 0.865, blue: 0.24)

private enum Artwork {
    static let english = panel("PepperEN")
    static let spanish = panel("PepperES")

    // Both editions use the same 1200 × 1660 page layout.
    private static func panel(_ name: String) -> UIImage {
        guard let url = Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "Retro"),
              let page = UIImage(contentsOfFile: url.path)?.cgImage,
              let detail = page.cropping(to: CGRect(x: 50, y: 794, width: 360, height: 470))
        else { return UIImage() }
        return UIImage(cgImage: detail)
    }

}

private extension View {
    func ink(_ fill: Color = paper, raised: Bool = true) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        return background(shape.fill(fill).shadow(color: raised ? .black : .clear, radius: 0, x: 3, y: 4))
            .overlay(shape.strokeBorder(fill == sunshine ? .black : outline, lineWidth: 2))
    }
}

private enum SectionTab: String, CaseIterable {
    case library = "Library", process = "Process", settings = "Settings"
    var symbol: String {
        switch self {
        case .library: "books.vertical"
        case .process: "bubble.left.and.bubble.right"
        case .settings: "gearshape"
        }
    }
}

struct ComicHome: View {
    @Environment(\.locale) private var locale
    @State private var tab = SectionTab.process
    @State private var files = false
    #if targetEnvironment(macCatalyst)
    @State private var chooseImages = false
    #else
    @State private var photos: [PhotosPickerItem] = []
    #endif
    @State private var books: [Comic] = []
    @State private var libraryRevision = 0
    @State private var scrollPosition = ScrollPosition(edge: .top)
    private struct OpenBook: Identifiable {
        let book: Comic
        let inReader: Bool
        var id: UUID { book.id }
    }
    @State private var reading: OpenBook?
    @State private var importFolder: URL?
    @State private var selection: Set<UUID> = []
    @State private var pendingRemoval: [Comic] = []
    @State private var deleting = false
    @State private var importing = false
    @State private var issue: String?
    @AppStorage("target") private var target = "es"
    @State private var choices: [String] = []
    @State private var editing: Comic?
    @State private var exportBook: Comic?

    private static let formats = ["cbz","cbr","zip","rar"].compactMap { UTType(filenameExtension: $0) }
    private var layout: some View {
        VStack(spacing: 0) {
            AdBanner(atScreenTop: true)
            GeometryReader { geo in
                let width = min(geo.size.width - 24, 490)
                ScrollView {
                    VStack(alignment: .leading, spacing: tab == .process ? min(22, max(12, (geo.size.height - (width - 16) * 235 / 360 - 192) / 3)) : 14) {
                        switch tab {
                        case .process: process(width, geo.size.height)
                        case .library: library
                        case .settings:
                            SettingsView(target: $target, choices: choices)
                        }
                    }.frame(width: width, alignment: .leading).padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollPosition($scrollPosition)
                .onChange(of: tab) { scrollPosition.scrollTo(edge: .top) }
            }
            if tab == .library && !selection.isEmpty {
                selectionBar
            } else {
                navigation
            }
        }
        .background(paper.ignoresSafeArea()).foregroundStyle(.primary).buttonStyle(.plain).tint(.primary)
        .overlay {
            if importing || deleting {
                ZStack {
                    Color.black.opacity(0.3).ignoresSafeArea()
                    ProgressView(deleting ? "Deleting…" : "Importing pages…").padding(24).ink()
                }
            }
        }
    }

    private var importer: some View {
        layout.task { reload() }
        .task {
            let available = await LanguageAvailability().supportedLanguages
            let codes = available.map { $0.minimalIdentifier }
            if !Task.isCancelled { choices = codes }
        }
        .fileImporter(isPresented: $files, allowedContentTypes: Self.formats) { result in
            start {
                let url = try result.get()
                return try await Task.detached(priority: .userInitiated) { try ComicImport.archive(url) }.value
            }
        }
        #if !targetEnvironment(macCatalyst)
        .fileDialogDefaultDirectory(URL.documentsDirectory)
        .onChange(of: photos) { _, items in
            guard !items.isEmpty else { return }
            photos = []
            start {
                var job = try ComicImport()
                defer { job.discard() }
                for item in items {
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw ComicIssue.invalid }
                    try job.append(data)
                }
                return try job.finish(title: String(localized: "Photos", bundle: locale.appBundle, locale: locale) + " · " + Date.now.formatted(.dateTime.day().month().year().hour().minute().locale(locale)))
            }
        }
        #endif
    }

    var body: some View {
        GeometryReader { window in
            importer.fullScreenCover(item: $reading, onDismiss: {
                if let folder = importFolder { Comic.discardPending(at: folder) }
                importFolder = nil
                reload()
                if tab == .library { scrollPosition.scrollTo(edge: .top) }
            }) { route in
                ComicReader(book: route.book, target: target, choices: choices,
                            windowTop: window.safeAreaInsets.top, startInReader: route.inReader) {
                    tab = .library
                    reading = nil
                }
            }
        }
        .sheet(item: $editing) { book in
            ComicEditor(book: book) { update in
                try update.saveDetails()
                reload()
            }
        }
        .sheet(item: $exportBook) { book in
            ComicExportSheet(book: book)
        }
        .alert("Comics Translator", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: { Text(LocalizedStringKey(issue ?? "")) }
        .alert(pendingRemoval.count == 1 ? "Delete this book?" : "Delete \(pendingRemoval.count) books?",
               isPresented: Binding(get: { !pendingRemoval.isEmpty }, set: { if !$0 { pendingRemoval = [] } }),
               presenting: pendingRemoval) { targets in
            Button("Delete", role: .destructive) { deleteBooks(targets) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes the selected books and their translations from this device. Original files and photos are kept.")
        }
    }

    private func deleteBooks(_ targets: [Comic]) {
        guard !deleting else { return }
        deleting = true
        Task {
            let failures = await Task.detached(priority: .userInitiated) {
                var failed: [String] = []
                for book in targets {
                    do {
                        try Comic.removeBook(at: book.folder)
                    } catch {
                        failed.append(book.title)
                    }
                }
                return failed
            }.value
            selection.removeAll()
            reload()
            deleting = false
            if !failures.isEmpty { issue = String(localized: "Couldn’t delete", bundle: locale.appBundle, locale: locale) + " " + failures.joined(separator: ", ") }
        }
    }

    private func toggleSelection(_ book: Comic) {
        if !selection.insert(book.id).inserted { selection.remove(book.id) }
    }

    private func tapBook(_ book: Comic) {
        if selection.isEmpty { open(book) } else { toggleSelection(book) }
    }

    private var selectionBar: some View {
        HStack {
            Button("Cancel") { selection.removeAll() }.frame(minHeight: 48)
            Spacer()
            Text("\(selection.count) selected").fontWeight(.heavy).monospacedDigit()
            Spacer()
            Button(role: .destructive) {
                pendingRemoval = books.filter { selection.contains($0.id) }
            } label: {
                Image(systemName: "trash.fill").font(.title2).foregroundStyle(.white)
                    .frame(width: 58, height: 48).ink(Color(red: 0.8, green: 0.1, blue: 0.12))
            }.accessibilityLabel("Delete selected books")
        }
        .font(.headline).padding(.horizontal, 16).padding(.vertical, 13)
        .overlay(alignment: .top) { Rectangle().frame(height: 2) }
    }

    private func selectionButton(_ book: Comic) -> some View {
        let selected = selection.contains(book.id)
        return Button { toggleSelection(book) } label: {
            Circle().fill(selected ? sunshine : .white.opacity(0.62))
                .overlay(Circle().strokeBorder(.black.opacity(0.85), lineWidth: 2))
                .overlay {
                    if selected { Image(systemName: "checkmark").foregroundStyle(.black).font(.system(size: 15, weight: .black)) }
                }
                .frame(width: 26, height: 26)
                .compositingGroup().shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                .frame(width: 46, height: 46).contentShape(Rectangle())
        }
        .accessibilityLabel(selected ? "Deselect \(book.title)" : "Select \(book.title)" as LocalizedStringKey)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func reload() {
        do {
            books = try Comic.library()
            libraryRevision += 1
        } catch { issue = error.localizedDescription }
    }

    private func open(_ book: Comic, inReader: Bool = true) {
        let targetKey = "bookTarget-" + book.id.uuidString
        if UserDefaults.standard.string(forKey: targetKey) == nil {
            var initialTarget = target
            if inReader, let versions = try? book.versions(),
               let version = versions.max(by: { $0.value < $1.value })?.key,
               let prefix = (["auto"] + OCRLanguage.allCases.map(\.rawValue)).first(where: { version.hasPrefix($0 + "-") }) {
                initialTarget = String(version.dropFirst(prefix.count + 1))
                UserDefaults.standard.set(prefix, forKey: "bookSource-" + book.id.uuidString)
            }
            UserDefaults.standard.set(initialTarget, forKey: targetKey)
        }
        importFolder = book.isPending ? book.folder : nil
        reading = OpenBook(book: book, inReader: inReader)
    }

    private func start(_ load: @escaping () async throws -> Comic) {
        guard !importing else { return }
        importing = true
        Task {
            defer { importing = false }
            do { open(try await load(), inReader: false) }
            catch { issue = error.localizedDescription }
        }
    }

    private func heading(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.system(size: 31, weight: .heavy)).tracking(-1)
    }

    @ViewBuilder private func process(_ width: CGFloat, _ height: CGFloat) -> some View {
        let panelWidth = (width - 16) / 2
        let panelHeight = min(panelWidth * 470 / 360, max(panelWidth, height - 228))
        HStack(spacing: 16) {
            ForEach([Artwork.english, Artwork.spanish], id: \.self) { panel in
                Image(uiImage: panel).resizable().scaledToFill()
                    .frame(width: panelWidth, height: panelHeight, alignment: .top)
                    .clipped().border(.black, width: 2)
            }
        }
        .overlay {
            Image(systemName: "arrow.right").font(.system(size: 24, weight: .black))
                .frame(width: 46, height: 46)
                .foregroundStyle(.black).background(Circle().fill(sunshine))
                .overlay(Circle().strokeBorder(.black, lineWidth: 2.5))
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("English: Books are great! Spanish: ¡Los libros son geniales!")
        heading("Import a comic")
        Button { files = true } label: { action("Open CBR or CBZ", "folder", sunshine) }
        #if targetEnvironment(macCatalyst)
        Button { chooseImages = true } label: { action("Choose images", "photo.on.rectangle", paper) }
            .fileImporter(isPresented: $chooseImages, allowedContentTypes: [.image], allowsMultipleSelection: true) { result in
                start {
                    let urls = try result.get()
                    return try await Task.detached(priority: .userInitiated) {
                        guard let first = urls.first else { throw ComicIssue.invalid }
                        var job = try ComicImport()
                        defer { job.discard() }
                        for url in urls {
                            let scoped = url.startAccessingSecurityScopedResource()
                            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                            try job.append(Data(contentsOf: url, options: .mappedIfSafe))
                        }
                        return try job.finish(title: first.deletingPathExtension().lastPathComponent)
                    }.value
                }
            }
        #else
        PhotosPicker(selection: $photos, maxSelectionCount: 2000, selectionBehavior: .ordered, matching: .images) {
            action("Choose images", "photo.on.rectangle", paper)
        }
        #endif
    }

    private func action(_ text: LocalizedStringKey, _ symbol: String, _ fill: Color) -> some View {
        HStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 31, weight: .semibold)).frame(width: 40)
            Text(text).font(.system(size: 23, weight: .heavy)).minimumScaleFactor(0.7).lineLimit(1)
            Spacer(minLength: 0)
            Image(systemName: "arrow.right").font(.title2.bold())
        }.padding(.horizontal, 16).frame(maxWidth: .infinity, minHeight: 66)
            .foregroundStyle(fill == sunshine ? Color.black : Color.primary).ink(fill)
    }

    @ViewBuilder private var library: some View {
        heading("Library")
        if books.isEmpty {
            Text("Import a comic to start your library.")
            Button { tab = .process } label: { action("Import a comic", "plus", sunshine) }
        }
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 16, alignment: .top), GridItem(.flexible(), alignment: .top)], spacing: 22) {
            ForEach(books) { book in
                let page = UserDefaults.standard.integer(forKey: "page-" + book.id.uuidString)
                let read = book.isRead == true
                VStack(alignment: .leading, spacing: 8) {
                    ZStack(alignment: .bottomTrailing) {
                        Button { tapBook(book) } label: {
                            Color.clear.aspectRatio(2/3, contentMode: .fit)
                                .overlay { PageImage(url: book.page(book.cover), limit: 760, trim: book.trimsEdges, cover: true) }
                                .clipShape(RoundedRectangle(cornerRadius: 9)).ink(paper)
                                .overlay(alignment: .topLeading) {
                                    Image(systemName: read ? "checkmark.circle.fill" : "circle.fill")
                                        .font(.system(size: read ? 20 : 12)).foregroundStyle(read ? .green : sunshine)
                                        .background(Circle().fill(.white).padding(-2))
                                        .shadow(radius: 2).padding(10)
                                }
                                .overlay(alignment: .bottom) {
                                    if page > 0 && !read {
                                        ProgressView(value: Double(page+1), total: Double(book.count))
                                            .tint(sunshine).background(.black).padding(.horizontal, 4).padding(.bottom, 3)
                                    }
                                }
                        }
                        .accessibilityLabel(selection.isEmpty ? Text("Open \(book.title)") : Text(book.title))
                        .accessibilityAddTraits(selection.contains(book.id) ? .isSelected : [])
                        if selection.isEmpty {
                            Menu {
                                Button("Edit", systemImage: "pencil") { editing = book }
                                Button("Export", systemImage: "square.and.arrow.up") { exportBook = book }
                                Button(read ? "Mark as unread" : "Mark as read", systemImage: read ? "circle" : "checkmark.circle") {
                                    var updated = book
                                    updated.isRead = !read
                                    do { try updated.saveDetails(); reload() }
                                    catch { issue = error.localizedDescription }
                                }
                                Divider()
                                Button("Delete", systemImage: "trash", role: .destructive) { pendingRemoval = [book] }
                            } label: {
                                Image(systemName: "ellipsis").font(.headline.bold()).frame(width: 36, height: 32)
                                    .ink(card, raised: false).frame(width: 46, height: 46).contentShape(Rectangle())
                            }.padding(3).accessibilityLabel("Options for \(book.title)")
                        }
                    }
                    .overlay(alignment: .topTrailing) { selectionButton(book) }
                    Button { tapBook(book) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            LibraryLanguages(book: book, revision: libraryRevision)
                            Text(read ? (book.count == 1 ? "Read · 1 page" : "Read · \(book.count) pages") : "Page \(page+1) of \(book.count)" as LocalizedStringKey).font(.caption)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                }
            }
        }.padding(.horizontal, 4).padding(.bottom, 8)
    }

    private var navigation: some View {
        HStack(spacing: 6) {
            ForEach(SectionTab.allCases, id: \.self) { item in
                Button { tab = item } label: {
                    VStack(spacing: 3) {
                        Image(systemName: item.symbol).font(.system(size: 25, weight: .bold))
                        Text(LocalizedStringKey(item.rawValue)).font(.system(size: 16, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.65)
                    }.frame(maxWidth: .infinity, minHeight: 58).contentShape(Rectangle())
                        .foregroundStyle(item == tab ? Color.black : Color.primary)
                        .background { if item == tab { Color.clear.ink(sunshine) } }
                }.accessibilityAddTraits(item == tab ? .isSelected : [])
            }
        }.padding(.horizontal, 12).padding(.vertical, 8).overlay(alignment: .top) { Rectangle().frame(height: 2) }
    }
}

struct PageImage: View {
    let url: URL
    let limit: Int
    let trim: Bool
    var cover = false
    private struct Request: Equatable {
        let url: URL
        let trim: Bool
    }
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                let ratio = Double(image.width) / Double(image.height)
                let fill = cover && trim && abs(ratio * 1.5 - 1) < 0.08
                Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: fill ? .fill : .fit)
            }
            else if failed { Text("Unable to display this page.") }
            else { ProgressView() }
        }.task(id: Request(url: url, trim: trim)) {
            image = nil
            failed = false
            let result = await Task.detached(priority: .userInitiated) { [url, limit, trim] () -> CGImage? in
                guard let input = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                guard let thumb = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: limit
                ] as CFDictionary) else { return nil }
                return trim ? BlackEdgeCrop.trim(thumb) : thumb
            }.value
            guard !Task.isCancelled else { return }
            image = result
            failed = result == nil
        }
    }
}

private struct LibraryLanguages: View {
    let book: Comic
    let revision: Int
    @Environment(\.locale) private var locale
    @State private var pair: (source: String?, target: String)?

    var body: some View {
        Group {
            if let pair {
                let from = pair.source.map { locale.displayName($0) }
                    ?? String(localized: "Original", bundle: locale.appBundle, locale: locale)
                Text(verbatim: from + " → " + locale.displayName(pair.target))
            } else {
                Text("Original")
            }
        }
        .font(.headline.weight(.heavy)).lineLimit(2).minimumScaleFactor(0.8)
        .task(id: revision) {
            let result = await LibraryLanguageLookup.shared.languages(for: book)
            if !Task.isCancelled { pair = result }
        }
    }
}

// Serialize fallback OCR so scrolling through an older library never starts
// several Vision jobs at once. New translations already know their source.
private actor LibraryLanguageLookup {
    static let shared = LibraryLanguageLookup()

    func languages(for book: Comic) -> (source: String?, target: String)? {
        guard !Task.isCancelled, let versions = try? book.versions(), !versions.isEmpty else { return nil }
        let defaults = UserDefaults.standard
        let id = book.id.uuidString
        let prefix = defaults.string(forKey: "bookSource-" + id) ?? "auto"
        let preferred = prefix + "-" + (defaults.string(forKey: "bookTarget-" + id) ?? "")
        let prefixes = ["auto"] + OCRLanguage.allCases.map(\.rawValue)
        // Prefer the reader's saved translation, then the most complete version.
        let sorted = versions.keys.sorted {
            if versions[$0] == versions[$1] { return $0 < $1 }
            return versions[$0, default: 0] > versions[$1, default: 0]
        }
        for version in (versions[preferred] == nil ? sorted : [preferred]) {
            guard let source = prefixes.first(where: { version.hasPrefix($0 + "-") }) else { continue }
            let target = String(version.dropFirst(source.count + 1))
            guard !target.isEmpty else { continue }
            let destination = Locale.Language(identifier: target).minimalIdentifier
            if source != "auto" { return (Locale.Language(identifier: source).minimalIdentifier, destination) }
            let key = "bookDetected-" + id
            if let saved = defaults.string(forKey: key) { return (saved == "und" ? nil : saved, destination) }
            let detected = inferSource(book, version: version)
            if !Task.isCancelled, !book.isPending, defaults.string(forKey: key) == nil,
               FileManager.default.fileExists(atPath: book.folder.path) {
                defaults.set(detected ?? "und", forKey: key)
            }
            return (detected, destination)
        }
        return nil
    }

    private func inferSource(_ book: Comic, version: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        var sampled = 0, letters = 0
        for i in 0..<book.count {
            guard !Task.isCancelled, sampled < 3 else { break }
            guard FileManager.default.fileExists(atPath: book.folder.appending(path: "\(i)-\(version).png").path) else { continue }
            sampled += 1
            let text: String = autoreleasepool {
                guard let file = CGImageSourceCreateWithURL(book.page(i) as CFURL, nil),
                      let image = CGImageSourceCreateThumbnailAtIndex(file, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1600
                      ] as CFDictionary) else { return "" }
                let request = VNRecognizeTextRequest()
                request.automaticallyDetectsLanguage = true
                request.usesLanguageCorrection = false
                request.preferBackgroundProcessing = true
                try? VNImageRequestHandler(cgImage: image).perform([request])
                return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ") ?? ""
            }
            letters += text.filter(\.isLetter).count
            recognizer.processString(text.lowercased() + " ")
            if letters >= 20, let best = recognizer.languageHypotheses(withMaximum: 1).first,
               best.value >= 0.8 { return best.key.rawValue }
        }
        return nil
    }
}

private extension Locale {
    var appBundle: Bundle {
        guard let code = language.languageCode?.identifier,
              let url = Bundle.main.url(forResource: code, withExtension: "lproj") else { return .main }
        return Bundle(url: url) ?? .main
    }

    func displayName(_ code: String) -> String {
        let name = localizedString(forIdentifier: code) ?? code
        return name.prefix(1).uppercased(with: self) + name.dropFirst()
    }

    func translationChoices(_ choices: [String], including target: String) -> [String] {
        let codes = choices.isEmpty ? OCRLanguage.allCases.map { Locale.Language(identifier: $0.rawValue).minimalIdentifier } : choices
        return Set(codes + [target]).sorted { displayName($0) < displayName($1) }
    }
}

private struct DestinationPicker: View {
    @Environment(\.locale) private var locale
    @Binding var target: String
    let choices: [String]

    private var languages: [String] {
        locale.translationChoices(choices, including: target)
    }

    var body: some View {
        Menu {
            Picker("Translate to", selection: $target) {
                ForEach(languages, id: \.self) { Text(locale.displayName($0)).tag($0) }
            }
        } label: {
            HStack(spacing: 10) {
                Text("Translate to").font(.headline.weight(.heavy))
                Spacer(minLength: 0)
                Text(locale.displayName(target)).font(.headline).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.down").font(.subheadline.bold())
            }.padding(.horizontal, 16).padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 56).ink(card, raised: false)
        }.buttonStyle(.plain)
    }
}

// A cover presented as Photos dismisses can report a zero top inset.
// Use the presenting window’s safe area once, even if the cover already has one.
private extension View {
    func readerHeaderInset(_ windowTop: CGFloat) -> some View {
        GeometryReader { cover in
            self.padding(.top, max(0, windowTop - cover.safeAreaInsets.top) + 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }
}

private struct ComicReader: View {
    @Environment(\.locale) private var locale
    let book: Comic
    let windowTop: CGFloat
    @AppStorage("darkMode") private var darkMode = false
    // Preserve legacy filenames only. Recognition always runs automatically.
    private let versionPrefix: String
    @AppStorage private var target: String
    let choices: [String]
    @State private var expanded: Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = LabStore()
    @State private var index: Int
    @State private var original = false
    @State private var message: String?
    @State private var allPages: Bool
    @State private var processingPage: Int?
    @State private var stopping = false
    @State private var finished = false
    @State private var retry = false
    let closeReader: () -> Void

    init(book: Comic, target: String, choices: [String], windowTop: CGFloat, startInReader: Bool,
         closeReader: @escaping () -> Void) {
        _allPages = State(initialValue: !startInReader && book.count > 1)
        self.closeReader = closeReader
        _expanded = State(initialValue: startInReader)
        self.windowTop = windowTop
        self.book = book
        versionPrefix = UserDefaults.standard.string(forKey: "bookSource-" + book.id.uuidString) ?? "auto"
        _target = AppStorage(wrappedValue: target, "bookTarget-" + book.id.uuidString)
        self.choices = choices
        _index = State(initialValue: min(book.count-1, max(0, UserDefaults.standard.integer(forKey: "page-" + book.id.uuidString))))
    }

    private func output(_ page: Int) -> URL {
        book.folder.appending(path: "\(page)-\(versionPrefix)-\(target).png")
    }
    private var saved: URL { output(index) }
    private var working: Bool { processingPage != nil || store.isWorking }
    @State private var translated = false
    @State private var translationRevision = 0
    private func checkSaved() { translated = !book.isPending && FileManager.default.fileExists(atPath: saved.path) }
    private var targetName: String { locale.displayName(target) }

    private var readyToRead: Bool { finished && !working }

    private var readingMessage: String? { allPages && !retry ? nil : message }

    private var translationHeading: some View {
        Text(readyToRead ? "Ready to read" : (allPages ? "Translate a book" : "Translate a page"))
            .font(.system(size: 31, weight: .heavy)).tracking(-1)
    }

    private var readingActions: some View {
        HStack(spacing: 14) {
            Button {
                finished = false
                retry = false
                original = true
                message = nil
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 18, weight: .bold))
                    .frame(width: 44, height: 44).ink(card, raised: false)
            }.accessibilityLabel("Back to translation settings")
            Button(action: read) {
                Label("Read", systemImage: "book.fill")
                    .font(.title3.weight(.heavy))
                    .frame(maxWidth: .infinity, minHeight: 54).foregroundStyle(.black).ink(sunshine)
            }
        }
    }

    private var previewURL: URL {
        if let processingPage { return book.page(processingPage) }
        return translated && !original ? saved : book.page(index)
    }

    private func turn(_ delta: Int) -> some View {
        let enabled = (0..<book.count).contains(index + delta)
        return Button { move(delta) } label: {
            Image(systemName: delta < 0 ? "chevron.left" : "chevron.right")
                .font(.headline.bold()).frame(width: 44, height: 44).ink(card, raised: false)
        }.accessibilityLabel(delta < 0 ? "Previous page" : "Next page")
            .disabled(!enabled || working).opacity(enabled ? 1 : 0.3)
    }

    private var previewImage: some View {
        PageImage(url: previewURL, limit: 960, trim: book.trimsEdges).id(translationRevision)
            .frame(maxWidth: 194, maxHeight: .infinity)
            .shadow(color: .black.opacity(0.22), radius: 4, y: 3)
    }

    @ViewBuilder private var preview: some View {
        if book.count == 1 {
            previewImage.frame(maxWidth: .infinity).frame(height: 204)
                .padding(16).ink(previewPaper, raised: false)
        } else {
            VStack(spacing: 10) {
                HStack {
                    turn(-1)
                    Spacer(minLength: 4)
                    Button { expanded = true } label: {
                        previewImage
                    }.accessibilityLabel("Open reader")
                    Spacer(minLength: 4)
                    turn(1)
                }.padding(.horizontal, 12).frame(height: 204)
                Button { expanded = true } label: {
                    Label("Open reader", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.bold()).frame(minHeight: 36)
                }
            }.padding(.top, 16).padding(.bottom, 4).ink(previewPaper, raised: false)
        }
    }

    private var readingPreview: some View {
        Button(action: read) {
            PageImage(url: previewURL, limit: 1800, trim: book.trimsEdges)
                .id(translationRevision)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .shadow(color: .black.opacity(0.24), radius: 5, y: 3)
        }
        .accessibilityLabel("Read")
        .containerRelativeFrame(.vertical) { height, _ in
            max(220, min(520, height - (readingMessage == nil ? 252 : 320)))
        }
        .padding(12).ink(previewPaper, raised: false)
    }

    private func read() {
        if allPages {
            index = 0
            UserDefaults.standard.set(0, forKey: "page-" + book.id.uuidString)
        }
        original = false
        expanded = true
    }

    @ViewBuilder private var controls: some View {
        DestinationPicker(target: $target, choices: choices).disabled(working)
        if let page = processingPage {
            VStack(alignment: .leading, spacing: 8) {
                Text(allPages ? "Page \(page+1) of \(book.count)" : "Page \(page+1)").bold()
                if allPages { ProgressView(value: Double(page), total: Double(book.count)) }
                Text(LocalizedStringKey(store.translationInProgress ? store.translationStatus : (store.typesetting ? "Lettering…" : "Preparing page…"))).font(.footnote)
            }
        } else {
            let replace = !allPages && translated
            Button {
                Task { await translate(replace: replace) }
            } label: {
                Label(allPages ? "Translate all \(book.count) pages" : (replace ? "Translate again" : "Translate page"),
                      systemImage: "character.bubble")
                    .font(.title3.weight(.heavy)).frame(maxWidth: .infinity, minHeight: 60).foregroundStyle(.black).ink(sunshine)
            }
            if replace {
                Button(original ? "Show translation" : "Show original") { original.toggle() }
                    .font(.subheadline.weight(.semibold))
            }
            if !allPages && book.count > 1 {
                Button("Translate all \(book.count) pages") {
                    allPages = true
                    Task { await translate() }
                }.font(.subheadline.bold())
            }
        }
        if let message { Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true) }
    }

    var body: some View {
        if expanded {
            BookReader(book: book, version: versionPrefix + "-" + target, windowTop: windowTop,
                       index: $index, original: $original, close: closeReader, translate: {
                allPages = false
                finished = false
                retry = false
                expanded = false
            })
        } else {
            translationScreen.preferredColorScheme(darkMode ? .dark : .light)
        }
    }

    private var translationScreen: some View {
        let attempt = store.translationAttemptID
        return VStack(spacing: 0) {
            HStack {
                if processingPage != nil {
                    Button(stopping ? "Stopping…" : "Cancel") {
                        stopping = true
                        store.cancelTranslation()
                    }.disabled(stopping)
                    Spacer()
                } else if readyToRead {
                    Spacer()
                    Button("Done") { dismiss() }
                } else {
                    Button("Cancel") { dismiss() }
                    Spacer()
                }
            }.font(.headline.bold()).frame(minHeight: 44)
                .padding(.horizontal, 18).padding(.vertical, 8)
            Divider()
            ScrollView {
                VStack(alignment: readyToRead ? .center : .leading, spacing: 18) {
                    translationHeading
                    if !readyToRead && book.count > 1 {
                        HStack {
                            Text(book.title).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("Page \((processingPage ?? index)+1) of \(book.count)").bold().fixedSize().monospacedDigit()
                        }.font(.subheadline)
                    }
                    if readyToRead {
                        readingPreview
                        if let message = readingMessage {
                            Text(message).font(.footnote).multilineTextAlignment(.center)
                        }
                        readingActions
                    } else {
                        preview.disabled(working)
                        controls
                    }
                }.frame(maxWidth: 480).padding(18)
            }
            .defaultScrollAnchor(readyToRead ? .center : .top, for: .alignment)
            .scrollBounceBehavior(.basedOnSize)
            AdBanner()
        }.readerHeaderInset(windowTop).background(paper.ignoresSafeArea()).foregroundStyle(.primary).buttonStyle(.plain).tint(.primary)
            .onAppear {
                checkSaved()
                MobileAdsService.shared.preload()
            }
            .onChange(of: target) { finished = false; retry = false }
            .onChange(of: saved) {
                checkSaved()
                original = false
                message = nil
            }
            .translationTask(store.translationConfig) { session in
                await store.performTranslation(session, attemptID: attempt)
            }
    }

    private func move(_ delta: Int) {
        guard !working, (0..<book.count).contains(index + delta) else { return }
        index += delta
        finished = false
        checkSaved()
        UserDefaults.standard.set(index, forKey: "page-" + book.id.uuidString)
        original = false
        message = nil
    }

    private func translate(replace: Bool = false) async {
        guard !working else { return }
        let range = allPages ? 0..<book.count : index..<(index+1)
        processingPage = range.lowerBound
        stopping = false
        finished = false
        retry = false
        message = nil
        original = false
        // Keep language inference sequential and scoped to this run. Lettering uses
        // the store's separate worker so it never waits for the next page's OCR.
        let processor = LabWorker()
        var ahead: Task<LabResult, Error>?
        var completed = 0
        var partial = 0
        var runError: String?
        var lastError: String?
        var sourceCounts: [String: Int] = [:]
        defer {
            // Keep the file prefix ("auto") separate from the language shown in Library.
            if let source = sourceCounts.max(by: { $0.value < $1.value })?.key {
                UserDefaults.standard.set(source, forKey: "bookDetected-" + book.id.uuidString)
            }
            ahead?.cancel()
            store.endBook()
            processingPage = nil
            checkSaved()
            translationRevision += 1
        }

        guard !Task.isCancelled else { return }
        let ad = Task { @MainActor in
            await MobileAdsService.shared.presentForTranslation { stopping }
        }

        for number in range {
            if stopping || Task.isCancelled { break }
            let destination = output(number)
            if !replace && FileManager.default.fileExists(atPath: destination.path) {
                // A saved page may have appeared while we were working.
                if let pending = ahead {
                    pending.cancel()
                    _ = await pending.result
                    ahead = nil
                }
                completed += 1
                continue
            }
            processingPage = number
            let prepared = ahead ?? store.preparePage(book.page(number), on: processor)
            ahead = nil
            await store.useBookPage(prepared)
            if stopping { break }
            if let error = store.error { lastError = error; continue }
            guard (store.result?.ocr.recognizedCount ?? 0) > 0 else {
                lastError = lastError ?? String(localized: "No readable text found on this page.", bundle: locale.appBundle, locale: locale)
                continue
            }
            guard let detected = store.result?.ocr.language else { continue }
            if Locale.Language(identifier: detected).minimalIdentifier == Locale.Language(identifier: target).minimalIdentifier {
                // Already in the chosen language. The reader uses the original page.
                completed += 1
                continue
            }
            await store.refreshTargets()
            if stopping { break }
            guard store.targets.contains(where: { $0.id == target }) else {
                lastError = String(localized: "Translation from \(locale.displayName(detected)) to \(targetName) is unavailable on this device.", bundle: locale.appBundle, locale: locale)
                continue
            }
            store.selectTarget(target)
            // A language download can present its own system sheet.
            if store.selectedTarget?.installed != true {
                await ad.value
                if stopping { break }
            }
            // Bound the extra decoded images to one page. Avoid competing with
            // downloads or adding pressure on low-memory or hot devices.
            let next = number + 1
            let info = ProcessInfo.processInfo
            if range.contains(next), store.selectedTarget?.installed == true,
               !info.isLowPowerModeEnabled, info.thermalState != .serious, info.thermalState != .critical,
               os_proc_available_memory() > 768 * 1024 * 1024,
               replace || !FileManager.default.fileExists(atPath: output(next).path) {
                ahead = store.preparePage(book.page(next), on: processor)
            }
            await store.translateAndLetter()
            if stopping { break }
            if let error = store.translationError {
                lastError = locale.appBundle.localizedString(forKey: error, value: nil, table: nil)
                // A missing pack or failed session should not prompt once per page.
                if store.selectedTarget?.installed != true || error.contains("stopped responding") {
                    runError = lastError
                    break
                }
                continue
            }
            guard let page = store.typesetResult, page.printedCount > 0 else {
                lastError = store.typesetError ?? String(localized: "No translated text fit this page.", bundle: locale.appBundle, locale: locale)
                continue
            }
            do {
                try await Task.detached(priority: .userInitiated) {
                    guard let data = UIImage(cgImage: page.image).pngData() else { throw ComicIssue.invalid }
                    try data.write(to: destination, options: .atomic)
                }.value
                completed += 1
                if detected != "und" { sourceCounts[detected, default: 0] += 1 }
                if page.skippedCount > 0 { partial += 1 }
            } catch {
                runError = error.localizedDescription
                break
            }
        }
        // A fast book must not replace the progress UI under a visible ad.
        await ad.value
        if stopping || Task.isCancelled {
            if book.isPending {
                dismiss()
                return
            }
            message = String(localized: "Stopped. Finished pages are saved.", bundle: locale.appBundle, locale: locale)
            return
        }

        // A page can fall back to its original. An aborted batch cannot be published.
        if let runError {
            message = runError
            return
        }
        guard completed > 0 else {
            message = lastError ?? String(localized: "No readable text found on this page.", bundle: locale.appBundle, locale: locale)
            return
        }
        do { try book.commitImport() }
        catch { message = error.localizedDescription; return }
        finished = true
        if allPages {
            retry = completed < book.count
            message = String(localized: "\(completed) of \(book.count) pages translated.", bundle: locale.appBundle, locale: locale)
            if retry { message = (message ?? "") + " " + String(localized: "Unfinished pages use the original.", bundle: locale.appBundle, locale: locale) + " " + (lastError ?? "") }
            else if partial > 0 { message = (message ?? "") + " " + String(localized: "Some text stayed in the original language.", bundle: locale.appBundle, locale: locale) }
        } else {
            message = lastError ?? (partial > 0 ? String(localized: "Some text stayed in the original language.", bundle: locale.appBundle, locale: locale) : nil)
        }
    }

}


struct ComicExportSheet: View {
    let book: Comic
    var currentPage: Int?
    var preferredVersion: String?
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var versions: [String: Int] = [:]
    @State private var version: String?
    @State private var pageVersions: [String] = []
    @State private var pageOnly = false
    @State private var bookFormat = Comic.ExportFormat.cbz
    @State private var pageFormat = Comic.ExportFormat.image
    @State private var job: Task<URL, Error>?
    @State private var share: SharedComic?
    @State private var issue: String?

    private var singlePage: Bool { book.count == 1 || pageOnly }
    private var editions: [String] { singlePage ? pageVersions : versions.keys.sorted() }
    private var edition: Binding<String?> {
        Binding(get: { version.flatMap { editions.contains($0) ? $0 : nil } },
                set: { version = $0 })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let currentPage, book.count > 1 {
                        Picker("Pages", selection: $pageOnly) {
                            Text("Whole book").tag(false)
                            Text("Page \(currentPage + 1)").tag(true)
                        }.pickerStyle(.segmented)
                    }
                    if !editions.isEmpty {
                        Picker("Edition", selection: edition) {
                            Text("Original").tag(nil as String?)
                            ForEach(editions, id: \.self) { key in
                                if singlePage {
                                    Text(label(key)).tag(Optional(key))
                                } else {
                                    Text("\(label(key)) · \(versions[key] ?? 0)/\(book.count) pages").tag(Optional(key))
                                }
                            }
                        }
                    } else {
                        LabeledContent("Edition") { Text("Original") }
                    }
                } header: {
                    Text(book.title).textCase(nil).lineLimit(2)
                } footer: {
                    if !singlePage, let version, (versions[version] ?? 0) < book.count {
                        Text("Pages without a saved translation will use the original image.")
                    }
                }

                if singlePage {
                    Picker("Format", selection: $pageFormat) {
                        Text("Image as saved").tag(Comic.ExportFormat.image)
                        Text(verbatim: "PNG").tag(Comic.ExportFormat.png)
                        Text(verbatim: "JPEG").tag(Comic.ExportFormat.jpeg)
                        Text(verbatim: "PDF").tag(Comic.ExportFormat.pdf)
                    }.pickerStyle(.inline)
                } else {
                    Picker("Format", selection: $bookFormat) {
                        Text("CBZ · Comic book").tag(Comic.ExportFormat.cbz)
                        Text(verbatim: "PDF").tag(Comic.ExportFormat.pdf)
                        Text("ZIP · Page images").tag(Comic.ExportFormat.zip)
                    }.pickerStyle(.inline)
                }
            }
            .disabled(job != nil)
            .overlay {
                if job != nil {
                    ProgressView("Preparing export…").padding(24).ink()
                }
            }
            .navigationTitle("Export comic").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if let job { job.cancel() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Export", action: export).disabled(job != nil)
                }
            }
        }
        .interactiveDismissDisabled(job != nil)
        .task {
            do {
                versions = try book.versions()
                if let currentPage {
                    pageVersions = versions.keys.filter { key in
                        FileManager.default.fileExists(atPath: book.folder.appending(path: "\(currentPage)-\(key).png").path)
                    }.sorted()
                } else if book.count == 1 {
                    pageVersions = versions.keys.sorted()
                }
                if let preferredVersion, versions[preferredVersion] != nil { version = preferredVersion }
            } catch { issue = error.localizedDescription }
        }
        .sheet(item: $share, onDismiss: { dismiss() }) { item in
            ComicShareSheet(url: item.url)
        }
        .alert("Export comic", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("OK") { issue = nil }
        } message: { Text(LocalizedStringKey(issue ?? "")) }
    }

    private func export() {
        guard job == nil else { return }
        let format = singlePage ? pageFormat : bookFormat
        let page = pageOnly ? currentPage : nil
        let task = Task.detached(priority: .userInitiated) { [book, version = edition.wrappedValue] in
            try book.export(version: version, format: format, pageIndex: page)
        }
        job = task
        Task {
            defer { job = nil }
            do {
                let url = try await task.value
                if task.isCancelled {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                } else {
                    share = SharedComic(url: url)
                }
            } catch is CancellationError {
                // Keep the options open so the user can change formats.
            } catch { issue = error.localizedDescription }
        }
    }

    private func label(_ version: String) -> String {
        if version.hasPrefix("auto-") { return locale.displayName(String(version.dropFirst(5))) }
        for source in OCRLanguage.allCases where version.hasPrefix(source.rawValue + "-") {
            let code = String(version.dropFirst(source.rawValue.count + 1))
            return locale.displayName(source.rawValue) + " → " + locale.displayName(code)
        }
        return version
    }
}

private struct SharedComic: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct ComicShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct ComicEditor: View {
    @State var book: Comic
    let save: (Comic) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    private var title: String { book.title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Title").font(.headline)
                    TextField("Comic title", text: $book.title).padding().ink(card, raised: false)
                    Toggle("Crop black edges", isOn: Binding(
                        get: { book.trimsEdges }, set: { book.cropBlackEdges = $0 }
                    )).font(.headline)
                    Text("Hides black borders on all pages in this book. Original files and exports stay unchanged.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Stepper("Cover · Page \(book.cover+1) of \(book.count)",
                            value: Binding(get: { book.cover }, set: { book.coverIndex = $0 }), in: 0...(book.count-1))
                        .font(.headline).disabled(book.count == 1)
                    PageImage(url: book.page(book.cover), limit: 820, trim: book.trimsEdges)
                        .frame(maxWidth: .infinity).frame(height: 280).padding(12).ink(card)
                    if let error { Text(error).foregroundStyle(.red) }
                }.padding(20)
            }.safeAreaInset(edge: .bottom, spacing: 0) { AdBanner().background(paper) }
                .background(paper).navigationTitle("Edit comic").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            book.title = title
                            do { try save(book); dismiss() }
                            catch { self.error = error.localizedDescription }
                        }.disabled(title.isEmpty)
                    }
                }
        }.tint(.primary)
    }
}

private enum AboutPage: String, Identifiable {
    case report = "Report a problem"
    case privacy = "Privacy policy"
    case terms = "Terms of use"
    case credits = "Credits"
    var id: String { rawValue }
}

private struct SettingsView: View {
    @AppStorage("appLanguage") private var appLanguage = AppLanguage.initial
    @Environment(\.locale) private var locale
    @AppStorage("darkMode") private var darkMode = false
    @ObservedObject private var ads = MobileAdsService.shared
    @Environment(\.openURL) private var openURL
    @Binding var target: String
    let choices: [String]
    @State private var page: AboutPage?
    @State private var report = ""
    @State private var ratingUnavailable = false

    private var version: String {
        let info = Bundle.main.infoDictionary
        let release = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "Comics Translator \(release) (\(build))"
    }

    var body: some View {
        Text("Settings").font(.system(size: 31, weight: .heavy)).tracking(-1)
        VStack(spacing: 0) {
            Toggle(isOn: $darkMode) {
                rowLabel("Dark mode", "moon.fill")
            }.toggleStyle(.switch).tint(sunshine).padding(.horizontal, 16).frame(minHeight: 56)
            Divider()
            Menu {
                Picker("App language", selection: $appLanguage) {
                    ForEach(AppLanguage.allCases, id: \.self) { language in
                        Text(verbatim: language.name).tag(language)
                    }
                }
            } label: {
                languageRow("App language", "globe", appLanguage.name)
            }
            Divider()
            Menu {
                Picker("Default translation language", selection: $target) {
                    ForEach(destinations, id: \.self) { code in
                        Text(locale.displayName(code)).tag(code)
                    }
                }
            } label: {
                languageRow("Default translation language", "character.bubble", locale.displayName(target))
            }
            if ads.privacyRequired {
                Divider()
                row("Ad privacy", "hand.raised") { Task { await ads.privacyOptions() } }
                if let error = ads.privacyError { Text(error).font(.footnote).padding() }
            }
        }.ink(card, raised: false)
        Text("About").font(.title2.weight(.heavy)).padding(.top, 6)
        VStack(spacing: 0) {
            row("Rate the app", "star") { Task { await rate() } }
            Divider()
            row(AboutPage.report.rawValue, "exclamationmark.bubble") { page = .report }
            Divider()
            row(AboutPage.privacy.rawValue, "lock") { page = .privacy }
            Divider()
            row(AboutPage.terms.rawValue, "doc.text") { page = .terms }
            Divider()
            row(AboutPage.credits.rawValue, "heart") { page = .credits }
        }.ink(card, raised: false)
        Text(version).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .sheet(item: $page) { item in
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            detail(item)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(18)
                    }
                    .background(paper)
                    .navigationTitle(LocalizedStringKey(item.rawValue)).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { page = nil } } }
                }.preferredColorScheme(darkMode ? .dark : .light)
            }
            .alert("App Store ratings unavailable", isPresented: $ratingUnavailable) {
                Button("OK", role: .cancel) {}
            } message: { Text("You can leave a review with the App Store version of Comics Translator.") }
    }

    private func rowLabel(_ title: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).frame(width: 23)
            Text(LocalizedStringKey(title)).font(.headline).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var destinations: [String] {
        locale.translationChoices(choices, including: target)
    }

    private func languageRow(_ title: String, _ symbol: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            rowLabel(title, symbol)
            Spacer(minLength: 0)
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
            Image(systemName: "chevron.down").font(.footnote.bold())
        }.padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 54).contentShape(Rectangle())
    }

    private func row(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                rowLabel(title, symbol)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.bold())
            }.padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 54).contentShape(Rectangle())
        }
    }

    private func rate() async {
        guard let result = try? await AppTransaction.shared, case .verified(let app) = result,
              app.environment == .production, let id = app.appID,
              let url = URL(string: "https://apps.apple.com/app/id\(id)?action=write-review") else {
            ratingUnavailable = true
            return
        }
        openURL(url) { opened in if !opened { ratingUnavailable = true } }
    }

    @ViewBuilder private func detail(_ item: AboutPage) -> some View {
        switch item {
        case .report:
            Link("Support and contact", destination: URL(string: "https://github.com/yoavsap1/comics-translator-ios/blob/main/docs/support-ads.md")!)
            Text("What went wrong?").font(.title3.bold())
            TextField("Describe what happened and what you expected.", text: $report, axis: .vertical)
                .lineLimit(6...14).padding().ink(card, raised: false)
            Text("The report includes your message and \(version). Choose where to share it. No comic pages are attached.").font(.footnote)
            ShareLink(item: "\(version)\n\n\(report)") {
                Label("Share report", systemImage: "square.and.arrow.up")
                    .font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 52).ink(sunshine)
            }.disabled(report.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        case .privacy:
            Link("Full privacy policy", destination: URL(string: "https://github.com/yoavsap1/comics-translator-ios/blob/main/docs/privacy-ads.md")!)
            Text("Your comics").font(.title3.bold())
            Text("Comics Translator stores imported books, translations and reading progress on this device. Text recognition and translation run on the device. Apple may download language packs. Deleting a book removes its local copy and translations. Your original files and exported copies stay where you saved them.")
            Text("Advertising").font(.title3.bold())
            Text("Comics Translator uses Google AdMob outside the reader. Google may collect your IP address, device identifiers, approximate location, interactions with ads and diagnostic data for advertising, analytics and fraud prevention. Comics Translator does not send comic images or text to AdMob.")
            Text("When available, use Ad privacy in Settings to review your choices. [Google’s privacy policy](https://policies.google.com/privacy)")
            Text("Sharing").font(.title3.bold())
            Text("You choose when and where to share a book or a problem report. The app you choose handles the shared information under its own privacy policy.")
        case .terms:
            Text("Your comics").font(.title3.bold())
            Text("Only import, translate and share comics you have the right to use in those ways. Translating a comic in the app does not give you permission to publish it.")
            Text("Translations").font(.title3.bold())
            Text("Text recognition and automatic translation can make mistakes. Check the translation against the original before sharing it.")
            Link("Apple’s standard app license agreement", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
        case .credits:
            Text("Comic artwork").font(.title3.bold())
            Text("Process artwork cropped from [Pepper&Carrot #26](https://www.peppercarrot.com/en/webcomic/ep26_Books-Are-Great.html) by David Revoy. [Spanish translation](https://www.peppercarrot.com/es/webcomic/ep26_Books-Are-Great.html) by Juanjo Faico. [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
            Text("Software and fonts").font(.title3.bold())
            Text("Ultralytics YOLO11n-seg, Apple Translation, Google Mobile Ads, ZIPFoundation, Unrar.swift and Gobo Caps by Terhi Mäkinen.")
            ForEach(["Retro/Notices.txt", "ComicFonts/OFL.txt"], id: \.self) { file in
                if let url = Bundle.main.resourceURL?.appending(path: file),
                   let text = try? String(contentsOf: url, encoding: .utf8) {
                    DisclosureGroup(file.hasPrefix("Retro") ? "Software notices" : "Font license") {
                        Text(text).font(.footnote).textSelection(.enabled)
                    }
                }
            }
        }
    }
}
