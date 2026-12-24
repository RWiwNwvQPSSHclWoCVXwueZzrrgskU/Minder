import Foundation

/// One item in a copy. If it replaces something, it is copied under a spare name
/// first and only takes the real name once the whole copy has been checked.
struct CopyItem: Codable, Equatable {
    let source: String
    let finalName: String
    let workingName: String
    var replaces: Bool { finalName != workingName }
}

/// Everything needed to carry on with a copy after Minder has been closed.
struct CopyRecord: Codable, Equatable {
    var number: Int
    var items: [CopyItem]
    let destination: String
    let isMove: Bool
    let saveChecksums: Bool
    var hadStarted: Bool
    let startedAt: Date
    var runs: [UUID]? = nil
    var volumes: [String: String]? = nil
    // Persist before the first replacement or move. A crash here requires inspection.
    var finalizing: Bool? = nil

    var changesOriginals: Bool { isMove || items.contains(where: \.replaces) }
    /// Nothing goes to the Bin until the drive says the new copy is safely stored.
    func mustKeepOriginals(hasWriteWarning: Bool) -> Bool { changesOriginals && hasWriteWarning }
    /// Called when the last step ends. It can be continued only if what it left behind is certain.
    mutating func finishCheckpoint(settled: Bool) { if settled { finalizing = nil } }

    var canReplay: Bool { finalizing != true && safePlan }
    var safePlan: Bool {
        guard destination.hasPrefix("/"), !destination.utf8.contains(0), !items.isEmpty else { return false }
        var targets = Set<String>(), sources = Set<String>()
        for item in items {
            guard item.source.hasPrefix("/"), !item.source.utf8.contains(0), sources.insert(item.source).inserted else { return false }
            for path in Set([item.workingName, item.finalName]) {
                let parts = path.split(separator: "/", omittingEmptySubsequences: false)
                guard !path.utf8.contains(0), !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                      targets.insert(path.lowercased()).inserted else { return false }
            }
        }
        return true
    }

    static func items(for steps: [TransferStep], exists: (URL) -> Bool) -> [CopyItem] {
        var claimed = Set(steps.map { $0.destination.lastPathComponent.lowercased() })
        return steps.map { step in
            let name = step.destination.lastPathComponent
            var working = name
            if step.replaces {
                let folder = step.destination.deletingLastPathComponent()
                working = Naming.numbered(name, isDirectory: false) {
                    claimed.contains($0.lowercased()) || exists(folder.appendingPathComponent($0))
                }
                claimed.insert(working.lowercased())
            }
            return CopyItem(source: step.source.path, finalName: name, workingName: working)
        }
    }

    static func load(_ file: URL) -> [CopyRecord] {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([CopyRecord].self, from: $0) } ?? []
    }
    @discardableResult static func save(_ records: [CopyRecord], to file: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: file, options: .atomic)
            return true
        } catch { NSLog("Minder could not save its unfinished copies: %@", "\(error)"); return false }
    }
}

struct LandedCopy {
    let source: URL
    let result: URL
    let replacedInBin: URL?
    let originalInBin: URL?
}

enum CopyFinish {
    /// Runs only after every item has been copied and checked. Gives replacements their
    /// real names, and for a move puts the originals in the Bin. Stops at the first
    /// failure and says which items were completely done. `settled` is false if an item that
    /// failed could not be put back as it was, so someone has to look before it's tried again.
    static func apply(_ items: [CopyItem], in folder: URL, move: Bool,
                      exists: (URL) -> Bool, trash: (URL) throws -> URL) -> (landed: [LandedCopy], done: Int, error: Error?, settled: Bool) {
        let fm = FileManager.default
        var landed: [LandedCopy] = []
        for (i, item) in items.enumerated() {
            let source = URL(fileURLWithPath: item.source)
            let final = folder.appendingPathComponent(item.finalName)
            var old: URL?, settled = true
            do {
                let staged = folder.appendingPathComponent(item.workingName)
                guard exists(staged), !move || exists(source) else { throw CocoaError(.fileNoSuchFile) }
                if item.replaces {
                    if exists(final) { old = try trash(final) }
                    do { try fm.moveItem(at: folder.appendingPathComponent(item.workingName), to: final) } catch {
                        if let old {        // put the older version back
                            settled = !exists(final) && (try? fm.moveItem(at: old, to: final)) != nil
                        }
                        throw error
                    }
                }
            } catch { return (landed, i, error, settled) }
            // A missing destination is still unfinished. Never register its path for Undo.
            guard exists(final) else {
                return (landed, i, CocoaError(.fileNoSuchFile), false)
            }
            // The copy is present even if putting the source in the Bin fails.
            do {
                let original = move ? try trash(source) : nil
                landed.append(LandedCopy(source: source, result: final, replacedInBin: old, originalInBin: original))
            } catch {
                landed.append(LandedCopy(source: source, result: final, replacedInBin: old, originalInBin: nil))
                return (landed, i + 1, error, settled)
            }
        }
        return (landed, items.count, nil, true)
    }
}
