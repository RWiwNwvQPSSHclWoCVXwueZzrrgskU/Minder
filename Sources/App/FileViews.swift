import AppKit
import QuickLookThumbnailing

/// What a list, icon or column view needs from the pane that owns it.
@MainActor
protocol FileViewHost: AnyObject {
    var location: URL { get }
    var clickMenu: NSMenu { get }
    func children(of folder: URL) -> [FileItem]
    func openItems(_ items: [FileItem])
    func selectionChanged()
    func handleKey(_ event: NSEvent) -> Bool
    func becameActive()
    func renamed(_ item: FileItem, to name: String)
    func sortChanged(_ key: SortKey, ascending: Bool)
    func watchedFoldersChanged()
}

@MainActor
protocol FileView: AnyObject {
    var root: NSView { get }
    var focusView: NSView { get }
    var selection: [FileItem] { get }
    var workingFolder: URL? { get }     // where new items go, if not the pane's own location
    var extraFolders: [URL] { get }     // folders shown besides the pane's own location
    func show(_ items: [FileItem], keepState: Bool)
    func select(_ urls: [URL])
    func beginRename(_ item: FileItem)
    func closeView()                    // called when the view is about to be replaced
}

extension FileView { func closeView() {} }

/// A label that becomes editable on request.
final class NameField: NSTextField, NSTextFieldDelegate {
    private var commit: ((String) -> Void)?
    private var shown = "", cancelled = false

    static func make() -> NameField {
        let f = NameField(labelWithString: "")
        f.lineBreakMode = .byTruncatingMiddle
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        f.translatesAutoresizingMaskIntoConstraints = false
        return f
    }
    func edit(_ item: FileItem, commit: @escaping (String) -> Void) {
        self.commit = commit
        shown = stringValue; cancelled = false
        let name = Naming.toDisplay(item.url.lastPathComponent)
        delegate = self
        isEditable = true
        stringValue = name
        window?.makeFirstResponder(self)
        let stem = Naming.split(name, isDirectory: item.isDirectory && item.isFolder).stem
        currentEditor()?.selectedRange = NSRange(location: 0, length: (stem as NSString).length)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        cancelled = true
        window?.makeFirstResponder(nil)
        return true
    }
    func controlTextDidEndEditing(_ obj: Notification) {
        guard let done = commit else { return }
        commit = nil
        isEditable = false
        let typed = stringValue
        stringValue = shown
        if !cancelled { done(typed) }
    }
}

@MainActor
func tagColor(_ tag: String) -> NSColor {
    switch tag {
    case "Red": return .systemRed
    case "Orange": return .systemOrange
    case "Yellow": return .systemYellow
    case "Green": return .systemGreen
    case "Blue": return .systemBlue
    case "Purple": return .systemPurple
    default: return .systemGray
    }
}

final class FileCell: NSTableCellView {
    let nameField = NameField.make()
    private let icon = NSImageView(), dots = NSTextField(labelWithString: "")

    init(id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        textField = nameField; imageView = icon
        dots.setContentHuggingPriority(.required, for: .horizontal)
        for v in [icon, nameField, dots] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.widthAnchor.constraint(equalToConstant: 18), icon.heightAnchor.constraint(equalToConstant: 18),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameField.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            dots.leadingAnchor.constraint(greaterThanOrEqualTo: nameField.trailingAnchor, constant: 4),
            dots.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            dots.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    func fill(_ item: FileItem, arrow: Bool = false) {
        nameField.stringValue = item.name
        nameField.toolTip = item.name
        icon.image = item.icon
        alphaValue = item.isHiddenFile ? 0.55 : 1
        let text = NSMutableAttributedString(string: "")
        for t in item.tags { text.append(NSAttributedString(string: "●", attributes: [.foregroundColor: tagColor(t), .font: NSFont.systemFont(ofSize: 9)])) }
        if arrow { text.append(NSAttributedString(string: " ›", attributes: [.foregroundColor: NSColor.tertiaryLabelColor])) }
        dots.attributedStringValue = text
    }
}

private let dragMask: NSDragOperation = [.copy, .move, .generic, .link]

/// Right-clicking a row selects it first, as Finder does; right-clicking empty space clears the selection.
@MainActor
private func prepareMenu(_ table: NSTableView, _ event: NSEvent) {
    let row = table.row(at: table.convert(event.locationInWindow, from: nil))
    if row < 0 { table.deselectAll(nil) }
    else if !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
}

// MARK: - List

final class FileOutline: NSOutlineView {
    weak var host: FileViewHost?
    override func keyDown(with event: NSEvent) { if host?.handleKey(event) != true { super.keyDown(with: event) } }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { host?.becameActive() }; return ok }
    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        prepareMenu(self, event); return host?.clickMenu
    }
}

private final class Node: NSObject {
    let item: FileItem
    var children: [Node]?
    init(_ item: FileItem) { self.item = item }
}

final class ListFileView: NSObject, FileView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private weak var host: FileViewHost?
    private let scroll = NSScrollView(), outline = FileOutline()
    private var nodes: [Node] = []
    private var quiet = false

    init(host: FileViewHost, key: SortKey, ascending: Bool) {
        self.host = host
        super.init()
        for (sort, title, width) in [(SortKey.name, "Name", 300.0), (.modified, "Date Modified", 160), (.size, "Size", 80), (.kind, "Kind", 140)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(sort.rawValue))
            c.title = title; c.width = width; c.minWidth = 50
            c.sortDescriptorPrototype = NSSortDescriptor(key: sort.rawValue, ascending: true)
            outline.addTableColumn(c)
            if sort == .name { outline.outlineTableColumn = c; c.minWidth = 140 }
        }
        outline.host = host
        outline.sortDescriptors = [NSSortDescriptor(key: key.rawValue, ascending: ascending)]
        outline.dataSource = self; outline.delegate = self
        outline.allowsMultipleSelection = true
        outline.usesAlternatingRowBackgroundColors = true
        outline.style = .inset
        outline.rowHeight = 24
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.target = self
        outline.doubleAction = #selector(doubleClicked(_:))
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask(dragMask, forLocal: true)
        outline.setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: false)
        scroll.documentView = outline
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
    }

    var root: NSView { scroll }
    var focusView: NSView { outline }
    var selection: [FileItem] { outline.selectedRowIndexes.compactMap { (outline.item(atRow: $0) as? Node)?.item } }
    private var openNodes: [Node] {
        (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? Node }.filter { outline.isItemExpanded($0) }
    }
    var workingFolder: URL? { nil }
    var extraFolders: [URL] { openNodes.map(\.item.url) }

    func show(_ items: [FileItem], keepState: Bool) {
        let expanded = keepState ? Set(openNodes.map(\.item.url.path)) : []
        let selected = keepState ? selection.map(\.url) : []
        let origin = scroll.contentView.bounds.origin
        quiet = true
        let old = nodes                     // NSOutlineView doesn't retain its items
        nodes = items.map(Node.init)
        withExtendedLifetime(old) { outline.reloadData() }
        var row = 0
        while !expanded.isEmpty && row < outline.numberOfRows {
            if let n = outline.item(atRow: row) as? Node, expanded.contains(n.item.url.path) { outline.expandItem(n) }
            row += 1
        }
        quiet = false
        select(selected)
        if keepState { scroll.contentView.scroll(to: origin); scroll.reflectScrolledClipView(scroll.contentView) }
        else if outline.numberOfRows > 0 { outline.scrollRowToVisible(0) }
    }

    func select(_ urls: [URL]) {
        let wanted = Set(urls.map(\.path))
        var rows = IndexSet()
        for r in 0..<outline.numberOfRows where wanted.contains((outline.item(atRow: r) as? Node)?.item.url.path ?? "") { rows.insert(r) }
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        if let first = rows.first { outline.scrollRowToVisible(first) }
    }

    func beginRename(_ item: FileItem) {
        for r in 0..<outline.numberOfRows where (outline.item(atRow: r) as? Node)?.item.url.path == item.url.path {
            let cell = outline.view(atColumn: outline.column(withIdentifier: NSUserInterfaceItemIdentifier("name")), row: r, makeIfNecessary: true) as? FileCell
            cell?.nameField.edit(item) { [weak self] in self?.host?.renamed(item, to: $0) }
            return
        }
    }

    @objc private func doubleClicked(_ sender: Any?) {
        guard outline.clickedRow >= 0 else { return }
        host?.openItems(selection)
    }

    private func kids(_ item: Any?) -> [Node] {
        guard let n = item as? Node else { return nodes }
        if n.children == nil { n.children = (host?.children(of: n.item.url) ?? []).map(Node.init) }
        return n.children ?? []
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { kids(item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let children = kids(item)
        guard children.indices.contains(index) else {
            DispatchQueue.main.async { [weak outlineView] in outlineView?.reloadData() }
            return NSObject()
        }
        return children[index]
    }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.item.isFolder == true }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? Node, let column = tableColumn else { return nil }
        let id = column.identifier
        if id.rawValue == "name" {
            let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? FileCell ?? FileCell(id: id)
            cell.fill(n.item)
            return cell
        }
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? Self.plainCell(id)
        switch id.rawValue {
        case "modified": cell.textField?.stringValue = n.item.dateText
        case "size": cell.textField?.stringValue = n.item.sizeText
        default: cell.textField?.stringValue = n.item.kind
        }
        return cell
    }
    private static func plainCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView(); cell.identifier = id
        let t = NSTextField(labelWithString: "")
        t.textColor = .secondaryLabelColor
        t.lineBreakMode = .byTruncatingTail
        t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        t.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(t); cell.textField = t
        NSLayoutConstraint.activate([t.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                                     t.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                                     t.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) { if !quiet { host?.selectionChanged() } }
    func outlineViewItemDidExpand(_ notification: Notification) { if !quiet { host?.watchedFoldersChanged() } }
    func outlineViewItemDidCollapse(_ notification: Notification) {
        if let n = notification.userInfo?["NSObject"] as? Node {        // read afresh next time
            let old = n.children
            n.children = nil
            withExtendedLifetime(old) { outline.reloadItem(n, reloadChildren: true) }
        }
        if !quiet { host?.watchedFoldersChanged() }
    }
    func outlineView(_ outlineView: NSOutlineView, typeSelectStringFor tableColumn: NSTableColumn?, item: Any) -> String? {
        tableColumn?.identifier.rawValue == "name" ? (item as? Node)?.item.name : nil
    }
    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let d = outlineView.sortDescriptors.first, let k = d.key, let key = SortKey(rawValue: k) else { return }
        host?.sortChanged(key, ascending: d.ascending)
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? { (item as? Node)?.item.url as NSURL? }
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard let host else { return [] }
        if let n = item as? Node, n.item.isFolder {
            outlineView.setDropItem(n, dropChildIndex: NSOutlineViewDropOnItemIndex)
            return Drop.operation(info, into: n.item.url)
        }
        outlineView.setDropItem(nil, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return Drop.operation(info, into: host.location)
    }
    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let host else { return false }
        return Drop.perform(info, into: (item as? Node)?.item.url ?? host.location, window: outlineView.window)
    }
    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        trashIfDroppedOnDock(session, operation)
    }
}

/// Dragging to the Bin in the Dock reports "delete" and leaves the work to us.
@MainActor
private func trashIfDroppedOnDock(_ session: NSDraggingSession, _ operation: NSDragOperation) {
    guard operation == .delete,
          let urls = session.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return }
    FileOps.shared.trash(urls)
}

// MARK: - Icons

final class FileCollection: NSCollectionView {
    weak var host: FileViewHost?
    override func keyDown(with event: NSEvent) { if host?.handleKey(event) != true { super.keyDown(with: event) } }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { host?.becameActive() }; return ok }
    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        if let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            if !selectionIndexPaths.contains(path) { selectionIndexPaths = [path] }
        } else { selectionIndexPaths = [] }
        host?.selectionChanged()
        return host?.clickMenu
    }
}

final class IconCell: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("IconCell")
    private final class Backing: NSView {
        var onDoubleClick: (() -> Void)?
        override func mouseDown(with event: NSEvent) {
            super.mouseDown(with: event)
            if event.clickCount == 2 { onDoubleClick?() }
        }
    }
    let nameField = NameField.make()
    private let picture = NSImageView(), backing = Backing()
    private var item: FileItem?
    private var request: QLThumbnailGenerator.Request?
    var onOpen: ((FileItem) -> Void)?

    override func loadView() {
        backing.wantsLayer = true
        backing.layer?.cornerRadius = 8
        backing.onDoubleClick = { [weak self] in if let self, let i = self.item { self.onOpen?(i) } }
        nameField.alignment = .center
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.translatesAutoresizingMaskIntoConstraints = false
        picture.unregisterDraggedTypes()
        backing.addSubview(picture); backing.addSubview(nameField)
        NSLayoutConstraint.activate([
            picture.topAnchor.constraint(equalTo: backing.topAnchor, constant: 8),
            picture.centerXAnchor.constraint(equalTo: backing.centerXAnchor),
            picture.widthAnchor.constraint(equalToConstant: 72), picture.heightAnchor.constraint(equalToConstant: 72),
            nameField.topAnchor.constraint(equalTo: picture.bottomAnchor, constant: 6),
            nameField.leadingAnchor.constraint(equalTo: backing.leadingAnchor, constant: 4),
            nameField.trailingAnchor.constraint(equalTo: backing.trailingAnchor, constant: -4)
        ])
        view = backing
    }
    func fill(_ item: FileItem) {
        cancelThumbnail()
        self.item = item
        nameField.stringValue = item.name
        nameField.toolTip = item.name
        picture.image = item.icon
        view.alphaValue = item.isHiddenFile ? 0.55 : 1
        guard !item.isDirectory else { return }
        let r = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 72, height: 72), scale: 2, representationTypes: .thumbnail)
        request = r
        let url = item.url
        QLThumbnailGenerator.shared.generateBestRepresentation(for: r) { [weak self] result, _ in
            guard let image = result?.nsImage else { return }
            DispatchQueue.main.async { [weak self] in if let self, self.item?.url == url { self.picture.image = image } }
        }
    }
    private func cancelThumbnail() { if let r = request { QLThumbnailGenerator.shared.cancel(r) }; request = nil }
    override func prepareForReuse() { super.prepareForReuse(); cancelThumbnail(); item = nil }
    override var isSelected: Bool { didSet { paint() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { paint() } }
    private func paint() {
        let on = isSelected || highlightState == .forSelection || highlightState == .asDropTarget
        view.layer?.backgroundColor = on ? NSColor.controlAccentColor.withAlphaComponent(0.35).cgColor : nil
    }
}

class IconFileView: NSObject, FileView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private weak var host: FileViewHost?
    private let scroll = NSScrollView(), grid = FileCollection()
    private var items: [FileItem] = []

    private let isStrip: Bool

    /// `strip` lays the icons out in a single row, for the gallery.
    init(host: FileViewHost, strip: Bool = false) {
        isStrip = strip
        self.host = host
        super.init()
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 112)
        layout.minimumInteritemSpacing = 6; layout.minimumLineSpacing = 8
        let edge: CGFloat = strip ? 6 : 12
        layout.sectionInset = NSEdgeInsets(top: edge, left: 12, bottom: edge, right: 12)
        if strip { layout.scrollDirection = .horizontal }
        grid.host = host
        grid.collectionViewLayout = layout
        grid.isSelectable = true; grid.allowsMultipleSelection = true
        grid.register(IconCell.self, forItemWithIdentifier: IconCell.id)
        grid.dataSource = self; grid.delegate = self
        grid.registerForDraggedTypes([.fileURL])
        grid.setDraggingSourceOperationMask(dragMask, forLocal: true)
        grid.setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: false)
        scroll.documentView = grid
        scroll.hasVerticalScroller = !strip; scroll.hasHorizontalScroller = strip
        scroll.autohidesScrollers = true
    }
    var root: NSView { scroll }
    var focusView: NSView { grid }
    var workingFolder: URL? { nil }
    var extraFolders: [URL] { [] }
    var selection: [FileItem] { grid.selectionIndexPaths.map(\.item).sorted().filter { $0 < items.count }.map { items[$0] } }

    func show(_ items: [FileItem], keepState: Bool) {
        let selected = keepState ? selection.map(\.url) : []
        self.items = items
        grid.reloadData()
        select(selected)
    }
    func select(_ urls: [URL]) {
        let wanted = Set(urls.map(\.path))
        let paths = Set(items.indices.filter { wanted.contains(items[$0].url.path) }.map { IndexPath(item: $0, section: 0) })
        grid.selectionIndexPaths = paths
        if let first = paths.min() { grid.scrollToItems(at: [first], scrollPosition: isStrip ? .nearestVerticalEdge : .nearestHorizontalEdge) }
        selectionMoved()
    }
    func selectionMoved() { host?.selectionChanged() }
    func closeView() {}
    func beginRename(_ item: FileItem) {
        guard let i = items.firstIndex(where: { $0.url.path == item.url.path }) else { return }
        grid.layoutSubtreeIfNeeded()
        (grid.item(at: IndexPath(item: i, section: 0)) as? IconCell)?.nameField.edit(item) { [weak self] in self?.host?.renamed(item, to: $0) }
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: IconCell.id, for: indexPath)
        if let cell = cell as? IconCell, items.indices.contains(indexPath.item) {
            _ = cell.view
            cell.fill(items[indexPath.item])
            cell.onOpen = { [weak self] in self?.host?.openItems([$0]) }
        }
        return cell
    }
    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { selectionMoved() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { selectionMoved() }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard items.indices.contains(indexPath.item) else { return nil }
        return items[indexPath.item].url as NSURL
    }
    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        guard let host else { return [] }
        let i = proposedDropIndexPath.pointee.item
        if proposedDropOperation.pointee == .on, items.indices.contains(i), items[i].isFolder {
            return Drop.operation(draggingInfo, into: items[i].url)
        }
        proposedDropOperation.pointee = .before
        return Drop.operation(draggingInfo, into: host.location)
    }
    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        guard let host else { return false }
        let onFolder = dropOperation == .on && items.indices.contains(indexPath.item) && items[indexPath.item].isFolder
        return Drop.perform(draggingInfo, into: onFolder ? items[indexPath.item].url : host.location, window: collectionView.window)
    }
    func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) {
        trashIfDroppedOnDock(session, operation)
    }
}

// MARK: - Columns

final class FileTable: NSTableView {
    weak var host: FileViewHost?
    var onArrow: ((Int) -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 123 || event.keyCode == 124, event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty {
            onArrow?(event.keyCode == 123 ? -1 : 1); return
        }
        if host?.handleKey(event) != true { super.keyDown(with: event) }
    }
    override func becomeFirstResponder() -> Bool { let ok = super.becomeFirstResponder(); if ok { host?.becameActive() }; return ok }
    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        prepareMenu(self, event); return host?.clickMenu
    }
}

/// One column: a plain table of one folder.
@MainActor
private final class Column {
    let folder: URL
    var items: [FileItem]
    let table = FileTable(), scroll = NSScrollView()
    init(_ folder: URL, _ items: [FileItem]) { self.folder = folder; self.items = items }
}

final class ColumnFileView: NSObject, FileView, NSTableViewDataSource, NSTableViewDelegate {
    private weak var host: FileViewHost?
    private let scroll = NSScrollView(), stack = NSStackView()
    private var columns: [Column] = []
    private var quiet = false
    private var active = 0

    init(host: FileViewHost) {
        self.host = host
        super.init()
        stack.orientation = .horizontal
        stack.spacing = 1
        stack.alignment = .top
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                                     stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                                     stack.heightAnchor.constraint(equalTo: scroll.contentView.heightAnchor)])
    }
    var root: NSView { scroll }
    var focusView: NSView { columns.indices.contains(active) ? columns[active].table : scroll }
    var workingFolder: URL? { columns.indices.contains(active) ? columns[active].folder : nil }
    var extraFolders: [URL] { columns.dropFirst().map(\.folder) }
    /// The deepest column with something selected.
    var selection: [FileItem] {
        guard columns.indices.contains(active) else { return [] }
        let c = columns[active]
        return c.table.selectedRowIndexes.filter { $0 < c.items.count }.map { c.items[$0] }
    }

    func show(_ items: [FileItem], keepState: Bool) {
        let folders = columns.map(\.folder)
        let picks = columns.map { c in c.table.selectedRowIndexes.filter { $0 < c.items.count }.map { c.items[$0].url } }
        let wasActive = active
        let hadFocus = columns.contains { $0.table.window?.firstResponder === $0.table }
        quiet = true
        trim(to: 0)
        guard let host else { return }
        append(host.location, items)
        if keepState && folders.first?.path == host.location.path {
            for i in 0..<folders.count {
                if i > 0 {
                    guard columns[i - 1].items.contains(where: { $0.url.path == folders[i].path }) else { break }
                    append(folders[i], host.children(of: folders[i]))
                }
                pick(picks[i], in: i)
            }
            active = min(wasActive, columns.count - 1)
        } else { active = 0 }
        quiet = false
        if hadFocus { focusView.window?.makeFirstResponder(focusView) }
    }
    func select(_ urls: [URL]) {
        guard let parent = urls.first?.deletingLastPathComponent() else { return }
        if let i = columns.firstIndex(where: { Paths.sameFolder($0.folder, parent) }) { active = i; pick(urls, in: i) }
    }
    private func pick(_ urls: [URL], in i: Int) {
        let c = columns[i], wanted = Set(urls.map(\.path))
        let rows = IndexSet(c.items.indices.filter { wanted.contains(c.items[$0].url.path) })
        c.table.selectRowIndexes(rows, byExtendingSelection: false)
        if let r = rows.first { c.table.scrollRowToVisible(r) }
    }
    func beginRename(_ item: FileItem) {
        for c in columns {
            if let r = c.items.firstIndex(where: { $0.url.path == item.url.path }) {
                (c.table.view(atColumn: 0, row: r, makeIfNecessary: true) as? FileCell)?.nameField.edit(item) { [weak self] in self?.host?.renamed(item, to: $0) }
                return
            }
        }
    }

    private func trim(to count: Int) {
        while columns.count > count { columns.removeLast().scroll.removeFromSuperview() }
    }
    private func append(_ folder: URL, _ items: [FileItem]) {
        let c = Column(folder, items)
        let t = c.table
        t.host = host
        let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("col"))
        tc.resizingMask = .autoresizingMask
        t.addTableColumn(tc)
        t.headerView = nil
        t.rowHeight = 24
        t.style = .inset
        t.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        t.allowsMultipleSelection = true
        t.dataSource = self; t.delegate = self
        t.target = self; t.doubleAction = #selector(doubleClicked(_:))
        t.registerForDraggedTypes([.fileURL])
        t.setDraggingSourceOperationMask(dragMask, forLocal: true)
        t.setDraggingSourceOperationMask([.copy, .move, .generic, .link, .delete], forLocal: false)
        t.onArrow = { [weak self, weak c] in if let self, let c { self.step($0, from: c) } }
        c.scroll.documentView = t
        c.scroll.hasVerticalScroller = true
        c.scroll.autohidesScrollers = true
        c.scroll.translatesAutoresizingMaskIntoConstraints = false
        columns.append(c)
        stack.addArrangedSubview(c.scroll)
        c.scroll.widthAnchor.constraint(equalToConstant: 230).isActive = true
        c.scroll.heightAnchor.constraint(equalTo: stack.heightAnchor).isActive = true
        t.reloadData()
        t.sizeLastColumnToFit()
    }
    private func step(_ by: Int, from c: Column) {
        guard let i = columns.firstIndex(where: { $0 === c }), columns.indices.contains(i + by) else { return }
        let next = columns[i + by]
        next.table.window?.makeFirstResponder(next.table)
        if by > 0 && next.table.selectedRow < 0 && !next.items.isEmpty { next.table.selectRowIndexes([0], byExtendingSelection: false) }
        else { select(at: i + by) }
    }
    /// Shows the selected folder's contents in the next column.
    private func select(at i: Int) {
        active = i
        trim(to: i + 1)
        let chosen = selection
        if chosen.count == 1, chosen[0].isFolder, let host { append(chosen[0].url, host.children(of: chosen[0].url)) }
        let width = CGFloat(columns.count) * 231
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stack.layoutSubtreeIfNeeded()
            self.stack.scrollToVisible(NSRect(x: width - 1, y: 0, width: 1, height: 1))
        }
        host?.selectionChanged()
        host?.watchedFoldersChanged()
    }
    private func column(_ table: NSTableView) -> Column? { columns.first { $0.table === table } }

    @objc private func doubleClicked(_ sender: NSTableView) { if sender.clickedRow >= 0 { host?.openItems(selection) } }

    func numberOfRows(in tableView: NSTableView) -> Int { column(tableView)?.items.count ?? 0 }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let c = column(tableView), c.items.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("col")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? FileCell ?? FileCell(id: id)
        cell.fill(c.items[row], arrow: c.items[row].isFolder)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !quiet, let t = notification.object as? NSTableView, let i = columns.firstIndex(where: { $0.table === t }) else { return }
        // Clearing a column's selection while moving back to its parent isn't a new choice.
        select(at: i)
    }
    func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
        guard let c = column(tableView), c.items.indices.contains(row) else { return nil }
        return c.items[row].name
    }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard let c = column(tableView), c.items.indices.contains(row) else { return nil }
        return c.items[row].url as NSURL
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard let c = column(tableView) else { return [] }
        if dropOperation == .on, c.items.indices.contains(row), c.items[row].isFolder { return Drop.operation(info, into: c.items[row].url) }
        tableView.setDropRow(-1, dropOperation: .on)
        return Drop.operation(info, into: c.folder)
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard let c = column(tableView) else { return false }
        let target = c.items.indices.contains(row) && c.items[row].isFolder ? c.items[row].url : c.folder
        return Drop.perform(info, into: target, window: tableView.window)
    }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        trashIfDroppedOnDock(session, operation)
    }
}
