import Foundation
import Testing
@testable import Otto

struct UpdatesTests {
    static func v(_ s: String) -> Version { Version(s)! }

    @Test func versionOrder() {
        #expect(Self.v("0.3.0-rc.1") < Self.v("0.3.0"))
        #expect(Self.v("0.3.0") < Self.v("0.3.1"))
        #expect(Self.v("0.9.0") < Self.v("0.10.0"))
        #expect(Self.v("0.3.0-rc.2") < Self.v("0.3.0-rc.10"))
        #expect(Self.v("v1.0.0") == Self.v("1.0.0"))
        #expect(Version("nightly") == nil && Version("1.0") == nil && Version("1.0.0-beta") == nil)
    }

    static let json = Data("""
    [{"tag_name":"v0.4.0","html_url":"https://github.com/o/r/releases/tag/v0.4.0","draft":true,"prerelease":false},
     {"tag_name":"v0.3.1-rc.1","html_url":"https://github.com/o/r/releases/tag/v0.3.1-rc.1","draft":false,"prerelease":true},
     {"tag_name":"v0.3.0","html_url":"https://github.com/o/r/releases/tag/v0.3.0","draft":false,"prerelease":false},
     {"tag_name":"v0.2.0","html_url":"https://github.com/o/r/releases/tag/v0.2.0","draft":false,"prerelease":false}]
    """.utf8)

    @Test func picking() {
        // Stable users skip the rc and the draft.
        #expect(UpdateRules.pick(from: Self.json, current: Self.v("0.2.0"))?.tag == "v0.3.0")
        #expect(UpdateRules.pick(from: Self.json, current: Self.v("0.3.0")) == nil)
        // A release candidate sees newer candidates.
        #expect(UpdateRules.pick(from: Self.json, current: Self.v("0.3.0-rc.1"))?.tag == "v0.3.1-rc.1")
        #expect(UpdateRules.pick(from: Self.json, current: Self.v("0.2.0"), skipped: "v0.3.0") == nil)
        #expect(UpdateRules.pick(from: Data("nope".utf8), current: Self.v("0.1.0")) == nil)
    }

    @Test func theSiteIsAskedFirst() {
        #expect(UpdateRules.sources(rc: false).map { $0.host() } == ["ottogui.app", "api.github.com"])
        #expect(UpdateRules.sources(rc: true).map { $0.host() } == ["api.github.com"], "the site lists no candidates")
        #expect(UpdateRules.isList(Self.json))
        #expect(!UpdateRules.isList(Data("<html>".utf8)) && !UpdateRules.isList(Data("[]".utf8)))
    }

    @Test func onceADay() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateRules.isDue(last: nil, now: now))
        #expect(!UpdateRules.isDue(last: now.addingTimeInterval(-3600), now: now))
        #expect(UpdateRules.isDue(last: now.addingTimeInterval(-86_400), now: now))
        #expect(UpdateRules.isDue(last: now.addingTimeInterval(60), now: now)) // clock moved back
    }

    @Test func homebrew() {
        #expect(UpdateRules.cask(rc: false, exists: { $0 == "/opt/homebrew/Caskroom/otto" }) == "otto")
        #expect(UpdateRules.cask(rc: false, exists: { $0 == "/usr/local/Caskroom/otto@beta" }) == "otto@beta")
        #expect(UpdateRules.cask(rc: true, exists: { $0.hasSuffix("/otto") || $0.hasSuffix("/otto@beta") }) == "otto@beta")
        #expect(UpdateRules.cask(rc: false, exists: { $0 == "/opt/homebrew/Caskroom/otto@0.2.0" }) == nil) // pinned: DMG path
        #expect(UpdateRules.cask(rc: false, exists: { _ in false }) == nil)
    }
}
