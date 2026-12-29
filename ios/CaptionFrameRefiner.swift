import CoreGraphics
import Foundation

/// Recover separate printed caption interiors near narration detections.
/// An overlapping quote can cover a corner of the caption behind it.
enum CaptionFrameRefiner {
    private struct Frame {
        let box: CGRect
        let mask: [UInt8]
        let tucked: Bool
    }

    // White display lettering over artwork has no enclosing frame. Look for
    // two left-aligned rows of tall glyphs with a smaller subtitle. Limit
    // connected components to the top strip and skip pages without dialogue.
    private static func heading(_ page: BubblePageResult) throws -> BubbleDetection? {
        let image = page.image, w = image.width, h = image.height / 8
        guard w >= 480, h >= 48, w*h <= 1_500_000,
              page.detections.contains(where: { $0.kind == .speech }),
              var pixels = BubbleMaskRefiner.gray(image, CGRect(x:0,y:0,width:w,height:h)) else { return nil }
        let unit = min(w,image.height)
        let low = max(8,unit/100), high = unit/22
        // Large white gutters otherwise dominate the flood fill. A heading
        // must have repeated white strokes on several sampled scan lines.
        var striped = 0
        for y in stride(from:0,to:h,by:max(2,low/3)) {
            var runs = 0
            for x in 1..<w where pixels[y*w+x] >= 220 && pixels[y*w+x-1] < 220 {
                runs += 1
                if runs >= 11 { striped += 1; break }
            }
            if striped >= 3 { break }
        }
        guard striped >= 3 else { return nil }
        var glyphs = [CGRect]()
        var queue = [Int]()
        for seed in pixels.indices where pixels[seed] >= 220 {
            queue.removeAll(keepingCapacity:true)
            queue.append(seed)
            pixels[seed] = 0
            var l = w, t = h, r = 0, b = 0, k = 0
            func visit(_ i:Int) {
                if pixels[i] >= 220 { pixels[i] = 0; queue.append(i) }
            }
            while k < queue.count {
                let i = queue[k], x = i%w, y = i/w
                k += 1
                l = min(x,l); r = max(x,r); t = min(y,t); b = max(y,b)
                if x > 0 { visit(i-1) }
                if x+1 < w { visit(i+1) }
                if y > 0 { visit(i-w) }
                if y+1 < h { visit(i+w) }
            }
            let height = b-t+1, width = r-l+1
            if (low...high).contains(height), width*7 >= height, width <= 2*height,
               k*4 >= width*height, t > 0, b+1 < h {
                glyphs.append(CGRect(x:l,y:t,width:width,height:height))
            }
            if glyphs.count > 300 { return nil }
        }
        guard glyphs.count >= 16 else { return nil }
        glyphs.sort { $0.minX < $1.minX }
        func row(_ first: CGRect, minimum: Int) -> CGRect? {
            var line = first, count = 0
            for g in glyphs where abs(g.minY-first.minY) <= first.height*0.1 &&
                abs(g.height-first.height) <= first.height*0.12 {
                if g.minX-line.maxX > first.height { break }
                line = line.union(g)
                count += 1
            }
            return count >= minimum ? line : nil
        }
        for g in glyphs where g.minX < CGFloat(w)*0.18 && g.height >= CGFloat(low)*1.4 {
            guard let top = row(g,minimum:11), top.width > 8*top.height else { continue }
            for sub in glyphs where abs(sub.minX-top.minX) < top.height*0.4 &&
                sub.minY > top.maxY && sub.minY-top.maxY < top.height*0.65 &&
                (0.55...0.9).contains(sub.height/top.height) {
                guard let bottom = row(sub,minimum:5), bottom.width < top.width*0.9,
                      abs(bottom.minX-top.minX) < top.height*0.4 else { continue }
                let pad = ceil(top.height*0.36)
                let box = top.union(bottom).insetBy(dx:-pad,dy:-pad).integral
                guard box.minX >= 0, box.minY >= 0, box.maxX <= CGFloat(w), box.maxY <= CGFloat(h),
                      !page.detections.contains(where: { $0.box.intersects(box) }) else { continue }
                let width = Int(box.width), height = Int(box.height)
                var mask = [UInt8](repeating:0,count:width*height)
                for line in [top,bottom] {
                    let padded = line.insetBy(dx:-pad,dy:-pad)
                    for y in Int(padded.minY-box.minY)..<Int(padded.maxY-box.minY) {
                        for x in Int(padded.minX-box.minX)..<Int(padded.maxX-box.minX) { mask[y*width+x] = 255 }
                    }
                }
                let overlay = try BubbleDetectorEngine.makeOverlay(mask,width:width,height:height,kind:.narration)
                var result = BubbleDetection(id:page.detections.count+1,kind:.narration,confidence:0,
                                             box:box,maskBounds:box,mask:Data(mask),overlay:overlay)
                result.isOverlayCaption = true
                return result
            }
        }
        return nil
    }

    static func refine(_ page: BubblePageResult) throws -> BubblePageResult {
        let framed = try refineFrames(page)
        let start = ProcessInfo.processInfo.systemUptime
        let extra = try heading(framed)
        let t = framed.timing
        return BubblePageResult(image:page.image, detections:framed.detections + (extra.map { [$0] } ?? []),
            timing:DetectionTiming(preprocessing:t.preprocessing,inference:t.inference,
                                    postprocessing:t.postprocessing + (ProcessInfo.processInfo.systemUptime-start)))
    }

    private static func refineFrames(_ page: BubblePageResult) throws -> BubblePageResult {
        let start = ProcessInfo.processInfo.systemUptime
        let raw = page.detections
        let captions = raw.indices.filter { raw[$0].kind == .narration }
        guard !captions.isEmpty else { return page }
        let w = page.image.width
        let h = page.image.height
        // Search locally, including the space just outside each coarse box.
        let pageRect = CGRect(x: 0, y: 0, width: w, height: h)
        var windows = [CGRect]()
        for i in captions {
            let b = raw[i].maskBounds
            var rect = b.insetBy(dx: -max(32, b.width * 0.90), dy: -max(32, b.height * 1.30)).integral.intersection(
                pageRect)
            var j = 0
            while j < windows.count {
                if rect.intersects(windows[j]) {
                    rect = rect.union(windows.remove(at: j))
                    j = 0
                } else {
                    j += 1
                }
            }
            windows.append(rect)
        }
        var frames = [Frame]()
        for rect in windows {
            frames += findFrames(page.image, in: rect)
        }
        guard !frames.isEmpty else { return page }
        func area(_ r: CGRect) -> CGFloat { r.isNull ? 0 : r.width * r.height }
        var used = Set<Int>()
        var replace = Set<Int>()
        for i in captions {
            let box = raw[i].maskBounds
            var matches = [Int]()
            var support: CGFloat = 0
            for j in frames.indices {
                let b = frames[j].box
                let a = area(b.intersection(box))
                if a >= min(area(b), area(box)) * 0.65 && area(b) <= area(box) * 1.65 {
                    matches.append(j)
                    support += a
                }
            }
            if support >= area(box) * 0.44 {
                replace.insert(i)
                used.formUnion(matches)
            }
        }
        guard !used.isEmpty else { return page }
        // A small framed quote can sit mostly outside its parent prediction.
        let anchored = used
        for j in frames.indices where !used.contains(j) {
            let b = frames[j].box
            if anchored.contains(where: { frames[$0].box.insetBy(dx: -5, dy: -5).intersects(b) }) {
                used.insert(j)
            }
        }
        // Never assign a speech balloon's pixels to a recovered caption.
        for j in used {
            let b = frames[j].box
            if raw.indices.contains(where: {
                !replace.contains($0) && area(raw[$0].box.intersection(b)) > area(b) * 0.35
            }) {
                return page
            }
        }
        var result = [BubbleDetection]()
        for i in raw.indices where !replace.contains(i) {
            let d = raw[i]
            result.append(
                BubbleDetection(
                    id: result.count + 1, kind: d.kind, confidence: d.confidence,
                    box: d.box, maskBounds: d.maskBounds, mask: d.mask, overlay: d.overlay))
        }
        var sorted = used.sorted {
            (frames[$0].box.minY, frames[$0].box.minX) < (frames[$1].box.minY, frames[$1].box.minX)
        }
        // Near-aligned tops on the same row may differ by a pixel or two.
        var startOfRow = 0
        while startOfRow < sorted.count {
            let first = frames[sorted[startOfRow]].box
            var end = startOfRow + 1
            while end < sorted.count && frames[sorted[end]].box.minY - first.minY <= first.height * 0.15 { end += 1 }
            sorted[startOfRow..<end].sort { frames[$0].box.minX < frames[$1].box.minX }
            startOfRow = end
        }
        for j in sorted {
            let f = frames[j]
            let b = f.box
            let overlay = try BubbleDetectorEngine.makeOverlay(
                f.mask, width: Int(b.width), height: Int(b.height), kind: .narration)
            var d = BubbleDetection(
                id: result.count + 1, kind: .narration, confidence: 0,
                box: b, maskBounds: b, mask: Data(f.mask), overlay: overlay)
            d.isFramedCaption = true
            result.append(d)
        }
        let t = page.timing
        return BubblePageResult(
            image: page.image, detections: result,
            timing: DetectionTiming(
                preprocessing: t.preprocessing,
                inference: t.inference,
                postprocessing: t.postprocessing + (ProcessInfo.processInfo.systemUptime - start)))
    }

    private static func findFrames(_ image: CGImage, in rect: CGRect) -> [Frame] {
        let w = Int(rect.width)
        let h = Int(rect.height)
        guard let crop = image.cropping(to: rect),
            let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
            let p = context.data?.assumingMemoryBound(to: UInt8.self)
        else { return [] }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        var visited = [Bool](repeating: false, count: w * h)
        var queue = [Int32]()
        var frames = [Frame]()
        func push(_ i: Int) {
            if !visited[i] && p[i] >= 205 {
                visited[i] = true
                queue.append(Int32(i))
            }
        }
        for seed in 0..<w * h where !visited[seed] && p[seed] >= 205 {
            queue.removeAll(keepingCapacity: true)
            push(seed)
            var head = 0
            var l = w
            var r = 0
            var t = h
            var b = 0
            while head < queue.count {
                let i = Int(queue[head])
                let x = i % w
                let y = i / w
                head += 1
                l = min(l, x)
                r = max(r, x)
                t = min(t, y)
                b = max(b, y)
                if x > 0 { push(i - 1) }
                if x + 1 < w { push(i + 1) }
                if y > 0 { push(i - w) }
                if y + 1 < h { push(i + w) }
            }
            let width = r - l + 1
            let height = b - t + 1
            let n = width * height
            guard l >= 2, t >= 2, r < w - 2, b < h - 2, width >= 30, height >= 14, width >= height, n <= 500_000,
                queue.count * 100 >= n * 36
            else { continue }
            // Confirm straight dark rules immediately outside white paper.
            // The back frame's bottom rule may be hidden by the front one.
            var top = 0
            var bottom = 0
            var left = 0
            var right = 0
            for x in l...r {
                if p[t * w + x] >= 195 && min(p[(t - 1) * w + x], p[(t - 2) * w + x]) < 150 { top += 1 }
                if p[b * w + x] >= 195 && min(p[(b + 1) * w + x], p[(b + 2) * w + x]) < 150 { bottom += 1 }
            }
            for y in t...b {
                if p[y * w + l] >= 195 && min(p[y * w + l - 1], p[y * w + l - 2]) < 150 { left += 1 }
                if p[y * w + r] >= 195 && min(p[y * w + r + 1], p[y * w + r + 2]) < 150 { right += 1 }
            }
            // A box tucked under the preceding one can lose part of its top
            // rule. Require a complete bottom and two strong sides in that case.
            let tucked = top * 100 >= width * 30 && bottom * 100 >= width * 90 && min(left, right) * 100 >= height * 80
            guard top * 100 >= width * 78 || tucked, bottom * 100 >= width * 20, min(left, right) * 100 >= height * 60,
                max(left, right) * 100 >= height * 82
            else { continue }
            var mask = [UInt8](repeating: 0, count: n)
            for index in queue {
                let i = Int(index)
                mask[(i / w - t) * width + i % w - l] = 255
            }
            // A one-pixel paper gap can be darkened by antialiasing.
            // Bridge short runs only when bounded on both sides by paper.
            for y in 1..<(height - 1) {
                var leftPaper = -1
                for x in 0..<width {
                    let k = y * width + x
                    if mask[k] != 0 {
                        if leftPaper >= 0 && x - leftPaper > 1 && x - leftPaper <= max(6, height / 2) {
                            for xx in (leftPaper + 1)..<x { mask[y * width + xx] = 255 }
                        }
                        leftPaper = x
                    } else if p[(t + y) * w + l + x] < 178 {
                        leftPaper = -1
                    }
                }
            }
            // Fill only enclosed lettering. Flooding from the perimeter keeps
            // the other frame, its text and the visible exterior out of this mask.
            var outside = [Int]()
            func visit(_ k: Int) {
                if mask[k] == 0 {
                    mask[k] = 1
                    outside.append(k)
                }
            }
            for x in 0..<width {
                visit(x)
                visit(n - width + x)
            }
            for y in 0..<height {
                visit(y * width)
                visit(y * width + width - 1)
            }
            head = 0
            while head < outside.count {
                let k = outside[head]
                let x = k % width
                let y = k / width
                head += 1
                if x > 0 { visit(k - 1) }
                if x + 1 < width { visit(k + 1) }
                if y > 0 { visit(k - width) }
                if y + 1 < height { visit(k + width) }
            }
            var ink = 0
            for k in 0..<n {
                mask[k] = mask[k] == 1 ? 0 : 255
                if mask[k] != 0 && p[(t + k / width) * w + l + k % width] < 140 { ink += 1 }
            }
            guard ink * 100 >= n * 4, ink * 100 <= n * 46, outside.count * 100 <= n * 36 else { continue }
            let box = CGRect(x: Int(rect.minX) + l, y: Int(rect.minY) + t, width: width, height: height)
            frames.append(Frame(box: box, mask: mask, tucked: top * 100 < width * 78))
        }
        // A weak top rule is only explained by another verified box
        // immediately above and covering that part of the top edge.
        return frames.filter { f in
            !f.tucked || frames.contains { front in
                !front.tucked && front.box.minY < f.box.minY &&
                abs(front.box.maxY - f.box.minY) <= max(4, f.box.height * 0.15) &&
                min(front.box.maxX, f.box.maxX) - max(front.box.minX, f.box.minX) >= f.box.width * 0.2
            }
        }
    }
}
