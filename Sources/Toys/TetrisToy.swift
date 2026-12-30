import CoreGraphics
import Foundation

final class TetrisToy: PixelToy {
    override var title: String { "Tetris (AI)" }
    override var emoji: String { "🧩" }
    override var pixelHeight: Int { 30 }

    private typealias Cell = (x: Int, y: Int)

    private static let shapes: [[Cell]] = [
        [(0, 0), (1, 0), (2, 0), (3, 0)],
        [(0, 0), (1, 0), (0, 1), (1, 1)],
        [(0, 0), (1, 0), (2, 0), (1, 1)],
        [(1, 0), (2, 0), (0, 1), (1, 1)],
        [(0, 0), (1, 0), (1, 1), (2, 1)],
        [(0, 1), (1, 1), (2, 1), (0, 0)],
        [(0, 1), (1, 1), (2, 1), (2, 0)],
    ]

    private static let palette: [UInt32] = [
        rgb(0, 224, 224), rgb(240, 200, 40), rgb(170, 80, 245),
        rgb(80, 220, 90), rgb(240, 70, 70), rgb(70, 120, 255),
        rgb(255, 140, 50),
    ]
    private static let cellColors: [(base: UInt32, light: UInt32, dark: UInt32)] =
        palette.map { (base: $0, light: shade($0, 1.35), dark: shade($0, 0.55)) }
    private static let fallingColors: [(base: UInt32, light: UInt32, dark: UInt32)] =
        palette.map { (base: $0, light: shade($0, 1.5), dark: shade($0, 0.5)) }
    private static let ghostColors: [(base: UInt32, dark: UInt32)] =
        palette.map { (base: shade($0, 0.35), dark: shade($0, 0.18)) }

    private struct Active {
        enum State { case staging, dropping }
        var piece: Int
        var orientation: Int
        var targetOrientation: Int
        var row: Int
        var targetRow: Int
        var landingCol: Int
        var x: Double
        var velocity: Double
        var accel: Double
        var state: State
        var stepTimer: Double
        var stalled: Int
    }

    private var cols = 0
    private var rows = 0
    private var board: [UInt8] = []
    private var orientations: [[[Cell]]] = []
    private var active: [Active] = []
    private var clearing = false
    private var clearMask: [Bool] = []
    private var clearTimer = 0.0
    private var gameOver = false
    private var gameOverTimer = 0.0
    private var rng = RNG(seed: UInt64.random(in: UInt64.min...UInt64.max))

    private let stagingWidth = 6
    private let flightTime: Double = 2.4
    private let releaseVelocity: Double = 18
    private let stagingInterval: Double = 0.13

    private var orientationHeights: [[Int]] = []

    override func resized(to buf: PixelBuffer) {
        cols = max(1, buf.width / 2)
        rows = max(1, buf.height / 2)
        orientations = Self.shapes.map(Self.rotations(of:))
        orientationHeights = orientations.map { $0.map(Self.height) }
        reset()
    }

    override func update(dt: Double, size: CGSize) {
        _ = buffer(for: size)
        guard cols > 0, rows > 0 else { return }

        if gameOver {
            gameOverTimer -= dt
            if gameOverTimer <= 0 { reset() }
            return
        }

        if clearing {
            clearTimer -= dt
            if clearTimer <= 0 {
                collapse()
                clearing = false
            }
        }

        var locked: [Int] = []
        for i in active.indices {
            if active[i].state == .staging {
                var a = active[i]
                position(&a, dt: dt)
                active[i] = a
                if gameOver { active = []; return }
            } else {
                active[i].velocity += active[i].accel * dt
                active[i].x += active[i].velocity * dt
                if Int(active[i].x) + 1 >= active[i].landingCol { locked.append(i) }
            }
        }
        let locking = locked.sorted(by: >).map { active.remove(at: $0) }
        lockAll(locking)

        if !clearing, active.allSatisfy({ $0.state != .staging }),
            active.allSatisfy({ Int($0.x) >= stagingWidth }) {
            spawn()
        }
    }

    override func renderPixels(into buf: PixelBuffer) {
        buf.clear(rgb(9, 9, 15))
        if gameOver {
            drawBoard(into: buf, flash: true)
            return
        }
        for a in active { drawGhost(into: buf, piece: a) }
        drawBoard(into: buf, flash: clearing)
        for a in active { drawFalling(into: buf, piece: a) }
    }

    private func reset() {
        guard cols > 0, rows > 0 else { return }
        board = [UInt8](repeating: 0, count: cols * rows)
        active = []
        clearMask = [Bool](repeating: false, count: cols)
        clearing = false
        gameOver = false
        spawn()
    }

    private func spawn() {
        let piece = rng.int(7)
        let row = max(0, rows / 2 - Self.height(orientations[piece][0]) / 2)
        let effective = reservedBoard()
        guard let best = choosePlacement(piece: piece, in: effective) else {
            gameOver = true
            gameOverTimer = 0.8
            active = []
            return
        }

        active.append(Active(piece: piece, orientation: 0,
                             targetOrientation: best.orientation,
                             row: row, targetRow: best.row,
                             landingCol: best.col, x: 0, velocity: 0, accel: 0,
                             state: .staging, stepTimer: 0, stalled: 0))
    }

    private func position(_ a: inout Active, dt: Double) {
        a.stepTimer += dt
        guard a.stepTimer >= stagingInterval else { return }
        a.stepTimer = 0

        var moved = false
        if a.row != a.targetRow {
            let next = a.row + (a.targetRow > a.row ? 1 : -1)
            if next >= 0, next + orientationHeights[a.piece][a.orientation] <= rows,
               !collides(in: board, piece: a.piece, orientation: a.orientation, col: 0, row: next) {
                a.row = next
                moved = true
            }
        }

        if a.orientation != a.targetOrientation {
            let count = orientations[a.piece].count
            let forward = (a.targetOrientation - a.orientation + count) % count
            let backward = (a.orientation - a.targetOrientation + count) % count
            let next = forward <= backward ? (a.orientation + 1) % count : (a.orientation + count - 1) % count
            var nextRow = a.row
            let nextHeight = orientationHeights[a.piece][next]
            if nextRow + nextHeight > rows { nextRow = rows - nextHeight }
            if nextRow >= 0, !collides(in: board, piece: a.piece, orientation: next, col: 0, row: nextRow) {
                a.orientation = next
                a.row = nextRow
                moved = true
            }
        }

        if moved { a.stalled = 0 } else if a.row != a.targetRow || a.orientation != a.targetOrientation {
            a.stalled += 1
            if a.stalled >= 3 { a.targetRow = a.row; a.targetOrientation = a.orientation }
        }

        a.landingCol = landing(in: reservedBoard(), piece: a.piece,
                               orientation: a.orientation, row: a.row)
        guard a.row == a.targetRow, a.orientation == a.targetOrientation else { return }
        guard !collides(in: board, piece: a.piece, orientation: a.orientation, col: 0, row: a.row) else {
            gameOver = true
            gameOverTimer = 0.8
            return
        }
        a.accel = min(500, max(30, 2 * (Double(a.landingCol) - releaseVelocity * flightTime) / (flightTime * flightTime)))
        a.state = .dropping
        a.velocity = releaseVelocity
    }

    private func lockAll(_ locking: [Active]) {
        for a in locking {
            for c in orientations[a.piece][a.orientation] {
                let index = (a.row + c.y) * cols + a.landingCol + c.x
                if board[index] == 0 { board[index] = UInt8(a.piece + 1) }
            }
        }
        let full = Self.fullColumns(board, cols: cols, rows: rows)
        guard !full.isEmpty else { return }
        if !clearing {
            clearTimer = 0.4
            clearing = true
        }
        for col in full { clearMask[col] = true }
    }

    private func collapse() {
        let keptCount = clearMask.filter { !$0 }.count
        var next = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            var write = cols - keptCount
            for col in 0..<cols where !clearMask[col] {
                next[r * cols + write] = board[r * cols + col]
                write += 1
            }
        }
        board = next
        recomputeLandings()
        clearMask = [Bool](repeating: false, count: cols)
    }

    private func recomputeLandings() {
        var reserved = board
        let dropping = active.indices.filter { active[$0].state == .dropping }
            .sorted { active[$0].x > active[$1].x }
        for i in dropping {
            let a = active[i]
            active[i].landingCol = landingFrom(in: reserved, piece: a.piece,
                                               orientation: a.orientation, row: a.row,
                                               start: Int(a.x))
            for c in orientations[a.piece][a.orientation] {
                reserved[(a.row + c.y) * cols + active[i].landingCol + c.x] = UInt8(a.piece + 1)
            }
        }
        for i in active.indices where active[i].state == .staging {
            let a = active[i]
            active[i].landingCol = landingFrom(in: reserved, piece: a.piece,
                                               orientation: a.targetOrientation, row: a.targetRow,
                                               start: 0)
        }
    }

    private func reservedBoard() -> [UInt8] {
        var b = board
        for a in active where a.state == .dropping {
            for c in orientations[a.piece][a.orientation] {
                b[(a.row + c.y) * cols + a.landingCol + c.x] = UInt8(a.piece + 1)
            }
        }
        return b
    }

    private func choosePlacement(piece: Int, in effective: [UInt8]) -> (orientation: Int, row: Int, col: Int)? {
        var surfaces = [Int](repeating: cols, count: rows)
        var rowHoles = [Int](repeating: 0, count: rows)
        var columnFilled = [Int](repeating: 0, count: cols)
        for r in 0..<rows {
            var seen = false
            for col in 0..<cols {
                if effective[r * cols + col] != 0 {
                    if surfaces[r] == cols { surfaces[r] = col }
                    seen = true
                    columnFilled[col] += 1
                } else if seen { rowHoles[r] += 1 }
            }
        }
        let baseHoles = rowHoles.reduce(0, +)
        var baseColumnScore = 0.0
        var baseCleared = 0
        for filled in columnFilled {
            baseColumnScore += 0.2 * Double(filled * filled)
            if filled == rows { baseCleared += 1 }
        }

        var best: (orientation: Int, row: Int, col: Int, score: Double)?
        for (oi, cells) in orientations[piece].enumerated() {
            for y in 0...(rows - orientationHeights[piece][oi]) {
                guard !collides(in: effective, piece: piece, orientation: oi, col: 0, row: y) else { continue }
                let col = landing(in: effective, piece: piece, orientation: oi, row: y)
                var trialSurfaces = surfaces
                var holes = baseHoles
                var index = 0
                while index < cells.count {
                    let cellRow = y + cells[index].y
                    var end = index + 1
                    while end < cells.count, cells[end].y == cells[index].y { end += 1 }
                    holes -= rowHoles[cellRow]
                    var surface = cols
                    var seen = false
                    var holesInRow = 0
                    for c in 0..<cols {
                        var occupied = effective[cellRow * cols + c] != 0
                        if !occupied {
                            for k in index..<end where col + cells[k].x == c { occupied = true; break }
                        }
                        if occupied {
                            if surface == cols { surface = c }
                            seen = true
                        } else if seen { holesInRow += 1 }
                    }
                    trialSurfaces[cellRow] = surface
                    holes += holesInRow
                    index = end
                }
                var aggregate = 0
                var bumpiness = 0
                var maxExtent = 0
                var previous: Int?
                for surface in trialSurfaces {
                    if surface < cols {
                        aggregate += cols - 1 - surface
                        maxExtent = max(maxExtent, cols - 1 - surface)
                    }
                    if let previous { bumpiness += abs(surface - previous) }
                    previous = surface
                }
                var columnScore = baseColumnScore
                var cleared = baseCleared
                var touched: [Int] = []
                for cell in cells {
                    let c = col + cell.x
                    if touched.contains(c) { continue }
                    touched.append(c)
                    let filled = columnFilled[c] + cells.filter { col + $0.x == c }.count
                    columnScore += 0.2 * Double(filled * filled - columnFilled[c] * columnFilled[c])
                    if filled == rows { cleared += 1 }
                }
                let score = Double(cleared) * 12 + Double(cleared * cleared) * 4 + columnScore
                    - 0.35 * Double(aggregate) - 0.5 * Double(bumpiness)
                    - 4.0 * Double(holes) - 0.2 * Double(maxExtent)
                guard let current = best else { best = (oi, y, col, score); continue }
                if score > current.score + 1e-9 ||
                    (abs(score - current.score) <= 1e-9 && rng.d() < 0.5) {
                    best = (oi, y, col, score)
                }
            }
        }
        return best.map { ($0.orientation, $0.row, $0.col) }
    }

    private func landing(in b: [UInt8], piece: Int, orientation: Int, row: Int) -> Int {
        landingFrom(in: b, piece: piece, orientation: orientation, row: row, start: 0)
    }

    private func landingFrom(in b: [UInt8], piece: Int, orientation: Int, row: Int, start: Int) -> Int {
        let col0 = max(0, start)
        guard !collides(in: b, piece: piece, orientation: orientation, col: col0, row: row) else { return col0 }
        var col = col0
        while col + 1 < cols, !collides(in: b, piece: piece, orientation: orientation, col: col + 1, row: row) {
            col += 1
        }
        return col
    }

    private func collides(in b: [UInt8], piece: Int, orientation: Int, col: Int, row: Int) -> Bool {
        for c in orientations[piece][orientation] {
            let x = col + c.x, y = row + c.y
            if x < 0 || x >= cols || y < 0 || y >= rows || b[y * cols + x] != 0 { return true }
        }
        return false
    }

    private static func rotations(of shape: [Cell]) -> [[Cell]] {
        var result: [[Cell]] = []
        var cells = shape
        for _ in 0..<4 {
            let minX = cells.map(\.x).min() ?? 0
            let minY = cells.map(\.y).min() ?? 0
            let normalized = cells.map { (x: $0.x - minX, y: $0.y - minY) }
                .sorted { $0.y != $1.y ? $0.y < $1.y : $0.x < $1.x }
            if !result.contains(where: { $0.count == normalized.count &&
                zip($0, normalized).allSatisfy { $0.0.x == $0.1.x && $0.0.y == $0.1.y } }) {
                result.append(normalized)
            }
            cells = cells.map { (-$0.y, $0.x) }
        }
        return result.sorted { $0.first?.y ?? 0 != $1.first?.y ?? 0
            ? ($0.first?.y ?? 0) < ($1.first?.y ?? 0)
            : ($0.first?.x ?? 0) < ($1.first?.x ?? 0) }
    }

    private static func height(_ cells: [Cell]) -> Int {
        (cells.map(\.y).max() ?? 0) + 1
    }

    private static func fullColumns(_ b: [UInt8], cols: Int, rows: Int) -> [Int] {
        (0..<cols).filter { col in
            (0..<rows).allSatisfy { b[$0 * cols + col] != 0 }
        }
    }

    private func drawBoard(into buf: PixelBuffer, flash: Bool) {
        let white = flash && Int((gameOver ? gameOverTimer : clearTimer) * 18) % 2 == 0
        for r in 0..<rows {
            for col in 0..<cols {
                let value = board[r * cols + col]
                guard value != 0 else { continue }
                let colors = Self.cellColors[Int(value) - 1]
                if flash, gameOver || clearMask[col] {
                    drawCell(into: buf, col: col, row: r,
                             base: white ? rgb(255, 255, 255) : Self.shade(colors.base, 1.4),
                             light: white ? rgb(255, 255, 255) : Self.shade(colors.base, 1.8),
                             dark: white ? rgb(200, 200, 200) : Self.shade(colors.base, 0.6))
                } else {
                    drawCell(into: buf, col: col, row: r,
                             base: colors.base, light: colors.light, dark: colors.dark)
                }
            }
        }
    }

    private func drawGhost(into buf: PixelBuffer, piece a: Active) {
        let colors = Self.ghostColors[a.piece]
        for c in orientations[a.piece][a.orientation] {
            let x = (a.landingCol + c.x) * 2
            let y = (a.row + c.y) * 2
            buf.px(x, y + 1, rgb(150, 150, 165))
            buf.px(x + 1, y + 1, colors.base)
            buf.px(x, y, colors.base)
            buf.px(x + 1, y, colors.dark)
        }
    }

    private func drawFalling(into buf: PixelBuffer, piece a: Active) {
        let col = a.state == .staging ? 0 : Int(a.x)
        let colors = Self.fallingColors[a.piece]
        for c in orientations[a.piece][a.orientation] {
            drawCell(into: buf, col: col + c.x, row: a.row + c.y,
                     base: colors.base, light: colors.light, dark: colors.dark)
        }
    }

    private func drawCell(into buf: PixelBuffer, col: Int, row: Int,
                          base: UInt32, light: UInt32, dark: UInt32) {
        let x = col * 2, y = row * 2
        buf.px(x, y + 1, light)
        buf.px(x + 1, y + 1, base)
        buf.px(x, y, base)
        buf.px(x + 1, y, dark)
    }

    private static func shade(_ c: UInt32, _ factor: Double) -> UInt32 {
        func clamp(_ v: Int) -> Int { max(0, min(255, v)) }
        let r = clamp(Int(Double((c >> 16) & 255) * factor))
        let g = clamp(Int(Double((c >> 8) & 255) * factor))
        let b = clamp(Int(Double(c & 255) * factor))
        return rgb(r, g, b)
    }
}
