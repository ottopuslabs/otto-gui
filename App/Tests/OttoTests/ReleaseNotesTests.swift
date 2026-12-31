import OttoCore
import Testing
@testable import Otto

@MainActor @Suite(.serialized) struct ReleaseNotesTests {
    private let base = RepoModelTests()

    @Test func theSheetOpensForATagOrTheBranchButNotWithoutAnAgent() async {
        let folder = RepoModelTests.Folder()
        let r = folder.repo("a", file: "one.txt")
        r.git("tag", "v1.0.0")
        let model = RepoModel()
        model.installedAgents = [.custom(command: "/usr/bin/false")]
        model.open(r.path, remember: false)
        #expect(await base.until { model.tags.count == 1 })
        model.aiEnabled = false
        model.writeNotes()
        #expect(model.writingNotes == nil && model.alert != nil)
        model.aiEnabled = true
        model.writeNotes()
        // Another agent may be chosen in this Mac's settings, which then isn't there.
        if model.aiBlocker == nil {
            #expect(model.writingNotes?.to == "HEAD")
            model.writeNotes(for: model.tags[0])
            #expect(model.writingNotes?.to == "refs/tags/v1.0.0")
        }
    }
}
