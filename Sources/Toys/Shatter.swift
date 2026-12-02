import Foundation

/// The bar breaking like a screen hit too hard.
///
/// Breaking it maps every pixel to a shard: wavy cracks radiate from the
/// impact, rings cross them, and each piece in between is its own shard. The
/// shards slip out of line, then fall away one at a time with splinters flying
/// off, showing whatever is painted into `behind`.
///
/// Works on finished frames in device pixels, rows top-down.
final class Shatter {
    static let duration = 1.7

    let w: Int
    let h: Int
    /// Painted by the owner each frame; shows through the gaps.
    let behind: PixelBuffer
    private(set) var age = 0.0
    var finished: Bool { age >= Shatter.duration }

    /// Shard id per pixel; `crack` for the cracks themselves.
    private let map: UnsafeMutablePointer<UInt8>
    /// The frame being broken up, copied aside so shards can be moved.
    private let held: UnsafeMutablePointer<UInt32>
    private static let crack: UInt8 = 255
    private let impactX: Float, impactY: Float, scale: Float

    private struct Shard { var jx, jy, fallAt, vx, vy: Float }
    private var shards: [Shard] = []
    private struct Splinter { var x, y, vx, vy, life: Float }
    private var splinters: [Splinter] = []

    init(width: Int, height: Int, impactX ix: Float, impactY iy: Float, scale s: Float) {
        w = max(1, width)
        h = max(1, height)
        impactX = ix
        impactY = iy
        scale = max(1, s)
        map = .allocate(capacity: w * h)
        held = .allocate(capacity: w * h)
        behind = PixelBuffer(width: w, height: h)
        crackPane()
        for _ in 0..<Int.random(in: 60...90) {
            let a = Float.random(in: 0..<(2 * .pi)), speed = Float.random(in: 40...260) * scale
            splinters.append(Splinter(x: impactX, y: impactY, vx: cos(a) * speed,
                                      vy: sin(a) * speed - 60 * scale,
                                      life: Float.random(in: 0.4...1.1)))
        }
    }

    deinit {
        map.deallocate()
        held.deallocate()
    }

    func advance(dt: Double) {
        age += dt
        let f = Float(dt), gravity = 700 * scale
        for i in splinters.indices {
            splinters[i].vy += gravity * f
            splinters[i].x += splinters[i].vx * f
            splinters[i].y += splinters[i].vy * f
            splinters[i].life -= f
        }
        splinters.removeAll {
            $0.life <= 0 || $0.y > Float(h) + 4 || $0.x < -4 || $0.x > Float(w) + 4
        }
    }

    // MARK: - Breaking

    private func crackPane() {
        let tau = 2 * Float.pi
        let n = Int.random(in: 9...14)
        let turn = Float.random(in: 0..<tau)
        // radial crack angles relative to `turn`, the first pinned at zero
        let bounds: [Float] = (0..<n).map { i in
            i == 0 ? 0 : (Float(i) + Float.random(in: -0.3...0.3)) * tau / Float(n)
        }
        // four rings per sector, each further out than the last
        let rings: [[Float]] = (0..<n).map { _ in
            var r = Float.random(in: 5...10) * scale, out: [Float] = []
            for _ in 0..<4 {
                out.append(r)
                r *= Float.random(in: 1.9...2.7)
            }
            return out
        }
        let half = 0.55 * scale

        for y in 0..<h {
            for x in 0..<w {
                let dx = Float(x) + 0.5 - impactX, dy = Float(y) + 0.5 - impactY
                let d = (dx * dx + dy * dy).squareRoot()
                let o = y * w + x
                if d < 1.5 * scale { map[o] = Shatter.crack; continue }
                var a = atan2(dy, dx)
                // Cracks kink a pixel or two either side of straight. The
                // jitter is a distance, not an angle: as an angle it grew with
                // the distance and turned the long cracks into sine waves.
                let jitter = 1.2 * sin(d * 0.11 / scale + a * 5) + 0.6 * sin(d * 0.37 / scale + a * 11)
                a += jitter * scale / d
                var rel = a - turn
                rel -= (rel / tau).rounded(.down) * tau
                var k = 0
                for i in 1..<n where bounds[i] <= rel { k = i }
                let next = k + 1 < n ? bounds[k + 1] : tau
                if min(rel - bounds[k], next - rel) * d < half { map[o] = Shatter.crack; continue }
                var ring = 0, onRing = false
                for r in rings[k] {
                    if abs(d - r) < half * 0.9 { onRing = true }
                    if r < d { ring += 1 }
                }
                map[o] = onRing ? Shatter.crack : UInt8(k * 5 + ring)
            }
        }

        // how each shard moves: knocked outward a little, then dropped
        shards = (0..<(n * 5)).map { id in
            let k = id / 5, ring = id % 5
            let next = k + 1 < n ? bounds[k + 1] : tau
            let mid = turn + (bounds[k] + next) / 2
            let push = Float.random(in: 0.6...2.4) * scale / Float(1 + ring)
            return Shard(jx: cos(mid) * push + Float.random(in: -0.8...0.8) * scale,
                         jy: sin(mid) * push + Float.random(in: -0.8...0.8) * scale,
                         fallAt: Float.random(in: 0.22...0.95),
                         vx: cos(mid) * Float.random(in: 15...90) * scale,
                         vy: Float.random(in: -35...5) * scale)
        }
    }

    // MARK: - Drawing

    @inline(__always)
    private static func brighten(_ c: UInt32, _ r: Float, _ g: Float, _ b: Float) -> UInt32 {
        @inline(__always) func ch(_ v: UInt32, _ add: Float) -> UInt32 {
            let q = Float(v) + add * 255
            return q >= 255 ? 255 : (q > 0 ? UInt32(q) : 0)
        }
        return 0xFF00_0000 | ch((c >> 16) & 255, r) << 16 | ch((c >> 8) & 255, g) << 8
            | ch(c & 255, b)
    }

    /// Break `frame` up: copy it aside, put `behind` in its place, then lay
    /// each shard back at its current offset, with cracks, the flash of the
    /// impact and the splinters on top.
    func apply(to frame: PixelBuffer) {
        guard frame.width == w, frame.height == h else { return }
        let n = w * h, out = frame.data
        held.update(from: out, count: n)
        out.update(from: behind.data, count: n)

        let a = Float(age), gravity = 520 * scale
        let settle = min(1, a / 0.05)
        var ox = [Int](repeating: 0, count: shards.count)
        var oy = [Int](repeating: 0, count: shards.count)
        for (i, s) in shards.enumerated() {
            var x = s.jx * settle, y = s.jy * settle
            if a > s.fallAt {
                let t = a - s.fallAt
                x += s.vx * t
                y += s.vy * t + 0.5 * gravity * t * t
            }
            ox[i] = Int(x.rounded())
            oy[i] = Int(y.rounded())
        }
        let crack = Int(Shatter.crack)
        ox.withUnsafeBufferPointer { ox in
            oy.withUnsafeBufferPointer { oy in
                for y in 0..<h {
                    for x in 0..<w {
                        let id = Int(map[y * w + x])
                        if id == crack { continue }
                        let ty = y + oy[id], tx = x + ox[id]
                        guard ty >= 0, ty < h, tx >= 0, tx < w else { continue }
                        out[ty * w + tx] = held[y * w + x]
                    }
                }
            }
        }

        // cracks catch the light, then fade as the pieces start to go
        let glow = a < 0.25 ? 1 : max(0, 1 - (a - 0.25) / 0.55)
        if glow > 0 {
            let crackID = Shatter.crack
            for o in 0..<n where map[o] == crackID {
                out[o] = Self.brighten(out[o], 0.75 * glow, 0.85 * glow, glow)
            }
        }

        // the flash of the hit
        if a < 0.1 {
            let k = 1 - a / 0.1, radius = 45 * scale
            let x0 = max(0, Int(impactX - radius)), x1 = min(w - 1, Int(impactX + radius))
            let y0 = max(0, Int(impactY - radius)), y1 = min(h - 1, Int(impactY + radius))
            if x0 <= x1, y0 <= y1 {
                for y in y0...y1 {
                    for x in x0...x1 {
                        let dx = Float(x) - impactX, dy = Float(y) - impactY
                        let f = max(0, 1 - (dx * dx + dy * dy).squareRoot() / radius)
                        guard f > 0 else { continue }
                        let v = f * f * k
                        out[y * w + x] = Self.brighten(out[y * w + x], v, v, v)
                    }
                }
            }
        }

        // splinters, glinting as they turn
        let size = max(1, Int(scale.rounded()))
        for s in splinters {
            let glint = min(1, s.life * 2) * Float.random(in: 0.4...1)
            let x = Int(s.x), y = Int(s.y)
            for yy in y..<(y + size) where yy >= 0 && yy < h {
                for xx in x..<(x + size) where xx >= 0 && xx < w {
                    out[yy * w + xx] = Self.brighten(out[yy * w + xx], 0.8 * glint, 0.9 * glint, glint)
                }
            }
        }
    }
}
