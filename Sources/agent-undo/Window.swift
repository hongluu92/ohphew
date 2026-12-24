// The window: a plain list of what changed and one big undo button.
import AppKit
import SwiftUI

@MainActor final class Model: ObservableObject {
    struct Line: Identifiable { let id: Int, change: Change, state: Review.State }
    let store: Store
    @Published var info: Session.Info?
    @Published var lines: [Line] = []
    @Published var chosen = Set<Int>()
    @Published var busy: String?
    @Published var error: String?
    @Published var report: Report?
    @Published var canUndoRestore = false
    private var cost = 0.0
    private var next: (() -> Void)?

    init(_ store: Store) { self.store = store }
    var running: Bool { info != nil && info?.stopped == nil }
    var pending: [Line] { lines.filter { $0.state != .restored } }

    private struct Loaded: @unchecked Sendable { var info: Session.Info?, lines: [Line] = [], canUndo = false, report: Report? }

    /// Runs file work off the main thread, then reloads the list.
    func perform(_ label: String?, _ work: @escaping @Sendable (Store) throws -> Report?) {
        guard busy == nil else {
            if label != nil && busy == "" { next = { self.perform(label, work) } }  // clicked during a silent refresh
            return
        }
        if label != nil { error = nil }
        busy = label ?? ""
        let store = store, begun = Date()
        Task {
            let result: Result<Loaded, Error> = await Task.detached {
                Result {
                    try store.locked {
                        var out = Loaded()
                        out.report = try work(store)
                        guard let s = store.all().last else { return out }
                        if let r = try s.recover() { out.report = r }
                        let review = try Review(s)
                        out.lines = review.rows.enumerated().map { Line(id: $0, change: $1, state: review.state($1)) }
                        (out.info, out.canUndo) = (s.info, s.canUndoRestore)
                        return out
                    }
                }
            }.value
            cost = Date().timeIntervalSince(begun)
            busy = nil
            switch result {
            case .failure(let e): if label != nil { error = "\(e)" }
            case .success(let l):
                if l.lines.map(\.change.words) != lines.map(\.change.words) { chosen = [] }
                (info, lines, canUndoRestore) = (l.info, l.lines, l.canUndo)
                if let r = l.report { report = r } else if label != nil { report = nil }
            }
            if let go = next { next = nil; go() }
        }
    }
    func refresh() { if cost < 0.5 { perform(nil) { _ in nil } } }
    func protect() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.allowsMultipleSelection) = (true, false, true)
        panel.prompt = "Protect"; panel.message = "Choose the folders an AI agent may touch."
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        perform("Protecting…") { _ = try Session.start($0, paths); return nil }
    }
    func protectAgain() { let paths = info?.folders ?? []; perform("Protecting…") { _ = try Session.start($0, paths); return nil } }
    func stop() { perform("Recording…") { try $0.session(nil).stop(); return nil } }
    func restore(replaceNewer: Bool = false) {
        let picked = replaceNewer ? report?.newer : chosen.isEmpty ? nil : lines.filter { chosen.contains($0.id) }.map(\.change.path)
        perform("Putting things back…") { try $0.session(nil).restore(picked, replaceNewer: replaceNewer) }
    }
    func undoRestore() { perform("Undoing the restore…") { try $0.session(nil).undoRestore() } }
}

struct MainView: View {
    @ObservedObject var model: Model
    let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 0) {
            if model.info == nil { welcome } else { header; Divider(); banners; list; Divider(); footer }
        }
        .frame(minWidth: 680, minHeight: 480)
        .onAppear { model.perform(nil) { _ in nil } }
        .onReceive(tick) { _ in if NSApp.isActive { model.refresh() } }
    }

    var welcome: some View {
        VStack(spacing: 14) {
            Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: 64)).foregroundStyle(.tint)
            Text("An undo button for AI agents").font(.largeTitle.bold())
            Text("Choose the folders an agent may touch, then let it work.\nIf it breaks something, put everything back in one click.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            Button("Choose Folders…") { model.protect() }.controlSize(.large).buttonStyle(.borderedProminent).padding(.top, 6)
            if let e = model.error { Text(e).foregroundStyle(.red) }
        }.padding(40).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle().fill(model.running ? .green : .secondary).frame(width: 9, height: 9)
                    Text(model.running ? "Protecting" : "Last session").font(.headline)
                    Text(model.info!.folders.map(pretty).joined(separator: ", ")).font(.headline).lineLimit(1).truncationMode(.middle)
                }
                Text("\(model.info!.files) files · since \(model.info!.started.formatted(date: .abbreviated, time: .shortened))" + (model.info!.stopped.map { " until \($0.formatted(date: .omitted, time: .shortened))" } ?? ""))
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.running { Button("Agent Is Done") { model.stop() }.help("Edits after this point count as yours and are kept.") }
            else { Button("Protect Again") { model.protectAgain() }; Button("Other Folders…") { model.protect() } }
        }.padding(16).disabled(model.busy ?? "" != "")
    }

    @ViewBuilder var banners: some View {
        if let e = model.error { banner(.red, "exclamationmark.triangle.fill", e) {} }
        if let r = model.report {
            if let why = r.stopped { banner(.orange, "externaldrive.badge.exclamationmark", why) {} }
            else if r.undoing { banner(.blue, "arrow.uturn.forward.circle.fill", "The restore was undone. \(r.files) files are how the agent left them.") {} }
            else if r.files > 0 { banner(.green, "checkmark.circle.fill", "\(r.files) file\(r.files == 1 ? " is" : "s are") back.") { if model.canUndoRestore { Button("Undo the Restore") { model.undoRestore() } } } }
            if !r.newer.isEmpty {
                banner(.orange, "hand.raised.fill", "\(r.newer.count) left alone because they changed after the agent finished.") {
                    if !r.undoing { Button("Replace Them Too") { model.restore(replaceNewer: true) }.help("Your current versions are saved first.") }
                }
            }
            if let f = r.failed.first { banner(.red, "exclamationmark.triangle.fill", "Could not restore \(f)" + (r.failed.count > 1 ? " and \(r.failed.count - 1) more" : "")) {} }
        }
    }
    func banner(_ color: Color, _ icon: String, _ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack { Image(systemName: icon).foregroundStyle(color); Text(text).font(.headline); Spacer(); button() }
            .padding(.horizontal, 16).padding(.vertical, 10).background(color.opacity(0.13))
    }

    @ViewBuilder var list: some View {
        if model.lines.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.shield").font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Nothing has changed").font(.title3)
                if model.running { Text("Let the agent work. Changes appear here.").foregroundStyle(.secondary) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(model.lines) { row($0) }.listStyle(.inset)
        }
    }

    func row(_ line: Model.Line) -> some View {
        let c = line.change, folder = c.isFolder ? " folder" : ""
        let renamed = c.kind == .moved && parent(c.from!) == parent(c.path)
        let look: (String, Color, String) = switch c.kind {
        case .deleted: ("trash.fill", .red, "Deleted" + folder)
        case .created: ("plus.circle.fill", .green, "New" + folder)
        case .edited: ("pencil.circle.fill", .orange, c.detail ?? "Edited")
        case .moved: ("arrow.right.circle.fill", .blue, renamed ? "Renamed" + folder : "Moved" + folder)
        }
        let place = c.kind == .moved ? (renamed ? "was \(lastName(c.from!))" : "was in \(pretty(parent(c.from!)))") : pretty(parent(c.path))
        return HStack(spacing: 10) {
            Toggle("", isOn: Binding(get: { model.chosen.contains(line.id) }, set: { if $0 { model.chosen.insert(line.id) } else { model.chosen.remove(line.id) } }))
                .labelsHidden().disabled(line.state == .restored).accessibilityLabel("Select \(lastName(c.path))")
            Image(systemName: look.0).foregroundStyle(line.state == .restored ? .secondary : look.1).font(.title3).frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(lastName(c.path)).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if c.whole { Text("\(c.files) file\(c.files == 1 ? "" : "s")").foregroundStyle(.secondary) }
            switch line.state {
            case .restored: Label("Undone", systemImage: "checkmark").foregroundStyle(.green)
            case .newer: Text("Changed again since").foregroundStyle(.orange)
            case .changed: Text(look.2).foregroundStyle(look.1)
            }
        }.padding(.vertical, 3).opacity(line.state == .restored ? 0.6 : 1)
    }

    var footer: some View {
        HStack {
            Text("Shows every change in these folders during the session, including any you made yourself.").font(.caption).foregroundStyle(.secondary)
            Spacer()
            if let b = model.busy, !b.isEmpty { ProgressView().controlSize(.small); Text(b) }
            Button { model.restore() } label: {
                Label(model.chosen.isEmpty ? "Undo Everything" : "Undo \(model.chosen.count) Selected", systemImage: "arrow.uturn.backward").font(.headline).padding(.horizontal, 6)
            }.controlSize(.large).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(model.pending.isEmpty || model.busy ?? "" != "")
        }.padding(16)
    }
}

@MainActor private final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

@MainActor func runWindow(_ store: Store) {
    let app = NSApplication.shared, delegate = Delegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
    sub.addItem(withTitle: "Quit Agent Undo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    item.submenu = sub; menu.addItem(item); app.mainMenu = menu
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 560), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = "Agent Undo"
    window.contentView = NSHostingView(rootView: MainView(model: Model(store)))
    window.center(); window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    withExtendedLifetime(delegate) { app.run() }
}
