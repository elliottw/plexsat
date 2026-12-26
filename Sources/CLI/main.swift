import Foundation
import Core

// A thin harness used to prove the core against a real server before any UI
// exists. Reads only; nothing here writes state.

func env(_ key: String) -> String? {
    ProcessInfo.processInfo.environment[key].flatMap { $0.isEmpty ? nil : $0 }
}

// `reconcile` runs the real bridge from the app's own config and Keychain
// entries. Everything else falls through to the read-only probe below, which
// is driven by environment variables and needs no configuration.
if CommandLine.arguments.contains("reconcile") {
    let status = await ReconcileCommand.run(dry: CommandLine.arguments.contains("--dry"))
    exit(status)
}

if CommandLine.arguments.contains("copy-library") {
    exit(await MirrorCommand.run(dry: CommandLine.arguments.contains("--dry")))
}

if CommandLine.arguments.contains("files") {
    exit(await FilesCommand.run(arguments: CommandLine.arguments))
}

if CommandLine.arguments.contains("volume") {
    let config = ConfigStore.load()
    print("\(config.localRoot): \(VolumeProbe.check(path: config.localRoot, pinned: config.localVolume).describing)")
    exit(0)
}

guard let base = env("PLEXSAT_URL"), let token = env("PLEXSAT_TOKEN"),
      let baseURL = URL(string: base) else {
    FileHandle.standardError.write(Data("set PLEXSAT_URL and PLEXSAT_TOKEN\n".utf8))
    exit(2)
}

let excluded = Set((env("PLEXSAT_EXCLUDE") ?? "").split(separator: ",").map(String.init))
let client = PlexClient(baseURL: baseURL, token: token)

do {
    let sections = try await client.sections()
    print("sections:")
    for s in sections {
        let skip = excluded.contains(s.title) ? "  [excluded]" : ""
        print("  \(s.key)  \(s.kind.rawValue)  \(s.title)\(skip)")
    }

    let deck = try await client.onDeck()
    print("\nin progress: \(deck.count)")
    for item in deck.prefix(6) {
        let pct: String
        if let o = item.state.viewOffset, let d = item.duration, d > 0 {
            pct = String(format: "%.1f%%", Double(o) / Double(d) * 100)
        } else {
            pct = "-"
        }
        print("  \(item.ratingKey)  \(pct.padding(toLength: 7, withPad: " ", startingAt: 0))  \(item.title)")
    }

    var totals = (items: 0, withGuid: 0, withFile: 0, watched: 0, inProgress: 0)
    for s in sections where !excluded.contains(s.title) && s.kind != .artist {
        let items = try await client.items(inSection: s)
        totals.items += items.count
        totals.withGuid += items.filter { $0.guid != nil }.count
        totals.withFile += items.filter { !$0.files.isEmpty }.count
        totals.watched += items.filter { $0.state.viewCount > 0 }.count
        totals.inProgress += items.filter { $0.state.viewOffset != nil }.count
        print("\nsection '\(s.title)': \(items.count) items")
        if let sample = items.first(where: { $0.state.viewOffset != nil }) ?? items.first {
            print("  sample: \(sample.title)")
            print("    guid:  \(sample.guid ?? "(none)")")
            print("    file:  \(sample.files.first ?? "(none)")")
            print("    state: views=\(sample.state.viewCount) offset=\(sample.state.viewOffset.map(String.init) ?? "-")")
        }
    }
    print("\ntotals: \(totals.items) items, \(totals.withGuid) with guid, \(totals.withFile) with a file, \(totals.watched) watched, \(totals.inProgress) in progress")
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(1)
}
