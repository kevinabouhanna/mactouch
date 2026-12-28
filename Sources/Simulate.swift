import AppKit

// MARK: --touch

/// A made-up finger, for testing gestures with no touch screen: on the display cfg.display names (add
/// --display=main), from x1,y1 to x2,y2 in points from its top left, after resting for hold seconds,
/// over move seconds. The same code as a real touch recognises it and posts its events.
func runTouch(_ spec: String) -> Never {
    let v = spec.split(separator: ",").compactMap { Double($0) }
    guard v.count >= 4 else { fail("--touch=x1,y1,x2,y2[,hold[,move]]") }
    let hold = v.count > 4 ? v[4] : 0.05, move = v.count > 5 ? v[5] : 0.5
    NSApplication.shared.setActivationPolicy(.accessory); NSApp.finishLaunching()
    let b = CGDisplayBounds(targetDisplay())
    func finger(_ f: Double) {
        slots = [1: Slot(tip: true, x: Axis(v: (v[0] + (v[2] - v[0]) * f) / b.width), y: Axis(v: (v[1] + (v[3] - v[1]) * f) / b.height))]
        commit()
    }
    let step = 0.011, start = now()   // about a real panel's report rate
    while now() - start < hold { finger(0); RunLoop.main.run(until: Date(timeIntervalSinceNow: step)) }
    let moving = now()
    if v[0] != v[2] || v[1] != v[3] {
        while now() - moving < move { finger((now() - moving) / move); RunLoop.main.run(until: Date(timeIntervalSinceNow: step)) }
        for _ in 0..<3 { finger(1); RunLoop.main.run(until: Date(timeIntervalSinceNow: step)) }
    }
    slots = [:]; commit()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 1.5))   // momentum, and the pointer's return
    exit(0)
}
