import AppKit
import Carbon.HIToolbox
import SwiftUI

enum Action: String, CaseIterable, Identifiable {
    var icon: String {
        switch self {
        case .area: "rectangle.dashed"
        case .previous: "arrow.uturn.backward.square"
        case .fullscreen: "macwindow"
        case .window: "macwindow.on.rectangle"
        case .scrolling: "arrow.up.and.down.text.horizontal"
        case .ocr: "text.viewfinder"
        case .record: "record.circle"
        case .recordGIF: "photo.stack"
        }
    }

    case area, previous, fullscreen, window, scrolling, ocr, record, recordGIF
    var id: Self { self }

    var title: String {
        switch self {
        case .area: "Capture Area"
        case .previous: "Capture Previous Area"
        case .fullscreen: "Capture Fullscreen"
        case .window: "Capture Window"
        case .scrolling: "Scrolling Capture"
        case .ocr: "Capture Text (OCR)"
        case .record: "Record Screen"
        case .recordGIF: "Record GIF"
        }
    }

    /// ⌥⇧ + number by default, so we don't fight macOS' own ⌘⇧3/4/5.
    var defaultShortcut: Shortcut {
        let (code, char): (Int, String) = switch self {
        case .area: (kVK_ANSI_4, "4")
        case .previous: (kVK_ANSI_1, "1")
        case .fullscreen: (kVK_ANSI_3, "3")
        case .window: (kVK_ANSI_5, "5")
        case .scrolling: (kVK_ANSI_7, "7")
        case .ocr: (kVK_ANSI_2, "2")
        case .record: (kVK_ANSI_6, "6")
        case .recordGIF: (kVK_ANSI_8, "8")
        }
        return Shortcut(code: code, mods: optionKey | shiftKey, char: char)
    }

    var key: String { "hotkey.\(rawValue)" }

    /// Missing pref = default, "" = cleared by the user.
    var shortcut: Shortcut? {
        guard let raw = Prefs.d.string(forKey: key) else { return defaultShortcut }
        return Shortcut(raw)
    }

    func set(_ s: Shortcut?) {
        if let s { for other in Action.allCases where other != self && other.shortcut == s { Prefs.d.set("", forKey: other.key) } }
        Prefs.d.set(s?.encoded ?? "", forKey: key)
    }
}

struct Shortcut: Equatable {
    var code: Int
    var mods: Int // Carbon modifier mask
    var char: String

    init(code: Int, mods: Int, char: String) {
        self.code = code
        self.mods = mods
        self.char = char
    }

    init?(_ s: String) {
        let parts = s.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3, let code = Int(parts[0]), let mods = Int(parts[1]) else { return nil }
        self.init(code: code, mods: mods, char: parts[2])
    }

    init(event e: NSEvent) {
        let f = e.modifierFlags
        var mods = 0
        if f.contains(.command) { mods |= cmdKey }
        if f.contains(.option) { mods |= optionKey }
        if f.contains(.control) { mods |= controlKey }
        if f.contains(.shift) { mods |= shiftKey }
        self.init(code: Int(e.keyCode), mods: mods, char: e.characters(byApplyingModifiers: [])?.lowercased() ?? "")
    }

    var encoded: String { "\(code):\(mods):\(char)" }

    static let named: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8",
        kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥",
    ]
    var isFunctionKey: Bool { Self.named[code]?.hasPrefix("F") == true }

    var display: String {
        (mods & controlKey != 0 ? "⌃" : "") + (mods & optionKey != 0 ? "⌥" : "") + (mods & shiftKey != 0 ? "⇧" : "")
            + (mods & cmdKey != 0 ? "⌘" : "") + (Self.named[code] ?? char.uppercased())
    }

    var menuFlags: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if mods & cmdKey != 0 { f.insert(.command) }
        if mods & optionKey != 0 { f.insert(.option) }
        if mods & controlKey != 0 { f.insert(.control) }
        if mods & shiftKey != 0 { f.insert(.shift) }
        return f
    }
}

// Carbon is still the only public API for global hotkeys.
enum HotKeys {
    static var refs: [EventHotKeyRef] = []
    static var handler: ((Action) -> Void)?

    static func install(_ h: @escaping (Action) -> Void) {
        handler = h
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let actions = Action.allCases
            if id.id >= 1, Int(id.id) <= actions.count { DispatchQueue.main.async { HotKeys.handler?(actions[Int(id.id) - 1]) } }
            return noErr
        }, 1, &spec, nil, nil)
        reload()
    }

    static func reload() {
        suspend()
        for (i, a) in Action.allCases.enumerated() {
            guard let s = a.shortcut else { continue }
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(s.code), UInt32(s.mods), EventHotKeyID(signature: 0x474C_4E54, id: UInt32(i + 1)), GetApplicationEventTarget(), 0, &ref)
            if let ref { refs.append(ref) }
        }
    }

    static func suspend() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs = []
    }
}

/// Click, then press the new key combo. Esc cancels; the ✕ clears it.
struct ShortcutField: View {
    let action: Action
    @AppStorage var raw: String?
    @State private var recording = false
    @State private var monitor: Any?
    private static var stopActive: (() -> Void)? // only one field records at a time

    init(_ action: Action) {
        self.action = action
        _raw = AppStorage(action.key)
    }

    var current: Shortcut? {
        guard let raw else { return action.defaultShortcut }
        return Shortcut(raw)
    }

    var body: some View {
        LabeledContent(action.title) {
            HStack(spacing: 6) {
                Button(recording ? "Type shortcut…" : (current?.display ?? "None")) { recording ? stop() : start() }
                    .frame(minWidth: 120)
                Button { action.set(nil); HotKeys.reload() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).opacity(current == nil ? 0 : 1).help("Clear")
            }
        }
        .onDisappear { if recording { stop() } }
        // Closing the window doesn't fire onDisappear, and hotkeys stay off for as long as we're recording one.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in if recording { stop() } }
    }

    func start() {
        Self.stopActive?()
        Self.stopActive = stop
        recording = true
        HotKeys.suspend() // so pressing the old combo doesn't fire it
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode == UInt16(kVK_Escape) { stop(); return nil }
            let s = Shortcut(event: e)
            guard s.mods & (cmdKey | optionKey | controlKey) != 0 || s.isFunctionKey else { NSSound.beep(); return nil }
            action.set(s)
            stop()
            return nil
        }
    }

    func stop() {
        Self.stopActive = nil
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        HotKeys.reload()
    }
}
