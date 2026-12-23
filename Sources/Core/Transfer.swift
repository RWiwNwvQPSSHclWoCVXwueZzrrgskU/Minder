import Foundation

/// One planned copy or move, worked out before anything on disk is touched.
struct TransferStep: Equatable {
    let source: URL
    let destination: URL
    let replaces: Bool
}
enum ConflictChoice { case keepBoth, replace, skip, stop }

enum Transfer {
    struct Refused: LocalizedError { let errorDescription: String? }

    /// Returns nil if the user chose Stop. `ask` gets the source, and whether Replace is safe to offer.
    static func plan(_ sources: [URL], into folder: URL, move: Bool,
                     exists: (URL) -> Bool, isDirectory: (URL) -> Bool,
                     ask: (URL, Bool) -> ConflictChoice) throws -> [TransferStep]? {
        var steps: [TransferStep] = []
        var claimed = Set<String>()
        func taken(_ name: String) -> Bool {
            claimed.contains(name.lowercased()) || exists(folder.appendingPathComponent(name))
        }
        for source in sources {
            let name = source.lastPathComponent
            let isDir = isDirectory(source)
            if isDir && Paths.isInside(folder, source) {
                throw Refused(errorDescription: "“\(Naming.toDisplay(name))” can’t be placed inside itself.")
            }
            var target = folder.appendingPathComponent(name)
            var replaces = false
            if Paths.same(source, target) {
                if move { continue }
                target = folder.appendingPathComponent(Naming.copyName(for: name, isDirectory: isDir, isTaken: taken))
            } else if taken(name) {
                // Never offer Replace if the source lives inside the thing being replaced,
                // or if another item in this same batch is about to use the name.
                let safe = !claimed.contains(name.lowercased()) && !Paths.isInside(source, target)
                switch ask(source, safe) {
                case .stop: return nil
                case .skip: continue
                case .replace where safe: replaces = true
                default: target = folder.appendingPathComponent(Naming.numbered(name, isDirectory: isDir, isTaken: taken))
                }
            }
            claimed.insert(target.lastPathComponent.lowercased())
            steps.append(TransferStep(source: source, destination: target, replaces: replaces))
        }
        return steps
    }
}
