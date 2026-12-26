import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Remembers where things were before Minder moved them to the Bin, so they can be put back.
/// One line per item, added at the end of a small file. Safe to use from any thread.
final class BinLog: @unchecked Sendable {
    private struct Entry: Codable {
        let binned: String
        let original: String
        // To tell it apart from something else that later has the same name in the Bin.
        let inode: UInt64
        let modified: Double
    }
    private let file: URL
    private let lock = NSLock()
    private var entries: [String: Entry]?
    init(_ file: URL) { self.file = file }

    func record(original: URL, binned: URL) {
        guard let info = DiskInfo(binned.path) else { return }
        let entry = Entry(binned: binned.path, original: original.path, inode: info.inode, modified: info.modified)
        lock.lock(); defer { lock.unlock() }
        load()
        entries?[entry.binned] = entry
        // The line break comes first, so a line cut short by a crash can't spoil the next one.
        guard let line = try? JSONEncoder().encode(entry) else { return }
        let data = Data("\n".utf8) + line
        if let handle = try? FileHandle(forWritingTo: file) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .withoutOverwriting)
        }
    }

    /// Where this came from, or nil if Minder didn't put it in the Bin. Something inside
    /// a binned folder came from the same place inside the original.
    func original(of url: URL) -> URL? {
        lock.lock(); defer { lock.unlock() }
        load()
        var folder = url, inside: [String] = []
        while folder.path != "/" && !folder.path.isEmpty {
            if let e = entries?[folder.path] {
                guard Self.matches(e) else { return nil }
                return inside.reversed().reduce(URL(fileURLWithPath: e.original)) { $0.appendingPathComponent($1) }
            }
            inside.append(folder.lastPathComponent)
            folder.deleteLastPathComponent()
        }
        return nil
    }

    private static func matches(_ e: Entry) -> Bool {
        guard let info = DiskInfo(e.binned) else { return false }
        // Some drives give items a new number each time they're connected, so an unchanged date will do as well.
        return info.inode == e.inode || abs(info.modified - e.modified) < 0.001
    }

    /// Certain to have left the Bin. Not being allowed to look, or a drive that isn't connected, doesn't count.
    private static func isGone(_ path: String) -> Bool {
        let parts = path.split(separator: "/", maxSplits: 2).map(String.init)
        if parts.count > 1, parts[0] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/" + parts[1]) { return false }
        var s = stat()
        return lstat(path, &s) != 0 && errno == ENOENT
    }

    private func load() {
        guard entries == nil else { return }
        guard let data = try? Data(contentsOf: file) else { entries = [:]; return }
        let lines = data.split(separator: 0x0A)
        var all: [String: Entry] = [:]
        for line in lines { if let e = try? JSONDecoder().decode(Entry.self, from: Data(line)) { all[e.binned] = e } }
        all = all.filter { !Self.isGone($0.key) }
        entries = all
        // Forget what has gone, so the file doesn't grow for ever.
        if lines.count > all.count {
            let kept = all.values.compactMap { try? JSONEncoder().encode($0) }
            try? Data(kept.joined(separator: Data("\n".utf8))).write(to: file, options: .atomic)
        }
    }
}

enum PutBack {
    /// Works out where each item goes. Folders come before what belongs inside them.
    /// Returns nil if the user chose Stop. `ask` gets the original place when something is already there.
    static func plan(_ items: [(binned: URL, original: URL)], exists: (URL) -> Bool, isDirectory: (URL) -> Bool,
                     ask: (URL) -> ConflictChoice) -> [TransferStep]? {
        var steps: [TransferStep] = [], claimed = Set<String>()
        let sorted = items.sorted { $0.original.pathComponents.count < $1.original.pathComponents.count }
        for (binned, original) in sorted {
            func taken(_ url: URL) -> Bool { claimed.contains(url.path.lowercased()) || exists(url) }
            var target = original, replaces = false
            if taken(original) {
                let folder = original.deletingLastPathComponent()
                let another = claimed.contains(original.path.lowercased())     // two items from the same place
                switch another ? .keepBoth : ask(original) {
                case .stop: return nil
                case .skip: continue
                case .replace: replaces = true
                case .keepBoth:
                    target = folder.appendingPathComponent(Naming.numbered(original.lastPathComponent, isDirectory: isDirectory(binned)) {
                        taken(folder.appendingPathComponent($0))
                    })
                }
            }
            claimed.insert(target.path.lowercased())
            steps.append(TransferStep(source: binned, destination: target, replaces: replaces))
        }
        return steps
    }
}
