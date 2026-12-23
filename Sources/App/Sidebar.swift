import AppKit

final class SidebarRow: NSObject {
    enum Kind { case group, favourite, place, volume, airDrop }
    let kind: Kind, title: String, symbol: String, url: URL?, canEject: Bool
    let key: String         // what a location is remembered by when hidden
    var children: [SidebarRow] = []
    init(_ kind: Kind, _ title: String, symbol: String = "folder", url: URL? = nil, canEject: Bool = false, key: String = "") {
        self.kind = kind; self.title = title; self.symbol = symbol; self.url = url; self.canEject = canEject; self.key = key
    }
}

@MainActor
final class SidebarController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    var onOpen: ((URL) -> Void)?
    private let outline = NSOutlineView()
    private let lockButton = NSButton()
    private var groups: [SidebarRow] = []
    private var isSyncing = false
    private var shownURL: URL?
    private let store = Prefs.sidebar
    // A private type, not a file, so even an unlocked favourite can't be dropped
    // somewhere and move the real folder.
    private let rowType = NSPasteboard.PasteboardType("local.holdfast.sidebar-row")

    override func loadView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("side"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.floatsGroupRows = false
        outline.dataSource = self
        outline.delegate = self
        outline.registerForDraggedTypes([.fileURL, rowType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        let menu = NSMenu(); menu.delegate = self
        outline.menu = menu

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        lockButton.isBordered = false
        lockButton.imagePosition = .imageLeading
        lockButton.target = self
        lockButton.action = #selector(toggleLock(_:))
        lockButton.contentTintColor = .secondaryLabelColor

        let root = NSView()
        for v in [scroll, lockButton] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v) }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: lockButton.topAnchor, constant: -6),
            lockButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            lockButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(self, selector: #selector(refresh(_:)), name: SidebarStore.didChange, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            ws.addObserver(self, selector: #selector(refresh(_:)), name: n, object: nil)
        }
        refresh(nil)
    }

    @objc private func toggleLock(_ sender: Any?) { store.isLocked.toggle() }

    @objc private func refresh(_ note: Any?) {
        let favourites = SidebarRow(.group, "Favourites")
        favourites.children = store.favourites.map {
            let url = URL(fileURLWithPath: $0, isDirectory: true)
            return SidebarRow(.favourite, Places.displayName(url), symbol: Self.symbol(url), url: url)
        }
        let locations = SidebarRow(.group, "Locations")
        locations.children = Self.locations().filter { store.hidden[$0.key] == nil }

        let old = groups                    // NSOutlineView doesn't retain its items
        groups = [favourites, locations]
        isSyncing = true
        withExtendedLifetime(old) { outline.reloadData() }
        groups.forEach { outline.expandItem($0) }
        isSyncing = false
        showSelection(for: shownURL)

        let locked = store.isLocked
        lockButton.image = NSImage(systemSymbolName: locked ? "lock.fill" : "lock.open", accessibilityDescription: nil)
        lockButton.title = locked ? " Sidebar locked" : " Sidebar unlocked"
        lockButton.toolTip = locked ? "Click to unlock and rearrange the sidebar" : "Click to lock the sidebar as it is now"
    }

    /// Everything that can appear under Locations, hidden or not.
    static func locations() -> [SidebarRow] {
        var rows: [SidebarRow] = []
        if FileManager.default.fileExists(atPath: Places.iCloud.path) {
            rows.append(SidebarRow(.place, "iCloud Drive", symbol: "icloud", url: Places.iCloud, key: "icloud"))
        }
        rows += Places.cloudFolders().map {
            SidebarRow(.place, Places.displayName($0), symbol: "externaldrive.badge.icloud", url: $0, key: "cloud:" + $0.lastPathComponent)
        }
        rows.append(SidebarRow(.place, Places.home.lastPathComponent, symbol: "house", url: Places.home, key: "home"))
        rows.append(SidebarRow(.place, Places.displayName(Places.volumesFolder), symbol: "laptopcomputer", url: Places.volumesFolder, key: "computer"))
        rows += Places.volumes().map { url in
            let v = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsLocalKey, .volumeUUIDStringKey])
            let eject = url.path != "/" && (v?.volumeIsEjectable == true || v?.volumeIsRemovable == true
                                            || v?.volumeIsInternal != true || v?.volumeIsLocal == false)
            let symbol = url.path == "/" ? "internaldrive" : (v?.volumeIsLocal == false ? "server.rack" : "externaldrive")
            // By ID where there is one, so a renamed drive stays hidden and a different one isn't.
            return SidebarRow(.volume, Places.displayName(url), symbol: symbol, url: url, canEject: eject,
                              key: "drive:" + (url.path == "/" ? "/" : v?.volumeUUIDString ?? url.path))
        }
        rows.append(SidebarRow(.airDrop, "AirDrop", symbol: "dot.radiowaves.left.and.right", key: "airdrop"))
        rows.append(SidebarRow(.place, "Bin", symbol: "trash", url: Places.bin, key: "bin"))
        return rows
    }

    private static func symbol(_ url: URL) -> String {
        switch url.lastPathComponent {
        case "Documents": return "doc"
        case "Music": return "music.note"
        case "Movies": return "film"
        case "Pictures": return "photo"
        case "Applications": return "square.grid.2x2"
        case "Desktop": return "menubar.dock.rectangle"
        case "Downloads": return "arrow.down.circle"
        case let n where n.hasPrefix("Dropbox"): return "shippingbox"
        default: return "folder"
        }
    }

    /// Highlights the row for the active pane, without navigating.
    func showSelection(for url: URL?) {
        shownURL = url
        isSyncing = true
        defer { isSyncing = false }
        guard let url else { outline.deselectAll(nil); return }
        for row in 0..<outline.numberOfRows {
            if let r = outline.item(atRow: row) as? SidebarRow, let u = r.url, Paths.sameFolder(u, url) {
                outline.selectRowIndexes([row], byExtendingSelection: false); return
            }
        }
        outline.deselectAll(nil)
    }

    // MARK: Rows

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarRow)?.children.count ?? groups.count
    }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarRow)?.children[index] ?? groups[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? SidebarRow)?.kind == .group }
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? SidebarRow)?.kind == .group }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? SidebarRow)?.kind != .group }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? SidebarRow else { return nil }
        let cell = NSTableCellView()
        let text = NSTextField(labelWithString: row.title)
        text.lineBreakMode = .byTruncatingTail
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        text.centerYAnchor.constraint(equalTo: cell.centerYAnchor).isActive = true
        if row.kind == .group {
            NSLayoutConstraint.activate([text.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                         text.trailingAnchor.constraint(equalTo: cell.trailingAnchor)])
            return cell
        }
        let image = NSImageView()
        image.image = NSImage(systemSymbolName: row.symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        image.contentTintColor = row.kind == .favourite ? .controlAccentColor : .secondaryLabelColor
        image.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(image)
        cell.imageView = image
        NSLayoutConstraint.activate([
            image.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
            image.widthAnchor.constraint(equalToConstant: 20),
            image.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            text.leadingAnchor.constraint(equalTo: image.trailingAnchor, constant: 6)
        ])
        if row.canEject {
            let eject = NSButton(image: NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "Eject") ?? NSImage(),
                                 target: self, action: #selector(ejectClicked(_:)))
            eject.isBordered = false
            eject.contentTintColor = .tertiaryLabelColor
            eject.toolTip = "Eject \(row.title)"
            eject.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(eject)
            NSLayoutConstraint.activate([
                eject.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4),
                eject.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                text.trailingAnchor.constraint(lessThanOrEqualTo: eject.leadingAnchor, constant: -4)
            ])
        } else {
            text.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -2).isActive = true
        }
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing, let row = outline.item(atRow: outline.selectedRow) as? SidebarRow else { return }
        if row.kind == .airDrop {
            let app = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app/Contents/Applications/AirDrop.app")
            NSWorkspace.shared.open(app)
            showSelection(for: shownURL)
        } else if let url = row.url { onOpen?(url) }
    }

    @objc private func ejectClicked(_ sender: NSButton) {
        if let row = outline.item(atRow: outline.row(for: sender)) as? SidebarRow, let url = row.url { FileOps.shared.eject(url) }
    }

    // MARK: Dragging — where the lock takes effect

    /// Returning nil while locked means the drag never starts at all.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard !store.isLocked, let row = item as? SidebarRow, row.kind == .favourite, let path = row.url?.path else { return nil }
        let entry = NSPasteboardItem()
        entry.setString(path, forType: rowType)
        return entry
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let row = item as? SidebarRow else { return [] }
        let isRow = info.draggingPasteboard.availableType(from: [rowType]) != nil
        if row === groups.first && index >= 0 {          // between favourites: changes the sidebar
            if store.isLocked { return [] }
            if isRow { return .move }
            let files = Drop.urls(info)
            guard !files.isEmpty, files.allSatisfy(FileOps.isRealDirectory) else { return [] }
            // Adding a shortcut never touches the folder itself; use whichever operation the source allows.
            let usable: [NSDragOperation] = [.link, .copy, .generic, .move]
            return usable.first { info.draggingSourceOperationMask.contains($0) } ?? []
        }
        if isRow || index != NSOutlineViewDropOnItemIndex { return [] }
        if row.kind == .airDrop { return Drop.urls(info).isEmpty ? [] : .copy }
        guard let url = row.url, row.kind != .group, url != Places.volumesFolder else { return [] }
        return Drop.operation(info, into: url)           // onto a folder: puts files in it, sidebar unchanged
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let row = item as? SidebarRow else { return false }
        if row === groups.first && index >= 0 {
            if let path = info.draggingPasteboard.string(forType: rowType) { return store.move(path, to: index) }
            return store.add(Drop.urls(info).map(\.path), at: index)
        }
        if row.kind == .airDrop {
            let files = Drop.urls(info)
            DispatchQueue.main.async { NSSharingService(named: .sendViaAirDrop)?.perform(withItems: files) }
            return true
        }
        guard let url = row.url else { return false }
        return Drop.perform(info, into: url, window: view.window)
    }

    /// Unlocked only: dropping a favourite outside the window removes it, as in Finder.
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard operation == [], let window = view.window, !window.frame.contains(screenPoint),
              let path = session.draggingPasteboard.string(forType: rowType) else { return }
        store.remove(path)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector, _ object: Any? = nil) {
            let i = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            i.target = self; i.representedObject = object
        }
        if let row = outline.item(atRow: outline.clickedRow) as? SidebarRow, row.kind != .group {
            if row.canEject { add("Eject “\(row.title)”", #selector(ejectFromMenu(_:)), row.url) }
            if let url = row.url, Places.isBin(url) { add("Empty Bin…", #selector(emptyBinFromMenu(_:))) }
            if !store.isLocked {
                if row.kind == .favourite { add("Remove from Sidebar", #selector(removeFromMenu(_:)), row.url) }
                else { add("Hide “\(row.title)” from Sidebar", #selector(hideFromMenu(_:)), row) }
            }
            if !menu.items.isEmpty { menu.addItem(.separator()) }
        }
        add("Customise Sidebar…", #selector(customise(_:)))
        add(store.isLocked ? "Unlock Sidebar" : "Lock Sidebar", #selector(toggleLock(_:)))
    }
    @objc private func hideFromMenu(_ sender: NSMenuItem) {
        if let row = sender.representedObject as? SidebarRow { store.setHidden(row.key, name: row.title, true) }
    }
    @objc private func customise(_ sender: Any?) { SidebarWindow.open() }
    @objc private func ejectFromMenu(_ sender: NSMenuItem) { if let u = sender.representedObject as? URL { FileOps.shared.eject(u) } }
    @objc private func emptyBinFromMenu(_ sender: NSMenuItem) { FileOps.shared.emptyBin() }
    @objc private func removeFromMenu(_ sender: NSMenuItem) { if let u = sender.representedObject as? URL { store.remove(u.path) } }
}
