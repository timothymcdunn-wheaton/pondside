import AppKit
import WebKit
import PondsideCore

/// Help › Pondside Manual: the user manual (`Manual/manual.html`) in a
/// window of its own, with its last chapter, every command and its keys,
/// written from the command catalog so it can't fall out of date.
@MainActor
final class ManualWindowController: NSWindowController, WKNavigationDelegate {
    static let shared = ManualWindowController()
    private let web: WKWebView

    private init() {
        let configuration = WKWebViewConfiguration()
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1040, height: 760), configuration: configuration)
        let window = NSWindow(contentRect: web.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Pondside Manual"
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Theme.background
        window.minSize = NSSize(width: 640, height: 420)
        window.contentView = web
        window.setFrameAutosaveName("PondsideManual")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        load()
    }
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        if window?.isVisible != true { window?.center() }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    private func load() {
        guard let url = Bundle.module.url(forResource: "manual", withExtension: "html", subdirectory: "Manual"),
              let page = try? String(contentsOf: url, encoding: .utf8) else {
            web.loadHTMLString("<p style='font:14px -apple-system;color:#ddd'>The manual is missing from this build.</p>", baseURL: nil)
            return
        }
        web.loadHTMLString(page.replacingOccurrences(of: "<!--COMMANDS-->", with: Self.commandTables()), baseURL: url.deletingLastPathComponent())
    }

    /// Links in the manual open in the browser; its own anchors stay here.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "http" || url.scheme == "https" {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
        } else {
            decisionHandler(.allow)
        }
    }

    /// One table per menu category: title, keys, what it does.
    static func commandTables(_ specs: [CommandSpec] = CommandCatalog.standard) -> String {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        }
        var categories: [String] = []
        for spec in specs where !categories.contains(spec.category) { categories.append(spec.category) }
        return categories.map { category in
            let rows = specs.filter { $0.category == category }.map { spec -> String in
                let keys = spec.keys + (spec.shortcut.map { [$0.description] } ?? []) + spec.chords.map(\.description)
                let kbd = keys.map { "<kbd>\(escape($0))</kbd>" }.joined(separator: " ")
                return "<tr><td>\(escape(spec.title))</td><td>\(kbd)</td><td class=\"gloss\">\(escape(spec.gloss))</td></tr>"
            }.joined(separator: "\n")
            return "<h3>\(escape(category))</h3>\n<table class=\"keys\"><tr><th>Command</th><th>Keys</th><th>What it does</th></tr>\n\(rows)</table>"
        }.joined(separator: "\n")
    }
}
