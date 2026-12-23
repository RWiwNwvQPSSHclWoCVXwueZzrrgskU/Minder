import AppKit

/// Saved syncs and layouts, and the menu and window that show them.
@MainActor
final class SavedStore: NSObject, NSMenuDelegate {
    static let shared = SavedStore()
    static let didChange = Notification.Name("MinderSavedChanged")
    // The folder keeps the app's earlier name on purpose, so nothing saved there is lost.
    private let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Mfinder/saved.json")
    private(set) lazy var items = SavedItems.load(file)
    private var offers: [OfferPanel] = []

    static func drives() -> [Drive] {
        Places.volumes().map { url in
            let v = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeLocalizedNameKey])
            return Drive(id: v?.volumeUUIDString, path: url.path, name: v?.volumeLocalizedName ?? url.lastPathComponent)
        }
    }
    static func place(_ url: URL) -> SavedPlace { SavedPlace(url.resolvingSymlinksInPath().path, drives: drives()) }

    func change(_ edit: (inout SavedItems) -> Void) {
        edit(&items)
        do { try items.save(file) } catch { FileOps.shared.show(error) }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Finds both folders, or says which drive is missing.
    private func find(_ name: String, _ left: SavedPlace, _ right: SavedPlace) -> (URL, URL)? {
        let drives = Self.drives()
        for p in [left, right] {
            guard let path = p.locate(drives) else {
                FileOps.shared.show(Transfer.Refused(errorDescription: "Connect “\(p.driveName ?? p.path)” to open “\(name)”."))
                return nil
            }
            guard FileManager.default.fileExists(atPath: path) else {
                FileOps.shared.show(Transfer.Refused(errorDescription: "“\(name)” can’t open, because this folder has been moved or deleted: \(path)"))
                return nil
            }
        }
        guard let l = left.locate(drives), let r = right.locate(drives) else { return nil }
        return (URL(fileURLWithPath: l, isDirectory: true), URL(fileURLWithPath: r, isDirectory: true))
    }
    func open(_ sync: SavedSync) {
        if let (l, r) = find(sync.name, sync.left, sync.right) { CompareWindow.open(l, r, saved: sync) }
    }
    func open(_ layout: SavedLayout) {
        if let (l, r) = find(layout.name, layout.left, layout.right) { BrowserWindowController.open(layout, l, r) }
    }

    func saveSync(_ left: URL, _ right: URL, direction: CompareDirection, contents: Bool) -> SavedSync? {
        let (l, r) = (Self.place(left), Self.place(right))
        let onDrive = l.driveName != nil || r.driveName != nil
        guard let (name, offer) = Ask.name("Save this sync", suggestion: "\(Places.displayName(left)) to \(Places.displayName(right))",
                                           tick: onDrive ? "Offer it when the drive is connected" : nil) else { return nil }
        let sync = SavedSync(name: name, left: l, right: r, direction: direction.rawValue, contents: contents, offer: onDrive && offer)
        change { $0.syncs.append(sync) }
        return sync
    }

    // MARK: Offering a sync when its drive is connected

    func watchDrives() {
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(driveConnected(_:)), name: NSWorkspace.didMountNotification, object: nil)
    }
    @objc private func driveConnected(_ note: Notification) {
        guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        let path = url.path
        // Give the drive a moment to settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let drives = Self.drives()
            guard let drive = drives.first(where: { $0.path == path }) else { return }
            for sync in SavedStore.shared.items.offers(for: drive, drives: drives) { SavedStore.shared.offer(sync, drive.name) }
        }
    }
    private func offer(_ sync: SavedSync, _ drive: String) {
        guard !offers.contains(where: { $0.sync.id == sync.id }) else { return }
        offers.append(OfferPanel(sync, drive))
    }
    fileprivate func closed(_ p: OfferPanel) { offers.removeAll { $0 === p } }

    // MARK: Menu

    static func menu() -> NSMenu { let m = NSMenu(title: "Saved"); m.delegate = shared; return m }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector?, _ target: AnyObject?, _ object: Any? = nil) {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            i.target = target; i.representedObject = object
        }
        add("Save This Layout…", #selector(BrowserWindowController.saveLayout(_:)), nil)
        add("Save a Sync of These Folders…", #selector(BrowserWindowController.saveSync(_:)), nil)
        add("Manage Saved…", #selector(manage(_:)), self)
        menu.addItem(.separator())
        add("Layouts", nil, nil)
        if items.layouts.isEmpty { add("    None yet", nil, nil) }
        for l in items.layouts { add("    " + l.name, #selector(openLayout(_:)), self, l.id) }
        menu.addItem(.separator())
        add("Syncs", nil, nil)
        if items.syncs.isEmpty { add("    None yet", nil, nil) }
        for s in items.syncs { add("    " + s.name, #selector(openSync(_:)), self, s.id) }
    }
    @objc private func openLayout(_ sender: NSMenuItem) { if let l = items.layouts.first(where: { $0.id == sender.representedObject as? UUID }) { open(l) } }
    @objc private func openSync(_ sender: NSMenuItem) { if let s = items.syncs.first(where: { $0.id == sender.representedObject as? UUID }) { open(s) } }
    @objc private func manage(_ sender: Any?) { SavedWindow.open() }
}

@MainActor
enum Ask {
    static func name(_ title: String, suggestion: String, tick: String? = nil) -> (String, Bool)? {
        let alert = NSAlert()
        alert.messageText = title
        let field = NSTextField(frame: NSRect(x: 0, y: tick == nil ? 0 : 30, width: 320, height: 24))
        field.stringValue = suggestion
        let box = NSButton(checkboxWithTitle: tick ?? "", target: nil, action: nil)
        box.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
        box.state = .on
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: tick == nil ? 24 : 54))
        holder.addSubview(field)
        if tick != nil { holder.addSubview(box) }
        alert.accessoryView = holder
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.isEmpty ? suggestion : name, box.state == .on)
    }
}

/// A small window that waits for an answer without interrupting anything.
@MainActor
final class OfferPanel: NSObject, NSWindowDelegate {
    let sync: SavedSync
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 120), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: true)

    init(_ sync: SavedSync, _ drive: String) {
        self.sync = sync
        super.init()
        panel.title = "“\(drive)” is connected"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        let text = NSTextField(wrappingLabelWithString: "Compare the folders in “\(sync.name)”? Nothing is copied until you’ve seen the list.")
        text.preferredMaxLayoutWidth = 350
        let row = NSStackView(views: [
            ActionButton.make("Compare") { [weak self] in self?.panel.close(); SavedStore.shared.open(sync) },
            ActionButton.make("Not Now") { [weak self] in self?.panel.close() },
            ActionButton.make("Stop Offering") { [weak self] in
                SavedStore.shared.change { s in if let i = s.syncs.firstIndex(where: { $0.id == sync.id }) { s.syncs[i].offer = false } }
                self?.panel.close()
            }
        ])
        let stack = NSStackView(views: [text, row])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        panel.contentView = stack
        panel.center()
        panel.orderFront(nil)
        NSApp.requestUserAttention(.informationalRequest)
    }
    func windowWillClose(_ notification: Notification) { SavedStore.shared.closed(self) }
}

/// Rename, delete and check on saved items.
@MainActor
final class SavedWindow: ToolWindow {
    private enum Line { case layout(SavedLayout), sync(SavedSync) }
    private var lines: [Line] = []
    static func open() { _ = SavedWindow() }

    private init() {
        let size = NSSize(width: 860, height: 380)
        super.init(title: "Saved Syncs and Layouts", size: size)
        let note = label("Select a row, or double-click to open it. Deleting only forgets the saved entry. Your files aren’t touched.")
        note.textColor = .secondaryLabelColor
        build(top: [note], columns: [("name", "Name", 210), ("kind", "Kind", 70), ("where", "Folders", 330), ("offer", "Offer on connect", 105), ("last", "Last in sync", 125)],
              bottom: [ActionButton.make("Open") { [weak self] in self.map { $0.opened(row: $0.table.selectedRow) } },
                       ActionButton.make("Rename…") { [weak self] in self?.rename() }, ActionButton.make("Delete") { [weak self] in self?.delete() }], size: size)
        NotificationCenter.default.addObserver(self, selector: #selector(refresh(_:)), name: SavedStore.didChange, object: nil)
        refresh(nil)
    }
    @objc private func refresh(_ note: Any?) {
        lines = SavedStore.shared.items.layouts.map(Line.layout) + SavedStore.shared.items.syncs.map(Line.sync)
        status.stringValue = lines.isEmpty ? "Nothing saved yet. Use the Saved menu to add the folders you have open." : ""
        table.reloadData()
    }
    private var picked: Line? { lines.indices.contains(table.selectedRow) ? lines[table.selectedRow] : nil }
    private func rename() {
        guard let picked else { return NSSound.beep() }
        switch picked {
        case .layout(let l):
            guard let (name, _) = Ask.name("Rename", suggestion: l.name) else { return }
            SavedStore.shared.change { s in if let i = s.layouts.firstIndex(where: { $0.id == l.id }) { s.layouts[i].name = name } }
        case .sync(let y):
            guard let (name, _) = Ask.name("Rename", suggestion: y.name) else { return }
            SavedStore.shared.change { s in if let i = s.syncs.firstIndex(where: { $0.id == y.id }) { s.syncs[i].name = name } }
        }
    }
    private func delete() {
        guard let picked else { return NSSound.beep() }
        SavedStore.shared.change { s in
            switch picked {
            case .layout(let l): s.layouts.removeAll { $0.id == l.id }
            case .sync(let y): s.syncs.removeAll { $0.id == y.id }
            }
        }
    }
    override func opened(row: Int) {
        guard lines.indices.contains(row) else { return }
        switch lines[row] { case .layout(let l): SavedStore.shared.open(l); case .sync(let y): SavedStore.shared.open(y) }
    }
    override func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
    override func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard lines.indices.contains(row), let id = tableColumn?.identifier.rawValue else { return nil }
        let name: String, l: SavedPlace, r: SavedPlace, sync: SavedSync?
        switch lines[row] {
        case .layout(let x): (name, l, r, sync) = (x.name, x.left, x.right, nil)
        case .sync(let x): (name, l, r, sync) = (x.name, x.left, x.right, x)
        }
        switch id {
        case "name": return textCell("name", name)
        case "kind": return textCell("kind", sync == nil ? "Layout" : "Sync", dim: true)
        case "where": return textCell("where", "\(Naming.toDisplayPath(l.path))  |  \(Naming.toDisplayPath(r.path))", dim: true)
        case "offer":
            guard let sync, l.driveName != nil || r.driveName != nil else { return nil }
            return tickCell(sync.offer) { on in
                SavedStore.shared.change { s in if let i = s.syncs.firstIndex(where: { $0.id == sync.id }) { s.syncs[i].offer = on } }
            }
        default: return textCell("last", sync == nil ? "" : sync?.lastInSync.map { date($0.timeIntervalSince1970) } ?? "Not yet", dim: true)
        }
    }
}
