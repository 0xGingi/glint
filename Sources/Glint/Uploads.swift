import AppKit
import SwiftUI

struct Upload: Codable, Identifiable {
    let id: String
    let url: String
    let file: String
    let date: Date
}

@MainActor
final class Uploads: ObservableObject {
    static let shared = Uploads()
    @Published var items: [Upload] = (try? JSONDecoder().decode([Upload].self, from: Prefs.d.data(forKey: "uploads") ?? Data())) ?? [] {
        didSet { Prefs.d.set(try? JSONEncoder().encode(items), forKey: "uploads") }
    }
}

enum Uploader {
    struct Reply: Decodable { let id: String; let url: String }

    @MainActor static func request(_ path: String, method: String) -> URLRequest? {
        let token = Keychain.token
        let base = Prefs.server.hasSuffix("/") ? Prefs.server : Prefs.server + "/"
        guard let url = URL(string: base + path), url.scheme?.hasPrefix("http") == true, !token.isEmpty else {
            Toast.show("Set your server URL and token in Settings → Cloud first", seconds: 2.5)
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return req
    }

    @MainActor static func upload(_ file: URL) {
        guard let req = request("api/upload?ext=\(file.pathExtension.lowercased())", method: "PUT") else { return }
        Toast.show("Uploading…", seconds: 0.8)
        Task {
            do {
                let (data, resp) = try await URLSession.shared.upload(for: req, fromFile: file)
                try check(resp, ok: [200])
                let reply = try JSONDecoder().decode(Reply.self, from: data)
                Uploads.shared.items.insert(Upload(id: reply.id, url: reply.url, file: file.path, date: Date()), at: 0)
                Clip.copy(text: reply.url)
                Toast.show("Link copied\n\(reply.url)", seconds: 2.2)
            } catch {
                Toast.show("Upload failed: \(error.localizedDescription)", seconds: 3)
            }
        }
    }

    @MainActor static func delete(_ u: Upload) async {
        guard let req = request("api/files/\(u.id)", method: "DELETE") else { return }
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            try check(resp, ok: [204, 404]) // 404: already gone on the server
            Uploads.shared.items.removeAll { $0.id == u.id }
        } catch {
            Toast.show("Delete failed: \(error.localizedDescription)", seconds: 3)
        }
    }

    static func check(_ resp: URLResponse, ok: Set<Int>) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard ok.contains(code) else { throw GlintError("server returned \(code)") }
    }
}

struct HistoryView: View {
    @ObservedObject var store = Uploads.shared

    var body: some View {
        Group {
            if store.items.isEmpty {
                ContentUnavailableView("No uploads yet", systemImage: "icloud.and.arrow.up",
                                       description: Text("Upload from the Quick Access overlay or the editor."))
            } else {
                List(store.items) { u in
                    HStack(spacing: 12) {
                        Group {
                            if let img = NSImage(contentsOfFile: u.file) { Image(nsImage: img).resizable().scaledToFill() } else {
                                Image(systemName: "film").foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 64, height: 40).clipped().background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 5))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(u.url).lineLimit(1).truncationMode(.middle)
                            Text(u.date.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button { Clip.copy(text: u.url); Toast.show("Link copied") } label: { Image(systemName: "doc.on.doc") }.help("Copy link")
                        Button { if let url = URL(string: u.url) { NSWorkspace.shared.open(url) } } label: { Image(systemName: "safari") }.help("Open")
                        Button(role: .destructive) { confirmDelete(u) } label: { Image(systemName: "trash") }.help("Delete from server")
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(minWidth: 560, minHeight: 380)
    }

    func confirmDelete(_ u: Upload) {
        let alert = NSAlert()
        alert.messageText = "Delete this upload from your server?"
        alert.informativeText = "\(u.url)\n\nThe link will stop working. Your local file is kept."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn { Task { await Uploader.delete(u) } }
    }
}
