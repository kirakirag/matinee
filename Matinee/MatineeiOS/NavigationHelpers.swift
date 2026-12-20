import MatineeKit
import SwiftUI

/// Shared navigation destination renderer so every tab opens channels and playlists in its own stack.
struct SubscriptionDestinationView: View {
    let destination: SubscriptionDestination
    @Binding var path: [SubscriptionDestination]

    var body: some View {
        switch destination {
        case .channel(let ref, let name):
            ChannelRouteView(ref: ref, name: name) { playlistId, title in
                path.append(.playlist(playlistId, title: title))
            }
        case .playlist(let id, let title):
            PlaylistRouteView(id: id, title: title)
        }
    }
}

/// Triggers a paced speculative resolve on touch-down without interfering with `List`/`ScrollView` panning.
struct PrefetchButtonStyle: ButtonStyle {
    let onPress: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, pressed in
                if pressed { onPress() }
            }
    }
}
