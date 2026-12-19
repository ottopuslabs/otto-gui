import Testing
@testable import Otto

struct ToolbarTitleTests {
    @Test func middleTruncated() {
        #expect("otto-gui".middleTruncated() == "otto-gui")
        #expect(String(repeating: "a", count: 32).middleTruncated() == String(repeating: "a", count: 32))
        let cut = "feature/a-really-long-branch-name-for-the-toolbar".middleTruncated()
        #expect(cut.count == 32)
        #expect(cut == "feature/a-reall…-for-the-toolbar")
    }
}
