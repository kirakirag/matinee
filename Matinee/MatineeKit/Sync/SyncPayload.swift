import Foundation

/// Record categories replicated between paired devices.
public enum SyncKind: String, Codable, Sendable, CaseIterable, Comparable {
    case history
    case channel
    case dismissal
    case playlist

    public static func < (lhs: SyncKind, rhs: SyncKind) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct SyncTombstone: Codable, Sendable, Equatable, Hashable {
    public let kind: SyncKind
    public let itemId: String
    public let deletedAt: Double

    public init(kind: SyncKind, itemId: String, deletedAt: Double) {
        self.kind = kind
        self.itemId = itemId
        self.deletedAt = deletedAt
    }
}

public struct SyncChannel: Codable, Sendable, Equatable {
    public let id: String
    public var name: String
    public var thumbnailURL: String?
    public var subscribedAt: Double

    public init(id: String, name: String, thumbnailURL: String?, subscribedAt: Double) {
        self.id = id
        self.name = name
        self.thumbnailURL = thumbnailURL
        self.subscribedAt = subscribedAt
    }
}

public struct SyncHistoryEntry: Codable, Sendable, Equatable {
    public let videoId: String
    public var title: String
    public var channelId: String?
    public var channelName: String
    public var lengthSeconds: Int?
    public var publishedAt: Double?
    public var watchedAt: Double
    public var positionSeconds: Double
    /// Undo is a new edit, but the video belongs at its original place in History. Absent in older snapshots.
    public var restoredAt: Double?

    var changedAt: Double { restoredAt ?? watchedAt }

    public init(videoId: String, title: String, channelId: String?, channelName: String,
                lengthSeconds: Int?, publishedAt: Double?, watchedAt: Double, positionSeconds: Double,
                restoredAt: Double? = nil) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.lengthSeconds = lengthSeconds
        self.publishedAt = publishedAt
        self.watchedAt = watchedAt
        self.positionSeconds = positionSeconds
        self.restoredAt = restoredAt
    }
}

public struct SyncDismissal: Codable, Sendable, Equatable {
    public let videoId: String
    public var title: String
    public var channelId: String?
    public var hidesChannel: Bool
    public var at: Double

    public init(videoId: String, title: String, channelId: String?, hidesChannel: Bool, at: Double) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.hidesChannel = hidesChannel
        self.at = at
    }
}

public struct SyncPlaylist: Codable, Sendable, Equatable {
    public let id: String
    public var title: String
    public var channelName: String?
    public var videoCount: Int?
    public var openedAt: Double

    public init(id: String, title: String, channelName: String?, videoCount: Int?, openedAt: Double) {
        self.id = id
        self.title = title
        self.channelName = channelName
        self.videoCount = videoCount
        self.openedAt = openedAt
    }
}

/// Complete portable sync state: used both over TLS-PSK and in exported `.matinee` files.
public struct SyncSnapshot: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public static let fileExtension = "matinee"
    public static let uti = "local.kirakirag.matinee.sync"
    public static let maxFileBytes = 16 * 1024 * 1024
    public static let maxItemsPerSection = 100_000

    public let version: Int
    public let exportedAt: Double
    public let sourceDeviceName: String?
    public let history: [SyncHistoryEntry]
    public let channels: [SyncChannel]
    public let dismissals: [SyncDismissal]
    public let playlists: [SyncPlaylist]
    public let tombstones: [SyncTombstone]

    public init(
        version: Int = Self.currentVersion,
        exportedAt: Double = Date.now.timeIntervalSince1970,
        sourceDeviceName: String? = nil,
        history: [SyncHistoryEntry] = [],
        channels: [SyncChannel] = [],
        dismissals: [SyncDismissal] = [],
        playlists: [SyncPlaylist] = [],
        tombstones: [SyncTombstone] = []
    ) {
        self.version = version
        self.exportedAt = exportedAt
        self.sourceDeviceName = sourceDeviceName
        self.history = history
        self.channels = channels
        self.dismissals = dismissals
        self.playlists = playlists
        self.tombstones = tombstones
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SyncSnapshot {
        guard data.count <= maxFileBytes else {
            throw SyncFormatError.fileTooLarge(maxBytes: maxFileBytes)
        }
        guard !data.isEmpty else {
            throw SyncFormatError.invalidFile
        }
        let snapshot: SyncSnapshot
        do {
            snapshot = try JSONDecoder().decode(SyncSnapshot.self, from: data)
        } catch {
            throw SyncFormatError.invalidFile
        }
        try snapshot.validate()
        return snapshot
    }

    /// Reads a sync file with a strict size limit *before* parsing JSON, and validates every field.
    public static func loadValidated(from url: URL) throws -> SyncSnapshot {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw SyncFormatError.invalidFile
        }
        if let size = values.fileSize {
            guard size > 0 else { throw SyncFormatError.invalidFile }
            guard size <= maxFileBytes else { throw SyncFormatError.fileTooLarge(maxBytes: maxFileBytes) }
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        guard !data.isEmpty else { throw SyncFormatError.invalidFile }
        guard data.count <= maxFileBytes else { throw SyncFormatError.fileTooLarge(maxBytes: maxFileBytes) }
        return try decode(data)
    }

    public func validate() throws {
        guard version == Self.currentVersion else { throw SyncFormatError.unsupportedVersion(version) }
        guard exportedAt.isFinite else { throw SyncFormatError.invalidFile }
        if let name = sourceDeviceName, name.count > 200 { throw SyncFormatError.invalidFile }
        guard history.count <= Self.maxItemsPerSection,
              channels.count <= Self.maxItemsPerSection,
              dismissals.count <= Self.maxItemsPerSection,
              playlists.count <= Self.maxItemsPerSection,
              tombstones.count <= Self.maxItemsPerSection * 4 else {
            throw SyncFormatError.fileTooLarge(maxBytes: Self.maxFileBytes)
        }
        for h in history {
            guard Self.validID(h.videoId), Self.validAuthor(h.channelId),
                  h.title.count <= 1000, h.channelName.count <= 500,
                  h.watchedAt.isFinite, h.changedAt.isFinite, h.changedAt >= h.watchedAt,
                  h.positionSeconds >= 0, h.positionSeconds < Double(Int.max),
                  h.lengthSeconds.map({ $0 >= 0 }) ?? true,
                  h.publishedAt.map(\.isFinite) ?? true else {
                throw SyncFormatError.invalidFile
            }
        }
        for c in channels {
            guard Self.validID(c.id),
                  c.name.count <= 500,
                  c.thumbnailURL.map({ $0.count <= 2000 }) ?? true,
                  c.subscribedAt.isFinite else {
                throw SyncFormatError.invalidFile
            }
        }
        for d in dismissals {
            guard Self.validID(d.videoId), Self.validAuthor(d.channelId),
                  d.title.count <= 1000, d.at.isFinite else {
                throw SyncFormatError.invalidFile
            }
        }
        for p in playlists {
            guard Self.validID(p.id, maxLength: 128),
                  p.channelName.map({ $0.count <= 500 }) ?? true,
                  p.videoCount.map({ $0 >= 0 }) ?? true,
                  p.title.count <= 1000, p.openedAt.isFinite else {
                throw SyncFormatError.invalidFile
            }
        }
        for t in tombstones {
            guard Self.validID(t.itemId, maxLength: 128), t.deletedAt.isFinite else {
                throw SyncFormatError.invalidFile
            }
        }
    }

    private static func validID(_ value: String, maxLength: Int = 64) -> Bool {
        IDChars.matches(value, length: 1...maxLength)
    }

    /// Old FreeTube imports sometimes stored an empty author ID or a handle in watch metadata.
    private static func validAuthor(_ id: String?) -> Bool {
        guard let id, !id.isEmpty else { return true }
        return validID(id) || ChannelHandle.isValid(id)
    }
}

/// Summary shown to the user before merging an incoming sync file (AirDrop, Finder, Files, or Import).
public struct SyncImportPreview: Sendable, Equatable, Identifiable {
    public let id = UUID()
    public let sourceDeviceName: String?
    public let exportedAt: Date
    public let snapshot: SyncSnapshot
    public let changes: SyncChangeSummary

    public init(sourceDeviceName: String?, exportedAt: Date, snapshot: SyncSnapshot, changes: SyncChangeSummary) {
        self.sourceDeviceName = sourceDeviceName
        self.exportedAt = exportedAt
        self.snapshot = snapshot
        self.changes = changes
    }

    /// Preview only. Confirmation must merge the original input with the latest local state.
    public static func load(from url: URL, store: Store) throws -> Self {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let incoming = try SyncSnapshot.loadValidated(from: url)
        let local = try store.syncSnapshot()
        let merged = SyncMerge.merge(local, incoming)
        return Self(sourceDeviceName: incoming.sourceDeviceName,
                    exportedAt: Date(timeIntervalSince1970: incoming.exportedAt),
                    snapshot: incoming, changes: SyncDelta(from: local, to: merged).summary)
    }

    public var confirmationMessage: String {
        let from = sourceDeviceName.flatMap { $0.isEmpty ? nil : $0 }.map { "From \($0). " } ?? ""
        if changes.isEmpty {
            return from + "Nothing new to merge."
        }
        let summary = from + "Will merge " + changes.details + "."
        guard changes.removals > 0 else { return summary }
        let items = changes.removals == 1 ? "1 item" : "\(changes.removals) items"
        return summary + " This will remove \(items) from this device."
    }
}

public enum SyncFormatError: LocalizedError, Equatable {
    case unsupportedVersion(Int)
    case fileTooLarge(maxBytes: Int)
    case invalidFile

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let v):
            "This sync file uses format version \(v), which this app doesn't support."
        case .fileTooLarge(let maxBytes):
            "This sync file is larger than \(maxBytes / (1 << 20)) MB and can't be imported."
        case .invalidFile:
            "That isn't a valid Matinee sync file."
        }
    }
}

/// Counts how many records changed during a merge (excluding `exportedAt`).
public struct SyncChangeSummary: Sendable, Equatable {
    public let history: Int
    public let channels: Int
    public let dismissals: Int
    public let playlists: Int
    public let tombstones: Int
    /// The subset of changed records actually removed from this device.
    public let removals: Int

    public init(history: Int = 0, channels: Int = 0, dismissals: Int = 0, playlists: Int = 0, tombstones: Int = 0,
                removals: Int = 0) {
        self.history = history
        self.channels = channels
        self.dismissals = dismissals
        self.playlists = playlists
        self.tombstones = tombstones
        self.removals = removals
    }

    public var total: Int { history + channels + dismissals + playlists }
    public var isEmpty: Bool { history == 0 && channels == 0 && dismissals == 0 && playlists == 0 && tombstones == 0 }

    fileprivate var details: String {
        var parts: [String] = []
        if history > 0 { parts.append("\(history) history \(history == 1 ? "entry" : "entries")") }
        if channels > 0 { parts.append("\(channels) \(channels == 1 ? "channel" : "channels")") }
        if dismissals > 0 { parts.append("\(dismissals) \(dismissals == 1 ? "dismissal" : "dismissals")") }
        if playlists > 0 { parts.append("\(playlists) \(playlists == 1 ? "playlist" : "playlists")") }
        if parts.isEmpty && tombstones > 0 {
            parts.append("\(tombstones) deletion \(tombstones == 1 ? "record" : "records")")
        }
        return parts.joined(separator: ", ")
    }

    public var plainDescription: String {
        isEmpty ? "Already up to date." : "Merged \(details)."
    }
}

/// Length-prefixed JSON messages sent over an authenticated TLS-PSK connection.
public enum SyncMessage: Codable, Sendable, Equatable {
    case pairRequest(deviceId: String, deviceName: String, publicKey: Data)
    case pairAccepted(deviceId: String, deviceName: String, publicKey: Data, syncPort: UInt16?)
    case sync(deviceId: String, deviceName: String, snapshot: SyncSnapshot)
    case syncResult(deviceId: String, deviceName: String, snapshot: SyncSnapshot)
    case error(message: String)

    public static let maxFrameBytes = 32 * 1024 * 1024

    public func encodeFrame() throws -> Data {
        let payload = try JSONEncoder().encode(self)
        guard payload.count <= Self.maxFrameBytes else {
            throw SyncFormatError.fileTooLarge(maxBytes: Self.maxFrameBytes)
        }
        var length = UInt32(payload.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(payload)
        return frame
    }

    public static func decodePayload(_ data: Data) throws -> SyncMessage {
        guard data.count <= maxFrameBytes else { throw SyncFormatError.fileTooLarge(maxBytes: maxFrameBytes) }
        let message = try JSONDecoder().decode(SyncMessage.self, from: data)
        switch message {
        case .sync(_, _, let snapshot), .syncResult(_, _, let snapshot):
            try snapshot.validate()
        default: break
        }
        return message
    }
}
