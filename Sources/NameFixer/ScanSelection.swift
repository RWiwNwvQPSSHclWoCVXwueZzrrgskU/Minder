import Foundation

/// Mfinder addition. Checks the chosen items themselves as well as everything inside
/// them, since all of their names get copied. Only reads names.
func scanSelection(_ roots: [String], options: Options, progress: (Int) -> Void = { _ in },
                   cancelled: () -> Bool = { false }) -> ScanResult {
    var total = ScanResult()
    for root in roots {
        if cancelled() { break }
        let url = URL(fileURLWithPath: root)
        let parent = url.deletingLastPathComponent().path
        let isFolder = kindOnDisk(root) == .folder
        // A drive's own name isn't a file name, so it is left alone.
        if parent != "/Volumes", parent != "/", root != "/" {
            let siblings = listFolder(parent) ?? []
            // Use the name exactly as stored: accents can be written in two ways.
            let name = siblings.first { $0.name == url.lastPathComponent }?.name ?? url.lastPathComponent
            if isFolder { total.folders += 1 } else { total.files += 1 }
            let excess = options.excess(name, isFolder: isFolder)
            if !isFolder { total.longest = max(total.longest, options.length(name)) }
            var issues = Rules.issues(name, windows: options.windows)
            var suggestion = Rules.propose(name, isFolder: isFolder)
            if excess > 0 {
                issues.append(.path)
                suggestion.note = "The path would be \(excess) characters over the limit."
                let still = options.excess(suggestion.name, isFolder: isFolder)
                if still > 0, let shorter = Rules.shorten(suggestion.name, isFolder: isFolder, by: still + 5) { suggestion.name = shorter }
            }
            if !issues.isEmpty {
                let same = Array(suggestion.name.utf8) == Array(name.utf8)
                let proposed = same ? name : Rules.numbered(suggestion.name, isFolder: isFolder, avoiding: Set(siblings.map { Rules.key($0.name) }))
                total.items.append(Item(parent: parent == "/" ? "" : parent, name: name, isFolder: isFolder, issues: issues,
                                        note: suggestion.note, proposed: proposed))
            }
        }
        if isFolder && !Rules.packages.contains(url.pathExtension.lowercased()) {
            let before = total.files + total.folders
            let inside = scan(root, options: options, progress: { progress(before + $0) }, cancelled: cancelled)
            total.items += inside.items
            total.files += inside.files; total.folders += inside.folders
            total.unreadable += inside.unreadable; total.packages += inside.packages
            total.longest = max(total.longest, inside.longest)
        }
    }
    return total
}

/// Which chosen item something belongs to.
func rootOf(_ path: String, in roots: [String]) -> String? {
    roots.first { path == $0 || path.hasPrefix($0 + "/") }
}

/// Keeps the chosen items' own locations right after a rename.
func updateRoots(_ roots: inout [String], from old: String, to new: String) {
    for i in roots.indices {
        if roots[i] == old { roots[i] = new }
        else if roots[i].hasPrefix(old + "/") { roots[i] = new + roots[i].dropFirst(old.count) }
    }
}
