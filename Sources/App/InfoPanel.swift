import AppKit

@MainActor
final class InfoPanel: NSObject, NSWindowDelegate {
    private static var open: [InfoPanel] = []
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 300), styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
    private let item: FileItem
    private let sizeField = NSTextField(labelWithString: "Calculating…")
    private let lock = NSButton(checkboxWithTitle: "Locked", target: nil, action: nil)

    static func show(_ item: FileItem) { open.append(InfoPanel(item)) }

    private init(_ item: FileItem) {
        self.item = item
        super.init()
        let attributes = (try? FileManager.default.attributesOfItem(atPath: item.url.path)) ?? [:]
        let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let letters = zip([256, 128, 64, 32, 16, 8, 4, 2, 1], "rwxrwxrwx").map { mode & $0 != 0 ? String($1) : "-" }.joined()
        let f = DateFormatter(); f.dateStyle = .long; f.timeStyle = .short
        func date(_ k: FileAttributeKey) -> String { (attributes[k] as? Date).map(f.string(from:)) ?? "--" }

        let icon = NSImageView(image: item.icon)
        icon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let title = NSTextField(wrappingLabelWithString: item.name)
        title.font = .boldSystemFont(ofSize: 13)
        let head = NSStackView(views: [icon, title])

        let rows: [(String, NSTextField)] = [
            ("Kind", NSTextField(wrappingLabelWithString: item.kind)), ("Size", sizeField),
            ("Where", NSTextField(wrappingLabelWithString: item.url.deletingLastPathComponent().path)),
            ("Created", NSTextField(labelWithString: date(.creationDate))), ("Modified", NSTextField(labelWithString: date(.modificationDate))),
            ("Tags", NSTextField(wrappingLabelWithString: item.tags.isEmpty ? "None" : item.tags.joined(separator: ", "))),
            ("Owner", NSTextField(labelWithString: attributes[.ownerAccountName] as? String ?? "--")), ("Access", NSTextField(labelWithString: letters))
        ]
        let grid = NSGridView(views: rows.map { name, value in
            let label = NSTextField(labelWithString: name); label.textColor = .secondaryLabelColor
            value.isSelectable = true
            value.preferredMaxLayoutWidth = 220
            return [label, value]
        })
        grid.column(at: 0).xPlacement = .trailing
        lock.state = attributes[.immutable] as? Bool == true ? .on : .off
        lock.target = self; lock.action = #selector(toggleLock(_:))

        let stack = NSStackView(views: [head, grid, lock])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        panel.contentView = stack
        stack.widthAnchor.constraint(equalToConstant: 340).isActive = true
        panel.title = item.name + " Info"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        measure()
    }

    private func measure() {
        if let s = item.size { return sizeField.stringValue = ByteCountFormatter.string(fromByteCount: s, countStyle: .file) }
        let url = item.url
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var total: Int64 = 0, count = 0
            let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) { _, _ in true }
            while let u = walk?.nextObject() as? URL { count += 1; total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
            let text = "\(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) for \(count) items"
            DispatchQueue.main.async { [weak self] in self?.sizeField.stringValue = text }
        }
    }
    @objc private func toggleLock(_ sender: Any?) {
        do { try FileManager.default.setAttributes([.immutable: lock.state == .on], ofItemAtPath: item.url.path) }
        catch { lock.state = lock.state == .on ? .off : .on; FileOps.shared.show(error) }
    }
    func windowWillClose(_ notification: Notification) { Self.open.removeAll { $0 === self } }
}
