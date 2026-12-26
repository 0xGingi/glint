import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--selftest") { Stitch.selfTest(); EditorModel.selfTest(); print("selftest ok"); return }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var statusItem: NSStatusItem!
    let menu = NSMenu()
    var scroller: ScrollCapture?
    var lastArea: (screen: NSScreen, rect: CGRect)?
    var windows: [String: NSWindow] = [:]

    func applicationDidFinishLaunching(_ n: Notification) {
        Prefs.registerDefaults()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon("camera.aperture")
        menu.delegate = self
        statusItem.menu = menu
        NSApp.mainMenu = Self.mainMenu()
        HotKeys.install { [unowned self] in run($0) }
    }

    /// Never visible (we're a menu bar app), but without it ⌘V, ⌘A, ⌘W… do nothing in our windows.
    static func mainMenu() -> NSMenu {
        let main = NSMenu()
        for (title, items) in [
            ("Glint", []),
            ("Edit", [("Undo", "undo:", "z"), ("Redo", "redo:", "Z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"),
                      ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")]),
            ("Window", [("Close", "performClose:", "w"), ("Minimize", "performMiniaturize:", "m")]),
        ] as [(String, [(String, String, String)])] {
            let sub = NSMenu(title: title)
            for (name, action, key) in items { sub.addItem(withTitle: name, action: Selector(action), keyEquivalent: key) }
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
        }
        return main
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let s = RecordSession.current, s.isRecording || s.phase == .finishing {
            s.stop()
            Toast.show("Saving your recording first. Quit again when it's done", seconds: 3)
            return .terminateCancel
        }
        return DocWindow.open.allSatisfy { $0.shouldClose() } ? .terminateNow : .terminateCancel
    }

    func setIcon(_ symbol: String) {
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Glint")
        statusItem.button?.imagePosition = .imageLeading
    }

    func run(_ action: Action) {
        switch action {
        case .area: area()
        case .previous: previous()
        case .fullscreen: fullscreen()
        case .window: area(hint: "Click a window to capture it · Esc to cancel")
        case .scrolling: scrolling()
        case .ocr: ocr()
        case .record: record(gif: false)
        case .recordGIF: record(gif: true)
        }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ sel: Selector, to m: NSMenu = menu, icon: String? = nil) {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
            item.target = self
            m.addItem(item)
        }
        func add(_ a: Action, title: String? = nil) {
            let item = NSMenuItem(title: title ?? a.title, action: #selector(menuAction(_:)), keyEquivalent: a.shortcut?.char ?? "")
            item.keyEquivalentModifierMask = a.shortcut?.menuFlags ?? []
            item.image = NSImage(systemSymbolName: a.icon, accessibilityDescription: nil)
            item.representedObject = a.rawValue
            item.target = self
            menu.addItem(item)
        }
        if scroller != nil { add(.scrolling, title: "Finish Scrolling Capture"); menu.addItem(.separator()) }
        add(.area)
        add(.previous)
        add(.fullscreen)
        add(.window)
        add(.scrolling)
        add("Self-Timer (5s)", #selector(selfTimer), icon: "timer")
        menu.addItem(.separator())
        add(.ocr)
        add(.record)
        add(.recordGIF)
        menu.addItem(.separator())

        let recent = NSMenu()
        for url in Store.recent(10) {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            recent.addItem(item)
        }
        let recentItem = NSMenuItem(title: "Recent Captures", action: nil, keyEquivalent: "")
        recentItem.image = NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: nil)
        recentItem.submenu = recent
        recentItem.isEnabled = !recent.items.isEmpty
        menu.addItem(recentItem)
        add("Upload History…", #selector(history), icon: "clock.arrow.circlepath")
        add("Annotate Image…", #selector(openImage), icon: "pencil.tip.crop.circle")
        add("Open Captures Folder", #selector(openFolder), icon: "folder")
        add("Hide Desktop Icons", #selector(toggleDesktop), icon: "eye.slash")
        menu.items.last?.state = Desktop.iconsHidden ? .on : .off
        menu.addItem(.separator())
        add("Settings…", #selector(settings), icon: "gearshape")
        menu.items.last?.keyEquivalent = ","
        add("Quit Glint", #selector(quit), icon: "power")
        menu.items.last?.keyEquivalent = "q"
    }

    @objc func menuAction(_ item: NSMenuItem) {
        if let raw = item.representedObject as? String, let a = Action(rawValue: raw) { run(a) }
    }

    // MARK: actions

    func area(hint: String = AreaPicker.defaultHint) {
        Task {
            guard let sel = await AreaPicker.pick(allowWindow: true, hint: hint) else { return }
            if let wid = sel.windowID { return await shootWindow(wid) }
            lastArea = (sel.screen, sel.rect)
            await guarded { if let img = sel.crop() { try finish(img, scale: sel.scale) } }
        }
    }

    func previous() {
        guard let (screen, rect) = lastArea else { return area() }
        Task { await guarded { try finish(await Capture.shoot(screen: screen, rect: rect), scale: screen.backingScaleFactor) } }
    }

    func fullscreen() {
        guard let screen = NSScreen.underMouse else { return }
        Task { await guarded { try finish(await Capture.shoot(screen: screen), scale: screen.backingScaleFactor) } }
    }

    @objc func selfTimer() {
        Toast.show("Capturing in 5 seconds…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.fullscreen() }
    }

    func shootWindow(_ id: CGWindowID) async {
        await guarded {
            let (img, scale) = try await Capture.shoot(windowID: id)
            let url = Store.newURL("png")
            try Store.png(img, scale: scale).write(to: url)
            if Prefs.d.bool(forKey: "windowBackground"), let m = EditorModel(url: url) {
                m.background = Prefs.d.integer(forKey: "windowBackgroundStyle")
                if let out = m.export() { try Store.png(out, scale: scale).write(to: url) }
            }
            afterCapture(url)
        }
    }

    func ocr() {
        Task {
            guard let sel = await AreaPicker.pick(allowWindow: false, hint: "Select text to copy · Click a window to read all of it · Esc to cancel"), let img = sel.crop() else { return }
            await guarded {
                let text = try await OCR.text(img)
                if text.isEmpty { return Toast.show("No text found") }
                Clip.copy(text: text)
                Toast.show("Copied \(text.count) characters")
            }
        }
    }

    /// The hotkey/menu item starts a session; pressed again it records (while adjusting) or stops.
    func record(gif: Bool) {
        if let s = RecordSession.current {
            switch s.phase {
            case .recording, .paused: s.stop()
            case .adjusting: s.gif = gif; s.start()
            case .finishing: Toast.show("Still saving the last recording…")
            default: break
            }
            return
        }
        guard AreaPicker.active == nil, scroller == nil else { return }
        RecordSession.current = RecordSession(gif: gif, onFinish: { [unowned self] in afterCapture($0) }, onState: { [unowned self] in updateStatus() })
    }

    /// While recording, the menu bar icon becomes a stop button showing the elapsed time.
    func updateStatus() {
        let button = statusItem.button
        if let s = RecordSession.current, s.isRecording {
            statusItem.menu = nil
            button?.target = self
            button?.action = #selector(stopRecording)
            setIcon(s.phase == .paused ? "pause.circle.fill" : "stop.circle.fill")
            button?.contentTintColor = .systemRed
            button?.title = " " + s.timeString
        } else if statusItem.menu == nil {
            statusItem.menu = menu
            button?.action = nil
            button?.contentTintColor = nil
            button?.title = ""
            setIcon("camera.aperture")
        }
    }

    @objc func stopRecording() { RecordSession.current?.stop() }

    func scrolling() {
        if let s = scroller {
            scroller = nil
            s.close()
            Task {
                await guarded {
                    guard let img = s.stitch.compose() else { throw GlintError("nothing to stitch") }
                    try finish(img, scale: s.scale)
                }
            }
            return
        }
        Task {
            guard let sel = await AreaPicker.pick(allowWindow: false, hint: "Select the area to scroll · Esc to cancel") else { return }
            scroller = ScrollCapture(screen: sel.screen, rect: sel.rect, onDone: { self.scrolling() },
                                     onCancel: { self.scroller?.close(); self.scroller = nil })
        }
    }

    @objc func openRecent(_ item: NSMenuItem) {
        if let url = item.representedObject as? URL { QuickOverlay.show(url) }
    }

    @objc func openImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { Editor.open(url) }
    }

    @objc func openFolder() {
        try? FileManager.default.createDirectory(at: Prefs.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Prefs.folder)
    }
    @objc func toggleDesktop() { Desktop.iconsHidden.toggle() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func settings() { show("settings", "Glint Settings", SettingsView(), resizable: false) }
    @objc func history() { show("history", "Upload History", HistoryView(), resizable: true) }

    func show(_ key: String, _ title: String, _ view: some View, resizable: Bool) {
        if windows[key] == nil {
            let w = NSWindow(contentRect: .zero, styleMask: resizable ? [.titled, .closable, .resizable] : [.titled, .closable], backing: .buffered, defer: false)
            w.title = title
            let host = NSHostingView(rootView: view)
            w.contentView = host
            w.setContentSize(host.fittingSize) // before centring, or it centres a zero-size window
            w.isReleasedWhenClosed = false
            w.center()
            windows[key] = w
        }
        NSApp.activate()
        windows[key]?.makeKeyAndOrderFront(nil)
    }

    // MARK: after capture

    func finish(_ image: CGImage, scale: CGFloat) throws {
        let url = Store.newURL("png")
        try Store.png(image, scale: scale).write(to: url)
        afterCapture(url)
    }

    func afterCapture(_ url: URL) {
        if Prefs.d.bool(forKey: "sound") { Store.shutter?.play() }
        if Prefs.d.bool(forKey: "copy") { Clip.copy(file: url) }
        if Prefs.d.bool(forKey: "autoUpload") { Uploader.upload(url) }
        if Prefs.d.bool(forKey: "overlay") { QuickOverlay.show(url) }
    }

    func guarded(_ work: () async throws -> Void) async {
        do { try await work() } catch {
            let hint = CGPreflightScreenCaptureAccess() ? "" : "\nAllow Glint in System Settings → Privacy & Security → Screen & System Audio Recording"
            Toast.show("Capture failed: \(error.localizedDescription)\(hint)", seconds: 4)
        }
    }
}

// MARK: - Settings

enum Prefs {
    static var d: UserDefaults { .standard }
    static var folder: URL { URL(fileURLWithPath: d.string(forKey: "folder")!) }
    static var server: String { (d.string(forKey: "server") ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }

    static func registerDefaults() {
        d.register(defaults: [
            "folder": NSHomeDirectory() + "/Pictures/Glint",
            "overlay": true, "copy": false, "autoUpload": false, "sound": true,
            "windowBackground": false, "windowBackgroundStyle": 0,
            "fps": 30, "cursor": true, "mic": false, "sysAudio": false, "webcam": false, "clicks": false,
            "gifFps": 15, "gifWidth": 960, "countdown": 3,
        ])
    }
}

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }
            RecordingSettings().tabItem { Label("Recording", systemImage: "record.circle") }
            Form {
                Section {
                    ForEach(Action.allCases) { ShortcutField($0) }
                } footer: {
                    HStack {
                        Text("In the picker: drag for an area, click for a window, Esc cancels.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Reset to Defaults") {
                            Action.allCases.forEach { Prefs.d.removeObject(forKey: $0.key) }
                            HotKeys.reload()
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Shortcuts", systemImage: "keyboard") }
            CloudSettings().tabItem { Label("Cloud", systemImage: "icloud") }
        }
        .frame(width: 520, height: 470)
    }
}

struct GeneralSettings: View {
    @AppStorage("folder") var folder = ""
    @AppStorage("overlay") var overlay = true
    @AppStorage("copy") var copy = false
    @AppStorage("autoUpload") var autoUpload = false
    @AppStorage("sound") var sound = true
    @AppStorage("windowBackground") var windowBackground = false
    @AppStorage("windowBackgroundStyle") var style = 0

    var body: some View {
        Form {
            Section("After capture") {
                Toggle("Show Quick Access overlay", isOn: $overlay)
                Toggle("Copy to clipboard", isOn: $copy)
                Toggle("Upload and copy link", isOn: $autoUpload)
                Toggle("Play sound", isOn: $sound)
            }
            Section("Window captures") {
                Toggle("Add background and padding", isOn: $windowBackground)
                if windowBackground {
                    Picker("Background", selection: $style) {
                        ForEach(EditorModel.backgrounds.indices, id: \.self) { i in Text(EditorModel.backgrounds[i].name).tag(i) }
                    }
                }
            }
            Section("Save to") {
                HStack {
                    Text(folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") {
                        let p = NSOpenPanel()
                        p.canChooseDirectories = true
                        p.canChooseFiles = false
                        if p.runModal() == .OK, let u = p.url { folder = u.path }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct RecordingSettings: View {
    @AppStorage("fps") var fps = 30
    @AppStorage("cursor") var cursor = true
    @AppStorage("clicks") var clicks = false
    @AppStorage("mic") var mic = false
    @AppStorage("micID") var micID = ""
    @AppStorage("sysAudio") var sysAudio = false
    @AppStorage("webcam") var webcam = false
    @AppStorage("gifFps") var gifFps = 15
    @AppStorage("gifWidth") var gifWidth = 960
    @AppStorage("countdown") var countdown = 3

    var body: some View {
        Form {
            Section("Video") {
                Picker("Countdown", selection: $countdown) {
                    Text("Off").tag(0)
                    ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
                }
                Picker("Frame rate", selection: $fps) { Text("30 fps").tag(30); Text("60 fps").tag(60) }
                Toggle("Show cursor", isOn: $cursor)
                Toggle("Highlight clicks", isOn: $clicks)
                Toggle("Show webcam overlay", isOn: $webcam)
                Toggle("Record microphone", isOn: $mic)
                Picker("Microphone", selection: $micID) {
                    Text("System Default").tag("")
                    ForEach(Microphones.all, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
                .disabled(!mic)
                Toggle("Record system audio", isOn: $sysAudio)
            }
            Section("GIF") {
                Picker("Frame rate", selection: $gifFps) { ForEach([10, 15, 20, 30], id: \.self) { Text("\($0) fps").tag($0) } }
                Picker("Max width", selection: $gifWidth) {
                    ForEach([480, 720, 960, 1280], id: \.self) { Text("\($0) px").tag($0) }
                    Text("Original").tag(0)
                }
            }
        }
        .formStyle(.grouped)
    }
}

struct CloudSettings: View {
    @AppStorage("server") var server = ""
    @State var token = Keychain.token

    var body: some View {
        Form {
            Section {
                TextField("Server URL", text: $server, prompt: Text("https://shots.example.com"))
                SecureField("Token", text: $token)
            } footer: {
                Text("Run the Glint server (see the README) and paste its URL and GLINT_TOKEN here. The token is stored in your Keychain.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: token) { _, new in Keychain.token = new.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}

enum Keychain {
    static let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "glint.server.token"]
    static var token: String {
        get {
            var q = query
            q[kSecReturnData as String] = true
            var out: AnyObject?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
        set {
            SecItemDelete(query as CFDictionary)
            var q = query
            q[kSecValueData as String] = Data(newValue.utf8)
            SecItemAdd(q as CFDictionary, nil)
        }
    }
}

// MARK: - Small helpers

enum Store {
    static let shutter = NSSound(contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif", byReference: true)

    static func newURL(_ ext: String) -> URL {
        // The folder may have been moved or deleted since launch.
        try? FileManager.default.createDirectory(at: Prefs.folder, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let stem = "Glint \(f.string(from: Date()))"
        var url = Prefs.folder.appendingPathComponent("\(stem).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = Prefs.folder.appendingPathComponent("\(stem) \(n).\(ext)")
            n += 1
        }
        return url
    }

    /// PNG with correct DPI, so a Retina capture reopens at its point size.
    static func png(_ image: CGImage, scale: CGFloat) -> Data {
        let rep = NSBitmapImageRep(cgImage: image)
        rep.size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        return rep.representation(using: .png, properties: [:])!
    }

    static func recent(_ n: Int) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: Prefs.folder, includingPropertiesForKeys: keys)) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast }
        return files.filter { ["png", "mp4", "gif", "mov"].contains($0.pathExtension) }
            .sorted { date($0) > date($1) }.prefix(n).map { $0 }
    }
}

enum Clip {
    static func copy(text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    static func copy(file url: URL) {
        NSPasteboard.general.clearContents()
        if url.pathExtension == "png", let img = NSImage(contentsOf: url) {
            NSPasteboard.general.writeObjects([img])
        } else {
            NSPasteboard.general.writeObjects([url as NSURL])
        }
    }
}

enum Desktop {
    static var iconsHidden: Bool {
        get { UserDefaults(suiteName: "com.apple.finder")?.object(forKey: "CreateDesktop") as? Bool == false }
        set {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "defaults write com.apple.finder CreateDesktop -bool \(!newValue) && killall Finder"]
            try? p.run()
        }
    }
}

enum Toast {
    static var current: NSPanel?

    @MainActor static func show(_ text: String, icon: String? = nil, seconds: Double = 1.6) {
        current?.orderOut(nil)
        let symbol = icon ?? (text.contains("fail") || text.contains("Couldn't") || text.contains("Allow") ? "exclamationmark.triangle.fill" : nil)
        let panel = NSPanel.floating(level: .aboveOverlay)
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let symbol { Image(systemName: symbol).foregroundStyle(symbol.hasPrefix("exclamation") ? .yellow : .white) }
            Text(text).multilineTextAlignment(.leading).frame(maxWidth: 420, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 6).padding(.vertical, 4)
        .glass(cornerRadius: 12))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let s = NSScreen.underMouse?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: s.midX - host.fittingSize.width / 2, y: s.maxY - host.fittingSize.height - 24))
        }
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        current = panel
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.25; panel.animator().alphaValue = 0 }) {
                panel.orderOut(nil)
                if current === panel { current = nil }
            }
        }
    }
}
