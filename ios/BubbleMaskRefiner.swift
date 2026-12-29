import CoreGraphics
import Foundation

/// Refines the decoded instances before OCR. Coordinates stay in source pixels.
/// Raw detections are left intact for the model parity tests and the lab switch.
enum BubbleMaskRefiner {
    struct Stats {
        var excluded = 0, redundant = 0, splits = 0, overlaps = 0, repairs = 0
        var summary: String {
            "\(excluded) non-dialogue excluded · \(splits) splits · \(redundant) duplicates removed · \(overlaps) overlaps resolved · \(repairs) mask repairs"
        }
    }

    private struct Region {
        let source: BubbleDetection
        let bounds: CGRect
        let w: Int, h: Int
        var pixels: [UInt8]
        var changed = false
        init(_ d: BubbleDetection) {
            source = d
            bounds = d.maskBounds
            w = Int(bounds.width)
            h = Int(bounds.height)
            pixels = Array(d.mask)
        }
        var area: Int { pixels.reduce(0) { $0 + ($1 == 0 ? 0 : 1) } }
        func offset(_ x: Int, _ y: Int) -> Int {
            (y - Int(bounds.minY)) * w + x - Int(bounds.minX)
        }

        // Work only inside the common crop, never an array the size of the page.
        func shared(with b: Region) -> [(Int, Int)] {
            let r = bounds.intersection(b.bounds)
            guard !r.isEmpty, r.width * r.height <= 1_200_000 else { return [] }
            var result = [(Int, Int)]()
            for y in Int(r.minY)..<Int(r.maxY) {
                var i = offset(Int(r.minX), y)
                var j = b.offset(Int(r.minX), y)
                for _ in 0..<Int(r.width) {
                    if pixels[i] != 0 && b.pixels[j] != 0 { result.append((i, j)) }
                    i += 1
                    j += 1
                }
            }
            return result
        }

        func result(_ id: Int) throws -> BubbleDetection {
            let d = source
            if !changed {
                return BubbleDetection(
                    id: id, kind: d.kind, confidence: d.confidence, box: d.box,
                    maskBounds: d.maskBounds, mask: d.mask, overlay: d.overlay)
            }
            var l = w
            var t = h
            var r = 0
            var b = 0
            for i in pixels.indices where pixels[i] != 0 {
                l = min(l, i % w)
                r = max(r, i % w + 1)
                t = min(t, i / w)
                b = max(b, i / w + 1)
            }
            guard l < r, t < b else { throw DetectorError.invalidPrediction }
            let rect = CGRect(x: Int(bounds.minX) + l, y: Int(bounds.minY) + t, width: r - l, height: b - t)
            var mask = [UInt8]()
            mask.reserveCapacity((r - l) * (b - t))
            for y in t..<b { mask.append(contentsOf: pixels[y * w + l..<y * w + r]) }
            let overlay = try BubbleDetectorEngine.makeOverlay(mask, width: r - l, height: b - t, kind: d.kind)
            return BubbleDetection(
                id: id, kind: d.kind, confidence: d.confidence, box: rect,
                maskBounds: rect, mask: Data(mask), overlay: overlay)
        }
    }

    // A row of isolated dark labels on one dark strip is common on credits
    // and cover indexes. Require a page-wide grid and dark gaps between labels.
    private static func labelStrip(_ page: BubblePageResult) -> Bool {
        let boxes = page.detections.map(\.box).sorted { $0.minX < $1.minX }
        let w = CGFloat(page.image.width), h = CGFloat(page.image.height)
        guard boxes.count >= 3, page.detections.allSatisfy({ $0.kind == .narration }),
              let first = boxes.first, let last = boxes.last,
              first.minX < w * 0.15, last.maxX > w * 0.85,
              boxes.allSatisfy({ abs($0.midY-first.midY) < first.height * 0.45 &&
                  $0.height < h * 0.07 && $0.width < w * 0.32 }) else { return false }
        let band = CGRect(x: 0, y: first.midY-first.height*0.3, width: w, height: first.height*0.6).integral
        guard band.minY >= 0, band.maxY <= h, let values = gray(page.image, band) else { return false }
        var gaps = 0
        for (a,b) in zip(boxes, boxes.dropFirst()) where b.minX-a.maxX > w*0.008 {
            gaps += 1
            let x = Int((a.maxX+b.minX)/2)
            let dark = (0..<Int(band.height)).filter { values[$0 * Int(w) + x] < 95 }.count
            if dark * 4 < Int(band.height) * 3 { return false }
        }
        return gaps >= 2 && values.filter { $0 < 100 }.count * 4 > values.count * 3
    }

    private static func nonDialogue(_ page: BubblePageResult) -> Set<Int> {
        let all = page.detections
        if labelStrip(page) { return Set(all.indices) }
        var discard = Set<Int>()
        var portraits = [Int]()
        for (i,d) in all.enumerated() where d.kind == .speech && d.confidence < 0.9 {
            let b = d.box.integral, w = Int(b.width), h = Int(b.height)
            guard w >= 28, h >= 28, b.maxX <= CGFloat(page.image.width), b.maxY <= CGFloat(page.image.height),
                  b.minX >= 0, b.minY >= 0 else { continue }
            // Clipped reader controls have a solid black disc with a small
            // white stop square. Keep ordinary clipped dialogue.
            if (b.minX == 0 || Int(b.maxX) == page.image.width), w < page.image.width/9,
               abs(w-h) < h/2, let pixels = gray(page.image,b) {
                let radius = Double(h)*0.19
                let cx = b.minX == 0 ? w-Int(Double(h)*0.69) : Int(Double(h)*0.69)
                let cy = h/2
                if cx > Int(radius), cx + Int(radius) < w,
                   pixels[cy*w+cx] > 230,
                   (0..<24).allSatisfy({ k in
                       let angle = Double(k) * .pi/12
                       return pixels[(cy+Int(radius*sin(angle)))*w+cx+Int(radius*cos(angle))] < 35
                   }) { discard.insert(i) }
            }
            // Repeated white circular rims with complex, mostly nonwhite
            // interiors are cast portraits. Require several of the same size.
            guard abs(w-h) < w/10, d.confidence < 0.8, let pixels = gray(page.image,b) else { continue }
            var rim = 0, pale = 0
            for y in 0..<h {
                for x in 0..<w where pixels[y*w+x] > 220 {
                    let dx = Double(x)/Double(w)-0.5, dy = Double(y)/Double(h)-0.5
                    let r = dx*dx+dy*dy
                    if r > 0.14 && r < 0.23 { rim += 1 }
                    if r < 0.12 { pale += 1 }
                }
            }
            if rim * 10 > w*h && pale * 12 < w*h { portraits.append(i) }
        }
        let grid = portraits.filter { i in
            portraits.filter { abs(all[$0].box.width/all[i].box.width-1) < 0.12 }.count >= 3
        }
        if grid.count >= 3 {
            discard.formUnion(grid)
            for (i,d) in all.enumerated() where d.kind == .narration && d.confidence < 0.65 {
                if let p = gray(page.image,d.maskBounds), p.filter({$0 > 145}).count * 30 < p.count {
                    discard.insert(i)
                }
            }
        }
        return discard
    }

    static func refine(_ page: BubblePageResult) throws -> (BubblePageResult, Stats) {
        let start = ProcessInfo.processInfo.systemUptime
        var stats = Stats()
        let excluded = nonDialogue(page)
        stats.excluded = excluded.count
        var regions = page.detections.indices.filter { !excluded.contains($0) }.map { Region(page.detections[$0]) }
        let areas = regions.map(\.area)
        let indices = regions.indices.sorted {
            let a = regions[$0].source.confidence
            let b = regions[$1].source.confidence
            return a == b ? $0 < $1 : a > b
        }
        var drop = Set<Int>()
        // Remove a lower-confidence bridge covering two well-supported
        // neighbors. A single partial prediction cannot veto a full balloon.
        for (rank, i) in indices.enumerated() where areas[i] > 0 {
            let a = regions[i]
            var covered = Set<Int>()
            var contributors = 0
            for j in indices.prefix(rank) where !drop.contains(j) && a.bounds.intersects(regions[j].bounds) {
                let b = regions[j]
                let common = a.shared(with: b)
                let count = common.count
                if count * 100 >= max(areas[i], areas[j]) * 86 {
                    drop.insert(i)
                    break
                }
                guard a.source.kind == .speech, b.source.kind == .speech,
                    count * 10 >= areas[i], count * 10 >= areas[j], areas[j] * 2 >= areas[i]
                else { continue }
                let old = covered.count
                for (k, _) in common { covered.insert(k) }
                if (covered.count - old) * 10 >= areas[i] { contributors += 1 }
                if contributors >= 2, covered.count * 100 >= areas[i] * 80 {
                    drop.insert(i)
                    break
                }
            }
        }
        // Prefer the complete mask over near-contained fragments of the same
        // dialogue. Exclude extreme size differences (e.g. tails over a panel).
        let speech = indices.filter { regions[$0].source.kind == .speech && !drop.contains($0) }
        let bySize = speech.sorted { areas[$0] > areas[$1] }
        for (rank, i) in bySize.enumerated() where !drop.contains(i) {
            for j in bySize.dropFirst(rank + 1) where !drop.contains(j) && areas[j] * 5 >= areas[i] {
                let a = regions[i]
                let b = regions[j]
                guard a.bounds.intersects(b.bounds) else { continue }
                let common = a.shared(with: b).count
                if common * 100 >= areas[j] * 82 { drop.insert(j) }
            }
        }
        // Two offset masks can cover one balloon when a third balloon
        // overlaps one of them. Keep the mask less contaminated by its neighbor.
        for i in speech where !drop.contains(i) && regions[i].source.confidence < 0.85 {
            let a = regions[i]
            let neighbors = speech.filter { $0 != i && !drop.contains($0) && a.bounds.intersects(regions[$0].bounds) }
            for j in neighbors where areas[j] * 10 >= areas[i] * 8 {
                let b = regions[j]
                guard a.shared(with:b).count * 100 >= max(areas[i],areas[j]) * 55 else { continue }
                if neighbors.contains(where: { k in
                    k != j && regions[k].source.confidence > a.source.confidence &&
                    a.shared(with:regions[k]).count * 5 > areas[i] * 2 &&
                    b.shared(with:regions[k]).count * 4 < areas[j]
                }) { drop.insert(i); break }
            }
        }
        stats.redundant = drop.count
        regions = regions.indices.filter { !drop.contains($0) }.map { regions[$0] }
        for i in regions.indices where regions[i].source.kind == .speech {
            if repair(&regions[i], image: page.image) { stats.repairs += 1 }
        }
        for i in regions.indices where regions[i].source.kind == .speech {
            for j in regions.indices where j > i && regions[j].source.kind == .speech {
                let shared = regions[i].shared(with: regions[j])
                guard !shared.isEmpty else { continue }
                var a = regions[i]
                var b = regions[j]
                if separate(&a, &b, shared: shared, image: page.image) {
                    regions[i] = a
                    regions[j] = b
                    stats.overlaps += 1
                }
            }
        }
        var output = [BubbleDetection]()
        for region in regions {
            let parts = split(region, image: page.image, depth: 0)
            stats.splits += parts.count - 1
            for part in parts { output.append(try part.result(output.count + 1)) }
        }
        let t = page.timing
        let timing = DetectionTiming(
            preprocessing: t.preprocessing, inference: t.inference,
            postprocessing: t.postprocessing + ProcessInfo.processInfo.systemUptime - start)
        return (BubblePageResult(image: page.image, detections: output, timing: timing), stats)
    }

    static func gray(_ image: CGImage, _ rect: CGRect) -> [UInt8]? {
        let w = Int(rect.width)
        let h = Int(rect.height)
        guard w * h <= 3_000_000, let crop = image.cropping(to: rect),
            let c = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
            let bytes = c.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        c.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Array(UnsafeBufferPointer(start: bytes, count: w * h))
    }

    // Low-resolution masks sometimes have a deep notch through the text.
    // Only bridge a short internal gap flanked by substantial mask on both
    // sides, with ink and uninterrupted light paper on the opposite sides.
    private static func repair(_ r: inout Region, image: CGImage) -> Bool {
        let w = r.w
        let h = r.h
        guard min(w, h) >= 20, w * h <= 1_200_000 else { return false }
        var gaps = [Range<Int>]()
        for y in h / 8..<(h - h / 8) {
            let start = y * w
            var x = 0
            var run = 0
            while x < w {
                if r.pixels[start + x] != 0 {
                    x += 1
                    run += 1
                    continue
                }
                let l = x
                while x < w && r.pixels[start + x] == 0 { x += 1 }
                let left = run
                run = 0
                guard left >= w / 7, x - l <= w / 3, x <= w - w / 7 else { continue }
                var right = x
                while right < w && r.pixels[start + right] != 0 { right += 1 }
                guard right - x >= w / 7, l <= w * 2 / 3, x >= w / 3 else { continue }
                gaps.append((start + l)..<(start + x))
            }
        }
        guard !gaps.isEmpty, let light = gray(image, r.bounds) else { return false }
        // A letter can occupy the entire gap on a particular scanline.
        // Evaluate the paper along both flanks over the whole notch instead.
        var changes = [Int]()
        var dark = 0
        var paperRows = 0
        let margin = max(2, w / 12)
        var ceiling = [Int](repeating: -1, count: w)
        for y in 0..<h {
            for x in 0..<w where ceiling[x] < 0 && r.pixels[y * w + x] != 0 { ceiling[x] = y }
        }
        for gap in gaps {
            let l = gap.lowerBound
            let u = gap.upperBound
            if light[(l - margin)..<l].contains(where: { $0 >= 205 }),
                light[u..<(u + margin)].contains(where: { $0 >= 205 })
            {
                paperRows += 1
            }
            for i in gap where ceiling[i % w] >= 0 && ceiling[i % w] < i / w {
                changes.append(i)
                if light[i] < 145 { dark += 1 }
            }
        }
        guard dark >= 3, paperRows * 2 >= gaps.count, changes.count * 5 < r.area else { return false }
        for i in changes { r.pixels[i] = 255 }
        r.changed = true
        return true
    }

    // Distances to the two non-overlap regions. A center-based bisector
    // would give long balloons too little space next to a small neighbor.
    private static func separate(_ a: inout Region, _ b: inout Region, shared: [(Int, Int)], image: CGImage) -> Bool {
        let common = a.bounds.intersection(b.bounds)
        let w = Int(common.width)
        let h = Int(common.height)
        guard let values = gray(image, common) else { return false }
        var votes = [Int](repeating: 0, count: w * h)
        var active = [UInt8](repeating: 0, count: w * h)
        func depth(_ region: Region) -> [Int] {
            // The outside of the overlap crop is not necessarily a mask edge.
            // Pad by the smaller overlap extent, the maximum relevant depth.
            let pad = CGFloat(min(w, h) + 1)
            let patch = region.bounds.intersection(common.insetBy(dx: -pad, dy: -pad))
            let width = Int(patch.width)
            let height = Int(patch.height)
            let offset = region.offset(Int(patch.minX), Int(patch.minY))
            var dist = [Int](repeating: 0, count: width * height)
            for y in 0..<height {
                for x in 0..<width where region.pixels[offset + y * region.w + x] != 0 {
                    let i = y * width + x
                    dist[i] = x == 0 || y == 0 ? 1 : 1 + min(dist[i - 1], dist[i - width])
                }
            }
            for y in (0..<height).reversed() {
                for x in (0..<width).reversed() {
                    let i = y * width + x
                    dist[i] =
                        x == width - 1 || y == height - 1
                        ? min(dist[i], 1) : min(dist[i], 1 + min(dist[i + 1], dist[i + width]))
                }
            }
            let start = Int(common.minY - patch.minY) * width + Int(common.minX - patch.minX)
            return (0..<w * h).map { dist[start + ($0 / w) * width + $0 % w] }
        }
        let da = depth(a)
        let db = depth(b)
        let origin = a.offset(Int(common.minX), Int(common.minY))
        let stride = a.w
        func local(_ i: Int) -> Int {
            let k = i - origin
            return (k / stride) * w + k % stride
        }
        for (i, _) in shared {
            let k = local(i)
            votes[k] = da[k] - db[k]
            active[k] = values[k] < 165 ? 1 : 0
        }
        // Keep compact shared ink strokes together instead of slicing glyphs.
        for seed in active.indices where active[seed] == 1 {
            var queue = [seed]
            var head = 0
            var sum = 0
            active[seed] = 0
            while head < queue.count {
                let k = queue[head]
                head += 1
                sum += votes[k]
                for y in max(0, k / w - 1)...min(h - 1, k / w + 1) {
                    for x in max(0, k % w - 1)...min(w - 1, k % w + 1) where active[y * w + x] == 1 {
                        active[y * w + x] = 0
                        queue.append(y * w + x)
                    }
                }
            }
            if queue.count * 3 < shared.count { for k in queue { votes[k] = sum } }
        }
        let lostA = shared.reduce(0) { $0 + (votes[local($1.0)] < 0 ? 1 : 0) }
        guard lostA * 2 < a.area, (shared.count - lostA) * 2 < b.area else { return false }
        for (i, j) in shared {
            if votes[local(i)] < 0 { a.pixels[i] = 0 } else { b.pixels[j] = 0 }
        }
        a.changed = true
        b.changed = true
        return true
    }

    // Isolate paper connected through a neck. Exclude the outer outline and
    // artwork by flooding from outside. Only enclosed ink can support a split.
    private static func split(_ r: Region, image: CGImage, depth: Int) -> [Region] {
        let w = r.w
        let h = r.h
        let n = w * h
        guard depth < 2, r.source.kind == .speech, min(w, h) >= 28, max(w, h) >= 48,
            n <= 1_200_000, let gray = gray(image, r.bounds)
        else { return [r] }
        var state = [UInt8](repeating: 0, count: n)
        var paper = 0
        for i in 0..<n where r.pixels[i] != 0 && gray[i] >= 191 {
            state[i] = 1
            paper += 1
        }
        guard paper > n / 4 else { return [r] }
        var queue = [Int]()
        var largest = [Int]()
        var second = [Int]()
        func flood(_ seed: Int, _ from: UInt8, _ to: UInt8) {
            queue.removeAll(keepingCapacity: true)
            queue.append(seed)
            state[seed] = to
            var head = 0
            while head < queue.count {
                let i = queue[head]
                head += 1
                if i >= w && state[i - w] == from {
                    state[i - w] = to
                    queue.append(i - w)
                }
                if i < n - w && state[i + w] == from {
                    state[i + w] = to
                    queue.append(i + w)
                }
                if i % w > 0 && state[i - 1] == from {
                    state[i - 1] = to
                    queue.append(i - 1)
                }
                if i % w < w - 1 && state[i + 1] == from {
                    state[i + 1] = to
                    queue.append(i + 1)
                }
            }
        }
        for i in 0..<n where state[i] == 1 {
            flood(i, 1, 2)
            if queue.count > largest.count {
                second = largest
                largest = queue
            } else if queue.count > second.count {
                second = queue
            }
            if largest.count * 100 > paper * 85 { break }
        }
        func isolate(_ region: [Int]) {
            state = [UInt8](repeating: 0, count: n)
            for i in region { state[i] = 1 }
            for x in 0..<w {
                if state[x] == 0 { flood(x, 0, 2) }
                if state[n - w + x] == 0 { flood(n - w + x, 0, 2) }
            }
            for y in 0..<h {
                if state[y * w] == 0 { flood(y * w, 0, 2) }
                if state[y * w + w - 1] == 0 { flood(y * w + w - 1, 0, 2) }
            }
        }
        // A continuous drawn divider separates two paper components. Require
        // substantial, independently enclosed ink in each before partitioning.
        func hasLetters(_ area: Int) -> Bool {
            var count = 0
            for i in 0..<n where state[i] == 0 && gray[i] < 155 && r.pixels[i] != 0 { count += 1 }
            return count >= max(18, area / 32) && count < area
        }
        isolate(largest)
        if second.count * 100 >= paper * 15, (largest.count + second.count) * 4 >= paper * 3, hasLetters(largest.count)
        {
            let first = state
            isolate(second)
            if hasLetters(second.count) {
                // Seed with both interiors (including the holes in the paper),
                // then expand only into the undecided outline pixels.
                var labels = [UInt8](repeating: 0, count: n)
                queue.removeAll(keepingCapacity: true)
                for i in 0..<n where r.pixels[i] != 0 {
                    if first[i] != 2 { labels[i] = 1 } else if state[i] != 2 { labels[i] = 2 }
                    if labels[i] != 0 { queue.append(i) }
                }
                var head = 0
                func grow(_ j: Int, _ label: UInt8) {
                    if labels[j] == 0 {
                        labels[j] = label
                        queue.append(j)
                    }
                }
                while head < queue.count {
                    let k = queue[head]
                    let v = labels[k]
                    head += 1
                    if k >= w { grow(k - w, v) }
                    if k < n - w { grow(k + w, v) }
                    if k % w > 0 { grow(k - 1, v) }
                    if k % w < w - 1 { grow(k + 1, v) }
                }
                var a = r
                var b = r
                for i in 0..<n {
                    if labels[i] == 1 { b.pixels[i] = 0 } else { a.pixels[i] = 0 }
                }
                if min(a.area, b.area) * 8 >= r.area {
                    a.changed = true
                    b.changed = true
                    let topA = largest.min()! / w
                    let topB = second.min()! / w
                    let aFirst =
                        abs(topA - topB) > h / 3
                        ? topA < topB : largest.map { $0 % w }.min()! < second.map { $0 % w }.min()!
                    return aFirst ? [a, b] : [b, a]
                }
            }
            state = first
        }
        guard largest.count * 2 > paper else { return [r] }
        // A slanted join has no completely blank horizontal or vertical
        // scanline. Project onto a few candidate normals in source pixels.
        // Keep the same projection for the cut that was tested for clear ink.
        struct Axis {
            let vertical: Bool
            let slope: Int
            let cross: Int
            func row(_ x: Int, _ y: Int) -> Int {
                let along = vertical ? y : x
                let across = vertical ? x : y
                return along + ((slope < 0 ? cross - 1 - across : across) * abs(slope)) / 2
            }
        }
        var best: (score: Double, axis: Axis, cut: Int)?
        for (vertical, slope) in [
            (true, 0), (false, 0), (true, 1), (true, -1), (false, 1), (false, -1), (true, 2), (true, -2),
        ] {
            if slope != 0 && best?.axis.slope == 0 { break }
            let cross = vertical ? w : h
            let axis = Axis(vertical: vertical, slope: slope, cross: cross)
            let length = (vertical ? h : w) + cross * abs(slope) / 2
            guard length >= 46 else { continue }
            var lo = [Int](repeating: cross, count: length)
            var hi = [Int](repeating: -1, count: length)
            var ink = [Int](repeating: 0, count: length)
            for i in 0..<n where state[i] != 2 {
                let row = axis.row(i % w, i / w)
                let col = vertical ? i % w : i / w
                lo[row] = min(lo[row], col)
                hi[row] = max(hi[row], col)
                if state[i] == 0 && gray[i] < 155 && r.pixels[i] != 0 { ink[row] += 1 }
            }
            let widths = lo.indices.map { max(0, hi[$0] - lo[$0] + 1) }
            guard let start = widths.firstIndex(where: { $0 >= 10 }), let end = widths.lastIndex(where: { $0 >= 10 }),
                end - start >= 40
            else { continue }
            let span = end - start
            let margin = max(13, span / 6)
            let reach = max(10, span / 3)
            var prefix = [0]
            for k in ink { prefix.append(prefix.last! + k) }
            let minimumInk = max(16, prefix[length] / 20)
            var cursor = start
            while cursor <= end {
                if ink[cursor] != 0 {
                    cursor += 1
                    continue
                }
                let a = cursor
                while cursor <= end && ink[cursor] == 0 { cursor += 1 }
                let b = cursor - 1
                let j = (a + b) / 2
                guard j >= start + margin, j <= end - margin,
                    prefix[j] >= minimumInk, prefix[length] - prefix[j] >= minimumInk
                else { continue }
                // Opposing notches can be offset along a slanted join.
                // Locate the tips independently near a whitespace corridor.
                let gap = b - a + 1
                guard gap >= max(3, min(9, span / 24)) else { continue }
                let slack = max(2, span / 14)
                let near = max(start + 4, a - slack)...min(end - 4, b + slack)
                guard let l = near.max(by: { lo[$0] < lo[$1] }), let u = near.min(by: { hi[$0] < hi[$1] }) else {
                    continue
                }
                let before = max(start, min(l, u) - reach)..<(min(l, u) - 2)
                let after = (max(l, u) + 3)...min(end, max(l, u) + reach)
                let neck = hi[u] - lo[l] + 1
                let shoulder = min(widths[before].max()!, widths[after].max()!)
                guard shoulder >= 16, neck > 0, neck * 100 <= shoulder * 90 else { continue }
                if slope != 0 && neck * 10 > shoulder * 7 { continue }
                let left = lo[l] - max(lo[before].min()!, lo[after].min()!)
                let right = min(hi[before].max()!, hi[after].max()!) - hi[u]
                let notch = max(2, shoulder / 25)
                guard left >= notch, right >= notch else { continue }
                // Sharp spikes in shout balloons can mimic two opposing turns.
                // Require a gap wider than ordinary leading for shallow joins.
                if neck * 10 > shoulder * 6 && gap * 19 < span { continue }
                let score = Double(shoulder - neck) / Double(shoulder) + Double(min(gap, span / 6)) / Double(span)
                if score > (best?.score ?? 0) { best = (score, axis, j) }
            }
        }
        guard let best else { return [r] }
        var a = r
        var b = r
        for i in 0..<n where r.pixels[i] != 0 {
            if best.axis.row(i % w, i / w) < best.cut { b.pixels[i] = 0 } else { a.pixels[i] = 0 }
        }
        a.changed = true
        b.changed = true
        guard min(a.area, b.area) * 8 >= r.area else { return [r] }
        return split(a, image: image, depth: depth + 1) + split(b, image: image, depth: depth + 1)
    }
}
