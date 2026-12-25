import QuickLook
import SwiftUI

/// The large part of the window: what changed in the chosen moment.
struct DetailView: View {
    @ObservedObject var model: Model
    @State private var showGaps = false

    var body: some View {
        VStack(spacing: 0) {
            if let p = model.problem { banner(.red, "exclamationmark.triangle.fill", p) {} }
            if model.config.paused { banner(.orange, "pause.circle.fill", "Paused. Changes are not being recorded.") { Button("Resume") { model.togglePause() } } }
            if model.slow, model.waiting { banner(.orange, "hourglass", "Not protecting yet. If macOS asks for access to your folders, click Allow.") {} }
            if let gaps = model.gaps {
                notice(gaps) { Button("Show…") { showGaps = true }.popover(isPresented: $showGaps) { GapsView(model: model) } }
            }
            if let t = model.trimmed { notice("Old history was deleted \(Calendar.current.isDateInToday(t) ? "at " + t.formatted(date: .omitted, time: .shortened) : "on " + t.formatted(date: .abbreviated, time: .shortened)), because the disk was almost full.") { Button("OK") { model.seenTrimmed() } } }
            if let f = model.free { notice("Only \(Model.size(f)) free. Old history may be deleted to make room.") { Button("Free Up Space…") { Model.openStorage() }.help(Model.spaceMeaning) } }
            if !model.startsAtLogin { notice("Protection stops when you restart.") { Button("Open at Login") { model.setLogin(true) } } }
            detail
        }.sheet(isPresented: $model.showFolders) { FoldersView(model: model) }
            .dropDestination(for: URL.self) { urls, _ in model.add(urls.map(\.path)); model.showFolders = true; return true }
            .quickLookPreview($model.preview, in: model.previews)
    }
    /// Something worth knowing that is not an emergency.
    func notice(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack { Image(systemName: "info.circle").foregroundStyle(.orange); Text(text).font(.callout); Spacer(); button().controlSize(.small) }.padding(.horizontal, 16).padding(.vertical, 6)
            Divider()
        }
    }

    @ViewBuilder var detail: some View {
        VStack(spacing: 0) {
            if let e = model.error { banner(.red, "exclamationmark.triangle.fill", e) {} }
            if let r = model.report { outcome(r) }
            if model.lines.isEmpty {
                if model.waiting { ProgressView("Looking at your folders…").frame(maxWidth: .infinity, maxHeight: .infinity) } else { VStack(spacing: 8) {
                    Image(systemName: "checkmark.shield").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text(model.moments.isEmpty ? "All quiet. Changes will appear here." : "Choose a moment on the left.").quiet()
                }.frame(maxWidth: .infinity, maxHeight: .infinity) }
            } else {
                if !model.pending.isEmpty { Text(headline(model.pending.map(\.change))).font(.title3.weight(.semibold)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 12) }
                if let c = model.culprit { Text(c.words).font(.callout).quiet().lineLimit(2).textSelection(.enabled).help(c.command + "\nin " + pretty(c.folder)).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 4) }
                if let n = model.trashed { Text(n == 1 ? "The file was moved to the Trash." : "\(n) files were moved to the Trash.").font(.callout).quiet().frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.top, 4) }
                List(model.groups) { g in
                    if g.lines.count == 1 { row(g.lines[0]) } else {
                        groupRow(g)
                        if model.expanded.contains(g.id) { ForEach(g.lines) { row($0).padding(.leading, 28) } }
                    }
                }.listStyle(.inset)
                Divider(); footer
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder func outcome(_ r: Report) -> some View {
        if let why = r.stopped { banner(.orange, "externaldrive.badge.exclamationmark", why) {} }
        else if r.undoing { banner(.blue, "arrow.uturn.forward.circle.fill", "Restore undone. The files are as they were before it.") {} }
        else if r.files > 0 { banner(.green, "checkmark.circle.fill", (model.pending.isEmpty ? "Everything is back. " : "") + "\(r.files) change\(r.files == 1 ? "" : "s") reversed.") { if model.canUndoRestore { Button("Undo Restore") { model.undoRestore() } } } }
        if !r.newer.isEmpty {
            banner(.orange, "hand.raised.fill", r.newer.count == 1 ? "1 file was left alone because it changed again later." : "\(r.newer.count) files were left alone because they changed again later.") {
                if !r.undoing { Button(r.newer.count == 1 ? "Replace It Too" : "Replace Them Too") { model.restore(replaceNewer: true) }.help("Your current versions are saved first.") }
            }
        }
        if let f = r.failed.first { banner(.red, "exclamationmark.triangle.fill", "Could not restore \(f)" + (r.failed.count > 1 ? " and \(r.failed.count - 1) more" : "")) {} }
    }
    func banner(_ color: Color, _ icon: String, _ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack { Image(systemName: icon).foregroundStyle(color); Text(text).font(.headline); Spacer(); button() }
            .padding(.horizontal, 16).padding(.vertical, 10).background(color.opacity(0.13))
    }

    func short(_ path: String) -> String { shortened(path, model.info?.folders ?? []) }

    /// Every row has the same columns: check box, icon, name, what happened, and one small button at the end.
    func columns(_ on: Binding<Bool>, done: Bool, check: String, _ look: (icon: String, color: Color, word: String), _ title: String, _ subtitle: String,
                 @ViewBuilder status: () -> some View, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 10) {
            Toggle("", isOn: on).labelsHidden().disabled(done).accessibilityLabel(check)
            Image(systemName: look.icon).foregroundStyle(done ? .secondary : look.color).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(subtitle).font(.caption).quiet().lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            status().lineLimit(1)
            HStack { button() }.buttonStyle(.borderless).frame(width: 22)
        }.padding(.vertical, 3).alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    func groupRow(_ g: Model.Group) -> some View {
        let lines = g.lines, c = lines[0].change, ids = Set(lines.filter { $0.state != .restored }.map(\.id)), done = ids.isEmpty, l = look(c), open = model.expanded.contains(g.id)
        let toggle = { if open { model.expanded.remove(g.id) } else { model.expanded.insert(g.id) } }
        return columns(Binding(get: { !done && ids.isSubset(of: model.chosen) }, set: { if $0 { model.chosen.formUnion(ids) } else { model.chosen.subtract(ids) } }),
                       done: done, check: "Select these \(lines.count) files", l, "\(lines.count) files in \(lastName(parent(c.path)))",
                       "\(lastName(c.from ?? c.path)), \(lastName(lines[1].change.from ?? lines[1].change.path)) …") {
            if done { restoredMark } else { Text(l.word) }
        } button: {
            Button(action: toggle) { Image(systemName: open ? "chevron.down" : "chevron.right").fontWeight(.semibold) }
                .help(open ? "Hide the files" : "Show the files").accessibilityLabel(open ? "Hide the files" : "Show the files")
        }.contentShape(Rectangle()).onTapGesture(perform: toggle).contextMenu { stopItem(c) }
    }

    /// Status words are in the normal text color, only the icon is colored: green or orange letters are too faint to read.
    var restoredMark: some View { Label { Text("Restored") } icon: { Image(systemName: "checkmark").foregroundStyle(.green) } }

    func look(_ c: Change) -> (icon: String, color: Color, word: String) {
        let folder = c.isFolder ? " folder" : ""
        return switch c.kind {
        case .deleted: ("trash.fill", .red, "Deleted" + folder)
        case .created: ("plus.circle.fill", .green, "New" + folder)
        case .edited: ("pencil.circle.fill", .orange, c.detail.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Edited")
        case .moved: ("arrow.right.circle.fill", .blue, (parent(c.from!) == parent(c.path) ? "Renamed" : "Moved") + folder)
        }
    }

    func row(_ line: Model.Line) -> some View {
        let c = line.change, look = look(c)
        let renamed = c.kind == .moved && parent(c.from!) == parent(c.path)
        let place = c.kind == .moved ? (renamed ? "was \(lastName(c.from!))" : "now in \(short(parent(c.path))), was \(short(c.from!))") : short(parent(c.path))
        return columns(Binding(get: { model.chosen.contains(line.id) }, set: { if $0 { model.chosen.insert(line.id) } else { model.chosen.remove(line.id) } }),
                       done: line.state == .restored, check: "Select \(lastName(c.path))", look, lastName(c.path), place + (c.whole ? " · \(c.files) file\(c.files == 1 ? "" : "s")" : "")) {
            switch line.state {
            case .restored: restoredMark
            case .newer: Label { Text("Changed again since") } icon: { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
            case .changed: Text(look.word)
            }
        } button: {
            if c.kind != .created && (!c.isFolder || c.whole && c.files > 0) {
                Button { model.showOld(c) } label: { Image(systemName: "eye") }
                    .help("Look at the version from before").accessibilityLabel("Look at the old version of \(lastName(c.from ?? c.path))")
            }
        }.contextMenu { stopItem(c) }
    }
    /// For a folder that folder, for a file the one it is in.
    @ViewBuilder func stopItem(_ c: Change) -> some View {
        let p = c.isFolder ? c.path : parent(c.path)
        if model.canStopProtecting(p) { Button("Stop Protecting “\(lastName(p))”…") { model.confirmStopProtecting(p) }.disabled(model.changing) }
    }

    var footer: some View {
        HStack {
            Text("Every change made then, including your own. Later work is kept.").font(.caption).quiet()
            Spacer()
            if let b = model.busy, !b.isEmpty { ProgressView().controlSize(.small); Text(b) }
            Button { model.restore() } label: {
                Label(model.chosen.isEmpty ? "Restore All" : "Restore \(model.chosen.count) Selected", systemImage: "arrow.uturn.backward").font(.headline).padding(.horizontal, 6)
            }.controlSize(.large).buttonStyle(.borderedProminent).disabled(!model.canRestore)
        }.padding(.horizontal, 16).padding(.vertical, 14)
    }
}
