import AppKit
@preconcurrency import AVFoundation
import SwiftUI

/// One recording, from picking the area to the saved file:
/// selecting → adjusting (handles + options bar) → countdown → recording ⇄ paused → finishing.
@MainActor
final class RecordSession: ObservableObject {
    enum Phase: Equatable { case selecting, adjusting, countdown(Int), starting, recording, paused, finishing }

    static var current: RecordSession?

    @Published var phase = Phase.selecting
    @Published var gif: Bool
    @Published var elapsed: TimeInterval = 0
    @Published var progress: Double?
    var screen: NSScreen?
    var rect = CGRect.zero // screen-local points, origin top-left
    var overlays: [OverlayWindow] = []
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

    private var work: Task<Void, Never>?

    var isRecording: Bool { phase == .recording || phase == .paused }
    /// The area overlay owns the screen, so no other picker can open.
    var isPicking: Bool { !isRecording && phase != .finishing }
    var timeString: String { String(format: "%d:%02d", Int(elapsed) / 60, Int(elapsed) % 60) }

    init(gif: Bool, onFinish: @escaping (URL) -> Void, onState: @escaping () -> Void) {
        self.gif = gif
        self.onFinish = onFinish
        self.onState = onState
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens {
            let w = OverlayWindow(screen: screen)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.ignoresMouseEvents = false // receive clicks on transparent pixels too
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
                if camera == nil { Toast.show("Couldn't open the camera") }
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
            phase = .starting // set before the task runs, so a second Return can't start it twice
            redraw()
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
        recorder.onInterrupted = { [weak self] error in
            // macOS also reports this for streams we end ourselves; those need no message.
            guard let self, RecordSession.current === self, self.phase != .finishing else { return }
            Toast.show("Recording stopped: \(error.localizedDescription)", seconds: 3)
            if self.isRecording { self.stop() } else { self.close() } // keep what there is
        }
        do {
            if !gif, Prefs.d.bool(forKey: "mic"), await !AVCaptureDevice.requestAccess(for: .audio) {
                Prefs.d.set(false, forKey: "mic")
                Toast.show("Recording without the microphone. Allow Glint in System Settings → Privacy & Security → Microphone", seconds: 3)
            }
            try await recorder.start(screen: screen, rect: rect, gif: gif, camera: camera)
        } catch {
            Toast.show("Couldn't start recording: \(error.localizedDescription)", seconds: 3)
            return close()
        }
        guard RecordSession.current === self else { return await recorder.discard() } // cancelled while starting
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

    /// Pause, resume, restart, discard and stop all work on the same stream, so they run one after another.
    private func enqueue(_ op: @escaping @MainActor () async -> Void) {
        let previous = work
        work = Task {
            await previous?.value
            await op()
        }
    }

    func togglePause() {
        enqueue { [self] in
            if phase == .recording {
                accumulated += segmentStart.map { Date().timeIntervalSince($0) } ?? 0
                segmentStart = nil
                await recorder.pause()
                guard phase == .recording else { return } // stopped meanwhile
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
        enqueue { [self] in
            guard isRecording else { return }
            do { try await recorder.restart() } catch { return Toast.show("Couldn't restart: \(error.localizedDescription)", seconds: 3) }
            guard isRecording else { return } // stopped meanwhile
            accumulated = 0
            elapsed = 0
            segmentStart = Date()
            phase = .recording
            redraw()
        }
    }

    func discard() {
        guard isRecording else { return }
        wrapUp()
        bar?.orderOut(nil)
        enqueue { [self] in
            await recorder.discard()
            close()
        }
    }

    /// Recording is over: everything but the bar goes away.
    private func wrapUp() {
        phase = .finishing
        tick?.invalidate()
        overlays.forEach { $0.orderOut(nil) }
        camera?.close()
        camera = nil
        onState()
    }

    func stop() {
        guard isRecording else { return }
        wrapUp()
        showBar()
        enqueue { [self] in
            defer { close() }
            guard let video = await recorder.stop() else { return Toast.show("Nothing was recorded") }
            if gif {
                do {
                    let out = try await GIF.make(from: video, to: Store.newURL("gif")) { [weak self] p in self?.progress = p }
                    try? FileManager.default.removeItem(at: video)
                    return onFinish(out)
                } catch {
                    Toast.show("GIF failed, saving the video instead: \(error.localizedDescription)", seconds: 3)
                }
            }
            do {
                let out = Store.newURL("mp4")
                try FileManager.default.moveItem(at: video, to: out)
                onFinish(out)
            } catch {
                NSWorkspace.shared.activateFileViewerSelecting([video]) // still in the temp folder; don't lose it
                Toast.show("Saving failed: \(error.localizedDescription)", seconds: 4)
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
            let p = NSPanel.floating(level: .aboveOverlay)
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
        case let .new(_, previous):
            if s.phase == .selecting {
                let r = dragRect ?? .zero
                dragRect = nil
                // A click (no drag) records the window under the cursor, or the whole screen.
                s.select(screen, (r.width > 8 && r.height > 8 ? r : hover ?? bounds).integral)
            } else {
                settle(previous)
            }
        case let .move(_, previous), let .resize(_, _, previous):
            settle(previous)
        case .none:
            break
        }
    }

    /// Ends a drag on whole points, or back where it was if the area got too small to record.
    func settle(_ previous: CGRect) {
        s.rect = s.rect.width < 20 || s.rect.height < 20 ? previous : s.rect.integral
        s.rectChanged()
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
            SelectionStyle.dim(bounds, hole: hole, alpha: 0.3)
            if let hole {
                SelectionStyle.outline(hole)
                if dragRect != nil { SelectionStyle.sizeLabel(hole) }
            }
            if dragRect == nil {
                SelectionStyle.hint(s.gif ? "Record GIF · Drag to select an area · Click a window or the desktop · Esc to cancel"
                    : "Record · Drag to select an area · Click a window or the desktop · Esc to cancel", in: bounds)
            }
        case .adjusting:
            SelectionStyle.dim(bounds, hole: s.rect, alpha: 0.5)
            SelectionStyle.outline(s.rect)
            SelectionStyle.sizeLabel(s.rect)
            handles.forEach { SelectionStyle.handle(at: $0.2) }
        case .countdown, .starting:
            SelectionStyle.dim(bounds, hole: s.rect, alpha: 0.5)
            SelectionStyle.outline(s.rect)
            guard case let .countdown(n) = s.phase else { return }
            let d: CGFloat = 132
            let c = CGRect(x: s.rect.midX - d / 2, y: s.rect.midY - d / 2, width: d, height: d)
            NSColor.black.withAlphaComponent(0.6).setFill()
            NSBezierPath(ovalIn: c).fill()
            let t = NSAttributedString(string: "\(n)", attributes: [
                .font: NSFont.systemFont(ofSize: 68, weight: .semibold).rounded, .foregroundColor: NSColor.white,
            ])
            t.draw(at: CGPoint(x: c.midX - t.size().width / 2, y: c.midY - t.size().height / 2))
        case .recording, .paused:
            SelectionStyle.dim(bounds, hole: s.rect, alpha: 0.4)
            SelectionStyle.outline(s.rect.insetBy(dx: -1.5, dy: -1.5), s.phase == .paused ? .systemYellow : .systemRed, width: 2)
        case .finishing:
            break
        }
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
    @AppStorage("micID") var micID = ""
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
        .glass()
    }

    var options: some View {
        HStack(spacing: 8) {
            Glass.icon("xmark", "Cancel (Esc)") { s.cancel() }
            Glass.separator
            HStack(spacing: 2) {
                segment("Video", "video.fill", selected: !s.gif) { s.gif = false }
                segment("GIF", "photo.stack.fill", selected: s.gif) { s.gif = true }
            }
            .padding(2)
            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            Glass.separator
            Glass.toggle($cursor, on: "cursorarrow", off: "cursorarrow.slash", "Show cursor")
            Glass.toggle($clicks, on: "cursorarrow.click.2", off: "cursorarrow.click.2", "Highlight clicks")
            Glass.toggle($webcam, on: "web.camera.fill", off: "web.camera", "Webcam")
                .onChange(of: webcam) { s.updateCamera() }
            if !s.gif {
                Glass.separator
                micButton
                Glass.toggle($sysAudio, on: "speaker.wave.2.fill", off: "speaker.slash", "Computer audio")
            }
            Glass.separator
            Glass.pill("Record", symbol: "record.circle.fill", trailing: "↩") { s.start() }
        }
        .onChange(of: s.gif) { DispatchQueue.main.async { s.layoutBar() } }
        .onChange(of: mic) { DispatchQueue.main.async { s.layoutBar() } }
    }

    /// Microphone on/off + device choice in one control.
    var micButton: some View {
        Button { showMicMenu() } label: {
            HStack(spacing: 5) {
                Image(systemName: mic ? "mic.fill" : "mic.slash")
                if mic { Text(Microphones.name(micID)).lineLimit(1).frame(maxWidth: 120) }
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.6)
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(mic ? Color.white : Color.white.opacity(0.4))
            .padding(.horizontal, 8).frame(height: 30)
            .background(mic ? Color.white.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .fixedSize()
        }
        .buttonStyle(GlassPress())
        .help("Microphone")
    }

    func showMicMenu() {
        let menu = NSMenu()
        menu.addItem(ClosureItem("No Microphone", on: !mic) { mic = false })
        menu.addItem(.separator())
        for d in Microphones.all {
            menu.addItem(ClosureItem(d.localizedName, on: mic && Microphones.resolved(micID) == d.uniqueID) {
                micID = d.uniqueID
                mic = true
            })
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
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
            if !s.gif, mic { Image(systemName: "mic.fill").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).help("Recording the microphone") }
            Glass.separator
            Glass.icon(s.phase == .paused ? "play.fill" : "pause.fill", s.phase == .paused ? "Resume" : "Pause") { s.togglePause() }
            Glass.icon("arrow.counterclockwise", "Restart") { s.restart() }
            Glass.icon("trash", "Discard") { s.discard() }
            Glass.pill("Stop", symbol: "stop.fill", tint: Color.red.opacity(0.85)) { s.stop() }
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
        .buttonStyle(GlassPress())
    }
}

enum Microphones {
    static var all: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified).devices
    }

    /// The chosen mic if it's still connected, else the system default.
    static func resolved(_ id: String) -> String? {
        all.first { $0.uniqueID == id }?.uniqueID ?? AVCaptureDevice.default(for: .audio)?.uniqueID
    }

    static func name(_ id: String) -> String {
        all.first { $0.uniqueID == resolved(id) }?.localizedName ?? "Microphone"
    }
}

/// NSMenuItem that runs a closure.
final class ClosureItem: NSMenuItem {
    let fn: () -> Void

    init(_ title: String, on: Bool = false, _ fn: @escaping () -> Void) {
        self.fn = fn
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        state = on ? .on : .off
    }

    required init(coder: NSCoder) { fatalError() }

    @objc func run() { fn() }
}
