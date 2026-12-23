import Foundation

/// One item in a copy. If it replaces something, it is copied under a spare name
/// first and only takes the real name once the whole copy has been checked.
struct CopyItem: Codable, Equatable {
    let source: String
    let finalName: String
    let workingName: String
    var replaces: Bool { finalName != workingName }
}

/// Everything needed to carry on with a copy after Mfinder has been closed.
struct CopyRecord: Codable, Equatable {
    var number: Int
    var items: [CopyItem]
    let destination: String
    let isMove: Bool
    let saveChecksums: Bool
    var hadStarted: Bool
    let startedAt: Date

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
    static func save(_ records: [CopyRecord], to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: file, options: .atomic)
        } catch { NSLog("Mfinder could not save its unfinished copies: %@", "\(error)") }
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
    /// failure and says which items were completely done.
    static func apply(_ items: [CopyItem], in folder: URL, move: Bool,
                      exists: (URL) -> Bool, trash: (URL) throws -> URL) -> (landed: [LandedCopy], done: Int, error: Error?) {
        let fm = FileManager.default
        var landed: [LandedCopy] = []
        for (i, item) in items.enumerated() {
            let source = URL(fileURLWithPath: item.source)
            let final = folder.appendingPathComponent(item.finalName)
            var old: URL?
            do {
                if item.replaces {
                    if exists(final) { old = try trash(final) }
                    do { try fm.moveItem(at: folder.appendingPathComponent(item.workingName), to: final) } catch {
                        if let old, !exists(final) { try? fm.moveItem(at: old, to: final) }
                        throw error
                    }
                }
            } catch { return (landed, i, error) }
            // From here the copy is in place, so it counts even if the original can't be binned.
            do {
                let original = move ? try trash(source) : nil
                landed.append(LandedCopy(source: source, result: final, replacedInBin: old, originalInBin: original))
            } catch {
                landed.append(LandedCopy(source: source, result: final, replacedInBin: old, originalInBin: nil))
                return (landed, i + 1, error)
            }
        }
        return (landed, items.count, nil)
    }
}
