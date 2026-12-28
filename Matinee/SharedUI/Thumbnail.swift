import ImageIO
import MatineeKit
import SwiftUI

#if os(macOS)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif

private extension Image {
    init(platform image: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: image)
        #else
        self.init(uiImage: image)
        #endif
    }
}

/// The placeholder's gray and a thumbnail's corners, as each system's lists have them.
private enum Style {
    #if os(macOS)
    static let fill = HierarchicalShapeStyle.quaternary
    static let cornerRadius: CGFloat = 5
    #else
    static let fill = Color(.secondarySystemFill)
    static let cornerRadius: CGFloat = 8
    #endif
}

/// Thumbnails and avatars from explicit URLs (for videos: DeArrow's, else YouTube's automatic mid-video frame; the
/// uploader's designed thumbnail is never shown),
/// cached on disk by URLCache and decoded images in memory, keyed by URL.
/// Fetching and decoding happen off the main actor; the view shows a placeholder until the image is ready.
@MainActor final class ThumbnailLoader {
    static let shared = ThumbnailLoader()

    private let memory = NSCache<NSString, PlatformImage>()
    /// URLs that failed this session (DeArrow renders on demand and can hang); not retried.
    private var failed: Set<URL> = []
    /// Loads in flight, so a row and a prefetch asking for the same image share one fetch and decode.
    private var loading: [NSString: Task<PlatformImage?, Never>] = [:]
    private let session: URLSession = {
        // Cached on disk, but no cookies (see PrivateHTTP).
        let config = PrivateHTTP.configuration(cache: URLCache(memoryCapacity: 16 << 20, diskCapacity: 200 << 20,
                                                               directory: URL.cachesDirectory.appending(path: "Thumbnails")))
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    /// Decoded images are per size; the downloaded bytes are shared through the URL cache.
    private static func key(_ url: URL, _ maxPixelSize: Int) -> NSString { "\(maxPixelSize) \(url.absoluteString)" as NSString }

    /// Puts the first of `urls` that loads in `image`, or nothing. False when none did.
    @discardableResult
    func show(_ urls: [URL], maxPixelSize: Int, in image: Binding<PlatformImage?>) async -> Bool {
        for url in urls {
            if let hit = memory.object(forKey: Self.key(url, maxPixelSize)) { image.wrappedValue = hit; return true }
            let loaded = await load(url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled else { return true }   // the row was reused for another video while loading
            if let loaded { image.wrappedValue = loaded; return true }
        }
        image.wrappedValue = nil
        return false
    }

    /// Starts loading thumbnails the list is about to show, so scrolling doesn't reveal placeholders.
    func prefetch(_ urls: [URL], maxPixelSize: Int = 480) {
        for url in urls {
            let key = Self.key(url, maxPixelSize)
            guard memory.object(forKey: key) == nil, !failed.contains(url), loading[key] == nil else { continue }
            Task { _ = await load(url, maxPixelSize: maxPixelSize) }
        }
    }

    private func load(_ url: URL, maxPixelSize: Int) async -> PlatformImage? {
        let key = Self.key(url, maxPixelSize)
        if let hit = memory.object(forKey: key) { return hit }
        guard !failed.contains(url) else { return nil }
        if let running = loading[key] { return await running.value }
        let task = Task { await fetch(url, maxPixelSize: maxPixelSize) }
        loading[key] = task
        defer { loading[key] = nil }
        return await task.value
    }

    private func fetch(_ url: URL, maxPixelSize: Int) async -> PlatformImage? {
        let cg: CGImage?
        do {
            cg = try await Self.fetchAndDecode(url, maxPixelSize: maxPixelSize, session: session)
        } catch {
            // A cancelled load (the row was reused or scrolled away) or a connection problem says nothing
            // about the URL; only a timeout does (DeArrow can hang rendering a frame).
            if !Task.isCancelled, (error as? URLError)?.code == .timedOut { failed.insert(url) }
            return nil
        }
        guard let cg else {
            failed.insert(url)   // a bad HTTP status or an undecodable image
            return nil
        }
        #if os(macOS)
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        #else
        let image = UIImage(cgImage: cg)
        #endif
        memory.setObject(image, forKey: Self.key(url, maxPixelSize))
        return image
    }

    /// Nil for a bad status or undecodable data; throws the transport error otherwise.
    @concurrent private static func fetchAndDecode(_ url: URL, maxPixelSize: Int, session: URLSession) async throws -> CGImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // Decoded here at the size it's shown (a 120 pt row needs a few hundred pixels, not the full frame), and now
        // rather than lazily on the main thread at first draw.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

struct Thumbnail: View {
    let videoId: String
    /// DeArrow's thumbnail. Without one, or when it fails, YouTube's automatic frame from the middle of the video
    /// (as FreeTube's "middle" setting): a real frame, never the uploader's designed thumbnail.
    var url: URL?
    /// The video's channel: with no frame either, a subscribed channel's avatar fills the placeholder.
    var channelId: String?
    /// Longest side in pixels to decode: enough for a 120 pt row on a 3x display. Bigger views pass more.
    var maxPixelSize = 480
    var cornerRadius = Style.cornerRadius
    @State private var image: PlatformImage?
    @State private var avatar: PlatformImage?
    @State private var imageVideoId: String?

    var body: some View {
        let avatarURL = channelId.flatMap { ChannelAvatars.shared.urls[$0] }
        Rectangle()
            .fill(Style.fill)
            .overlay {
                if let image {
                    Image(platform: image).resizable().aspectRatio(contentMode: .fill)
                } else if let avatar {
                    // The avatar, round, over a blurred and darkened copy of itself.
                    GeometryReader { g in
                        let diameter = g.size.height * 0.6
                        Image(platform: avatar).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: g.size.width, height: g.size.height)
                            .blur(radius: g.size.height / 6)
                            .overlay(.black.opacity(0.3))
                        Image(platform: avatar).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: diameter, height: diameter)
                            .clipShape(.circle)
                            .position(x: g.size.width / 2, y: g.size.height / 2)
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: cornerRadius))
            .task(id: "\(videoId) \(url?.absoluteString ?? "") \(avatarURL?.absoluteString ?? "")") {
                if imageVideoId != videoId { image = nil; avatar = nil }   // a reused row must not show another video's
                imageVideoId = videoId
                let loader = ThumbnailLoader.shared
                if await loader.show([url, Self.frameURL(videoId)].compactMap(\.self), maxPixelSize: maxPixelSize, in: $image) { return }
                // Up to ~290 pt (60% of a 480 pt-wide player placeholder's height) on a 2x display.
                await loader.show([avatarURL].compactMap(\.self), maxPixelSize: 600, in: $avatar)
            }
    }

    /// mq2 is the frame YouTube captures halfway through, 320×180. Nil for a playlist's ID.
    static func frameURL(_ videoId: String) -> URL? {
        VideoID.isValid(videoId) ? URL(string: "https://i.ytimg.com/vi/\(videoId)/mq2.jpg") : nil
    }
}

/// A round channel avatar; without an image, the first letter of `name`.
struct Avatar: View {
    let url: URL?
    var name = ""
    let size: CGFloat
    @State private var image: PlatformImage?

    var body: some View {
        Circle()
            .fill(Style.fill)
            .frame(width: size, height: size)
            .overlay {
                if let image {
                    Image(platform: image).resizable().aspectRatio(contentMode: .fill)
                } else if let initial = name.trimmingCharacters(in: .whitespaces).first {
                    Text(String(initial).uppercased())
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(.circle)
            .task(id: url) {
                image = nil   // a reused row must not show another channel's avatar
                // At most 60 pt across: 360 px covers a 3x display with room to spare.
                await ThumbnailLoader.shared.show([url].compactMap(\.self), maxPixelSize: 360, in: $image)
            }
    }
}
