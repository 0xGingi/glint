import AppKit
import ScreenCaptureKit
import SwiftUI
import Vision

struct GlintError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

// MARK: - ScreenCaptureKit wrappers

enum Capture {
    static func content() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    /// Whole display minus Glint's own windows (borders, HUDs, overlays), except `including`.
    static func filter(_ screen: NSScreen, _ c: SCShareableContent, including: [CGWindowID] = []) throws -> SCContentFilter {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        guard let display = c.displays.first(where: { $0.displayID == id }) else { throw GlintError("Display not found") }
        let me = c.applications.filter { $0.processID == getpid() }
        return SCContentFilter(display: display, excludingApplications: me, exceptingWindows: c.windows.filter { including.contains($0.windowID) })
    }

    /// `rect` is in the screen's points, origin top-left.
    static func shoot(screen: NSScreen, rect: CGRect? = nil) async throws -> CGImage {
        let cfg = SCStreamConfiguration()
        let r = rect ?? CGRect(origin: .zero, size: screen.frame.size)
        if rect != nil { cfg.sourceRect = r }
        cfg.width = Int(r.width * screen.backingScaleFactor)
        cfg.height = Int(r.height * screen.backingScaleFactor)
        cfg.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter(screen, content()), configuration: cfg)
    }

    static func shoot(windowID: CGWindowID) async throws -> (CGImage, CGFloat) {
        guard let w = try await content().windows.first(where: { $0.windowID == windowID }) else { throw GlintError("Window is gone") }
        let filter = SCContentFilter(desktopIndependentWindow: w)
        let cfg = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        cfg.width = Int(filter.contentRect.width * scale)
        cfg.height = Int(filter.contentRect.height * scale)
        cfg.showsCursor = false
        return (try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg), scale)
    }
}

enum OCR {
    static func text(_ image: CGImage) async throws -> String {
        try await Task.detached {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            req.automaticallyDetectsLanguage = true
            try VNImageRequestHandler(cgImage: image).perform([req])
            return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }.value
    }
}

// MARK: - Area / window picker (frozen-screen overlay with magnifier)

struct Selection {
    let screen: NSScreen
    let rect: CGRect // screen-local points, origin top-left
    let frozen: CGImage
    var windowID: CGWindowID?

    var scale: CGFloat { CGFloat(frozen.width) / screen.frame.width }

    func crop() -> CGImage? {
        frozen.cropping(to: CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral)
    }
}

@MainActor
final class AreaPicker {
    static var active: AreaPicker?
    let allowWindow: Bool
    var windowMode: Bool
    let hint: String?
    var windows: [NSWindow] = []
    var targets: [(id: CGWindowID, frame: CGRect)] = [] // global CG coords, front-to-back
    var cont: CheckedContinuation<Selection?, Never>?

    init(allowWindow: Bool, windowMode: Bool, hint: String?) {
        self.allowWindow = allowWindow
        self.windowMode = windowMode
        self.hint = hint
    }

    static func pick(allowWindow: Bool, startInWindowMode: Bool = false, hint: String? = nil) async -> Selection? {
        guard active == nil else { return nil }
        let picker = AreaPicker(allowWindow: allowWindow, windowMode: startInWindowMode, hint: hint)
        active = picker
        var shots: [(NSScreen, CGImage)] = []
        do {
            for s in NSScreen.screens { shots.append((s, try await Capture.shoot(screen: s))) }
        } catch {
            active = nil
            Toast.show("Couldn't capture the screen: \(error.localizedDescription)\nCheck System Settings → Privacy & Security → Screen & System Audio Recording", seconds: 5)
            return nil
        }
        return await withCheckedContinuation { c in
            picker.cont = c
            picker.present(shots)
        }
    }

    func present(_ shots: [(NSScreen, CGImage)]) {
        targets = Self.windowList()
        let mouse = NSEvent.mouseLocation
        for (screen, image) in shots {
            let w = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.setFrame(screen.frame, display: false)
            w.level = .screenSaver
            w.acceptsMouseMovedEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = PickerView(picker: self, screen: screen, image: image)
            view.mouse = CGPoint(x: mouse.x - screen.frame.minX, y: screen.frame.maxY - mouse.y)
            w.contentView = view
            w.orderFrontRegardless()
            windows.append(w)
            if screen.frame.contains(mouse) {
                w.makeKey()
                w.makeFirstResponder(view)
                view.updateHover()
            }
        }
        NSApp.activate()
    }

    func finish(_ sel: Selection?) {
        windows.forEach { $0.orderOut(nil) }
        windows = []
        AreaPicker.active = nil
        cont?.resume(returning: sel)
        cont = nil
    }

    func toggleMode() {
        guard allowWindow else { return }
        windowMode.toggle()
        for w in windows { (w.contentView as? PickerView)?.start = nil; w.contentView?.needsDisplay = true }
    }

    static func windowList() -> [(id: CGWindowID, frame: CGRect)] {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return info.compactMap { w in
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? pid_t) != getpid(),
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width > 40, r.height > 40 else { return nil }
            return (id, r)
        }
    }
}

final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

final class PickerView: NSView {
    unowned let picker: AreaPicker
    let screen: NSScreen
    let image: CGImage
    let nsImage: NSImage
    var start: CGPoint?
    var current = CGPoint.zero
    var mouse = CGPoint.zero
    var hover: (id: CGWindowID, rect: CGRect)?

    init(picker: AreaPicker, screen: NSScreen, image: CGImage) {
        self.picker = picker
        self.screen = screen
        self.image = image
        nsImage = NSImage(cgImage: image, size: screen.frame.size)
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }

    var selection: CGRect? {
        guard let s = start else { return nil }
        return CGRect(x: min(s.x, current.x), y: min(s.y, current.y), width: abs(s.x - current.x), height: abs(s.y - current.y))
    }

    // Screen-local (top-left) <-> global CG (top-left of the primary display).
    var cgOrigin: CGPoint {
        let primaryHeight = NSScreen.screens[0].frame.height
        return CGPoint(x: screen.frame.minX, y: primaryHeight - screen.frame.maxY)
    }

    func updateHover() {
        let g = CGPoint(x: mouse.x + cgOrigin.x, y: mouse.y + cgOrigin.y)
        hover = picker.targets.first { $0.frame.contains(g) }.map { ($0.id, $0.frame.offsetBy(dx: -cgOrigin.x, dy: -cgOrigin.y)) }
    }

    func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    override func mouseMoved(with e: NSEvent) {
        mouse = point(e)
        NSCursor.crosshair.set()
        if picker.windowMode { updateHover() }
        needsDisplay = true
    }

    override func mouseDown(with e: NSEvent) {
        mouse = point(e)
        if picker.windowMode {
            updateHover()
            if let h = hover { picker.finish(Selection(screen: screen, rect: h.rect, frozen: image, windowID: h.id)) }
            return
        }
        start = mouse
        current = mouse
    }

    override func mouseDragged(with e: NSEvent) {
        current = point(e)
        mouse = current
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        guard !picker.windowMode, let r = selection else { return }
        if r.width < 4 || r.height < 4 { // a plain click captures the window under the cursor
            start = nil
            updateHover()
            if picker.allowWindow, let h = hover { picker.finish(Selection(screen: screen, rect: h.rect, frozen: image, windowID: h.id)) }
            needsDisplay = true
            return
        }
        picker.finish(Selection(screen: screen, rect: r.integral, frozen: image))
    }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: picker.finish(nil) // Esc
        case 49: picker.toggleMode(); updateHover() // Space
        default: super.keyDown(with: e)
        }
    }

    override func draw(_ dirty: NSRect) {
        nsImage.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        let hole = picker.windowMode ? hover?.rect : selection
        let dim = NSBezierPath(rect: bounds)
        if let hole { dim.append(NSBezierPath(rect: hole)); dim.windingRule = .evenOdd }
        NSColor.black.withAlphaComponent(0.35).setFill()
        dim.fill()

        if let hole {
            if picker.windowMode {
                NSColor.systemBlue.withAlphaComponent(0.22).setFill()
                NSBezierPath(rect: hole).fill()
            }
            NSColor.white.setStroke()
            let border = NSBezierPath(rect: hole.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = 1
            border.stroke()
        }
        if picker.windowMode {
            pill("Click a window · Space for area · Esc to cancel", at: CGPoint(x: bounds.midX, y: 40), centered: true)
            return
        }
        if let sel = selection {
            pill("\(Int(sel.width)) × \(Int(sel.height))", at: CGPoint(x: sel.maxX - 4, y: sel.maxY + 8), alignRight: true)
        } else {
            NSColor.white.withAlphaComponent(0.4).setStroke()
            let cross = NSBezierPath()
            cross.move(to: CGPoint(x: 0, y: mouse.y)); cross.line(to: CGPoint(x: bounds.maxX, y: mouse.y))
            cross.move(to: CGPoint(x: mouse.x, y: 0)); cross.line(to: CGPoint(x: mouse.x, y: bounds.maxY))
            cross.lineWidth = 1
            cross.stroke()
            pill(picker.hint ?? "Drag to capture · Click for window · Space for window mode", at: CGPoint(x: bounds.midX, y: 40), centered: true)
        }
        drawMagnifier()
    }

    func drawMagnifier() {
        let scale = CGFloat(image.width) / bounds.width
        let n = 15, size: CGFloat = 120
        let src = CGRect(x: Int(mouse.x * scale) - n / 2, y: Int(mouse.y * scale) - n / 2, width: n, height: n)
        guard let crop = image.cropping(to: src) else { return }
        var o = CGPoint(x: mouse.x + 24, y: mouse.y + 24)
        if o.x + size > bounds.maxX { o.x = mouse.x - 24 - size }
        if o.y + size + 30 > bounds.maxY { o.y = mouse.y - 24 - size - 30 }
        let box = CGRect(origin: o, size: CGSize(width: size, height: size))

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).addClip()
        NSGraphicsContext.current?.imageInterpolation = .none
        NSImage(cgImage: crop, size: .zero).draw(in: box, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
        let cell = size / CGFloat(n)
        NSColor.systemRed.setStroke()
        NSBezierPath(rect: CGRect(x: box.minX + CGFloat(n / 2) * cell, y: box.minY + CGFloat(n / 2) * cell, width: cell, height: cell)).stroke()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.white.setStroke()
        let ring = NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10)
        ring.lineWidth = 2
        ring.stroke()
        pill("\(Int(mouse.x)), \(Int(mouse.y))", at: CGPoint(x: box.midX, y: box.maxY + 6), centered: true)
    }

    func pill(_ text: String, at p: CGPoint, centered: Bool = false, alignRight: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        var r = CGRect(x: p.x, y: p.y, width: size.width + 14, height: size.height + 6)
        if centered { r.origin.x -= r.width / 2 }
        if alignRight { r.origin.x -= r.width }
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
        s.draw(at: CGPoint(x: r.minX + 7, y: r.minY + 3))
    }
}

// MARK: - Region border shown while recording / scrolling (excluded from capture)

enum Border {
    @MainActor static func show(screen: NSScreen, rect: CGRect) -> NSWindow {
        let f = screen.frame
        let r = CGRect(x: f.minX + rect.minX, y: f.maxY - rect.maxY, width: rect.width, height: rect.height).insetBy(dx: -3, dy: -3)
        let w = NSWindow(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.ignoresMouseEvents = true
        w.hasShadow = false
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .stationary]
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderColor = NSColor.systemRed.cgColor
        v.layer?.borderWidth = 2
        w.contentView = v
        w.orderFrontRegardless()
        return w
    }
}

// MARK: - Scrolling capture

@MainActor
final class ScrollCapture: ObservableObject {
    let screen: NSScreen
    let rect: CGRect
    let onDone: () -> Void
    var scale: CGFloat { screen.backingScaleFactor }
    var stitch = Stitch()
    var running = true
    @Published var auto = false
    var border: NSWindow?
    var hud: NSPanel?

    init(screen: NSScreen, rect: CGRect, onDone: @escaping () -> Void) {
        self.screen = screen
        self.rect = rect
        self.onDone = onDone
        border = Border.show(screen: screen, rect: rect)
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        let host = NSHostingView(rootView: ScrollHUD(capture: self))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        let f = screen.frame
        panel.setFrameOrigin(NSPoint(x: f.minX + rect.midX - host.fittingSize.width / 2, y: max(f.minY + 20, f.maxY - rect.maxY - host.fittingSize.height - 16)))
        panel.orderFrontRegardless()
        hud = panel
        Task { await loop() }
    }

    func loop() async {
        var still = 0
        while running {
            if auto {
                scrollOnce()
                try? await Task.sleep(for: .milliseconds(350)) // let the page settle
            }
            if let img = try? await Capture.shoot(screen: screen, rect: rect), running {
                let moved = stitch.add(img)
                if auto {
                    still = moved ? 0 : still + 1
                    if still >= 4 { return onDone() } // reached the bottom
                }
            }
            try? await Task.sleep(for: .milliseconds(auto ? 30 : 120))
        }
    }

    func toggleAuto() {
        if !auto, !AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) {
            return Toast.show("Allow Glint in System Settings → Privacy & Security → Accessibility, then try again", seconds: 3.5)
        }
        auto.toggle()
    }

    /// Moves the pointer into the region and posts a scroll-wheel event there.
    func scrollOnce() {
        let primaryHeight = NSScreen.screens[0].frame.height
        let p = CGPoint(x: screen.frame.minX + rect.midX, y: primaryHeight - screen.frame.maxY + rect.midY)
        CGWarpMouseCursorPosition(p)
        let e = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -Int32(rect.height * 0.4), wheel2: 0, wheel3: 0)
        e?.location = p
        e?.post(tap: .cghidEventTap)
    }

    func finish() -> CGImage? {
        running = false
        border?.orderOut(nil)
        hud?.orderOut(nil)
        return stitch.compose()
    }
}

struct ScrollHUD: View {
    @ObservedObject var capture: ScrollCapture
    var body: some View {
        HStack(spacing: 10) {
            Text(capture.auto ? "Auto-scrolling…" : "Scroll down slowly…").font(.system(size: 13, weight: .medium)).frame(width: 140, alignment: .leading)
            Button(capture.auto ? "Pause" : "Auto-scroll") { capture.toggleAuto() }
            Button("Done", action: capture.onDone).keyboardShortcut(.defaultAction)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Stitches frames of a region that is being scrolled. Handles scrolling back up and a fixed header/footer.
// ponytail: exact row-hash matching; content that animates while scrolling (videos, carousels) breaks the match.
struct Stitch {
    var strips: [CGImage] = []
    var last: [Int] = []
    var ahead = 0 // rows scrolled back up that we already have
    var footer: CGImage?
    var footerRows = 0

    /// Returns true if the content moved.
    @discardableResult
    mutating func add(_ img: CGImage) -> Bool {
        let rows = Stitch.rowHashes(img)
        guard !strips.isEmpty else { strips = [img]; last = rows; return true }
        guard let (fresh, k) = Stitch.step(last, rows, ahead: &ahead) else { return false } // scrolled too fast; wait for a match
        let moved = rows != last
        last = rows
        if !fresh.isEmpty, let strip = img.cropping(to: CGRect(x: 0, y: fresh.lowerBound, width: img.width, height: fresh.count)) {
            strips.append(strip)
            footerRows = k
            footer = k > 0 ? img.cropping(to: CGRect(x: 0, y: img.height - k, width: img.width, height: k)) : nil
        }
        return moved
    }

    /// Which rows of the new frame are new content, and how tall the fixed footer is. nil = frames don't match.
    static func step(_ last: [Int], _ rows: [Int], ahead: inout Int) -> (new: Range<Int>, footer: Int)? {
        let h = min(last.count, rows.count)
        var k = 0
        while k < h / 3, last[h - 1 - k] == rows[h - 1 - k] { k += 1 }
        if !(h - k ..< h).contains(where: { rows[$0] != 0 }) { k = 0 } // only blank rows: not a footer
        let a = Array(last[..<(h - k)]), b = Array(rows[..<(h - k)])
        if let d = offset(a, b) {
            let fresh = max(0, d - ahead)
            ahead = max(0, ahead - d)
            return (h - k - fresh ..< h - k, k)
        }
        if let up = offset(b, a), up > 0 {
            ahead += up
            return (h - k ..< h - k, k)
        }
        return nil
    }

    func compose() -> CGImage? {
        guard var first = strips.first else { return nil }
        if footer != nil, let trimmed = first.cropping(to: CGRect(x: 0, y: 0, width: first.width, height: first.height - footerRows)) {
            first = trimmed // the footer goes once, at the very bottom
        }
        let parts = [first] + strips.dropFirst() + [footer].compactMap { $0 }
        let w = first.width, total = parts.reduce(0) { $0 + $1.height }
        let ctx = [first.colorSpace, CGColorSpace(name: CGColorSpace.sRGB)].lazy.compactMap { $0 }.compactMap {
            CGContext(data: nil, width: w, height: total, bitsPerComponent: 8, bytesPerRow: 0, space: $0,
                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)
        }.first
        guard let ctx else { return nil }
        var y = total
        for s in parts {
            y -= s.height
            ctx.draw(s, in: CGRect(x: 0, y: y, width: w, height: s.height))
        }
        return ctx.makeImage()
    }

    /// One hash per pixel row; 0 marks a uniform row (carries no position info).
    static func rowHashes(_ img: CGImage) -> [Int] {
        let w = img.width, h = img.height
        let cols = max(1, w - min(w / 4, 48)) // skip the right edge, where overlay scrollbars come and go
        var buf = [UInt32](repeating: 0, count: w * h)
        buf.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            ctx?.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return buf.withUnsafeBufferPointer { b in
            (0 ..< h).map { r in
                let row = UnsafeBufferPointer(rebasing: b[r * w ..< r * w + cols])
                if row.allSatisfy({ $0 == row[0] }) { return 0 }
                var hasher = Hasher()
                hasher.combine(bytes: UnsafeRawBufferPointer(row))
                let v = hasher.finalize()
                return v == 0 ? 1 : v
            }
        }
    }

    /// How many rows the content moved up between `a` and `b`, i.e. a[d+i] == b[i]. nil = no confident match.
    static func offset(_ a: [Int], _ b: [Int]) -> Int? {
        let h = min(a.count, b.count)
        guard h > 32 else { return nil }
        var best: (d: Int, score: Double)?
        for d in 0 ..< h - 16 {
            var hit = 0, total = 0
            for i in 0 ..< h - d where a[d + i] != 0 || b[i] != 0 {
                total += 1
                if a[d + i] == b[i] { hit += 1 }
            }
            guard total >= 8 else { continue }
            let score = Double(hit) / Double(total)
            if score > 0.8, score > (best?.score ?? 0) { best = (d, score) }
        }
        return best?.d
    }

    static func selfTest() {
        func rnd(_ n: Int) -> [Int] { (0 ..< n).map { _ in Int.random(in: 1 ... Int.max) } }
        var a = rnd(300)
        for i in stride(from: 0, to: 300, by: 7) { a[i] = 0 } // blank rows
        let b = Array(a[37...]) + rnd(37)
        precondition(offset(a, b) == 37, "plain scroll")
        precondition(offset(a, a) == 0, "no scroll")
        precondition(offset(a, rnd(300)) == nil, "unrelated frames")
        var sticky = b
        for i in 0 ..< 10 { sticky[i] = a[i] }
        precondition(offset(a, sticky) == 37, "sticky header")
        precondition(offset([Int](repeating: 0, count: 300), [Int](repeating: 0, count: 300)) == nil, "blank frames")

        // step(): absolute content C, a frame shows C[start ..< start+300]
        let content = rnd(900), footer = rnd(20)
        func frame(_ start: Int, footer f: [Int] = []) -> [Int] { Array(content[start ..< start + 300 - f.count]) + f }
        var ahead = 0
        precondition(step(frame(100), frame(137), ahead: &ahead)! == (263 ..< 300, 0), "down")
        precondition(step(frame(137), frame(117), ahead: &ahead)! == (300 ..< 300, 0) && ahead == 20, "up")
        precondition(step(frame(117), frame(147), ahead: &ahead)! == (290 ..< 300, 0) && ahead == 0, "down again past the old bottom")
        precondition(step(frame(100, footer: footer), frame(140, footer: footer), ahead: &ahead)! == (240 ..< 280, 20), "sticky footer")
        precondition(step(frame(100), frame(500), ahead: &ahead) == nil, "too fast")
    }
}
