import SwiftUI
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
    @State private var photos: [PhotosPickerItem] = []
    @State private var books: [Comic] = []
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
    @State private var exportOptions: ExportOptions?
    @State private var share: SharedComic?
    @State private var exporting = false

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
                }.scrollBounceBehavior(.basedOnSize)
            }
            if tab == .library && !selection.isEmpty {
                selectionBar
            } else {
                navigation
            }
        }
        .background(paper.ignoresSafeArea()).foregroundStyle(.primary).buttonStyle(.plain).tint(.primary)
        .overlay {
            if importing || exporting || deleting {
                ZStack {
                    Color.black.opacity(0.3).ignoresSafeArea()
                    ProgressView(deleting ? "Deleting…" : exporting ? "Preparing export…" : "Importing pages…").padding(24).ink()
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
    }

    var body: some View {
        GeometryReader { window in
            importer.fullScreenCover(item: $reading, onDismiss: {
                if let folder = importFolder { Comic.discardPending(at: folder) }
                importFolder = nil
                reload()
            }) { route in
                ComicReader(book: route.book, target: target, choices: choices,
                            windowTop: window.safeAreaInsets.top, startInReader: route.inReader)
            }
        }
        .sheet(item: $editing) { book in
            ComicEditor(book: book) { update in
                try update.saveDetails()
                reload()
            }
        }
        .sheet(item: $share) { item in
            ComicShareSheet(url: item.url)
        }
        .confirmationDialog("Export comic", isPresented: Binding(get: { exportOptions != nil }, set: { if !$0 { exportOptions = nil } }), titleVisibility: .visible, presenting: exportOptions) { options in
            Button("Original") { export(options.book, version: nil) }
            ForEach(options.versions.keys.sorted(), id: \.self) { version in
                Button("\(options.label(version, locale: locale)) · \(options.versions[version] ?? 0)/\(options.book.count) pages") {
                    export(options.book, version: version)
                }
            }
        } message: { _ in Text("Pages without a saved translation will use the original image.") }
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
            books = try Comic.library().sorted(by: Comic.ordered)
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
        PhotosPicker(selection: $photos, maxSelectionCount: 2000, selectionBehavior: .ordered, matching: .images) {
            action("Choose images", "photo.on.rectangle", paper)
        }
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
                                Button("Export", systemImage: "square.and.arrow.up") {
                                    do {
                                        let versions = try book.versions()
                                        if versions.isEmpty { export(book, version: nil) }
                                        else { exportOptions = ExportOptions(book: book, versions: versions) }
                                    } catch { issue = error.localizedDescription }
                                }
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
                            Text(book.title).font(.headline.weight(.heavy)).lineLimit(2)
                            Text(read ? (book.count == 1 ? "Read · 1 page" : "Read · \(book.count) pages") : "Page \(page+1) of \(book.count)" as LocalizedStringKey).font(.caption)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                }
            }
        }.padding(.horizontal, 4).padding(.bottom, 8)
    }

    private func export(_ book: Comic, version: String?) {
        guard !exporting else { return }
        exporting = true
        Task {
            defer { exporting = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) { try book.export(version: version) }.value
                share = SharedComic(url: url)
            } catch { issue = error.localizedDescription }
        }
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
    @State private var returnToLibrary: Bool

    init(book: Comic, target: String, choices: [String], windowTop: CGFloat, startInReader: Bool) {
        _allPages = State(initialValue: !startInReader && book.count > 1)
        _returnToLibrary = State(initialValue: startInReader)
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

    private var readyToRead: Bool { allPages && finished && !working }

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

    private var preview: some View {
        VStack(spacing: 10) {
            HStack {
                if book.count > 1 { turn(-1) }
                Spacer(minLength: 4)
                Button { expanded = true } label: {
                    PageImage(url: previewURL, limit: 960, trim: book.trimsEdges).id(translationRevision)
                        .frame(maxWidth: 194, maxHeight: .infinity)
                        .shadow(color: .black.opacity(0.22), radius: 4, y: 3)
                }.accessibilityLabel("Open reader")
                Spacer(minLength: 4)
                if book.count > 1 { turn(1) }
            }.padding(.horizontal, 12).frame(height: 204)
            Button { expanded = true } label: {
                Label("Open reader", systemImage: "arrow.up.left.and.arrow.down.right")
                    .font(.subheadline.bold()).frame(minHeight: 36)
            }
        }.padding(.top, 16).padding(.bottom, 4).ink(previewPaper, raised: false)
    }

    private var readingPreview: some View {
        VStack(spacing: 12) {
            Button { expanded = true } label: {
                PageImage(url: previewURL, limit: 1800, trim: book.trimsEdges)
                    .id(translationRevision)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .shadow(color: .black.opacity(0.24), radius: 5, y: 3)
            }
            .accessibilityLabel("Open reader")
            .containerRelativeFrame(.vertical) { height, _ in
                max(220, min(520, height - (retry ? 320 : 252)))
            }
            HStack {
                turn(-1)
                Spacer()
                Button { expanded = true } label: {
                    Label("Open reader", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.bold()).frame(minHeight: 44)
                }
                Spacer()
                turn(1)
            }
        }.padding(12).ink(previewPaper, raised: false)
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
            let ready = finished || (!allPages && translated)
            Button {
                if ready { read() } else { Task { await translate() } }
            } label: {
                Label(ready ? "Read" : (allPages ? "Translate all \(book.count) pages" : "Translate page"),
                      systemImage: ready ? "book.fill" : "character.bubble")
                    .font(.title3.weight(.heavy)).frame(maxWidth: .infinity, minHeight: 60).foregroundStyle(.black).ink(sunshine)
            }
            if ready {
                HStack {
                    if translated {
                        Button(original ? "Show translation" : "Show original") { original.toggle() }
                    }
                    Spacer()
                    Button(retry ? "Retry unfinished pages" : "Translate again") {
                        Task { await translate(replace: !retry) }
                    }
                }.font(.subheadline.weight(.semibold))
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
                       index: $index, original: $original, close: {
                if returnToLibrary { dismiss() } else { expanded = false }
            }, translate: {
                allPages = false
                finished = false
                retry = false
                returnToLibrary = false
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
                } else if finished || (!allPages && translated) {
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
                    if !readyToRead {
                        HStack {
                            Text(book.title).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text("Page \((processingPage ?? index)+1) of \(book.count)").bold().fixedSize().monospacedDigit()
                        }.font(.subheadline)
                    }
                    if readyToRead {
                        readingPreview
                        if retry, let message {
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
        store.detectLanguage = true
        var completed = 0
        var partial = 0
        var runError: String?
        var lastError: String?
        defer {
            processingPage = nil
            checkSaved()
            translationRevision += 1
        }

        guard !Task.isCancelled else { return }
        let ad = Task { @MainActor in
            await MobileAdsService.shared.presentForTranslation { stopping }
        }

        for number in range {
            if stopping { break }
            let destination = output(number)
            if !replace && FileManager.default.fileExists(atPath: destination.path) {
                completed += 1
                continue
            }
            processingPage = number
            await store.importFile(book.page(number))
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


private struct ExportOptions {
    let book: Comic
    let versions: [String: Int]
    func label(_ version: String, locale: Locale) -> String {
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
    case adReport = "Report an inappropriate ad"
    case report = "Report a problem"
    case privacy = "Privacy policy"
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
            row(AboutPage.adReport.rawValue, "exclamationmark.shield") { page = .adReport }
            Divider()
            row(AboutPage.report.rawValue, "exclamationmark.bubble") { page = .report }
            Divider()
            row(AboutPage.privacy.rawValue, "lock") { page = .privacy }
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
        case .adReport:
            Text("Tell us which advertiser you saw, when the ad appeared and why it was inappropriate. Include whether it was a banner or a full-screen ad.")
            Text("GitHub reports are public and require an account. Leave out personal details and comic pages. You can also use the ad’s own reporting controls when available.")
            Link("Report an ad on GitHub", destination: URL(string: "https://github.com/yoavsap1/comics-translator-ios/issues/new?title=Inappropriate%20ad&body=Advertiser%3A%20%0ATime%20and%20timezone%3A%20%0ABanner%20or%20full-screen%3A%20%0AReason%3A%20")!)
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
