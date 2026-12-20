import ImageIO
import MatineeKit
import Observation
import SwiftUI
import UIKit

/// Off-main-thread thumbnail fetcher and decoder with cookie-free disk cache (`PrivateHTTP`) and in-memory `NSCache`.
@MainActor final class ThumbnailLoader {
    static let shared = ThumbnailLoader()

    private let memory = NSCache<NSString, UIImage>()
    private var failed: Set<URL> = []
    private var loading: [NSString: Task<UIImage?, Never>] = [:]
    private let session: URLSession = {
        let cache = URLCache(
            memoryCapacity: 16 << 20,
            diskCapacity: 150 << 20,
            directory: URL.cachesDirectory.appending(path: "Thumbnails")
        )
        let config = PrivateHTTP.configuration(cache: cache)
        config.requestCachePolicy = .returnCacheDataElseLoad
        return URLSession(configuration: config)
    }()

    private static func key(_ url: URL, _ maxPixelSize: Int) -> NSString {
        "\(maxPixelSize) \(url.absoluteString)" as NSString
    }

    func cached(_ url: URL, maxPixelSize: Int) -> UIImage? {
        memory.object(forKey: Self.key(url, maxPixelSize))
    }

    func load(_ url: URL, maxPixelSize: Int) async -> UIImage? {
        if let hit = cached(url, maxPixelSize: maxPixelSize) { return hit }
        guard !failed.contains(url) else { return nil }
        let k = Self.key(url, maxPixelSize)
        if let running = loading[k] { return await running.value }
        let session = self.session
        let task = Task { () -> UIImage? in
            await self.fetch(url, maxPixelSize: maxPixelSize, session: session)
        }
        loading[k] = task
        defer { loading[k] = nil }
        return await task.value
    }

    private func fetch(_ url: URL, maxPixelSize: Int, session: URLSession) async -> UIImage? {
        let cg: CGImage?
        do {
            cg = try await Self.fetchAndDecode(url, maxPixelSize: maxPixelSize, session: session)
        } catch {
            if !Task.isCancelled, (error as? URLError)?.code == .timedOut {
                failed.insert(url)
            }
            return nil
        }
        guard let cg else {
            failed.insert(url)
            return nil
        }
        let image = UIImage(cgImage: cg)
        memory.setObject(image, forKey: Self.key(url, maxPixelSize))
        return image
    }

    @concurrent private static func fetchAndDecode(_ url: URL, maxPixelSize: Int, session: URLSession) async throws -> CGImage? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// Never shows YouTube's uploader-designed thumbnail. Order: DeArrow -> mid-video frame (`mq2.jpg`) -> channel avatar -> neutral placeholder.
struct ThumbnailView: View {
    let videoId: String
    var url: URL?
    var channelId: String?
    var maxPixelSize = 480
    var cornerRadius: CGFloat = 8

    @State private var image: UIImage?
    @State private var avatar: UIImage?
    @State private var loadedVideoId: String?

    var body: some View {
        let avatarURL = channelId.flatMap { ChannelAvatars.shared.urls[$0] }
        Rectangle()
            .fill(Color(.secondarySystemFill))
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else if let avatar {
                    GeometryReader { g in
                        Image(uiImage: avatar)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: g.size.width, height: g.size.height)
                            .blur(radius: max(6, g.size.height / 6))
                            .overlay(.black.opacity(0.3))
                        Image(uiImage: avatar)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: g.size.height * 0.58, height: g.size.height * 0.58)
                            .clipShape(.circle)
                            .position(x: g.size.width / 2, y: g.size.height / 2)
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: cornerRadius))
            .task(id: "\(videoId) \(url?.absoluteString ?? "") \(avatarURL?.absoluteString ?? "")") {
                if loadedVideoId != videoId {
                    image = nil
                    avatar = nil
                    loadedVideoId = videoId
                }
                let candidates = [url, Self.midFrameURL(videoId)].compactMap { $0 }
                for candidate in candidates {
                    if let hit = ThumbnailLoader.shared.cached(candidate, maxPixelSize: maxPixelSize) {
                        image = hit
                        return
                    }
                    let loaded = await ThumbnailLoader.shared.load(candidate, maxPixelSize: maxPixelSize)
                    guard !Task.isCancelled else { return }
                    if let loaded {
                        image = loaded
                        return
                    }
                }
                image = nil
                guard let avatarURL else { avatar = nil; return }
                if let hit = ThumbnailLoader.shared.cached(avatarURL, maxPixelSize: 256) {
                    avatar = hit
                    return
                }
                let loadedAvatar = await ThumbnailLoader.shared.load(avatarURL, maxPixelSize: 256)
                guard !Task.isCancelled else { return }
                avatar = loadedAvatar
            }
    }

    static func midFrameURL(_ videoId: String) -> URL? {
        VideoID.isValid(videoId) ? URL(string: "https://i.ytimg.com/vi/\(videoId)/mq2.jpg") : nil
    }
}

struct ChannelAvatarView: View {
    let url: URL?
    var name: String = ""
    var size: CGFloat = 40

    @State private var image: UIImage?

    var body: some View {
        Circle()
            .fill(Color(.secondarySystemFill))
            .frame(width: size, height: size)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Text(initial)
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(.circle)
            .task(id: url?.absoluteString ?? "") {
                guard let url else { image = nil; return }
                let px = Int(size * 3)
                if let hit = ThumbnailLoader.shared.cached(url, maxPixelSize: px) {
                    image = hit
                    return
                }
                let loaded = await ThumbnailLoader.shared.load(url, maxPixelSize: px)
                guard !Task.isCancelled else { return }
                image = loaded
            }
    }

    private var initial: String {
        name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? ""
    }
}
