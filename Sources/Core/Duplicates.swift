import Foundation

struct DuplicateFile { let path: String; let modified: Double }
struct DuplicateGroup {
    let size: Int64
    var files: [DuplicateFile]
    var spare: Int64 { size * Int64(max(0, files.count - 1)) }
}
struct DuplicateResult {
    var groups: [DuplicateGroup] = []
    var scanned = 0
    var cloudOnly = 0
    var unreadable: [String] = []
    var cancelled = false
}

/// Finds files with identical contents, whatever they're called. Only reads.
struct DuplicateFinder {
    var minimum: Int64 = 1
    var isPackage: (String) -> Bool = { _ in false }
    /// A fingerprint of the file's first 64 KB, or of all of it. Nil if it can't be read.
    var digest: (_ path: String, _ quick: Bool) -> String?
    var progress: (String) -> Void = { _ in }
    var cancelled: () -> Bool = { false }

    func run(_ roots: [String]) -> DuplicateResult {
        var r = DuplicateResult(), seen = Set<String>(), bySize: [Int64: [DuplicateFile]] = [:]
        for root in roots { collect(root, &r, &seen, &bySize) }
        var groups = bySize.filter { $0.value.count > 1 }.map { DuplicateGroup(size: $0.key, files: $0.value) }
        groups = refine(groups, quick: true, &r)
        groups = refine(groups, quick: false, &r)
        r.cancelled = cancelled()
        r.groups = r.cancelled ? [] : groups.sorted { $0.spare != $1.spare ? $0.spare > $1.spare : $0.files[0].path < $1.files[0].path }
        return r
    }

    private func collect(_ path: String, _ r: inout DuplicateResult, _ seen: inout Set<String>, _ out: inout [Int64: [DuplicateFile]]) {
        if cancelled() { return }
        guard let i = DiskInfo(path) else { r.unreadable.append(path); return }
        switch i.kind {
        case .file:
            r.scanned += 1
            if r.scanned % 200 == 0 { progress("Looking through files: \(r.scanned)") }
            guard i.size >= max(1, minimum) else { return }
            if i.cloudOnly { r.cloudOnly += 1; return }
            // Two names for one file on disk aren't copies. This also covers overlapping folders.
            guard seen.insert(i.id).inserted else { return }
            out[i.size, default: []].append(DuplicateFile(path: path, modified: i.modified))
        case .folder where !isPackage(path):
            guard let names = Disk.names(path) else { r.unreadable.append(path); return }
            for n in names { collect(Disk.join(path, n), &r, &seen, &out) }
        default: break
        }
    }

    private func refine(_ groups: [DuplicateGroup], quick: Bool, _ r: inout DuplicateResult) -> [DuplicateGroup] {
        let total = groups.reduce(0) { $0 + $1.files.count }
        var done = 0, out: [DuplicateGroup] = []
        for g in groups {
            if !quick && g.size <= 65_536 { out.append(g); done += g.files.count; continue }   // already read in full
            var parts: [String: [DuplicateFile]] = [:]
            for f in g.files {
                if cancelled() { return [] }
                done += 1
                progress("\(quick ? "Narrowing down" : "Comparing contents"): \(done) of \(total)")
                if let d = digest(f.path, quick) { parts[d, default: []].append(f) } else if !cancelled() { r.unreadable.append(f.path) }
            }
            out += parts.values.filter { $0.count > 1 }.map { DuplicateGroup(size: g.size, files: $0.sorted { $0.path < $1.path }) }
        }
        return out
    }

    /// The last check before anything goes to the Bin: each file must match, byte for byte
    /// and right now, one that is staying.
    static func verified(_ groups: [DuplicateGroup], removing ticked: Set<String>, cancelled: () -> Bool = { false },
                         same: (String, String) -> Bool?) -> (remove: [String], refused: [String]) {
        var remove: [String] = [], refused: [String] = []
        for g in groups {
            let going = g.files.filter { ticked.contains($0.path) }
            let staying = g.files.filter { !ticked.contains($0.path) }
            for f in going {
                if !cancelled(), staying.contains(where: { same(f.path, $0.path) == true }) { remove.append(f.path) } else { refused.append(f.path) }
            }
        }
        return (remove, refused)
    }
}
