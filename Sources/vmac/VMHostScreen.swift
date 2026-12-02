import AppKit
import Foundation
import Virtualization
import VMacCore
import VMacPrivate

// Screen and input API (PLAN.md §10), served by the host process.
//
// Findings that shaped this (macOS 27.2 host and guest, checked live):
// - VZGraphicsDisplay's hidden screenshot call is a "restricted device" operation: without Apple's private
//   entitlement the VM service traps and the VM dies. So frames come from the IOSurface a
//   VZVirtualMachineView's framebuffer layer holds. That works without Screen Recording permission, but
//   the view has to be in an on-screen window: headless VMs get an invisible 1×1 pt capture window.
// - The hidden keyboard and pointer devices (_VZKeyboard, _VZScreenCoordinatePointingDevice) work with
//   the public entitlement. The pointer takes normalized coordinates (0…1, top-left origin); buttons are
//   a mask (1 left, 2 right, 4 middle). Events need short gaps or the guest coalesces them.
// - The guest may draw a framebuffer of a different size than the configured display (it picks its own
//   HiDPI mode), so pixel math uses the captured frame's size, never the config.
extension VMHost {
    enum Timing {
        static let settle: Duration = .milliseconds(80)      // after moving, before pressing
        static let hold: Duration = .milliseconds(80)        // button held during a click
        static let between: Duration = .milliseconds(70)     // between clicks of a double click
        static let keyGap: Duration = .milliseconds(20)
        static let afterAction: Duration = .milliseconds(350) // before a screenshotAfter
        static let firstFrame: Duration = .seconds(15)
        static let captureIdle: Duration = .seconds(15)       // headlessFrames auto: release frames after this
    }

    // MARK: routing

    func screenHandle(_ req: HTTPRequest) async throws -> HTTPResponse? {
        switch (req.method, req.path) {
        case ("GET", "/v1/screen"):         return try await screenshotResponse(req.query)
        case ("GET", "/v1/screen/size"):    return .json(try await screenSize())
        case ("GET", "/v1/screen/text"):    return .json(try await screenText(req.query))
        case ("GET", "/v1/screen/find"):    return .json(try await screenFind(req.query))
        case ("POST", "/v1/screen/wait"):   return .json(try await screenWait(req.json(WaitRequest.self)))
        case ("POST", "/v1/input/pointer"): let r = try req.json(PointerRequest.self); try await pointer(r); return try await inputReply(r.screenshotAfter)
        case ("POST", "/v1/input/scroll"):  let r = try req.json(ScrollRequest.self); try await scroll(r); return try await inputReply(r.screenshotAfter)
        case ("POST", "/v1/input/key"):     let r = try req.json(KeyRequest.self); try await keys(r); return try await inputReply(r.screenshotAfter)
        case ("POST", "/v1/input/type"):    let r = try req.json(TypeRequest.self); try await typeText(r); return try await inputReply(r.screenshotAfter)
        case ("POST", "/v1/input/batch"):   let r = try req.json(BatchRequest.self); try await batch(r); return try await inputReply(r.screenshotAfter)
        default: return nil
        }
    }

    // MARK: frames

    /// Puts an invisible VM view on screen so frames flow even with no window (PLAN.md §9 headless mode).
    func startCapture() {
        guard captureView == nil else { return }
        let v = VZVirtualMachineView()
        v.virtualMachine = runner.vm
        v.automaticallyReconfiguresDisplay = false   // never let this view resize the guest
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless],
                         backing: .buffered, defer: false)
        w.contentView = v
        w.alphaValue = 0
        w.ignoresMouseEvents = true
        w.hasShadow = false
        w.isExcludedFromWindowsMenu = true
        w.level = .floating                          // stays "visible" (unoccluded) so frames keep coming
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        w.orderFrontRegardless()
        captureView = v
        captureWindow = w
    }

    /// Takes the invisible capture view down again, so a headless VM nobody is looking at stops delivering
    /// frames to this process (PLAN.md §12b R4, `performance.headlessFrames: auto`).
    func stopCapture() {
        guard let w = captureWindow else { return }
        w.orderOut(nil)
        captureView?.virtualMachine = nil
        w.contentView = nil
        captureView = nil
        captureWindow = nil
    }

    /// Called on every frame request: keeps the capture view up while a screen API client is active and
    /// schedules its release once requests stop (auto mode only).
    func noteScreenUse() {
        lastScreenUse = ContinuousClock.now
        guard cfg.performance.headlessFrames == .auto, captureReleaseTask == nil else { return }
        captureReleaseTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if ContinuousClock.now - self.lastScreenUse >= Timing.captureIdle {
                    self.stopCapture()
                    self.captureReleaseTask = nil
                    return
                }
            }
        }
    }

    private func framebufferLayer(_ view: NSView) -> CALayer? {
        if String(describing: Swift.type(of: view)) == "_VZFramebufferView" { return view.layer }
        for s in view.subviews { if let l = framebufferLayer(s) { return l } }
        return nil
    }

    private func latestSurface() -> IOSurfaceRef? {
        // The user's window (when shown) and the capture view both see every frame; prefer the former.
        for view in [window?.isVisible == true ? vmView : nil, captureView].compactMap({ $0 }) {
            if let c = framebufferLayer(view)?.contents, CFGetTypeID(c as CFTypeRef) == IOSurfaceGetTypeID() {
                return (c as! IOSurfaceRef)
            }
        }
        return nil
    }

    /// The guest's current frame at full resolution.
    func currentFrame() async throws -> CGImage {
        guard cfg.graphics == .metal else { throw VMacError(.usage, "this VM has graphics: none, so there's no screen") }
        guard hasGUI else {
            throw VMacError(.usage, "screenshots need the VM's host process to run in a GUI login session",
                            hint: "start the VM from Terminal on the Mac itself (not over SSH)")
        }
        guard state == "running" || state == "paused" else { throw VMacError(.wrongState, "\(cfg.name) is \(state)") }
        noteScreenUse()
        if captureView == nil && window?.isVisible != true { startCapture() }   // a visible window has the frames already
        let deadline = ContinuousClock.now + Timing.firstFrame
        while true {
            if let s = latestSurface(), let img = SurfaceImage.cgImage(from: s) {
                frameCounter += 1
                return img
            }
            guard ContinuousClock.now < deadline else {
                throw VMacError(.timeout, "no frame from the guest display yet", hint: "the guest may still be booting; try again in a few seconds")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Current frame size in pixels (from the last frame, captured if needed).
    func frameSize() async throws -> CGSize {
        if let s = latestSurface() { return CGSize(width: IOSurfaceGetWidth(s), height: IOSurfaceGetHeight(s)) }
        let f = try await currentFrame()
        return CGSize(width: f.width, height: f.height)
    }

    func mapper() async throws -> CoordMapper {
        let size = try await frameSize()
        return CoordMapper(frame: size, shotScale: shotScale)
    }

    struct ShotOptions {
        var format = ScreenDefaults.format
        var maxWidth: Int? = ScreenDefaults.maxWidth
        var quality = ScreenDefaults.quality
        var region: CGRect?        // in `space` units
        var space = CoordSpace.shot
        /// A thumbnail for a viewer (the settings window): doesn't change the "shot" scale agents rely on.
        var preview = false

        init(_ q: [String: String] = [:]) throws {
            preview = q["preview"] == "1" || q["preview"] == "true"
            if let f = q["format"] {
                guard let v = ImageFormat(rawValue: f.lowercased() == "jpg" ? "jpeg" : f.lowercased()) else { throw VMacError(.usage, "format must be png or jpeg") }
                format = v
            }
            if let w = q["maxWidth"] ?? q["max_width"] {
                guard let v = Int(w), v >= 0 else { throw VMacError(.usage, "maxWidth must be a number of pixels (0 = full size)") }
                maxWidth = v == 0 ? nil : v
            }
            if q["full"] == "1" || q["full"] == "true" { maxWidth = nil }
            if let s = q["quality"] {
                guard let v = Double(s), v > 0, v <= 100 else { throw VMacError(.usage, "quality is 1–100") }
                quality = v > 1 ? v / 100 : v
            }
            if let s = q["space"] {
                guard let v = CoordSpace(rawValue: s) else { throw VMacError(.usage, "space must be shot, px or norm") }
                space = v
            }
            if let r = q["region"] { region = try parseRegion(r) }
        }
    }

    /// Takes a screenshot; a full-screen one also sets the "shot" coordinate space to its scale.
    func screenshot(_ o: ShotOptions) async throws -> (Data, ShotInfo) {
        let frame = try await currentFrame()
        let size = CGSize(width: frame.width, height: frame.height)
        var img = frame
        if let r = o.region {
            let m = CoordMapper(frame: size, shotScale: shotScale)
            let o0 = try m.toPx(r.origin, from: o.space), o1 = try m.toPx(CGPoint(x: r.maxX, y: r.maxY), from: o.space)
            guard let c = ImageCodec.cropped(frame, to: CGRect(x: o0.x, y: o0.y, width: o1.x - o0.x, height: o1.y - o0.y)) else {
                throw VMacError(.usage, "region is empty or off screen")
            }
            img = c
        }
        let scaled = ImageCodec.scaled(img, maxWidth: o.maxWidth)
        let scale = Double(scaled.width) / Double(img.width)
        if o.region == nil && !o.preview { shotScale = scale }
        let data = try ImageCodec.encode(scaled, format: o.format, quality: o.quality)
        let info = ShotInfo(width: scaled.width, height: scaled.height, frameWidth: frame.width, frameHeight: frame.height,
                            scale: scale, frameId: frameCounter, format: o.format.rawValue)
        return (data, info)
    }

    func screenshotResponse(_ q: [String: String]) async throws -> HTTPResponse {
        let (data, info) = try await screenshot(try ShotOptions(q))
        return HTTPResponse(status: 200, contentType: ImageFormat(rawValue: info.format)!.mime, body: data, headers: info.headers)
    }

    func screenSize() async throws -> ScreenSize {
        let m = try await mapper()
        let shot = m.size(in: .shot)
        var s = ScreenSize(frameWidth: Int(m.frame.width), frameHeight: Int(m.frame.height),
                           shotWidth: Int(shot.width), shotHeight: Int(shot.height), shotScale: m.shotScale)
        if let d = display as? VZMacGraphicsDisplay, d.pixelsPerInch > 0 {
            // Points are what guest apps lay out in; HiDPI guests draw 2 px per point.
            let hidpi = m.frame.width >= 2000 || d.pixelsPerInch >= 160
            s.pointsWidth = Int(m.frame.width) / (hidpi ? 2 : 1)
            s.pointsHeight = Int(m.frame.height) / (hidpi ? 2 : 1)
        }
        return s
    }

    var display: VZGraphicsDisplay? { runner.vm.graphicsDevices.first?.displays.first }

    // MARK: OCR

    func recognize(_ q: [String: String]) async throws -> ([OCR.Line], CoordMapper, CoordSpace) {
        let frame = try await currentFrame()
        let m = CoordMapper(frame: CGSize(width: frame.width, height: frame.height), shotScale: shotScale)
        var space = CoordSpace.shot
        if let s = q["space"] { guard let v = CoordSpace(rawValue: s) else { throw VMacError(.usage, "space must be shot, px or norm") }; space = v }
        var regionPx: CGRect?
        if let r = q["region"] {
            let rr = try parseRegion(r)
            let a = try m.toPx(rr.origin, from: space), b = try m.toPx(CGPoint(x: rr.maxX, y: rr.maxY), from: space)
            regionPx = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
        }
        let lines = try await ocr(frame, region: regionPx)
        return (lines, m, space)
    }

    /// Runs Vision on its own serial queue (it blocks for a while; keep it off the Swift task pool).
    func ocr(_ frame: CGImage, region: CGRect? = nil) async throws -> [OCR.Line] {
        let t0 = ContinuousClock.now
        let lines: [OCR.Line] = try await withCheckedThrowingContinuation { cont in
            Self.ocrQueue.async {
                do { cont.resume(returning: try OCR.recognize(frame, region: region)) } catch { cont.resume(throwing: error) }
            }
        }
        let ms = (ContinuousClock.now - t0) / .milliseconds(1)
        if ms > 3000 { log("OCR took \(Int(ms)) ms (\(lines.count) lines)") }
        return lines
    }
    static let ocrQueue = DispatchQueue(label: "vmac.ocr", qos: .userInitiated)

    func screenText(_ q: [String: String]) async throws -> TextReply {
        let (lines, m, space) = try await recognize(q)
        let items = lines.map { TextItem(text: $0.text, confidence: $0.confidence, box: m.rect($0.box, to: space)) }
        return TextReply(space: space, items: items, frameId: frameCounter)
    }

    func screenFind(_ q: [String: String]) async throws -> TextReply {
        guard let text = q["text"], !text.isEmpty else { throw VMacError(.usage, "missing text to find") }
        let (lines, m, space) = try await recognize(q)
        let items = OCR.find(text, in: lines).map { TextItem(text: $0.text, confidence: $0.confidence, box: m.rect($0.box, to: space)) }
        return TextReply(space: space, items: items, frameId: frameCounter)
    }

    func screenWait(_ r: WaitRequest) async throws -> WaitReply {
        let modes = [r.text != nil, r.gone != nil, r.stableMs != nil, r.change == true, r.desktop == true].filter { $0 }.count
        guard modes == 1 else { throw VMacError(.usage, "wait for exactly one of: text, gone, stableMs, change, desktop") }
        let settleMs = r.desktop == true ? 1500 : r.stableMs
        let timeout = Duration.milliseconds(max(100, r.timeoutMs ?? 30_000))
        let start = ContinuousClock.now
        func elapsed() -> Int { Int((ContinuousClock.now - start) / .milliseconds(1)) }
        var first: FrameSignature?
        var last: FrameSignature?
        var stableSince = ContinuousClock.now
        var reply: WaitReply?
        while reply == nil {
            let frame = try await currentFrame()
            if let t = r.text ?? r.gone {
                let lines = try await ocr(frame)
                let hits = OCR.find(t, in: lines)
                if r.text != nil, let h = hits.first {
                    let m = CoordMapper(frame: CGSize(width: frame.width, height: frame.height), shotScale: shotScale)
                    reply = WaitReply(ok: true, waitedMs: elapsed(), match: TextItem(text: h.text, confidence: h.confidence, box: m.rect(h.box, to: .shot)))
                } else if r.gone != nil, hits.isEmpty {
                    reply = WaitReply(ok: true, waitedMs: elapsed())
                }
            } else if let sig = FrameSignature(frame) {
                if first == nil { first = sig }
                if r.change == true, sig.difference(first!) > 0.005 { reply = WaitReply(ok: true, waitedMs: elapsed()) }
                if let ms = settleMs {
                    // For `desktop`, the static boot progress screen doesn't count as settled.
                    if r.desktop == true, sig.looksLikeBootScreen { stableSince = ContinuousClock.now }
                    if let l = last, sig.difference(l) > 0.002 { stableSince = ContinuousClock.now }
                    if ContinuousClock.now - stableSince >= .milliseconds(ms) { reply = WaitReply(ok: true, waitedMs: elapsed()) }
                }
                last = sig
            }
            if reply != nil { break }
            guard ContinuousClock.now - start < timeout else {
                let what = r.text.map { "\"\($0)\" to appear" } ?? r.gone.map { "\"\($0)\" to disappear" }
                    ?? (r.change == true ? "the screen to change" : r.desktop == true ? "the desktop" : "the screen to settle")
                throw VMacError(.timeout, "timed out after \(elapsed()) ms waiting for \(what)")
            }
            try await Task.sleep(for: r.text != nil || r.gone != nil ? .milliseconds(300) : .milliseconds(150))
        }
        if r.screenshotAfter == true {
            let (data, info) = try await screenshot(ShotOptions())
            reply!.screenshot = data.base64EncodedString(); reply!.shot = info
        }
        return reply!
    }

    // MARK: pointer

    private func sendPointer(_ n: CGPoint, buttons: Int) throws {
        do { try VMPrivate.sendPointer(at: n, buttons: VMPButtons(rawValue: buttons), toVM: runner.vm) }
        catch { throw VMacError(.virtualization, error.localizedDescription) }
        pointerNorm = n
        heldButtons = buttons
    }

    func pointer(_ r: PointerRequest) async throws {
        let m = try await mapper()
        let n = try m.toNorm(CGPoint(x: r.x, y: r.y), from: r.space ?? .shot)
        try admitAPIInput(at: n)
        let mask = (r.button ?? .left).mask
        let mods = try (r.modifiers ?? []).map { s -> Modifier in
            guard let m = Modifier.aliases[s.lowercased()] else { throw VMacError(.usage, "unknown modifier \"\(s)\"") }
            return m
        }
        for mod in mods { try sendKey(mod.keyCode, down: true); try await Task.sleep(for: Timing.keyGap) }
        defer { for mod in mods.reversed() { try? sendKey(mod.keyCode, down: false) } }

        switch r.action {
        case .move:
            try sendPointer(n, buttons: heldButtons)
        case .down:
            try sendPointer(n, buttons: heldButtons)
            try await Task.sleep(for: Timing.settle)
            try sendPointer(n, buttons: heldButtons | mask)
        case .up:
            try sendPointer(n, buttons: heldButtons & ~mask)
        case .click:
            let count = min(3, max(1, r.count ?? 1))
            try sendPointer(n, buttons: 0)
            try await Task.sleep(for: Timing.settle)
            for i in 0..<count {
                if i > 0 { try await Task.sleep(for: Timing.between) }
                try sendPointer(n, buttons: mask)
                try await Task.sleep(for: Timing.hold)
                try sendPointer(n, buttons: 0)
            }
        case .drag:
            guard let tx = r.toX, let ty = r.toY else { throw VMacError(.usage, "drag needs toX and toY") }
            let end = try m.toNorm(CGPoint(x: tx, y: ty), from: r.space ?? .shot)
            try sendPointer(n, buttons: 0)
            try await Task.sleep(for: Timing.settle)
            try sendPointer(n, buttons: mask)
            try await Task.sleep(for: .milliseconds(120))   // let the guest notice a press before motion
            let steps = 20
            for i in 1...steps {
                let t = Double(i) / Double(steps)
                try sendPointer(CGPoint(x: n.x + (end.x - n.x) * t, y: n.y + (end.y - n.y) * t), buttons: mask)
                try await Task.sleep(for: .milliseconds(16))
            }
            try await Task.sleep(for: Timing.hold)
            try sendPointer(end, buttons: 0)
            overlay?.noteAgentActivity(at: end)
        }
    }

    func scroll(_ r: ScrollRequest) async throws {
        var at: CGPoint?
        if let x = r.x, let y = r.y {
            at = try await mapper().toNorm(CGPoint(x: x, y: y), from: r.space ?? .shot)
        } else if (r.x == nil) != (r.y == nil) {
            throw VMacError(.usage, "give both x and y, or neither")
        }
        try admitAPIInput(at: at ?? pointerNorm)
        if let at {
            try sendPointer(at, buttons: heldButtons)
            try await Task.sleep(for: Timing.settle)
        }
        // One wheel event per line; positive dy reveals content further down (wheel turned towards you).
        let dx = r.dx ?? 0, dy = r.dy ?? 0
        let n = Int(max(abs(dx), abs(dy)).rounded(.up))
        guard n > 0 else { throw VMacError(.usage, "scroll needs dx or dy") }
        guard n <= 200 else { throw VMacError(.usage, "scroll at most 200 lines at a time") }
        let stepX = -dx / Double(n) * Self.pointsPerLine, stepY = -dy / Double(n) * Self.pointsPerLine
        for _ in 0..<n {
            do { try VMPrivate.sendScrollDX(stepX, dy: stepY, phase: 0, momentum: 0, toVM: runner.vm) }
            catch { throw VMacError(.virtualization, error.localizedDescription) }
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    // Measured on a macOS 27 guest: a delta of 10 moved ~8 text lines in TextEdit, so ~1.25 per line.
    static let pointsPerLine = 1.25

    // MARK: keyboard

    func sendKey(_ code: UInt16, down: Bool) throws {
        do { try VMPrivate.sendKeyCode(code, down: down, toVM: runner.vm) }
        catch { throw VMacError(.virtualization, error.localizedDescription) }
    }

    func press(_ chord: KeyChord) async throws {
        for m in chord.modifiers { try sendKey(m.keyCode, down: true); try await Task.sleep(for: Timing.keyGap) }
        if let k = chord.keyCode {
            try sendKey(k, down: true)
            try await Task.sleep(for: .milliseconds(30))
            try sendKey(k, down: false)
            try await Task.sleep(for: Timing.keyGap)
        }
        for m in chord.modifiers.reversed() { try sendKey(m.keyCode, down: false); try await Task.sleep(for: Timing.keyGap) }
    }

    func keys(_ r: KeyRequest) async throws {
        guard !r.keys.isEmpty else { throw VMacError(.usage, "no keys given") }
        let chords = try r.keys.map { try KeyChord.parse($0, layout: keyLayout) }   // validate all before sending any
        try admitAPIInput(at: nil)
        for c in chords { try await press(c) }
    }

    func typeText(_ r: TypeRequest) async throws {
        guard !r.text.isEmpty else { return }
        try admitAPIInput(at: nil)
        let delay = Duration.milliseconds(max(0, min(1000, r.delayMs ?? 15)))
        let plan = keyLayout.plan(r.text)
        // Anything the keyboard can't type → paste the whole text at once. Several pastes in a row race: a
        // busy guest handles the queued ⌘Vs after the clipboard already holds the last piece (P6 QA:
        // "— ü ï ✓" all came out as "✓").
        if plan.contains(where: { if case .paste = $0 { return true }; return false }) {
            try await paste(r.text)
            overlay?.noteAgentActivity(at: nil)
            return
        }
        for step in plan {
            switch step {
            case .stroke(let s):
                try await press(KeyChord(modifiers: s.modifiers, keyCode: s.keyCode))
                try await Task.sleep(for: delay)
            case .paste(let text):
                try await paste(text)
            }
            overlay?.noteAgentActivity(at: nil)
        }
    }

    /// Types what the keyboard layout can't (emoji, other scripts) through the guest clipboard and ⌘V.
    /// The text stays on the guest clipboard afterwards: restoring the old contents raced the guest's own
    /// handling of ⌘V on a busy host and lost the paste.
    func paste(_ text: String) async throws {
        guard let ssh = guestSSH() else {
            throw VMacError(.guestUnreachable, "can't type \"\(text)\": it needs the guest clipboard, which needs SSH (network: vmac or nat)")
        }
        let set = await Task.detached { try? ssh.run("LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 pbcopy", input: Data(text.utf8)) }.value
        guard set?.status == 0 else { throw VMacError(.guestUnreachable, "couldn't set the guest clipboard: \(set?.stderr ?? "SSH failed")") }
        let v = keyLayout.stroke(for: "v") ?? KeyLayout.usDefault.stroke(for: "v")!   // the US table always has "v"
        try await press(KeyChord(modifiers: [.command], keyCode: v.keyCode))
        try await Task.sleep(for: .milliseconds(600))   // let the app paste before the next clipboard change
    }

    func guestSSH() -> GuestSSH? {
        guard let creds = try? Credentials.load(bundle) else { return nil }
        return GuestSSH.endpoint(bundle, cfg, username: creds.username)
    }

    /// The guest's address as status shows it (with `network: vmac`, once it took its DHCP lease).
    func guestIP() -> String? {
        if let r = runner?.router { return r.status().leased ? NetRouter.guestIP.description : nil }
        return cfg.network.mode == .nat ? GuestNet.ipAddress(forMAC: cfg.network.mac) : nil
    }

    // MARK: batch

    func batch(_ r: BatchRequest) async throws {
        guard !r.steps.isEmpty else { throw VMacError(.usage, "batch has no steps") }
        guard r.steps.count <= 200 else { throw VMacError(.usage, "at most 200 steps per batch") }
        for (i, s) in r.steps.enumerated() {
            let set = [s.pointer != nil, s.scroll != nil, s.key != nil, s.type != nil, s.wait != nil, s.sleepMs != nil].filter { $0 }.count
            guard set == 1 else { throw VMacError(.usage, "batch step \(i + 1) must have exactly one action") }
        }
        for (i, s) in r.steps.enumerated() {
            do {
                if let p = s.pointer { try await pointer(p) }
                else if let sc = s.scroll { try await scroll(sc) }
                else if let k = s.key { try await keys(k) }
                else if let t = s.type { try await typeText(t) }
                else if let w = s.wait { _ = try await screenWait(w) }
                else if let ms = s.sleepMs { try await Task.sleep(for: .milliseconds(max(0, min(60_000, ms)))) }
            } catch let e as VMacError {
                throw VMacError(e.kind, "batch step \(i + 1) (\(s.kind)): \(e.message)", hint: e.hint)
            }
        }
    }

    func inputReply(_ screenshotAfter: Bool?) async throws -> HTTPResponse {
        guard screenshotAfter == true else { return .json(InputReply()) }
        try await Task.sleep(for: Timing.afterAction)
        let (data, info) = try await screenshot(ShotOptions())
        return .json(InputReply(screenshot: data.base64EncodedString(), shot: info))
    }
}
