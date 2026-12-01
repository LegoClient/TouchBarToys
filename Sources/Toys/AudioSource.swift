import AppKit
import AudioToolbox
import CoreAudio
import Foundation

/// Live system audio, plus which app it is coming from.
///
/// Uses the macOS 14.4 process-tap API, which reaches the output stream without
/// a loopback device and without Screen Recording. It does need audio-capture
/// permission: without it the tap still delivers buffers, they are just all
/// zeroes, which is what `permissionLikelyDenied` watches for.
final class AudioSource {
    static let shared = AudioSource()

    /// Downsampled recent audio, newest last, each entry 0...1.
    private(set) var envelope = [Float](repeating: 0, count: 220)
    private(set) var level: Float = 0

    private(set) var appName: String?
    private(set) var appIcon: CGImage?
    private(set) var isPlaying = false
    private(set) var running = false
    private(set) var permissionLikelyDenied = false

    /// Bundles the caller knows are not playing, such as Spotify reporting
    /// itself paused while still holding its output stream open. They are
    /// left out when picking the source app.
    var excludedBundleIDs: Set<String> = []
    private(set) var appBundleID: String?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    private static let slots = 220
    private static let samplesPerSlot = 380
    // Everything the IOProc touches is raw memory allocated once. The audio
    // thread must not touch Swift arrays: a concurrent read on the main thread
    // bumps the buffer's refcount, the write then sees it as shared and copies
    // it, which is a heap allocation on the realtime thread and a race on the
    // array's storage pointer. Plain word-sized loads and stores of these are
    // fine to tear; the visualiser can't tell.
    private let ring = UnsafeMutablePointer<Float>.allocate(capacity: slots)
    private let writeIndex = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    private let chunkPeak = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let chunkCount = UnsafeMutablePointer<Int>.allocate(capacity: 1)

    /// When the last frame asked for audio. Nothing else stops the tap, so the
    /// watchdog uses this to shut it down once the scene is off screen.
    /// Which setup step failed last, with its OSStatus. For `--audiotest`.
    private(set) var lastFailure: String?
    private var lastTick = 0.0
    private var watchdog: Timer?
    private var retryAfter = 0.0

    /// Seconds since the process scan last saw anything producing output.
    /// Deliberately independent of the audio level: when permission is denied
    /// the level is always zero, and that must not read as "nothing playing".
    private var sinceSeenPlaying = 99.0
    private var sinceScan = 9.0
    private var silentFor = 0.0
    private var scanning = false
    private var iconPID: pid_t = -1
    private var bundleIcons: [String: CGImage] = [:]
    private let queue = DispatchQueue(label: "com.touchbartoys.audio")

    /// Apps we'd always believe over anything else claiming the output.
    private static let knownPlayers: Set<String> = [
        "com.spotify.client", "com.apple.Music", "com.apple.podcasts", "com.apple.TV",
        "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
        "com.brave.Browser", "company.thebrowser.Browser", "com.microsoft.edgemac",
        "org.videolan.vlc", "com.colliderli.iina", "com.apple.QuickTimePlayerX",
        "tv.plex.desktop", "com.netflix.Netflix",
    ]

    private init() {
        ring.initialize(repeating: 0, count: Self.slots)
        writeIndex.initialize(to: 0)
        chunkPeak.initialize(to: 0)
        chunkCount.initialize(to: 0)
    }

    // MARK: - Lifecycle

    func start() {
        // Only the app bundle taps audio. The offscreen renderer links this
        // too, and it has no business creating aggregate devices to draw a PNG.
        guard Bundle.main.bundleIdentifier != nil, !running else { return }
        // If setting up failed, don't try again every single frame.
        let now = CFAbsoluteTimeGetCurrent()
        guard now >= retryAfter else { return }
        if createTap() {
            running = true
            startWatchdog()
        } else {
            retryAfter = now + 5
        }
    }

    func stop() {
        watchdog?.invalidate()
        watchdog = nil
        guard running else { return }
        teardown()
        running = false
        // so a stale snapshot isn't drawn when the scene comes back
        ring.update(repeating: 0, count: Self.slots)
    }

    /// Releases whatever exists. Also used to clean up a half-built tap, since
    /// a failure part way through used to leave the tap or the aggregate
    /// device behind, and with a retry every frame that leaked 30 a second.
    private func teardown() {
        if let procID {
            AudioDeviceStop(aggregateID, procID)
            AudioDeviceDestroyIOProcID(aggregateID, procID)
        }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        aggregateID = kAudioObjectUnknown
        tapID = kAudioObjectUnknown
    }

    /// The tap used to run forever once the scene had been opened, holding
    /// the output device awake and running the IOProc for the whole session.
    /// Nothing else knows when the scene goes away, so notice the frames stop.
    private func startWatchdog() {
        watchdog?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            if CFAbsoluteTimeGetCurrent() - self.lastTick > 1.5 { self.stop() }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func createTap() -> Bool {
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.name = "Touch Bar Toys"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        let tapStatus = AudioHardwareCreateProcessTap(description, &tapID)
        guard tapStatus == noErr else {
            tapID = AudioObjectID(kAudioObjectUnknown)
            lastFailure = "AudioHardwareCreateProcessTap \(tapStatus)"
            return false
        }

        var subDevices: [[String: Any]] = []
        if let uid = Self.defaultOutputUID() {
            subDevices = [[kAudioSubDeviceUIDKey as String: uid]]
        }
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Touch Bar Toys Tap",
            kAudioAggregateDeviceUIDKey as String: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceSubDeviceListKey as String: subDevices,
            kAudioAggregateDeviceTapListKey as String: [
                [kAudioSubTapDriftCompensationKey as String: true,
                 kAudioSubTapUIDKey as String: description.uuid.uuidString],
            ],
        ]
        let aggStatus = AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregateID)
        guard aggStatus == noErr else {
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            lastFailure = "AudioHardwareCreateAggregateDevice \(aggStatus)"
            teardown()
            return false
        }

        // The block captures the raw buffers, never `self`.
        let ring = self.ring, writeIndex = self.writeIndex
        let chunkPeak = self.chunkPeak, chunkCount = self.chunkCount
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) {
            _, inData, _, _, _ in
            Self.consume(inData, ring: ring, writeIndex: writeIndex,
                         chunkPeak: chunkPeak, chunkCount: chunkCount)
        }
        guard status == noErr, let procID else {
            lastFailure = "AudioDeviceCreateIOProcIDWithBlock \(status)"
            teardown()
            return false
        }
        let startStatus = AudioDeviceStart(aggregateID, procID)
        guard startStatus == noErr else {
            lastFailure = "AudioDeviceStart \(startStatus)"
            teardown()
            return false
        }
        lastFailure = nil
        return true
    }

    /// Runs on the audio thread: no locks, no allocation, no Swift arrays.
    private static func consume(_ list: UnsafePointer<AudioBufferList>,
                                ring: UnsafeMutablePointer<Float>,
                                writeIndex: UnsafeMutablePointer<Int>,
                                chunkPeak: UnsafeMutablePointer<Float>,
                                chunkCount: UnsafeMutablePointer<Int>) {
        let buffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: list))
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            let samples = data.assumingMemoryBound(to: Float.self)
            for i in 0..<count {
                let magnitude = abs(samples[i])
                if magnitude > chunkPeak.pointee { chunkPeak.pointee = magnitude }
                chunkCount.pointee += 1
                if chunkCount.pointee >= samplesPerSlot {
                    let w = writeIndex.pointee
                    ring[w] = chunkPeak.pointee
                    writeIndex.pointee = (w + 1) % slots
                    chunkPeak.pointee = 0
                    chunkCount.pointee = 0
                }
            }
            break                       // one channel is plenty for a silhouette
        }
    }

    // MARK: - Per-frame

    func tick(dt: Double) {
        lastTick = CFAbsoluteTimeGetCurrent()
        start()
        // unwrap the ring so the newest sample is last
        var out = [Float](repeating: 0, count: Self.slots)
        let head = writeIndex.pointee
        for i in 0..<Self.slots { out[i] = ring[(head + i) % Self.slots] }
        envelope = out
        level = out.suffix(24).max() ?? 0

        sinceSeenPlaying += dt
        isPlaying = sinceSeenPlaying < 2.5

        sinceScan += dt
        if sinceScan >= 1.0, !scanning {
            sinceScan = 0
            scanning = true
            let excluded = excludedBundleIDs
            DispatchQueue.global(qos: .utility).async {
                let found = Self.scanProcesses(excluding: excluded)
                // `scanning` and everything else here is main-thread state
                DispatchQueue.main.async {
                    self.apply(found)
                    self.scanning = false
                }
            }
        }

        // Buffers arriving but always silent, while something is playing, means
        // the tap is running without permission.
        if isPlaying && level < 0.0001 {
            silentFor += dt
            if silentFor > 3 { permissionLikelyDenied = true }
        } else {
            silentFor = 0
            if level > 0.0001 { permissionLikelyDenied = false }
        }
    }

    // MARK: - Which app is making noise

    private static func scanProcesses(excluding excluded: Set<String>)
        -> (anyPlaying: Bool, best: (pid: pid_t, app: NSRunningApplication)?) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &address, 0, nil, &size) == noErr, size > 0
        else { return (false, nil) }
        var objects = [AudioObjectID](repeating: 0,
                                      count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                         0, nil, &size, &objects) == noErr
        else { return (false, nil) }

        let mine = ProcessInfo.processInfo.processIdentifier
        var best: (pid: pid_t, app: NSRunningApplication)?
        var bestRank = Int.max
        var anyPlaying = false
        for object in objects {
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(object, &pidAddress, 0, nil,
                                             &pidSize, &pid) == noErr, pid != mine else { continue }
            var runAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var isRunning: UInt32 = 0
            var runSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(object, &runAddress, 0, nil,
                                             &runSize, &isRunning) == noErr,
                  isRunning != 0 else { continue }
            // Menu-bar utilities can hold an output stream open without
            // playing anything (Pock does), so an accessory app claiming the
            // output is not evidence that audio is playing. Only foreground
            // apps, and known players, count.
            guard let app = NSRunningApplication(processIdentifier: pid),
                  let bundle = app.bundleIdentifier,
                  !excluded.contains(bundle) else { continue }
            let known = knownPlayers.contains(bundle)
            guard known || app.activationPolicy == .regular else { continue }
            anyPlaying = true
            let rank = known ? 0 : 1
            if bestRank > rank { bestRank = rank; best = (pid, app) }
        }
        return (anyPlaying, best)
    }

    private func apply(_ found: (anyPlaying: Bool, best: (pid: pid_t, app: NSRunningApplication)?)) {
        // hold for a moment, so a gap between tracks doesn't flicker it
        if found.anyPlaying { sinceSeenPlaying = 0 }
        guard let best = found.best else {
            if !found.anyPlaying {
                appName = nil; appIcon = nil; appBundleID = nil; iconPID = -1
            }
            return
        }
        appName = best.app.localizedName
        appBundleID = best.app.bundleIdentifier
        if iconPID != best.pid {
            iconPID = best.pid
            appIcon = Self.cgImage(best.app.icon)
        }
    }

    /// Icon for a specific bundle, for when we know who is playing from a
    /// better source than the audio process list.
    func icon(forBundleID bundleID: String) -> CGImage? {
        if let cached = bundleIcons[bundleID] { return cached }
        guard let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID).first else { return nil }
        // only remember successes; a nil cached here used to stick for good
        guard let image = Self.cgImage(app.icon) else { return nil }
        bundleIcons[bundleID] = image
        return image
    }

    private static func cgImage(_ image: NSImage?) -> CGImage? {
        guard let image else { return nil }
        var rect = CGRect(x: 0, y: 0, width: 64, height: 64)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private static func defaultOutputUID() -> String? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                         0, nil, &size, &device) == noErr else { return nil }
        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        // the UID comes back retained, so take it as an Unmanaged and own it
        var uid: Unmanaged<CFString>?
        var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &uidAddress, 0, nil,
                                         &uidSize, &uid) == noErr,
              let uid else { return nil }
        return uid.takeRetainedValue() as String
    }
}
