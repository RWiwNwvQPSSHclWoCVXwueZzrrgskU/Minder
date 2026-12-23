import AppKit

/// The two tabs at the top of the window. Click one to switch. Files can be dropped
/// on a tab to put them in its folder.
final class TabStrip: NSSegmentedControl {
    var picked: ((Int) -> Void)?
    var folder: ((Int) -> URL?)?

    static func make() -> TabStrip {
        let t = TabStrip(labels: ["", ""], trackingMode: .selectOne, target: nil, action: nil)
        t.segmentDistribution = .fillEqually
        t.target = t
        t.action = #selector(TabStrip.clicked(_:))
        t.registerForDraggedTypes([.fileURL])
        t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return t
    }
    func show(_ titles: [String], selected: Int) {
        for (i, title) in titles.enumerated() {
            setLabel(title, forSegment: i)
            setToolTip(folder?(i)?.path, forSegment: i)
        }
        selectedSegment = selected
    }
    @objc private func clicked(_ sender: Any?) { picked?(selectedSegment) }

    private func folderUnder(_ info: NSDraggingInfo) -> URL? {
        folder?(convert(info.draggingLocation, from: nil).x < bounds.midX ? 0 : 1)
    }
    private func check(_ info: NSDraggingInfo) -> NSDragOperation {
        folderUnder(info).map { Drop.operation(info, into: $0) } ?? []
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { check(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { check(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = folderUnder(sender) else { return false }
        return Drop.perform(sender, into: url, window: window)
    }
}
