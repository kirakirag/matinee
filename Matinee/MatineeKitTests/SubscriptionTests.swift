import Foundation
import MatineeKit
import Testing

private let channelID = "UCq2fDk8Tn3ZbWm0yLpXeR7A"

@Test func explicitResubscribeWinsEvenWhenADeletionHasALaterTimestamp() throws {
    let store = try Store.inMemory()
    let channel = Channel(id: channelID, name: "Example", thumbnailURL: nil, subscribedAt: Date(timeIntervalSince1970: 10))
    try store.upsert([channel])
    try store.unsubscribe(channelId: channelID, at: Date(timeIntervalSince1970: 20))
    let deleted = try store.syncSnapshot()
    try store.upsert([channel])
    _ = try store.mergeSync(with: deleted)
    #expect(try store.subscriptions().map(\.id) == [channelID])
    #expect(try store.tombstones().isEmpty)
}

#if os(macOS) || os(iOS)
@MainActor struct SubscriptionTests {
    @Test(arguments: [false, true])
    func rapidTogglesAndReloadKeepTheLastAction(keepUnsubscribed: Bool) async throws {
        let store = try Store.inMemory()
        let subscriptions = Subscriptions(store: store, keepUnsubscribed: keepUnsubscribed)
        var refreshes = 0
        subscriptions.onChange = { refreshes += 1 }
        await subscriptions.load()
        for i in 0..<21 { subscriptions.toggle(channelID, name: "Channel \(i)") }
        #expect(subscriptions.contains(channelID))
        #expect(subscriptions.channels.map(\.name) == ["Channel 20"])
        await subscriptions.load()
        #expect(subscriptions.contains(channelID))
        #expect(subscriptions.channels.map(\.name) == ["Channel 20"])
        #expect(try store.tombstones().isEmpty)
        #expect(refreshes == 1)

        subscriptions.unsubscribe(id: channelID)
        #expect(!subscriptions.contains(channelID))
        #expect(subscriptions.channels.count == (keepUnsubscribed ? 1 : 0))
        subscriptions.prune()
        #expect(subscriptions.channels.isEmpty)
        await subscriptions.load()
        #expect(try store.subscriptions().isEmpty)
        #expect(try store.tombstones().count == 1)
        #expect(refreshes == 2)
    }
}
#endif
