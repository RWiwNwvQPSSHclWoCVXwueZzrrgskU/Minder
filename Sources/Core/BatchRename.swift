import Foundation

enum RenameRule {
    case replace(find: String, with: String, matchCase: Bool)
    case add(before: String, after: String)
    case number(name: String, start: Int, digits: Int)

    /// Changes the name and leaves the extension alone.
    func apply(_ name: String, isDirectory: Bool, position: Int) -> String {
        let (stem, ext) = Naming.split(name, isDirectory: isDirectory)
        switch self {
        case .replace(let find, let with, let matchCase):
            guard !find.isEmpty else { return name }
            return stem.replacingOccurrences(of: find, with: with, options: matchCase ? [] : .caseInsensitive) + ext
        case .add(let before, let after): return before + stem + after + ext
        case .number(let base, let start, let digits):
            let n = String(start + position)
            let padded = String(repeating: "0", count: max(0, digits - n.count)) + n
            return (base.isEmpty ? padded : base + " " + padded) + ext
        }
    }
}

struct RenameRow: Equatable {
    let path: String
    let newName: String
    let problem: String?
    var oldName: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
    var changes: Bool { Array(newName.utf8) != Array(oldName.utf8) }
}

struct RenameStep: Equatable { let from: String, to: String }

enum BatchRename {
    /// Works out every new name and what's wrong with it. `siblings` lists a folder's current names.
    static func preview(_ items: [(path: String, isDirectory: Bool)], _ rule: RenameRule, siblings: (String) -> [String]) -> [RenameRow] {
        let names = items.enumerated().map { i, item in rule.apply((item.path as NSString).lastPathComponent, isDirectory: item.isDirectory, position: i) }
        func key(_ folder: String, _ name: String) -> String { folder + "/" + name.precomposedStringWithCanonicalMapping.lowercased() }
        let moving = Set(items.map { $0.path })
        var taken: [String: Int] = [:], listed = Set<String>()
        for item in items {
            let folder = (item.path as NSString).deletingLastPathComponent
            guard listed.insert(folder).inserted else { continue }
            for s in siblings(folder) where !moving.contains(Disk.join(folder, s)) { taken[key(folder, s), default: 0] += 1 }
        }
        for (i, item) in items.enumerated() { taken[key((item.path as NSString).deletingLastPathComponent, names[i]), default: 0] += 1 }
        return items.indices.map { i in
            let folder = (items[i].path as NSString).deletingLastPathComponent
            var problem = Naming.problem(with: names[i])
            if problem == nil && names[i].contains("/") { problem = "That name contains an invalid character." }
            if problem == nil && names[i].hasPrefix(".") && !(items[i].path as NSString).lastPathComponent.hasPrefix(".") { problem = "Starting with a dot would hide it." }
            if problem == nil && taken[key(folder, names[i])]! > 1 { problem = "Another item would have the same name." }
            return RenameRow(path: items[i].path, newName: names[i], problem: problem)
        }
    }

    /// The order to rename in, so that no step lands on a name still in use. Only a true
    /// swap (A to B while B goes to A) needs a temporary name.
    static func steps(_ rows: [RenameRow]) -> [RenameStep] {
        var out: [RenameStep] = []
        func key(_ p: String) -> String { p.precomposedStringWithCanonicalMapping.lowercased() }
        let folders = Dictionary(grouping: rows.filter(\.changes), by: \.folder)
        // Deepest first, so a renamed folder doesn't move things that are still to come.
        for folder in folders.keys.sorted(by: { ($0.components(separatedBy: "/").count, $1) > ($1.components(separatedBy: "/").count, $0) }) {
            var waiting = folders[folder]!.map { RenameStep(from: $0.path, to: Disk.join(folder, $0.newName)) }
            while !waiting.isEmpty {
                let inUse = Dictionary(waiting.map { (key($0.from), $0.from) }, uniquingKeysWith: { a, _ in a })
                let ready = waiting.filter { inUse[key($0.to)] == nil || key($0.to) == key($0.from) }
                if ready.isEmpty {
                    let first = waiting.removeFirst()
                    let spare = Disk.join(folder, ".mfinder-\(UUID().uuidString.prefix(8))")
                    out.append(RenameStep(from: first.from, to: spare))
                    waiting.append(RenameStep(from: spare, to: first.to))
                } else {
                    out += ready
                    waiting.removeAll { ready.contains($0) }
                }
            }
        }
        return out
    }

    /// All or nothing: if a step fails, the ones already done are put back.
    static func run(_ steps: [RenameStep], move: (String, String) throws -> Void) throws {
        var done: [RenameStep] = []
        do {
            for s in steps { try move(s.from, s.to); done.append(s) }
        } catch {
            var stuck = 0
            for s in done.reversed() { do { try move(s.to, s.from) } catch { stuck += 1 } }
            throw Transfer.Refused(errorDescription: error.localizedDescription + (stuck == 0 ? " Nothing was renamed." : " \(stuck) of the renames couldn’t be put back."))
        }
    }
    static func undo(_ steps: [RenameStep]) -> [RenameStep] { steps.reversed().map { RenameStep(from: $0.to, to: $0.from) } }
}
