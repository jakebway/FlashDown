import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Look

enum Theme {
    static let bg = Color.black
    static let card = Color(red: 0.065, green: 0.062, blue: 0.085)
    static let card2 = Color(red: 0.125, green: 0.115, blue: 0.165)
    static let stroke = Color.white.opacity(0.08)
    static let secondary = Color(white: 0.62)
    /// The accent colour (lavender). Named "blue" from the earlier theme.
    static let blue = Color(red: 0.66, green: 0.56, blue: 0.97)
    static let bolt = Color(red: 1.0, green: 0.82, blue: 0.10)
    static let green = Color(red: 0.20, green: 0.78, blue: 0.40)
    static let red = Color(red: 0.92, green: 0.26, blue: 0.21)
    static let gradient = LinearGradient(colors: [Color(red: 0.78, green: 0.70, blue: 1.0), Color(red: 0.55, green: 0.42, blue: 0.93)],
                                         startPoint: .top, endPoint: .bottom)
}

// MARK: - Formatting

enum Fmt {
    static func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: max(0, b), countStyle: .file) }
    static func speed(_ s: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(max(0, s)), countStyle: .file) + "/s" }
    static func eta(_ seconds: Double) -> String {
        if !seconds.isFinite || seconds <= 0 { return "" }
        let s = Int(seconds)
        if s < 60 { return "\(s)s left" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s left" }
        return "\(s / 3600)h \((s % 3600) / 60)m left"
    }
}

// MARK: - Folders

enum Paths {
    @discardableResult
    static func ensure(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    /// Everything that finishes downloading lands here. It shows up in Files > On My iPhone > FlashDown > Downloads.
    static var downloads: URL { ensure(documents.appendingPathComponent("Downloads", isDirectory: true)) }
    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return ensure(base.appendingPathComponent("FlashDown", isDirectory: true))
    }
    /// Half-finished downloads (kept so they can resume after the app is closed).
    static var partial: URL { ensure(support.appendingPathComponent("Partial", isDirectory: true)) }

    static func prepare() {
        _ = downloads
        _ = partial
        // A tiny note keeps the app's folder showing up in Files.
        let note = documents.appendingPathComponent("Downloads are saved in the Downloads folder.txt")
        if !FileManager.default.fileExists(atPath: note.path) {
            try? "FlashDown saves finished downloads in the Downloads folder next to this note.".write(to: note, atomically: true, encoding: .utf8)
        }
    }

    static func sanitize(_ name: String) -> String {
        var n = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        n = n.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.hasPrefix(".") { n = "_" + n }
        return n.isEmpty ? "download" : n
    }

    /// A name that doesn't clash with a file already in the folder: "file.zip", "file (2).zip", ...
    static func unique(in dir: URL, name: String) -> URL {
        let clean = sanitize(name)
        var url = dir.appendingPathComponent(clean)
        if !FileManager.default.fileExists(atPath: url.path) { return url }
        let ext = (clean as NSString).pathExtension
        let stem = (clean as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            url = dir.appendingPathComponent(candidate)
            if !FileManager.default.fileExists(atPath: url.path) { return url }
            n += 1
        }
    }

    /// Opens the Files app right on FlashDown's folder.
    static func showInFiles() {
        _ = downloads
        if let url = URL(string: "shareddocuments://" + documents.path) { UIApplication.shared.open(url) }
    }
}

// MARK: - Settings

enum SearchEngine: String, CaseIterable, Identifiable {
    case google = "Google", duck = "DuckDuckGo", bing = "Bing", brave = "Brave"
    var id: String { rawValue }
    var prefix: String {
        switch self {
        case .google: return "https://www.google.com/search?q="
        case .duck: return "https://duckduckgo.com/?q="
        case .bing: return "https://www.bing.com/search?q="
        case .brave: return "https://search.brave.com/search?q="
        }
    }
}

extension SearchEngine {
    /// The engine's own autocomplete endpoint (all four answer in the OpenSearch format: ["query", ["a", "b"]]).
    var suggestPrefix: String {
        switch self {
        case .google: return "https://suggestqueries.google.com/complete/search?client=firefox&q="
        case .duck: return "https://duckduckgo.com/ac/?type=list&q="
        case .bing: return "https://api.bing.com/osjson.aspx?query="
        case .brave: return "https://search.brave.com/api/suggest?q="
        }
    }
}

/// A short rolling log of what the video detection saw, shown in Settings so a failing site can be diagnosed.
@MainActor
final class VideoLog: ObservableObject {
    static let shared = VideoLog()
    @Published var lines: [String] = []
    func add(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        lines.append("\(f.string(from: Date())) \(s)")
        if lines.count > 60 { lines.removeFirst(lines.count - 60) }
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    @Published var homeURL: String { didSet { d.set(homeURL, forKey: "fd.home") } }
    @Published var engine: SearchEngine { didSet { d.set(engine.rawValue, forKey: "fd.engine") } }
    @Published var maxConnections: Int { didSet { d.set(maxConnections, forKey: "fd.maxConn") } }
    @Published var maxActive: Int { didSet { d.set(maxActive, forKey: "fd.maxActive") } }
    @Published var keepAlive: Bool { didSet { d.set(keepAlive, forKey: "fd.keepAlive") } }
    @Published var keepAwake: Bool { didSet { d.set(keepAwake, forKey: "fd.keepAwake") } }
    @Published var fillStrip: Bool { didSet { d.set(fillStrip, forKey: "fd.fillStrip") } }
    @Published var autoHideBars: Bool { didSet { d.set(autoHideBars, forKey: "fd.autoHide") } }
    @Published var notify: Bool { didSet { d.set(notify, forKey: "fd.notify") } }

    init() {
        homeURL = d.string(forKey: "fd.home") ?? "https://www.google.com"
        engine = SearchEngine(rawValue: d.string(forKey: "fd.engine") ?? "") ?? .google
        let conn = d.integer(forKey: "fd.maxConn")
        maxConnections = conn == 0 ? 24 : conn
        let act = d.integer(forKey: "fd.maxActive")
        maxActive = act == 0 ? 3 : act
        keepAlive = d.object(forKey: "fd.keepAlive") as? Bool ?? true
        keepAwake = d.object(forKey: "fd.keepAwake") as? Bool ?? true
        notify = d.object(forKey: "fd.notify") as? Bool ?? true
        fillStrip = d.object(forKey: "fd.fillStrip") as? Bool ?? true
        autoHideBars = d.object(forKey: "fd.autoHide") as? Bool ?? true
    }
}

// MARK: - Presenting UIKit things from anywhere

enum Presenter {
    static func top() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        var vc = windows.first(where: { $0.isKeyWindow })?.rootViewController ?? windows.first?.rootViewController
        while let next = vc?.presentedViewController { vc = next }
        return vc
    }

    /// The window's own safe-area insets (status bar, home indicator). Unlike SwiftUI's, these never include the keyboard.
    static func windowInsets() -> UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        return (windows.first(where: { $0.isKeyWindow }) ?? windows.first)?.safeAreaInsets ?? .zero
    }

    static func alert(title: String, message: String, input: String? = nil, cancelable: Bool,
                      done: @escaping (_ ok: Bool, _ text: String?) -> Void) {
        guard let host = top() else { done(false, nil); return }
        let a = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let input = input { a.addTextField { $0.text = input } }
        if cancelable { a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in done(false, nil) }) }
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in done(true, a.textFields?.first?.text) })
        host.present(a, animated: true)
    }
}

/// The system file browser, presented straight from UIKit (not inside a SwiftUI sheet), so Open/Cancel always work.
/// asCopy is true, so iOS hands over a private copy and no security-scoped access is needed.
enum FilePicker {
    private static var holder: Delegate?

    static func present(multiple: Bool = true, onPick: @escaping ([URL]) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let vc = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            vc.allowsMultipleSelection = multiple
            let d = Delegate(onPick)
            holder = d
            vc.delegate = d
            Presenter.top()?.present(vc, animated: true)
        }
    }

    private final class Delegate: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(_ onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            FilePicker.holder = nil
            if !urls.isEmpty { onPick(urls) }
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { FilePicker.holder = nil }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ShareItem: Identifiable {
    let id = UUID()
    let items: [Any]
}
