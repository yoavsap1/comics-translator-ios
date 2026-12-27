import SwiftUI
import UIKit
import ImageIO

private struct ReaderPages: Equatable {
    let folder: URL
    let count: Int
    let version: String?
    let trim: Bool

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
    @State private var showing = true
    @State private var grid = false
    @State private var scrub: Double?
    @State private var jump = 0

    private var pages: ReaderPages {
        ReaderPages(folder: book.folder, count: book.count, version: original ? nil : version, trim: book.trimsEdges)
    }

    private func go(_ number: Int) {
        guard (0..<book.count).contains(number) else { return }
        index = number
        jump += 1
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            PageCanvas(pages: pages, vertical: vertical, current: $index, jump: jump) {
                withAnimation(.easeInOut(duration: 0.18)) { showing.toggle() }
            }.ignoresSafeArea()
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
            .sheet(isPresented: $grid) { thumbnails }
    }

    private func circle(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 20, weight: .medium))
            .frame(width: 44, height: 44).background(.white.opacity(0.13), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.12)))
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button(action: close) { circle("xmark") }.accessibilityLabel("Close reader")
            Text(book.title).font(.headline).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .center)
            Button { vertical.toggle() } label: {
                circle(vertical ? "arrow.left.and.right" : "arrow.up.and.down")
            }.accessibilityLabel(vertical ? "Switch to pages" : "Scroll vertically")
            Menu {
                Button("Translate this page", systemImage: "character.bubble", action: translate)
                Toggle("Show originals", isOn: $original)
                Toggle("Vertical scrolling", isOn: $vertical)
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
                }).accessibilityLabel("Page").accessibilityValue("\(index+1) of \(book.count)")
            }
            HStack {
                Button { grid = true } label: {
                    Label("\(Int(scrub ?? Double(index))+1) / \(book.count)", systemImage: "square.grid.2x2.fill")
                        .monospacedDigit().padding(.horizontal, 17).frame(height: 46)
                        .background(.white.opacity(0.13), in: Capsule())
                }.accessibilityHint("Show page thumbnails")
                Spacer()
                HStack(spacing: 6) {
                    arrow(-1)
                    arrow(1)
                }.padding(.horizontal, 6).background(.white.opacity(0.13), in: Capsule())
            }.font(.headline)
        }.padding(.horizontal, 22)
    }

    private func arrow(_ step: Int) -> some View {
        let valid = (0..<book.count).contains(index + step)
        return Button { go(index + step) } label: {
            Image(systemName: "play.fill").rotationEffect(.degrees(step < 0 ? 180 : 0))
                .frame(width: 44, height: 46).contentShape(Rectangle())
        }.disabled(!valid).opacity(valid ? 1 : 0.3)
            .accessibilityLabel(step < 0 ? "Previous page" : "Next page")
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
                                        .overlay { PageImage(url: pages.url(number), limit: 420, trim: pages.trim) }
                                        .overlay { if index == number { Rectangle().strokeBorder(.yellow, lineWidth: 3) } }
                                    Text("\(number+1)").foregroundStyle(index == number ? Color.yellow : .white)
                                }
                            }.id(number)
                        }
                    }.padding()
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

    func makeUIView(context: Context) -> BookScroll { BookScroll() }

    func updateUIView(_ view: BookScroll, context: Context) {
        view.locale = context.environment.locale
        view.tap = tap
        view.changed = { current = $0 }
        view.configure(pages, vertical: vertical, index: current, jump: jump)
    }
}

// Only keep the visible pages and their immediate neighbors decoded.
private final class BookScroll: UIScrollView, UIScrollViewDelegate {
    var locale = Locale.current
    var tap: (() -> Void)?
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
    private var jobs: [Int: Task<Void, Never>] = [:]
    private var positioning = false

    init() {
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        maximumZoomScale = 5
        backgroundColor = .black
        addSubview(strip)
        let single = UITapGestureRecognizer(target: self, action: #selector(toggle))
        let double = UITapGestureRecognizer(target: self, action: #selector(enlarge(_:)))
        double.numberOfTapsRequired = 2
        single.require(toFail: double)
        addGestureRecognizer(single)
        addGestureRecognizer(double)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func toggle() { tap?() }
    @objc private func enlarge(_ gesture: UITapGestureRecognizer) {
        if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
        let point = gesture.location(in: strip)
        let size = CGSize(width: bounds.width / 2.5, height: bounds.height / 2.5)
        zoom(to: CGRect(x: point.x-size.width/2, y: point.y-size.height/2, width: size.width, height: size.height), animated: true)
    }

    func configure(_ newPages: ReaderPages, vertical: Bool, index: Int, jump: Int) {
        guard pages != newPages || self.vertical != vertical || self.jump != jump else { return }
        if pages != newPages {
            for number in Array(views.keys) { remove(number) }
            ratios.removeAll()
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
        isPagingEnabled = !vertical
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
        for (number, view) in views { view.frame = frames[number] }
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
            let view = UIImageView(frame: frames[i])
            view.contentMode = .scaleAspectFit
            view.isAccessibilityElement = true
            view.accessibilityLabel = String(localized: "Page \(i+1)", locale: locale)
            strip.addSubview(view)
            views[i] = view
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.color = .white
            spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
            view.addSubview(spinner)
            spinner.startAnimating()
            jobs[i] = Task { [weak self, weak view] in
                guard !Task.isCancelled else { return }
                let image = await Task.detached(priority: i == number ? .userInitiated : .utility) {
                    pages.image(i)
                }.value
                guard !Task.isCancelled, let self, let view else { return }
                spinner.removeFromSuperview()
                self.jobs[i] = nil
                guard let image else {
                    view.image = UIImage(systemName: "exclamationmark.triangle")
                    view.contentMode = .center
                    return
                }
                view.image = UIImage(cgImage: image)
                self.measured(i, ratio: CGFloat(image.height)/CGFloat(image.width))
            }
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
        views.removeValue(forKey: number)?.removeFromSuperview()
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { strip }
    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateVisible() }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        isPagingEnabled = !vertical && zoomScale <= 1.001
        updateVisible()
    }
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        if !vertical && scale <= 1.001 { resetPosition() }
    }
}
