import Testing
@testable import HermesKit

/// Reading back through a long chat holds a few rows around the screen (`docs/chat.md` §4).
@Suite("Reading back holds a few rows around the screen")
struct TranscriptScrollTests {
    @Test("A resident Mac page can retain older rows without changing other clients")
    func residentPage() {
        #expect(TranscriptWindow.lastAfterDropBelow(lastVisible: 50, end: 130, keeping: 76) == nil)
        #expect(TranscriptWindow.lastAfterDropBelow(lastVisible: 50, end: 131, keeping: 76) == 126)
        #expect(TranscriptWindow.firstAfterDropAbove(firstVisible: 80, first: 1, keeping: 76) == nil)
        #expect(TranscriptWindow.firstAfterDropAbove(firstVisible: 80, first: 0, keeping: 76) == 4)
        #expect(TranscriptWindow.lastAfterDropBelow(lastVisible: 50, end: 131) == 54)
        #expect(TranscriptWindow.firstAfterDropAbove(firstVisible: 80, first: 0) == 76)
    }

    @Test("A fold only returns to an end the reader was already following")
    func disclosureFollow() {
        var follow = TranscriptDisclosureFollow()
        func finish(distance: Double, canFollow: Bool) -> Bool {
            follow.finish(distance: distance, canFollow: canFollow)
        }
        follow.begin(distance: 0, canFollow: true)
        follow.begin(distance: 44, canFollow: true) // second tap during the hold
        #expect(finish(distance: 88, canFollow: true))
        #expect(!finish(distance: 88, canFollow: true))
        for start in [3.0, 44, 120, -8] {
            follow.begin(distance: start, canFollow: true)
            #expect(!finish(distance: 80, canFollow: true))
        }
        follow.begin(distance: 0, canFollow: true)
        follow.cancel() // a drag or a different chat takes over
        follow.begin(distance: 44, canFollow: true)
        #expect(!finish(distance: 80, canFollow: true))
        follow.begin(distance: 0, canFollow: false)
        #expect(!finish(distance: 44, canFollow: true))
        follow.begin(distance: 0, canFollow: true)
        #expect(!finish(distance: 44, canFollow: false))
        follow.begin(distance: 0, canFollow: true)
        #expect(!finish(distance: 0, canFollow: true))
    }

    @Test("Rows below the screen stay until there are more than a few past it")
    func dropBelow() {
        // On screen through row 50: four rows past it stay, and up to three more may wait.
        #expect(TranscriptWindow.lastAfterDropBelow(lastVisible: 50, end: 58) == nil)
        #expect(TranscriptWindow.lastAfterDropBelow(lastVisible: 50, end: 59) == 54)
        #expect(TranscriptWindow.lastAfterDropBelow(lastVisible: 50, end: 80) == 54)
    }

    @Test("Rows above the screen stay until there are more than a few before it")
    func dropAbove() {
        #expect(TranscriptWindow.firstAfterDropAbove(firstVisible: 20, first: 13) == nil)
        #expect(TranscriptWindow.firstAfterDropAbove(firstVisible: 20, first: 12) == 16)
        #expect(TranscriptWindow.firstAfterDropAbove(firstVisible: 20, first: 0) == 16)
    }

    @Test("Dropping never takes a row on screen or the ones kept past it")
    func keepsTheScreen() {
        for visible in 0..<40 {
            for edge in 0..<80 {
                if let last = TranscriptWindow.lastAfterDropBelow(lastVisible: visible, end: edge) {
                    #expect(last == visible + TranscriptWindow.keptBeyond)
                    #expect(last < edge)
                }
                if let first = TranscriptWindow.firstAfterDropAbove(firstVisible: visible, first: edge) {
                    #expect(first == visible - TranscriptWindow.keptBeyond)
                    #expect(first > edge)
                }
            }
        }
    }

    @Test("Back down, a few screens of rows come back, and none past the end")
    func showLater() {
        #expect(TranscriptWindow.lastAfterShowLater(last: 30, count: 100) == 40)
        #expect(TranscriptWindow.lastAfterShowLater(last: 95, count: 100) == 99)
        #expect(TranscriptWindow.lastAfterShowLater(last: 99, count: 100) == nil)
    }

    @Test("Rows coming back above cover a page of reading")
    func bringBack() {
        #expect(TranscriptWindow.bringBackSteps * TranscriptWindow.fillStep >= TranscriptWindow.readingPage)
        #expect((TranscriptWindow.bringBackSteps - 1) * TranscriptWindow.fillStep < TranscriptWindow.readingPage)
    }

    @Test("The earlier page is asked for before the window reaches the oldest held message")
    func fetchesAhead() {
        let ahead = TranscriptWindow.fetchAheadRows
        #expect(TranscriptWindow.fetchesEarlier(first: ahead, hasEarlier: true, isLoading: false))
        #expect(TranscriptWindow.fetchesEarlier(first: 0, hasEarlier: true, isLoading: false))
        #expect(!TranscriptWindow.fetchesEarlier(first: ahead + 1, hasEarlier: true, isLoading: false))
        #expect(!TranscriptWindow.fetchesEarlier(first: 10, hasEarlier: false, isLoading: false))
        #expect(!TranscriptWindow.fetchesEarlier(first: 10, hasEarlier: true, isLoading: true))
    }

    @Test("A drop below never takes a row that starts on screen")
    func dropsOnlyBelow() {
        #expect(TranscriptWindow.dropsOnlyBelow(firstGoingTop: 1200, screenBottom: 1000))
        #expect(TranscriptWindow.dropsOnlyBelow(firstGoingTop: 1000, screenBottom: 1000))
        // Counted from rows a page had pushed far above the view.
        #expect(!TranscriptWindow.dropsOnlyBelow(firstGoingTop: 2322, screenBottom: 11514))
    }

    @Test("Dropped-above placeholder room is kept only while the reading width matches")
    func droppedAboveRoomWidthCheck() {
        #expect(TranscriptWindow.keepsDroppedAboveRoom(measuredAt: 760, currentWidth: 760))
        #expect(TranscriptWindow.keepsDroppedAboveRoom(measuredAt: 760, currentWidth: 760.2))
        #expect(!TranscriptWindow.keepsDroppedAboveRoom(measuredAt: 760, currentWidth: 580))
        #expect(!TranscriptWindow.keepsDroppedAboveRoom(measuredAt: 580, currentWidth: 760))
        #expect(!TranscriptWindow.keepsDroppedAboveRoom(measuredAt: nil, currentWidth: 580))
        #expect(!TranscriptWindow.keepsDroppedAboveRoom(measuredAt: 580, currentWidth: 0))
        #expect(!TranscriptWindow.keepsDroppedAboveRoom(measuredAt: .nan, currentWidth: 580))
    }
}
