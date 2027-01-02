import AppKit
import OttoCore
import SwiftUI

/// What Otto did in the last ten minutes, one short line each, in ~/Library/Logs/<bundle id>/activity.log.
/// Each line is on disk before the next thing happens, so the file tells what led to a crash. The next
/// launch keeps it as unexpected-quit-<time>.log.
///
/// It stays on this Mac, but people attach it to public issues: no names of repositories, branches or
/// files, no text from them, and no messages of git's.
final class ActivityLog: @unchecked Sendable {
    static let shared = ActivityLog(folder: FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appending(path: "Logs/\(Bundle.main.bundleIdentifier ?? "Otto-dev")"))

    static let span: TimeInterval = 600
    /// However much happens in that time.
    static let most = 2000
    /// Files of earlier crashes that are kept.
    static let kept = 5
    private static let quit = "quit"

    let folder: URL
    var file: URL { folder.appending(path: "activity.log") }
    private let lock = NSLock()
    private var lines: [(at: Date, text: String)] = []
    private var header = ""
    /// -1 until started, as in tests: nothing is written then.
    private(set) var descriptor: Int32 = -1

    init(folder: URL) { self.folder = folder }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Sets the last run's file aside if that run didn't end by quitting, and begins a new one.
    func start(_ about: String, at now: Date = .now) {
        lock.withLock {
            guard descriptor < 0 else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            keepUnfinished()
            header = Self.line(about, at: now)
            descriptor = open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0o600)
            append(header)
        }
    }

    func add(_ text: String, at now: Date = .now) {
        lock.withLock {
            guard descriptor >= 0 else { return }
            let line = Self.line(text, at: now)
            lines.append((now, line))
            append(line)
            // A minute late, so that the file isn't written again for every line.
            if lines[0].at < now.addingTimeInterval(-Self.span - 60) || lines.count > Self.most { trim(now) }
        }
    }

    private var ready = false

    /// Once per launch: how long it took from starting the process until the first repository is on screen.
    @MainActor func showsFirstRepository() {
        guard !ready else { return }
        ready = true
        // What was just read is drawn when the main thread gets around to it: after that.
        DispatchQueue.main.async { [self] in
            CATransaction.flush()
            guard let began = Self.processStart else { return }
            add("usable \(Int((Date.now.timeIntervalSince(began) * 1000).rounded())) ms after the start")
        }
    }

    static var processStart: Date? {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1e6)
    }

    /// The last line of a run that ended as it should.
    func end() { add(Self.quit) }

    /// The file to look at: that of the last crash, else what is being written.
    var newest: URL { unfinished().last ?? file }

    private static func line(_ text: String, at now: Date) -> String {
        // The local time, as in macOS's crash reports.
        now.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
            .time(includingFractionalSeconds: true).timeZone(separator: .colon)) + " "
            + text.replacingOccurrences(of: "\n", with: " ") + "\n"
    }

    private func append(_ text: String) {
        var text = text
        text.withUTF8 { _ = write(descriptor, $0.baseAddress, $0.count) }
    }

    private func trim(_ now: Date) {
        lines.removeAll { $0.at < now.addingTimeInterval(-Self.span) }
        if lines.count > Self.most { lines.removeFirst(lines.count - Self.most * 3 / 4) }
        // A new file takes the old one's place, and its descriptor, which the signal handler has: a crash
        // meanwhile finds one or the other.
        let next = folder.appending(path: "activity.new")
        let new = open(next.path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, 0o600)
        guard new >= 0 else { return }
        var text = header + lines.map(\.text).joined()
        let whole = text.withUTF8 { write(new, $0.baseAddress, $0.count) == $0.count }
        if whole, rename(next.path, file.path) == 0 { dup2(new, descriptor) }
        close(new)
    }

    private func keepUnfinished() {
        guard let last = try? String(contentsOf: file, encoding: .utf8), !last.isEmpty,
              !last.hasSuffix(" \(Self.quit)\n") else { return }
        let ended = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .now
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd-HHmmss"
        rename(file.path, folder.appending(path: "unexpected-quit-\(time.string(from: ended)).log").path)
        for old in unfinished().dropLast(Self.kept) { try? FileManager.default.removeItem(at: old) }
    }

    /// Oldest first.
    private func unfinished() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("unexpected-quit-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

// MARK: - What is written

extension ActivityLog {
    /// Starts the app's log, and has it follow the app, its windows and how it ends.
    @MainActor func follow() {
        let info = Bundle.main.infoDictionary
        start("Otto \(info?["CFBundleShortVersionString"] as? String ?? "dev"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        _ = NSApplication.shared // sets an exception handler of its own as it is made: ours comes after it
        watchForCrashes(descriptor)
        let events: [(NotificationCenter, Notification.Name, String)] = [
            (.default, NSApplication.didBecomeActiveNotification, "app in front"),
            (.default, NSApplication.didResignActiveNotification, "app behind"),
            (.default, NSApplication.didChangeScreenParametersNotification, "screens changed"),
            (.default, NSWindow.willBeginSheetNotification, "sheet opens"),
            (.default, NSWindow.didEndSheetNotification, "sheet closed"),
            (.default, NSWindow.didEnterFullScreenNotification, "full screen"),
            (.default, NSWindow.didExitFullScreenNotification, "full screen left"),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.willSleepNotification, "Mac sleeps"),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification, "Mac wakes"),
        ]
        for (center, name, text) in events {
            center.addObserver(forName: name, object: nil, queue: nil) { [self] _ in add(text) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [self] _ in end() }
    }
}

extension Error {
    /// What kind of error it is, without its message, which can name files and branches.
    var kind: String {
        if case let .Coded(code, _, _)? = self as? CoreError { return code }
        let mirror = Mirror(reflecting: self)
        if mirror.displayStyle == .enum, let name = mirror.children.first?.label { return name } // its case
        return "\(type(of: self)) \((self as NSError).code)"
    }
}

extension FileDiff {
    /// Its size, and the file's extension: which colouring it gets.
    func summary(of path: String) -> String {
        "\((path as NSString).pathExtension) \(hunks.count) hunks \(hunks.reduce(0) { $0 + $1.lines.count }) lines"
            + (binary ? " binary" : "") + (truncated ? " cut off" : "")
    }
}

extension HistorySelection {
    var kind: String {
        switch self {
        case .uncommitted: "uncommitted"
        case .commit: "commit"
        case .stash: "stash"
        case .checkpoint: "checkpoint"
        case .branch: "branch changes"
        }
    }
}

// MARK: - The end

/// For the signal handler, which can't take the log's lock or allocate.
private nonisolated(unsafe) var crashDescriptor: Int32 = -1
private let frameCount: Int32 = 64
private nonisolated(unsafe) let frames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: Int(frameCount))

private func writeSafely(_ text: StaticString) { _ = write(crashDescriptor, text.utf8Start, text.utf8CodeUnitCount) }

/// Adds the signal and the stack to the log when Otto crashes. The crash then goes on as it would have:
/// macOS makes its own report.
private func watchForCrashes(_ descriptor: Int32) {
    crashDescriptor = descriptor
    frames.initialize(repeating: nil, count: Int(frameCount)) // also makes the global, which the handler must not
    _ = backtrace(frames, frameCount) // the first call may load a library

    NSSetUncaughtExceptionHandler { exception in
        // The reason is AppKit's or Foundation's, mostly about an index or a view; the one text here that isn't Otto's.
        ActivityLog.shared.add("exception \(exception.name.rawValue): \(exception.reason ?? "")")
    }
    for number in [SIGTRAP, SIGABRT, SIGILL, SIGSEGV, SIGBUS, SIGFPE] {
        var action = sigaction()
        action.__sigaction_u.__sa_sigaction = { number, _, context in
            // Back from here, the same instruction fails again, now for good. SA_RESETHAND alone doesn't do
            // it for SIGTRAP and SIGILL, Swift's own traps: Otto would hang, filling the disk.
            signal(number, SIG_DFL)
            switch number {
            case SIGTRAP: writeSafely("crash SIGTRAP\n")
            case SIGABRT: writeSafely("crash SIGABRT\n")
            case SIGILL: writeSafely("crash SIGILL\n")
            case SIGSEGV: writeSafely("crash SIGSEGV\n")
            case SIGBUS: writeSafely("crash SIGBUS\n")
            default: writeSafely("crash SIGFPE\n")
            }
            // Where it crashed: the stack below starts with that function's caller.
            if let state = context?.assumingMemoryBound(to: ucontext_t.self).pointee.uc_mcontext {
                #if arch(arm64)
                frames[0] = UnsafeMutableRawPointer(bitPattern: UInt(state.pointee.__ss.__pc))
                #else
                frames[0] = UnsafeMutableRawPointer(bitPattern: UInt(state.pointee.__ss.__rip))
                #endif
                backtrace_symbols_fd(frames, 1, crashDescriptor)
            }
            backtrace_symbols_fd(frames, backtrace(frames, frameCount), crashDescriptor)
        }
        action.sa_flags = Int32(bitPattern: UInt32(SA_RESETHAND)) | SA_SIGINFO
        sigaction(number, &action, nil)
    }
}

/// Help ▸ Show Activity Log in Finder.
struct LogCommands: Commands {
    var body: some Commands {
        CommandGroup(after: .help) {
            Button("Show Activity Log in Finder") { NSWorkspace.shared.activateFileViewerSelecting([ActivityLog.shared.newest]) }
        }
    }
}
