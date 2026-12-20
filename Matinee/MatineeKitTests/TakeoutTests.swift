import Foundation
@testable import MatineeKit
import Testing

private let sample = """
[{"header":"YouTube","title":"Watched Stanford CS336 Lecture 3","titleUrl":"https://www.youtube.com/watch?v\\u003dlVynu4bo1rY",
  "subtitles":[{"name":"Stanford Online","url":"https://www.youtube.com/channel/UCBa5G_ESCn8Yd4vw5U-gIcg"}],
  "time":"2026-11-01T12:34:56.789Z","products":["YouTube"],"activityControls":["YouTube watch history"]},
 {"header":"YouTube","title":"Watched Some ad","titleUrl":"https://www.youtube.com/watch?v\\u003daaaaaaaaaaa",
  "time":"2026-11-01T12:30:00Z","products":["YouTube"],"details":[{"name":"From Google Ads"}]},
 {"header":"YouTube","title":"Watched a video that has been removed","time":"2026-10-30T10:00:00Z","products":["YouTube"]},
 {"header":"YouTube Music","title":"Watched A song","titleUrl":"https://music.youtube.com/watch?v\\u003dbbbbbbbbbbb",
  "time":"2026-10-29T10:00:00Z","products":["YouTube"]},
 {"header":"YouTube","title":"Watched Lecture 3 again","titleUrl":"https://www.youtube.com/watch?v\\u003dlVynu4bo1rY",
  "time":"2026-10-20T08:00:00Z","products":["YouTube"]},
 {"header":"YouTube","title":"Watched No channel","titleUrl":"https://www.youtube.com/watch?v\\u003dddddddddddd",
  "time":"2026-10-18T08:00:00.5Z","products":["YouTube"]}]
"""

@Test func takeoutHistoryKeepsYouTubeWatchesNewestPerVideo() throws {
    let watches = try TakeoutHistory.parse(Data(sample.utf8))
    #expect(watches.map(\.videoId) == ["lVynu4bo1rY", "ddddddddddd"], "no ads, removed videos or Music; one per video")
    let first = watches[0]
    #expect(first.title == "Stanford CS336 Lecture 3" && first.channelName == "Stanford Online")
    #expect(first.channelId == "UCBa5G_ESCn8Yd4vw5U-gIcg")
    #expect(first.watchedAt == ISO8601DateFormatter().date(from: "2026-11-01T12:34:56Z")!.addingTimeInterval(0.789))
    #expect(watches[1].channelId == nil && watches[1].channelName == "")
}

@Test func takeoutHistoryRejectsOtherFiles() {
    #expect(throws: TakeoutHistory.NotTakeout.self) { try TakeoutHistory.parse(Data(#"{"a":1}"#.utf8)) }
    #expect(throws: TakeoutHistory.NotTakeout.self) { try TakeoutHistory.parse(Data(#"[{"id":123}]"#.utf8)) }
    #expect(throws: TakeoutHistory.NotTakeout.self) { try TakeoutHistory.parse(Data("<html></html>".utf8)) }
}

@Test func takeoutHistoryRecognizesOnlyYouTubeWatchLinks() throws {
    let text = sample.replacingOccurrences(of: "www.youtube.com", with: "notyoutube.com")
    #expect(try TakeoutHistory.parse(Data(text.utf8)).isEmpty)
    let mobile = sample.replacingOccurrences(of: "www.youtube.com", with: "m.youtube.com")
    #expect(try TakeoutHistory.parse(Data(mobile.utf8)).count == 2)
    #expect(try TakeoutHistory.parse(Data("[]".utf8)).isEmpty)
}

@Test func newerImportsRefreshMetadataAndRankingEvenWhenTheNewestVideoIsUnchanged() throws {
    let store = try Store.inMemory()
    let previous = try TakeoutHistory.parse(Data(sample.utf8))
    try store.saveImportedWatches(previous)
    let before = try store.profileStamp()
    let text = sample.replacingOccurrences(of: "No channel", with: "Edited")
        .replacingOccurrences(of: "2026-10-18", with: "2026-10-19")
    try store.saveImportedWatches(TakeoutHistory.parse(Data(text.utf8)))
    #expect(try store.profileStamp() != before)
    try store.saveImportedWatches(previous)
    #expect(try store.importedWatches(limit: 10).last?.title == "Edited")
}

@Test func importedWatchesAreStoredApartFromHistory() throws {
    let s = try Store.inMemory()
    let w = try TakeoutHistory.parse(Data(sample.utf8))
    #expect(try s.saveImportedWatches(w) == 2)
    #expect(try s.saveImportedWatches(w) == 0, "importing the same file again adds nothing")
    #expect(try s.importedWatches(limit: 10).map(\.videoId) == ["lVynu4bo1rY", "ddddddddddd"], "newest first")
    #expect(try s.history().isEmpty, "History stays as it was")
}

// Takeout's subscriptions.csv: the header is in the account's language, a title may hold commas and quotes.
private let subscriptionsCSV = "\u{FEFF}Channel Id,Channel Url,Channel Title\r\n"
    + "UCBa5G_ESCn8Yd4vw5U-gIcg,http://www.youtube.com/channel/UCBa5G_ESCn8Yd4vw5U-gIcg,Stanford Online\r\n"
    + "UCabcdefghijklmnopqrstuv,http://www.youtube.com/channel/UCabcdefghijklmnopqrstuv,\"Talks, \"\"live\"\"\"\r\n"
    + "not-a-channel,http://www.youtube.com/channel/x,Broken\r\n"
    + "\r\n"

@Test func takeoutSubscriptionsReadsChannels() throws {
    let channels = try TakeoutSubscriptions.parse(Data(subscriptionsCSV.utf8))
    #expect(channels.map(\.id) == ["UCBa5G_ESCn8Yd4vw5U-gIcg", "UCabcdefghijklmnopqrstuv"], "header and bad IDs skipped")
    #expect(channels.map(\.name) == ["Stanford Online", "Talks, \"live\""])
    #expect(channels.allSatisfy { $0.thumbnailURL == nil })
}

@Test func takeoutSubscriptionsAcceptsAnEmptyExport() throws {
    #expect(try TakeoutSubscriptions.parse(Data("Kanal-ID,Kanal-URL,Kanaltitel\n".utf8)).isEmpty)
}

@Test func takeoutSubscriptionsRejectsOtherFiles() {
    #expect(throws: TakeoutSubscriptions.NotTakeout.self) { try TakeoutSubscriptions.parse(Data(sample.utf8)) }
    #expect(throws: TakeoutSubscriptions.NotTakeout.self) { try TakeoutSubscriptions.parse(Data()) }
    #expect(throws: TakeoutSubscriptions.NotTakeout.self) { try TakeoutSubscriptions.parse(Data([0xFF, 0xFE, 0x00])) }
    #expect(throws: TakeoutSubscriptions.NotTakeout.self) { try TakeoutSubscriptions.parse(Data("A,B,C\n1,2,3".utf8)) }
    let truncated = subscriptionsCSV + "UCabcdefghijklmnopqrstuw,url,\"truncated"
    #expect(throws: TakeoutSubscriptions.NotTakeout.self) { try TakeoutSubscriptions.parse(Data(truncated.utf8)) }
}

@Test func importedSubscriptionsKeepExistingChannels() throws {
    let s = try Store.inMemory()
    let avatar = URL(string: "https://yt3.ggpht.com/a")!
    try s.upsert([Channel(id: "UCBa5G_ESCn8Yd4vw5U-gIcg", name: "Stanford", thumbnailURL: avatar, subscribedAt: .distantPast)])
    let channels = try TakeoutSubscriptions.parse(Data(subscriptionsCSV.utf8))
    #expect(try s.addSubscriptions(channels) == 1)
    #expect(try s.addSubscriptions(channels) == 0, "importing the same file again adds nothing")
    let saved = try s.subscriptions()
    #expect(saved.count == 2)
    #expect(saved.first { $0.id == "UCBa5G_ESCn8Yd4vw5U-gIcg" } == Channel(id: "UCBa5G_ESCn8Yd4vw5U-gIcg", name: "Stanford",
                                                                          thumbnailURL: avatar, subscribedAt: .distantPast),
            "an existing subscription keeps its name, avatar and date")
}
