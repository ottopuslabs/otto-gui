import Foundation
import OttoCore
import Testing
@testable import Otto

struct ActivityLogTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "otto-log-\(UUID().uuidString)")
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private func unfinished() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("unexpected-quit-") }
    }

    @Test func eachLineIsInTheFileAtOnce() {
        let log = ActivityLog(folder: folder)
        log.add("before the start")
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        log.start("Otto 1.2.3")
        log.add("one\ntwo")
        let lines = text(log.file).split(separator: "\n")
        #expect(lines.count == 2 && lines[0].hasSuffix(" Otto 1.2.3") && lines[1].hasSuffix(" one two"))
    }

    @Test func keepsTheLastTenMinutes() {
        let log = ActivityLog(folder: folder)
        log.start("Otto 1.2.3", at: start)
        for minute in 0...30 { log.add("minute \(minute).", at: start.addingTimeInterval(Double(minute) * 60)) }
        var read = text(log.file)
        #expect(read.contains("Otto 1.2.3"), "the version stays")
        #expect(!read.contains("minute 18.") && read.contains("minute 20.") && read.contains("minute 30."))
        // The descriptor goes with the new file.
        log.add("after", at: start.addingTimeInterval(1801))
        read = text(log.file)
        #expect(read.hasSuffix(" after\n"))
    }

    @Test func staysSmallHoweverMuchHappens() {
        let log = ActivityLog(folder: folder)
        log.start("Otto", at: start)
        for i in 0..<(ActivityLog.most * 2) { log.add("event \(i).", at: start) }
        let read = text(log.file)
        #expect(read.split(separator: "\n").count <= ActivityLog.most + 1)
        #expect(read.contains("event \(ActivityLog.most * 2 - 1)."))
    }

    @Test func aRunThatDidNotQuitIsKept() {
        let crashed = ActivityLog(folder: folder)
        crashed.start("Otto")
        crashed.add("the last thing")
        let next = ActivityLog(folder: folder)
        next.start("Otto")
        #expect(unfinished().count == 1)
        #expect(text(next.newest).contains("the last thing") && !text(next.file).contains("the last thing"))
        next.end()
        ActivityLog(folder: folder).start("Otto")
        #expect(unfinished().count == 1, "that one quit")
    }

    @Test func onlyTheNewestCrashesAreKept() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for day in 10..<20 { try Data().write(to: folder.appending(path: "unexpected-quit-2020-01-\(day)-120000.log")) }
        ActivityLog(folder: folder).start("Otto")
        ActivityLog(folder: folder).start("Otto")
        #expect(unfinished().count == ActivityLog.kept)
        #expect(unfinished().contains { !$0.contains("2020-01") })
    }

    @Test func errorsAreNamedWithoutTheirMessage() {
        #expect(CoreError.Coded(code: "agent_missing", args: ["secret"], msg: "secret").kind == "agent_missing")
        #expect(CoreError.Git(msg: "secret").kind == "Git")
        #expect(!CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "secret"]).kind.contains("secret"))
    }
}
