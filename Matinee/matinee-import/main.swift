import Foundation
import MatineeKit

// One-time import of FreeTube's subscriptions and watch history into Matinee's database, or, with --export, a
// .matinee sync file made from a copy of Matinee's database, for another device to import (AirDrop it there).

let args = CommandLine.arguments

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let exporting = args.dropFirst().first == "--export"
guard args.count == (exporting ? 4 : 3) else {
    fail("usage: matinee-import <copied FreeTube dir> <db path>\n       matinee-import --export <copied Matinee db> <out.matinee>", code: 2)
}

if exporting {
    let database = URL(filePath: args[2]).standardizedFileURL.resolvingSymlinksInPath()
    guard !database.path.contains("/Library/Containers/") else {
        fail("refusing to open Matinee's live database; copy it first (sqlite3 <db> \".backup <copy>\")", code: 2)
    }
    do {
        let raw = try Store.exportSync(from: database, to: URL(filePath: args[3]),
                                       deviceName: Host.current().localizedName ?? "Mac")
        print("exported: history=\(raw.history.count) channels=\(raw.channels.count) dismissals=\(raw.dismissals.count) playlists=\(raw.playlists.count)")
    } catch {
        fail("export failed: \(error.localizedDescription)", code: 1)
    }
    exit(0)
}

let source = URL(filePath: args[1]).standardizedFileURL.resolvingSymlinksInPath()
let profilesURL = source.appending(path: "profiles.db").resolvingSymlinksInPath()
let historyURL = source.appending(path: "history.db").resolvingSymlinksInPath()
guard ![profilesURL, historyURL].contains(where: { $0.path.contains("/Library/Application Support/FreeTube/") }) else {
    fail("refusing to read FreeTube's live folder; copy it first", code: 2)
}

do {
    let profiles = try Data(contentsOf: profilesURL)
    let history = try Data(contentsOf: historyURL)
    let store = try Store(path: URL(filePath: args[2]))
    let report = try FreeTubeImport.run(profiles: profiles, history: history, into: store)
    let counts = try store.counts()
    print("report: channels=\(report.channels) history=\(report.history) skippedHistory=\(report.skippedHistory) badLines=\(report.badLines)")
    print("store:  channels=\(counts.channels) history=\(counts.history)")
} catch {
    fail("import failed: \(error)", code: 1)
}
