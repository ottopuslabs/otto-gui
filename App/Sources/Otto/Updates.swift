import AppKit
import Foundation
import Observation

/// A version like 0.3.0 or 0.3.0-rc.1, ordered by semver: rc.N < the release < the next patch; 0.10.0 > 0.9.0.
struct Version: Comparable, Equatable {
    let numbers: [Int]
    /// nil for a stable release.
    let rc: Int?

    init?(_ text: String) {
        var s = Substring(text)
        if s.hasPrefix("v") { s = s.dropFirst() }
        let parts = s.split(separator: "-", maxSplits: 1)
        guard let core = parts.first else { return nil }
        let nums = core.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard nums.count == 3, !nums.contains(nil) else { return nil }
        numbers = nums.compactMap { $0 }
        if parts.count == 2 {
            // Only "rc.N" is ours; any other suffix is not a version we offer.
            let tail = parts[1].split(separator: ".")
            guard tail.count == 2, tail[0] == "rc", let n = Int(tail[1]) else { return nil }
            rc = n
        } else {
            rc = nil
        }
    }

    var isRC: Bool { rc != nil }

    static func < (a: Version, b: Version) -> Bool {
        if a.numbers != b.numbers { return a.numbers.lexicographicallyPrecedes(b.numbers) }
        switch (a.rc, b.rc) {
        case let (x?, y?): return x < y
        case (_?, nil): return true
        default: return false
        }
    }
}

struct Release: Decodable, Equatable {
    let tag: String
    let url: URL
    let draft: Bool
    let prerelease: Bool
    var version: Version? { Version(tag) }

    enum CodingKeys: String, CodingKey { case tag = "tag_name", url = "html_url", draft, prerelease }
}

/// The pure parts of the update check, apart so tests need no network.
enum UpdateRules {
    /// The newest release worth offering, or nil. Drafts never count; release candidates only when running one.
    /// `skipped` is the tag the person chose to ignore (the automatic check passes it, the manual one doesn't).
    static func pick(from data: Data, current: Version, skipped: String? = nil) -> Release? {
        guard let all = try? JSONDecoder().decode([Release].self, from: data) else { return nil }
        let best = all
            .filter { !$0.draft && ($0.version.map { !$0.isRC || current.isRC } ?? false) }
            .max { $0.version! < $1.version! }
        guard let best, best.version! > current, best.tag != skipped else { return nil }
        return best
    }

    /// Where to ask, in this order. The site lists stable releases only.
    static func sources(rc: Bool) -> [URL] {
        let github = URL(string: "https://api.github.com/repos/ottopuslabs/otto-gui/releases?per_page=30")!
        return rc ? [github] : [URL(string: "https://ottogui.app/releases.json")!, github]
    }

    /// Whether this is a list of releases, and not a page that came in its place.
    static func isList(_ data: Data) -> Bool { (try? JSONDecoder().decode([Release].self, from: data))?.isEmpty == false }

    /// At most once a day.
    static func isDue(last: Date?, now: Date = .now) -> Bool {
        guard let last else { return true }
        return now.timeIntervalSince(last) >= 24 * 3600 || last > now
    }

    /// The Homebrew cask this copy came from (`otto`, or `otto@beta` for release candidates), or nil
    /// for a DMG install. A pinned cask (`otto@0.2.0`) never upgrades, so it counts as a DMG install.
    static func cask(rc: Bool, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
        let tokens = rc ? ["otto@beta", "otto"] : ["otto", "otto@beta"]
        return tokens.first { t in ["/opt/homebrew/Caskroom/", "/usr/local/Caskroom/"].contains { exists($0 + t) } }
    }
}

/// Looks for a newer release on Otto's site and holds the one to offer. Sends one GET with a plain
/// `User-Agent: Otto/<version>`; nothing about the person or the Mac. GitHub is asked when the site has no answer.
@MainActor @Observable
final class Updater {
    static let shared = Updater()
    nonisolated static let autoKey = "autoUpdateCheck"
    private static let lastKey = "lastUpdateCheck", skipKey = "skippedVersion"
    private static let offerKey = "offeredRelease"

    /// The release to tell the person about.
    private(set) var offer: Release?
    private var started = false

    /// nil when unbundled (swift run, tests): there is no version to compare with.
    var current: Version? {
        guard Bundle.main.bundleURL.pathExtension == "app",
              let s = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        return Version(s)
    }

    var cask: String? { UpdateRules.cask(rc: current?.isRC ?? false) }
    var homebrew: Bool { cask != nil }
    var command: String { "brew upgrade --cask \(cask ?? "otto")" }

    /// What was offered, kept across launches: the check runs once a day, the app may restart sooner.
    private func remember(_ release: Release?) {
        offer = release
        if let release { UserDefaults.standard.set([release.tag, release.url.absoluteString], forKey: Self.offerKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.offerKey) }
    }

    private func restore() {
        guard let saved = UserDefaults.standard.stringArray(forKey: Self.offerKey), saved.count == 2,
              let url = URL(string: saved[1]), let current,
              let version = Version(saved[0]), version > current,
              saved[0] != UserDefaults.standard.string(forKey: Self.skipKey) else { return remember(nil) }
        offer = Release(tag: saved[0], url: url, draft: false, prerelease: version.isRC)
    }

    /// Once at launch, then hourly while running; the once-a-day rule decides whether it asks.
    func start() {
        guard !started, current != nil else { return }
        started = true
        restore()
        Task {
            while !Task.isCancelled {
                if UserDefaults.standard.object(forKey: Self.autoKey) as? Bool ?? true,
                   UpdateRules.isDue(last: UserDefaults.standard.object(forKey: Self.lastKey) as? Date) {
                    // Silent on errors, and an error keeps what was already offered.
                    if let found = try? await fetch(skipped: UserDefaults.standard.string(forKey: Self.skipKey)) { remember(found) }
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// App menu ▸ Check for Updates…: always answers.
    func checkNow() async {
        guard let current else {
            return alert(String(localized: "Updates aren't checked in a development build."), String(localized: "Otto is running without an app bundle, so it has no version to compare."))
        }
        do {
            if let release = try await fetch(skipped: nil) {
                UserDefaults.standard.removeObject(forKey: Self.skipKey) // asked for it, so it is wanted
                remember(release)
                let a = NSAlert()
                a.messageText = String(localized: "Otto \(String(release.tag.trimmingPrefix("v"))) is available.")
                a.informativeText = String(localized: "You have \(current.text).")
                a.addButton(withTitle: homebrew ? String(localized: "Copy Update Command") : String(localized: "Download"))
                a.addButton(withTitle: String(localized: "What's New"))
                a.addButton(withTitle: String(localized: "Later"))
                switch a.runModal() {
                case .alertFirstButtonReturn: update()
                case .alertSecondButtonReturn: NSWorkspace.shared.open(release.url)
                default: break
                }
            } else {
                remember(nil)
                alert(String(localized: "Otto is up to date."), String(localized: "You have \(current.text), the newest version."))
            }
        } catch {
            alert(String(localized: "Couldn't check for updates."), String(localized: "Neither ottogui.app nor GitHub answered. Check the connection and try again."))
        }
    }

    /// Copies the Homebrew command (returns true), or opens the release's download page.
    @discardableResult func update() -> Bool {
        guard let offer else { return false }
        guard homebrew else { NSWorkspace.shared.open(offer.url); return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        return true
    }

    func skip() {
        if let offer { UserDefaults.standard.set(offer.tag, forKey: Self.skipKey) }
        remember(nil)
    }

    private func fetch(skipped: String?) async throws -> Release? {
        guard let current else { return nil }
        for url in UpdateRules.sources(rc: current.isRC) {
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Otto/\(current.text)", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            guard let (data, response) = try? await URLSession(configuration: .ephemeral).data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200, UpdateRules.isList(data) else { continue }
            UserDefaults.standard.set(Date.now, forKey: Self.lastKey)
            return UpdateRules.pick(from: data, current: current, skipped: skipped)
        }
        throw URLError(.badServerResponse)
    }

    private func alert(_ title: String, _ detail: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        a.runModal()
    }
}

extension Version {
    var text: String { numbers.map(String.init).joined(separator: ".") + (rc.map { "-rc.\($0)" } ?? "") }
}
