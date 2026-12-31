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
            hud.show("sun.max.fill", softBrightness.press(up: k == .brightnessUp, fine: fine, on: d), on: d)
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

/// A display's gamma table: what each channel's values come out as.
struct GammaTable {
    var r: [CGGammaValue], g: [CGGammaValue], b: [CGGammaValue]

    /// How bright white comes out, 0 to 1: the table's highest value. A colour profile bends the curves
    /// and may lower a channel or two, but leaves one at the top; one below that is dimmed, whoever did it.
    var level: Double {
        let top = Double([r, g, b].compactMap { $0.max() }.max() ?? 0)
        return top > 1 - levelTolerance ? 1 : top
    }
    /// The same curves with white at `level`. A black table has no curve left: a straight line, then.
    func scaled(to level: Double) -> GammaTable {
        let top = [r, g, b].compactMap { $0.max() }.max() ?? 0
        guard Double(top) >= blackLevel else {
            let line = r.indices.map { CGGammaValue(level) * CGGammaValue($0) / CGGammaValue(max(r.count - 1, 1)) }
            return GammaTable(r: line, g: line, b: line)
        }
        let k = CGGammaValue(level) / top
        return GammaTable(r: r.map { $0 * k }, g: g.map { $0 * k }, b: b.map { $0 * k })
    }
}
let levelTolerance = 0.005   // under half a fine step (1/64)
let blackLevel = 0.01

/// When MacTouch looks at the picture: a brightness key; first after launch, wake or a display change;
/// again a little later, as macOS may put its own table back late; and when the keys are turned off.
enum BrightnessMoment { case key(up: Bool, fine: Bool), settled, later, off }

/// What to do about the picture: the level it is at, the level to go to (the same: leave it alone), and
/// whether another app dimmed it.
///
/// A key starts from the picture as it is, not from MacTouch's own saved level: another app may have
/// dimmed the display too. After wake or a display change MacTouch puts its own level back once; after
/// that only over a full picture (macOS's doing), so that it never fights another app over it. `resetting`:
/// that is still to come, so for a key a full picture is macOS's reset, and it steps from the saved level.
func brightnessStep(_ table: GammaTable, saved: Double, at moment: BrightnessMoment, resetting: Bool = false) -> (from: Double, to: Double, elsewhere: Bool) {
    let from = table.level, off = abs(from - saved) > levelTolerance
    let start = resetting && from == 1 ? saved : from, to: Double
    switch moment {
    case .key(true, let fine): to = stepped(start, up: true, fine: fine, lowest: 1.0 / 16)
    case .key(false, let fine): to = min(stepped(start, up: false, fine: fine, lowest: 1.0 / 16), start)   // never brighter
    case .settled: to = saved < 1 && off && from >= blackLevel ? saved : from
    case .later: to = saved < 1 && from == 1 ? saved : from
    case .off: to = off ? from : 1   // only its own dimming
    }
    return (from, to, from < 1 && off)
}

/// Dims the picture by scaling the display's gamma table. macOS puts the table back when MacTouch
/// ends, and after display changes and wake, so it is applied again then.
final class SoftBrightness {
    private var level = min(max(defaults.object(forKey: "softBrightness") as? Double ?? 1, 1.0 / 16), 1)   // the last one set here
    private var reported: Double?   // the level another app was last logged for
    private var seq = 0, resetting = false   // the latest reapply(), and whether its first look is still to come

    /// A brightness key; returns the level the picture is at after it, nil if that can't be told.
    func press(up: Bool, fine: Bool, on d: CGDirectDisplayID) -> Double? { update(d, at: .key(up: up, fine: fine)) }

    func reapply() {
        seq += 1; let q = seq   // display changes come in bursts: only the last one's looks count
        guard cfg.mediaKeys else { resetting = false; return }
        resetting = true
        for (s, moment) in [(0.5, BrightnessMoment.settled), (2, .later), (5, .later)] {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) {
                guard q == self.seq else { return }
                if let d = touchDisplay() { _ = self.update(d, at: moment) }
                self.resetting = false
            }
        }
    }
    /// Brightness and Volume Keys was turned on or off. Off, the picture is full again, for another app to
    /// dim if it does; on, the level set here comes back.
    func switched() {
        reapply()
        if !cfg.mediaKeys, let d = touchDisplay() { _ = update(d, at: .off) }
    }

    private func update(_ d: CGDirectDisplayID, at moment: BrightnessMoment) -> Double? {
        guard let table = read(d) else { log("brightness: no gamma table for display \(d)"); return nil }
        let step = brightnessStep(table, saved: level, at: moment, resetting: resetting)
        func pct(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
        let name = "\(displayName(d)) (display \(d))"
        if !step.elsewhere { reported = nil } else if reported.map({ abs($0 - step.from) > levelTolerance }) ?? true {
            log("brightness: another app has \(name) at \(pct(step.from)); MacTouch's own level is \(pct(level))")
            reported = step.from
        }
        if step.to != step.from {
            let t = table.scaled(to: step.to), e = CGSetDisplayTransferByTable(d, UInt32(t.r.count), t.r, t.g, t.b)
            guard e == .success else { log("brightness: could not set \(name) (\(e.rawValue))"); return step.from }
            var why = "after launch, wake or a display change"
            if case .key = moment { why = "by key" } else if case .off = moment { why = "its keys were turned off" }
            log("brightness: \(pct(step.from)) to \(pct(step.to)) on \(name), \(why)")
        }
        if case .key = moment { level = max(step.to, 1.0 / 16); defaults.set(level, forKey: "softBrightness") }
        return step.to
    }
    private func read(_ d: CGDirectDisplayID) -> GammaTable? {
        let size = CGDisplayGammaTableCapacity(d), none = [CGGammaValue](repeating: 0, count: Int(size))
        var t = GammaTable(r: none, g: none, b: none), n: UInt32 = 0
        guard CGGetDisplayTransferByTable(d, size, &t.r, &t.g, &t.b, &n) == .success, n > 1 else { return nil }
        return GammaTable(r: Array(t.r.prefix(Int(n))), g: Array(t.g.prefix(Int(n))), b: Array(t.b.prefix(Int(n))))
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
