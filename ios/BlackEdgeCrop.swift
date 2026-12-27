import CoreGraphics

// Detect only flat, edge-connected black bands. Work on a small RGB sample so
// reading a large page never requires another full-size working bitmap.
enum BlackEdgeCrop {
    static func trim(_ image: CGImage) -> CGImage {
        let scale = min(1, 768.0 / Double(max(image.width, image.height)))
        let w = Int((Double(image.width) * scale).rounded())
        let h = Int((Double(image.height) * scale).rounded())
        guard min(w,h) >= 48,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return image }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        func depth(start: Int, step: Int, across: Int, length: Int, span: Int) -> Int {
            for line in 0..<(length * 2 / 5) {
                var total = 0
                var nonBlack = 0
                for pixel in 0..<span {
                    let i = (start + line * step + pixel * across) * 4
                    let value = Int(max(bytes[i], bytes[i+1], bytes[i+2]))
                    total += value
                    if value > 16 || bytes[i+3] < 250 { nonBlack += 1 }
                    if nonBlack > span / 500 { break }
                }
                if nonBlack > span / 500 || total > span * 8 {
                    return line >= max(3, length / 100) ? line : 0
                }
            }
            return 0
        }
        let top = depth(start: 0, step: w, across: 1, length: h, span: w)
        let bottom = depth(start: (h-1)*w, step: -w, across: 1, length: h, span: w)
        let left = depth(start: 0, step: 1, across: w, length: w, span: h)
        let right = depth(start: w-1, step: -1, across: w, length: w, span: h)
        guard top+bottom+left+right > 0, top+bottom < h*3/5, left+right < w*3/5 else { return image }
        let x = left * image.width / w, y = top * image.height / h
        let rect = CGRect(x: x, y: y, width: image.width - x - right * image.width / w,
                          height: image.height - y - bottom * image.height / h)
        return image.cropping(to: rect) ?? image
    }
}
