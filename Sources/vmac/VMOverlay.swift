import AppKit
import VMacCore

/// Transparent layer above the VM's screen (PLAN.md §9):
/// - in view-only mode (`InputMode.api`) it swallows mouse input and shows a normal arrow cursor;
/// - shows a banner for the current input mode;
/// - while an agent sends input it draws a colored border, an "agent" badge and a ghost cursor where the
///   agent last clicked, fading out after a short idle period.
@MainActor
final class VMOverlayView: NSView {
    var inputMode: InputMode = .shared { didSet { window?.invalidateCursorRects(for: self); needsDisplay = true } }
    private var agentActive = false
    private var ghost: CGPoint?        // normalized (0…1 from the top left)
    private var fadeTask: Task<Void, Never>?
    private var hint: String?
    private var hintTask: Task<Void, Never>?

    override var isFlipped: Bool { true }   // guest coordinates have their origin at the top left
    override var isOpaque: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: input blocking

    override func hitTest(_ point: NSPoint) -> NSView? {
        inputMode.userInputAllowed ? nil : super.hitTest(point)
    }

    override func resetCursorRects() {
        if !inputMode.userInputAllowed { addCursorRect(bounds, cursor: .arrow) }
    }

    // Swallow everything that reaches us (only happens in view-only mode, see hitTest).
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func rightMouseUp(with event: NSEvent) {}
    override func rightMouseDragged(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func otherMouseUp(with event: NSEvent) {}
    override func otherMouseDragged(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func magnify(with event: NSEvent) {}
    override func rotate(with event: NSEvent) {}
    override func swipe(with event: NSEvent) {}
    override func smartMagnify(with event: NSEvent) {}
    override func pressureChange(with event: NSEvent) {}
    override var acceptsFirstResponder: Bool { false }

    // MARK: agent activity

    /// Called for every API input event. `norm` is where the agent pointed (0…1), if it was a pointer event.
    func noteAgentActivity(at norm: CGPoint?) {
        agentActive = true
        if let p = norm { ghost = p }
        needsDisplay = true
        fadeTask?.cancel()
        fadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled, let self else { return }
            self.agentActive = false
            self.ghost = nil
            self.needsDisplay = true
        }
    }

    /// A short message at the top of the view (e.g. how to leave fullscreen) that fades after `seconds`.
    /// Drawn on the host only: screenshots come from the guest framebuffer and never include it.
    func showHint(_ text: String, seconds: Double = 4) {
        hint = text
        needsDisplay = true
        hintTask?.cancel()
        hintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.hint = nil
            self.needsDisplay = true
        }
    }

    func clearHint() {
        hintTask?.cancel()
        hint = nil
        needsDisplay = true
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        let accent = NSColor.systemOrange

        if agentActive {
            accent.withAlphaComponent(0.9).setStroke()
            let border = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
            border.lineWidth = 3
            border.stroke()
            drawPill("agent", color: accent, at: .topRight)
        }

        if agentActive, let g = ghost {
            let p = CGPoint(x: g.x * bounds.width, y: g.y * bounds.height)
            let r: CGFloat = 11
            let ring = NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            accent.withAlphaComponent(0.25).setFill(); ring.fill()
            accent.setStroke(); ring.lineWidth = 2; ring.stroke()
            let dot = NSBezierPath(ovalIn: NSRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5))
            accent.setFill(); dot.fill()
        }

        if let hint { drawPill(hint, color: .black, at: .topCenter, size: 15) }

        switch inputMode {
        case .shared: break
        case .api: drawPill("View only · ⌃⌥⌘I to take control", color: .systemBlue, at: .bottomCenter)
        case .user: drawPill("Agent locked out", color: .systemGray, at: .bottomCenter)
        }
    }

    private enum Corner { case topRight, topCenter, bottomCenter }

    private func drawPill(_ text: String, color: NSColor, at corner: Corner, size fontSize: CGFloat = 12) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        let pad = CGSize(width: fontSize * 0.85, height: fontSize / 3)
        let w = size.width + pad.width * 2, h = size.height + pad.height * 2
        let origin: CGPoint
        switch corner {
        case .topRight: origin = CGPoint(x: bounds.maxX - w - 10, y: 10)
        case .topCenter: origin = CGPoint(x: bounds.midX - w / 2, y: 40)
        case .bottomCenter: origin = CGPoint(x: bounds.midX - w / 2, y: bounds.maxY - h - 12)
        }
        let rect = NSRect(origin: origin, size: CGSize(width: w, height: h))
        color.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: rect, xRadius: h / 2, yRadius: h / 2).fill()
        s.draw(at: CGPoint(x: rect.minX + pad.width, y: rect.minY + pad.height))
    }
}
