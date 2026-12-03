// Flick: Swish-like window gestures. Two-finger swipe on a window's title bar:
//   ← / →  half screen      ↑  maximize      ↓  restore (or minimize)
//   diagonal  quarter screen
import AppKit
import ApplicationServices
import ServiceManagement

// ponytail: fixed title-bar height; hit-test the AX element under the cursor if tall toolbars misfire
let titleBarHeight: CGFloat = 40
let swipeThreshold: CGFloat = 60   // points of finger travel before a swipe counts
let animationDuration: Double = 0.22   // window move animation; 0 = instant

enum Action { case left, right, maximize, restore, topLeft, topRight, bottomLeft, bottomRight }

/// dx > 0 = fingers moved right, dy > 0 = fingers moved down.
func classify(dx: CGFloat, dy: CGFloat) -> Action? {
    let ax = abs(dx), ay = abs(dy)
    guard max(ax, ay) >= swipeThreshold else { return nil }
    if ax > ay * 2 { return dx > 0 ? .right : .left }
    if ay > ax * 2 { return dy > 0 ? .restore : .maximize }
    switch (dx > 0, dy > 0) {
    case (false, false): return .topLeft
    case (true, false): return .topRight
    case (false, true): return .bottomLeft
    case (true, true): return .bottomRight
    }
}

/// `v` and the result use top-left-origin global coords (CG/AX).
func targetFrame(_ a: Action, in v: CGRect) -> CGRect? {
    let w = (v.width / 2).rounded(), h = (v.height / 2).rounded()
    switch a {
    case .left: return CGRect(x: v.minX, y: v.minY, width: w, height: v.height)
    case .right: return CGRect(x: v.minX + w, y: v.minY, width: v.width - w, height: v.height)
    case .maximize: return v
    case .topLeft: return CGRect(x: v.minX, y: v.minY, width: w, height: h)
    case .topRight: return CGRect(x: v.minX + w, y: v.minY, width: v.width - w, height: h)
    case .bottomLeft: return CGRect(x: v.minX, y: v.minY + h, width: w, height: v.height - h)
    case .bottomRight: return CGRect(x: v.minX + w, y: v.minY + h, width: v.width - w, height: v.height - h)
    case .restore: return nil
    }
}

/// Cocoa (bottom-left origin) <-> CG/AX (top-left origin). Same formula both ways.
func flip(_ r: CGRect) -> CGRect {
    CGRect(x: r.minX, y: NSScreen.screens[0].frame.height - r.maxY, width: r.width, height: r.height)
}

func visibleFrame(containing p: CGPoint) -> CGRect {
    let s = NSScreen.screens.first { flip($0.frame).contains(p) } ?? NSScreen.screens[0]
    return flip(s.visibleFrame)
}

// MARK: - Windows

struct Hit { let pid: pid_t; let id: CGWindowID; let frame: CGRect }

/// Topmost normal window under the point. CGWindowList needs no per-app messaging, so it is fast enough for the event tap.
func windowUnder(_ p: CGPoint) -> Hit? {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return nil }
    for w in list {
        guard let b = w[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: b), frame.contains(p),
              let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              (w[kCGWindowLayer as String] as? Int) == 0 else { continue }
        return Hit(pid: pid, id: w[kCGWindowNumber as String] as? CGWindowID ?? 0, frame: frame)
    }
    return nil
}

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ e: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

func axWindow(for hit: Hit) -> AXUIElement? {
    let app = AXUIElementCreateApplication(hit.pid)
    AXUIElementSetMessagingTimeout(app, 0.5)
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
          let wins = v as? [AXUIElement] else { return nil }
    return wins.first { var id: CGWindowID = 0; return _AXUIElementGetWindow($0, &id) == .success && id == hit.id }
        ?? wins.first { getFrame($0) == hit.frame }
}

func getFrame(_ w: AXUIElement) -> CGRect? {
    var p: CFTypeRef?, s: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &p) == .success,
          AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s) == .success else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt)
    AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

func setFrame(_ w: AXUIElement, _ r: CGRect, final: Bool) {
    var pt = r.origin, sz = r.size
    let size = AXValueCreate(.cgSize, &sz)!, pos = AXValueCreate(.cgPoint, &pt)!
    // final: size, position, size, so a move to another screen is not clamped by the old screen
    if final { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, size) }
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pos)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, size)
}

func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
           width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
}

/// Moves a window to a frame with an ease-out curve, stepping it through AX at 60 fps.
// ponytail: AX stepping, so heavy apps (Xcode, Chrome) may drop frames; set animationDuration = 0 if it stutters
final class WindowAnimator {
    private var timer: Timer?
    private var finish: (() -> Void)?

    func run(_ w: AXUIElement, from a: CGRect, to b: CGRect, pid: pid_t) {
        finish?()   // a new swipe completes the running animation instantly
        // Apps with AXEnhancedUserInterface (Chrome, Electron) animate each AX resize slowly; switch it off meanwhile.
        let app = AXUIElementCreateApplication(pid), eui = "AXEnhancedUserInterface" as CFString
        var v: CFTypeRef?
        let enhanced = AXUIElementCopyAttributeValue(app, eui, &v) == .success && (v as? Bool) == true
        if enhanced { AXUIElementSetAttributeValue(app, eui, kCFBooleanFalse) }
        finish = { [unowned self] in
            timer?.invalidate(); timer = nil; finish = nil
            setFrame(w, b, final: true)
            if enhanced { AXUIElementSetAttributeValue(app, eui, kCFBooleanTrue) }
        }
        guard animationDuration > 0 else { return finish!() }
        let start = CACurrentMediaTime()
        timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [unowned self] _ in
            let t = (CACurrentMediaTime() - start) / animationDuration
            if t >= 1 { finish?(); return }
            setFrame(w, lerp(a, b, CGFloat(1 - pow(1 - t, 3))), final: false)   // ease-out cubic
        }
        RunLoop.main.add(timer!, forMode: .common)
    }
}

// MARK: - Preview overlay

/// Frosted, accent-tinted rectangle that grows out of the window and glides between snap targets.
final class Preview {
    let win: NSWindow = {
        let w = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = true
        w.level = .floating; w.ignoresMouseEvents = true
        w.collectionBehavior = [.canJoinAllSpaces, .transient]
        let radius: CGFloat = 14
        let blur = NSVisualEffectView()
        blur.material = .hudWindow; blur.blendingMode = .behindWindow; blur.state = .active
        let d = radius * 2 + 1
        blur.maskImage = NSImage(size: NSSize(width: d, height: d), flipped: false) { r in
            NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill(); return true
        }
        blur.maskImage?.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        blur.maskImage?.resizingMode = .stretch
        let tint = NSView(); tint.wantsLayer = true
        tint.layer?.cornerRadius = radius
        tint.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.18).cgColor
        tint.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.9).cgColor
        tint.layer?.borderWidth = 2
        tint.autoresizingMask = [.width, .height]
        blur.addSubview(tint)
        w.contentView = blur
        tint.frame = blur.bounds
        return w
    }()
    private var current: CGRect?

    /// `origin`: the window's own frame, where the preview first grows from.
    func show(_ r: CGRect?, from origin: CGRect) {
        guard let r else { return hide() }
        guard r != current else { return }
        if current == nil {
            win.setFrame(flip(origin), display: false)
            win.alphaValue = 0
            win.orderFrontRegardless()
        }
        current = r
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)   // soft overshoot-free spring
            win.animator().setFrame(flip(r).insetBy(dx: 8, dy: 8), display: true)
            win.animator().alphaValue = 1
        }
    }

    func hide() {
        guard current != nil else { return }
        current = nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            win.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            if self?.current == nil { self?.win.orderOut(nil) }
        })
    }
}

// MARK: - Gesture tracking

final class Gestures {
    var tap: CFMachPort?
    var target: Hit?
    var dx: CGFloat = 0, dy: CGFloat = 0
    var swallowMomentum = false
    var saved: [CGWindowID: CGRect] = [:]   // frame before the first snap, for ↓ restore
    var lastAction: Action?
    let preview = Preview()
    let animator = WindowAnimator()

    func start() -> Bool {
        if tap != nil { return true }
        let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { _, type, event, ref in
            Unmanaged<Gestures>.fromOpaque(ref!).takeUnretainedValue().handle(type, event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    func preview(for a: Action?, _ hit: Hit) -> CGRect? {
        guard let a else { return nil }
        if a == .restore { return saved[hit.id] }
        return targetFrame(a, in: visibleFrame(containing: CGPoint(x: hit.frame.midX, y: hit.frame.midY)))
    }

    func handle(_ type: CGEventType, _ e: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(e)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if e.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0 { return swallowMomentum ? nil : pass }
        let phase = e.getIntegerValueField(.scrollWheelEventScrollPhase)
        if phase == 1 {   // began
            swallowMomentum = false
            dx = 0; dy = 0
            lastAction = nil
            target = windowUnder(e.location).flatMap { e.location.y - $0.frame.minY < titleBarHeight ? $0 : nil }
        }
        guard let hit = target else { return pass }   // mouse wheels have no phase and never set a target

        switch phase {
        case 1, 2:   // began, changed
            if let ns = NSEvent(cgEvent: e) {
                // normalize to finger direction regardless of "natural scrolling"
                let s: CGFloat = ns.isDirectionInvertedFromDevice ? 1 : -1
                dx += ns.scrollingDeltaX * s
                dy += ns.scrollingDeltaY * s
            }
            let a = classify(dx: dx, dy: dy)
            if a != lastAction, a != nil {   // trackpad "click" each time the target changes
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            lastAction = a
            preview.show(preview(for: a, hit), from: hit.frame)
        case 4:      // ended
            preview.hide()
            target = nil
            swallowMomentum = true
            if let a = classify(dx: dx, dy: dy) { DispatchQueue.main.async { self.perform(a, hit) } }
        default:     // cancelled
            preview.hide()
            target = nil
        }
        return nil
    }

    func perform(_ a: Action, _ hit: Hit) {
        guard let w = axWindow(for: hit) else { return NSSound.beep() }
        if a == .restore {
            if let old = saved.removeValue(forKey: hit.id) { animator.run(w, from: hit.frame, to: old, pid: hit.pid) }
            else { AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue) }   // native genie animation
            return
        }
        guard let r = preview(for: a, hit) else { return }
        if saved[hit.id] == nil { saved[hit.id] = hit.frame }
        animator.run(w, from: hit.frame, to: r, pid: hit.pid)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    let gestures = Gestures()
    var item: NSStatusItem!

    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Launch at login on first run only, so turning it off in the menu sticks.
        if !UserDefaults.standard.bool(forKey: "didSetUpLogin") {
            UserDefaults.standard.set(true, forKey: "didSetUpLogin")
            try? SMAppService.mainApp.register()
        }
        item.button?.image = NSImage(systemSymbolName: "rectangle.lefthalf.inset.filled.arrow.left", accessibilityDescription: "Flick")
        let menu = NSMenu()
        for line in ["Two-finger swipe on a window's title bar:", "← →  half screen", "↑  maximize",
                     "↓  restore size / minimize", "diagonal  quarter screen"] {
            menu.addItem(NSMenuItem(title: line, action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu

        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        waitForAccess()
    }

    func waitForAccess() {
        if AXIsProcessTrusted(), gestures.start() { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.waitForAccess() }
    }

    @objc func toggleLogin(_ sender: NSMenuItem) {
        let svc = SMAppService.mainApp
        do { if svc.status == .enabled { try svc.unregister() } else { try svc.register() } } catch { NSSound.beep() }
        sender.state = svc.status == .enabled ? .on : .off
    }
}

func selfTest() {
    precondition(classify(dx: 10, dy: 5) == nil)
    precondition(classify(dx: 200, dy: 10) == .right)
    precondition(classify(dx: -200, dy: 30) == .left)
    precondition(classify(dx: 5, dy: -150) == .maximize)
    precondition(classify(dx: 5, dy: 150) == .restore)
    precondition(classify(dx: -120, dy: -100) == .topLeft)
    precondition(classify(dx: 120, dy: 100) == .bottomRight)
    let v = CGRect(x: 0, y: 25, width: 1512, height: 920)
    precondition(targetFrame(.left, in: v) == CGRect(x: 0, y: 25, width: 756, height: 920))
    precondition(targetFrame(.right, in: v) == CGRect(x: 756, y: 25, width: 756, height: 920))
    precondition(targetFrame(.bottomRight, in: v) == CGRect(x: 756, y: 485, width: 756, height: 460))
    precondition(targetFrame(.maximize, in: v) == v)
    precondition(targetFrame(.restore, in: v) == nil)
    precondition(lerp(.zero, CGRect(x: 100, y: 50, width: 200, height: 400), 0.5) == CGRect(x: 50, y: 25, width: 100, height: 200))
    print("selftest ok")
}

if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
