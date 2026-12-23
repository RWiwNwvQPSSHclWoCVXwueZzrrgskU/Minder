import AppKit

/// Shows which folders take up the most room.
@MainActor
final class SpaceWindow: ToolWindow {
    private struct Entry { let name: String, bytes: Int64, files: Int?, node: SpaceNode? }
    private let start: URL
    private var here: SpaceNode?
    private var entries: [Entry] = []
    private var unreadable: [String] = []
    private var place: NSTextField!, drive: NSTextField!, up: ActionButton!, show: ActionButton!, again: ActionButton!, access: ActionButton!

    static func open(_ url: URL) { _ = SpaceWindow(url) }

    private init(_ url: URL) {
        start = url.resolvingSymlinksInPath()
        let size = NSSize(width: 820, height: 580)
        super.init(title: "Disk Space", size: size)
        place = label(""); place.font = .boldSystemFont(ofSize: 13)
        drive = label(""); drive.textColor = .secondaryLabelColor
        up = .make("Up") { [weak self] in if let p = self?.here?.parent { self?.go(p) } }
        show = .make("Show in Mfinder") { [weak self] in self?.reveal() }
        again = .make("Measure Again") { [weak self] in self?.measure() }
        access = .make("Open Privacy Settings…") {
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(u) }
        }
        access.isHidden = true
        build(top: [place, drive, row([up, show, again])],
              columns: [("name", "Name", 340), ("bar", "Share of this folder", 200), ("size", "Size", 100), ("files", "Files", 90)],
              bottom: [access], size: size)
        measure()
    }

    override func busyChanged() {
        again?.isEnabled = !isBusy
        up?.isEnabled = !isBusy && here?.parent != nil
        show?.isEnabled = here != nil
    }

    private func measure() {
        here = nil; entries = []; table.reloadData()
        place.stringValue = start.path
        let v = try? URL(fileURLWithPath: start.path).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeLocalizedNameKey])
        if let total = v?.volumeTotalCapacity, let free = v?.volumeAvailableCapacity {
            drive.stringValue = "\(v?.volumeLocalizedName ?? "This drive"): \(bytes(Int64(total - free))) used, \(bytes(Int64(free))) free of \(bytes(Int64(total)))"
        }
        let path = start.path
        work("Measuring…", { flag, say in
            SpaceScanner(progress: { n, b in say("Measuring: \(n) files, \(ByteCountFormatter.string(fromByteCount: b, countStyle: .file))") }, cancelled: { flag.isSet }).run(path)
        }, done: { [weak self] result in
            guard let self else { return }
            guard let result else { self.status.stringValue = "Stopped, or the folder can’t be read."; return }
            self.unreadable = result.unreadable
            self.access.isHidden = result.unreadable.isEmpty
            self.go(result.tree)
        })
    }

    private func go(_ node: SpaceNode) {
        here = node
        place.stringValue = Naming.toDisplayPath(node.path)
        let folders = node.children.map { Entry(name: $0.name, bytes: $0.bytes, files: $0.files, node: $0) }
        // Files are read when they're needed, so a big drive doesn't have to be held in memory.
        let path = node.path, known = Set(node.children.map(\.name))
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).compactMap { n -> Entry? in
            guard !known.contains(n), let i = DiskInfo(Disk.join(path, n)), i.kind != .folder else { return nil }
            return Entry(name: n, bytes: i.allocated, files: nil, node: nil)
        }
        entries = (folders + files).sorted { $0.bytes > $1.bytes }
        table.reloadData()
        if !entries.isEmpty { table.scrollRowToVisible(0) }
        var text = "\(bytes(node.bytes)) in \(node.files) files. Double-click a folder to look inside."
        if !unreadable.isEmpty { text += " \(unreadable.count) folders couldn’t be read, so this is less than the real total." }
        status.stringValue = text
        status.toolTip = unreadable.isEmpty ? nil : unreadable.prefix(30).joined(separator: "\n")
        busyChanged()
    }
    private func reveal() {
        guard let here else { return }
        if entries.indices.contains(table.selectedRow) { BrowserWindowController.reveal(URL(fileURLWithPath: Disk.join(here.path, entries[table.selectedRow].name))) }
        else { BrowserWindowController.go(URL(fileURLWithPath: here.path, isDirectory: true)) }
    }

    override func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row), let here, let id = tableColumn?.identifier.rawValue else { return nil }
        let e = entries[row]
        switch id {
        case "name": return textCell("name", Naming.toDisplay(e.name), icon: NSWorkspace.shared.icon(forFile: Disk.join(here.path, e.name)))
        case "bar":
            let key = NSUserInterfaceItemIdentifier("bar")
            let bar = table.makeView(withIdentifier: key, owner: nil) as? ShareBar ?? ShareBar(frame: .zero)
            bar.identifier = key
            bar.share = here.bytes > 0 ? Double(e.bytes) / Double(here.bytes) : 0
            return bar
        case "size": return textCell("size", bytes(e.bytes), right: true)
        default: return textCell("files", e.files.map(String.init) ?? "", dim: true, right: true)
        }
    }
    override func opened(row: Int) {
        guard entries.indices.contains(row), let here, !isBusy else { return }
        if let node = entries[row].node { go(node) } else { BrowserWindowController.reveal(URL(fileURLWithPath: Disk.join(here.path, entries[row].name))) }
    }
}

final class ShareBar: NSView {
    var share = 0.0 { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 2, y: bounds.midY - 4, width: max(0, bounds.width - 4), height: 8)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: track, xRadius: 4, yRadius: 4).fill()
        guard share > 0 else { return }
        var filled = track
        filled.size.width = max(4, track.width * CGFloat(min(1, share)))
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: filled, xRadius: 4, yRadius: 4).fill()
    }
}
