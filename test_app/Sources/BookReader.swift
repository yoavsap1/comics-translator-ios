import SwiftUI
import UIKit
import ImageIO

private func panelFadeDuration(reduceMotion: Bool) -> TimeInterval {
    reduceMotion ? 0.15 : 0.32
}

@MainActor private func fadeArtwork(on layer: CALayer) {
    let fade = CATransition()
    fade.type = .fade
    fade.duration = panelFadeDuration(reduceMotion: UIAccessibility.isReduceMotionEnabled)
    fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
    layer.add(fade, forKey: "artworkFade")
}

private struct ReaderPages: Equatable, Sendable {
    let folder: URL
    let count: Int
    var version: String?
    let trim: Bool
    let reversed: Bool

    // Spatial slots run from left to right. Files, progress and page numbers
    // always use logical indices. The same transform maps in either direction.
    func mapSlot(_ i: Int) -> Int { reversed ? count - 1 - i : i }

    func url(_ page: Int) -> URL {
        if let version {
            let saved = folder.appending(path: "\(page)-\(version).png")
            if FileManager.default.fileExists(atPath: saved.path) { return saved }
        }
        return folder.appending(path: String(page))
    }

    func image(_ page: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url(page) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 4096
              ] as CFDictionary) else { return nil }
        return trim ? BlackEdgeCrop.trim(image) : image
    }
}

struct BookReader: View {
    let book: Comic
    let version: String
    let windowTop: CGFloat
    @Binding var index: Int
    @Binding var original: Bool
    let close: () -> Void
    let translate: () -> Void
    @AppStorage("verticalReader") private var vertical = false
    @AppStorage private var rightToLeft: Bool
    @AppStorage private var guided: Bool
    @State private var showing = true
    @State private var grid = false
    @State private var exporting = false
    @State private var scrub: Double?
    @State private var jump = 0
    @State private var panelLoader = PanelLoader()
    @State private var loaded: PanelPage?
    @State private var position: Int
    @State private var pendingPosition: Int?
    @State private var overview = false
    @State private var hasShownFullPage = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(book: Comic, version: String, windowTop: CGFloat, index: Binding<Int>,
         original: Binding<Bool>, close: @escaping () -> Void, translate: @escaping () -> Void) {
        self.book = book
        self.version = version
        self.windowTop = windowTop
        _index = index
        _original = original
        self.close = close
        self.translate = translate
        let id = book.id.uuidString
        _rightToLeft = AppStorage(wrappedValue: false, "readerRTL-" + id)
        _guided = AppStorage(wrappedValue: false, "panelReader-" + id)
        let saved = UserDefaults.standard.array(forKey: "panelPosition-" + id) as? [Int]
        let resume = saved?.count == 2 && saved?.first == index.wrappedValue
        _position = State(initialValue: resume ? (saved?.last ?? 0) : 0)
    }

    private func pages(reversed: Bool = false) -> ReaderPages {
        ReaderPages(folder: book.folder, count: book.count, version: original ? nil : version,
                    trim: book.trimsEdges, reversed: reversed)
    }

    private var request: PanelRequest { PanelRequest(pages: pages(), index: index) }
    private var current: PanelPage? { loaded?.request == request ? loaded : nil }
    private var panelFade: Animation { .easeInOut(duration: panelFadeDuration(reduceMotion: reduceMotion)) }
    private var panels: [ReaderPanel] {
        guard let loaded else { return [] }
        return rightToLeft ? loaded.rtl : loaded.ltr
    }

    private func savePanel() {
        UserDefaults.standard.set([index, pendingPosition ?? position], forKey: "panelPosition-" + book.id.uuidString)
    }

    private func go(_ number: Int, lastPanel: Bool = false) {
        guard (0..<book.count).contains(number) else { return }
        // Keep the visible crop intact until the destination page is ready.
        let destination = lastPanel ? -1 : 0
        if guided && number != loaded?.request.index {
            pendingPosition = destination
        } else {
            pendingPosition = nil
            position = destination
        }
        index = number
        jump += 1
        overview = false
        if guided { savePanel() }
    }

    private func selectPanel(_ number: Int) {
        position = number
        overview = false
        savePanel()
    }

    private func advance(_ step: Int) {
        if guided {
            guard current != nil else { return }
            if panels.indices.contains(position + step) {
                selectPanel(position + step)
                return
            }
        }
        go(index + step, lastPanel: guided && step < 0)
    }

    private func toggleControls() {
        withAnimation(.easeInOut(duration: 0.18)) { showing.toggle() }
    }

    private func togglePanelView() {
        guided.toggle()
    }

    private var scrolling: Binding<Bool> {
        Binding(get: { vertical && !guided }, set: { value in
            if value { guided = false }
            vertical = value
        })
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            artwork
            if showing {
                GeometryReader { geo in
                    VStack(spacing: 0) {
                        header.padding(.top, max(0, windowTop - geo.safeAreaInsets.top) + 4)
                            .padding(.bottom, 12).background(Color.black.opacity(0.84), ignoresSafeAreaEdges: .top)
                        Spacer()
                        footer.padding(.top, 6).padding(.bottom, 8)
                            .background(Color.black.opacity(0.84), ignoresSafeAreaEdges: .bottom)
                    }
                }.transition(.opacity)
            }
        }.foregroundStyle(.white).tint(.white).buttonStyle(.plain)
            .preferredColorScheme(.dark).statusBarHidden(!showing)
            .persistentSystemOverlays(showing ? .automatic : .hidden)
            .onChange(of: index) { _, page in
                UserDefaults.standard.set(page, forKey: "page-" + book.id.uuidString)
            }
            .onChange(of: guided) {
                overview = false
                position = 0
                pendingPosition = nil
                loaded = nil
                if !guided {
                    panelLoader = PanelLoader()
                    UserDefaults.standard.removeObject(forKey: "panelPosition-" + book.id.uuidString)
                }
            }
            .onChange(of: rightToLeft) { _, rtl in
                // Keep the same physical panel when the order changes mid-page.
                guard guided, let current else { return }
                let previous = rtl ? current.ltr : current.rtl
                if previous.indices.contains(position), let newIndex = panels.firstIndex(of: previous[position]) {
                    position = newIndex
                    savePanel()
                }
            }
            .onAppear { book.recordOpened() }
            .sheet(isPresented: $grid) { thumbnails }
            .sheet(isPresented: $exporting) {
                ComicExportSheet(book: book, currentPage: index, preferredVersion: original ? nil : version)
            }
    }

    private var artwork: some View {
        // Keep an existing page on screen during detection, but don't create
        // a second reader when reopening a book directly in Panel view.
        let displayPanels = guided && (loaded != nil || !hasShownFullPage)
        return ZStack {
            if displayPanels {
                guidedCanvas
            } else {
                PageCanvas(pages: pages(reversed: rightToLeft && !vertical), vertical: vertical, current: $index, jump: jump,
                           tap: toggleControls, doubleTap: togglePanelView).ignoresSafeArea()
                    .allowsHitTesting(!guided)
                    .onAppear { hasShownFullPage = true }
            }
        }
        .animation(panelFade, value: displayPanels)
        .task(id: guided ? request : nil) { [request] in
            guard guided, loaded?.request != request else { return }
            let page = await panelLoader.load(request)
            guard !Task.isCancelled, let page else { return }
            loaded = page
            let last = max(0, page.ltr.count - 1)
            let destination = pendingPosition ?? position
            position = destination < 0 ? last : min(destination, last)
            pendingPosition = nil
            savePanel()
        }
    }

    private var guidedCanvas: some View {
        ZStack {
            if let image = loaded?.image {
                if overview && !panels.isEmpty {
                    PanelOverview(image: image, panels: panels, selected: position, choose: selectPanel)
                        .padding(.top, 68).padding(.bottom, book.count > 1 ? 104 : 64)
                        .padding(.horizontal, 8)
                } else {
                    let panel = panels.indices.contains(position) ? panels[position] : nil
                    PanelCanvas(image: image, pageIndex: loaded?.request.index, panel: panel, tap: toggleControls, doubleTap: togglePanelView) { swipeLeft in
                        advance(swipeLeft == rightToLeft ? -1 : 1)
                    }
                    .accessibilityLabel(panel == nil ? Text("Page \(index + 1)") : Text("Panel \(position + 1) of \(panels.count)"))
                    .accessibilityHidden(current == nil)
                    .padding(.top, showing ? 60 : 0)
                    .padding(.bottom, showing ? (book.count > 1 ? 96 : 60) : 0)
                }
            } else if current != nil {
                Text("Unable to display this page.").onTapGesture { showing = true }
            } else {
                ProgressView("Finding panels…").tint(.yellow)
            }
        }
        .animation(panelFade, value: overview)
    }

    private func circle(_ icon: String, selected: Bool = false) -> some View {
        Image(systemName: icon).font(.system(size: 20, weight: .medium))
            .frame(width: 44, height: 44)
            .foregroundStyle(selected ? Color.black : .white)
            .background(selected ? Color.yellow : .white.opacity(0.13), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.12)))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: close) { circle("xmark") }.accessibilityLabel("Close reader")
            Text(book.title).font(.headline).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .center)
            Button(action: togglePanelView) {
                circle("rectangle.split.2x2", selected: guided)
            }
            .accessibilityLabel("Panel view")
            .accessibilityAddTraits(guided ? .isSelected : [])
            .accessibilityIdentifier("reader.panelView")
            Button { scrolling.wrappedValue.toggle() } label: {
                circle(scrolling.wrappedValue ? "arrow.left.and.right" : "arrow.up.and.down")
            }.accessibilityLabel(scrolling.wrappedValue ? "Switch to pages" : "Scroll vertically")
            Menu {
                Button("Translate this page", systemImage: "character.bubble", action: translate)
                Button("Export", systemImage: "square.and.arrow.up") { exporting = true }
                Toggle("Show originals", isOn: $original)
                Divider()
                Toggle("Panel view", isOn: $guided)
                Toggle("Right to left", isOn: $rightToLeft)
                Toggle("Vertical scrolling", isOn: scrolling)
            } label: { circle("ellipsis").rotationEffect(.degrees(90)) }
            .accessibilityLabel("Reading options")
        }.padding(.horizontal, 16)
    }

    private var footer: some View {
        VStack(spacing: 4) {
            if book.count > 1 {
                Slider(value: Binding(get: { scrub ?? Double(index) }, set: { scrub = $0 }),
                       in: 0...Double(book.count-1), step: 1, onEditingChanged: { editing in
                    if !editing, let value = scrub { scrub = nil; go(Int(value)) }
                })
                .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                .accessibilityLabel("Page").accessibilityValue("\(index+1) of \(book.count)")
            }
            HStack(spacing: 0) {
                Button { grid = true } label: {
                    Label("\(Int(scrub ?? Double(index))+1) / \(book.count)", systemImage: "square.grid.2x2.fill")
                        .monospacedDigit().padding(.horizontal, guided ? 9 : 17).frame(height: 46)
                        .background(.white.opacity(0.13), in: Capsule())
                }.accessibilityHint("Show page thumbnails")
                .accessibilityIdentifier("reader.pages")
                Spacer(minLength: 6)
                if guided {
                    if loaded?.request.index != index {
                        if loaded != nil || hasShownFullPage { ProgressView().tint(.yellow) }
                    } else if !panels.isEmpty {
                        Button { overview.toggle() } label: {
                            Label("\(position + 1) / \(panels.count)", systemImage: overview ? "viewfinder" : "rectangle.split.2x2")
                                .monospacedDigit().padding(.horizontal, 9).frame(height: 46)
                                .foregroundStyle(.black).background(Color.yellow, in: Capsule())
                        }.accessibilityLabel(overview ? "Return to panel" : "Show panel overview")
                            .accessibilityValue("Panel \(position + 1) of \(panels.count)")
                            .accessibilityIdentifier("reader.panels")
                    } else if let loaded {
                        Text(loaded.detectionFailed ? "Panel detection unavailable" : "Full page")
                            .font(.caption).multilineTextAlignment(.center)
                    }
                    Spacer(minLength: 6)
                }
                editionButton
                Spacer(minLength: 6)
                HStack(spacing: 4) {
                    arrow(left: true)
                    arrow(left: false)
                }.padding(.horizontal, 5).background(.white.opacity(0.13), in: Capsule())
            }.lineLimit(1).minimumScaleFactor(0.65).font(.headline)
                .environment(\.layoutDirection, .leftToRight)
        }.padding(.horizontal, guided ? 14 : 22)
    }

    private var editionButton: some View {
        let available = original || pages().url(index) != book.page(index)
        return Button { original.toggle() } label: {
            // Reserve both label widths so the controls stay put when switching.
            ZStack {
                Text("Original").opacity(original ? 0 : 1)
                Text("Translation").opacity(original ? 1 : 0)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 10).frame(height: 46)
            .foregroundStyle(original ? Color.black : .white)
            .background(original ? Color.yellow : .white.opacity(0.13), in: Capsule())
        }
        .disabled(!available).opacity(available ? 1 : 0.45)
        .accessibilityLabel(original ? "Show translation" : "Show original")
        .accessibilityIdentifier("reader.original")
    }

    private func arrow(left: Bool) -> some View {
        let step = left == rightToLeft ? 1 : -1
        let withinPage = guided && current != nil && panels.indices.contains(position + step)
        let valid = (!guided || current != nil) && (withinPage || (0..<book.count).contains(index + step))
        let label: LocalizedStringKey = withinPage
            ? (step < 0 ? "Previous panel" : "Next panel")
            : (step < 0 ? "Previous page" : "Next page")
        return Button { advance(step) } label: {
            Image(systemName: "play.fill").rotationEffect(.degrees(left ? 180 : 0))
                .frame(width: 44, height: 46).contentShape(Rectangle())
        }.disabled(!valid).opacity(valid ? 1 : 0.3)
            .accessibilityLabel(label)
    }

    private var thumbnails: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 3), spacing: 16) {
                        ForEach(0..<book.count, id: \.self) { number in
                            Button { go(number); grid = false } label: {
                                VStack {
                                    Color.black.aspectRatio(2/3, contentMode: .fit)
                                        .overlay { PageImage(url: pages().url(number), limit: 420, trim: book.trimsEdges) }
                                        .overlay { if index == number { Rectangle().strokeBorder(.yellow, lineWidth: 3) } }
                                    Text("\(number+1)").foregroundStyle(index == number ? Color.yellow : .white)
                                }
                            }.id(number)
                        }
                    }.padding()
                    .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
                }.onAppear { proxy.scrollTo(index, anchor: .center) }
            }.navigationTitle("Pages").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { grid = false } }
        }.preferredColorScheme(.dark).tint(.white)
    }
}

private struct PageCanvas: UIViewRepresentable {
    let pages: ReaderPages
    let vertical: Bool
    @Binding var current: Int
    let jump: Int
    let tap: () -> Void
    let doubleTap: () -> Void

    func makeUIView(context: Context) -> BookScroll { BookScroll() }

    func updateUIView(_ view: BookScroll, context: Context) {
        view.locale = context.environment.locale
        view.tap = tap
        view.doubleTap = doubleTap
        view.changed = { current = pages.mapSlot($0) }
        view.configure(pages, vertical: vertical, index: pages.mapSlot(current), jump: jump)
    }
}

// The pager always moves in screen-width steps. Only a single page can zoom.
private class ZoomPage: UIScrollView, UIScrollViewDelegate {
    let imageView: UIImageView
    var zoomChanged: (() -> Void)?

    init(frame: CGRect, imageView: UIImageView) {
        self.imageView = imageView
        super.init(frame: frame)
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        clipsToBounds = true
        addSubview(imageView)
        delegate = self
        maximumZoomScale = 5
        reset(to: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    func reset(to rect: CGRect) {
        frame = rect
        resetContent(size: bounds.size)
    }

    func resetContent(size: CGSize) {
        setZoomScale(1, animated: false)
        imageView.frame = CGRect(origin: .zero, size: size)
        contentSize = size
        contentOffset = .zero
        panGestureRecognizer.isEnabled = false
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        zoomChanged?()
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        panGestureRecognizer.isEnabled = zoomScale > 1
        zoomChanged?()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        zoomChanged?()
    }
}

private struct PanelRequest: Equatable, Sendable {
    let pages: ReaderPages
    let index: Int
}

private struct PanelPage: Sendable {
    let request: PanelRequest
    let image: CGImage?
    let ltr: [ReaderPanel]
    let rtl: [ReaderPanel]
    let detectionFailed: Bool
}

// One page raster at a time. Cache only coordinates, keyed by the immutable
// original so switching to translated art doesn't change the panel sequence.
private actor PanelLoader {
    private var detector: PanelDetector?
    private var boxes: [Int: [ReaderPanel]] = [:]

    func load(_ request: PanelRequest) -> PanelPage? {
        guard !Task.isCancelled else { return nil }
        let page = request.index
        var source = request.pages
        source.version = nil
        let sameImage = source.url(page) == request.pages.url(page)
        var image: CGImage?
        var failed = false
        if boxes[page] == nil, let original = source.image(page) {
            if sameImage { image = original }
            guard !Task.isCancelled else { return nil }
            do {
                if detector == nil, let url = Bundle.main.url(forResource: "PanelDetector", withExtension: "mlmodelc") {
                    detector = try PanelDetector(url: url)
                }
                guard !Task.isCancelled else { return nil }
                boxes[page] = try detector?.detect(original)
            } catch {
                // A failed model must never prevent opening the original page.
                failed = true
            }
        }
        guard !Task.isCancelled else { return nil }
        if image == nil { image = request.pages.image(page) }
        let panels = boxes[page] ?? []
        return PanelPage(request: request, image: image,
                         ltr: ReaderPanel.ordered(panels, rightToLeft: false),
                         rtl: ReaderPanel.ordered(panels, rightToLeft: true),
                         detectionFailed: failed || boxes[page] == nil)
    }
}

private struct PanelOverview: View {
    let image: CGImage
    let panels: [ReaderPanel]
    let selected: Int
    let choose: (Int) -> Void

    var body: some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit()
            .overlay {
                GeometryReader { geo in
                    let scale = CGAffineTransform(scaleX: geo.size.width, y: geo.size.height)
                    ForEach(panels.indices, id: \.self) { i in
                        let rect = panels[i].bounds.applying(scale)
                        let active = selected == i
                        Button { choose(i) } label: {
                            Rectangle().fill(.black.opacity(active ? 0 : 0.22))
                                .overlay(Rectangle().strokeBorder(active ? Color.yellow : .white, lineWidth: active ? 3 : 1))
                                .overlay(alignment: .topLeading) {
                                    Text("\(i + 1)").font(.caption.bold().monospacedDigit())
                                        .foregroundStyle(.black).frame(minWidth: 24, minHeight: 24)
                                        .background(active ? Color.yellow : .white, in: Circle())
                                        .padding(4)
                                }
                                .contentShape(Rectangle())
                        }
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .zIndex(-Double(rect.width * rect.height))
                        .accessibilityLabel("Panel \(i + 1) of \(panels.count)")
                        .accessibilityAddTraits(active ? .isSelected : [])
                    }
                }
            }
    }
}

private struct PanelCanvas: UIViewRepresentable {
    let image: CGImage
    let pageIndex: Int?
    let panel: ReaderPanel?
    let tap: () -> Void
    let doubleTap: () -> Void
    let swipe: (Bool) -> Void

    func makeUIView(context: Context) -> PanelZoom { PanelZoom() }

    func updateUIView(_ view: PanelZoom, context: Context) {
        view.tap = tap
        view.doubleTap = doubleTap
        view.swipe = swipe
        view.show(image, pageIndex: pageIndex, panel: panel)
    }
}

private final class PanelZoom: ZoomPage {
    var tap: (() -> Void)?
    var doubleTap: (() -> Void)?
    var swipe: ((Bool) -> Void)?
    private var page: CGImage?
    private var pageIndex: Int?
    private var panel: ReaderPanel?
    private var viewport = CGSize.zero

    init() {
        super.init(frame: .zero, imageView: UIImageView())
        imageView.contentMode = .scaleAspectFit
        bounces = false
        bouncesZoom = false
        isAccessibilityElement = true
        let single = UITapGestureRecognizer(target: self, action: #selector(toggle))
        let double = UITapGestureRecognizer(target: self, action: #selector(switchPanelView))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        addGestureRecognizer(single)
        addGestureRecognizer(double)
        for direction: UISwipeGestureRecognizer.Direction in [.left, .right] {
            let gesture = UISwipeGestureRecognizer(target: self, action: #selector(turn(_:)))
            gesture.direction = direction
            addGestureRecognizer(gesture)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ image: CGImage, pageIndex: Int?, panel: ReaderPanel?) {
        guard page !== image || self.panel != panel else { return }
        // Fade the whole viewport so the previous framing survives a change
        // in aspect ratio or a zoom reset. Leave gestures live during the fade.
        if page != nil, window != nil {
            fadeArtwork(on: layer)
        }
        let samePanel = self.pageIndex == pageIndex && self.panel == panel
        self.pageIndex = pageIndex
        page = image
        self.panel = panel
        let crop = panel.flatMap { image.cropping(to: $0.crop(in: image)) }
        let artwork = UIImage(cgImage: crop ?? image)
        let keepZoom = samePanel && imageView.image?.size == artwork.size
        imageView.image = artwork
        if !keepZoom { fitPanel() }
    }

    // Only the artwork belongs to the scrollable content. The letterbox
    // space stays outside the zoom target even when the panel is very wide.
    private func fitPanel() {
        guard let size = imageView.image?.size, bounds.width > 0, bounds.height > 0 else { return }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        resetContent(size: CGSize(width: size.width * scale, height: size.height * scale))
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if viewport != bounds.size {
            viewport = bounds.size
            fitPanel()
        }
        // Keep each axis centered until the scaled artwork fills that axis.
        imageView.center = CGPoint(x: max(bounds.width, contentSize.width) / 2,
                                   y: max(bounds.height, contentSize.height) / 2)
    }

    @objc private func toggle() { tap?() }
    @objc private func switchPanelView() { doubleTap?() }

    @objc private func turn(_ gesture: UISwipeGestureRecognizer) {
        guard zoomScale <= 1, !isZooming, !isZoomBouncing else { return }
        swipe?(gesture.direction == .left)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UISwipeGestureRecognizer { return zoomScale <= 1 && !isZooming }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }
}

// Only keep the visible pages and their immediate neighbors decoded.
private final class BookScroll: UIScrollView, UIScrollViewDelegate {
    var locale = Locale.current
    var tap: (() -> Void)?
    var doubleTap: (() -> Void)?
    var changed: ((Int) -> Void)?
    private let strip = UIView()
    private var pages: ReaderPages?
    private var vertical = false
    private var current = 0
    private var jump = 0
    private var viewport = CGSize.zero
    private var frames: [CGRect] = []
    private var ratios: [Int: CGFloat] = [:]
    private var views: [Int: UIImageView] = [:]
    private var zoomPages: [Int: ZoomPage] = [:]
    private var jobs: [Int: Task<Void, Never>] = [:]
    private var positioning = false

    init() {
        super.init(frame: .zero)
        delegate = self
        semanticContentAttribute = .forceLeftToRight
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        maximumZoomScale = 5
        backgroundColor = .black
        addSubview(strip)
        let single = UITapGestureRecognizer(target: self, action: #selector(toggle))
        let double = UITapGestureRecognizer(target: self, action: #selector(switchPanelView))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        addGestureRecognizer(single)
        addGestureRecognizer(double)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle() { tap?() }
    @objc private func switchPanelView() { doubleTap?() }

    func configure(_ newPages: ReaderPages, vertical: Bool, index: Int, jump: Int) {
        guard pages != newPages || self.vertical != vertical || self.jump != jump else { return }
        // Swapping editions should leave the current zoom and scroll position intact.
        if var previous = pages, previous.version != newPages.version,
           self.vertical == vertical, self.jump == jump {
            previous.version = newPages.version
            if previous == newPages {
                pages = newPages
                for (slot, view) in views {
                    loadImage(in: view, slot: slot, pages: newPages)
                }
                return
            }
        }
        if pages != newPages || self.vertical != vertical {
            // Reset the old zoom target before changing scroll modes.
            positioning = true
            setZoomScale(1, animated: false)
            for number in Array(views.keys) { remove(number) }
            if pages != newPages { ratios.removeAll() }
            positioning = false
        }
        self.pages = newPages
        self.vertical = vertical
        self.jump = jump
        current = index
        resetPosition()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != viewport && !positioning { resetPosition() }
    }

    private func resetPosition() {
        guard let pages, bounds.width > 0, bounds.height > 0 else { return }
        positioning = true
        viewport = bounds.size
        setZoomScale(1, animated: false)
        maximumZoomScale = vertical ? 5 : 1
        isPagingEnabled = !vertical
        isScrollEnabled = true
        frames = Array(repeating: .zero, count: pages.count)
        arrange()
        let frame = frames[current]
        contentOffset = CGPoint(x: frame.minX, y: frame.minY - max(0, (viewport.height-frame.height)/2))
        positioning = false
        updateVisible()
    }

    private func arrange() {
        let w = viewport.width, h = viewport.height
        var y: CGFloat = 0
        for number in frames.indices {
            if vertical {
                let height = (w * (ratios[number] ?? 1.5)).rounded()
                if number == 0 { y = max(0, (h-height)/2) }
                frames[number] = CGRect(x: 0, y: y, width: w, height: height)
                y += height
                if number == frames.count-1 { y += max(0, (h-height)/2) }
            } else {
                frames[number] = CGRect(x: CGFloat(number)*w, y: 0, width: w, height: h)
            }
        }
        let size = vertical ? CGSize(width: w, height: y) : CGSize(width: CGFloat(frames.count)*w, height: h)
        strip.bounds = CGRect(origin: .zero, size: size)
        contentSize = CGSize(width: size.width*zoomScale, height: size.height*zoomScale)
        strip.center = CGPoint(x: contentSize.width/2, y: contentSize.height/2)
        for (number, view) in views {
            if let page = zoomPages[number] { page.reset(to: frames[number]) }
            else { view.frame = frames[number] }
        }
    }

    private func page(at point: CGPoint) -> Int {
        if !vertical { return max(0, min(frames.count-1, Int(point.x / viewport.width))) }
        var low = 0, high = frames.count-1
        while low < high {
            let mid = (low+high)/2
            if frames[mid].maxY <= point.y { low = mid+1 } else { high = mid }
        }
        return low
    }

    private func updateVisible() {
        guard !positioning, !frames.isEmpty, let pages else { return }
        let visible = convert(bounds, to: strip)
        let number = page(at: CGPoint(x: visible.midX, y: visible.midY))
        if current != number {
            current = number
            changed?(number)
        }
        let first = max(0, page(at: visible.origin)-1)
        let last = min(frames.count-1, page(at: CGPoint(x: visible.maxX-0.5,y: visible.maxY-0.5))+1)
        guard first <= last else { return }
        let range = first...last
        for i in Array(views.keys) where !range.contains(i) { remove(i) }
        for i in range where views[i] == nil {
            let numberOnPage = pages.mapSlot(i)
            let view = UIImageView(frame: frames[i])
            view.contentMode = .scaleAspectFit
            view.isAccessibilityElement = true
            view.accessibilityLabel = String(localized: "Page \(numberOnPage+1)", locale: locale)
            if vertical {
                strip.addSubview(view)
            } else {
                let page = ZoomPage(frame: frames[i], imageView: view)
                page.zoomChanged = { [weak self, weak page] in
                    guard let self, let page, !self.positioning, self.current == i else { return }
                    self.isScrollEnabled = page.zoomScale <= 1 && !page.isZooming && !page.isZoomBouncing
                }
                zoomPages[i] = page
                strip.addSubview(page)
            }
            views[i] = view
            loadImage(in: view, slot: i, pages: pages)
        }
    }

    private func loadImage(in view: UIImageView, slot: Int, pages: ReaderPages) {
        jobs[slot]?.cancel()
        let spinner = UIActivityIndicatorView(style: .medium)
        if view.image == nil {
            spinner.color = .white
            spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            view.addSubview(spinner)
            spinner.startAnimating()
        }
        jobs[slot] = Task { [weak self, weak view] in
            defer { spinner.removeFromSuperview() }
            guard !Task.isCancelled else { return }
            let image = await Task.detached(priority: slot == self?.current ? .userInitiated : .utility) {
                pages.image(pages.mapSlot(slot))
            }.value
            guard !Task.isCancelled, let self, let view else { return }
            self.jobs[slot] = nil
            guard let image else {
                view.image = UIImage(systemName: "exclamationmark.triangle")
                view.contentMode = .center
                return
            }
            if view.image != nil { fadeArtwork(on: view.layer) }
            view.contentMode = .scaleAspectFit
            view.image = UIImage(cgImage: image)
            self.measured(slot, ratio: CGFloat(image.height)/CGFloat(image.width))
        }
    }

    private func measured(_ number: Int, ratio: CGFloat) {
        guard ratios[number] != ratio else { return }
        ratios[number] = ratio
        guard vertical else { return }
        // Keep the same page under the reader when earlier estimates change.
        positioning = true
        let previous = frames[current]
        let offset = contentOffset
        arrange()
        let frame = frames[current]
        var y = offset.y + (frame.minY-previous.minY)*zoomScale
        if number == current && !isDragging && !isDecelerating && zoomScale == 1 {
            y = frame.minY - max(0,(viewport.height-frame.height)/2)
        }
        contentOffset = CGPoint(x: offset.x, y: max(0,min(y,contentSize.height-viewport.height)))
        positioning = false
        updateVisible()
    }

    private func remove(_ number: Int) {
        jobs.removeValue(forKey: number)?.cancel()
        zoomPages.removeValue(forKey: number)?.removeFromSuperview()
        views.removeValue(forKey: number)?.removeFromSuperview()
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { vertical ? strip : nil }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateVisible() }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { updateVisible() }
}
