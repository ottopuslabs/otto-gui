import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Which app opens files: the repository's own choice, else the one in Settings, else macOS's
/// default for the file type if that shows files and doesn't run them.
enum Editor {
    static let key = "editor"

    /// macOS can't list code editors (asked for source code it offers Numbers and Notes, and leaves
    /// out JetBrains apps), so known ones are looked up; "Other…" takes any app.
    private static let known = [
        "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed", "com.sublimetext.4", "com.apple.dt.Xcode",
        "com.panic.Nova", "com.jetbrains.rider", "com.jetbrains.rustrover", "com.jetbrains.intellij", "com.jetbrains.intellij.ce",
        "com.jetbrains.WebStorm", "com.jetbrains.pycharm", "com.jetbrains.pycharm.ce", "com.jetbrains.goland", "com.jetbrains.CLion",
        "com.jetbrains.PhpStorm", "com.jetbrains.rubymine", "com.google.android.studio", "com.barebones.bbedit",
        "org.vim.MacVim", "com.apple.TextEdit",
    ]

    static var installed: [String] {
        known.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)?.path }
    }

    static func name(_ app: String) -> String { FileManager.default.displayName(atPath: app).replacingOccurrences(of: ".app", with: "") }

    /// `app` is the repository's choice; empty means the app-wide one.
    static func open(_ file: URL, with app: String) {
        let app = app.isEmpty ? UserDefaults.standard.string(forKey: key) ?? "" : app
        // What a link leads to, as macOS would open that.
        let file = file.resolvingSymlinksInPath()
        guard let app = app.isEmpty ? automatic(for: file) : URL(fileURLWithPath: app) else { return }
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: .init()) { _, error in
            if let error { DispatchQueue.main.async { _ = NSAlert(error: error).runModal() } }
        }
    }

    /// The app for `file` when none was chosen.
    private static func automatic(for file: URL) -> URL? {
        let workspace = NSWorkspace.shared
        let app = workspace.urlForApplication(toOpen: file)
        let type = try? file.resourceValues(forKeys: [.contentTypeKey]).contentType
        if let app, onlyShows(type, app: Bundle(url: app)?.bundleIdentifier) { return app }
        return workspace.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
    }

    /// Whether opening a file of this type in this app can't run it: scripts and programs would start.
    static func onlyShows(_ type: UTType?, app: String?) -> Bool {
        if let app, known.contains(app) { return true }
        guard let type else { return false }
        return [.image, .audiovisualContent, .pdf, .spreadsheet, .presentation, .folder].contains { type.conforms(to: $0) }
    }

    @MainActor static func browse() -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = String(localized: "Choose")
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

/// Installed editors, plus "Other…" for any app.
struct EditorPicker: View {
    let title: LocalizedStringKey
    /// What the empty choice means here.
    let fallback: String
    @Binding var app: String

    var body: some View {
        let apps = Editor.installed
        Picker(title, selection: Binding(get: { app }, set: { choice in
            if choice != "other" { app = choice } else if let picked = Editor.browse() { app = picked }
        })) {
            Text(fallback).tag("")
            Divider()
            ForEach(apps.contains(app) || app.isEmpty ? apps : apps + [app], id: \.self) { Text(Editor.name($0)).tag($0) }
            Divider()
            Text("Other…").tag("other")
        }
    }
}
