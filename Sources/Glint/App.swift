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
    let recorder = Recorder()
    var scroller: ScrollCapture?
    var lastArea: (screen: NSScreen, rect: CGRect)?
    var windows: [String: NSWindow] = [:]
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        Prefs.registerDefaults()
        try? FileManager.default.createDirectory(at: Prefs.folder, withIntermediateDirectories: true)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setIcon("camera.aperture")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        HotKeys.install { [unowned self] in run($0) }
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
        case .window: window()
        case .scrolling: scrolling()
        case .ocr: ocr()
        case .record: record(gif: false)
        case .recordGIF: record(gif: true)
        }
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ sel: Selector, to m: NSMenu = menu) {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            m.addItem(item)
        }
        func add(_ a: Action, title: String? = nil) {
            let item = NSMenuItem(title: title ?? a.title, action: #selector(menuAction(_:)), keyEquivalent: a.shortcut?.char ?? "")
            item.keyEquivalentModifierMask = a.shortcut?.menuFlags ?? []
            item.representedObject = a.rawValue
            item.target = self
            menu.addItem(item)
        }
        if recorder.isRecording { add(recorder.gif ? .recordGIF : .record, title: "Stop Recording"); menu.addItem(.separator()) }
        if scroller != nil { add(.scrolling, title: "Finish Scrolling Capture"); menu.addItem(.separator()) }
        add(.area)
        add(.previous)
        add(.fullscreen)
        add(.window)
        add(.scrolling)
        add("Self-Timer (5s)", #selector(selfTimer))
        menu.addItem(.separator())
        add(.ocr)
        if !recorder.isRecording {
            add(.record)
            add(.recordGIF)
        }
        menu.addItem(.separator())

        let recent = NSMenu()
        for url in Store.recent(10) {
            let item = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            recent.addItem(item)
        }
        let recentItem = NSMenuItem(title: "Recent Captures", action: nil, keyEquivalent: "")
        recentItem.submenu = recent
        recentItem.isEnabled = !recent.items.isEmpty
        menu.addItem(recentItem)
        add("Upload History…", #selector(history))
        add("Annotate Image…", #selector(openImage))
        add("Open Captures Folder", #selector(openFolder))
        add("Hide Desktop Icons", #selector(toggleDesktop))
        menu.items.last?.state = Desktop.iconsHidden ? .on : .off
        menu.addItem(.separator())
        add("Settings…", #selector(settings))
        menu.items.last?.keyEquivalent = ","
        add("Quit Glint", #selector(quit))
        menu.items.last?.keyEquivalent = "q"
    }

    @objc func menuAction(_ item: NSMenuItem) {
        if let raw = item.representedObject as? String, let a = Action(rawValue: raw) { run(a) }
    }

    // MARK: actions

    func area() {
        Task {
            guard let sel = await AreaPicker.pick(allowWindow: true) else { return }
            if let wid = sel.windowID { return await shootWindow(wid) }
            lastArea = (sel.screen, sel.rect)
            if let img = sel.crop() { finish(img, scale: sel.scale) }
        }
    }

    func previous() {
        guard let (screen, rect) = lastArea else { return area() }
        Task { await guarded { finish(try await Capture.shoot(screen: screen, rect: rect), scale: screen.backingScaleFactor) } }
    }

    func fullscreen() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        Task { await guarded { finish(try await Capture.shoot(screen: screen), scale: screen.backingScaleFactor) } }
    }

    @objc func selfTimer() {
        Toast.show("Capturing in 5 seconds…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.fullscreen() }
    }

    func window() {
        Task {
            guard let sel = await AreaPicker.pick(allowWindow: true, startInWindowMode: true), let wid = sel.windowID else { return }
            await shootWindow(wid)
        }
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
            guard let sel = await AreaPicker.pick(allowWindow: false), let img = sel.crop() else { return }
            let text = (try? await OCR.text(img)) ?? ""
            if text.isEmpty { return Toast.show("No text found") }
            Clip.copy(text: text)
            Toast.show("Copied \(text.count) characters")
        }
    }

    func record(gif: Bool) {
        Task {
            if recorder.isRecording {
                timer?.invalidate()
                statusItem.button?.title = ""
                setIcon("camera.aperture")
                let wasGIF = recorder.gif
                guard let url = await recorder.stop() else { return }
                guard wasGIF else { return afterCapture(url) }
                Toast.show("Making GIF…")
                do {
                    let out = try await GIF.make(from: url, to: Store.newURL("gif"))
                    try? FileManager.default.removeItem(at: url)
                    afterCapture(out)
                } catch {
                    Toast.show("GIF failed: \(error.localizedDescription)", seconds: 3)
                }
                return
            }
            guard let sel = await AreaPicker.pick(allowWindow: false, hint: gif ? "Select an area to record as GIF" : "Select an area to record") else { return }
            await guarded {
                try await recorder.start(screen: sel.screen, rect: sel.rect, gif: gif)
                setIcon(gif ? "record.circle" : "stop.circle.fill")
                let started = Date()
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                    let s = Int(Date().timeIntervalSince(started))
                    MainActor.assumeIsolated { self.statusItem.button?.title = String(format: " %d:%02d", s / 60, s % 60) }
                }
            }
        }
    }

    func scrolling() {
        if let s = scroller {
            scroller = nil
            if let img = s.finish() { finish(img, scale: s.scale) }
            return
        }
        Task {
            guard let sel = await AreaPicker.pick(allowWindow: false, hint: "Select the area to scroll") else { return }
            scroller = ScrollCapture(screen: sel.screen, rect: sel.rect, onDone: { self.scrolling() })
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

    @objc func openFolder() { NSWorkspace.shared.open(Prefs.folder) }
    @objc func toggleDesktop() { Desktop.iconsHidden.toggle() }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func settings() { show("settings", "Glint Settings", SettingsView(), resizable: false) }
    @objc func history() { show("history", "Upload History", HistoryView(), resizable: true) }

    func show(_ key: String, _ title: String, _ view: some View, resizable: Bool) {
        if windows[key] == nil {
            let w = NSWindow(contentRect: .zero, styleMask: resizable ? [.titled, .closable, .resizable] : [.titled, .closable], backing: .buffered, defer: false)
            w.title = title
            w.contentView = NSHostingView(rootView: view)
            w.isReleasedWhenClosed = false
            w.center()
            windows[key] = w
        }
        NSApp.activate()
        windows[key]?.makeKeyAndOrderFront(nil)
    }

    // MARK: after capture

    func finish(_ image: CGImage, scale: CGFloat) {
        let url = Store.newURL("png")
        try? Store.png(image, scale: scale).write(to: url)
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
            Toast.show("Capture failed: \(error.localizedDescription)\nCheck Screen Recording permission in System Settings.", seconds: 3)
        }
    }
}

// MARK: - Settings

enum Prefs {
    static var d: UserDefaults { .standard }
    static var folder: URL { URL(fileURLWithPath: d.string(forKey: "folder")!) }
    static var server: String { d.string(forKey: "server") ?? "" }

    static func registerDefaults() {
        d.register(defaults: [
            "folder": NSHomeDirectory() + "/Pictures/Glint",
            "overlay": true, "copy": false, "autoUpload": false, "sound": true,
            "windowBackground": false, "windowBackgroundStyle": 0,
            "fps": 30, "cursor": true, "mic": false, "sysAudio": false, "webcam": false, "clicks": false,
            "gifFps": 15, "gifWidth": 960,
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
                        Text("In the area picker: Space toggles window mode, Esc cancels.").foregroundStyle(.secondary)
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
    @AppStorage("sysAudio") var sysAudio = false
    @AppStorage("webcam") var webcam = false
    @AppStorage("gifFps") var gifFps = 15
    @AppStorage("gifWidth") var gifWidth = 960

    var body: some View {
        Form {
            Section("Video") {
                Picker("Frame rate", selection: $fps) { Text("30 fps").tag(30); Text("60 fps").tag(60) }
                Toggle("Show cursor", isOn: $cursor)
                Toggle("Highlight clicks", isOn: $clicks)
                Toggle("Show webcam overlay", isOn: $webcam)
                Toggle("Record microphone", isOn: $mic)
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
        .onChange(of: token) { _, new in Keychain.token = new }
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
        let f = DateFormatter()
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
    @MainActor static func show(_ text: String, seconds: Double = 1.6) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: Text(text).font(.system(size: 14, weight: .medium)).multilineTextAlignment(.center)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12)))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        if let s = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: s.midX - host.fittingSize.width / 2, y: s.maxY - host.fittingSize.height - 40))
        }
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { panel.orderOut(nil) }
    }
}
