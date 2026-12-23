import AppKit
import CryptoKit
import Darwin

/// Finds identical files, and moves the ticked ones to the Bin.
@MainActor
final class DuplicatesWindow: ToolWindow {
    private enum Line { case group(Int), file(Int, Int) }
    private var folders: [URL]
    private var groups: [DuplicateGroup] = []
    private var lines: [Line] = []
    private var ticked = Set<String>()
    private var minimum: Int64 = 1_000_000
    private var where_: NSTextField!, sizes: ActionPopup!, choose: ActionButton!, search: ActionButton!, pick: ActionPopup!, bin: ActionButton!

    static func open(_ folders: [URL]) { _ = DuplicatesWindow(folders) }

    private init(_ folders: [URL]) {
        self.folders = folders
        let size = NSSize(width: 940, height: 600)
        super.init(title: "Find Duplicates", size: size)
        where_ = label("")
        choose = .make("Choose Folders…") { [weak self] in self?.chooseFolders() }
        sizes = popup(["Any size", "Over 100 KB", "Over 1 MB", "Over 10 MB", "Over 100 MB"]) { [weak self] in
            self?.minimum = [1, 100_000, 1_000_000, 10_000_000, 100_000_000][$0]
        }
        sizes.selectItem(at: 2)
        search = .make("Search") { [weak self] in self?.find() }
        pick = popup(["Tick by hand", "Tick all but the newest", "Tick all but the oldest", "Tick all but the first folder’s"]) { [weak self] in self?.autoTick($0) }
        bin = .make("Move to Bin…") { [weak self] in self?.moveToBin() }
        build(top: [where_, row([choose, sizes, search, pick])],
              columns: [("tick", "", 26), ("name", "Name", 280), ("where", "Folder", 390), ("date", "Modified", 150)],
              bottom: [bin], size: size)
        NotificationCenter.default.addObserver(self, selector: #selector(filesChanged(_:)), name: FileOps.didFinish, object: nil)
        showFolders()
        status.stringValue = "Click Search to start. Searching only reads files."
    }

    override func busyChanged() {
        for b in [choose, sizes, search, pick] as [NSButton?] { b?.isEnabled = !isBusy }
        updateBin()
    }
    private func showFolders() { where_.stringValue = "Looking in: " + folders.map(\.path).joined(separator: "   and   ") }

    private func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.message = "Choose one or more folders or drives. Hold Command to choose several."
        if panel.runModal() == .OK, !panel.urls.isEmpty { folders = panel.urls; showFolders(); fill([]); status.stringValue = "Click Search to start." }
    }

    private func find() {
        fill([])
        let paths = folders.map(\.path), minimum = minimum
        work("Looking through files…", { flag, say in
            DuplicateFinder(minimum: minimum, isPackage: ToolWindow.isPackage,
                            digest: { Self.digest($0, quick: $1, flag) }, progress: say, cancelled: { flag.isSet }).run(paths)
        }, done: { [weak self] r in
            guard let self else { return }
            self.fill(r.groups)
            var text = r.cancelled ? "Stopped before it finished, so nothing is listed." : r.groups.isEmpty ? "No duplicates in \(r.scanned) files" : self.summary() + " in \(r.scanned) files"
            if r.cloudOnly > 0 { text += ". Skipped \(r.cloudOnly) that are only in the cloud" }
            if !r.unreadable.isEmpty { text += ". \(r.unreadable.count) couldn’t be read" }
            self.status.stringValue = text
        })
    }
    private func summary() -> String {
        "\(groups.count) \(groups.count == 1 ? "set" : "sets") of identical files, \(bytes(groups.reduce(0) { $0 + $1.spare })) in extra copies"
    }

    nonisolated private static func digest(_ path: String, quick: Bool, _ flag: StopFlag) -> String? {
        let file = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
        guard file >= 0 else { return nil }
        defer { close(file) }
        _ = fcntl(file, F_NOCACHE, 1)
        let size = quick ? 65_536 : 4 * 1024 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16_384)
        defer { buffer.deallocate() }
        var hasher = SHA256(), total = 0
        while !(quick && total >= size) {
            if flag.isSet { return nil }
            let n = read(file, buffer, quick ? size - total : size)
            if n < 0 { if errno == EINTR { continue }; return nil }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            total += n
        }
        return hasher.finalize().hex
    }

    private func fill(_ new: [DuplicateGroup]) {
        groups = new
        let present = Set(new.flatMap { $0.files.map(\.path) })
        ticked.formIntersection(present)
        lines = new.indices.flatMap { g in [Line.group(g)] + new[g].files.indices.map { Line.file(g, $0) } }
        table.reloadData()
        updateBin()
    }
    private func updateBin() {
        guard bin != nil else { return }
        bin.title = ticked.isEmpty ? "Move to Bin…" : "Move \(ticked.count) to Bin…"
        bin.isEnabled = !isBusy && !ticked.isEmpty
    }

    private func autoTick(_ choice: Int) {
        ticked = []
        guard choice > 0 else { table.reloadData(); return updateBin() }
        for g in groups {
            let keep: DuplicateFile?
            switch choice {
            case 1: keep = g.files.max { $0.modified < $1.modified }
            case 2: keep = g.files.min { $0.modified < $1.modified }
            default:
                let first = folders.first?.path ?? ""
                // Only touches sets that have a copy in the first folder, and leaves everything in it alone.
                let inside = g.files.filter { $0.path.hasPrefix(first + "/") }
                if !inside.isEmpty { ticked.formUnion(g.files.filter { !$0.path.hasPrefix(first + "/") }.map(\.path)) }
                continue
            }
            ticked.formUnion(g.files.filter { $0.path != keep?.path }.map(\.path))
        }
        table.reloadData(); updateBin()
    }

    private func moveToBin() {
        guard !isBusy, !ticked.isEmpty else { return }
        let size = groups.reduce(Int64(0)) { sum, g in sum + g.size * Int64(g.files.filter { ticked.contains($0.path) }.count) }
        let alert = NSAlert()
        alert.messageText = "Move \(ticked.count) duplicate \(ticked.count == 1 ? "file" : "files") to the Bin?"
        alert.informativeText = "\(bytes(size)) in total. Each one is compared again first, byte for byte, with the copy you’re keeping. Any that no longer match stay where they are.\n\nApps that remember where files are, such as Rekordbox, may lose track of the ones you remove."
        alert.addButton(withTitle: "Move to Bin"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let (groups, ticked) = (groups, ticked)
        work("Checking each file once more…", { flag, _ in
            let v = DuplicateFinder.verified(groups, removing: ticked, cancelled: { flag.isSet }) { Disk.sameContents($0, $1, cancelled: { flag.isSet }) }
            return (v, flag.isSet)
        }, done: { [weak self] outcome in
            let (v, stopped) = outcome
            if stopped { self?.status.stringValue = "Stopped. Nothing was moved."; return }
            if !v.remove.isEmpty { FileOps.shared.trash(v.remove.map { URL(fileURLWithPath: $0) }) }
            self?.status.stringValue = v.refused.isEmpty ? "Moving \(v.remove.count) to the Bin. Command-Z in a file window undoes it."
                : "Moving \(v.remove.count) to the Bin. \(v.refused.count) had changed or couldn’t be read, so they were left alone."
        })
    }

    /// Drops files that have gone, and sets with only one copy left.
    @objc private func filesChanged(_ note: Any?) {
        guard !isBusy, !groups.isEmpty else { return }
        let left = groups.compactMap { g -> DuplicateGroup? in
            var g = g
            g.files.removeAll { !FileOps.exists(URL(fileURLWithPath: $0.path)) }
            return g.files.count > 1 ? g : nil
        }
        if left.count != groups.count || left.reduce(0, { $0 + $1.files.count }) != groups.reduce(0, { $0 + $1.files.count }) { fill(left) }
    }

    // MARK: Table

    override func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard lines.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        switch lines[row] {
        case .group(let g):
            switch id {
            case "name": return textCell("name", "\(groups[g].files.count) copies, \(bytes(groups[g].size)) each", bold: true)
            case "where": return textCell("where", "\(bytes(groups[g].spare)) in extra copies", dim: true)
            default: return nil
            }
        case .file(let g, let i):
            let f = groups[g].files[i]
            switch id {
            case "tick":
                return tickCell(ticked.contains(f.path)) { [weak self] on in self?.tick(f.path, in: g, on) }
            case "name": return textCell("name", Naming.toDisplay((f.path as NSString).lastPathComponent), icon: NSWorkspace.shared.icon(forFile: f.path))
            case "where": return textCell("where", Naming.toDisplayPath((f.path as NSString).deletingLastPathComponent), dim: true)
            default: return textCell("date", date(f.modified), dim: true)
            }
        }
    }
    private func tick(_ path: String, in g: Int, _ on: Bool) {
        if on { ticked.insert(path) } else { ticked.remove(path) }
        if groups.indices.contains(g), groups[g].files.allSatisfy({ ticked.contains($0.path) }) {
            ticked.remove(path)
            NSSound.beep()
            status.stringValue = "One copy always has to stay, so that one wasn’t ticked."
            table.reloadData()
        }
        updateBin()
    }
    override func opened(row: Int) {
        if lines.indices.contains(row), case .file(let g, let i) = lines[row] { BrowserWindowController.reveal(URL(fileURLWithPath: groups[g].files[i].path)) }
    }
}
