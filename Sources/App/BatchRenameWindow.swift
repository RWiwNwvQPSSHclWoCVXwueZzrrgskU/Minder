import AppKit

/// Renames many items at once, showing every new name first.
@MainActor
final class BatchRenameWindow: ToolWindow, NSTextFieldDelegate {
    private let items: [(path: String, isDirectory: Bool)]
    private var rows: [RenameRow] = []
    private var kind = 0, digits = 2
    private var fields: [NSTextField] = [], groups: [NSStackView] = []
    private var matchCase: TickBox!, go: ActionButton!

    static func open(_ items: [FileItem]) {
        guard !items.isEmpty else { return NSSound.beep() }
        _ = BatchRenameWindow(items)
    }

    private init(_ files: [FileItem]) {
        items = files.map { ($0.url.path, $0.isDirectory) }
        let size = NSSize(width: 860, height: 560)
        super.init(title: "Rename \(files.count) Items", size: size)
        func field(_ hint: String, _ width: CGFloat) -> NSTextField {
            let f = NSTextField(frame: .zero)
            f.isEditable = true; f.placeholderString = hint; f.delegate = self
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            fields.append(f)
            return f
        }
        matchCase = TickBox.make(NSUserInterfaceItemIdentifier("case"))
        matchCase.title = "Match case"
        matchCase.changed = { [weak self] _ in self?.preview() }
        let find = field("Text to find", 200), with = field("Leave empty to remove it", 200)
        let before = field("Before the name", 200), after = field("After the name", 200)
        let base = field("Name", 200), start = field("1", 60)
        start.stringValue = "1"
        let pad = popup(["1", "01", "001", "0001"]) { [weak self] in self?.digits = $0 + 1; self?.preview() }
        pad.selectItem(at: 1)
        groups = [row([label("Find"), find, label("Replace with"), with, matchCase]), row([label("Add"), before, label("and"), after]),
                  row([label("Name"), base, label("Start at"), start, label("Digits"), pad])]
        let kinds = popup(["Find and replace", "Add text", "Number them"]) { [weak self] in self?.pick($0) }
        go = .make("Rename") { [weak self] in self?.rename() }
        build(top: [kinds] + groups, columns: [("old", "Now", 270), ("new", "New name", 270), ("problem", "", 260)], bottom: [go], size: size)
        pick(0)
    }
    private func pick(_ n: Int) {
        kind = n
        for (i, g) in groups.enumerated() { g.isHidden = i != n }
        window.makeFirstResponder(fields[n * 2])
        preview()
    }
    func controlTextDidChange(_ obj: Notification) { preview() }

    private func preview() {
        func typed(_ i: Int) -> String { Naming.toDisk(fields[i].stringValue) }
        let rule: RenameRule
        switch kind {
        case 0: rule = .replace(find: typed(0), with: typed(1), matchCase: matchCase.state == .on)
        case 1: rule = .add(before: typed(2), after: typed(3))
        default: rule = .number(name: typed(4), start: max(0, min(Int(fields[5].stringValue) ?? 1, 1_000_000)), digits: digits)
        }
        rows = BatchRename.preview(items, rule) { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
        table.reloadData()
        let changed = rows.filter(\.changes).count, bad = rows.filter { $0.problem != nil }.count
        go.title = changed == 0 ? "Rename" : "Rename \(changed)"
        go.isEnabled = changed > 0 && bad == 0
        status.stringValue = bad > 0 ? "\(bad) \(bad == 1 ? "name needs" : "names need") fixing first" : changed == 0 ? "No names would change" : "Extensions stay as they are. Command-Z in a file window undoes this."
    }
    private func rename() {
        preview()       // the folder may have changed since the last keystroke
        guard go.isEnabled else { return }
        if FileOps.shared.batchRename(BatchRename.steps(rows), count: rows.filter(\.changes).count) { window.close() } else { preview() }
    }

    override func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let r = rows[row]
        switch id {
        case "old": return textCell("old", Naming.toDisplay(r.oldName), icon: NSWorkspace.shared.icon(forFile: r.path))
        case "new": return textCell("new", Naming.toDisplay(r.newName), bold: r.changes, dim: !r.changes)
        default: return textCell("problem", r.problem ?? "")
        }
    }
}
