import MatineeKit
import Testing

@MainActor struct OpenQueueTests {
    private func items(_ ids: String...) -> [PlaybackItem] { ids.map { PlaybackItem(videoId: $0) } }

    @Test func movesThroughItsItems() {
        var queue = OpenQueue()
        #expect(queue.open(items("a", "b", "c"), start: 1, title: "List")?.videoId == "b")
        #expect(queue.info?.position == 1 && queue.info?.count == 3 && queue.title == "List")
        #expect(queue.hasNext && queue.hasPrevious && queue.upcoming?.videoId == "c")
        #expect(queue.next()?.videoId == "c")
        #expect(!queue.hasNext && queue.next() == nil && queue.info?.position == 2)
        #expect(queue.previous()?.videoId == "b")
    }

    @Test func onlyItsOwnSourceExtendsIt() {
        var queue = OpenQueue()
        _ = queue.open(items("a"), start: 0, title: nil)
        let first = queue.token
        queue.append(items("b"), token: first)
        #expect(queue.info?.count == 2 && queue.isCurrent(first))
        _ = queue.open(items("x"), start: 0, title: nil)
        queue.append(items("c"), token: first)
        #expect(queue.info?.count == 1 && !queue.isCurrent(first))
        queue.clear()
        #expect(!queue.isOpen && queue.info == nil && !queue.isCurrent(queue.token))
    }

    @Test func openingNothingKeepsTheQueue() {
        var queue = OpenQueue()
        _ = queue.open(items("a", "b"), start: 0, title: "List")
        #expect(queue.open([], start: 0, title: nil) == nil && queue.info?.count == 2 && queue.title == "List")
    }

    @Test func resumesUnlessBarelyStartedOrNearlyOver() {
        let item = PlaybackItem(videoId: "a", lengthSeconds: 100)
        #expect(item.resumePosition(nil) == 0)
        #expect(item.resumePosition(item.watched(to: 10, of: nil)) == 0)
        #expect(item.resumePosition(item.watched(to: 50, of: nil)) == 50)
        #expect(item.resumePosition(item.watched(to: 85, of: nil)) == 0)
        #expect(PlaybackItem(videoId: "b").watched(to: 5, of: 61.7).lengthSeconds == 61)
    }
}
