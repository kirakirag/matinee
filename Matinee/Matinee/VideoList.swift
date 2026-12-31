import MatineeKit
import SwiftUI

/// What every list does with a video: Return plays it, `s` saves it for offline, ⇧S only its sound, `c` opens its channel, `d` subscribes to
/// that or unsubscribes.
@MainActor struct VideoActions: DynamicProperty {
    @Environment(Navigator.self) var nav
    @Environment(PlaybackController.self) var player: PlaybackController?
    @Environment(DownloadManager.self) var downloads: DownloadManager?
    @Environment(Subscriptions.self) var subscriptions: Subscriptions?

    func copyLink(_ videoId: String) { nav.copy(YouTubeURL.watchURL(videoId: videoId)) }

    @discardableResult func save(_ item: PlaybackItem, soundOnly: Bool = false) -> Bool {
        downloads?.save(item, soundOnly: soundOnly)
        return downloads != nil
    }

    func key(_ item: PlaybackItem, _ key: Character) -> Bool {
        switch key {
        case "s": return save(item)
        case "S": return save(item, soundOnly: true)
        case "d":
            subscriptions?.toggle(item.channelId, name: item.channelName)
            return subscriptions != nil
        case "c":
            guard let channel = item.channel else { return false }
            nav.push(.channel(.id(channel.id), name: channel.name))
            return true
        default: return false
        }
    }
}

/// A video in a list: its thumbnail, title, channel, a line or two of `detail` and how much was watched.
struct VideoRow<Detail: View>: View {
    let item: PlaybackItem
    var showsChannel = true
    var progress: Double?
    @ViewBuilder let detail: Detail

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Thumbnail(videoId: item.videoId, url: item.thumbnailURL, channelId: item.channelId).frame(width: 120)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.shownTitle).font(.body.weight(.medium)).lineLimit(2)
                if showsChannel { Text(item.channelName).foregroundStyle(.secondary).lineLimit(1) }
                detail
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear).controlSize(.small).frame(maxWidth: 160)
                }
            }
        }
        .listRow()
    }
}

/// The small grey last line of a row.
struct RowNote: View {
    let text: Text
    init(_ text: String) { self.text = Text(text) }
    init(_ date: Date) { text = Text(date, format: .relative(presentation: .named)) }
    var body: some View { text.font(.caption).foregroundStyle(.tertiary) }

    static func duration(_ seconds: Int) -> String {
        Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

extension View {
    func listRow() -> some View { padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading) }

    /// A key that works in the view without a visible button.
    func shortcut(_ key: KeyEquivalent, _ modifiers: EventModifiers = [], disabled: Bool = false, action: @escaping () -> Void) -> some View {
        background {
            Button("", action: action).keyboardShortcut(key, modifiers: modifiers).opacity(0).allowsHitTesting(false).disabled(disabled)
        }
    }

    /// Runs `rebuild` when one of Settings' DeArrow options changes.
    func onDeArrowChange(_ rebuild: @escaping () -> Void) -> some View { modifier(DeArrowChange(rebuild: rebuild)) }
}

private struct DeArrowChange: ViewModifier {
    @AppStorage("dearrowTitles") private var titles = true
    @AppStorage("dearrowThumbnails") private var thumbnails = true
    let rebuild: () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: titles) { rebuild() }.onChange(of: thumbnails) { rebuild() }
    }
}
