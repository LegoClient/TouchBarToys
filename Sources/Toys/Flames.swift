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

    /// Heat to light for sparks, which burn hotter and cleaner than the
    /// flames: white at the top, through yellow and orange to a deep red.
    /// The Doom palette tops out in an olive yellow that reads as dirty on
    /// a single bright point.
    static let sparks: [(Float, Float, Float)] = {
        let stops: [(Float, Float, Float, Float)] = [
            (0.00, 0.20, 0.02, 0.00), (0.25, 0.75, 0.13, 0.02), (0.50, 1.00, 0.42, 0.06),
            (0.72, 1.00, 0.70, 0.22), (0.88, 1.00, 0.88, 0.55), (1.00, 1.00, 0.98, 0.88),
        ]
        return (0..<256).map { i in
            let h = Float(i) / 255
            let k = min(stops.count - 2, stops.lastIndex { $0.0 <= h } ?? 0)
            let a = stops[k], b = stops[k + 1]
            let u = (h - a.0) / (b.0 - a.0)
            return (a.1 + (b.1 - a.1) * u, a.2 + (b.2 - a.2) * u, a.3 + (b.3 - a.3) * u)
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
}

extension PixelBuffer {
    /// Adds light at a point, split over the four pixels it straddles. Each
    /// channel saturates at full rather than wrapping. For sparks and lines
    /// laid over a finished frame.
    @inline(__always)
    func addLight(_ x: Float, _ y: Float, _ r: Float, _ g: Float, _ b: Float) {
        let fx = x - 0.5, fy = y - 0.5
        guard fx > -1, fy > -1, fx < Float(width), fy < Float(height) else { return }
        let ix = Int(fx.rounded(.down)), iy = Int(fy.rounded(.down))
        let ax = fx - Float(ix), ay = fy - Float(iy)
        addLight(ix, iy, (1 - ax) * (1 - ay), r, g, b)
        addLight(ix + 1, iy, ax * (1 - ay), r, g, b)
        addLight(ix, iy + 1, (1 - ax) * ay, r, g, b)
        addLight(ix + 1, iy + 1, ax * ay, r, g, b)
    }

    /// One pixel column of a line from height `ya` to `yb`, padded by `half`
    /// pixels either side, added as light the same way.
    @inline(__always)
    func addSpan(_ x: Int, _ ya: Float, _ yb: Float, _ half: Float,
                 _ r: Float, _ g: Float, _ b: Float) {
        guard x >= 0, x < width else { return }
        let lo = max(0, min(ya, yb) - half), hi = min(Float(height), max(ya, yb) + half)
        guard hi > lo else { return }
        var i = Int(lo)
        while i < height, Float(i) < hi {
            addLight(x, i, min(hi, Float(i + 1)) - max(lo, Float(i)), r, g, b)
            i += 1
        }
    }

    /// A soft glow round a column's run, full inside it and fading out over
    /// `radius` pixels.
    @inline(__always)
    func addHalo(_ x: Int, _ ya: Float, _ yb: Float, _ radius: Float,
                 _ r: Float, _ g: Float, _ b: Float) {
        guard x >= 0, x < width, radius > 0 else { return }
        let lo = min(ya, yb), hi = max(ya, yb)
        let i0 = max(0, Int(lo - radius)), i1 = min(height - 1, Int(hi + radius))
        guard i0 <= i1 else { return }
        for i in i0...i1 {
            let c = Float(i) + 0.5
            let f = 1 - (c < lo ? lo - c : (c > hi ? c - hi : 0)) / radius
            if f > 0 { addLight(x, i, f * f, r, g, b) }
        }
    }

    @inline(__always)
    private func addLight(_ x: Int, _ y: Int, _ k: Float, _ r: Float, _ g: Float, _ b: Float) {
        guard x >= 0, x < width, y >= 0, y < height, k > 0 else { return }
        let o = y * width + x
        let p = data[o]
        @inline(__always) func ch(_ v: UInt32, _ add: Float) -> UInt32 {
            let q = Float(v) + add * k * 255
            return q >= 255 ? 255 : UInt32(q)
        }
        data[o] = 0xFF00_0000 | ch((p >> 16) & 255, r) << 16 | ch((p >> 8) & 255, g) << 8
            | ch(p & 255, b)
    }
}
