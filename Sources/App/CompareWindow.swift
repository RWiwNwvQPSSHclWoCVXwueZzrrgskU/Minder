import AppKit

/// Shows what differs between two folders, and copies the ticked items.
@MainActor
final class CompareWindow: ToolWindow {
    private let left: URL, right: URL
    private var result = CompareResult()
    private var shown: [CompareRow] = []
    private var ticked = Set<Int>()                 // positions in `shown`
    private var direction = CompareDirection.toRight
    private var outOfDate = false                   // a copy finished while comparing
    private var contents: TickBox!, directions: ActionPopup!, again: ActionButton!, keep: ActionButton!, copy: ActionButton!, all: ActionButton!, none: ActionButton!

    private var saved: SavedSync?

    static func canCompare(_ left: URL, _ right: URL) -> Bool {
        if Paths.isInside(left, right) || Paths.isInside(right, left) || Paths.sameFolder(left, right) {
            FileOps.shared.show(Transfer.Refused(errorDescription: "Open two separate folders in the panes first. These are the same folder, or one is inside the other."))
            return false
        }
        return true
    }
    static func open(_ left: URL, _ right: URL, saved: SavedSync? = nil) {
        if canCompare(left, right) { _ = CompareWindow(left, right, saved) }
    }

    private init(_ left: URL, _ right: URL, _ saved: SavedSync?) {
        self.left = left; self.right = right; self.saved = saved
        direction = saved.flatMap { CompareDirection(rawValue: $0.direction) } ?? .toRight
        let size = NSSize(width: 980, height: 600)
        super.init(title: saved.map { "Sync: " + $0.name } ?? "Compare", size: size)
        let l = Places.displayName(left), r = Places.displayName(right)
        directions = popup(["Copy left to right", "Copy right to left", "Copy newer files both ways"]) { [weak self] in
            self?.direction = CompareDirection(rawValue: $0) ?? .toRight
            self?.refill()
        }
        directions.selectItem(at: direction.rawValue)
        contents = TickBox.make(NSUserInterfaceItemIdentifier("contents"))
        contents.title = "Compare contents (slower)"
        contents.state = saved?.contents == true ? .on : .off
        contents.toolTip = "Reads every file on both sides instead of comparing size and date"
        contents.changed = { [weak self] _ in self?.compare() }
        again = .make("Compare Again") { [weak self] in self?.compare() }
        keep = .make("Save Sync…") { [weak self] in self?.save() }
        keep.isHidden = saved != nil
        all = .make("Tick Suggested") { [weak self] in self?.tickAll(true) }
        none = .make("Untick All") { [weak self] in self?.tickAll(false) }
        copy = .make("Copy…") { [weak self] in self?.startCopy() }
        let paths = label("Left: \(left.path)     Right: \(right.path)")
        paths.textColor = .secondaryLabelColor
        build(top: [paths, row([directions, contents, again, keep])],
              columns: [("tick", "", 26), ("name", "Name", 380), ("what", "Difference", 210), ("left", l, 150), ("right", r, 150)],
              bottom: [all, none, copy], size: size)
        compare()
    }

    override func busyChanged() {
        for b in [directions, contents, again, all, none] as [NSButton?] { b?.isEnabled = !isBusy }
        updateCopy()
    }

    private func compare() {
        guard !isBusy else { outOfDate = true; return }
        outOfDate = false
        let (l, r, deep) = (left.path, right.path, contents.state == .on)
        result = CompareResult(); refill()
        work("Comparing…", { flag, say in
            FolderComparer(contents: deep, isPackage: ToolWindow.isPackage,
                           progress: { n, name in say("Comparing: \(n) items, \(name)") }, cancelled: { flag.isSet }).run(l, r)
        }, done: { [weak self] result in
            guard let self else { return }
            self.result = result
            self.refill()
            if let failure = result.failure { self.status.stringValue = failure }
            else if self.outOfDate && !result.cancelled { self.compare() }
            else { self.noteIfInSync() }
        })
    }

    private func save() {
        guard let new = SavedStore.shared.saveSync(left, right, direction: direction, contents: contents.state == .on) else { return }
        saved = new
        window.title = "Sync: " + new.name
        keep.isHidden = true
        noteIfInSync()
    }
    /// Remembers when a saved sync last had nothing left to copy.
    private func noteIfInSync() {
        guard let id = saved?.id, !isBusy, result.failure == nil, !result.cancelled, result.unreadable.isEmpty,
              result.same + result.rows.count > 0, !shown.contains(where: { $0.flow(direction)?.ticked == true || $0.state == .different || $0.state == .clash }) else { return }
        SavedStore.shared.change { s in if let i = s.syncs.firstIndex(where: { $0.id == id }) { s.syncs[i].lastInSync = Date() } }
    }

    private func refill() {
        // A stopped comparison is incomplete, so nothing in it can be copied.
        shown = result.cancelled ? [] : result.rows
        ticked = Set(shown.indices.filter { shown[$0].flow(direction)?.ticked == true })
        table.reloadData()
        var text = "\(shown.count) differences, \(result.same) the same"
        if shown.isEmpty { text = "No differences, \(result.same) the same" }
        if !result.unreadable.isEmpty { text += ". \(result.unreadable.count) couldn’t be read and were left out" }
        status.stringValue = result.cancelled ? "Stopped before it finished. Click Compare Again to start over." : text
        status.toolTip = result.unreadable.isEmpty ? nil : result.unreadable.prefix(30).joined(separator: "\n")
        updateCopy()
    }
    private func tickAll(_ on: Bool) {
        // Suggested means the safe choices. Replacing a newer file has to be ticked by hand.
        ticked = on ? Set(shown.indices.filter { shown[$0].flow(direction)?.ticked == true }) : []
        table.reloadData(); updateCopy()
    }
    private func updateCopy() {
        guard copy != nil else { return }
        copy.title = ticked.isEmpty ? "Copy…" : "Copy \(ticked.count) \(ticked.count == 1 ? "Item" : "Items")…"
        copy.isEnabled = !isBusy && !ticked.isEmpty
    }

    // MARK: Copying

    private func startCopy() {
        guard !isBusy else { return }
        let chosen = ticked.sorted().map { shown[$0] }
        let toRight = chosen.filter { $0.flow(direction)?.toRight == true }, toLeft = chosen.filter { $0.flow(direction)?.toRight == false }
        let updates = chosen.filter(\.replaces).count, adds = chosen.count - updates
        let older = chosen.filter { ($0.state == .newerRight && $0.flow(direction)?.toRight == true) || ($0.state == .newerLeft && $0.flow(direction)?.toRight == false) }.count
        var parts: [String] = []
        if !toRight.isEmpty { parts.append("\(toRight.count) to “\(Places.displayName(right))”") }
        if !toLeft.isEmpty { parts.append("\(toLeft.count) to “\(Places.displayName(left))”") }
        var text = "\(adds) will be added and \(updates) will be updated."
        if updates > 0 { text += " The versions being updated go to the Bin once the new ones have been checked." }
        if older > 0 { text += "\n\nWarning: \(older) of these will replace a newer version with an older one." }
        text += "\n\nNothing else is changed or deleted."
        let alert = NSAlert()
        alert.messageText = "Copy " + parts.joined(separator: " and ") + "?"
        alert.informativeText = text
        alert.addButton(withTitle: "Copy"); alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let (l, r) = (left, right)
        send(toRight, from: l, to: r, toRight: true) { [weak self] in
            self?.send(toLeft, from: r, to: l, toRight: false) { }
        }
    }

    private func send(_ rows: [CompareRow], from: URL, to: URL, toRight: Bool, next: @escaping () -> Void) {
        guard !rows.isEmpty else { return next() }
        let sources = rows.map { URL(fileURLWithPath: Disk.join(from.path, toRight ? $0.leftPath : $0.rightPath)) }
        NameCheck.beforeCopy(sources, into: to, move: false, thenCopies: false) { [weak self] _ in
            let items = CopyRecord.syncItems(rows, from: from.path, to: to.path, toRight: toRight, exists: FileOps.exists)
            let started = CopyCenter.shared.start(items, into: to, move: false, checksums: false) { _ in
                DispatchQueue.main.async { self?.compare() }        // show what's left
            }
            if started { self?.status.stringValue = "Copying. This list refreshes when it finishes." }
            next()
        }
    }

    // MARK: Table

    override func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard shown.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let r = shown[row], flow = r.flow(direction)
        func side(_ s: CompareRow.Side?) -> NSView {
            guard let s else { return textCell("side", "Not there", dim: true) }
            return textCell("side", r.isFolder ? "\(s.files) files, \(bytes(s.bytes))" : "\(bytes(s.bytes)), \(date(s.modified))")
        }
        switch id {
        case "tick":
            return tickCell(ticked.contains(row), enabled: flow != nil) { [weak self] on in
                if on { self?.ticked.insert(row) } else { self?.ticked.remove(row) }
                self?.updateCopy()
            }
        case "name":
            let path = r.left != nil ? Disk.join(left.path, r.leftPath) : Disk.join(right.path, r.rightPath)
            return textCell("name", Naming.toDisplayPath(r.left != nil ? r.leftPath : r.rightPath), icon: NSWorkspace.shared.icon(forFile: path))
        case "what":
            let what: String
            switch r.state {
            case .onlyLeft: what = "Only on the left"
            case .onlyRight: what = "Only on the right"
            case .newerLeft: what = "Newer on the left"
            case .newerRight: what = "Newer on the right"
            case .different: what = "Different, same date"
            case .clash: what = "A file on one side, a folder on the other"
            }
            let arrow = flow.map { $0.toRight ? "→  " : "←  " } ?? "     "
            return textCell("what", arrow + what, dim: flow == nil)
        case "left": return side(r.left)
        default: return side(r.right)
        }
    }
    override func opened(row: Int) {
        guard shown.indices.contains(row) else { return }
        let r = shown[row]
        BrowserWindowController.reveal(URL(fileURLWithPath: r.left != nil ? Disk.join(left.path, r.leftPath) : Disk.join(right.path, r.rightPath)))
    }
}
