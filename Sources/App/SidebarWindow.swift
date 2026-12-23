import AppKit

/// Choose what's in the sidebar.
@MainActor
final class SidebarWindow: ToolWindow {
    private enum Line { case heading(String), favourite(String), location(key: String, name: String, symbol: String, away: Bool) }
    private static weak var current: SidebarWindow?
    private var lines: [Line] = []
    private let store = Prefs.sidebar
    private var add: ActionButton!, lock: ActionButton!

    static func open() {
        if let current { return current.window.makeKeyAndOrderFront(nil) }
        let new = SidebarWindow()
        current = new
    }

    private init() {
        let size = NSSize(width: 660, height: 520)
        super.init(title: "Customise Sidebar", size: size)
        let note = label("Untick a location to hide it. To change the order of favourites, drag them in the sidebar itself.")
        note.textColor = .secondaryLabelColor
        add = .make("Add Folder…") { [weak self] in self?.addFolder() }
        lock = .make("Unlock Sidebar") { [weak self] in self?.store.isLocked.toggle() }
        build(top: [note], columns: [("tick", "", 26), ("name", "Name", 240), ("where", "Location", 330)], bottom: [add, lock], size: size)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh(_:)), name: SidebarStore.didChange, object: nil)
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refresh(_:)), name: n, object: nil)
        }
        refresh(nil)
    }
    override func windowWillClose(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        super.windowWillClose(notification)
    }

    @objc private func refresh(_ note: Any?) {
        let here = SidebarController.locations(), keys = Set(here.map(\.key))
        lines = [.heading("Favourites")] + store.favourites.map(Line.favourite) + [.heading("Locations")]
            + here.map { .location(key: $0.key, name: $0.title, symbol: $0.symbol, away: false) }
            + store.hidden.filter { !keys.contains($0.key) }.sorted { $0.value < $1.value }.map { .location(key: $0.key, name: $0.value, symbol: "externaldrive", away: true) }
        table.reloadData()
        add.isEnabled = !store.isLocked
        lock.title = store.isLocked ? "Unlock Sidebar" : "Lock Sidebar"
        status.stringValue = store.isLocked ? "The sidebar is locked. Unlock it to make changes." : "Lock the sidebar again when you’re done."
    }
    private func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        panel.message = "Choose folders to add to Favourites"
        if panel.runModal() == .OK { store.add(panel.urls.map(\.path), at: store.favourites.count) }
    }

    override func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard lines.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        switch (lines[row], id) {
        case (.heading(let text), "name"): return textCell("name", text, bold: true)
        case (.heading, _): return nil
        case (.favourite(let path), "tick"):
            // Changing the list while its own tick is being clicked would pull the row away mid-click.
            return tickCell(true, enabled: !store.isLocked) { [weak self] _ in DispatchQueue.main.async { self?.store.remove(path) } }
        case (.favourite(let path), "name"):
            return textCell("name", Places.displayName(URL(fileURLWithPath: path)), icon: NSWorkspace.shared.icon(forFile: path))
        case (.favourite(let path), _): return textCell("where", Naming.toDisplayPath(path), dim: true)
        case (.location(let key, let name, _, _), "tick"):
            return tickCell(store.hidden[key] == nil, enabled: !store.isLocked) { [weak self] on in
                DispatchQueue.main.async { self?.store.setHidden(key, name: name, !on) }
            }
        case (.location(_, let name, let symbol, let away), "name"):
            return textCell("name", name, dim: away, icon: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        case (.location(let key, _, _, let away), _):
            return textCell("where", away ? "Hidden, and not connected now" : store.hidden[key] == nil ? "Shown" : "Hidden", dim: true)
        }
    }
}
