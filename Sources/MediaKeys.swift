import AppKit

// MARK: the keyboard's brightness and volume keys, for a touch display that takes no commands

// Displays normally take brightness and volume over DDC/CI. The ARZOPA A1T does not answer it, and
// macOS has no volume for sound over DisplayPort: so the picture is dimmed (the display's gamma table)
// and the sound turned down (SoftVolume.swift) on the Mac, below what the display itself is set to.

enum MediaKey: Int { case volumeUp = 0, volumeDown = 1, brightnessUp = 2, brightnessDown = 3, mute = 7 }   // NX_KEYTYPE_*

/// The key in a system-defined event's data1: key code, then state (0xA down, 0xB up).
func mediaKey(data1: Int) -> (key: MediaKey, down: Bool)? {
    MediaKey(rawValue: data1 >> 16 & 0xFFFF).map { ($0, data1 >> 8 & 0xFF == 0xA) }
}
/// Built-in keyboards may send brightness as ordinary keys.
func brightnessKey(code: Int64) -> MediaKey? { code == 144 ? .brightnessUp : code == 145 ? .brightnessDown : nil }

/// One press is a sixteenth, a quarter of that with ⌥⇧, as macOS does; levels land on whole steps.
func stepped(_ v: Double, up: Bool, fine: Bool, lowest: Double = 0) -> Double {
    let s = fine ? 1.0 / 64 : 1.0 / 16
    return min(max(((v / s).rounded() + (up ? 1 : -1)) * s, lowest), 1)
}

var keyTap: CFMachPort?
let keyTapCB: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap = keyTap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    if type == .scrollWheel {   // the mouse is in use; its scrolls pass as they are
        if event.getIntegerValueField(.eventSourceUnixProcessID) == 0 { handUsed() }
        return Unmanaged.passUnretained(event)
    }
    guard cfg.mediaKeys else { return Unmanaged.passUnretained(event) }
    var hit: (key: MediaKey, down: Bool)?
    if type.rawValue == 14, let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 { hit = mediaKey(data1: e.data1) }
    else if type == .keyDown || type == .keyUp, let k = brightnessKey(code: event.getIntegerValueField(.keyboardEventKeycode)) { hit = (k, type == .keyDown) }
    guard let hit else { return Unmanaged.passUnretained(event) }
    let fine = event.flags.contains([.maskAlternate, .maskShift])
    if event.flags.contains(.maskAlternate), !fine { return Unmanaged.passUnretained(event) }   // ⌥ opens settings
    return handleMediaKey(hit.key, down: hit.down, fine: fine) ? nil : Unmanaged.passUnretained(event)
}

/// Whether MacTouch took the key; otherwise macOS (or MonitorControl) gets it.
func handleMediaKey(_ k: MediaKey, down: Bool, fine: Bool) -> Bool {
    guard let d = touchDisplay() else { return false }
    switch k {
    case .brightnessUp, .brightnessDown:   // the display used last, by finger or by mouse
        guard lastInputWasTouch || CGEvent(source: nil).map({ CGDisplayBounds(d).contains($0.location) }) == true else { return false }
        if down {
            softBrightness.set(stepped(softBrightness.level, up: k == .brightnessUp, fine: fine, lowest: 1.0 / 16), on: d)
            hud.show("sun.max.fill", softBrightness.level, on: d)
        }
    case .volumeUp, .volumeDown, .mute:   // whenever sound plays through the touch display
        guard #available(macOS 14.2, *), softVolume.device(of: d) != nil else { return false }
        if down {
            guard softVolume.allowed(ask: true) else {
                log("volume keys: System Audio Recording is not allowed yet"); hud.show("speaker.slash.fill", nil, on: d); return true
            }
            if k == .mute { softVolume.muted.toggle() } else {
                softVolume.muted = false
                softVolume.level = stepped(softVolume.level, up: k == .volumeUp, fine: fine)
            }
            softVolume.update()
            let off = softVolume.muted || softVolume.level == 0
            hud.show(off ? "speaker.slash.fill" : "speaker.wave.2.fill", off ? 0 : softVolume.level, on: d)
        }
    }
    return true
}

func startKeyTap() {
    guard keyTap == nil, AXIsProcessTrusted() else { return }
    let mask = [14, CGEventType.keyDown.rawValue, CGEventType.keyUp.rawValue, CGEventType.scrollWheel.rawValue].reduce(CGEventMask(0)) { $0 | 1 << $1 }
    guard let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap,
                                      eventsOfInterest: mask, callback: keyTapCB, userInfo: nil) else { log("key tap could not be created"); return }
    CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    keyTap = tap
}

/// Dims the picture by scaling the display's gamma table. macOS puts the table back when MacTouch
/// ends, and after display changes and wake, so it is applied again then.
final class SoftBrightness {
    typealias Table = (r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue])
    private(set) var level = min(max(defaults.object(forKey: "softBrightness") as? Double ?? 1, 1.0 / 16), 1)
    private var original: [CGDirectDisplayID: Table] = [:], dimmed = false

    func set(_ v: Double, on d: CGDirectDisplayID) { level = v; defaults.set(v, forKey: "softBrightness"); apply(on: d) }
    func apply(on d: CGDirectDisplayID) {
        guard dimmed || level < 1 else { return }
        if original[d] == nil {
            var n: UInt32 = 0; let size = CGDisplayGammaTableCapacity(d)
            var t: Table = (.init(repeating: 0, count: Int(size)), .init(repeating: 0, count: Int(size)), .init(repeating: 0, count: Int(size)))
            guard CGGetDisplayTransferByTable(d, size, &t.r, &t.g, &t.b, &n) == .success, n > 1 else { log("brightness: no gamma table for display \(d)"); return }
            original[d] = (Array(t.r.prefix(Int(n))), Array(t.g.prefix(Int(n))), Array(t.b.prefix(Int(n))))
        }
        let t = original[d]!, k = CGGammaValue(level)
        let e = CGSetDisplayTransferByTable(d, UInt32(t.r.count), t.r.map { $0 * k }, t.g.map { $0 * k }, t.b.map { $0 * k })
        dimmed = level < 1
        if e != .success { log("brightness: could not set display \(d) (\(e.rawValue))") }
    }
    func reapply() {
        for s in [0.5, 2.0, 5.0] { DispatchQueue.main.asyncAfter(deadline: .now() + s) { if self.dimmed || self.level < 1, let d = touchDisplay() { self.apply(on: d) } } }
    }
}
let softBrightness = SoftBrightness()

/// The level shown on the touch display after a key press.
final class LevelHUD {
    private var window: NSWindow?, seq = 0
    private let icon = NSImageView(frame: NSRect(x: 18, y: 14, width: 28, height: 28)), fill = NSView(), track = NSView()
    func show(_ symbol: String, _ level: Double?, on d: CGDirectDisplayID) {
        guard let s = screen(for: d) else { return }
        let w = window ?? make()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        track.isHidden = level == nil
        fill.frame = NSRect(x: 0, y: 0, width: track.frame.width * (level ?? 0), height: track.frame.height)
        w.setFrameOrigin(NSPoint(x: s.frame.midX - w.frame.width / 2, y: s.frame.minY + 110))
        w.orderFrontRegardless()
        seq += 1; let q = seq
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { if q == self.seq { w.orderOut(nil) } }
    }
    private func make() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 56), styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.ignoresMouseEvents = true; w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 56))
        v.wantsLayer = true; v.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.85).cgColor; v.layer?.cornerRadius = 28
        icon.contentTintColor = .white; icon.symbolConfiguration = .init(pointSize: 18, weight: .medium)
        track.frame = NSRect(x: 60, y: 25, width: 196, height: 6)
        for (x, c) in [(track, NSColor(white: 1, alpha: 0.25)), (fill, NSColor.white)] { x.wantsLayer = true; x.layer?.backgroundColor = c.cgColor; x.layer?.cornerRadius = 3 }
        track.addSubview(fill); v.addSubview(icon); v.addSubview(track)
        w.contentView = v; window = w
        return w
    }
}
let hud = LevelHUD()
