import CoreGraphics
import Foundation

/// A wave packet driven by whatever is playing, with the source app's icon at
/// the left. Loud: rainbow layers with a mirrored twin, ghost trails, an RGB
/// split and a shake on every beat, sparks thrown off the peaks, shockwaves,
/// and glitch blocks. Tapping or dragging on the bar drops a beat by hand.
///
/// When the audio peaks it starts to break: the bar shakes, rows tear, colour
/// channels drift apart, the picture stutters, rolls and fills with static, and
/// error words flash up. The wave's own line holds through all of it. It
/// catches fire: the line runs white-hot, throws sparks off its crests and
/// lets embers up off it, and they arc, bounce and cool to red over a bed of
/// coals. The hardest hits break it like glass, and as the shards fall away
/// the wave is still there behind them. It pulls itself together as the peak
/// passes.
///
/// The amplitude is real audio off the system tap. The oscillation it rides on
/// is drawn, because a peak envelope has no sign to it: this is a wave packet
/// shape modulated by the live level, not a sample-accurate trace.
///
/// With nothing playing, everything decays and stops, leaving a still line.
final class AudioWaveToy: Toy {
    let title = "Audio Waveform"
    let emoji = "🎵"

    private let audio = AudioSource.shared
    private let now = NowPlaying.shared
    private var playing = false
    private var t = 0.0
    private var smoothed = [Double](repeating: 0, count: 220)
    private var idle = 0.0
    /// True when the tap is delivering silence, which means audio-capture
    /// permission hasn't been granted. The packet is then driven by a
    /// synthetic envelope so the scene still works.
    private var synthetic = false
    private var sinceRealAudio = 99.0
    /// Forces the drawn envelope, for checking the look without a player.
    private let forceSynthetic =
        ProcessInfo.processInfo.environment["TBT_FORCE_SYNTH_WAVE"] != nil

    // MARK: Motion state

    /// The wave's own clock. Runs faster when it's loud, lurches on a beat,
    /// and stops when nothing plays, which is what makes the idle line still.
    private var phase = 0.0
    /// Smoothed loudness, 0...1.
    private var energy = 0.0
    /// 1 on a beat, decaying. Drives the split, the shake and the flash.
    private var kick = 0.0
    private var hue = 0.0
    private var fastLevel = 0.0
    private var slowLevel = 0.0
    private var sinceBeat = 9.0
    private var beats = 0
    private var shake = CGPoint.zero
    /// How hard the audio is peaking, 0...1. Past about a third the picture
    /// starts to come apart; near the top it is barely holding together.
    private var drive = 0.0
    /// The loudest recent level, decaying, so peaking is judged against the
    /// track itself and a quiet one can still push the scene over.
    private var peakHold = 0.6
    /// Frames left to hold the current picture, for a stuttering freeze.
    private var stutter = 0
    /// Time since the whole frame last inverted. Rate-limited: a full-bar
    /// flash several times a second is harsh, and a photosensitivity risk.
    private var sinceInvert = 9.0
    /// How much is on fire, 0...1. Follows the drive up fast and lets go
    /// slowly, so the flames outlast the peak that lit them.
    private var fire = 0.0
    private var flames: Flames?
    private var shatter: Shatter?
    /// Where the next break lands, as fractions of the wave area, top-down.
    /// The pane is built at draw time, when the pixel size is known.
    private var pendingShatter: (x: Double, y: Double)?
    private var sinceShatter = 9.0
    private var word: (text: String, x: Double, size: Double, boxed: Bool, frames: Int)?
    private static let words = ["CLIP", "PEAK", "OVERLOAD", "ERR", "NO SIGNAL", "0 dB",
                                "SYNC LOST", "!!", "DISTORTION", "BUFFER UNDERRUN"]

    private struct Spark { var x, y, vx, vy, life, maxLife: Double }
    /// A spark off the fire, born hot and cooling as it flies: white, then
    /// yellow, orange and a dull red before it goes out. Rising ones are
    /// embers carried up on the heat. The rest are thrown, arc over and fall
    /// back, and skitter along the bottom of the bar when they land.
    private struct Ember { var x, y, vx, vy, heat, cooling: Double; var rising: Bool }
    private struct Shock { var x, age, strength, hue: Double }
    /// A band of the curve knocked up or down for a few frames, or dropped
    /// out to a flat line.
    private struct Glitch { var x0, x1, dy, life: Double; var mute = false }
    private struct Block { var x, y, w, h, life, maxLife, hue: Double; var white: Bool }

    private var sparks: [Spark] = []
    private var embers: [Ember] = []
    private var shocks: [Shock] = []
    private var glitches: [Glitch] = []
    private var blocks: [Block] = []
    /// Beat bursts wait here until the curve exists to throw them from.
    private var pendingBurst = 0.0

    /// The current curve and the last few, oldest first, in points off the
    /// midline. Worked out in `update` so sparks can leave from real peaks.
    private var displacement: [CGFloat] = []
    private var trails: [[CGFloat]] = []
    private var area = CGRect.zero

    private let layers = 14
    private let mirrorLayers = 7
    private let trailLength = 4
    private let maxSparks = 240
    private let maxEmbers = 420

    // MARK: - Update

    private func layout(_ size: CGSize) -> (icon: CGRect, area: CGRect) {
        let iconSide = max(1, size.height - 8)
        let icon = CGRect(x: 5, y: 4, width: iconSide, height: iconSide)
        let area = CGRect(x: icon.maxX + 8, y: 0,
                          width: size.width - icon.maxX - 14, height: size.height)
        return (icon, area)
    }

    func update(dt: Double, size: CGSize) {
        t += dt
        // Spotify holds its output stream open while paused. When it tells us
        // it isn't playing, don't let it claim to be the source.
        let spotify = now.snapshot().state
        audio.excludedBundleIDs = (spotify == .paused || spotify == .stopped)
            ? ["com.spotify.client"] : []
        audio.tick(dt: dt)
        let live = audio.envelope
        for i in 0..<min(smoothed.count, live.count) {
            let target = Double(live[i])
            // rises fast, falls slowly, so the shape doesn't flicker
            let rate = target > smoothed[i] ? 16.0 : 5.0
            smoothed[i] += (target - smoothed[i]) * min(1, rate * dt)
        }
        // `isRunningOutput` only means a process holds an audio stream open. It
        // stays true after playback stops and for apps merely keeping a session,
        // which is why Spotify and Chrome kept the scene moving with nothing
        // playing. Without capture permission there is no way to tell an open
        // stream from actual sound, so only trust signals that really know:
        // measured audio, or a player that reports its own transport state.
        now.tick(dt: dt)
        if audio.level > 0.0008 { sinceRealAudio = 0 } else { sinceRealAudio += dt }
        let haveRealAudio = sinceRealAudio < 4
        let playerSaysPlaying = now.snapshot().state == .playing

        playing = haveRealAudio || playerSaysPlaying || forceSynthetic
        synthetic = forceSynthetic || (!haveRealAudio && playerSaysPlaying)
        idle = playing ? 0 : min(1, idle + dt * 1.2)
        let calm = 1 - idle

        area = layout(size).area
        detectBeats(dt: dt)

        // how loud things are right now, with a floor so it never fully dies
        // while playing, and damped all the way to zero when idle
        let measured = max(0.06, Double(audio.level))
        let invented = (0.80 + 0.14 * sin(t * 0.83) + 0.06 * sin(t * 2.1 + 1.3))
            * (0.82 + 0.35 * kick) * (1 + 0.25 * drive)
        let loudness = (synthetic ? invented : measured) * calm

        energy += (min(1, loudness * 2.2) - energy) * min(1, dt * 8)
        if energy < 0.001 { energy = 0 }
        phase += dt * (0.7 + 1.6 * energy + 3.6 * kick) * calm
        hue = (hue + dt * (0.03 + 0.11 * energy) * calm).truncatingRemainder(dividingBy: 1)

        kick *= exp(-dt * 5.5)
        if kick < 0.01 { kick = 0 }
        let jolt = 2.6 * kick + 7 * drive
        shake = jolt > 0.1
            ? CGPoint(x: Double.random(in: -1...1) * jolt,
                      y: Double.random(in: -1...1) * (1.3 * kick + 3.5 * drive))
            : .zero
        // and now and then a real lurch
        if drive > 0.6, chance(dt * 3) { shake.x *= 2.5 }

        guard area.width > 60 else {
            displacement = []; trails = []; sparks = []; embers = []; shocks = []
            glitches = []; blocks = []
            return
        }
        freakOut(dt: dt)
        computeCurve(loudness: loudness)
        trails.append(displacement)
        if trails.count > trailLength { trails.removeFirst(trails.count - trailLength) }
        throwSparks(dt: dt)
        age(dt: dt)
    }

    /// A beat is the short-term level jumping well clear of the long-term one.
    /// The synthetic envelope has no transients, so it gets a steady 126 BPM.
    private func detectBeats(dt: Double) {
        sinceBeat += dt
        let instant = Double(audio.envelope.suffix(4).max() ?? 0)
        fastLevel += (instant - fastLevel) * min(1, dt * 25)
        slowLevel += (instant - slowLevel) * min(1, dt * 1.8)
        peakHold = max(0.02, fastLevel, peakHold * exp(-dt * 0.15))
        measureDrive(dt: dt, instant: instant)
        guard playing else { return }
        if synthetic {
            if sinceBeat >= 60.0 / 126 {
                beat(strength: beats % 4 == 0 ? 1 : 0.6, at: nil)
            }
        } else if sinceBeat > 0.22, fastLevel > slowLevel * 1.35 + 0.015 {
            let jump = (fastLevel - slowLevel) / (slowLevel + 0.05)
            beat(strength: min(1, 0.35 + jump * 0.8), at: nil)
        }
    }

    /// Peaking means close to the loudest the track has been lately and
    /// jumping clear of its own average, or simply near digital full scale.
    private func measureDrive(dt: Double, instant: Double) {
        func ramp(_ v: Double, _ a: Double, _ b: Double) -> Double {
            min(1, max(0, (v - a) / (b - a)))
        }
        var target = 0.0
        if playing {
            if synthetic {
                // The drawn envelope has no dynamics, so fake a song: every
                // nine and a half seconds, a stretch of about two where it's
                // pinned.
                let section = (t / 9.5).truncatingRemainder(dividingBy: 1)
                // Each beat smashes it, and it half recovers in between.
                target = section > 0.74 ? 0.4 + 0.6 * kick : 0.12 * kick
            } else {
                let relative = ramp(fastLevel / peakHold, 0.85, 1)
                    * ramp(fastLevel / max(0.01, slowLevel), 1.1, 1.6)
                target = max(relative, ramp(instant, 0.88, 0.99))
            }
        }
        // slams in, lets go over about half a second
        drive += (target - drive) * min(1, dt * (target > drive ? 14 : 2.2))
        if target == 0, drive < 0.005 { drive = 0 }
    }

    /// Everything that only happens while the audio is peaking, scaled by it.
    private func freakOut(dt: Double) {
        sinceInvert += dt
        burn(dt: dt)
        sinceShatter += dt
        shatter?.advance(dt: dt)
        if shatter?.finished == true { shatter = nil }
        // a freeze would hide the pieces falling
        if shatter != nil || pendingShatter != nil { stutter = 0 }
        if stutter > 0 {
            stutter -= 1
        } else if drive > 0.5, chance(dt * 3.5 * drive) {
            // hold the picture for a few frames, then jump
            stutter = Int.random(in: 2...5)
        }
        if var w = word {
            w.frames -= 1
            word = w.frames > 0 ? w : nil
        } else if drive > 0.55, chance(dt * 2 * drive) {
            word = (Self.words.randomElement()!, Double.random(in: 0.04...0.8),
                    Double.random(in: 8...13), Bool.random(), Int.random(in: 2...5))
        }
        guard drive > 0.15 else { return }
        // the curve tears into pieces, some knocked aside and some dropped out
        if chance(dt * 30 * drive), glitches.count < 30 {
            let x0 = Double.random(in: 0...0.95)
            glitches.append(Glitch(x0: x0, x1: x0 + Double.random(in: 0.01...(0.06 + 0.1 * drive)),
                                   dy: Double.random(in: 4...14) * (Bool.random() ? 1 : -1),
                                   life: Double.random(in: 0.03...0.1), mute: chance(0.3)))
        }
        if chance(dt * 8 * drive) { addBlock() }
        if drive > 0.6, chance(dt * 4 * drive) {
            hue = (hue + Double.random(in: 0.2...0.5)).truncatingRemainder(dividingBy: 1)
        }
    }

    private func chance(_ p: Double) -> Bool { Double.random(in: 0..<1) < p }

    private func burn(dt: Double) {
        let target = drive > 0.3 ? drive : 0
        fire += (target - fire) * min(1, dt * (target > fire ? 6 : 0.9))
        if target == 0, fire < 0.01 { fire = 0 }
        let n = displacement.count - 1
        guard fire > 0.15, area.width > 60, n > 2 else { return }
        // embers lifting off the burning wave, mostly where it swings widest
        let expected = dt * 70 * fire
        var count = Int(expected)
        if chance(expected - Double(count)) { count += 1 }
        for _ in 0..<count {
            let a = Int.random(in: 0...n), b = Int.random(in: 0...n)
            let i = abs(displacement[a]) >= abs(displacement[b]) ? a : b
            addEmber(Ember(x: Double(area.minX + area.width * CGFloat(i) / CGFloat(n)),
                           y: Double(displacement[i]) + Double.random(in: -1...1),
                           vx: Double.random(in: -15...15), vy: Double.random(in: 15...60),
                           heat: Double.random(in: 0.55...0.9),
                           cooling: Double.random(in: 0.5...1.1), rising: true))
        }
    }

    private func addEmber(_ e: Ember) {
        if embers.count < maxEmbers { embers.append(e) }
    }

    /// Throws `count` sparks from a point, in points off the midline.
    /// `up` biases them upward (1), downward (-1) or neither (0).
    private func shower(x: Double, y: Double, count: Int, speed: ClosedRange<Double>,
                        up: Double) {
        for _ in 0..<count {
            let a = Double.random(in: 0..<(2 * .pi))
            let v = Double.random(in: speed)
            addEmber(Ember(x: x, y: y, vx: cos(a) * v * 1.4,
                           vy: (sin(a) * 0.6 + up * 0.6) * v,
                           heat: Double.random(in: 0.88...1), cooling: Double.random(in: 0.8...1.7),
                           rising: false))
        }
    }

    private func smash(atX x: Double, y: Double) {
        pendingShatter = (x, y)
        sinceShatter = 0
        beat(strength: 1, at: x)
        fire = max(fire, 0.9)
        // the hit throws a fan of sparks out of the glass
        shower(x: Double(area.minX) + x * Double(area.width), y: (0.5 - y) * Double(area.height),
               count: 70, speed: 60...300, up: 0.3)
    }

    /// `at` is a fraction along the wave, or nil to pick somewhere central.
    private func beat(strength: Double, at: Double?) {
        sinceBeat = 0
        beats += 1
        kick = max(kick, strength)
        hue = (hue + 0.06 + 0.12 * strength).truncatingRemainder(dividingBy: 1)
        pendingBurst = max(pendingBurst, strength)
        // A full-strength hit while it's already peaking goes through the
        // glass. `smash` beats too, but has reset the clock by then.
        if strength >= 0.9, drive > 0.45, playing, sinceShatter > 6,
           shatter == nil, pendingShatter == nil {
            smash(atX: at ?? Double.random(in: 0.15...0.85), y: Double.random(in: 0.25...0.75))
        }
        shocks.append(Shock(x: at ?? Double.random(in: 0.3...0.7), age: 0,
                            strength: strength, hue: hue + Double.random(in: 0...0.3)))
        if shocks.count > 6 { shocks.removeFirst() }
        guard strength > 0.5 else { return }
        for _ in 0..<Int.random(in: 2...4) {
            let x0 = Double.random(in: 0.05...0.85)
            glitches.append(Glitch(x0: x0, x1: x0 + Double.random(in: 0.02...0.11),
                                   dy: Double.random(in: 3...9) * (Bool.random() ? 1 : -1),
                                   life: Double.random(in: 0.06...0.14)))
        }
        for _ in 0..<Int.random(in: 5...10) { addBlock() }
    }

    private func addBlock() {
        guard area.width > 60 else { return }
        let life = Double.random(in: 0.06...0.16)
        blocks.append(Block(x: area.minX + Double.random(in: 0...area.width - 8),
                            y: area.midY + Double.random(in: -13...11),
                            w: Double.random(in: 6...54), h: Double.random(in: 1...3),
                            life: life, maxLife: life,
                            hue: hue + Double.random(in: -0.15...0.45),
                            white: Double.random(in: 0...1) < 0.35))
        if blocks.count > 40 { blocks.removeFirst() }
    }

    private func computeCurve(loudness: Double) {
        // a sample per point; the canvas interpolates to pixels
        let steps = max(60, min(1400, Int(area.width)))
        // floored: the soft limit below divides by it
        let maxAmp = max(1, Double(area.height / 2 - 1))
        let amplitude = maxAmp * min(1, loudness * 2.2) * (1 + 0.25 * kick)
        let peak = max(0.05, smoothed.max() ?? 0)

        // the main packet breathes wider when loud, and two smaller ones orbit it
        let sigma = 0.2 + 0.09 * energy
        let orbitA = 0.5 + 0.33 * sin(phase * 0.37)
        let orbitB = 0.5 - 0.31 * sin(phase * 0.29 + 1.7)
        let highFreq = 90 + 40 * kick
        let fizz = 0.18 * (kick + 0.25 * energy)
        let ripple = sinceBeat * 1.1

        if displacement.count != steps + 1 {
            displacement = [CGFloat](repeating: 0, count: steps + 1)
            trails = []
        }
        for i in 0...steps {
            let x = Double(i) / Double(steps)
            func bump(_ c: Double, _ s: Double) -> Double { exp(-pow((x - c) / s, 2) / 2) }
            let window = min(1.1, bump(0.5, sigma)
                             + 0.7 * bump(orbitA, 0.05) + 0.7 * bump(orbitB, 0.06))

            // The level shapes the packet along its length. Live audio runs
            // newest at the centre and older outward, so sound radiates.
            let fromCentre = abs(x - 0.5) * 2
            var localLevel: Double
            if synthetic {
                localLevel = 0.62 + 0.25 * abs(sin(phase * 1.6 + x * 6.2))
                           + 0.13 * abs(sin(phase * 3.1 + x * 13.7))
            } else {
                let idx = Int((1 - fromCentre) * Double(smoothed.count - 1))
                localLevel = 0.35 + 0.85 * smoothed[max(0, min(smoothed.count - 1, idx))] / peak
            }
            // a ring that runs out from the centre after each beat
            localLevel += 0.4 * kick * exp(-pow((fromCentre / 2 - ripple) / 0.04, 2))

            // the oscillation the packet rides on, normalised so the components
            // reach the full swing rather than averaging each other away
            var raw = sin(x * 52.0 - phase * 4.6) * 0.5
                    + sin(x * 23.3 + phase * 2.8) * 0.3
                    + sin(x * highFreq - phase * 8.3) * 0.2
            raw += sin(x * 170 - phase * 17) * fizz
            // soft saturation: a hard clamp gave the peaks flat tops, and too
            // much of it turns the wave into square plateaus
            let carrier = tanh(raw * 1.5)
            // then round off anything that would run off the bar
            let v = carrier * window * localLevel * amplitude
            var d = maxAmp * tanh(v / maxAmp)
            if drive > 0 {
                // Pushed into hard clipping: the peaks go flat against the
                // edges of the bar, and the line starts to fray.
                let hard = min(maxAmp * 1.08, max(-maxAmp * 1.08, v * (1 + 1.6 * drive)))
                d += (hard - d) * drive
                d += Double.random(in: -1...1) * 2.2 * drive * drive * window
            }
            for g in glitches where x >= g.x0 && x <= g.x1 {
                if g.mute { d = 0 } else { d += g.dy }
            }
            displacement[i] = CGFloat(d)
        }
    }

    private func throwSparks(dt: Double) {
        let n = displacement.count - 1
        guard n > 2 else { return }
        let threshold = (area.height / 2 - 1) * 0.5
        var peaks: [(i: Int, d: CGFloat)] = []
        for i in 1..<n {
            let d = displacement[i]
            if abs(d) > threshold,
               (d - displacement[i - 1]) * (displacement[i + 1] - d) <= 0 {
                peaks.append((i, d))
            }
        }
        func spawn(_ p: (i: Int, d: CGFloat), punch: Double) {
            guard sparks.count < maxSparks else { return }
            let side = p.d > 0 ? 1.0 : -1.0
            let life = Double.random(in: 0.25...0.7)
            sparks.append(Spark(
                x: Double(area.minX + area.width * CGFloat(p.i) / CGFloat(n)),
                y: Double(p.d),
                vx: Double.random(in: 60...170) * (Bool.random() ? 1 : -1) * punch,
                vy: side * Double.random(in: 5...35) * punch,
                life: life, maxLife: life))
        }
        let rate = 1.5 + 9 * energy
        for p in peaks where Double.random(in: 0...1) < dt * rate { spawn(p, punch: 1) }
        func crest(_ p: (i: Int, d: CGFloat)) -> Double {
            Double(area.minX + area.width * CGFloat(p.i) / CGFloat(n))
        }
        // a burning wave throws sparks off its crests, like a grinder
        if fire > 0.35 {
            for p in peaks where chance(dt * 16 * fire) {
                shower(x: crest(p), y: Double(p.d), count: Int.random(in: 1...3),
                       speed: 40...170, up: p.d > 0 ? 1 : -1)
            }
        }
        if pendingBurst > 0 {
            let biggest = peaks.sorted { abs($0.d) > abs($1.d) }.prefix(6)
            for p in biggest {
                for _ in 0..<Int(2 + 4 * pendingBurst) { spawn(p, punch: 1 + pendingBurst) }
                if fire > 0.3 {
                    shower(x: crest(p), y: Double(p.d), count: Int(4 + 10 * fire),
                           speed: 60...240, up: p.d > 0 ? 0.8 : -0.8)
                }
            }
            pendingBurst = 0
        }
        if energy > 0.5, Double.random(in: 0...1) < dt * 6 * (energy - 0.4) { addBlock() }
    }

    private func age(dt: Double) {
        let drag = exp(-dt * 2.2), vDrag = exp(-dt * 1.5)
        for i in sparks.indices {
            sparks[i].x += sparks[i].vx * dt
            sparks[i].y += sparks[i].vy * dt
            sparks[i].vx *= drag
            // pulled back toward the midline, so they arc instead of leaving
            sparks[i].vy = (sparks[i].vy - sparks[i].y * 55 * dt) * vDrag
            sparks[i].life -= dt
        }
        let lo = Double(area.minX) - 10, hi = Double(area.maxX) + 10
        let top = Double(area.height) / 2 + 2
        sparks.removeAll { $0.life <= 0 || $0.x < lo || $0.x > hi || $0.y > top }
        ageEmbers(dt: dt, lo: lo, hi: hi)
        for i in shocks.indices { shocks[i].age += dt }
        shocks.removeAll { $0.age > 0.55 }
        for i in glitches.indices { glitches[i].life -= dt }
        glitches.removeAll { $0.life <= 0 }
        for i in blocks.indices { blocks[i].life -= dt }
        blocks.removeAll { $0.life <= 0 }
    }

    private func ageEmbers(dt: Double, lo: Double, hi: Double) {
        let floor = -Double(area.height) / 2, ceiling = Double(area.height) / 2
        let riseDrag = exp(-dt * 1.2), airDrag = exp(-dt * 0.5)
        var born: [Ember] = []
        for i in embers.indices {
            var e = embers[i]
            if e.rising {
                // the heat carries it up, fluttering
                e.vy += 40 * dt
                e.vx = (e.vx + Double.random(in: -90...90) * dt) * riseDrag
            } else {
                e.vy -= 260 * dt
                e.vx *= airDrag
                // now and then a hot one bursts into a few smaller ones
                if e.heat > 0.6, chance(dt * 1.6) {
                    for _ in 0..<Int.random(in: 2...3) {
                        born.append(Ember(x: e.x, y: e.y,
                                          vx: e.vx * 0.6 + Double.random(in: -70...70),
                                          vy: e.vy * 0.6 + Double.random(in: -40...60),
                                          heat: e.heat * 0.85, cooling: e.cooling * 1.6,
                                          rising: false))
                    }
                    e.heat *= 0.6
                }
            }
            e.x += e.vx * dt
            e.y += e.vy * dt
            if e.y < floor, e.vy < 0 {
                // landed: bounce low and skid
                e.y = floor
                e.vy = -e.vy * 0.35
                e.vx *= 0.7
                e.heat *= 0.85
            }
            e.heat -= e.cooling * dt
            embers[i] = e
        }
        for e in born { addEmber(e) }
        // thrown ones can fly out of the top and come back down
        embers.removeAll {
            $0.heat <= 0.03 || $0.x < lo || $0.x > hi || $0.y > ceiling + ($0.rising ? 2 : 50)
        }
    }

    /// Tapping drops a beat where the finger is. Dragging keeps dropping them.
    func tap(at p: CGPoint, size: CGSize) {
        let a = layout(size).area
        guard a.width > 60, sinceBeat > 0.08 else { return }
        area = a
        let at = Double(max(0, min(1, (p.x - a.minX) / a.width)))
        beat(strength: 1, at: at)
        // so mashing the bar breaks it, music or not
        drive = min(1, drive + 0.25)
        // and once it's that far gone, a tap goes through the glass
        if drive > 0.7, shatter == nil, pendingShatter == nil, sinceShatter > 1.2 {
            smash(atX: at, y: Double(max(0.1, min(0.9, (a.maxY - p.y) / a.height))))
        }
    }

    // MARK: - Draw

    private var canvas: NeonCanvas?
    /// Set while the picture is a still line, so an idle bar reuses the last
    /// frame instead of rendering the same thing 30 times a second.
    private var stillKey: [Double]?
    private var frame: CGImage?
    private var palette = [(Float, Float, Float)](repeating: (0, 0, 0), count: 256)
    /// The wave's height at each pixel column edge, from the last render.
    private var waveLine: [Float] = []

    /// The colour wheel at full saturation, 256 steps.
    private static let wheel: [(Float, Float, Float)] = (0..<256).map { i in
        let c = hsv(Double(i) / 256, 1, 1, 1).components ?? [1, 1, 1, 1]
        return (Float(c[0]), Float(c[1]), Float(c[2]))
    }

    func draw(in ctx: CGContext, size: CGSize) {
        ctx.setFillColor(CGColor(gray: 0.02, alpha: 1))
        ctx.fill(CGRect(origin: .zero, size: size))

        let (iconRect, area) = layout(size)
        drawIcon(ctx, iconRect)
        guard area.width > 60, displacement.count > 1, area == self.area else { return }

        // render at the context's real pixel density, so lines stay crisp
        let m = ctx.userSpaceToDeviceSpaceTransform
        let scale = max(1, min(3, (m.a * m.a + m.b * m.b).squareRoot().rounded()))
        let cw = Int((area.width * scale).rounded()), ch = Int((area.height * scale).rounded())
        guard cw > 8, ch > 4 else { return }
        if canvas?.w != cw || canvas?.h != ch {
            canvas = NeonCanvas(width: cw, height: ch)
            stillKey = nil
        }
        guard let canvas else { return }
        if let at = pendingShatter {
            shatter = Shatter(width: cw, height: ch, impactX: Float(at.x) * Float(cw),
                              impactY: Float(at.y) * Float(ch), scale: Float(scale))
            pendingShatter = nil
        }
        if let pane = shatter, pane.w != cw || pane.h != ch { shatter = nil }

        let key: [Double]? = isStill ? [hue, idle, Double(cw), Double(ch)] : nil
        if stutter > 0, frame != nil {
            // frozen: show the held frame again
        } else if key == nil || key != stillKey || frame == nil {
            render(canvas, area: area, scale: Float(scale))
            if let pane = shatter {
                // The wave carries on behind the glass, undamaged, and shows
                // through as the pieces fall away.
                pane.behind.data.update(from: canvas.pixels.data, count: cw * ch)
                drawLine(pane.behind, scale: Float(scale))
            }
            breakFrame(canvas.pixels, scale: Int(scale))
            drawLine(canvas.pixels, scale: Float(scale))
            shatter?.apply(to: canvas.pixels)
            // over everything, so they fly out in front of the breaking glass
            drawEmbers(canvas.pixels, area: area, scale: Float(scale))
            frame = canvas.pixels.image()
        }
        stillKey = key

        if let frame {
            ctx.saveGState()
            ctx.clip(to: area)
            ctx.interpolationQuality = .none
            // Whole device pixels only. A fractional offset makes CoreGraphics
            // resample the whole strip, which cost more than rendering it.
            let dx = (shake.x * scale).rounded() / scale
            let dy = (shake.y * scale).rounded() / scale
            ctx.draw(frame, in: area.offsetBy(dx: dx, dy: dy))
            ctx.restoreGState()
        }
        if let w = word { drawWord(ctx, w.text, area: area, at: w.x, size: w.size, boxed: w.boxed) }

        // Mention the permission briefly, then get out of the way. The scene
        // is still worth looking at on the synthetic envelope.
        if synthetic, t < 10 {
            Text.draw("SYNTHETIC - ALLOW SYSTEM AUDIO RECORDING FOR LIVE AUDIO", in: ctx,
                      at: CGPoint(x: area.maxX, y: 1.5),
                      size: 5.5, color: CGColor(gray: 0.26, alpha: 1), align: .right)
        }
    }

    private var isStill: Bool {
        kick == 0 && energy == 0 && drive == 0 && stutter == 0 && word == nil
            && sparks.isEmpty && embers.isEmpty && shocks.isEmpty && blocks.isEmpty
            && fire == 0 && (flames?.hottest ?? 0) == 0 && shatter == nil && pendingShatter == nil
            && !displacement.contains { abs($0) > 0.05 }
            && !trails.contains { $0.contains { abs($0) > 0.05 } }
    }

    private func drawIcon(_ ctx: CGContext, _ rect: CGRect) {
        // prefer whoever we actually know is playing over whoever holds a stream
        let icon = (now.snapshot().state == .playing
                    ? audio.icon(forBundleID: "com.spotify.client") : nil)
            ?? (playing ? audio.appIcon : nil)
        guard let icon else {
            ctx.setStrokeColor(CGColor(gray: 0.28, alpha: 1))
            ctx.setLineWidth(1)
            ctx.strokeEllipse(in: rect.insetBy(dx: 3, dy: 3))
            return
        }
        if kick > 0 {
            ctx.setStrokeColor(Self.hsv(hue, 0.9, 1, 0.8 * kick))
            ctx.setLineWidth(1.5)
            let r = rect.insetBy(dx: -1 - 3 * kick, dy: -1 - 3 * kick)
            ctx.strokeEllipse(in: r)
        }
        // kicks with the beat, and shudders when peaking
        let grow = rect.width * 0.14 * kick
        var r = rect.insetBy(dx: -grow / 2, dy: -grow / 2)
        if drive > 0 {
            r = r.offsetBy(dx: Double.random(in: -1...1) * 2.5 * drive,
                           dy: Double.random(in: -1...1) * 2 * drive)
            if chance(drive * 0.3) {
                // a ghost copy, knocked sideways
                ctx.saveGState()
                ctx.setAlpha(0.5)
                ctx.draw(icon, in: r.offsetBy(dx: Double.random(in: 4...10) * drive
                                                  * (Bool.random() ? 1 : -1), dy: 0))
                ctx.restoreGState()
            }
        }
        ctx.draw(icon, in: r)
    }

    private func render(_ c: NeonCanvas, area: CGRect, scale s: Float) {
        c.clear()
        let cw = c.w
        let mid = Float(c.h) / 2
        let n = displacement.count - 1

        // fades toward grey as the scene goes idle
        let sat = Float(0.9 * (1 - 0.8 * idle))
        for i in 0..<256 {
            let w = Self.wheel[i]
            palette[i] = (1 - sat + sat * w.0, 1 - sat + sat * w.1, 1 - sat + sat * w.2)
        }
        let pal = palette
        // the rainbow runs most of the way round the wheel along the bar
        var hueAt = [Int](repeating: 0, count: cw)
        for x in 0..<cw { hueAt[x] = Int((hue + Double(x) / Double(cw) * 0.85) * 256) }
        func wheelIndex(_ h: Double) -> Int { Int((h - h.rounded(.down)) * 256) & 255 }

        // a curve's height in pixels at each column edge
        var base = [Float](repeating: 0, count: cw + 1)
        func sample(_ d: [CGFloat]) {
            let k = Float(n) / Float(cw)
            for x in 0...cw {
                let f = min(Float(n), Float(x) * k)
                let i = min(n - 1, Int(f))
                let fr = f - Float(i)
                base[x] = (Float(d[i]) * (1 - fr) + Float(d[i + 1]) * fr) * s
            }
        }
        func curve(_ k: Float, alpha a: Float, shift: Int, half: Float) {
            for x in 0..<cw {
                let col = pal[(hueAt[x] + shift) & 255]
                c.span(x, mid - base[x] * k, mid - base[x + 1] * k, half,
                       col.0 * a, col.1 * a, col.2 * a)
            }
        }

        // the flat line the packet emerges from
        let line = pal[wheelIndex(hue + 0.4)]
        for x in 0..<cw { c.span(x, mid, mid, 0.5, line.0 * 0.3, line.1 * 0.3, line.2 * 0.3) }

        let moving = !isStill
        if moving {
            // ghost trails of the last few frames, oldest faintest
            let older = trails.dropLast().filter { $0.count == displacement.count }
            for (k, tr) in older.enumerated() {
                let f = Float(k + 1) / Float(max(1, older.count))
                sample(tr)
                curve(1, alpha: 0.10 + 0.25 * f, shift: Int(-0.12 * (1 - f) * 256), half: 0.5)
            }
        }
        sample(displacement)
        waveLine = base
        if moving {
            // a mirrored twin, so the packet opens and closes like a lens
            for layer in 0..<mirrorLayers {
                let f = Float(layer + 1) / Float(mirrorLayers)
                curve(-pow(f, 0.55), alpha: 0.10 + 0.30 * f, shift: Int((0.5 + 0.2 * f) * 256),
                      half: 0.45)
            }
            // nested curves, each a fraction of the full swing, weighted
            // outward so they fan across it instead of bunching at the line
            for layer in 0..<layers {
                let f = Float(layer + 1) / Float(layers)
                curve(pow(f, 0.55), alpha: 0.14 + 0.46 * f, shift: Int(0.25 * f * 256), half: 0.45)
            }
            // a soft glow around the outermost curve
            let a = Float(0.10 + 0.14 * energy)
            for x in 0..<cw {
                let col = pal[(hueAt[x] + 26) & 255]
                c.halo(x, mid - base[x], mid - base[x + 1], 4 * s, col.0 * a, col.1 * a, col.2 * a)
            }
        }

        // The outermost curve again, once per colour channel. Lined up they
        // add to white; on a beat they pull apart into red, green and blue.
        let split = Int((Double(s) * (0.5 + 5.5 * kick + 1.2 * energy + 9 * drive)).rounded())
        let lift = Float(1.6 * kick + 3 * drive) * s
        let core: Float = 0.8, half = 0.5 * s
        for x in 0..<cw {
            let rx = min(cw - 1, x + split), bx = max(0, x - split)
            c.span(x, mid - base[rx] - lift, mid - base[rx + 1] - lift, half, core, 0, 0)
            c.span(x, mid - base[x], mid - base[x + 1], half, 0, core, 0)
            c.span(x, mid - base[bx] + lift, mid - base[bx + 1] + lift, half, 0, 0, core)
        }

        light(c)
        drawShocks(c, mid: mid, scale: s, pal: pal)
        drawSparks(c, area: area, mid: mid, scale: s, pal: pal)
        for bl in blocks {
            let a = Float(0.75 * bl.life / bl.maxLife)
            let col = bl.white ? (Float(1), Float(1), Float(1)) : pal[wheelIndex(bl.hue)]
            c.rect(Int((bl.x - Double(area.minX)) * Double(s)),
                   Int((Double(area.maxY) - bl.y - bl.h) * Double(s)),
                   max(1, Int(bl.w * Double(s))), max(1, Int(bl.h * Double(s))),
                   col.0 * a, col.1 * a, col.2 * a)
        }

        // the whole strip flashes the current colour on a beat
        let flash = Float(0.11 * kick * kick * (1 + drive))
        let fc = pal[wheelIndex(hue)]
        c.resolve(background: (0.02 + fc.0 * flash, 0.02 + fc.1 * flash, 0.02 + fc.2 * flash))
    }

    /// Rings that race outward from a beat, squashed flat by the bar's height.
    private func drawShocks(_ c: NeonCanvas, mid: Float, scale s: Float,
                            pal: [(Float, Float, Float)]) {
        for sh in shocks {
            let fade = Float(pow(max(0, 1 - sh.age / 0.55), 1.5))
            let a = 0.8 * Float(sh.strength) * fade
            guard a > 0.01 else { continue }
            let col = pal[Int((sh.hue - sh.hue.rounded(.down)) * 256) & 255]
            let cx = Float(sh.x) * Float(c.w)
            let rx = Float(6 + sh.age * 520) * s
            let ry = min(Float(c.h) * 0.48, Float(4 + sh.age * 60) * s)
            let x0 = max(0, Int(cx - rx)), x1 = min(c.w - 1, Int(cx + rx))
            guard x0 <= x1 else { continue }
            func lift(_ x: Int) -> Float {
                let u = (Float(x) - cx) / rx
                return ry * max(0, 1 - u * u).squareRoot()
            }
            var here = lift(x0)
            for x in x0...x1 {
                let next = lift(x + 1)
                c.span(x, mid - here, mid - next, 0.6, col.0 * a, col.1 * a, col.2 * a)
                c.span(x, mid + here, mid + next, 0.6, col.0 * a, col.1 * a, col.2 * a)
                here = next
            }
        }
    }

    /// Feeds the fire and adds its light: a low bed of coals along the bottom,
    /// for the sparks to fly off.
    private func light(_ c: NeonCanvas) {
        guard fire > 0 || (flames?.hottest ?? 0) > 0 else { return }
        let fw = (c.w + 1) / 2, fh = max(2, (c.h + 1) / 2)
        if flames?.w != fw || flames?.h != fh { flames = Flames(width: fw, height: fh) }
        guard let flames else { return }
        let f = Float(fire), time = Float(t)
        if fire > 0.05 {
            for x in 0..<fw {
                let u = Float(x) / Float(fw)
                // uneven, so it burns in tongues rather than a flat sheet
                let tongue = 0.55 + 0.45 * sin(u * 41 + time * 3.1) * sin(u * 13 - time * 1.7)
                flames.ignite(x, fh - 1, min(1, f * 1.1) * tongue * (0.8 + 0.2 * flames.unit()))
            }
        }
        // Each row climbed costs 0 to 3 of these, 1.5 on average, so full
        // heat reaches about a quarter of the way up. Lower heat dies out
        // lower: coals, not a wall of flame.
        let climb = 0.26 * Float(fh)
        flames.step(cooling: 1 / (1.5 * climb))
        flames.withHeat { heat in
            Flames.palette.withUnsafeBufferPointer { pal in
                c.addHeat(heat, width: fw, height: fh, palette: pal.baseAddress!, gain: 0.7)
            }
        }
    }

    /// Each spark is a hot head with a tail fading back along its path.
    private func drawSparks(_ c: NeonCanvas, area: CGRect, mid: Float, scale s: Float,
                            pal: [(Float, Float, Float)]) {
        let hueBase = Int((hue - hue.rounded(.down)) * 256)
        for sp in sparks {
            let life = Float(sp.life / sp.maxLife)
            let hx = Float(sp.x - Double(area.minX)) * s
            let hy = mid - Float(sp.y) * s
            let tx = -Float(sp.vx) * 0.035 * s, ty = Float(sp.vy) * 0.035 * s
            let length = (tx * tx + ty * ty).squareRoot()
            let dots = min(18, max(2, Int(length / 1.4)))
            let col = pal[(hueBase + Int(life * 70)) & 255]
            // sparks run hotter than the curves: halfway to white
            let hot: Float = 0.5
            let cr = hot + col.0 * (1 - hot), cg = hot + col.1 * (1 - hot)
            let cb = hot + col.2 * (1 - hot)
            for j in 0..<dots {
                let f = Float(j) / Float(dots - 1)
                let k = 1.8 * life * (1 - f)
                c.dot(hx + tx * f, hy + ty * f, cr * k, cg * k, cb * k)
            }
        }
    }

    /// The wave's line again, over the finished frame, so it holds while the
    /// picture breaks up around it. While it burns it runs white-hot, with a
    /// glow the colour of cooler metal round it.
    private func drawLine(_ p: PixelBuffer, scale s: Float) {
        let k = Float(min(1, 1.4 * drive + 0.9 * fire))
        guard k > 0.02, waveLine.count == p.width + 1 else { return }
        let heat = Float(min(1, fire * 1.4))
        let tint = palette[Int((hue - hue.rounded(.down)) * 256) & 255]
        let hot = Flames.sparks[235], metal = Flames.sparks[140]
        func mix(_ a: Float, _ b: Float) -> Float { a + (b - a) * heat }
        let cr = mix(1, hot.0) * k * 0.9, cg = mix(1, hot.1) * k * 0.9
        let cb = mix(1, hot.2) * k * 0.9
        let gk = k * 0.4
        let gr = mix(tint.0 * 0.6, metal.0) * gk, gg = mix(tint.1 * 0.6, metal.1) * gk
        let gb = mix(tint.2 * 0.6, metal.2) * gk
        let mid = Float(p.height) / 2, half = 0.45 * s, radius = 3 * s
        waveLine.withUnsafeBufferPointer { y in
            for x in 0..<p.width {
                let ya = mid - y[x], yb = mid - y[x + 1]
                p.addHalo(x, ya, yb, radius, gr, gg, gb)
                p.addSpan(x, ya, yb, half, cr, cg, cb)
            }
        }
    }

    /// Each fire spark is a hot head with a streak behind it, about a frame
    /// and a half of its path, cooling toward the tail. Hot ones get a glow
    /// round the head, and they all flicker.
    private func drawEmbers(_ p: PixelBuffer, area: CGRect, scale s: Float) {
        guard !embers.isEmpty else { return }
        let mid = Float(p.height) / 2
        Flames.sparks.withUnsafeBufferPointer { pal in
            for e in embers {
                let heat = Float(min(1, e.heat))
                let hx = Float(e.x - Double(area.minX)) * s, hy = mid - Float(e.y) * s
                let tx = -Float(e.vx) * 0.045 * s, ty = Float(e.vy) * 0.045 * s
                let length = (tx * tx + ty * ty).squareRoot()
                let dots = min(28, max(1, Int(length * 1.2)))
                let flicker = Float.random(in: 0.65...1)
                // dims as it dies, as well as reddening
                let k0 = 2.4 * flicker * min(1, heat * 2.2)
                for j in 0..<dots {
                    let f = dots > 1 ? Float(j) / Float(dots - 1) : 0
                    // the tail is where it was, a little cooler
                    let tailHeat: Float = heat * (1 - 0.45 * f)
                    let c = pal[Int(tailHeat * 255)]
                    let head: Float = j == 0 ? 1 : 0.7
                    let k = k0 * head * pow(1 - f, 1.4)
                    p.addLight(hx + tx * f, hy + ty * f, c.0 * k, c.1 * k, c.2 * k)
                }
                if heat > 0.4 {
                    // the glow is the colour of somewhat cooler metal
                    let c = pal[Int(heat * 0.8 * 255)]
                    let g = k0 * 0.45 * min(1, (heat - 0.4) * 2.5)
                    for (dx, dy) in [(Float(-1), Float(0)), (1, 0), (0, -1), (0, 1)] {
                        p.addLight(hx + dx * s * 0.6, hy + dy * s * 0.6, c.0 * g, c.1 * g, c.2 * g)
                    }
                }
            }
        }
    }

    /// Damage the finished frame in proportion to the drive. A little reads
    /// as interference; near the top the picture is barely holding together.
    private func breakFrame(_ p: PixelBuffer, scale s: Int) {
        let d = drive
        guard d > 0.12 else { return }
        let w = p.width, h = p.height
        func rx() -> Int { Int.random(in: 0..<w) }
        func ry() -> Int { Int.random(in: 0..<h) }

        // bands of rows sliding sideways
        for _ in 0..<Int((d * 5).rounded()) {
            p.tear(rows: ry(), height: Int.random(in: 1...max(1, h / 5)),
                   by: Int(Double.random(in: -1...1) * (6 + 70 * d)) * s)
        }
        // blocks pulled from the wrong place
        for _ in 0..<Int(d * 6) {
            let x = rx(), y = ry()
            p.mosh(x: x, y: y, w: Int.random(in: 6...max(6, Int(120 * d))) * s,
                   h: Int.random(in: 2...max(2, h / 2)),
                   fromX: x + Int.random(in: -60...60) * s, fromY: y + Int.random(in: -6...6) * s)
        }
        // smears
        for _ in 0..<Int(d * 8) {
            p.smear(row: ry(), from: rx(), length: Int.random(in: 8...max(8, Int(280 * d))) * s)
        }
        // colour channels drifting apart across the whole frame
        if d > 0.3 { p.desync(by: Int((d - 0.2) * 12) * s * (Bool.random() ? 1 : -1)) }
        // static, and now and then a solid band of it
        p.snow(count: Int(d * d * Double(w * h) * 0.015))
        if d > 0.45, chance(d * 0.2) {
            let band = Int.random(in: 2...max(2, h / 3))
            p.snow(count: w * band / 2, rows: ry(), height: band)
        }
        // inverted slabs, and right at the top the whole frame for a moment,
        // at most once every second and a half
        if chance(d * 0.12) { p.invert(x: rx(), y: 0, w: Int.random(in: 10...80) * s, h: h) }
        if d > 0.85, sinceInvert > 1.5, chance(0.3) {
            p.invert(x: 0, y: 0, w: w, h: h)
            sinceInvert = 0
        }
        // losing vertical hold
        if d > 0.55, chance(d * 0.12) { p.roll(by: Int.random(in: 2...max(2, h - 2))) }
        // dead columns
        for _ in 0..<Int(d * 3) {
            let colour: [UInt32] = [0xFFFF_FFFF, 0xFFFF_0040, 0xFF00_FFFF, 0xFF20_FF20]
            p.fill(rx(), 0, s, h, colour.randomElement()!)
        }
        // crushed colour
        if d > 0.75, chance(0.45) { p.crush(0x00E0_E0C0) }
    }

    /// An error word over the wave, split into red and cyan like a bad cable.
    private func drawWord(_ ctx: CGContext, _ text: String, area: CGRect, at x: Double,
                          size: Double, boxed: Bool) {
        let size = CGFloat(size)
        let p = CGPoint(x: area.minX + area.width * CGFloat(x), y: area.midY - size * 0.36)
        ctx.saveGState()
        ctx.clip(to: area)
        if boxed {
            let w = Text.width(text, size: size)
            ctx.setFillColor(CGColor(gray: 0, alpha: 0.85))
            ctx.fill(CGRect(x: p.x - 4, y: p.y - size * 0.3, width: w + 8, height: size * 1.25))
        }
        Text.draw(text, in: ctx, at: CGPoint(x: p.x - 1.5, y: p.y + 0.5), size: size,
                  color: CGColor(red: 1, green: 0.1, blue: 0.2, alpha: 0.85))
        Text.draw(text, in: ctx, at: CGPoint(x: p.x + 1.5, y: p.y - 0.5), size: size,
                  color: CGColor(red: 0.1, green: 0.9, blue: 1, alpha: 0.85))
        Text.draw(text, in: ctx, at: p, size: size, color: CGColor(gray: 1, alpha: 0.95))
        ctx.restoreGState()
    }

    private static func hsv(_ h: Double, _ s: Double, _ v: Double, _ a: Double) -> CGColor {
        let h6 = (h - floor(h)) * 6
        let f = h6 - floor(h6)
        let p = v * (1 - s), q = v * (1 - s * f), u = v * (1 - s * (1 - f))
        let (r, g, b): (Double, Double, Double)
        switch Int(h6) % 6 {
        case 0: (r, g, b) = (v, u, p)
        case 1: (r, g, b) = (q, v, p)
        case 2: (r, g, b) = (p, v, u)
        case 3: (r, g, b) = (p, q, v)
        case 4: (r, g, b) = (u, p, v)
        default: (r, g, b) = (v, p, q)
        }
        return CGColor(red: r, green: g, blue: b, alpha: a)
    }
}
