import AppKit
import Quartz

/// A large preview above a strip of thumbnails.
final class GalleryFileView: IconFileView {
    private let holder = NSView(), caption = NSTextField(labelWithString: "")
    private let preview: QLPreviewView?
    private var shown: String?
    private var turn = 0

    init(host: FileViewHost) {
        preview = QLPreviewView(frame: .zero, style: .normal)
        super.init(host: host, strip: true)
        caption.alignment = .center
        caption.lineBreakMode = .byTruncatingMiddle
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        preview?.shouldCloseWithWindow = false      // closed in closeView instead
        let strip = super.root
        for v in [preview, caption, strip].compactMap({ $0 }) as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; holder.addSubview(v) }
        if let preview {
            NSLayoutConstraint.activate([
                preview.topAnchor.constraint(equalTo: holder.topAnchor, constant: 8),
                preview.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 12), preview.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -12),
                preview.bottomAnchor.constraint(equalTo: caption.topAnchor, constant: -6)
            ])
        }
        NSLayoutConstraint.activate([
            caption.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 12), caption.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -12),
            caption.bottomAnchor.constraint(equalTo: strip.topAnchor, constant: -6),
            strip.leadingAnchor.constraint(equalTo: holder.leadingAnchor), strip.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            strip.bottomAnchor.constraint(equalTo: holder.bottomAnchor), strip.heightAnchor.constraint(equalToConstant: 142)
        ])
    }
    override var root: NSView { holder }

    override func show(_ items: [FileItem], keepState: Bool) {
        shown = nil                                 // the file may have changed since
        super.show(items, keepState: keepState)
        if selection.isEmpty, let first = items.first { select([first.url]) }
    }
    override func selectionMoved() {
        super.selectionMoved()
        let selection = self.selection
        let item = selection.count == 1 ? selection.first : nil
        caption.stringValue = item.map { [$0.name, $0.kind, $0.isDirectory ? "" : $0.sizeText, $0.dateText].filter { !$0.isEmpty }.joined(separator: "   ") }
            ?? (selection.isEmpty ? "" : "\(selection.count) items selected")
        guard item?.url.path != shown || item == nil else { return }
        shown = item?.url.path
        turn += 1
        let mine = turn
        // Holding an arrow key shouldn't load every file on the way past.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self, self.turn == mine else { return }
            self.preview?.previewItem = item.map { $0.url as NSURL }
        }
    }
    override func closeView() { turn += 1; preview?.close() }
}
