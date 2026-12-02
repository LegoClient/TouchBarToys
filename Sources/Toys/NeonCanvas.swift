import Accelerate
import CoreGraphics

/// An additive light canvas at the bar's real pixel resolution.
///
/// Everything drawn adds light instead of painting over what's there, so
/// curves that cross burn toward white the way neon tubes do. Light that
/// overflows one channel spills into the other two rather than clipping to a
/// flat primary.
///
/// It exists because the Audio Waveform stacks around 30 curves a frame.
/// Stroked through CoreGraphics that cost 7 to 10 ms at 2x. Plotted here as
/// one vertical run per pixel column it is a fraction of that, and per-pixel
/// colour comes for free.
///
/// Rows run top-down: y = 0 is the top of the image.
final class NeonCanvas {
    let w: Int
    let h: Int
    private let r: UnsafeMutablePointer<Float>
    private let g: UnsafeMutablePointer<Float>
    private let b: UnsafeMutablePointer<Float>
    /// Scratch for `resolve`: the spill plane, then one byte plane per channel.
    private let spill: UnsafeMutablePointer<Float>
    private let bytes: UnsafeMutablePointer<UInt8>
    let pixels: PixelBuffer

    init(width: Int, height: Int) {
        w = max(1, width)
        h = max(1, height)
        r = .allocate(capacity: w * h)
        g = .allocate(capacity: w * h)
        b = .allocate(capacity: w * h)
        spill = .allocate(capacity: w * h)
        bytes = .allocate(capacity: w * h * 4)
        // the alpha plane never changes
        (bytes + w * h * 3).initialize(repeating: 255, count: w * h)
        pixels = PixelBuffer(width: w, height: h)
        clear()
    }

    deinit {
        r.deallocate()
        g.deallocate()
        b.deallocate()
        spill.deallocate()
        bytes.deallocate()
    }

    func clear() {
        r.update(repeating: 0, count: w * h)
        g.update(repeating: 0, count: w * h)
        b.update(repeating: 0, count: w * h)
    }

    /// One pixel column of a line running from height `ya` to `yb`, padded by
    /// `half` pixels either side, with partial coverage at the ends.
    @inline(__always)
    func span(_ x: Int, _ ya: Float, _ yb: Float, _ half: Float,
              _ cr: Float, _ cg: Float, _ cb: Float) {
        guard x >= 0, x < w else { return }
        let lo = max(0, min(ya, yb) - half)
        let hi = min(Float(h), max(ya, yb) + half)
        guard hi > lo else { return }
        var i = Int(lo)
        while i < h, Float(i) < hi {
            let cov = min(hi, Float(i + 1)) - max(lo, Float(i))
            let o = i * w + x
            r[o] += cr * cov
            g[o] += cg * cov
            b[o] += cb * cov
            i += 1
        }
    }

    /// A soft halo around a column's run, full inside it and falling off
    /// over `radius` pixels.
    @inline(__always)
    func halo(_ x: Int, _ ya: Float, _ yb: Float, _ radius: Float,
              _ cr: Float, _ cg: Float, _ cb: Float) {
        guard x >= 0, x < w, radius > 0 else { return }
        let lo = min(ya, yb), hi = max(ya, yb)
        let i0 = max(0, Int(lo - radius)), i1 = min(h - 1, Int(hi + radius))
        guard i0 <= i1 else { return }
        for i in i0...i1 {
            let c = Float(i) + 0.5
            let d = c < lo ? lo - c : (c > hi ? c - hi : 0)
            let f = 1 - d / radius
            guard f > 0 else { continue }
            let k = f * f
            let o = i * w + x
            r[o] += cr * k
            g[o] += cg * k
            b[o] += cb * k
        }
    }

    /// A point of light split across the four pixels it straddles.
    @inline(__always)
    func dot(_ x: Float, _ y: Float, _ cr: Float, _ cg: Float, _ cb: Float) {
        let fx = x - 0.5, fy = y - 0.5
        guard fx > -1, fy > -1, fx < Float(w), fy < Float(h) else { return }
        let ix = Int(fx.rounded(.down)), iy = Int(fy.rounded(.down))
        let ax = fx - Float(ix), ay = fy - Float(iy)
        add(ix, iy, (1 - ax) * (1 - ay), cr, cg, cb)
        add(ix + 1, iy, ax * (1 - ay), cr, cg, cb)
        add(ix, iy + 1, (1 - ax) * ay, cr, cg, cb)
        add(ix + 1, iy + 1, ax * ay, cr, cg, cb)
    }

    @inline(__always)
    private func add(_ x: Int, _ y: Int, _ k: Float, _ cr: Float, _ cg: Float, _ cb: Float) {
        guard x >= 0, x < w, y >= 0, y < h else { return }
        let o = y * w + x
        r[o] += cr * k
        g[o] += cg * k
        b[o] += cb * k
    }

    /// Adds a coarser grid of heat, through a 256-step palette, stretched
    /// over the whole canvas.
    func addHeat(_ heat: UnsafePointer<Float>, width fw: Int, height fh: Int,
                 palette: UnsafePointer<(Float, Float, Float)>, gain: Float) {
        let columns = (0..<w).map { min(fw - 1, $0 * fw / w) }
        columns.withUnsafeBufferPointer { col in
            for y in 0..<h {
                let src = heat + min(fh - 1, y * fh / h) * fw
                let row = y * w
                for x in 0..<w {
                    let v = src[col[x]]
                    guard v > 0.004 else { continue }
                    let c = palette[min(255, Int(v * 255))]
                    r[row + x] += c.0 * gain
                    g[row + x] += c.1 * gain
                    b[row + x] += c.2 * gain
                }
            }
        }
    }

    func rect(_ x: Int, _ y: Int, _ rw: Int, _ rh: Int, _ cr: Float, _ cg: Float, _ cb: Float) {
        let x0 = max(0, x), x1 = min(w, x + rw)
        let y0 = max(0, y), y1 = min(h, y + rh)
        guard x0 < x1, y0 < y1 else { return }
        for yy in y0..<y1 {
            for xx in x0..<x1 {
                let o = yy * w + xx
                r[o] += cr
                g[o] += cg
                b[o] += cb
            }
        }
    }

    /// Turns the light into pixels over a background colour.
    ///
    /// Runs over every pixel of the strip each frame, so it goes through
    /// vDSP and vImage: a plain Swift loop took over a millisecond at 2x.
    func resolve(background bg: (Float, Float, Float)) {
        let n = vDSP_Length(w * h)
        var bgR = bg.0, bgG = bg.1, bgB = bg.2
        vDSP_vsadd(r, 1, &bgR, r, 1, n)
        vDSP_vsadd(g, 1, &bgG, g, 1, n)
        vDSP_vsadd(b, 1, &bgB, b, 1, n)

        // half of whatever the brightest channel has over 1 goes to all three
        var minusOne: Float = -1, zero: Float = 0, half: Float = 0.5
        vDSP_vmax(r, 1, g, 1, spill, 1, n)
        vDSP_vmax(spill, 1, b, 1, spill, 1, n)
        vDSP_vsadd(spill, 1, &minusOne, spill, 1, n)
        vDSP_vthres(spill, 1, &zero, spill, 1, n)
        vDSP_vsmul(spill, 1, &half, spill, 1, n)
        vDSP_vadd(r, 1, spill, 1, r, 1, n)
        vDSP_vadd(g, 1, spill, 1, g, 1, n)
        vDSP_vadd(b, 1, spill, 1, b, 1, n)

        // to bytes, clamped to 0...1 on the way
        let count = w * h
        func plane(_ p: UnsafeMutableRawPointer, _ stride: Int) -> vImage_Buffer {
            vImage_Buffer(data: p, height: vImagePixelCount(h), width: vImagePixelCount(w),
                          rowBytes: w * stride)
        }
        let planes: [(UnsafeMutablePointer<Float>, UnsafeMutablePointer<UInt8>)] =
            [(r, bytes), (g, bytes + count), (b, bytes + count * 2)]
        for (src, dst) in planes {
            var from = plane(src, 4), to = plane(dst, 1)
            vImageConvert_PlanarFtoPlanar8(&from, &to, 1, 0, vImage_Flags(kvImageNoFlags))
        }
        // The pixels are 32-bit 0xAARRGGBB stored little-endian, so the bytes
        // in memory run B, G, R, A: hand the planes over in that order.
        var blue = plane(bytes + count * 2, 1), green = plane(bytes + count, 1)
        var red = plane(bytes, 1), alpha = plane(bytes + count * 3, 1)
        var out = plane(pixels.data, 4)
        vImageConvert_Planar8toARGB8888(&blue, &green, &red, &alpha, &out,
                                        vImage_Flags(kvImageNoFlags))
    }
}
