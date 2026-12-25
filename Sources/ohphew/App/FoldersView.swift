import SwiftUI

/// The sheet where protected folders are added and removed.
struct FoldersView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Protected Folders").font(.title3.bold())
            VStack(spacing: 0) {
                ForEach(model.folders, id: \.self) { f in
                    if f != model.folders.first { Divider() }
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill").foregroundStyle(.blue).font(.title3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(lastName(f)).fontWeight(.medium)
                            Text(pretty(f)).font(.caption).quiet().lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        Button("Remove") { model.remove(f) }.disabled(model.changing || model.config.folders.count == 1)
                            .help(model.config.folders.count == 1 ? "At least one folder is needed. To stop for a while, use Pause." : "Stop protecting this folder. The files stay where they are.")
                            .accessibilityLabel("Stop protecting \(lastName(f))")
                    }.padding(.horizontal, 12).padding(.vertical, 8)
                    ForEach(model.leftOut.filter { isInside($0, f) }, id: \.self) { p in
                        HStack(spacing: 8) {
                            Image(systemName: "shield.slash").foregroundStyle(.orange)
                            Text("Not protected: \(shortened(p, [f]))").font(.callout).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Button("Protect Again") { model.protectAgain(p) }.controlSize(.small).disabled(model.changing).accessibilityLabel("Protect \(lastName(p)) again")
                        }.padding(.leading, 42).padding(.trailing, 12).padding(.bottom, 8).help(pretty(p))
                    }
                }
            }.background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Button { model.chooseFolders() } label: { Label("Add Folder…", systemImage: "plus") }
                Button("Leave Out a Subfolder…") { model.chooseLeftOut() }.help("For files that do not matter or that you delete all the time, such as build output")
                if model.changing { ProgressView().controlSize(.small); Text("Saving…").quiet() }
            }.disabled(model.changing)
            if !model.suggestions.isEmpty {
                HStack {
                    Text("Often used:").quiet()
                    ForEach(model.suggestions, id: \.self) { p in Button("+ " + lastName(p)) { model.add([p]) }.accessibilityLabel("Protect \(lastName(p))") }
                }.controlSize(.small).disabled(model.changing)
            }
            if let e = model.error { Text(e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            Text("You can also drag folders from Finder into this window. Removing a folder deletes nothing: its files stay, and past changes can still be restored while they are in the history.").font(.caption).quiet().fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("Done") { model.showFolders = false }.keyboardShortcut(.defaultAction) }
        }.padding(20).frame(width: 520)
            .dropDestination(for: URL.self) { urls, _ in model.add(urls.map(\.path)); return true }
    }
}

/// What could not be protected, and why.
struct GapsView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let n = model.newest, n.cloudOnly > 0 { Text("\(n.cloudOnly) files exist only in iCloud. Open or download them in Finder, and they are protected from the next change on.") }
            if let n = model.newest, !n.skipped.isEmpty {
                Text("macOS does not let OhPhew read these:")
                ForEach(n.skipped.prefix(12), id: \.self) { Text(pretty($0)).font(.caption).textSelection(.enabled) }
                if n.skipped.count > 12 { Text("… and \(n.skipped.count - 12) more").font(.caption) }
            }
        }.frame(width: 360, alignment: .leading).padding(16)
    }
}
