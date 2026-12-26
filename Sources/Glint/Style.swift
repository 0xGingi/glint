import AppKit
import SwiftUI

/// One look for every selection overlay (screenshots, OCR, scrolling, recording).
enum SelectionStyle {
    static func dim(_ bounds: CGRect, hole: CGRect?, alpha: CGFloat = 0.3) {
        let p = NSBezierPath(rect: bounds)
        if let hole { p.append(NSBezierPath(rect: hole)); p.windingRule = .evenOdd }
        NSColor.black.withAlphaComponent(alpha).setFill()
        p.fill()
    }

    static func outline(_ r: CGRect, _ color: NSColor = .white, width: CGFloat = 1) {
        NSColor.black.withAlphaComponent(0.25).setStroke() // halo so it reads on white content too
        let halo = NSBezierPath(rect: r.insetBy(dx: -width - 0.5, dy: -width - 0.5))
        halo.lineWidth = 1
        halo.stroke()
        color.setStroke()
        let p = NSBezierPath(rect: r.insetBy(dx: -width / 2, dy: -width / 2))
        p.lineWidth = width
        p.stroke()
    }

    /// "W × H" just above the top-left corner (inside it if there's no room).
    static func sizeLabel(_ r: CGRect) {
        pill("\(Int(r.width)) × \(Int(r.height))", at: CGPoint(x: r.minX, y: r.minY > 34 ? r.minY - 30 : r.minY + 8), centered: false)
    }

    static func hint(_ text: String, in bounds: CGRect) {
        pill(text, at: CGPoint(x: bounds.midX, y: 48))
    }

    /// Flipped-view coordinates.
    static func pill(_ text: String, at p: CGPoint, centered: Bool = true) {
        let s = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let size = s.size()
        var r = CGRect(x: p.x, y: p.y, width: size.width + 20, height: size.height + 10)
        if centered { r.origin.x -= r.width / 2 }
        NSColor.black.withAlphaComponent(0.72).setFill()
        NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2).fill()
        s.draw(at: CGPoint(x: r.minX + 10, y: r.minY + 5))
    }

    static func handle(at h: CGPoint) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.4)
        shadow.shadowBlurRadius = 3
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: h.x - 5, y: h.y - 5, width: 10, height: 10)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: - Dark glass UI shared by the record bar, scrolling HUD, toasts

extension View {
    /// Floating dark-glass container.
    func glass(cornerRadius: CGFloat = 14) -> some View {
        padding(.horizontal, 12).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(.white.opacity(0.12)))
            .environment(\.colorScheme, .dark)
            .fixedSize()
    }
}

enum Glass {
    static var separator: some View { Rectangle().fill(.white.opacity(0.15)).frame(width: 1, height: 20) }

    static func icon(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(GlassPress()).help(help)
    }

    static func toggle(_ value: Binding<Bool>, on: String, off: String, _ help: String) -> some View {
        Button { value.wrappedValue.toggle() } label: {
            Image(systemName: value.wrappedValue ? on : off)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(value.wrappedValue ? Color.white : Color.white.opacity(0.4))
                .frame(width: 30, height: 30)
                .background(value.wrappedValue ? Color.white.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(GlassPress()).help("\(help): \(value.wrappedValue ? "on" : "off")")
    }

    /// Text button; `tint` makes it the primary action.
    static func pill(_ title: String, symbol: String? = nil, tint: Color? = nil, trailing: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol { Image(systemName: symbol) }
                Text(title).fontWeight(.semibold)
                if let trailing { Text(trailing).foregroundStyle(.white.opacity(0.5)) }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12).frame(height: 30)
            .background(tint ?? Color.white.opacity(0.14), in: Capsule())
            .contentShape(Capsule())
            .fixedSize()
        }
        .buttonStyle(GlassPress())
    }
}

/// Subtle press feedback for plain buttons.
struct GlassPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

// MARK: - Windows

extension NSScreen {
    static var underMouse: NSScreen? { screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? main }

    /// This screen's top-left corner in global CG coordinates (origin top-left of the primary display).
    var cgOrigin: CGPoint { CGPoint(x: frame.minX, y: NSScreen.screens[0].frame.height - frame.maxY) }

    /// Screen-local rect (points, origin top-left) → AppKit window frame.
    func windowFrame(_ r: CGRect) -> CGRect { CGRect(x: frame.minX + r.minX, y: frame.maxY - r.maxY, width: r.width, height: r.height) }
}

extension NSWindow.Level {
    static let aboveOverlay = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
}

extension NSPanel {
    /// Transparent, borderless, on every Space (including fullscreen apps), and never takes focus.
    static func floating(_ rect: CGRect = .zero, level: NSWindow.Level) -> NSPanel {
        let p = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = level
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        return p
    }
}

/// Fullscreen borderless window for picking an area.
final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    convenience init(screen: NSScreen) {
        self.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = .screenSaver
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    }
}

/// Editor and trim windows: kept alive while open, released once closed.
final class DocWindow: NSWindow, NSWindowDelegate {
    static var open: [DocWindow] = []
    var shouldClose: () -> Bool = { true }
    var onClose: () -> Void = {}

    convenience init(title: String, size: CGSize, content: NSView) {
        self.init(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        self.title = title
        isReleasedWhenClosed = false
        contentView = content
        setContentSize(size)
        delegate = self
        center()
        DocWindow.open.append(self)
        NSApp.activate()
        makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { shouldClose() }

    func windowWillClose(_ n: Notification) {
        onClose()
        DispatchQueue.main.async { DocWindow.open.removeAll { $0 === self } }
    }
}
