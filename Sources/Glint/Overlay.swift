import AppKit
import AVKit
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Quick Access overlay (bottom-left thumbnails)

@MainActor
enum QuickOverlay {
    static var panels: [NSPanel] = []
    static let size = CGSize(width: 260, height: 170)

    static func show(_ url: URL) {
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: QuickView(url: url, close: { [weak panel] in if let panel { close(panel) } }))
        if let s = visibleFrame { panel.setFrameOrigin(NSPoint(x: s.minX - 24, y: s.minY + 16)) } // slides in from here
        panel.alphaValue = 0
        panels.append(panel)
        panel.orderFrontRegardless()
        layout()
    }

    static func close(_ p: NSPanel) {
        p.orderOut(nil)
        panels.removeAll { $0 === p }
        layout()
    }

    /// The screen you just captured on (where the mouse is), not whichever has key focus.
    static var visibleFrame: CGRect? {
        (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
    }

    // Note: window.animator().setFrameOrigin is a silent no-op; setFrame(_:display:) is what animates.
    static func layout() {
        guard let s = visibleFrame else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            for (i, p) in panels.reversed().enumerated() {
                let origin = CGPoint(x: s.minX + 16, y: s.minY + 16 + CGFloat(i) * (size.height + 14))
                p.animator().setFrame(CGRect(origin: origin, size: size), display: true)
                p.animator().alphaValue = 1
            }
        }
    }
}

struct QuickView: View {
    let url: URL
    let close: () -> Void
    @State private var hover = false
    @State private var thumb: NSImage?

    var isVideo: Bool { ["mp4", "mov"].contains(url.pathExtension.lowercased()) }

    var kind: String? {
        switch url.pathExtension.lowercased() {
        case "gif": "GIF"
        case "mp4", "mov": "VIDEO"
        default: nil
        }
    }

    var body: some View {
        ZStack {
            Group {
                if let thumb { Image(nsImage: thumb).resizable().aspectRatio(contentMode: .fill) } else { Color.black }
            }
            .frame(width: QuickOverlay.size.width, height: QuickOverlay.size.height)
            .clipped()

            if !hover, let kind {
                Text(kind).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.black.opacity(0.6), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(10)
            }

            if hover {
                Rectangle().fill(.black.opacity(0.55))
                VStack(spacing: 8) {
                    pill("Copy", "doc.on.doc") { Clip.copy(file: url); close() }
                    pill("Save As…", "square.and.arrow.down") { saveAs() }
                }
                VStack {
                    HStack {
                        icon("xmark", "Close", close)
                        Spacer()
                        if isVideo {
                            icon("scissors", "Trim") { Trim.open(url); close() }
                        } else {
                            icon("pencil.tip.crop.circle", "Annotate") { Editor.open(url); close() }
                        }
                    }
                    Spacer()
                    HStack {
                        icon("icloud.and.arrow.up", "Upload & copy link") { Uploader.upload(url); close() }
                        Spacer()
                        icon("folder", "Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]); close() }
                        if isVideo {
                            icon("photo.stack", "Convert to GIF") { makeGIF() }
                        } else {
                            icon("pin", "Pin to screen") { Pin.show(url); close() }
                        }
                    }
                }
                .padding(8)
            }
        }
        .frame(width: QuickOverlay.size.width, height: QuickOverlay.size.height)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(0.15)))
        .environment(\.colorScheme, .dark)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .contextMenu {
            Button("Copy") { Clip.copy(file: url); close() }
            Button("Save As…") { saveAs() }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]); close() }
            Button("Upload & Copy Link") { Uploader.upload(url); close() }
            Divider()
            if isVideo {
                Button("Trim…") { Trim.open(url); close() }
                Button("Convert to GIF") { makeGIF() }
            } else {
                Button("Annotate…") { Editor.open(url); close() }
                Button("Pin to Screen") { Pin.show(url); close() }
            }
            Divider()
            Button("Delete", role: .destructive) { try? FileManager.default.trashItem(at: url, resultingItemURL: nil); close() }
            Button("Close", action: close)
        }
        .task { thumb = await Self.thumbnail(url, video: isVideo) }
    }

    func pill(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol).font(.system(size: 13, weight: .semibold))
                .frame(width: 124, height: 32)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
                .foregroundStyle(.white)
                .contentShape(Capsule())
        }
        .buttonStyle(GlassPress())
    }

    func icon(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).frame(width: 28, height: 28)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.18)))
                .foregroundStyle(.white)
                .contentShape(Circle())
        }
        .buttonStyle(GlassPress()).help(help)
    }

    func saveAs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = url.lastPathComponent
        NSApp.activate()
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        try? FileManager.default.removeItem(at: dest)
        try? FileManager.default.copyItem(at: url, to: dest)
        close()
    }

    func makeGIF() {
        close()
        Toast.show("Making GIF…")
        Task {
            do { QuickOverlay.show(try await GIF.make(from: url)) } catch { Toast.show("GIF failed: \(error.localizedDescription)") }
        }
    }

    static func thumbnail(_ url: URL, video: Bool) async -> NSImage? {
        guard video else { return NSImage(contentsOf: url) }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 600, height: 600)
        guard let cg = try? await gen.image(at: .zero).image else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }
}

// MARK: - Pin to screen

@MainActor
enum Pin {
    static var panels: [NSPanel] = []

    static func show(_ url: URL) {
        guard let image = NSImage(contentsOf: url) else { return }
        var size = image.size
        if let s = NSScreen.main?.visibleFrame {
            let k = min(1, s.width * 0.6 / size.width, s.height * 0.6 / size.height)
            size = CGSize(width: size.width * k, height: size.height * k)
        }
        let p = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.hasShadow = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.contentAspectRatio = size
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: PinView(image: image, url: url, close: { [weak p] in
            p?.orderOut(nil)
            panels.removeAll { $0 === p }
        }))
        p.center()
        p.orderFrontRegardless()
        panels.append(p)
    }
}

struct PinView: View {
    let image: NSImage
    let url: URL
    let close: () -> Void
    @State private var hover = false
    @State private var opacity = 1.0

    var body: some View {
        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            .opacity(opacity)
            .overlay(alignment: .topLeading) {
                if hover {
                    Button(action: close) {
                        Image(systemName: "xmark.circle.fill").font(.title2)
                            .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                    }.buttonStyle(.plain).padding(6)
                }
            }
            .onHover { hover = $0 }
            .onTapGesture(count: 2, perform: close)
            .gesture(WindowDragGesture())
            .contextMenu {
                Button("Copy") { Clip.copy(file: url) }
                Button("Annotate") { Editor.open(url) }
                Menu("Opacity") {
                    ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { v in Button("\(Int(v * 100))%") { opacity = v } }
                }
                Divider()
                Button("Close", action: close)
            }
    }
}

