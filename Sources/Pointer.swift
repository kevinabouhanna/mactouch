import AppKit

// MARK: showing the pointer only while the mouse is used

/// On a touch screen the pointer is hidden while touching and once the mouse or trackpad has been still
/// for a few seconds; moving, clicking or scrolling with it shows the pointer at once. macOS hides it on
/// every display or none, so it is hidden only while it is on a touch screen: on any other it stays.
/// WindowServer counts hides per process, and shows the pointer again when the process ends.
let pointerIdleSecs = 3.0
var pointerHides = 0            // hides not yet balanced by a show
var lastHandActivity = now()
var lastInputWasTouch = false   // the keyboard's brightness keys act on the display used last

/// Lets an app that is not in front hide the pointer: a private WindowServer call, looked up at run
/// time. Without it hiding does nothing.
let pointerHidingAllowed: Bool = {
    let me = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
    guard let main = dlsym(me, "CGSMainConnectionID"), let set = dlsym(me, "CGSSetConnectionProperty") else { return false }
    typealias MainFn = @convention(c) () -> Int32
    typealias SetFn = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    let id = unsafeBitCast(main, to: MainFn.self)()
    return unsafeBitCast(set, to: SetFn.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
}()

/// A touch screen is connected and driven: only then does MacTouch hide the pointer or take keys.
func touchDisplay() -> CGDirectDisplayID? { cfg.paused || probe ? nil : touchDevices().lazy.compactMap(\.display).first }

/// macOS shows a hidden pointer again at times (another app comes to the front, the pointer crosses a
/// link), and cannot tell whether it is visible: so it is hidden again every second. Hides are kept to
/// a few by taking back the surplus, never the last one.
func hidePointer() {
    guard cfg.hidePointer, touchDisplay() != nil, pointerHidingAllowed else { return }
    CGDisplayHideCursor(CGMainDisplayID()); pointerHides += 1
    while pointerHides > 20 { CGDisplayShowCursor(CGMainDisplayID()); pointerHides -= 1 }
}
func showPointer() {
    while pointerHides > 0 { CGDisplayShowCursor(CGMainDisplayID()); pointerHides -= 1 }
}

/// Whether the pointer stays hidden, or is to be hidden now. Not every touch brings it to the touch screen
/// (the piano, a drawing, a swipe), and the mouse can take it away during one.
func pointerShouldHide(idle: Double, touching: Bool, buttonDown: Bool, onTouchScreen: Bool) -> Bool {
    onTouchScreen && (touching || !buttonDown && idle > pointerIdleSecs)
}
func pointerOnTouchScreen(_ at: CGPoint?, screens: [CGRect]) -> Bool { at.map { p in screens.contains { $0.contains(p) } } ?? false }

/// The displays touches go to: a touch screen that isn't paired yet touches the one the gestures use.
func touchedScreens() -> [CGRect] {
    let unpaired = activeDevice.map { $0.display == nil } ?? false
    return (touchDevices().compactMap(\.display) + (unpaired ? [targetDisplay()] : [])).map(CGDisplayBounds)
}

/// Hides or shows it for where it is now.
func updatePointer() {
    guard cfg.hidePointer, touchDisplay() != nil else { showPointer(); return }
    let down = [CGMouseButton.left, .right].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
    let here = pointerOnTouchScreen(CGEvent(source: nil)?.location, screens: touchedScreens())
    if pointerShouldHide(idle: now() - lastHandActivity, touching: lastN > 0, buttonDown: down, onTouchScreen: here) { hidePointer() }
    else if !here { showPointer() }
}

func handUsed() {   // the mouse or trackpad moved, clicked or scrolled
    lastHandActivity = now(); lastInputWasTouch = false
    showPointer()
}
func touchUsed() {
    lastInputWasTouch = true; lastHandActivity = -.infinity   // hidden until the mouse is used again
    hidePointer()
}

func startPointerHiding() {
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in updatePointer() }.tolerance = 0.3
}

// MARK: edge swipes: the auto-hidden Dock and menu bar

enum Reveal: String { case menuBar = "menu bar", dock = "Dock" }
let edgeZone = 24.0   // a swipe that starts this close to the edge, in points

/// A one-finger swipe in from the top edge shows the menu bar, one from the Dock's edge the Dock.
func edgeSwipe(from s: CGPoint, to p: CGPoint, in b: CGRect, dock: String) -> Reveal? {
    let dx = p.x - s.x, dy = p.y - s.y
    if s.y - b.minY <= edgeZone, dy > abs(dx) { return .menuBar }
    switch dock {
    case "left": return s.x - b.minX <= edgeZone && dx > abs(dy) ? .dock : nil
    case "right": return b.maxX - s.x <= edgeZone && -dx > abs(dy) ? .dock : nil
    default: return b.maxY - s.y <= edgeZone && -dy > abs(dx) ? .dock : nil
    }
}
func dockSide() -> String { UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") ?? "bottom" }

var revealing = false   // the pointer rests at the edge, holding the Dock or menu bar open

/// macOS shows them when the pointer is pushed against the edge, and keeps them while it stays there:
/// so the (hidden) pointer goes there, and stays until the next touch, or a few seconds.
func reveal(_ r: Reveal, from s: CGPoint) {
    let b = CGDisplayBounds(targetDisplay()), side = r == .menuBar ? "top" : dockSide()
    let x = min(max(s.x, b.minX + 60), b.maxX - 60), y = min(max(s.y, b.minY + 60), b.maxY - 60)   // clear of hot corners
    let (edge, inward): (CGPoint, CGVector) = switch side {
        case "top": (CGPoint(x: x, y: b.minY), CGVector(dx: 0, dy: 1))
        case "left": (CGPoint(x: b.minX, y: y), CGVector(dx: 1, dy: 0))
        case "right": (CGPoint(x: b.maxX - 1, y: y), CGVector(dx: -1, dy: 0))
        default: (CGPoint(x: x, y: b.maxY - 1), CGVector(dx: 0, dy: -1))
    }
    log("swipe in from the \(side) edge: \(r.rawValue)")
    revealing = true
    let seq = pressSeq, steps = 12
    for i in 0...steps {
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.02) {
            guard revealing, pressSeq == seq else { return }
            let away = Double(max(0, 4 - i)) * 8   // approach the edge, then keep pushing against it
            pushPointer(CGPoint(x: edge.x + inward.dx * away, y: edge.y + inward.dy * away), by: CGVector(dx: -inward.dx * 8, dy: -inward.dy * 8))
        }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 6) {   // nothing touched: let them hide again
        guard revealing, pressSeq == seq else { return }
        revealing = false
        if pointerHome != nil { returnPointer() } else { post(.mouseMoved, CGPoint(x: edge.x + inward.dx * 200, y: edge.y + inward.dy * 200)) }
    }
}
func pushPointer(_ p: CGPoint, by d: CGVector) {
    if recorded(.mouse(.mouseMoved)) { return }
    guard let e = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) else { return }
    e.setIntegerValueField(.mouseEventDeltaX, value: Int64(d.dx)); e.setIntegerValueField(.mouseEventDeltaY, value: Int64(d.dy))
    e.post(tap: .cghidEventTap)
}
