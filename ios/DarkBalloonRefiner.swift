import CoreGraphics
import Foundation

/// Recover small colored balloons from the paper and lettering of their
/// neighbors. Keep light and dark paper separate on mixed dialogue pages.
enum DarkBalloonRefiner {
  private typealias RGB = BubblePixel

  private struct Raster {
    let context: CGContext
    let bytes: UnsafePointer<UInt8>
    let width: Int
    init?(_ image: CGImage) {
      width = image.width
      let space =
        image.colorSpace?.model == .rgb ? image.colorSpace! : CGColorSpaceCreateDeviceRGB()
      guard
        let c = CGContext(
          data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
          bytesPerRow: image.width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            | CGBitmapInfo.byteOrder32Big.rawValue),
        let p = c.data
      else { return nil }
      c.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      context = c
      bytes = UnsafePointer(p.assumingMemoryBound(to: UInt8.self))
    }
    subscript(i: Int) -> RGB {
      let p = i * 4
      return RGB(r: Int(bytes[p]), g: Int(bytes[p + 1]), b: Int(bytes[p + 2]))
    }
  }

  // Require both a stable color and substantial contrasting ink.
  // A panel border, an empty stripe or a black gutter is not a seed.
  private static func sample(_ d: BubbleDetection, _ image: CGImage) -> RGB? {
    let b = d.maskBounds
    let w = Int(b.width)
    let h = Int(b.height)
    guard w >= 22, h >= 14, w * h == d.mask.count, w * h <= 600_000,
      let crop = image.cropping(to: b), crop.width == w, crop.height == h, let raster = Raster(crop)
    else { return nil }
    defer { withExtendedLifetime(raster) {} }
    var samples = [RGB]()
    var bins = [Int](repeating: 0, count: 4096)
    var bright = 0
    var dark = 0
    for i in stride(from: 0, to: w * h, by: max(1, w * h / 3000)) where d.mask[i] != 0 {
      let c = raster[i]
      samples.append(c)
      if c.luminance > 175 { bright += 1 }
      if c.luminance < 128 { dark += 1 }
    }
    let pale = bright * 2 > samples.count
    if pale {
      guard dark >= 16, dark * 100 >= samples.count * 5 else { return nil }
      for c in samples where c.luminance >= 220 && c.saturation >= 42 { bins[c.bin] += 1 }
    } else {
      guard !d.isFramedCaption, bright >= 16, bright * 100 >= samples.count * 5,
        bright * 2 < samples.count
      else { return nil }
      for c in samples where c.luminance < 136 && c.saturation >= 35 { bins[c.bin] += 1 }
    }
    guard let mode = bins.indices.max(by: { bins[$0] < bins[$1] }),
      bins[mode] * (pale ? 20 : 10) >= samples.count
    else { return nil }
    let center = RGB(bin: mode)
    let stable = samples.filter { $0.distance(center) <= (pale ? 32 : 19) }
    guard stable.count * 100 >= samples.count * 30 else { return nil }
    func median(_ channel: KeyPath<RGB, Int>) -> Int {
      stable.map { $0[keyPath: channel] }.sorted()[stable.count / 2]
    }
    return RGB(r: median(\.r), g: median(\.g), b: median(\.b))
  }

  static func refine(_ page: BubblePageResult) throws -> BubblePageResult {
    let start = ProcessInfo.processInfo.systemUptime
    let sampled = page.detections.map { $0.isOverlayCaption ? nil : sample($0, page.image) }
    let seeds = sampled.compactMap { $0 }
    func dominant(pale: Bool) -> (RGB, Int)? {
      let colors = seeds.filter { ($0.luminance >= 180) == pale }
      return colors.map { c in (c, colors.filter { $0.distance(c) < 18 }.count) }
        .max(by: { $0.1 < $1.1 })
    }
    let dark = dominant(pale: false)
    let tint = dominant(pale: true)
    // Pure white is common in artwork. Require repeated tinted fills,
    // including a speech balloon, before searching beyond model boxes.
    let useTint =
      tint.map { paper, votes in
        votes >= 2
          && page.detections.indices.contains {
            page.detections[$0].kind == .speech && (sampled[$0]?.distance(paper) ?? 255) < 18
          }
      } ?? false
    guard dark != nil || useTint, let raster = Raster(page.image) else { return page }
    defer { withExtendedLifetime(raster) {} }
    var result = page
    if let (paper, votes) = dark {
      let anchors = Set(sampled.indices.filter { (sampled[$0]?.distance(paper) ?? 255) < 18 })
      result = try recover(result, raster, paper: paper, votes: votes, anchors: anchors)
    }
    if useTint, let (paper, votes) = tint {
      result = try recover(result, raster, paper: paper, votes: votes)
    }
    let timing = page.timing
    return BubblePageResult(
      image: page.image, detections: result.detections,
      timing: DetectionTiming(
        preprocessing: timing.preprocessing, inference: timing.inference,
        postprocessing: timing.postprocessing + (ProcessInfo.processInfo.systemUptime - start)))
  }

  private static func recover(
    _ page: BubblePageResult, _ raster: Raster,
    paper: RGB, votes: Int, anchors: Set<Int>? = nil
  ) throws -> BubblePageResult {
    let pale = paper.luminance >= 180
    let tolerance = pale ? 64 : 48
    let w = raster.width
    let h = page.image.height
    // Flood the paper once. Avoid materializing a separate bitmap for
    // each seed. Flat areas too big to be a balloon are discarded.
    var map = [UInt8](repeating: 0, count: w * h)
    let floor = paper.luminance - (pale ? 44 : 23)
    for i in map.indices {
      let c = raster[i]
      if c.distance(paper) <= tolerance, c.luminance >= floor { map[i] = 1 }
    }
    var candidates = [BubbleDetection]()
    var q = [Int32]()
    for seed in map.indices where map[seed] == 1 {
      q.removeAll(keepingCapacity: true)
      var l = w
      var t = h
      var r = 0
      var b = 0
      func add(_ i: Int) {
        if map[i] == 1 {
          map[i] = 0
          q.append(Int32(i))
        }
      }
      add(seed)
      var k = 0
      while k < q.count {
        let i = Int(q[k])
        let x = i % w
        let y = i / w
        k += 1
        l = min(l, x)
        t = min(t, y)
        r = max(r, x)
        b = max(b, y)
        if x > 0 { add(i - 1) }
        if x + 1 < w { add(i + 1) }
        if y > 0 { add(i - w) }
        if y + 1 < h { add(i + w) }
      }
      let width = r - l + 1
      let height = b - t + 1
      guard q.count >= 240, width >= 20, height >= 13, width * height <= 800_000,
        q.count * 7 >= width * height
      else { continue }
      let large = pale && (width > w / 2 || height > h / 3)
      candidates += try blocks(
        q, x0: l, y0: t, w: width, h: height, source: raster, paper: paper, framesOnly: large)
      if candidates.count > 200 { return page }
    }
    // Match by actual mask, not just intersecting bounding rectangles.
    // A candidate that would only replace a fragment of the old text
    // must leave the original detection intact.
    var keep = Set<Int>()
    var replace = Set<Int>()
    for (i, old) in page.detections.enumerated() {
      // Pale candidates must pass the interior overlap test below, even
      // when a busy rim skews the color histogram of a coarse model box.
      guard !old.isOverlayCaption, old.paperLettering == nil else { continue }
      if let anchors, !anchors.contains(i) { continue }
      let b = old.maskBounds
      let width = Int(b.width)
      guard width > 0, !b.isEmpty, width * Int(b.height) == old.mask.count,
        b.minX >= 0, b.minY >= 0, b.maxX <= CGFloat(w), b.maxY <= CGFloat(h)
      else { continue }
      let hits = candidates.indices.filter { j in
        guard candidates[j].maskBounds.intersects(b),
          let rows = candidates[j].paperLettering?.rows
        else { return false }
        return rows.contains { row in
          let point = CGPoint(x: row.midX, y: row.midY)
          return old.owns(Int(point.x), Int(point.y))
        }
      }
      guard !hits.isEmpty else { continue }
      let windows = hits.flatMap { candidates[$0].paperLettering?.rows ?? [] }
        .map { $0.insetBy(dx: -2, dy: -2) }
      // Exclude rims and artwork. Count only contrasting strokes
      // bracketed by the learned paper color.
      let reach = min(64, Int(windows.map(\.height).max() ?? 0) + 2)
      func bordered(_ x: Int, _ y: Int, step: Int) -> Bool {
        for distance in 1...reach {
          let yy = y + step * distance
          if yy < 0 || yy >= h { break }
          let c = raster[yy * w + x]
          if c.luminance < floor { break }
          if c.distance(paper) <= tolerance { return true }
        }
        return false
      }
      // A dark outline can have pale paper on both sides (overlapping
      // balloons or a similarly colored panel). Reject it by tracing
      // the enclosed interior, and require substantial mask overlap.
      func enclosed(_ x: Int, _ y: Int) -> Bool {
        hits.contains { j in
          candidates[j].owns(x, y)
        }
      }
      var ink = 0
      var covered = 0
      var total = 0
      var inside = 0
      for k in stride(from: 0, to: old.mask.count, by: max(1, old.mask.count / 4000))
      where old.mask[k] != 0 {
        let x = Int(b.minX) + k % width
        let y = Int(b.minY) + k / width
        if pale {
          total += 1
          guard enclosed(x, y) else { continue }
          inside += 1
        }
        let value = raster[y * w + x].luminance
        if pale ? value < 128 : (value > 175 && bordered(x, y, step: -1) && bordered(x, y, step: 1))
        {
          ink += 1
          if windows.contains(where: { $0.contains(CGPoint(x: x, y: y)) }) { covered += 1 }
        }
      }
      guard inside * 100 >= total * 60, ink > 0, covered * 100 >= ink * (pale ? 95 : 78) else {
        continue
      }
      keep.formUnion(hits)
      replace.insert(i)
    }
    guard !keep.isEmpty, !pale || replace.count >= 2 else { return page }
    // Search the rest of the page only when multiple verified regions
    // share the fill. Unanchored blocks must also match the letter scale.
    let anchored = keep
    if votes >= 2, replace.count >= 2 {
      let heights = keep.flatMap { candidates[$0].paperLettering?.rows.map(\.height) ?? [] }
        .sorted()
      let reference = heights[heights.count / 2]
      for j in candidates.indices where !keep.contains(j) {
        guard let ink = candidates[j].paperLettering,
          ink.rows.allSatisfy({ $0.height >= reference * 0.5 && $0.height <= reference * 1.9 })
        else { continue }
        keep.insert(j)
      }
    }
    let others = page.detections.indices.filter { !replace.contains($0) }.map {
      page.detections[$0]
    }
    var all = others
    for j in keep.sorted() {
      let d = candidates[j]
      guard let rows = d.paperLettering?.rows else { continue }
      if others.contains(where: { original in
        if rows.contains(where: original.maskBounds.intersects) { return true }
        guard pale else { return false }
        // Connected balloons can overlap at the paper edge without
        // crossing a text row. Never give one pixel to two owners.
        let box = d.maskBounds.intersection(original.maskBounds)
        guard !box.isEmpty else { return false }
        for y in Int(box.minY)..<Int(box.maxY) {
          for x in Int(box.minX)..<Int(box.maxX) {
            if d.owns(x, y) && original.owns(x, y) { return true }
          }
        }
        return false
      }) {
        if anchored.contains(j) { return page }
        continue
      }
      all.append(d)
    }
    let ordered = all.sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }
    let results = ordered.enumerated().map { i, d in
      BubbleDetection(
        id: i + 1, kind: d.kind, confidence: d.confidence, box: d.box, maskBounds: d.maskBounds,
        mask: d.mask, overlay: d.overlay, isFramedCaption: d.isFramedCaption,
        isOverlayCaption: d.isOverlayCaption, paperLettering: d.paperLettering)
    }
    return BubblePageResult(image: page.image, detections: results, timing: page.timing)
  }

  private static func blocks(
    _ q: [Int32], x0: Int, y0: Int, w: Int, h: Int, source: Raster, paper: RGB, framesOnly: Bool
  ) throws -> [BubbleDetection] {
    // 1 = paper, 2 = visited hole, 3 = enclosed ink, 4 = exterior or frame.
    var mask = [UInt8](repeating: 0, count: w * h)
    for v in q {
      let i = Int(v)
      mask[(i / source.width - y0) * w + i % source.width - x0] = 1
    }
    var marks = [CGRect]()
    var frameCorners = [Corner]()
    var queue = [Int]()
    let pale = paper.luminance >= 180
    let threshold = pale ? min(145, paper.luminance - 74) : max(135, paper.luminance + 68)
    for seed in mask.indices where mask[seed] == 0 {
      queue.removeAll(keepingCapacity: true)
      var k = 0
      var l = w
      var t = h
      var r = 0
      var b = 0
      var strokes = 0
      var shadows = 0
      func visit(_ i: Int) {
        if mask[i] == 0 {
          mask[i] = 2
          queue.append(i)
        }
      }
      visit(seed)
      while k < queue.count {
        let i = queue[k]
        let x = i % w
        let y = i / w
        k += 1
        l = min(l, x)
        r = max(r, x)
        t = min(t, y)
        b = max(b, y)
        let value = source[(y + y0) * source.width + x + x0].luminance
        if pale ? value <= threshold : value >= threshold { strokes += 1 }
        if !pale && value < paper.luminance - 28 { shadows += 1 }
        if x > 0 { visit(i - 1) }
        if x + 1 < w { visit(i + 1) }
        if y > 0 { visit(i - w) }
        if y + 1 < h { visit(i + w) }
      }
      guard l > 0, t > 0, r + 1 < w, b + 1 < h else {
        for i in queue { mask[i] = 4 }
        continue
      }
      if pale && strokes > 0 {
        let legs = corners(queue, width: w, l: l, t: t, r: r, b: b) { i in
          source[(i / w + y0) * source.width + x0 + i % w].luminance < 165
        }
        if !legs.isEmpty {
          frameCorners += legs
          for i in queue { mask[i] = 4 }
          continue
        }
      }
      guard strokes > 0,
        strokes * (pale && queue.count > 25 ? 2 : 4) >= queue.count,
        shadows * 12 <= queue.count
      else { continue }
      for i in queue { mask[i] = 3 }
      marks.append(CGRect(x: l, y: t, width: r - l + 1, height: b - t + 1))
    }
    if !frameCorners.isEmpty {
      let frames = try framedBlocks(
        frameCorners, mask: mask, width: w, x0: x0, y0: y0, source: source, paper: paper)
      if !frames.isEmpty { return frames }
    }
    guard !framesOnly else { return [] }
    let sizes = marks.filter { $0.height >= 5 && $0.width >= 2 }.map(\.height).sorted()
    guard !sizes.isEmpty, marks.count <= 600 else { return [] }
    let height = sizes[sizes.count / 2]
    guard height <= CGFloat(h) * 0.75 else { return [] }
    if pale {
      // Ignore isolated illustration details, large holes and outlines.
      guard marks.count >= 2, height <= 0.52 * CGFloat(h),
        marks.allSatisfy({ $0.height < height * 1.7 })
      else { return [] }
    }
    let groups = group(marks, height: height)
    guard !groups.isEmpty, groups.count <= 12 else { return [] }
    if pale {
      // Do not repaint an otherwise good block if a detached glyph or
      // punctuation mark would be left outside its measured lines.
      let rows = groups.flatMap { $0 }
      guard
        marks.allSatisfy({ mark in
          rows.contains { $0.contains(CGPoint(x: mark.midX, y: mark.midY)) }
        })
      else { return [] }
    }
    // Assign paper by distance to actual lines. A connected tail can
    // surround a patch of illustration, which never enters this mask.
    var owners = [Int8](repeating: -1, count: w * h)
    let bounds = groups.map { $0.reduce(CGRect.null) { $0.union($1) } }
    let windows = bounds.map { $0.insetBy(dx: -1.55 * height, dy: -1.15 * height) }
    for i in mask.indices where mask[i] == 1 || mask[i] == 3 {
      let x = CGFloat(i % w) + 0.5
      let y = CGFloat(i / w) + 0.5
      var best = CGFloat.infinity
      for j in groups.indices where windows[j].contains(CGPoint(x: x, y: y)) {
        for row in groups[j] {
          let dx = max(0, abs(x - row.midX) - row.width / 2)
          let dy = max(0, abs(y - row.midY) - row.height / 2)
          let score = dx * dx + dy * dy
          if score < best {
            best = score
            owners[i] = Int8(j)
          }
        }
      }
    }
    var out = [BubbleDetection]()
    for j in groups.indices {
      var l = w
      var t = h
      var r = 0
      var b = 0
      var ink = 0
      var area = 0
      var stable = 0
      for i in owners.indices where owners[i] == Int8(j) {
        let x = i % w
        let y = i / w
        l = min(l, x)
        r = max(r, x)
        t = min(t, y)
        b = max(b, y)
        area += 1
        if mask[i] == 3 {
          ink += 1
        } else if source[(y + y0) * source.width + x + x0].distance(paper) <= (pale ? 36 : 19) {
          stable += 1
        }
      }
      guard area >= 250, ink >= 25, ink * 100 >= area * 4, ink * 100 <= area * 62,
        stable * 100 >= area * 32,
        bounds[j].width >= height * 1.35
      else { continue }
      let width = r - l + 1
      let bh = b - t + 1
      var pixels = [UInt8](repeating: 0, count: width * bh)
      for y in t...b {
        for x in l...r where owners[y * w + x] == Int8(j) { pixels[(y - t) * width + x - l] = 255 }
      }
      let box = CGRect(x: x0 + l, y: y0 + t, width: width, height: bh)
      let rows = groups[j].map { $0.offsetBy(dx: CGFloat(x0), dy: CGFloat(y0)) }
      if pale && area * 100 < width * bh * 55 { continue }
      let kind: BubbleKind = area * 100 >= width * bh * 94 ? .narration : .speech
      let overlay = try BubbleDetectorEngine.makeOverlay(
        pixels, width: width, height: bh, kind: kind)
      let fill = SIMD3<UInt8>(UInt8(paper.r), UInt8(paper.g), UInt8(paper.b))
      out.append(
        BubbleDetection(
          id: 0, kind: kind, confidence: 0, box: box, maskBounds: box, mask: Data(pixels),
          overlay: overlay, isFramedCaption: pale && kind == .narration,
          paperLettering: PaperLettering(rows: rows, paper: fill, lightOnDark: !pale)))
    }
    return out
  }

  // An interrupted frame leaves sparse L-shaped holes in the paper. Two
  // boxes can share a corner, or share a rule with different legs on the
  // two sides. Find each vertical leg independently of the horizontal span.
  private struct Corner {
    let x: Int
    let y: Int
    let down: Bool
    let left: Bool
    let right: Bool
  }

  private static func corners(
    _ hole: [Int], width: Int, l: Int, t: Int, r: Int, b: Int, dark: (Int) -> Bool
  ) -> [Corner] {
    let w = r - l + 1
    let h = b - t + 1
    guard w >= 14, h >= 9, hole.count * 100 <= w * h * 36 else { return [] }
    var rows = [Int](repeating: 0, count: h)
    for i in hole where dark(i) { rows[i / width - t] += 1 }
    guard let peak = rows.indices.max(by: { rows[$0] < rows[$1] }),
      rows[peak] >= 10, rows[peak] * 2 >= w
    else { return [] }
    let y = t + peak
    var result = [Corner]()
    for down in [false, true] {
      let length = down ? b - y : y - t
      guard length >= 7 else { continue }
      var cols = [Int](repeating: 0, count: w)
      for i in hole where (down ? i / width > y + 1 : i / width < y - 1) && dark(i) {
        cols[i % width - l] += 1
      }
      guard let leg = cols.indices.max(by: { cols[$0] < cols[$1] }),
        cols[leg] * 2 >= length
      else { continue }
      result.append(
        Corner(x: l + leg, y: y, down: down, left: leg * 4 >= w, right: (w - leg) * 4 >= w))
    }
    return result
  }

  private static func framedBlocks(
    _ corners: [Corner], mask: [UInt8], width: Int, x0: Int, y0: Int,
    source: Raster, paper: RGB
  ) throws -> [BubbleDetection] {
    guard (4...96).contains(corners.count) else { return [] }
    let tops = corners.filter { $0.down }.sorted { $0.x < $1.x }
    let feet = corners.filter { !$0.down }
    var blocks = [BubbleDetection]()
    for a in tops where a.right {
      // Stop at the next downward leg on the same rule, even when
      // the paper continues through a bridge to another balloon.
      guard let b = tops.first(where: { $0.x > a.x + 5 && abs(a.y - $0.y) <= 3 }),
        b.left, b.x - a.x >= 36
      else { continue }
      let tolerance = max(3, (b.x - a.x) / 30)
      guard
        let c = feet.filter({ $0.right && abs($0.x - a.x) <= tolerance && $0.y > a.y + 18 })
          .min(by: { $0.y < $1.y }),
        let d = feet.first(where: {
          $0.left && abs($0.x - b.x) <= tolerance && abs($0.y - c.y) <= 3
        })
      else { continue }
      let l = max(a.x, c.x) + 2
      let t = max(a.y, b.y) + 3
      let w = min(b.x, d.x) - l
      let h = min(c.y, d.y) - 2 - t
      let box = CGRect(x: x0 + l, y: y0 + t, width: w, height: h)
      guard w >= 30, h >= 16, w * h <= 250_000,
        !blocks.contains(where: { $0.box.intersects(box) })
      else { continue }

      // Project only interior ink. This separates rows of tightly kerned
      // italic capitals even when many letters form a single connected mark.
      var pixels = [UInt8](repeating: 0, count: w * h)
      var rows = [CGRect]()
      var area = 0
      var ink = 0
      var line = CGRect.null
      for y in 0..<h {
        var first = w
        var last = 0
        var count = 0
        for x in 0..<w {
          let i = (t + y) * width + l + x
          guard mask[i] != 4 else { continue }
          pixels[y * w + x] = 255
          area += 1
          let sample = source[(y0 + t + y) * source.width + x0 + l + x]
          if sample.luminance < 120 {
            first = min(first, x)
            last = x
            count += 1
          }
        }
        ink += count
        if count >= max(4, w / 28) {
          line = line.union(
            CGRect(x: x0 + l + first, y: y0 + t + y, width: last - first + 1, height: 1))
        } else if !line.isNull {
          rows.append(line)
          line = .null
        }
      }
      if !line.isNull { rows.append(line) }
      guard area * 10 >= w * h * 9, ink * 100 >= area * 5, ink * 2 < area,
        (2...16).contains(rows.count)
      else { continue }
      let sizes = rows.map(\.height).sorted()
      let height = sizes[sizes.count / 2]
      guard height >= 5, sizes[0] >= height * 0.55, sizes.last! <= height * 1.5,
        rows.allSatisfy({ $0.width > height && abs($0.midX - box.midX) <= box.width * 0.28 }),
        zip(rows, rows.dropFirst()).allSatisfy({ $1.minY - $0.maxY < height })
      else { continue }
      let overlay = try BubbleDetectorEngine.makeOverlay(pixels, width: w, height: h, kind: .speech)
      let fill = SIMD3<UInt8>(UInt8(paper.r), UInt8(paper.g), UInt8(paper.b))
      blocks.append(
        BubbleDetection(
          id: 0, kind: .speech, confidence: 0, box: box, maskBounds: box,
          mask: Data(pixels), overlay: overlay, isFramedCaption: true,
          paperLettering: PaperLettering(rows: rows, paper: fill, lightOnDark: false)))
    }
    return blocks
  }

  private static func group(_ marks: [CGRect], height: CGFloat) -> [[CGRect]] {
    var rows = [CGRect]()
    for box in marks.sorted(by: { $0.minX < $1.minX })
    where box.height >= height * 0.5 && box.height <= height * 1.65 {
      if let i = rows.firstIndex(where: {
        abs($0.midY - box.midY) < height * 0.43 && box.minX - $0.maxX < height * 1.4
      }) {
        rows[i] = rows[i].union(box)
      } else {
        rows.append(box)
      }
    }
    // Keep small detached punctuation with its neighboring word.
    for box in marks.sorted(by: { $0.minX < $1.minX }) where box.height < height * 0.5 {
      if let i = rows.indices.filter({ i in
        abs(rows[i].midY - box.midY) <= height * 0.56
          && rows[i].insetBy(dx: -height * 0.85, dy: -height * 0.12).intersects(box)
      }).min(by: { abs(rows[$0].midY - box.midY) < abs(rows[$1].midY - box.midY) }) {
        rows[i] = rows[i].union(box)
      }
    }
    var groups = [[CGRect]]()
    for row in rows.sorted(by: { ($0.minY, $0.minX) < ($1.minY, $1.minX) }) {
      let matches = groups.indices.filter { i in
        let last = groups[i].last!
        let dy = row.midY - last.midY
        return dy >= height * 0.65 && dy <= height * 1.64
          && abs(last.midX - row.midX) < max(height * 1.65, min(last.width, row.width) * 0.42)
      }
      if let i = matches.min(by: {
        abs(groups[$0].last!.midX - row.midX) < abs(groups[$1].last!.midX - row.midX)
      }) {
        groups[i].append(row)
      } else {
        groups.append([row])
      }
    }
    return groups.filter { group in
      group.count <= 20 && group.contains { $0.width >= height * 1.35 }
    }
  }
}

extension BubbleDetection {
  fileprivate func owns(_ x: Int, _ y: Int) -> Bool {
    guard maskBounds.contains(CGPoint(x: x, y: y)) else { return false }
    let index = (y - Int(maskBounds.minY)) * Int(maskBounds.width) + x - Int(maskBounds.minX)
    return mask.indices.contains(index) && mask[index] != 0
  }
}
