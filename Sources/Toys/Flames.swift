import Foundation

/// A heat field that burns upward the way the Doom fire does: every tick each
/// cell's heat moves up a row, loses a small random step and lands up to two
/// columns to one side, which is what gathers it into leaning tongues. Sources
/// are lit each frame and nothing else feeds it, so it goes out by itself once
/// they stop.
///
/// Rows run top-down, like `NeonCanvas`.
final class Flames {
    let w: Int
    let h: Int
    private var heat: [Float]
    private var seed = UInt64.random(in: 1...UInt64.max)
    /// The hottest cell after the last step. Zero means the fire is out.
    private(set) var hottest: Float = 0

    /// Heat to light, from the Doom fire's own 37-step palette stretched to
    /// 256: mostly oranges and yellows, which is what makes it read as flame.
    static let palette: [(Float, Float, Float)] = {
        let doom: [UInt32] = [
            0x000000, 0x1F0707, 0x2F0F07, 0x470F07, 0x571707, 0x671F07, 0x771F07, 0x8F2707,
            0x9F2F07, 0xAF3F07, 0xBF4707, 0xC74707, 0xDF4F07, 0xDF5707, 0xDF5707, 0xD75F07,
            0xD75F07, 0xD7670F, 0xCF6F0F, 0xCF770F, 0xCF7F0F, 0xCF8717, 0xC78717, 0xC78F17,
            0xC7971F, 0xBF9F1F, 0xBF9F1F, 0xBFA727, 0xBFA727, 0xBFAF2F, 0xB7AF2F, 0xB7B72F,
            0xB7B737, 0xCFCF6F, 0xDFDF9F, 0xEFEFC7, 0xFFFFFF,
        ]
        func channels(_ c: UInt32) -> (Float, Float, Float) {
            (Float((c >> 16) & 255) / 255, Float((c >> 8) & 255) / 255, Float(c & 255) / 255)
        }
        return (0..<256).map { i in
            let f = Float(i) / 255 * Float(doom.count - 1)
            let k = min(doom.count - 2, Int(f)), u = f - Float(k)
            let a = channels(doom[k]), b = channels(doom[k + 1])
            return (a.0 + (b.0 - a.0) * u, a.1 + (b.1 - a.1) * u, a.2 + (b.2 - a.2) * u)
        }
    }()

    init(width: Int, height: Int) {
        w = max(1, width)
        h = max(2, height)
        heat = [Float](repeating: 0, count: w * h)
    }

    /// A random number in 0..<1, from a xorshift: the fire wants one per cell
    /// per tick, which is too many for the system generator.
    @inline(__always)
    func unit() -> Float {
        seed ^= seed << 13
        seed ^= seed >> 7
        seed ^= seed << 17
        return Float(seed >> 40) / Float(1 << 24)
    }

    /// Raise a cell to at least `v`.
    func ignite(_ x: Int, _ y: Int, _ v: Float) {
        guard x >= 0, x < w, y >= 0, y < h else { return }
        let o = y * w + x
        if v > heat[o] { heat[o] = min(1, v) }
    }

    /// One tick. Climbing a row costs 0 to 3 steps of `cooling`, at random.
    func step(cooling: Float) {
        var top: Float = 0
        var s = seed
        heat.withUnsafeMutableBufferPointer { p in
            // Column by column, top row down, as the original does: each cell
            // is read before the cell under it writes over it.
            for x in 0..<w {
                for y in 1..<h {
                    let src = y * w + x
                    let v = p[src]
                    if v <= 0 {
                        p[src - w] = 0
                        continue
                    }
                    s ^= s << 13
                    s ^= s >> 7
                    s ^= s << 17
                    let r = Int(s & 3)
                    // lands one column right to two left: the drift is wind
                    let to = min(w - 1, max(0, x - r + 1))
                    let out = max(0, v - Float(r) * cooling)
                    p[(y - 1) * w + to] = out
                    top = max(top, out)
                }
            }
            // The Doom fire has a couple of hundred rows to gather into
            // tongues; on a strip this short it stays a spray of single
            // hot cells. Running each row through a small blur pulls them
            // together into something that reads as flame.
            for y in 0..<(h - 1) {
                let row = p.baseAddress! + y * w
                var left = row[0]
                for x in 0..<w {
                    let v = row[x], right = x + 1 < w ? row[x + 1] : v
                    row[x] = 0.5 * v + 0.25 * (left + right)
                    left = v
                }
            }
            // the source row burns down unless something lights it again
            let last = (h - 1) * w
            for x in 0..<w {
                p[last + x] *= 0.35
                top = max(top, p[last + x])
            }
            if top < 0.004 {
                p.update(repeating: 0)
                top = 0
            }
        }
        seed = s
        hottest = top
    }

    func withHeat<R>(_ body: (UnsafePointer<Float>) -> R) -> R {
        heat.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    /// The palette as finished opaque pixels over a near-black background,
    /// for painting the fire straight into a frame.
    private static let opaque: [UInt32] = palette.map { c in
        func byte(_ v: Float) -> UInt32 { UInt32(min(255, max(0, (0.02 + v) * 255))) }
        return 0xFF00_0000 | byte(c.0) << 16 | byte(c.1) << 8 | byte(c.2)
    }

    /// Opaque fire stretched over a pixel buffer: what shows through where
    /// the glass has fallen away.
    func paint(into out: UnsafeMutablePointer<UInt32>, width cw: Int, height ch: Int) {
        // which heat column each pixel column reads, worked out once rather
        // than with a division per pixel
        let columns = (0..<cw).map { min(w - 1, $0 * w / cw) }
        heat.withUnsafeBufferPointer { p in
            Flames.opaque.withUnsafeBufferPointer { pal in
                columns.withUnsafeBufferPointer { col in
                    for y in 0..<ch {
                        let row = min(h - 1, y * h / ch) * w
                        let dst = out + y * cw
                        for x in 0..<cw {
                            dst[x] = pal[min(255, Int(p[row + col[x]] * 255))]
                        }
                    }
                }
            }
        }
    }
}
