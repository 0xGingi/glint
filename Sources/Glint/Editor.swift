import AppKit
import CoreImage
import SwiftUI

enum Tool: String, CaseIterable, Identifiable {
    case select, arrow, rectangle, filled, ellipse, line, pen, highlighter, text, counter, spotlight, pixelate, blur, crop
    var id: Self { self }
    var icon: String {
        switch self {
        case .select: "cursorarrow"
        case .arrow: "arrow.up.right"
        case .rectangle: "rectangle"
        case .filled: "rectangle.fill"
        case .ellipse: "circle"
        case .line: "line.diagonal"
        case .pen: "scribble"
        case .highlighter: "highlighter"
        case .text: "textformat"
        case .counter: "1.circle"
        case .spotlight: "flashlight.on.fill"
        case .pixelate: "checkerboard.rectangle"
        case .blur: "drop.halffull"
        case .crop: "crop"
        }
    }

    /// Single-key shortcut in the editor.
    var key: Character {
        switch self {
        case .select: "v"
        case .arrow: "a"
        case .rectangle: "r"
        case .filled: "f"
        case .ellipse: "o"
        case .line: "l"
        case .pen: "p"
        case .highlighter: "h"
        case .text: "t"
        case .counter: "n"
        case .spotlight: "s"
        case .pixelate: "x"
        case .blur: "b"
        case .crop: "c"
        }
    }

    var isBox: Bool { [.rectangle, .filled, .ellipse, .spotlight, .pixelate, .blur, .crop].contains(self) }
}

struct Mark {
    var tool: Tool
    var color: NSColor
    var width: CGFloat
    var points: [CGPoint]
    var text = ""
    var number = 0
    var rect: CGRect {
        let a = points[0], b = points.last!
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}

struct Backdrop {
    let name: String
    let colors: [NSColor]
}

final class EditorModel: ObservableObject {
    let url: URL
    let image: NSImage
    let pixelated: NSImage
    let blurred: NSImage
    let scale: CGFloat // pixels per point
    @Published var tool = Tool.arrow
    @Published var color = NSColor.systemRed { didSet { updateSelected { $0.color = color } } }
    @Published var width: CGFloat = 4 { didSet { updateSelected { $0.width = width } } }
    @Published var marks: [Mark] = []
    @Published var crop: CGRect?
    @Published var live: Mark?
    @Published var selected: Int?
    @Published var background: Int? { didSet { dirty = true } }
    @Published var padding: CGFloat = 64 { didSet { dirty = true } }
    var dirty = false // edits that haven't been saved or copied
    var commitText = {} // set by the canvas: finishes the text being typed, if any
    /// Edits are always PNG, so anything else (JPEG, GIF…) is saved as a new file instead of being overwritten.
    lazy var output = savesInPlace ? url : Store.newURL("png")
    var savesInPlace: Bool { url.pathExtension.lowercased() == "png" }
    var undoStack: [([Mark], CGRect?)] = []
    var redoStack: [([Mark], CGRect?)] = []

    static let palette: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .black, .white]
    static let backgrounds: [Backdrop] = [
        Backdrop(name: "Sunset", colors: [NSColor(hex: 0xFF5F6D), NSColor(hex: 0xFFC371)]),
        Backdrop(name: "Ocean", colors: [NSColor(hex: 0x2193B0), NSColor(hex: 0x6DD5ED)]),
        Backdrop(name: "Grape", colors: [NSColor(hex: 0x8E2DE2), NSColor(hex: 0x4A00E0)]),
        Backdrop(name: "Mint", colors: [NSColor(hex: 0x11998E), NSColor(hex: 0x38EF7D)]),
        Backdrop(name: "Graphite", colors: [NSColor(hex: 0x232526), NSColor(hex: 0x414345)]),
        Backdrop(name: "Paper", colors: [NSColor(hex: 0xF5F7FA), NSColor(hex: 0xC3CFE2)]),
    ]

    convenience init?(url: URL) {
        guard let image = NSImage(contentsOf: url) else { return nil }
        self.init(image: image, url: url)
    }

    init?(image: NSImage, url: URL) {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        self.url = url
        self.image = image
        scale = CGFloat(cg.width) / image.size.width
        let ci = CIImage(cgImage: cg), ctx = CIContext()
        func make(_ f: CIImage) -> NSImage { ctx.createCGImage(f.cropped(to: ci.extent), from: ci.extent).map { NSImage(cgImage: $0, size: image.size) } ?? image }
        pixelated = make(ci.applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: max(8, CGFloat(cg.width) / 70)]))
        blurred = make(ci.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(10, CGFloat(cg.width) / 80)]))
    }

    // MARK: editing

    func snapshot() {
        undoStack.append((marks, crop))
        redoStack = []
        dirty = true
    }

    func add(_ m: Mark) {
        snapshot()
        marks.append(m)
        if ![.pen, .highlighter, .counter].contains(m.tool) { selected = marks.count - 1 }
    }

    func undo() {
        commitText()
        guard let s = undoStack.popLast() else { return }
        dirty = true
        redoStack.append((marks, crop))
        (marks, crop) = s
        selected = nil
    }

    func redo() {
        commitText()
        guard let s = redoStack.popLast() else { return }
        dirty = true
        undoStack.append((marks, crop))
        (marks, crop) = s
        selected = nil
    }

    func deleteSelected() {
        guard let i = selected, marks.indices.contains(i) else { return }
        snapshot()
        marks.remove(at: i)
        selected = nil
    }

    func updateSelected(_ f: (inout Mark) -> Void) {
        guard let i = selected, marks.indices.contains(i) else { return }
        snapshot()
        f(&marks[i])
    }

    var nextCounter: Int { (marks.filter { $0.tool == .counter }.map(\.number).max() ?? 0) + 1 }
    var full: CGRect { CGRect(origin: .zero, size: image.size) }
    var content: CGRect { (crop ?? full).intersection(full) }
    /// What the canvas shows, and what gets exported.
    var extent: CGRect { background != nil ? content.insetBy(dx: -padding, dy: -padding) : full }
    func hitIndex(_ p: CGPoint) -> Int? { marks.indices.reversed().first { Self.hit(marks[$0], p) } }

    /// Finishes a drag. Judged by its full bounds, not its end points: a closed pen loop ends where it began.
    func finish(_ m: Mark) {
        let b = Self.bounds(m)
        guard m.tool.isBox ? min(b.width, b.height) > 1 && max(b.width, b.height) > 3 : max(b.width, b.height) > 3 else { return }
        guard m.tool == .crop else { return add(m) }
        let r = m.rect.intersection(full)
        guard r.width >= 1, r.height >= 1 else { return } // entirely outside the image
        snapshot()
        crop = r
    }

    // MARK: rendering

    /// The visible part of the image; effects must not leak past it onto the background.
    var card: NSBezierPath { background != nil ? NSBezierPath(roundedRect: content, xRadius: 10, yRadius: 10) : NSBezierPath(rect: full) }

    /// Draws everything in image points into the current (flipped) NSGraphicsContext.
    func render() {
        if let bg = background {
            NSGradient(colors: Self.backgrounds[bg].colors)?.draw(in: content.insetBy(dx: -padding, dy: -padding), angle: -45)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
            shadow.shadowBlurRadius = 30
            shadow.shadowOffset = NSSize(width: 0, height: -10)
            shadow.set()
            NSColor.white.setFill()
            card.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSGraphicsContext.saveGraphicsState()
            card.addClip()
            drawImage(image)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            drawImage(image)
        }
        let all = marks + [live].compactMap { $0 }
        let spots = all.filter { $0.tool == .spotlight }
        if !spots.isEmpty {
            NSGraphicsContext.saveGraphicsState()
            card.addClip()
            for s in spots { // clip out one at a time, so overlapping spotlights stay lit
                let outside = NSBezierPath(rect: full.union(s.rect))
                outside.append(NSBezierPath(roundedRect: s.rect, xRadius: 8, yRadius: 8))
                outside.windingRule = .evenOdd
                outside.addClip()
            }
            NSColor.black.withAlphaComponent(0.55).setFill()
            full.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        for m in all where m.tool != .crop && m.tool != .spotlight { draw(m) }
    }

    func drawImage(_ img: NSImage) {
        img.draw(in: full, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    func draw(_ m: Mark) {
        m.color.setStroke()
        m.color.setFill()
        let w = m.width
        switch m.tool {
        case .rectangle, .ellipse:
            let p = m.tool == .rectangle ? NSBezierPath(roundedRect: m.rect, xRadius: w / 2, yRadius: w / 2) : NSBezierPath(ovalIn: m.rect)
            p.lineWidth = w
            p.stroke()
        case .filled:
            NSBezierPath(roundedRect: m.rect, xRadius: 3, yRadius: 3).fill()
        case .line:
            let p = NSBezierPath()
            p.move(to: m.points[0]); p.line(to: m.points.last!)
            p.lineWidth = w
            p.lineCapStyle = .round
            p.stroke()
        case .arrow:
            let a = m.points[0], b = m.points.last!
            let angle = atan2(b.y - a.y, b.x - a.x), head = max(14, w * 4)
            func pt(_ r: CGFloat, _ t: CGFloat) -> CGPoint { CGPoint(x: b.x - r * cos(angle + t), y: b.y - r * sin(angle + t)) }
            let shaft = NSBezierPath()
            shaft.move(to: a); shaft.line(to: pt(head * 0.8, 0))
            shaft.lineWidth = w
            shaft.lineCapStyle = .round
            shaft.stroke()
            let tip = NSBezierPath()
            tip.move(to: b); tip.line(to: pt(head, 0.45)); tip.line(to: pt(head, -0.45)); tip.close()
            tip.fill()
        case .pen, .highlighter:
            let p = NSBezierPath()
            p.move(to: m.points[0])
            m.points.dropFirst().forEach { p.line(to: $0) }
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            if m.tool == .highlighter {
                p.lineWidth = w * 5
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.compositingOperation = .multiply
                m.color.withAlphaComponent(0.45).setStroke()
                p.stroke()
                NSGraphicsContext.restoreGraphicsState()
            } else {
                p.lineWidth = w
                p.stroke()
            }
        case .text:
            NSAttributedString(string: m.text, attributes: Self.textAttrs(m.color, w)).draw(at: m.points[0])
        case .counter:
            let r = Self.bounds(m)
            NSBezierPath(ovalIn: r).fill()
            let s = NSAttributedString(string: "\(m.number)", attributes: [
                .font: NSFont.systemFont(ofSize: r.width * 0.55, weight: .bold),
                .foregroundColor: m.color.isLight ? NSColor.black : NSColor.white,
            ])
            s.draw(at: CGPoint(x: r.midX - s.size().width / 2, y: r.midY - s.size().height / 2))
        case .pixelate, .blur:
            NSGraphicsContext.saveGraphicsState()
            card.addClip()
            NSBezierPath(rect: m.rect).addClip()
            drawImage(m.tool == .pixelate ? pixelated : blurred)
            NSGraphicsContext.restoreGraphicsState()
        case .crop, .spotlight, .select:
            break
        }
    }

    static func textAttrs(_ color: NSColor, _ width: CGFloat) -> [NSAttributedString.Key: Any] {
        let shadow = NSShadow()
        shadow.shadowColor = (color.isLight ? NSColor.black : NSColor.white).withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 2
        return [.font: NSFont.systemFont(ofSize: 12 + width * 3, weight: .bold), .foregroundColor: color, .shadow: shadow]
    }

    /// Writes the edited image to `output`; false (after telling the user) if that failed.
    @MainActor func save() -> Bool {
        commitText()
        do {
            guard let img = export() else { throw GlintError("nothing to export") }
            try Store.png(img, scale: scale).write(to: output, options: .atomic)
        } catch {
            Toast.show("Couldn't save: \(error.localizedDescription)", seconds: 3)
            return false
        }
        dirty = false
        if output != url { Toast.show("Saved as \(output.lastPathComponent)") }
        return true
    }

    /// Full-resolution flattened image.
    func export() -> CGImage? {
        let r = background != nil ? extent : content
        let w = Int(r.width * scale), h = Int(r.height * scale)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -r.minX, y: -r.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        render()
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }

    // MARK: geometry (static so the self-test can poke at it)

    static func bounds(_ m: Mark) -> CGRect {
        switch m.tool {
        case .text:
            return CGRect(origin: m.points[0], size: NSAttributedString(string: m.text, attributes: textAttrs(m.color, m.width)).size())
        case .counter:
            let d = max(26, m.width * 7), c = m.points[0]
            return CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
        default:
            let xs = m.points.map(\.x), ys = m.points.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
    }

    static func hit(_ m: Mark, _ p: CGPoint) -> Bool {
        let tol = max(6, m.width * 1.5)
        switch m.tool {
        case .rectangle, .ellipse: // the outline, so you can still draw inside a box
            return m.rect.insetBy(dx: -tol, dy: -tol).contains(p) && !m.rect.insetBy(dx: tol, dy: tol).contains(p)
        case .line, .arrow:
            return dist(p, m.points[0], m.points.last!) < tol
        case .pen, .highlighter:
            let t = m.tool == .highlighter ? m.width * 2.5 + 4 : tol
            return zip(m.points, m.points.dropFirst()).contains { dist(p, $0, $1) < t }
        default:
            return bounds(m).insetBy(dx: -4, dy: -4).contains(p)
        }
    }

    /// Drag handles: two endpoints for lines/arrows; corners TL, TR, BL, BR for boxes (opposite of i is 3 - i).
    static func handles(_ m: Mark) -> [CGPoint] {
        if m.tool == .line || m.tool == .arrow { return [m.points[0], m.points.last!] }
        guard m.tool.isBox else { return [] }
        let r = m.rect
        return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
    }

    static func dist(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
        let t = l2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// Shift-drag: square boxes, 45° lines.
    static func constrain(_ a: CGPoint, _ p: CGPoint, box: Bool) -> CGPoint {
        let dx = p.x - a.x, dy = p.y - a.y
        if box {
            let s = max(abs(dx), abs(dy))
            return CGPoint(x: a.x + (dx < 0 ? -s : s), y: a.y + (dy < 0 ? -s : s))
        }
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4), len = hypot(dx, dy)
        return CGPoint(x: a.x + len * cos(angle), y: a.y + len * sin(angle))
    }

    static func selfTest() {
        func near(_ a: CGPoint, _ b: CGPoint) -> Bool { hypot(a.x - b.x, a.y - b.y) < 0.001 }
        precondition(dist(CGPoint(x: 5, y: 5), .zero, CGPoint(x: 10, y: 0)) == 5, "dist to segment")
        precondition(dist(CGPoint(x: 20, y: 0), .zero, CGPoint(x: 10, y: 0)) == 10, "dist past the end")
        let box = Mark(tool: .rectangle, color: .red, width: 4, points: [CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 60)])
        precondition(hit(box, CGPoint(x: 10, y: 30)) && !hit(box, CGPoint(x: 60, y: 35)), "box outline only")
        precondition(hit(Mark(tool: .filled, color: .red, width: 4, points: box.points), CGPoint(x: 60, y: 35)), "filled box is solid")
        let hs = handles(box)
        precondition(hs.count == 4 && near(hs[0], CGPoint(x: 10, y: 10)) && near(hs[3], CGPoint(x: 110, y: 60)), "corner handles")
        let diag = hypot(10, 9) / 2.squareRoot()
        precondition(near(constrain(.zero, CGPoint(x: 10, y: 9), box: false), CGPoint(x: diag, y: diag)), "45°")
        precondition(near(constrain(.zero, CGPoint(x: -10, y: 4), box: true), CGPoint(x: -10, y: 10)), "square")

        let img = NSImage(size: NSSize(width: 40, height: 30), flipped: false) { r in NSColor.gray.setFill(); r.fill(); return true }
        let m = EditorModel(image: img, url: URL(fileURLWithPath: "/dev/null"))!
        m.add(box)
        m.updateSelected { $0.points = $0.points.map { CGPoint(x: $0.x + 5, y: $0.y) } }
        precondition(m.marks[0].points[0].x == 15, "move")
        m.undo()
        precondition(m.marks[0].points[0].x == 10, "undo move")
        m.undo()
        precondition(m.marks.isEmpty, "undo add")
        m.redo(); m.redo()
        precondition(m.marks[0].points[0].x == 15, "redo")
        m.background = 0
        m.padding = 10
        let out = m.export()!
        precondition(out.width == Int(60 * m.scale) && out.height == Int(50 * m.scale), "background adds padding")

        // finish(): what a drag turns into
        let n = EditorModel(image: img, url: URL(fileURLWithPath: "/dev/null.jpg"))!
        func drag(_ t: Tool, _ pts: [(CGFloat, CGFloat)]) { n.finish(Mark(tool: t, color: .red, width: 4, points: pts.map { CGPoint(x: $0.0, y: $0.1) })) }
        drag(.pen, [(5, 5), (30, 5), (30, 25), (5, 6)])
        precondition(n.marks.count == 1 && n.dirty, "closed pen loop is kept")
        drag(.crop, [(100, 100), (200, 200)])
        drag(.crop, [(5, 5), (35, 5)])
        precondition(n.crop == nil, "crop outside the image or without height is ignored")
        drag(.crop, [(-10, -10), (20, 20)])
        precondition(n.crop == CGRect(x: 0, y: 0, width: 20, height: 20), "crop is clamped to the image")
        precondition(!n.savesInPlace, "a JPEG is never overwritten with PNG data")

        func pixel(_ m: EditorModel, _ x: CGFloat, _ y: CGFloat) -> CGFloat {
            NSBitmapImageRep(cgImage: m.export()!).colorAt(x: Int(x * m.scale), y: Int(y * m.scale))!.usingColorSpace(.sRGB)!.brightnessComponent
        }
        let s = EditorModel(image: img, url: n.url)!
        let plain = pixel(s, 15, 15)
        for x in [2.0, 10.0] { s.add(Mark(tool: .spotlight, color: .red, width: 4, points: [CGPoint(x: x, y: 2), CGPoint(x: x + 20, y: 28)])) }
        precondition(abs(pixel(s, 15, 15) - plain) < 0.02 && pixel(s, 37, 15) < plain - 0.1, "overlapping spotlights stay lit")
    }
}

extension NSColor {
    convenience init(hex: Int) {
        self.init(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    var isLight: Bool { (usingColorSpace(.sRGB)?.brightnessComponent ?? 0) > 0.8 && (usingColorSpace(.sRGB)?.saturationComponent ?? 1) < 0.3 }
}

// MARK: - Canvas

final class DrawView: NSView, NSTextFieldDelegate {
    let m: EditorModel
    var field: NSTextField?
    var fieldPoint = CGPoint.zero
    var fieldIsEdit = false

    enum Drag { case none, draw, move(CGPoint), resize(fixed: CGPoint?, endpoint: Int?) }
    var drag = Drag.none
    var snapshotted = false

    init(model: EditorModel) {
        m = model
        super.init(frame: .zero)
        model.commitText = { [weak self] in self?.commitText() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    var zoom: CGFloat { min((bounds.width - 40) / m.extent.width, (bounds.height - 40) / m.extent.height, 1) }
    var offset: CGPoint {
        CGPoint(x: (bounds.width - m.extent.width * zoom) / 2 - m.extent.minX * zoom,
                y: (bounds.height - m.extent.height * zoom) / 2 - m.extent.minY * zoom)
    }

    func toImage(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        return CGPoint(x: (p.x - offset.x) / zoom, y: (p.y - offset.y) / zoom)
    }

    override func draw(_ dirty: NSRect) {
        NSColor.underPageBackgroundColor.setFill()
        bounds.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.translateBy(x: offset.x, y: offset.y)
        ctx.scaleBy(x: zoom, y: zoom)
        m.render()

        let cropRect = m.live?.tool == .crop ? m.live?.rect : (m.background == nil ? m.crop : nil)
        if let c = cropRect {
            let dim = NSBezierPath(rect: m.full)
            dim.append(NSBezierPath(rect: c))
            dim.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.55).setFill()
            dim.fill()
            NSColor.white.setStroke()
            let b = NSBezierPath(rect: c)
            b.lineWidth = 1 / zoom
            b.setLineDash([4 / zoom, 4 / zoom], count: 2, phase: 0)
            b.stroke()
        }

        if let i = m.selected, m.marks.indices.contains(i) {
            let mk = m.marks[i]
            NSColor.controlAccentColor.setStroke()
            if mk.tool != .line, mk.tool != .arrow {
                let box = NSBezierPath(rect: EditorModel.bounds(mk).insetBy(dx: -4 / zoom, dy: -4 / zoom))
                box.lineWidth = 1 / zoom
                box.setLineDash([4 / zoom, 3 / zoom], count: 2, phase: 0)
                box.stroke()
            }
            for h in EditorModel.handles(mk) {
                let s = 9 / zoom
                let r = NSBezierPath(ovalIn: CGRect(x: h.x - s / 2, y: h.y - s / 2, width: s, height: s))
                NSColor.white.setFill()
                r.fill()
                r.lineWidth = 1.5 / zoom
                r.stroke()
            }
        }
        ctx.restoreGState()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: m.tool == .text ? .iBeam : m.tool == .select ? .arrow : .crosshair) }

    override func mouseDown(with e: NSEvent) {
        commitText()
        window?.makeFirstResponder(self)
        let p = toImage(e)
        snapshotted = false
        if e.clickCount == 2, let i = m.hitIndex(p), m.marks[i].tool == .text { return editText(i) }

        if let i = m.selected, m.marks.indices.contains(i) {
            let mk = m.marks[i], hs = EditorModel.handles(mk)
            if let h = hs.firstIndex(where: { hypot($0.x - p.x, $0.y - p.y) < 8 / zoom }) {
                drag = mk.tool.isBox ? .resize(fixed: hs[3 - h], endpoint: nil) : .resize(fixed: nil, endpoint: h)
                return
            }
            if EditorModel.hit(mk, p) { drag = .move(p); return }
        }
        if m.tool == .select {
            m.selected = m.hitIndex(p)
            drag = m.selected == nil ? .none : .move(p)
            return
        }
        m.selected = nil
        switch m.tool {
        case .text: beginText(at: p, text: "", edit: false)
        case .counter: m.add(Mark(tool: .counter, color: m.color, width: m.width, points: [p], number: m.nextCounter))
        default:
            m.live = Mark(tool: m.tool, color: m.color, width: m.width, points: [p, p])
            drag = .draw
        }
    }

    override func mouseDragged(with e: NSEvent) {
        var p = toImage(e)
        switch drag {
        case .draw:
            guard var live = m.live else { return }
            if live.tool == .pen || live.tool == .highlighter {
                live.points.append(p)
            } else {
                if e.modifierFlags.contains(.shift) { p = EditorModel.constrain(live.points[0], p, box: live.tool.isBox) }
                live.points[1] = p
            }
            m.live = live
        case let .move(last):
            mutate { mk in mk.points = mk.points.map { CGPoint(x: $0.x + p.x - last.x, y: $0.y + p.y - last.y) } }
            drag = .move(p)
        case let .resize(fixed, endpoint):
            mutate { mk in
                if let fixed {
                    mk.points = [fixed, e.modifierFlags.contains(.shift) ? EditorModel.constrain(fixed, p, box: true) : p]
                } else if endpoint == 0 {
                    mk.points[0] = p
                } else {
                    mk.points[mk.points.count - 1] = p
                }
            }
        case .none:
            break
        }
    }

    override func mouseUp(with e: NSEvent) {
        defer { drag = .none }
        guard case .draw = drag, let live = m.live else { return }
        m.live = nil
        m.finish(live)
    }

    func mutate(_ f: (inout Mark) -> Void) {
        guard let i = m.selected, m.marks.indices.contains(i) else { return }
        if !snapshotted { m.snapshot(); snapshotted = true }
        f(&m.marks[i])
    }

    override func keyDown(with e: NSEvent) {
        snapshotted = false
        let step: CGFloat = e.modifierFlags.contains(.shift) ? 10 : 1
        switch Int(e.keyCode) {
        case 51, 117: m.deleteSelected() // delete, forward delete
        case 53: m.selected = nil // esc
        case 123: mutate { mk in mk.points = mk.points.map { CGPoint(x: $0.x - step, y: $0.y) } }
        case 124: mutate { mk in mk.points = mk.points.map { CGPoint(x: $0.x + step, y: $0.y) } }
        case 125: mutate { mk in mk.points = mk.points.map { CGPoint(x: $0.x, y: $0.y + step) } }
        case 126: mutate { mk in mk.points = mk.points.map { CGPoint(x: $0.x, y: $0.y - step) } }
        default:
            if e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
               let c = e.charactersIgnoringModifiers?.lowercased().first, let t = Tool.allCases.first(where: { $0.key == c }) {
                m.tool = t
                window?.invalidateCursorRects(for: self)
            } else {
                super.keyDown(with: e)
            }
        }
    }

    func editText(_ i: Int) {
        let mk = m.marks[i]
        m.snapshot()
        m.marks.remove(at: i)
        m.selected = nil
        (m.color, m.width) = (mk.color, mk.width)
        beginText(at: mk.points[0], text: mk.text, edit: true)
    }

    func beginText(at p: CGPoint, text: String, edit: Bool) {
        let f = NSTextField(string: text)
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.placeholderString = "Type, then Return"
        f.target = self
        f.action = #selector(commitText)
        f.delegate = self
        field = f
        fieldPoint = p
        fieldIsEdit = edit
        styleField()
        addSubview(f)
        window?.makeFirstResponder(f)
    }

    /// Keeps the text being typed in the current colour, size and zoom.
    func styleField() {
        guard let f = field else { return }
        let size = (EditorModel.textAttrs(m.color, m.width)[.font] as! NSFont).pointSize * zoom
        f.font = NSFont.systemFont(ofSize: size, weight: .bold)
        f.textColor = m.color
        f.frame = CGRect(x: offset.x + fieldPoint.x * zoom - 2, y: offset.y + fieldPoint.y * zoom, width: 420, height: size * 1.35)
    }

    override func layout() {
        super.layout()
        styleField()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(cancelOperation(_:)) else { return false } // esc
        commitText()
        return true
    }

    @objc func commitText() {
        guard let f = field else { return }
        field = nil
        let text = f.stringValue
        f.removeFromSuperview()
        window?.makeFirstResponder(self)
        guard !text.isEmpty else { return }
        let mark = Mark(tool: .text, color: m.color, width: m.width, points: [fieldPoint], text: text)
        if fieldIsEdit { m.marks.append(mark) } else { m.add(mark) } // an edit already snapshotted
    }
}

struct CanvasView: NSViewRepresentable {
    @ObservedObject var model: EditorModel
    func makeNSView(context: Context) -> DrawView { DrawView(model: model) }
    func updateNSView(_ v: DrawView, context: Context) {
        v.needsDisplay = true
        v.styleField()
        v.window?.invalidateCursorRects(for: v)
    }
}

// MARK: - Editor window

struct EditorView: View {
    @ObservedObject var m: EditorModel
    let close: () -> Void
    @State private var showBackground = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                ForEach(Tool.allCases) { t in
                    Button { m.tool = t } label: {
                        Image(systemName: t.icon).frame(width: 30, height: 26)
                            .background(m.tool == t ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    }.buttonStyle(.plain).help("\(t.rawValue.capitalized) (\(String(t.key).uppercased()))")
                }
                Spacer(minLength: 12)
                Button { m.undo() } label: { Image(systemName: "arrow.uturn.backward") }.keyboardShortcut("z").help("Undo")
                Button { m.redo() } label: { Image(systemName: "arrow.uturn.forward") }.keyboardShortcut("z", modifiers: [.command, .shift]).help("Redo")
                Button("Copy") { copy() }.keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Upload") { if m.save() { Uploader.upload(m.output) } }.keyboardShortcut("u")
                Button("Save") { if m.save() { close() } }.keyboardShortcut("s").buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.bar)
            Divider()
            HStack(spacing: 6) {
                ForEach(EditorModel.palette, id: \.self) { c in
                    Button { m.color = c } label: {
                        Circle().fill(Color(nsColor: c)).frame(width: 16, height: 16)
                            .overlay(Circle().strokeBorder(.primary.opacity(m.color == c ? 0.9 : 0.2), lineWidth: m.color == c ? 2 : 1))
                    }.buttonStyle(.plain)
                }
                Picker("", selection: $m.width) {
                    Text("S").tag(CGFloat(2)); Text("M").tag(CGFloat(4)); Text("L").tag(CGFloat(8))
                }.pickerStyle(.segmented).frame(width: 96)
                Button { showBackground.toggle() } label: { Label("Background", systemImage: "square.on.square.dashed") }
                    .popover(isPresented: $showBackground, arrowEdge: .bottom) { backgroundPicker }
                Spacer()
                if m.selected != nil {
                    Button { m.deleteSelected() } label: { Image(systemName: "trash") }.help("Delete selected (⌫)")
                }
                Text("Shift: straight lines / squares · Double-click text to edit").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.bar)
            CanvasView(model: m)
        }
    }

    var backgroundPicker: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                swatch(selected: m.background == nil, fill: AnyShapeStyle(.quaternary)) { m.background = nil }
                    .overlay(Image(systemName: "slash.circle").foregroundStyle(.secondary).allowsHitTesting(false))
                ForEach(EditorModel.backgrounds.indices, id: \.self) { i in
                    swatch(selected: m.background == i, fill: AnyShapeStyle(LinearGradient(
                        colors: EditorModel.backgrounds[i].colors.map { Color(nsColor: $0) }, startPoint: .topLeading, endPoint: .bottomTrailing))) {
                        m.background = i
                    }.help(EditorModel.backgrounds[i].name)
                }
            }
            HStack {
                Text("Padding")
                Slider(value: $m.padding, in: 16 ... 200)
            }.disabled(m.background == nil)
        }
        .padding(14)
        .frame(width: 340)
    }

    func swatch(selected: Bool, fill: AnyShapeStyle, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RoundedRectangle(cornerRadius: 7).fill(fill).frame(width: 34, height: 34)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.accentColor, lineWidth: selected ? 2.5 : 0))
        }.buttonStyle(.plain)
    }

    func copy() {
        m.commitText()
        guard let img = m.export() else { return Toast.show("Couldn't copy the image") }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([NSImage(cgImage: img, size: NSSize(width: CGFloat(img.width) / m.scale, height: CGFloat(img.height) / m.scale))])
        m.dirty = false
        Toast.show("Copied")
    }
}

@MainActor
enum Editor {
    static func open(_ url: URL) {
        guard let model = EditorModel(url: url) else { return Toast.show("Couldn't open the image") }
        let screen = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800)
        let size = CGSize(width: min(max(model.image.size.width + 40, 900), screen.width * 0.9),
                          height: min(max(model.image.size.height + 120, 480), screen.height * 0.9))
        weak var window: DocWindow?
        let w = DocWindow(title: url.lastPathComponent, size: size, content: NSHostingView(rootView: EditorView(m: model, close: { window?.close() })))
        window = w
        w.contentMinSize = CGSize(width: 900, height: 400)
        w.shouldClose = { confirmClose(model) }
    }

    static func confirmClose(_ m: EditorModel) -> Bool {
        m.commitText()
        guard m.dirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Save your changes to “\(m.url.lastPathComponent)”?"
        for title in ["Save", "Cancel", "Don't Save"] { alert.addButton(withTitle: title) }
        alert.buttons[2].hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return m.save()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }
}
