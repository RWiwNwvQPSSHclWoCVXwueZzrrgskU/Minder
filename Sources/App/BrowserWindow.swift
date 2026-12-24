import AppKit

/// A window: one sidebar, and one pane, two side by side, or two as tabs.
/// Both panes always exist; the layout decides which can be seen.
@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSSearchFieldDelegate, NSMenuItemValidation {
    static var all: [BrowserWindowController] = []
    private let sidebar = SidebarController()
    private let split = NSSplitViewController()
    private let left: PaneController, right: PaneController
    private let leftItem: NSSplitViewItem, rightItem: NSSplitViewItem
    private var layout = Prefs.layout
    private var active: PaneController
    private var modeControl: NSSegmentedControl?, layoutControl: NSSegmentedControl?, searchItem: NSSearchToolbarItem?

    private var hasTwo: Bool { layout != .single }

    static func open(_ url: URL? = nil, tabbedWith host: NSWindow? = nil) {
        let c = BrowserWindowController(url)
        all.append(c)
        guard let window = c.window else { return }
        if let host { host.addTabbedWindow(window, ordered: .above) }
        window.makeKeyAndOrderFront(nil)
        c.active.focus()
        DispatchQueue.main.async { c.evenPanes() }
    }

    static func go(_ url: URL) {
        if all.isEmpty { return open(url) }
        guard let c = all.first(where: { $0.window?.isMainWindow == true }) ?? all.last else { return }
        c.window?.makeKeyAndOrderFront(nil)
        c.active.navigate(url)
        c.active.focus()
    }
    /// Shows an item in the active pane of the frontmost window.
    static func reveal(_ url: URL) {
        if all.isEmpty { open(url.deletingLastPathComponent()) }
        guard let c = all.first(where: { $0.window?.isMainWindow == true }) ?? all.last else { return }
        c.window?.makeKeyAndOrderFront(nil)
        c.active.reveal(url)
        c.active.focus()
    }

    private init(_ url: URL?) {
        func last(_ slot: String, _ fallback: URL) -> URL {
            guard let p = Prefs.string("\(slot).folder"), FileManager.default.fileExists(atPath: p) else { return fallback }
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        left = PaneController(slot: "left", start: url ?? last("left", Places.home))
        right = PaneController(slot: "right", start: last("right", Places.home.appendingPathComponent("Downloads", isDirectory: true)))
        rightItem = NSSplitViewItem(viewController: right)
        active = left

        let side = NSSplitViewItem(sidebarWithViewController: sidebar)
        side.minimumThickness = 170; side.maximumThickness = 340
        leftItem = NSSplitViewItem(viewController: left)
        for i in [leftItem, rightItem] { i.minimumThickness = 260; i.holdingPriority = NSLayoutConstraint.Priority(251) }
        side.holdingPriority = NSLayoutConstraint.Priority(300)          // the sidebar keeps its width; the folders share the rest
        leftItem.canCollapse = false; rightItem.canCollapse = false      // only the layout hides them
        split.addSplitViewItem(side); split.addSplitViewItem(leftItem); split.addSplitViewItem(rightItem)

        let window = NSWindow(contentViewController: split)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.setContentSize(NSSize(width: 1180, height: 700))
        window.minSize = NSSize(width: 560, height: 360)
        window.tabbingIdentifier = "browser"
        window.toolbarStyle = .unified
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.center()
        if Self.all.isEmpty { window.setFrameAutosaveName("Browser") }

        _ = left.view; _ = right.view            // a collapsed pane still needs to be ready for commands
        for pane in [left, right] {
            pane.onActivate = { [weak self] in self?.activate($0) }
            pane.onChange = { [weak self] in self?.paneChanged($0) }
            pane.otherPane = { [weak self, weak pane] in
                guard let self, let pane, self.hasTwo else { return nil }
                return pane === self.left ? self.right : self.left
            }
            pane.switchTo = { [weak self] in self?.activate($0); $0.focus() }
            pane.tabs.folder = { [weak self] in $0 == 0 ? self?.left.location : self?.right.location }
            pane.tabs.picked = { [weak self] in
                guard let self else { return }
                let chosen = $0 == 0 ? self.left : self.right
                self.activate(chosen)
                chosen.focus()
            }
            pane.closeTab = { [weak self] in self?.closeTab($0) }
            pane.openTab = { [weak self] in Self.open($0, tabbedWith: self?.window) }
        }
        sidebar.onOpen = { [weak self] in
            guard let self else { return }
            self.active.navigate($0)
            self.active.focus()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(sidesResized(_:)), name: NSSplitView.didResizeSubviewsNotification, object: split.splitView)
        let toolbar = NSToolbar(identifier: "browser")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        applyLayout()
        activate(left)
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    private func activate(_ pane: PaneController) {
        active = pane
        if layout == .tabs { showOnly(pane) }
        for p in [left, right] { p.setActive(p === pane, showStrip: layout == .panes) }
        paneChanged(pane)
        if searchItem?.searchField.currentEditor() == nil { searchItem?.searchField.stringValue = pane.searchText }
    }
    private func paneChanged(_ pane: PaneController) {
        Prefs.set(pane.location.path, "\(pane === left ? "left" : "right").folder")
        let titles = [left, right].map { Places.displayName($0.location) }
        for p in [left, right] { p.showTabs(titles, selected: active === left ? 0 : 1) }
        guard pane === active else { return }
        window?.title = Places.displayName(pane.location)
        window?.representedURL = pane.location
        sidebar.showSelection(for: pane.location)
        modeControl?.selectedSegment = ViewMode.order.firstIndex(of: pane.mode) ?? 1
        if pane.searchText.isEmpty, searchItem?.searchField.currentEditor() == nil { searchItem?.searchField.stringValue = "" }
    }

    /// Commands reach the active pane even when the sidebar or toolbar has the focus.
    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
        active.responds(to: action) ? active : super.supplementalTarget(forAction: action, sender: sender)
    }

    // MARK: Commands

    @objc func showOnePane(_ sender: Any?) { setLayout(.single) }
    @objc func showTwoPanes(_ sender: Any?) { setLayout(.panes) }
    @objc func showTwoTabs(_ sender: Any?) { setLayout(.tabs) }
    @objc private func layoutPicked(_ sender: NSSegmentedControl) {
        guard WindowLayout.allCases.indices.contains(sender.selectedSegment) else { return }
        setLayout(WindowLayout.allCases[sender.selectedSegment])
    }

    /// The way Minder first looks: the sidebar, and two lists side by side at the same
    /// width. The folders you have open stay open.
    @objc func resetView(_ sender: Any?) {
        split.splitViewItems.first?.isCollapsed = false
        left.resetView(); right.resetView()
        setLayout(.panes)
        activate(active)
        active.focus()
        DispatchQueue.main.async { [weak self] in self?.evenPanes() }
    }

    /// The x on a tab: that folder goes away and the other one fills the window.
    private func closeTab(_ index: Int) {
        guard layout == .tabs else { return }
        let kept = index == 0 ? right : left
        activate(kept)
        if kept === right { left.setMode(right.mode) }
        setLayout(.single)
    }

    private func setLayout(_ new: WindowLayout) {
        layoutControl?.selectedSegment = WindowLayout.allCases.firstIndex(of: new) ?? 1
        guard new != layout else { return }
        var front = active
        if new == .single && active === right {     // keep looking at what you were looking at
            left.navigate(right.location)
            front = left
        }
        layout = new
        Prefs.layout = new
        applyLayout()
        activate(front)
        front.focus()
        DispatchQueue.main.async { [weak self] in self?.evenPanes() }
    }
    private func applyLayout() {
        if layout != .panes { sameWidth?.isActive = false; sameWidth = nil }     // before a side is hidden
        left.setLayout(layout); right.setLayout(layout)
        switch layout {
        case .single: showOnly(left)
        case .panes: leftItem.isCollapsed = false; rightItem.isCollapsed = false
        case .tabs: showOnly(active)
        }
    }
    private func showOnly(_ pane: PaneController) {
        // Show before hiding, so there's never a moment with neither.
        let (shown, hidden) = pane === left ? (leftItem, rightItem) : (rightItem, leftItem)
        if shown.isCollapsed { shown.isCollapsed = false }
        if !hidden.isCollapsed { hidden.isCollapsed = true }
    }
    /// Makes both sides the same width, and keeps them so until you drag the line between them.
    private func evenPanes() {
        sameWidth?.isActive = false
        sameWidth = nil
        let whole = split.splitView
        guard layout == .panes, left.view.isDescendant(of: whole), right.view.isDescendant(of: whole) else { return }
        let rule = left.view.widthAnchor.constraint(equalTo: right.view.widthAnchor)
        rule.priority = NSLayoutConstraint.Priority(400)        // stronger than what a side would like, weaker than a drag
        rule.isActive = true
        sameWidth = rule
        whole.layoutSubtreeIfNeeded()
    }
    private var sameWidth: NSLayoutConstraint?
    @objc private func sidesResized(_ note: Notification) {
        guard let rule = sameWidth, let window, !window.inLiveResize, NSEvent.pressedMouseButtons & 1 != 0,
              NSApp.currentEvent?.type == .leftMouseDragged else { return }
        // The first line is the sidebar's. Only the one in the middle changes this.
        if let line = note.userInfo?["NSSplitViewDividerIndex"] as? Int, line != 1 { return }
        rule.isActive = false
        sameWidth = nil
    }
    @objc func swapPanes(_ sender: Any?) {
        let (a, b) = (left.location, right.location)
        left.navigate(b); right.navigate(a)
    }
    @objc func saveLayout(_ sender: Any?) {
        guard let (name, _) = Ask.name("Save this layout", suggestion: "\(Places.displayName(left.location)) and \(Places.displayName(right.location))") else { return }
        let new = SavedLayout(name: name, left: SavedStore.place(left.location), right: SavedStore.place(right.location), layout: layout.rawValue,
                              leftMode: left.mode.rawValue, rightMode: right.mode.rawValue)
        SavedStore.shared.change { $0.layouts.append(new) }
    }
    @objc func saveSync(_ sender: Any?) {
        guard CompareWindow.canCompare(left.location, right.location) else { return }
        _ = SavedStore.shared.saveSync(left.location, right.location, direction: .toRight, contents: false)
    }
    /// Opens a saved layout in the frontmost window.
    static func open(_ saved: SavedLayout, _ l: URL, _ r: URL) {
        if all.isEmpty { open(l) }
        guard let c = all.first(where: { $0.window?.isMainWindow == true }) ?? all.last else { return }
        c.window?.makeKeyAndOrderFront(nil)
        c.setLayout(WindowLayout(rawValue: saved.layout) ?? .panes)
        c.left.navigate(l); c.right.navigate(r)
        c.left.setMode(ViewMode(rawValue: saved.leftMode) ?? .list); c.right.setMode(ViewMode(rawValue: saved.rightMode) ?? .list)
        c.activate(c.left); c.left.focus()
    }
    @objc func comparePanes(_ sender: Any?) { CompareWindow.open(left.location, right.location) }
    @objc func findDuplicates(_ sender: Any?) {
        let picked = active.selection.filter(\.isFolder).map(\.url)
        DuplicatesWindow.open(picked.isEmpty ? [active.location] : picked)
    }
    @objc func diskSpace(_ sender: Any?) {
        let folder = active.selection.first(where: \.isFolder)?.url ?? active.location
        SpaceWindow.open(Paths.sameFolder(folder, Places.volumesFolder) ? URL(fileURLWithPath: "/", isDirectory: true) : folder)
    }
    @objc func customiseSidebar(_ sender: Any?) { SidebarWindow.open() }
    @objc func toggleSidebarLock(_ sender: Any?) { Prefs.sidebar.isLocked.toggle() }
    @objc func toggleHidden(_ sender: Any?) { Prefs.showHidden.toggle(); reloadAll() }
    @objc func toggleFoldersFirst(_ sender: Any?) { Prefs.foldersFirst.toggle(); reloadAll() }
    private func reloadAll() { for c in Self.all { c.left.reload(); c.right.reload() } }
    @objc override func newWindowForTab(_ sender: Any?) { Self.open(Places.home, tabbedWith: window) }
    @objc func find(_ sender: Any?) { searchItem?.beginSearchInteraction() }
    @objc private func modePicked(_ sender: NSSegmentedControl) {
        guard ViewMode.order.indices.contains(sender.selectedSegment) else { return }
        active.setMode(ViewMode.order[sender.selectedSegment])
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(showOnePane(_:)): item.state = layout == .single ? .on : .off
        case #selector(showTwoPanes(_:)): item.state = layout == .panes ? .on : .off
        case #selector(showTwoTabs(_:)): item.state = layout == .tabs ? .on : .off
        case #selector(swapPanes(_:)): item.title = layout == .tabs ? "Swap Tabs" : "Swap Panes"; return hasTwo
        case #selector(saveSync(_:)), #selector(saveLayout(_:)): return hasTwo
        case #selector(comparePanes(_:)): item.title = layout == .tabs ? "Compare Tabs…" : "Compare Panes…"; return hasTwo
        case #selector(toggleSidebarLock(_:)): item.title = Prefs.sidebar.isLocked ? "Unlock Sidebar" : "Lock Sidebar"
        case #selector(toggleHidden(_:)): item.title = Prefs.showHidden ? "Hide Hidden Files" : "Show Hidden Files"
        case #selector(toggleFoldersFirst(_:)): item.state = Prefs.foldersFirst ? .on : .off
        default: break
        }
        return true
    }

    // MARK: Search field

    func controlTextDidChange(_ obj: Notification) {
        if let f = obj.object as? NSSearchField { active.setSearch(f.stringValue) }
    }

    // MARK: Window

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { FileOps.shared.undo }
    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self)
        left.tearDown(); right.tearDown()
        Self.all.removeAll { $0 === self }
    }

    // MARK: Toolbar

    private static let modes = NSToolbarItem.Identifier("modes"), panes = NSToolbarItem.Identifier("panes"), savedID = NSToolbarItem.Identifier("saved")
    private static let folder = NSToolbarItem.Identifier("folder"), shareID = NSToolbarItem.Identifier("share"), searchID = NSToolbarItem.Identifier("search")
    private static let resetID = NSToolbarItem.Identifier("resetView")

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .flexibleSpace, Self.modes, Self.panes, Self.resetID, Self.savedID, Self.folder, Self.shareID, Self.searchID]
    }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(toolbar) }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        func image(_ s: String, _ d: String) -> NSImage { NSImage(systemSymbolName: s, accessibilityDescription: d) ?? NSImage() }
        switch id {
        case Self.searchID:
            let i = NSSearchToolbarItem(itemIdentifier: id)
            i.searchField.delegate = self
            i.searchField.placeholderString = "Search this folder"
            searchItem = i
            return i
        case Self.modes:
            let i = NSToolbarItem(itemIdentifier: id)
            let s = NSSegmentedControl(images: [image("square.grid.2x2", "Icons"), image("list.bullet", "List"), image("rectangle.split.3x1", "Columns"), image("squares.below.rectangle", "Gallery")],
                                       trackingMode: .selectOne, target: self, action: #selector(modePicked(_:)))
            s.selectedSegment = ViewMode.order.firstIndex(of: active.mode) ?? 1
            modeControl = s
            i.view = s; i.label = "View"
            return i
        case Self.panes:
            let i = NSToolbarItem(itemIdentifier: id)
            let s = NSSegmentedControl(images: [image("rectangle", "One pane"), image("rectangle.split.2x1", "Two panes"), image("rectangle.stack", "Two tabs")],
                                       trackingMode: .selectOne, target: self, action: #selector(layoutPicked(_:)))
            for (n, tip) in ["One pane", "Two panes side by side", "Two tabs"].enumerated() { s.setToolTip(tip, forSegment: n) }
            s.selectedSegment = WindowLayout.allCases.firstIndex(of: layout) ?? 1
            layoutControl = s
            i.view = s; i.label = "Layout"
            return i
        case Self.resetID:
            let i = NSToolbarItem(itemIdentifier: id)
            i.image = image("arrow.counterclockwise", "Reset view")
            i.label = "Reset View"; i.toolTip = "Reset the view: two lists side by side. Your folders stay open."
            i.isBordered = true
            i.target = self; i.action = #selector(resetView(_:))
            return i
        case Self.savedID:
            let i = NSMenuToolbarItem(itemIdentifier: id)
            i.image = image("star", "Saved layouts and syncs")
            i.label = "Saved"; i.toolTip = "Saved layouts and syncs"
            i.menu = SavedStore.menu()
            i.showsIndicator = true
            return i
        case Self.folder, Self.shareID:
            let i = NSToolbarItem(itemIdentifier: id)
            let isFolder = id == Self.folder
            i.image = isFolder ? image("folder.badge.plus", "New folder") : image("square.and.arrow.up", "Share")
            i.label = isFolder ? "New Folder" : "Share"; i.toolTip = i.label
            i.isBordered = true
            i.target = self
            i.action = isFolder ? #selector(toolbarNewFolder(_:)) : #selector(toolbarShare(_:))
            return i
        default: return nil
        }
    }
    @objc private func toolbarNewFolder(_ sender: Any?) { active.newFolder(sender) }
    @objc private func toolbarShare(_ sender: Any?) { active.share(sender) }
}
