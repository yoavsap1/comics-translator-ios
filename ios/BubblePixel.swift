import CoreGraphics

/// Keep the original 8-bit samples compact in per-pixel arrays. Widen for
/// color distances, histogram indices, and gradient calculations.
struct BubblePixel: Equatable, Sendable {
    private let red: UInt8
    private let green: UInt8
    private let blue: UInt8

    var r: Int { Int(red) }
    var g: Int { Int(green) }
    var b: Int { Int(blue) }
    var values: [Int] { [r, g, b] }
    var vector: SIMD3<Double> { SIMD3(Double(red), Double(green), Double(blue)) }
    var luminance: Double { 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b) }
    var saturation: Int { max(r, g, b) - min(r, g, b) }
    var bin: Int { (r >> 4) * 256 + (g >> 4) * 16 + (b >> 4) }

    init(r: Int, g: Int, b: Int) {
        red = UInt8(clamping: r)
        green = UInt8(clamping: g)
        blue = UInt8(clamping: b)
    }

    init(_ v: SIMD3<Double>) {
        func channel(_ x: Double) -> Int { Int(max(0, min(255, x)).rounded()) }
        self.init(r: channel(v.x), g: channel(v.y), b: channel(v.z))
    }

    init(bin: Int) {
        self.init(r: (bin / 256) * 16 + 8, g: ((bin / 16) % 16) * 16 + 8, b: (bin % 16) * 16 + 8)
    }

    func distance(_ other: Self) -> Int {
        max(abs(r - other.r), abs(g - other.g), abs(b - other.b))
    }

    func color(in space: CGColorSpace) -> CGColor {
        CGColor(colorSpace: space, components: [CGFloat(r) / 255, CGFloat(g) / 255, CGFloat(b) / 255, 1])!
    }
}
