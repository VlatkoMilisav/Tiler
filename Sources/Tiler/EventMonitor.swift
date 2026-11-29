import AppKit
import CoreGraphics

/// Tracks global mouse/keyboard events and drives the grid overlay / window snapping.
///
/// State machine:
///   idle → (leftMouseDown) → dragging
///   dragging → (modifier key) → gridActive
///   gridActive → (mouseMoved / leftMouseDragged) → update selection
///   gridActive → (leftMouseUp) → snap + idle
class EventMonitor {
    private enum State {
        case idle
        case dragging
        case gridActive(window: AXUIElement?)
    }

    private var state: State = .idle
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let grid: GridWindowController
    private var capturedWindow: AXUIElement?
    private var lastMovedFrame: CGRect?
    private let mover = LiveMover()
    private var lastMousePoint: CGPoint?

    /// Marks the mouse-up Tiler posts to end the window server's drag.
    private static let syntheticTag: Int64 = 0x54494C52

    init(gridWindowController: GridWindowController) {
        self.grid = gridWindowController
    }

    func start() {
        guard eventTap == nil else { return }

        let eventMask: CGEventMask =
            (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.leftMouseDragged.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue)

        eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, type, event, refcon in
                let monitor = Unmanaged<EventMonitor>.fromOpaque(refcon!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    tilerLog.error("event tap disabled (\(type.rawValue)), re-enabling")
                    if let tap = monitor.eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
                    return Unmanaged.passUnretained(event)
                }
                if monitor.handle(type: type, event: event) { return nil }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let tap = eventTap else { return }
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        NotificationCenter.default.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.restartIfNeeded()
        }
    }

    private func restartIfNeeded() {
        guard let tap = eventTap else {
            stop()
            start()
            return
        }
        if !CGEvent.tapIsEnabled(tap: tap) {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self, name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        runLoopSource = nil
        state = .idle
        capturedWindow = nil
        lastMovedFrame = nil
    }

    // MARK: - Event dispatch

    /// Returns true when the event is consumed and must not reach other apps.
    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticTag { return false }
        // NSEvent.mouseLocation goes stale once drags are swallowed, so track the
        // pointer from mouse events. Key and flag events don't carry a reliable
        // cursor position (the y axis can come back mirrored), so they use the
        // last mouse position. Quartz is top-left origin, AppKit bottom-left.
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged, .mouseMoved, .rightMouseDown:
            lastMousePoint = CGPoint(x: event.location.x,
                                     y: (NSScreen.screens.first?.frame.height ?? 0) - event.location.y)
        default:
            break
        }
        let point = lastMousePoint ?? NSEvent.mouseLocation

        switch type {
        case .leftMouseDown:
            state = .dragging
            return false

        case .leftMouseUp:
            if case .gridActive = state {
                snapAndReset()
                // The window server already got Tiler's mouse-up when the grid opened.
                return true
            }
            state = .idle
            capturedWindow = nil
            return false

        case .flagsChanged:
            let mod = Settings.activationModifier
            guard mod != .rightClick, mod != .space else { return false }
            let flags = NSEvent.ModifierFlags(rawValue: UInt(event.flags.rawValue))
            guard flags.contains(mod.flags) else { return false }
            switch state {
            case .dragging:
                activateGrid(at: point)
            case .gridActive:
                grid.setStartCell(at: point)
            case .idle:
                break
            }
            return false

        case .rightMouseDown:
            guard Settings.activationModifier == .rightClick else { return false }
            return toggleGrid(at: point)

        case .keyDown:
            guard Settings.activationModifier == .space,
                  event.getIntegerValueField(.keyboardEventKeycode) == 49 else { return false }
            if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 {
                // Swallow held-Space repeats while Tiler owns the drag.
                if case .idle = state { return false }
                return true
            }
            return toggleGrid(at: point)

        case .mouseMoved, .leftMouseDragged:
            guard case .gridActive(let window) = state else { return false }
            grid.updateEndCell(at: point)
            if !grid.isConstrained,
               grid.isMultiCellSelection,
               let win = window,
               let frame = grid.selectedWindowFrame(),
               frame != lastMovedFrame {
                lastMovedFrame = frame
                mover.move(win, to: frame)
            }
            // Keep drags away from the app: while the window server is still dragging
            // the window, it overrides Tiler's frame changes until the mouse comes up.
            return type == .leftMouseDragged

        default:
            return false
        }
    }

    /// Space / right-click: opens the grid while dragging, closes it while open.
    private func toggleGrid(at point: CGPoint) -> Bool {
        switch state {
        case .dragging:
            activateGrid(at: point)
            return true
        case .gridActive:
            grid.hide()
            state = .dragging
            lastMovedFrame = nil
            return true
        case .idle:
            return false
        }
    }

    // MARK: - Private

    private func activateGrid(at mousePos: CGPoint) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mousePos) }) else { return }
        // Prefer the window under the cursor — this correctly identifies which of
        // multiple same-app windows the user is dragging. Fall back to the
        // focused window if the cursor has already drifted off the window.
        let window = WindowMover.windowElement(at: mousePos) ?? frontmostFocusedWindow()
        capturedWindow = window
        let minSize = window.flatMap { WindowMover.minimumSize(of: $0) }
        grid.show(on: screen)
        grid.setWindowMinSize(minSize)
        grid.setStartCell(at: mousePos)
        state = .gridActive(window: window)
        endSystemDrag()
    }

    /// Ends the title-bar drag when the grid opens. Otherwise the window server
    /// still owns the drag and, on the real mouse-up, moves the window to where
    /// the drag would have ended, undoing the snap.
    private func endSystemDrag() {
        let location = CGEvent(source: nil)?.location ?? .zero
        guard let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                               mouseCursorPosition: location, mouseButton: .left) else { return }
        up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        up.post(tap: .cgSessionEventTap)
    }

    private func frontmostFocusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(axApp, "AXEnhancedUserInterface" as CFString, true as CFTypeRef)
        var win: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &win) == .success,
              let w = win as! AXUIElement? else { return nil }
        return w
    }

    private func snapAndReset() {
        guard case .gridActive(let window) = state else { return }

        if let win = window, let frame = grid.selectedWindowFrame() {
            if AXIsProcessTrusted() {
                mover.move(win, to: frame)
            } else {
                // Permissions were revoked (e.g. after a reinstall). Re-prompt so
                // the user knows to re-grant in System Settings → Accessibility.
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
                AXIsProcessTrustedWithOptions(opts as CFDictionary)
            }
        }

        grid.hide()
        state = .idle
        capturedWindow = nil
        lastMovedFrame = nil
    }
}
