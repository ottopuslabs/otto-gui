import Testing
import UniformTypeIdentifiers
@testable import Otto

struct EditorTests {
    @Test func filesAreShownWithoutAChosenEditor() {
        #expect(Editor.onlyShows(.swiftSource, app: "com.apple.dt.Xcode"))
        #expect(Editor.onlyShows(.png, app: "com.apple.Preview"))
        #expect(Editor.onlyShows(.pdf, app: nil))
        #expect(Editor.onlyShows(.folder, app: "com.apple.finder"))
    }

    @Test func whatWouldRunGoesToATextEditor() {
        #expect(!Editor.onlyShows(.shellScript, app: "com.apple.Terminal"))
        #expect(!Editor.onlyShows(UTType(filenameExtension: "command"), app: "com.apple.Terminal"))
        #expect(!Editor.onlyShows(.applicationBundle, app: nil))
        #expect(!Editor.onlyShows(.unixExecutable, app: "com.apple.Terminal"))
        #expect(!Editor.onlyShows(nil, app: "com.apple.Terminal"))
        // An editor shows a script's text.
        #expect(Editor.onlyShows(.shellScript, app: "com.microsoft.VSCode"))
    }
}
