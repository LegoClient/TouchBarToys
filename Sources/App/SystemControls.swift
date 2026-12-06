import CoreAudio
import AudioToolbox
import CoreGraphics
import Foundation

/// Screen brightness and output volume.
///
/// Brightness goes through DisplayServices, which is private, so its functions
/// are resolved with dlsym the same way DFRFoundation's are. Volume is plain
/// CoreAudio on the default output device.
enum SystemControls {

    // MARK: - Brightness

    private static let displayServices: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)

    private typealias GetBrightnessFn =
        @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn =
        @convention(c) (CGDirectDisplayID, Float) -> Int32

    private static let getBrightnessFn: GetBrightnessFn? = {
        guard let h = displayServices, let s = dlsym(h, "DisplayServicesGetBrightness")
        else { return nil }
        return unsafeBitCast(s, to: GetBrightnessFn.self)
    }()

    private static let setBrightnessFn: SetBrightnessFn? = {
        guard let h = displayServices, let s = dlsym(h, "DisplayServicesSetBrightness")
        else { return nil }
        return unsafeBitCast(s, to: SetBrightnessFn.self)
    }()

    /// The laptop's own screen, the one the Touch Bar sits under. The main
    /// display is whichever has the menu bar, which with a monitor plugged in
    /// is often the monitor, and DisplayServices can't dim most of those.
    private static var display: CGDirectDisplayID {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        if CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success {
            for id in ids.prefix(Int(count)) where CGDisplayIsBuiltin(id) != 0 { return id }
        }
        return CGMainDisplayID()
    }

    /// The level, or nil when the screen won't say.
    private static func readBrightness() -> Double? {
        guard let get = getBrightnessFn else { return nil }
        var value: Float = 0
        return get(display, &value) == 0 ? Double(value) : nil
    }

    static var brightnessAvailable: Bool { setBrightnessFn != nil && readBrightness() != nil }

    /// Never goes fully dark. With the bar taken over by a scene the Control
    /// Strip's brightness keys aren't reachable, so a slider that bottoms out
    /// at zero would leave no visible way back.
    static let minimumBrightness = 0.05

    static var brightness: Double {
        get { readBrightness() ?? 0 }
        set {
            guard let set = setBrightnessFn else { return }
            let clamped = min(1.0, max(minimumBrightness, newValue))
            _ = set(display, Float(clamped))
        }
    }

    // MARK: - Volume

    private static var outputDevice: AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ element: UInt32 = kAudioObjectPropertyElementMain)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioDevicePropertyScopeOutput,
                                   mElement: element)
    }

    private static func has(_ device: AudioDeviceID, _ a: AudioObjectPropertyAddress) -> Bool {
        var a = a
        return AudioObjectHasProperty(device, &a)
    }

    private static func settable(_ device: AudioDeviceID, _ a: AudioObjectPropertyAddress) -> Bool {
        var a = a
        var ok: DarwinBoolean = false
        return AudioObjectHasProperty(device, &a)
            && AudioObjectIsPropertySettable(device, &a, &ok) == noErr && ok.boolValue
    }

    private static func read(_ device: AudioDeviceID, _ a: AudioObjectPropertyAddress)
        -> Float32? {
        var a = a, value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(device, &a),
              AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr
        else { return nil }
        return value
    }

    private static func readSwitch(_ device: AudioDeviceID, _ a: AudioObjectPropertyAddress)
        -> Bool? {
        var a = a, value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(device, &a),
              AudioObjectGetPropertyData(device, &a, 0, nil, &size, &value) == noErr
        else { return nil }
        return value != 0
    }

    private static func write(_ device: AudioDeviceID, _ a: AudioObjectPropertyAddress,
                              _ value: Float32) {
        guard settable(device, a) else { return }
        var a = a, value = value
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    private static func writeSwitch(_ device: AudioDeviceID, _ a: AudioObjectPropertyAddress,
                                    _ on: Bool) {
        guard settable(device, a) else { return }
        var a = a, value: UInt32 = on ? 1 : 0
        AudioObjectSetPropertyData(device, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    /// The control to move. Plenty of outputs, USB DACs and some Bluetooth
    /// headsets among them, have no main volume, only one per channel, and
    /// writing the main one did nothing on those: the slider looked dead. The
    /// virtual main volume covers both. It is the device's own main control
    /// where there is one, otherwise all its channels together, kept in
    /// balance. It's what the keyboard's volume keys move.
    private static func volumeAddress(_ device: AudioDeviceID) -> AudioObjectPropertyAddress? {
        let virtual = address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        if has(device, virtual) { return virtual }
        let main = address(kAudioDevicePropertyVolumeScalar)
        return has(device, main) ? main : nil
    }

    static var volumeAvailable: Bool {
        guard let device = outputDevice else { return false }
        return volumeAddress(device) != nil
    }

    /// False for outputs with a fixed level, such as most HDMI and
    /// DisplayPort audio. macOS greys its own slider out for those too.
    static var volumeSettable: Bool {
        guard let device = outputDevice, let a = volumeAddress(device) else { return false }
        return settable(device, a)
    }

    static var volume: Double {
        get {
            guard let device = outputDevice, let a = volumeAddress(device),
                  let v = read(device, a) else { return 0 }
            return Double(v)
        }
        set {
            guard let device = outputDevice, let a = volumeAddress(device) else { return }
            let v = min(1.0, max(0.0, newValue))
            // Raising it off zero takes it off mute, as the volume keys do.
            if v > 0.001 {
                if emulatedMute == device {
                    emulatedMute = nil
                } else if muted {
                    muted = false
                }
            }
            write(device, a, Float32(v))
        }
    }

    // MARK: Mute

    /// Set while muted on a device with no mute switch at all, which is done
    /// by turning it down to zero and remembering the level to go back to.
    private static var emulatedMute: AudioDeviceID?
    private static var levelBeforeMute = 0.5

    /// Where the mute switch is: one for the whole device, or one per
    /// channel, which some outputs have instead.
    private static func muteAddresses(_ device: AudioDeviceID) -> [AudioObjectPropertyAddress] {
        let main = address(kAudioDevicePropertyMute)
        if has(device, main) { return [main] }
        return [1, 2].map { address(kAudioDevicePropertyMute, $0) }.filter { has(device, $0) }
    }

    static var muted: Bool {
        get {
            guard let device = outputDevice else { return false }
            let switches = muteAddresses(device)
            if switches.isEmpty {
                return emulatedMute == device && volume < 0.001
            }
            return switches.allSatisfy { readSwitch(device, $0) ?? false }
        }
        set {
            guard let device = outputDevice else { return }
            let switches = muteAddresses(device).filter { settable(device, $0) }
            if !switches.isEmpty {
                for a in switches { writeSwitch(device, a, newValue) }
                return
            }
            // No switch to flip: turn it down and back up instead, where the
            // level can be set at all.
            guard let a = volumeAddress(device), settable(device, a) else { return }
            // Turned back up some other way, with the keys or the menu bar,
            // it isn't muted any more, and muting again must work.
            if emulatedMute == device, volume >= 0.001 { emulatedMute = nil }
            if newValue, emulatedMute != device {
                levelBeforeMute = max(0.05, volume)
                emulatedMute = device
                write(device, a, Float32(0))
            } else if !newValue, emulatedMute == device {
                emulatedMute = nil
                write(device, a, Float32(levelBeforeMute))
            }
        }
    }
}
