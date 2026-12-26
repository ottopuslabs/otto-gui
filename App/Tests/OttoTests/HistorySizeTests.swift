import Testing
@testable import Otto

@Suite struct HistorySizeTests {
    @Test func fitsItsRowsUntilDragged() {
        #expect(historySize(dragged: nil, rows: 200, window: 800).height == 200)
        #expect(historySize(dragged: nil, rows: 9000, window: 800).height == 260)
    }

    @Test func draggedPastItsRowsButNotOverTheFiles() {
        #expect(historySize(dragged: 400, rows: 200, window: 800).height == 400)
        #expect(historySize(dragged: 900, rows: 200, window: 800) == (460, 460))
        #expect(historySize(dragged: 900, rows: 200, window: 0) == (120, 120))
    }
}
