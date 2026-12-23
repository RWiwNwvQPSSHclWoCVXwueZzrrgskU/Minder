// Name Fixer's window, almost as it is in Name Fixer 1.1.
import SwiftUI
import AppKit

struct NameFixerView: View {
    @EnvironmentObject var model: NameFixerModel

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            optionsBar
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .alert("Nothing was changed", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var toolbar: some View {
        HStack {
            Button("Choose Folder\u{2026}") { model.chooseFolder() }.disabled(model.scanning)
            Button("Scan Again") { model.startScan() }.disabled(model.roots.isEmpty || model.scanning)
            Text(model.roots.count == 1 ? model.roots[0] : "\(model.roots.count) items").foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Undo Last Rename") { model.undo() }.disabled(model.history.isEmpty || model.cooling || model.scanning)
            if let copy = model.copyNow {
                Button("Copy Now") { copy(model.roots) }.disabled(model.scanning)
                    .help("Starts the copy that is waiting, with the names as they are now")
            }
        }
        .padding(12)
    }

    private var optionsBar: some View {
        HStack {
            Toggle("Check Windows rules too", isOn: $model.options.windows)
            Text("Folder on the new drive (optional):").padding(.leading, 12)
            TextField("e.g. Music", text: $model.options.destination).textFieldStyle(.roundedBorder).frame(width: 160)
            if !model.roots.isEmpty && model.options != model.scanned {
                Text("Click Scan Again to apply").foregroundColor(.orange)
            }
            Spacer()
        }
        .font(.callout)
        .disabled(model.scanning)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    @ViewBuilder private var content: some View {
        if model.scanning {
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading names\u{2026} \(model.counted.formatted()) so far")
            }
        } else if model.roots.isEmpty {
            VStack(spacing: 8) {
                Text("Choose a folder or drive to check").font(.title2)
                Text("Scanning only reads names. Each rename waits for you to click Approve.").foregroundColor(.secondary)
            }
        } else if model.pending.isEmpty {
            VStack(spacing: 8) {
                Text(model.skipped.isEmpty ? "No problem names left" : "Only skipped items are left").font(.title2)
                Text("Click Scan Again to confirm against the drive.").foregroundColor(.secondary)
            }
        } else {
            HSplitView {
                List(selection: $model.selection) {
                    ForEach(model.pending) { item in
                        HStack {
                            Image(systemName: item.isFolder ? "folder" : "doc")
                            Text(finderName(item.name)).lineLimit(1).truncationMode(.middle)
                        }
                        .tag(item.id)
                    }
                }
                .frame(minWidth: 260, idealWidth: 320)
                Group {
                    if let item = model.current {
                        NameFixerDetail(item: item).id(item.id)
                    } else {
                        Text("Select an item").foregroundColor(.secondary)
                    }
                }
                .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 16) {
            Text("\(model.pending.count) to review")
            Text("\(model.history.count) renamed")
            Text("\(model.skipped.count) skipped")
            if !model.skipped.isEmpty { Button("Bring Back Skipped") { model.bringBackSkipped() }.controlSize(.small) }
            Spacer()
            if model.packages > 0 { Text("\(model.packages) apps or libraries not opened").foregroundColor(.secondary) }
            if !model.unreadable.isEmpty {
                Text("\(model.unreadable.count) folders could not be read")
                    .foregroundColor(.red).help(model.unreadable.joined(separator: "\n"))
            }
            Text(model.summary).foregroundColor(.secondary)
        }
        .font(.callout)
        .padding(10)
    }
}

struct NameFixerDetail: View {
    @EnvironmentObject var model: NameFixerModel
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.isFolder ? "Folder" : "File").font(.headline)
                ForEach(item.issues, id: \.self) { Text($0.rawValue).foregroundColor(.orange) }
                if let note = item.note { Text(note).fixedSize(horizontal: false, vertical: true) }
            }
            field("Location", model.location(item))
            // Brackets make trailing spaces visible.
            field("Current name", "[" + finderName(item.name) + "]")
            VStack(alignment: .leading, spacing: 4) {
                Text("New name (you can edit this)").font(.callout).foregroundColor(.secondary)
                TextField("New name", text: $model.draft).textFieldStyle(.roundedBorder)
                Text(model.why ?? " ").font(.callout).foregroundColor(.red)
            }
            HStack {
                Button("Show in Mfinder") {
                    BrowserWindowController.reveal(URL(fileURLWithPath: item.path))
                }
                if model.canGoUp { Button("Shorten Folder Above Instead\u{2026}") { model.showFolderAbove() } }
                Spacer()
                Button("Skip") { model.skip() }.disabled(model.cooling)
                Button("Approve Rename") { model.approve(newName: model.draft) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.why != nil || model.cooling)
            }
            Spacer()
        }
        .padding(20)
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.callout).foregroundColor(.secondary)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}
