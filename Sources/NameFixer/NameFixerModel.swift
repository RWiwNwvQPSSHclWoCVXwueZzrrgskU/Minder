// Name Fixer's window model. A rename only ever happens in `approve()` and `undo()`,
// and those are only called by their buttons.
import AppKit
import Combine

struct Change { let item: Item; let newName: String; var solved: [Item] = [] }

/// Finder shows ":" on disk as "/".
func finderName(_ s: String) -> String { s.replacingOccurrences(of: ":", with: "/") }

@MainActor
final class NameFixerModel: ObservableObject {
    /// The chosen items. Their own names are checked too.
    @Published var roots: [String]
    /// Set when this window was opened by a copy that is waiting for the names to be fixed.
    var copyNow: (([String]) -> Void)?
    var onRename: () -> Void = {}
    private func root(of item: Item) -> String? { rootOf(item.path, in: roots) }

    init(roots: [String], options: Options, result: ScanResult? = nil) {
        self.roots = roots
        self.options = options
        scanned = options
        if let result { show(result) } else { startScan() }
    }

    @Published var pending: [Item] = []
    @Published var skipped: [Item] = []
    @Published var history: [Change] = []
    @Published var selection: UUID? {
        didSet { if selection != oldValue { draft = current?.proposed ?? "" } }
    }
    /// The new name in the text box, and why it cannot be used (nil when it is fine).
    @Published var draft = "" {
        didSet { why = current.flatMap { problem(with: draft, for: $0, options: scanned, root: root(of: $0)) } }
    }
    @Published var why: String?
    @Published var summary = ""
    @Published var unreadable: [String] = []
    @Published var scanning = false
    @Published var counted = 0
    @Published var error: String?
    @Published var options: Options         // what the next scan will use
    @Published var scanned: Options         // what the current results were made with
    @Published var packages = 0
    @Published var cooling = false      // brief pause so a double-click cannot approve two items

    let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/NameFixer.log")

    var current: Item? { pending.first { $0.id == selection } }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Scan"
        panel.message = "Choose a folder to check. Scanning only reads names."
        panel.directoryURL = URL(fileURLWithPath: "/Volumes")
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            roots = panel.urls.map(\.path)
            copyNow = nil           // no longer what the copy was going to take
            // History remains available, with confirmation outside the selection.
            startScan()
        }
    }

    func startScan() {
        guard !roots.isEmpty, !scanning else { return }
        scanning = true
        counted = 0
        pending = []; skipped = []; selection = nil; summary = ""; unreadable = []; error = nil
        let model = self
        scanned = options
        let options = options, roots = roots
        NameCheck.windowsRules = options.windows
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> ScanResult in
                var last = 0
                return scanSelection(roots, options: options, progress: { n in
                    if n - last >= 1000 {
                        last = n
                        Task { @MainActor in model.counted = n }
                    }
                })
            }.value
            show(result)
            scanning = false
        }
    }

    private func show(_ result: ScanResult) {
        pending = result.items
        packages = result.packages
        unreadable = result.unreadable
        selection = pending.first?.id
        summary = "\(result.files.formatted()) files and \(result.folders.formatted()) folders checked. Longest path \(result.longest) of \(options.limit(isFolder: false).formatted())"
    }

    private func advance(from index: Int) {
        selection = pending.isEmpty ? nil : pending[min(index, pending.count - 1)].id
    }

    private func pause() {
        cooling = true
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            cooling = false
        }
    }

    func skip() {
        guard let index = pending.firstIndex(where: { $0.id == selection }) else { return }
        skipped.append(pending.remove(at: index))
        advance(from: index)
        pause()
    }

    func bringBackSkipped() {
        pending.append(contentsOf: skipped)
        skipped = []
        if current == nil { selection = pending.first?.id }
    }

    /// Renames the one item on screen. Called only by the Approve button.
    func approve(newName: String) {
        guard !cooling, let index = pending.firstIndex(where: { $0.id == selection }) else { return }
        let item = pending[index]
        if let why = problem(with: newName, for: item, options: scanned, root: root(of: item)) { error = why; return }
        do {
            try renameItem(parent: item.parent, from: item.name, to: newName)
        } catch {
            self.error = "Not renamed: \((error as? RenameError)?.message ?? error.localizedDescription)"
            return
        }
        pending.remove(at: index)
        var change = Change(item: item, newName: newName)
        updateRoots(&roots, from: item.path, to: item.parent + "/" + newName)
        if item.isFolder {
            moveChildren(from: item.path, to: item.parent + "/" + newName)
            change.solved = pending.filter(nowFits)
            pending.removeAll(where: nowFits)
        }
        history.append(change)
        onRename()
        log("RENAMED", item.parent, item.name, newName)
        advance(from: min(index, max(pending.count - 1, 0)))
        pause()
    }

    /// True when a long path has been solved by shortening a folder above it.
    private func nowFits(_ item: Item) -> Bool {
        guard let root = root(of: item), item.issues == [.path] else { return false }
        return scanned.excess(relativePath(item.path, root: root), isFolder: item.isFolder) <= 0
    }

    var canGoUp: Bool { current.map { $0.issues.contains(.path) && $0.path != root(of: $0) && !NameCheck.isDrive($0.parent) } ?? false }

    /// Puts the folder above on screen so it can be shortened instead. Does not rename anything.
    func showFolderAbove() {
        guard canGoUp, let item = current, let slash = item.parent.lastIndex(of: "/") else { return }
        if let known = pending.first(where: { $0.path == item.parent }) { selection = known.id; return }
        let name = String(item.parent[item.parent.index(after: slash)...])
        let inside = pending.filter { $0.issues.contains(.path) && ($0.parent + "/").hasPrefix(item.parent + "/") }.count
        let folder = Item(parent: String(item.parent[..<slash]), name: name, isFolder: true, issues: [.path],
                          note: "Shortening this folder shortens every path inside it. Paths inside that are too long: \(inside).", proposed: name)
        let index = pending.firstIndex { $0.id == item.id } ?? 0
        pending.insert(folder, at: index)
        selection = folder.id
    }

    /// Reverses the most recent rename. Called only by the Undo button.
    func undo() {
        guard !cooling, !scanning, let last = history.last else { return }
        let path = Disk.join(last.item.parent, last.newName)
        let elsewhere = !roots.contains { isInside(path, $0) }
        if elsewhere {
            let prompt = NSAlert()
            prompt.messageText = "Undo a rename outside this selection?"
            prompt.informativeText = "In \(last.item.parent), rename “\(finderName(last.newName))” back to “\(finderName(last.item.name))”?"
            prompt.addButton(withTitle: "Cancel")
            prompt.addButton(withTitle: "Undo Rename")
            guard prompt.runModal() == .alertSecondButtonReturn,
                  history.last?.item.id == last.item.id else { return }
        }
        guard let kind = kindOnDisk(path), (kind == .folder) == last.item.isFolder else {
            error = "The item has moved or changed type. Scan again."
            return
        }
        do {
            try renameItem(parent: last.item.parent, from: last.newName, to: last.item.name)
        } catch {
            self.error = "Could not undo: \((error as? RenameError)?.message ?? error.localizedDescription)"
            return
        }
        history.removeLast()
        updateRoots(&roots, from: last.item.parent + "/" + last.newName, to: last.item.path)
        if elsewhere {
            onRename()
            log("UNDONE", last.item.parent, last.newName, last.item.name)
            pause()
            startScan()
            return
        }
        // A rescan may have changed the affected rows or their path limits.
        if pending.contains(where: { $0.path == path }) || skipped.contains(where: { $0.path == path }) {
            onRename()
            log("UNDONE", last.item.parent, last.newName, last.item.name)
            startScan()
            return
        }
        pending.append(contentsOf: last.solved)
        if last.item.isFolder { moveChildren(from: last.item.parent + "/" + last.newName, to: last.item.path) }
        pending.insert(last.item, at: 0)
        selection = last.item.id
        onRename()
        log("UNDONE", last.item.parent, last.newName, last.item.name)
        pause()
    }

    private func moveChildren(from old: String, to new: String) {
        updateParents(&pending, from: old, to: new)
        updateParents(&skipped, from: old, to: new)
    }

    private func log(_ action: String, _ parent: String, _ from: String, _ to: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(action)\t\(parent)\t\(from)\t\(to)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logURL)
        }
    }

    func location(_ item: Item) -> String {
        guard let root = root(of: item), item.path != root else { return finderName(item.parent) }
        let rest = item.parent.dropFirst(root.count).drop { $0 == "/" }
        return rest.isEmpty ? "Top of the chosen folder" : finderName(String(rest))
    }
}
