import AppKit
@preconcurrency import AVFoundation
import AVKit
import ScreenCaptureKit
import UniformTypeIdentifiers

// MARK: - Screen recording (video or GIF)

/// Captures a region with ScreenCaptureKit. Pause/resume work by recording separate segments on one
/// running stream, which are joined when you stop.
@MainActor
final class Recorder: NSObject, SCRecordingOutputDelegate, SCStreamDelegate {
    var stream: SCStream?
    var output: SCRecordingOutput?
    var segments: [URL] = []
    var clicks: ClickOverlay?
    var waiting: (id: ObjectIdentifier, done: CheckedContinuation<Void, Never>)?
    var onInterrupted: (Error) -> Void = { _ in } // the stream or the file writer died on its own

    func start(screen: NSScreen, rect: CGRect, gif: Bool, camera: CameraBubble?) async throws {
        // Glint's own windows are excluded from capture, except these, which belong in the video.
        var included: [NSWindow] = camera.map { [$0.window] } ?? []
        if Prefs.d.bool(forKey: "clicks") {
            let c = ClickOverlay(screen: screen, rect: rect)
            clicks = c
            included.append(c.window)
            try await Task.sleep(for: .milliseconds(250)) // let the window server list it
        }
        let cfg = SCStreamConfiguration()
        let s = screen.backingScaleFactor
        cfg.sourceRect = rect
        cfg.width = Int(rect.width * s) / 2 * 2 // H.264 wants even dimensions
        cfg.height = Int(rect.height * s) / 2 * 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(gif ? max(Prefs.d.integer(forKey: "gifFps"), 10) : Prefs.d.integer(forKey: "fps")))
        cfg.showsCursor = Prefs.d.bool(forKey: "cursor")
        cfg.capturesAudio = !gif && Prefs.d.bool(forKey: "sysAudio")
        cfg.captureMicrophone = !gif && Prefs.d.bool(forKey: "mic")
        if cfg.captureMicrophone { cfg.microphoneCaptureDeviceID = Microphones.resolved(Prefs.d.string(forKey: "micID") ?? "") }
        do {
            let ids = included.map { CGWindowID($0.windowNumber) }
            let stream = SCStream(filter: try Capture.filter(screen, await Capture.content(), including: ids), configuration: cfg, delegate: self)
            self.stream = stream
            try beginSegment()
            try await stream.startCapture()
        } catch {
            output = nil // never started, so there's no "finished" callback to wait for
            await discard()
            throw error
        }
    }

    func beginSegment() throws {
        guard let stream else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("glint-\(UUID().uuidString).mp4")
        let rc = SCRecordingOutputConfiguration()
        rc.outputURL = url
        rc.outputFileType = .mp4
        rc.videoCodecType = .h264
        let out = SCRecordingOutput(configuration: rc, delegate: self)
        try stream.addRecordingOutput(out)
        output = out
        segments.append(url)
    }

    func endSegment() async {
        guard let stream, let out = output else { return }
        output = nil
        let id = ObjectIdentifier(out)
        await withCheckedContinuation { c in
            waiting = (id, c)
            do { try stream.removeRecordingOutput(out) } catch { segmentFinished(id) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.segmentFinished(id) } // safety net if the delegate never fires
        }
    }

    func pause() async { await endSegment() }
    func resume() throws { try beginSegment() }

    func restart() async throws {
        await endSegment()
        deleteSegments()
        try beginSegment()
    }

    /// Ends the recording and returns one video file (in the temp folder), or nil if nothing was recorded.
    func stop() async -> URL? {
        await endSegment()
        try? await stream?.stopCapture()
        stream = nil
        clicks?.close()
        clicks = nil
        let parts = segments.filter { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 0 }
        segments = []
        guard parts.count > 1 else { return parts.first }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("glint-\(UUID().uuidString).mp4")
        do {
            try await Self.join(parts, to: out)
            parts.forEach { try? FileManager.default.removeItem(at: $0) }
            return out
        } catch {
            Toast.show("Couldn't join paused segments: \(error.localizedDescription)", seconds: 3)
            return parts.first
        }
    }

    func discard() async {
        await endSegment()
        try? await stream?.stopCapture()
        stream = nil
        clicks?.close()
        clicks = nil
        deleteSegments()
    }

    func deleteSegments() {
        segments.forEach { try? FileManager.default.removeItem(at: $0) }
        segments = []
    }

    static func join(_ parts: [URL], to out: URL) async throws {
        let comp = AVMutableComposition()
        var at = CMTime.zero
        for url in parts {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration)
            try await comp.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: asset, at: at)
            at = at + duration
        }
        guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else { throw GlintError("Export unavailable") }
        try await ex.export(to: out, as: .mp4)
    }

    /// Matched by id: a late callback for one segment must not cut the next one short.
    func segmentFinished(_ id: ObjectIdentifier) {
        if let output, ObjectIdentifier(output) == id { self.output = nil } // ended by itself
        guard let w = waiting, w.id == id else { return }
        waiting = nil
        w.done.resume()
    }

    nonisolated func recordingOutputDidFinishRecording(_ output: SCRecordingOutput) {
        let id = ObjectIdentifier(output)
        Task { @MainActor in self.segmentFinished(id) }
    }

    /// The display went away, or the user stopped sharing from the menu bar.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in self.onInterrupted(error) }
    }

    nonisolated func recordingOutput(_ output: SCRecordingOutput, didFailWithError error: Error) {
        let id = ObjectIdentifier(output)
        Task { @MainActor in
            self.segmentFinished(id)
            self.onInterrupted(error)
        }
    }
}

/// Round, draggable webcam preview that appears in the recording.
@MainActor
final class CameraBubble {
    let window: NSPanel
    let session = AVCaptureSession()

    init?(screen: NSScreen, rect: CGRect) {
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return nil }
        session.sessionPreset = .high
        session.addInput(input)
        let d = min(200, rect.width / 3, rect.height / 3)
        window = NSPanel.floating(CGRect(x: 0, y: 0, width: d, height: d), level: .aboveOverlay)
        window.isMovableByWindowBackground = true
        let view = NSView(frame: CGRect(x: 0, y: 0, width: d, height: d))
        view.wantsLayer = true
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        layer.cornerRadius = d / 2
        layer.masksToBounds = true
        layer.borderWidth = 3
        layer.borderColor = NSColor.white.cgColor
        if let c = layer.connection, c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = true
        }
        view.layer?.addSublayer(layer)
        window.contentView = view
        place(screen: screen, rect: rect)
        window.orderFrontRegardless()
        let s = session
        DispatchQueue.global(qos: .userInitiated).async { s.startRunning() }
    }

    /// Bottom-right corner, inside the area.
    func place(screen: NSScreen, rect: CGRect) {
        let d = window.frame.width, f = screen.frame
        window.setFrameOrigin(NSPoint(x: f.minX + rect.maxX - d - 20, y: f.maxY - rect.maxY + 20))
    }

    func close() {
        let s = session
        DispatchQueue.global().async { s.stopRunning() }
        window.orderOut(nil)
    }
}

/// Transparent window over the recorded area that draws a ripple on every click.
@MainActor
final class ClickOverlay {
    let window: NSWindow
    var monitor: Any?

    init(screen: NSScreen, rect: CGRect) {
        window = NSPanel.floating(screen.windowFrame(rect), level: .statusBar)
        window.ignoresMouseEvents = true
        window.hasShadow = false
        let view = NSView()
        view.wantsLayer = true
        window.contentView = view
        window.orderFrontRegardless()
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.ripple(at: NSEvent.mouseLocation) }
        }
    }

    func ripple(at p: NSPoint) {
        guard window.frame.contains(p), let host = window.contentView?.layer else { return }
        let l = CAShapeLayer()
        l.path = CGPath(ellipseIn: CGRect(x: -22, y: -22, width: 44, height: 44), transform: nil)
        l.position = CGPoint(x: p.x - window.frame.minX, y: p.y - window.frame.minY)
        l.fillColor = NSColor.systemYellow.withAlphaComponent(0.35).cgColor
        l.strokeColor = NSColor.systemYellow.cgColor
        l.lineWidth = 2
        l.opacity = 0
        host.addSublayer(l)
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.4
        scale.toValue = 1.3
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.55
        CATransaction.begin()
        CATransaction.setCompletionBlock { l.removeFromSuperlayer() }
        l.add(group, forKey: nil)
        CATransaction.commit()
    }

    func close() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window.orderOut(nil)
    }
}

// MARK: - GIF

enum GIF {
    static func make(from url: URL, to out: URL? = nil, progress: @MainActor (Double) -> Void = { _ in }) async throws -> URL {
        // GIF delays are whole centiseconds, so 30 fps really plays at 33. Sample at that same interval to keep real-time speed.
        let delay = (100 / Double(max(Prefs.d.integer(forKey: "gifFps"), 1))).rounded() / 100
        let maxWidth = Prefs.d.integer(forKey: "gifWidth")
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        if maxWidth > 0 { gen.maximumSize = CGSize(width: maxWidth, height: maxWidth * 4) } // bounding box; aspect is kept
        let count = max(1, Int(duration / delay))
        let out = out ?? url.deletingPathExtension().appendingPathExtension("gif")
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw GlintError("Can't write GIF")
        }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frame = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary
        for i in 0 ..< count {
            let img = try await gen.image(at: CMTime(seconds: Double(i) * delay, preferredTimescale: 600)).image
            CGImageDestinationAddImage(dest, img, frame)
            await progress(Double(i + 1) / Double(count))
        }
        guard CGImageDestinationFinalize(dest) else { throw GlintError("Can't write GIF") }
        return out
    }
}

// MARK: - Trim (AVKit's built-in trimming UI)

@MainActor
enum Trim {
    static func open(_ url: URL) {
        let view = AVPlayerView()
        view.player = AVPlayer(url: url)
        view.controlsStyle = .inline
        let w = DocWindow(title: "Trim — \(url.lastPathComponent)", size: CGSize(width: 860, height: 540), content: view)
        w.onClose = { [weak view] in view?.player?.pause(); view?.player = nil } // or the sound plays on
        begin(view, w, url, tries: 30)
    }

    static func begin(_ view: AVPlayerView, _ w: NSWindow, _ url: URL, tries: Int) {
        guard view.canBeginTrimming else {
            if tries > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { begin(view, w, url, tries: tries - 1) } }
            return
        }
        view.beginTrimming { result in
            DispatchQueue.main.async {
                guard result == .okButton, let item = view.player?.currentItem else { return w.close() }
                let start = item.reversePlaybackEndTime.isValid ? item.reversePlaybackEndTime : .zero
                let end = item.forwardPlaybackEndTime.isValid ? item.forwardPlaybackEndTime : item.duration
                view.player?.pause()
                view.player = nil
                Task {
                    let tmp = url.deletingLastPathComponent().appendingPathComponent(".trim-\(UUID().uuidString).mp4")
                    do {
                        guard let ex = AVAssetExportSession(asset: item.asset, presetName: AVAssetExportPresetPassthrough) else {
                            throw GlintError("Export unavailable")
                        }
                        ex.timeRange = CMTimeRange(start: start, end: end)
                        try await ex.export(to: tmp, as: .mp4)
                        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
                        QuickOverlay.show(url)
                    } catch {
                        try? FileManager.default.removeItem(at: tmp)
                        Toast.show("Trim failed: \(error.localizedDescription)", seconds: 3)
                    }
                    w.close()
                }
            }
        }
    }
}
