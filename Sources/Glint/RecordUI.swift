import AppKit
@preconcurrency import AVFoundation
import SwiftUI

/// One recording, from picking the area to the saved file:
/// selecting → adjusting (handles + options bar) → countdown → recording ⇄ paused → finishing.
@MainActor
final class RecordSession: ObservableObject {
    enum Phase: Equatable { case selecting, adjusting, countdown(Int), recording, paused, finishing }

    static var current: RecordSession?

    @Published var phase = Phase.selecting
    @Published var gif: Bool
    @Published var elapsed: TimeInterval = 0
    @Published var progress: Double?
    var screen: NSScreen?
    var rect = CGRect.zero // screen-local points, origin top-left
    var overlays: [RegionWindow] = []
    var bar: NSPanel?
    var camera: CameraBubble?
    let recorder = Recorder()
    let targets = AreaPicker.windowList()
    let previousApp = NSWorkspace.shared.frontmostApplication
    var tick: Timer?
    var accumulated: TimeInterval = 0
    var segmentStart: Date?
    let onFinish: (URL) -> Void
    let onState: () -> Void

    var isRecording: Bool { phase == .recording || phase == .paused }
    var timeString: String { String(format: "%d:%02d", Int(elapsed) / 60, Int(elapsed) % 60) }

    init(gif: Bool, onFinish: @escaping (URL) -> Void, onState: @escaping () -> Void) {
        self.gif = gif
        self.onFinish = onFinish
        self.onState = onState
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens {
            let w = RegionWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.setFrame(screen.frame, display: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.ignoresMouseEvents = false // receive clicks on transparent pixels too
            w.level = .screenSaver
            w.acceptsMouseMovedEvents = true
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            let view = RegionView(session: self, screen: screen)
            w.contentView = view
            w.orderFrontRegardless()
            overlays.append(w)
            if screen.frame.contains(mouse) {
                w.makeKey()
                w.makeFirstResponder(view)
            }
        }
        NSApp.activate()
    }

    // MARK: phases

    func select(_ screen: NSScreen, _ rect: CGRect) {
        self.screen = screen
        self.rect = rect
        for w in overlays where (w.contentView as? RegionView)?.screen !== screen { w.orderOut(nil) }
        overlays.removeAll { ($0.contentView as? RegionView)?.screen !== screen }
        overlays.first?.makeKey()
        phase = .adjusting
        showBar()
        updateCamera()
        redraw()
    }

    func rectChanged() {
        layoutBar()
        if let screen { camera?.place(screen: screen, rect: rect) }
        redraw()
    }

    func updateCamera() {
        guard let screen, phase == .adjusting else { return }
        if Prefs.d.bool(forKey: "webcam") {
            guard camera == nil else { return }
            Task {
                guard await AVCaptureDevice.requestAccess(for: .video) else {
                    Prefs.d.set(false, forKey: "webcam")
                    return Toast.show("No camera access. Allow Glint in System Settings → Privacy & Security → Camera", seconds: 3)
                }
                guard phase == .adjusting, camera == nil else { return }
                camera = CameraBubble(screen: screen, rect: rect)
            }
        } else {
            camera?.close()
            camera = nil
        }
    }

    func start() {
        guard phase == .adjusting else { return }
        bar?.orderOut(nil)
        countdown(Prefs.d.integer(forKey: "countdown"))
    }

    func countdown(_ n: Int) {
        guard n > 0 else {
            Task { await begin() }
            return
        }
        phase = .countdown(n)
        redraw()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.phase == .countdown(n) else { return } // cancelled meanwhile
            self.countdown(n - 1)
        }
    }

    func begin() async {
        guard let screen else { return }
        do {
            if !gif, Prefs.d.bool(forKey: "mic") { _ = await AVCaptureDevice.requestAccess(for: .audio) }
            try await recorder.start(screen: screen, rect: rect, gif: gif, camera: camera)
        } catch {
            Toast.show("Couldn't start recording: \(error.localizedDescription)", seconds: 3)
            return close()
        }
        // The dim stays (it's excluded from the capture) but clicks go through to whatever you're recording.
        for w in overlays {
            w.ignoresMouseEvents = true
            w.level = .floating
        }
        previousApp?.activate()
        phase = .recording
        segmentStart = Date()
        bar?.level = .statusBar
        showBar()
        tick = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.elapsed = self.accumulated + (self.segmentStart.map { Date().timeIntervalSince($0) } ?? 0)
                self.onState()
            }
        }
        redraw()
        onState()
    }

    func togglePause() {
        Task {
            if phase == .recording {
                await recorder.pause()
                accumulated += segmentStart.map { Date().timeIntervalSince($0) } ?? 0
                segmentStart = nil
                phase = .paused
            } else if phase == .paused {
                do { try recorder.resume() } catch { return Toast.show("Couldn't resume: \(error.localizedDescription)", seconds: 3) }
                segmentStart = Date()
                phase = .recording
            }
            redraw()
            onState()
        }
    }

    func restart() {
        guard isRecording else { return }
        Task {
            do { try await recorder.restart() } catch { return Toast.show("Couldn't restart: \(error.localizedDescription)", seconds: 3) }
            accumulated = 0
            elapsed = 0
            segmentStart = Date()
            phase = .recording
            redraw()
        }
    }

    func discard() {
        Task {
            await recorder.discard()
            close()
        }
    }

    func stop() {
        guard isRecording else { return }
        phase = .finishing
        tick?.invalidate()
        overlays.forEach { $0.orderOut(nil) }
        camera?.close()
        camera = nil
        showBar()
        onState()
        Task {
            defer { close() }
            guard let video = await recorder.stop() else { return Toast.show("Nothing was recorded") }
            do {
                if gif {
                    let out = try await GIF.make(from: video, to: Store.newURL("gif")) { [weak self] p in self?.progress = p }
                    try? FileManager.default.removeItem(at: video)
                    onFinish(out)
                } else {
                    let out = Store.newURL("mp4")
                    try FileManager.default.moveItem(at: video, to: out)
                    onFinish(out)
                }
            } catch {
                Toast.show("Saving failed: \(error.localizedDescription)", seconds: 3)
            }
        }
    }

    func cancel() {
        guard !isRecording, phase != .finishing else { return }
        close()
    }

    func close() {
        tick?.invalidate()
        overlays.forEach { $0.orderOut(nil) }
        overlays = []
        bar?.orderOut(nil)
        camera?.close()
        camera = nil
        if RecordSession.current === self { RecordSession.current = nil }
        if phase != .finishing, !isRecording { previousApp?.activate() }
        onState()
    }

    // MARK: bar

    func showBar() {
        if bar == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = NSHostingView(rootView: RecordBar(s: self))
            bar = p
        }
        bar?.orderFrontRegardless()
        layoutBar()
        DispatchQueue.main.async { self.layoutBar() } // again once SwiftUI has re-laid out for the new phase
    }

    /// Below the area; above it if there's no room; inside the bottom edge as a last resort.
    func layoutBar() {
        guard let bar, let host = bar.contentView, let screen else { return }
        let size = host.fittingSize
        bar.setContentSize(size)
        let f = screen.frame, vis = screen.visibleFrame
        var y = f.maxY - rect.maxY - size.height - 14
        if y < vis.minY + 8 { y = f.maxY - rect.minY + 14 }
        if y + size.height > vis.maxY - 8 { y = f.maxY - rect.maxY + 14 }
        let x = min(max(f.minX + rect.midX - size.width / 2, vis.minX + 8), vis.maxX - size.width - 8)
        bar.setFrameOrigin(NSPoint(x: x, y: y))
    }

    func redraw() { overlays.forEach { $0.contentView?.needsDisplay = true } }
}

extension NSScreen {
    /// This screen's top-left corner in global CG coordinates (origin top-left of the primary display).
    var cgOrigin: CGPoint { CGPoint(x: frame.minX, y: NSScreen.screens[0].frame.height - frame.maxY) }
}

final class RegionWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

// MARK: - Area overlay: select, then move/resize

final class RegionView: NSView {
    unowned let s: RecordSession
    let screen: NSScreen
    var mouse = CGPoint.zero
    var hover: CGRect?
    enum Grab { case none, new(CGPoint, previous: CGRect), move(CGPoint, CGRect), resize(dx: Int, dy: Int, CGRect) }
    var grab = Grab.none
    var dragRect: CGRect? // while selecting

    init(session: RecordSession, screen: NSScreen) {
        s = session
        self.screen = screen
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

    func point(_ e: NSEvent) -> CGPoint { convert(e.locationInWindow, from: nil) }

    static func normalized(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// 8 handles as (dx, dy, point); dx/dy ∈ {-1, 0, 1} = left/centre/right, top/centre/bottom.
    var handles: [(Int, Int, CGPoint)] {
        let r = s.rect
        return [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)].map { dx, dy in
            (dx, dy, CGPoint(x: dx < 0 ? r.minX : dx > 0 ? r.maxX : r.midX, y: dy < 0 ? r.minY : dy > 0 ? r.maxY : r.midY))
        }
    }

    func handle(at p: CGPoint) -> (Int, Int)? {
        handles.first { hypot($0.2.x - p.x, $0.2.y - p.y) < 10 }.map { ($0.0, $0.1) }
    }

    func updateCursor() {
        guard s.phase == .adjusting else { return NSCursor.crosshair.set() }
        if let (dx, dy) = handle(at: mouse) {
            let pos: NSCursor.FrameResizePosition = switch (dx, dy) {
            case (-1, -1): .topLeft
            case (1, -1): .topRight
            case (-1, 1): .bottomLeft
            case (1, 1): .bottomRight
            case (-1, _): .left
            case (1, _): .right
            case (_, -1): .top
            default: .bottom
            }
            NSCursor.frameResize(position: pos, directions: .all).set()
        } else if s.rect.contains(mouse) {
            (NSEvent.pressedMouseButtons != 0 ? NSCursor.closedHand : NSCursor.openHand).set()
        } else {
            NSCursor.crosshair.set()
        }
    }

    override func cursorUpdate(with event: NSEvent) { updateCursor() }

    override func mouseMoved(with e: NSEvent) {
        mouse = point(e)
        if s.phase == .selecting {
            let g = CGPoint(x: mouse.x + screen.cgOrigin.x, y: mouse.y + screen.cgOrigin.y)
            hover = s.targets.first { $0.frame.contains(g) }.map { $0.frame.offsetBy(dx: -screen.cgOrigin.x, dy: -screen.cgOrigin.y).intersection(bounds) }
            needsDisplay = true
        }
        updateCursor()
    }

    override func mouseDown(with e: NSEvent) {
        let p = point(e)
        mouse = p
        switch s.phase {
        case .selecting:
            grab = .new(p, previous: .zero)
        case .adjusting:
            if let (dx, dy) = handle(at: p) {
                grab = .resize(dx: dx, dy: dy, s.rect)
            } else if s.rect.contains(p) {
                grab = .move(p, s.rect)
            } else {
                grab = .new(p, previous: s.rect)
            }
        default:
            grab = .none
        }
        updateCursor()
    }

    override func mouseDragged(with e: NSEvent) {
        let p = point(e)
        mouse = p
        switch grab {
        case let .new(start, _):
            let r = Self.normalized(start, p).intersection(bounds)
            if s.phase == .selecting { dragRect = r; needsDisplay = true } else { s.rect = r; s.rectChanged() }
        case let .move(start, r0):
            var r = r0.offsetBy(dx: p.x - start.x, dy: p.y - start.y)
            r.origin.x = min(max(r.minX, 0), bounds.width - r.width)
            r.origin.y = min(max(r.minY, 0), bounds.height - r.height)
            s.rect = r
            s.rectChanged()
        case let .resize(dx, dy, r0):
            let q = CGPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
            let a = CGPoint(x: dx < 0 ? q.x : r0.minX, y: dy < 0 ? q.y : r0.minY)
            let b = CGPoint(x: dx > 0 ? q.x : r0.maxX, y: dy > 0 ? q.y : r0.maxY)
            s.rect = Self.normalized(a, b)
            s.rectChanged()
        case .none:
            break
        }
        updateCursor()
    }

    override func mouseUp(with e: NSEvent) {
        defer { grab = .none; updateCursor() }
        switch grab {
        case .new:
            if s.phase == .selecting {
                let r = dragRect ?? .zero
                dragRect = nil
                // A click (no drag) records the window under the cursor, or the whole screen.
                s.select(screen, (r.width > 8 && r.height > 8 ? r : hover ?? bounds).integral)
            } else if s.rect.width < 20 || s.rect.height < 20, case let .new(_, previous) = grab {
                s.rect = previous
                s.rectChanged()
            }
        case .move, .resize:
            s.rect = s.rect.integral
            s.rectChanged()
        case .none:
            break
        }
    }

    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53: s.cancel() // esc
        case 36, 76: s.start() // return, enter
        default: super.keyDown(with: e)
        }
    }

    // MARK: drawing

    override func draw(_ dirty: NSRect) {
        switch s.phase {
        case .selecting:
            let hole = dragRect ?? hover
            dim(0.25, hole)
            if let hole {
                if dragRect == nil {
                    NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
                    NSBezierPath(rect: hole).fill()
                }
                outline(hole, .white, 1)
                if dragRect != nil { sizeLabel(hole) }
            }
            pill(s.gif ? "Record GIF — drag an area, or click a window / the desktop · Esc to cancel"
                : "Record — drag an area, or click a window / the desktop · Esc to cancel",
                 at: CGPoint(x: bounds.midX, y: 48))
        case .adjusting:
            dim(0.5, s.rect)
            outline(s.rect, .white, 1)
            sizeLabel(s.rect)
            for (_, _, h) in handles {
                let r = CGRect(x: h.x - 5, y: h.y - 5, width: 10, height: 10)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = .black.withAlphaComponent(0.4)
                shadow.shadowBlurRadius = 3
                shadow.set()
                NSColor.white.setFill()
                NSBezierPath(ovalIn: r).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        case let .countdown(n):
            dim(0.5, s.rect)
            outline(s.rect, .white, 1)
            let d: CGFloat = 132
            let c = CGRect(x: s.rect.midX - d / 2, y: s.rect.midY - d / 2, width: d, height: d)
            NSColor.black.withAlphaComponent(0.6).setFill()
            NSBezierPath(ovalIn: c).fill()
            let t = NSAttributedString(string: "\(n)", attributes: [
                .font: NSFont.systemFont(ofSize: 68, weight: .semibold).rounded, .foregroundColor: NSColor.white,
            ])
            t.draw(at: CGPoint(x: c.midX - t.size().width / 2, y: c.midY - t.size().height / 2))
        case .recording, .paused:
            dim(0.4, s.rect)
            outline(s.rect.insetBy(dx: -1.5, dy: -1.5), s.phase == .paused ? .systemYellow : .systemRed, 2)
        case .finishing:
            break
        }
    }

    func dim(_ alpha: CGFloat, _ hole: CGRect?) {
        let p = NSBezierPath(rect: bounds)
        if let hole { p.append(NSBezierPath(rect: hole)); p.windingRule = .evenOdd }
        NSColor.black.withAlphaComponent(alpha).setFill()
        p.fill()
    }

    func outline(_ r: CGRect, _ color: NSColor, _ width: CGFloat) {
        color.setStroke()
        let p = NSBezierPath(rect: r.insetBy(dx: -width / 2, dy: -width / 2))
        p.lineWidth = width
        p.stroke()
    }

    func sizeLabel(_ r: CGRect) {
        let y = r.minY > 34 ? r.minY - 30 : r.minY + 8
        pill("\(Int(r.width)) × \(Int(r.height))", at: CGPoint(x: r.minX, y: y), centered: false)
    }

    func pill(_ text: String, at p: CGPoint, centered: Bool = true) {
        let s = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let size = s.size()
        var r = CGRect(x: p.x, y: p.y, width: size.width + 18, height: size.height + 9)
        if centered { r.origin.x -= r.width / 2 }
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        s.draw(at: CGPoint(x: r.minX + 9, y: r.minY + 4.5))
    }
}

extension NSFont {
    var rounded: NSFont { fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: pointSize) } ?? self }
}

// MARK: - Floating bar: options before, controls during, progress after

struct RecordBar: View {
    @ObservedObject var s: RecordSession
    @AppStorage("cursor") var cursor = true
    @AppStorage("clicks") var clicks = false
    @AppStorage("mic") var mic = false
    @AppStorage("sysAudio") var sysAudio = false
    @AppStorage("webcam") var webcam = false

    var body: some View {
        Group {
            switch s.phase {
            case .adjusting: options
            case .recording, .paused: controls
            case .finishing: finishing
            default: EmptyView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.12)))
        .environment(\.colorScheme, .dark)
        .fixedSize()
    }

    var options: some View {
        HStack(spacing: 8) {
            icon("xmark", "Cancel (Esc)") { s.cancel() }
            sep
            HStack(spacing: 2) {
                segment("Video", "video.fill", selected: !s.gif) { s.gif = false }
                segment("GIF", "photo.stack.fill", selected: s.gif) { s.gif = true }
            }
            .padding(2)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            sep
            toggle($cursor, on: "cursorarrow", off: "cursorarrow.slash", "Show cursor")
            toggle($clicks, on: "cursorarrow.click.2", off: "cursorarrow.click.2", "Highlight clicks")
            toggle($webcam, on: "web.camera.fill", off: "web.camera", "Webcam")
                .onChange(of: webcam) { s.updateCamera() }
            if !s.gif {
                toggle($mic, on: "mic.fill", off: "mic.slash", "Microphone")
                toggle($sysAudio, on: "speaker.wave.2.fill", off: "speaker.slash", "System audio")
            }
            sep
            Button { s.start() } label: {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 10, height: 10)
                    Text("Record").fontWeight(.semibold)
                    Text("↩").foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).frame(height: 30)
                .background(.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    var controls: some View {
        HStack(spacing: 10) {
            Image(systemName: "record.circle.fill")
                .foregroundStyle(s.phase == .paused ? .yellow : .red)
                .symbolEffect(.pulse, isActive: s.phase == .recording)
            Text(s.timeString)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .frame(minWidth: 36, alignment: .leading)
            if s.phase == .paused { badge("PAUSED", .yellow) }
            if s.gif { badge("GIF", .white) }
            sep
            icon(s.phase == .paused ? "play.fill" : "pause.fill", s.phase == .paused ? "Resume" : "Pause") { s.togglePause() }
            icon("arrow.counterclockwise", "Restart") { s.restart() }
            icon("trash", "Discard") { s.discard() }
            Button { s.stop() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                    Text("Stop").fontWeight(.semibold)
                }
                .padding(.horizontal, 12).frame(height: 30)
                .background(Color.red.opacity(0.85), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Stop (or click the menu bar icon)")
        }
    }

    var finishing: some View {
        HStack(spacing: 10) {
            if s.gif, let p = s.progress {
                Text("Creating GIF").font(.system(size: 13, weight: .medium))
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.15))
                    Capsule().fill(.white).frame(width: max(6, 160 * p))
                }
                .frame(width: 160, height: 6)
                .animation(.linear(duration: 0.2), value: p)
                Text("\(Int(p * 100))%").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary).frame(width: 34)
            } else {
                ProgressView().controlSize(.small)
                Text(s.gif ? "Preparing GIF…" : "Saving…").font(.system(size: 13, weight: .medium))
            }
        }
        .frame(height: 30)
    }

    func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .bold)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .fixedSize()
    }

    var sep: some View { Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 20) }

    func segment(_ title: String, _ symbol: String, selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 12, weight: .semibold))
                .fixedSize()
                .padding(.horizontal, 10).frame(height: 26)
                .foregroundStyle(selected ? Color.white : Color.white.opacity(0.55))
                .background(selected ? Color.white.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    func icon(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(help)
    }

    func toggle(_ value: Binding<Bool>, on: String, off: String, _ help: String) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            Image(systemName: value.wrappedValue ? on : off)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(value.wrappedValue ? Color.white : Color.white.opacity(0.4))
                .frame(width: 30, height: 30)
                .background(value.wrappedValue ? Color.white.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain).help("\(help): \(value.wrappedValue ? "on" : "off")")
    }
}
