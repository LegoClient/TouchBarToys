import Foundation

/// Ways to damage a finished frame, the vocabulary of a video signal falling
/// apart. They work on the 32-bit pixels in place, clamp every coordinate, and
/// are cheap enough to stack several a frame.
extension PixelBuffer {

    /// Slide rows `y ..< y + h` sideways by `dx`, wrapping round.
    func tear(rows y: Int, height h: Int, by dx: Int) {
        let y0 = max(0, y), y1 = min(height, y + h)
        let shift = ((dx % width) + width) % width
        guard y0 < y1, shift != 0 else { return }
        let row = UnsafeMutablePointer<UInt32>.allocate(capacity: width)
        defer { row.deallocate() }
        for r in y0..<y1 {
            let p = data + r * width
            row.update(from: p, count: width)
            (p + shift).update(from: row, count: width - shift)
            p.update(from: row + (width - shift), count: shift)
        }
    }

    /// Copy a block from somewhere else in the frame, like a decoder pulling
    /// the wrong macroblock out of its reference picture.
    func mosh(x: Int, y: Int, w: Int, h: Int, fromX sx: Int, fromY sy: Int) {
        guard w > 0, h > 0 else { return }
        for r in 0..<h {
            let ty = y + r, fy = sy + r
            guard ty >= 0, ty < height, fy >= 0, fy < height else { continue }
            for c in 0..<w {
                let tx = x + c, fx = sx + c
                guard tx >= 0, tx < width, fx >= 0, fx < width else { continue }
                data[ty * width + tx] = data[fy * width + fx]
            }
        }
    }

    /// Repeat one pixel along a row: the smear left when a stream loses its
    /// place and keeps painting the last value it had.
    func smear(row y: Int, from x: Int, length: Int) {
        guard y >= 0, y < height, x >= 0, x < width, length > 0 else { return }
        let c = data[y * width + x]
        let end = min(width, x + length)
        (data + y * width + x).update(repeating: c, count: end - x)
    }

    func invert(x: Int, y: Int, w: Int, h: Int) {
        let x0 = max(0, x), x1 = min(width, x + w)
        let y0 = max(0, y), y1 = min(height, y + h)
        guard x0 < x1, y0 < y1 else { return }
        for r in y0..<y1 {
            for c in x0..<x1 { data[r * width + c] ^= 0x00FF_FFFF }
        }
    }

    /// Scatter grey static over rows `y ..< y + h`.
    func snow(count: Int, rows y: Int = 0, height h: Int = .max) {
        let y0 = max(0, y), y1 = min(height, y + min(h, height))
        guard count > 0, y0 < y1 else { return }
        let base = y0 * width, span = (y1 - y0) * width
        // A tiny xorshift: thousands of picks a frame through the system
        // generator showed up in the profile.
        var s = UInt64.random(in: 1...UInt64.max)
        for _ in 0..<count {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            let v = UInt32(truncatingIfNeeded: s >> 40) & 0xFF
            data[base + Int(s % UInt64(span))] = 0xFF00_0000 | v << 16 | v << 8 | v
        }
    }

    /// Rotate the picture vertically by `k` rows with a dark bar at the seam,
    /// like a television losing vertical hold.
    func roll(by k: Int) {
        let shift = ((k % height) + height) % height
        guard shift != 0 else { return }
        let n = width * height
        let copy = UnsafeMutablePointer<UInt32>.allocate(capacity: n)
        defer { copy.deallocate() }
        copy.update(from: data, count: n)
        (data + shift * width).update(from: copy, count: n - shift * width)
        data.update(from: copy + (n - shift * width), count: shift * width)
        fill(0, shift - 1, width, 2, 0xFF08_0808)
    }

    /// Pull red one way and blue the other, across the whole frame.
    func desync(by s: Int) {
        guard s != 0 else { return }
        let row = UnsafeMutablePointer<UInt32>.allocate(capacity: width)
        defer { row.deallocate() }
        let last = width - 1
        for r in 0..<height {
            let p = data + r * width
            row.update(from: p, count: width)
            for x in 0..<width {
                let red = row[min(last, max(0, x + s))] & 0x00FF_0000
                let blue = row[min(last, max(0, x - s))] & 0x0000_00FF
                p[x] = 0xFF00_0000 | red | (row[x] & 0x0000_FF00) | blue
            }
        }
    }

    /// Throw away the low bits of every channel, for banded, crushed colour.
    func crush(_ mask: UInt32) {
        for i in 0..<(width * height) { data[i] &= mask | 0xFF00_0000 }
    }
}
