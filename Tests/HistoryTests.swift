import Foundation
import Testing
@testable import Memos

@Suite struct HistoryTests {
    @Test func backAndForwardWalkTheStack() {
        var history = History()
        let a = UUID(), b = UUID(), c = UUID()
        history.push(a); history.push(b); history.push(c)
        #expect(history.back() == b)
        #expect(history.back() == a)
        #expect(history.back() == nil)
        #expect(history.forward() == b)
    }

    @Test func pushingAfterGoingBackDropsTheForwardEntries() {
        var history = History()
        let a = UUID(), b = UUID(), c = UUID()
        history.push(a); history.push(b)
        _ = history.back()
        history.push(c)
        #expect(history.canGoForward == false)
        #expect(history.back() == a)
    }

    @Test func aMemoGivenANewIDKeepsItsPlaces() {
        var history = History()
        let a = UUID(), b = UUID(), c = UUID(), moved = UUID()
        history.push(a); history.push(b); history.push(c)
        _ = history.back()
        history.remap([a: moved])
        #expect(history.back() == moved)
        #expect(history.forward() == b)
        #expect(history.forward() == c)
    }

    @Test func pushingTheCurrentEntryAgainIsIgnored() {
        var history = History()
        let a = UUID()
        history.push(a); history.push(a)
        #expect(history.canGoBack == false)
    }
}
