import AppKit
import CoreAudio

// MARK: volume for sound played through a display without a volume control

/// While the level is below full, what apps play to the display is taken by a Core Audio process tap,
/// which mutes the original, and played to it again at the level set. At full level nothing is tapped.
/// Needs macOS 14.2 and the System Audio Recording permission; nothing is recorded or kept.
@available(macOS 14.2, *)
final class SoftVolume {
    var level = min(max(defaults.object(forKey: "softVolume") as? Double ?? 1, 0), 1) { didSet { defaults.set(level, forKey: "softVolume") } }
    var muted = false
    private var tap = AudioObjectID(kAudioObjectUnknown), aggregate = AudioObjectID(kAudioObjectUnknown), proc: AudioDeviceIOProcID?
    private var playing: String?   // the UID of the device being played to
    private let gain = UnsafeMutablePointer<Float>.allocate(capacity: 2)   // wanted, and reached (audio thread)

    init() { gain[0] = 1; gain[1] = 1 }

    // MARK: Core Audio properties

    private static func address(_ s: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ e: UInt32 = 0) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: s, mScope: scope, mElement: e)
    }
    private static func id(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> UInt32? {
        var a = address(s), v: UInt32 = 0, n = UInt32(4)
        return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v : nil
    }
    private static func string(_ o: AudioObjectID, _ s: AudioObjectPropertySelector) -> String? {
        var a = address(s), v: Unmanaged<CFString>?, n = UInt32(MemoryLayout<CFString?>.size)
        return AudioObjectGetPropertyData(o, &a, 0, nil, &n, &v) == noErr ? v?.takeRetainedValue() as String? : nil
    }

    /// The output sound goes to, when it is display d and has no volume of its own.
    func device(of d: CGDirectDisplayID) -> (id: AudioObjectID, uid: String)? {
        guard let o = Self.id(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice),
              let t = Self.id(o, kAudioDevicePropertyTransportType), [kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI].contains(t),
              Self.string(o, kAudioObjectPropertyName) == displayName(d), let uid = Self.string(o, kAudioDevicePropertyDeviceUID) else { return nil }
        for e in 0...1 as ClosedRange<UInt32> {
            var a = Self.address(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, e)
            if AudioObjectHasProperty(o, &a) { return nil }
        }
        return (o, uid)
    }

    // MARK: permission

    /// Without the permission a tap gives silence while it mutes the original, so it is checked first
    /// (there is no public call for it). Run from a terminal the permission would be the terminal's,
    /// and asking for it without its usage text ends the process: then the keys are left alone.
    func allowed(ask: Bool) -> Bool {
        guard getppid() == 1, let h = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_NOW),
              let pre = dlsym(h, "TCCAccessPreflight"), let req = dlsym(h, "TCCAccessRequest") else { return false }
        typealias Pre = @convention(c) (CFString, CFDictionary?) -> Int32
        typealias Req = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
        let service = "kTCCServiceAudioCapture" as CFString, state = unsafeBitCast(pre, to: Pre.self)(service, nil)
        if state != 0, ask {
            unsafeBitCast(req, to: Req.self)(service, nil) { ok in DispatchQueue.main.async { log("System Audio Recording \(ok ? "allowed" : "not allowed")"); if ok { softVolume.update() } } }
        }
        return state == 0
    }

    // MARK: playing at the level set

    func watch() {
        for s in [kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDevices] {
            var a = Self.address(s)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, .main) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { softVolume.update() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in softVolume.stop() }
        update()
    }
    func update() {
        let v = muted ? 0 : Float(level * level)   // closer to how loud it sounds than a straight line
        gain[0] = v
        guard cfg.mediaKeys, v < 1, let d = touchDisplay(), let out = device(of: d), allowed(ask: false) else { stop(); return }
        guard playing != out.uid else { return }
        stop()
        if let e = start(out.uid) { log("volume: \(e)"); stop() } else { playing = out.uid; log("volume: set by MacTouch on \(displayName(d))") }
    }
    private func start(_ uid: String) -> String? {
        var pid = getpid(), me = AudioObjectID(kAudioObjectUnknown), n = UInt32(4), a = Self.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 4, &pid, &n, &me) == noErr, me != kAudioObjectUnknown else { return "no audio process object" }
        let t = CATapDescription(excludingProcesses: [me], deviceUID: uid, stream: 0)   // not its own sound again
        t.name = "MacTouch volume"; t.isPrivate = true; t.muteBehavior = .mutedWhenTapped
        var err = AudioHardwareCreateProcessTap(t, &tap)
        guard err == noErr else { return "tap failed (\(err))" }
        let about: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacTouch volume", kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true, kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: t.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]]
        err = AudioHardwareCreateAggregateDevice(about as CFDictionary, &aggregate)
        guard err == noErr else { return "device failed (\(err))" }
        let gain = self.gain; gain[1] = gain[0]
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, nil) { _, input, _, output, _ in
            let i = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), o = UnsafeMutableAudioBufferListPointer(output)
            scaleAudio(i, o, from: gain[1], to: gain[0]); gain[1] = gain[0]
        }
        guard err == noErr else { return "playback failed (\(err))" }
        err = AudioDeviceStart(aggregate, proc)
        return err == noErr ? nil : "start failed (\(err))"
    }
    func stop() {
        if aggregate != kAudioObjectUnknown {
            if let proc { AudioDeviceStop(aggregate, proc); AudioDeviceDestroyIOProcID(aggregate, proc) }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        if playing != nil { log("volume: back to full, not set by MacTouch") }
        proc = nil; aggregate = AudioObjectID(kAudioObjectUnknown); tap = AudioObjectID(kAudioObjectUnknown); playing = nil
    }
}

/// Copies the tapped sound out, its loudness going from one level to the other over the buffer so that
/// a key press makes no click. Channels the tap lacks stay silent. The tap's buffers come after those of
/// the device's own inputs (a display's microphone), if it has any.
func scaleAudio(_ i: UnsafeMutableAudioBufferListPointer, _ o: UnsafeMutableAudioBufferListPointer, from a: Float, to b: Float) {
    let first = max(0, i.count - o.count)
    for (j, out) in o.enumerated() {
        let k = first + j
        guard let q = out.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let n = Int(out.mDataByteSize) / 4, oc = max(Int(out.mNumberChannels), 1), frames = n / oc
        guard k < i.count, let p = i[k].mData?.assumingMemoryBound(to: Float.self) else { q.update(repeating: 0, count: n); continue }
        let ic = max(Int(i[k].mNumberChannels), 1), have = Int(i[k].mDataByteSize) / 4 / ic
        for f in 0..<frames {
            let g = a + (b - a) * Float(f + 1) / Float(frames)
            for c in 0..<oc { q[f * oc + c] = f < have && c < ic ? p[f * ic + c] * g : 0 }
        }
    }
}

@available(macOS 14.2, *) let softVolume = SoftVolume()
