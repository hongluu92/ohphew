// What the window shows, and the actions behind its buttons. File work runs off the main thread.
import AppKit
import ServiceManagement
import SwiftUI

@MainActor final class Model: ObservableObject {
    struct Line: Identifiable { let id: Int, change: Change, state: Review.State }
    /// Many similar changes in one place (60 photos renamed) are shown as one line that opens up.
    struct Group: Identifiable { let id: String, lines: [Line] }
    var groups: [Group] {
        var at: [String: Int] = [:], out: [Group] = []
        for l in lines {
            let c = l.change, key = c.isFolder ? "\(l.id)" : "\(c.kind.rawValue)\0\(parent(c.path))\0\(c.from.map(parent) ?? "")"
            if let i = at[key] { out[i] = Group(id: key, lines: out[i].lines + [l]) } else { at[key] = out.count; out.append(Group(id: key, lines: [l])) }
        }
        return out.flatMap { g in g.lines.count > 5 ? [g] : g.lines.map { Group(id: "\($0.id)", lines: [$0]) } }
    }
    let store: Store, watcher: Watcher
    @Published var config = History.Config()
    @Published var moments: [Checkpoint] = []
    @Published var restored: [String: Bool] = [:]   // moments already restored: true when completely
    @Published var selected = Set<String>() { didSet { if selected != oldValue && !settling { (lines, chosen, report, expanded) = ([], [], nil, []); load() } } }
    @Published var info: Session.Info?
    @Published var lines: [Line] = []
    @Published var chosen = Set<Int>()
    @Published var expanded = Set<String>()   // groups that show their files
    @Published var busy: String?
    @Published var error: String?
    @Published var problem: String?       // the background watch cannot do its job
    @Published var ready = false          // the folders have been looked at since the watch began; until then nothing is protected for sure
    @Published var slow = false           // that takes a while, maybe because macOS is asking for permission
    @Published var report: Report?
    @Published var canUndoRestore = false
    @Published var files = 0
    @Published var preview: URL? {        // old versions shown in Quick Look; the copies go when it closes
        didSet { if preview == nil, oldValue != nil { previews = []; try? destroyStored(store.root + "/preview.noindex") } }
    }
    @Published var previews: [URL] = []
    var alarm: (Checkpoint) -> Void = { _ in }
    @Published var newest: Checkpoint?    // the last copy, with what could not be stored in it
    @Published var size: Int64 = 0
    @Published var showFolders = false
    @Published var free: Int64?           // free disk space, once it is so low that old history may go
    @Published var trimmed: Date?         // old history had to go
    var lowOnSpace: () -> Void = {}
    @Published var changing = false       // the choice of folders is being saved
    @Published var startsAtLogin = true   // stays true where it cannot be changed (not started as an app)
    private var next: (() -> Void)?
    private var settling = false          // the selection is being set together with its lines
    private var newestMoment: String? { (moments.first { !$0.byUndo } ?? moments.first)?.id }  // an undo is a moment too, but nobody wants to be taken to it

    init(_ store: Store) {
        (self.store, watcher) = (store, Watcher(store))
        watcher.report = { made, problem in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.problem = problem
                let first = problem == nil && !self.ready
                if first { (self.ready, self.slow) = (true, false) }
                guard let made else { if first { self.load(follow: true) }; return }  // an earlier attempt may have been locked out
                self.alarm(made)
                self.load(follow: true)
            }
        }
    }
    var pending: [Line] { lines.filter { $0.state != .restored } }
    /// False once a restore has left only files that changed later: those need the "replace" button instead.
    var canRestore: Bool { !pending.isEmpty && (busy ?? "").isEmpty && !(report?.newer.isEmpty == false && pending.allSatisfy { $0.state == .newer }) }
    /// The time of a moment, with seconds when another one happened in the same minute.
    func time(_ m: Checkpoint, day: Bool = true) -> String {
        let minute = { (d: Date) in Int(d.timeIntervalSince1970 / 60) }
        let shared = moments.contains { $0.id != m.id && minute($0.time) == minute(m.time) }
        return m.time.formatted(date: !day || Calendar.current.isDateInToday(m.time) ? .omitted : .abbreviated, time: shared ? .standard : .shortened)
    }
    /// The command behind the chosen moment. With several moments there is no single one.
    var culprit: Culprit? { selected.count == 1 ? moments.first { selected.contains($0.id) }?.culprit : nil }
    var trashed: Int? { selected.count == 1 ? moments.first { selected.contains($0.id) }?.trashed : nil }
    /// The moments by day, newest first.
    var days: [(day: Date, moments: [Checkpoint])] {
        var out: [(day: Date, moments: [Checkpoint])] = []
        for m in moments {
            let day = Calendar.current.startOfDay(for: m.time)
            if out.last?.day == day { out[out.count - 1].moments.append(m) } else { out.append((day, [m])) }
        }
        return out
    }
    func name(ofDay d: Date) -> String {
        Calendar.current.isDateInToday(d) ? "Today" : Calendar.current.isDateInYesterday(d) ? "Yesterday" : d.formatted(.dateTime.weekday(.wide).day().month())
    }
    var on: Bool { !config.folders.isEmpty && !config.paused }

    /// Meant to protect, but the first look at the folders is not finished. While macOS asks for permission it hangs right there.
    var waiting: Bool { on && !ready && problem == nil }

    func watch() {
        (ready, slow) = (false, false)
        Task { try? await Task.sleep(for: .seconds(2)); slow = waiting }
        do {
            let history = try History(store)
            if history.config.folders.isEmpty { try store.locked { try history.recoverConfig() } }
            config = history.config; if !config.folders.isEmpty { try watcher.start() }
        } catch { self.problem = "\(error)" }
        load(follow: true)
    }

    /// Looks at the disk once a minute and after every change. Warns again only after there was enough space in between.
    func checkSpace() {
        let now = freeSpace(store.root), c = (try? History(store))?.config, step: Int64 = 100_000_000
        if c?.trimmed != trimmed { trimmed = c?.trimmed }
        if on, now < History.warnBelow {
            let warned = free != nil
            if abs((free ?? .max) - now) >= step { free = now }
            if !warned { lowOnSpace() }
        } else if free != nil, !on || now - (1 << 29) > History.warnBelow { free = nil }
    }
    func seenTrimmed() {
        trimmed = nil
        let store = store
        Task.detached { try? store.locked(patience: 120) { let h = try History(store); var c = h.config; c.trimmed = nil; try h.set(c) } }
    }
    static func openStorage() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.Storage")!) }
    static func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static var spaceMeaning: String { "Below \(size(History.floor)), OhPhew deletes its old history to make room. The last hour is always kept." }

    private struct Loaded: @unchecked Sendable { var moments: [Checkpoint] = [], restored: [String: Bool] = [:], files = 0, last: Checkpoint?, size: Int64 = 0, info: Session.Info?, lines: [Line] = [], canUndo = false, report: Report?, selected = Set<String>() }

    /// Runs file work off the main thread, then reloads. `follow`: jump to the newest moment if the newest was selected before.
    private func perform(_ label: String?, follow: Bool = false, _ work: @escaping @Sendable (History) throws -> Report?) {
        guard busy == nil else { next = { self.perform(label, follow: follow, work) }; return }
        if label != nil { error = nil }
        busy = label ?? ""
        let store = store, wanted = selected, jump = follow && (selected.isEmpty || selected == Set([newestMoment].compactMap { $0 }))
        Task {
            let result: Result<Loaded, Error> = await Task.detached {
                Result {
                    let history = try History(store)
                    return try store.locked {
                        var out = Loaded()
                        out.report = try work(history)
                        if let r = try history.recover() { out.report = r }
                        (out.moments, out.restored) = (history.moments(), history.restored())
                        (out.last, out.size) = (history.checkpoints().last, history.size())
                        out.files = out.last?.files ?? 0
                        let newest = out.moments.first { !$0.byUndo } ?? out.moments.first
                        out.selected = jump ? Set([newest?.id].compactMap { $0 }) : wanted.intersection(out.moments.map(\.id))
                        let picked = out.moments.filter { out.selected.contains($0.id) }
                        if let last = picked.first, let first = picked.last {
                            let s = try history.session(first.id, last.id), review = try Review(s)
                            out.lines = review.rows.enumerated().map { Line(id: $0, change: $1, state: review.state($1)) }
                            out.info = s.info
                        }
                        out.canUndo = history.canUndoRestore
                        return out
                    }
                }
            }.value
            busy = nil
            switch result {
            case .failure(let e): if label != nil { error = "\(e)" }
            case .success(let l):
                if selected == wanted {
                    let words = { (all: [Line]) in all.map { $0.change.words([]) } }
                    if l.selected != selected { settling = true; selected = l.selected; settling = false; (chosen, report) = ([], nil) }
                    if words(l.lines) != words(lines) { chosen = [] }
                    (info, lines) = (l.info, l.lines)
                }
                (newest, size) = (l.last, l.size); refreshLogin()
                (moments, restored, files, canUndoRestore) = (l.moments, l.restored, l.files, l.canUndo)
                checkSpace()
                if let r = l.report { report = r } else if label != nil { report = nil }
            }
            if let go = next { next = nil; go() }
        }
    }
    func load(follow: Bool = false) { perform(nil, follow: follow) { _ in nil } }

    /// Changes the settings and starts watching again. What changed until now is recorded first, so that it can still be restored.
    private func configure(record: Bool = true, _ edit: @escaping @Sendable (Store, inout History.Config) throws -> Void) {
        guard !changing else { return }
        (changing, error) = (true, nil)
        let store = store
        Task {
            let result: Result<Checkpoint?, Error> = await Task.detached {
                Result {
                    let history = try History(store)
                    var wanted = history.config
                    try edit(store, &wanted)
                    guard wanted != history.config else { return nil }
                    return try store.locked(patience: 120) {  // a copy of a large folder may be under way
                        let made = record ? try? history.record() : nil
                        var c = history.config
                        try edit(store, &c); try history.set(c)
                        return made
                    }
                }
            }.value
            changing = false
            switch result {
            case .failure(let e): error = "\(e)"
            case .success(let made): problem = nil; watch(); if let made, made.alarming { alarm(made) }
            }
        }
    }
    /// Protects exactly these folders.
    func protect(_ paths: [String]) {
        configure { store, c in c.folders = try store.validated(paths); c.leftOut = c.leftOut.flatMap { try? store.leftOut($0, of: c.folders) } }
    }

    // MARK: Folders inside the protected ones that are left out. Only here and never on the command line, where an agent could do it.
    var leftOut: [String] { config.leftOut ?? [] }
    func canStopProtecting(_ path: String) -> Bool { config.folders.contains { path != $0 && isInside(path, $0) } && !leftOut.contains { isInside(path, $0) } }
    func stopProtecting(_ path: String) { configure { store, c in c.leftOut = try store.leftOut((c.leftOut ?? []) + [path], of: c.folders) } }
    func protectAgain(_ path: String) { configure { _, c in c.leftOut = c.leftOut?.filter { $0 != path } } }
    func confirmStopProtecting(_ path: String) {
        let a = NSAlert()
        (a.messageText, a.informativeText) = (Self.stopQuestion(path), Self.stopMeaning)
        a.addButton(withTitle: "Keep Protecting"); a.addButton(withTitle: "Stop Protecting").hasDestructiveAction = true
        if a.runModal() == .alertSecondButtonReturn { stopProtecting(path) }
    }
    static func stopQuestion(_ path: String) -> String { "Stop protecting “\(lastName(path))”?" }
    static let stopMeaning = "OhPhew won't be able to bring back files deleted from this folder. You can turn it on again under Folders."
    func chooseLeftOut() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles) = (true, false)
        panel.prompt = "Choose"; panel.message = "Choose a folder inside a protected one that OhPhew should not protect."
        panel.directoryURL = folders.first.map { URL(fileURLWithPath: $0) }
        guard panel.runModal() == .OK, let p = panel.url.flatMap({ try? resolve($0.path) }) else { return }
        if canStopProtecting(p) { confirmStopProtecting(p) } else if leftOut.contains(where: { isInside(p, $0) }) { error = "\(lastName(p)) is already not protected." }
        else { error = config.folders.contains(p) ? "To stop protecting all of \(lastName(p)), use Remove." : "\(lastName(p)) is not inside a protected folder." }
    }

    /// "It Was Me" for the second time in the same folder: returns that folder, to ask whether it needs protection at all. A "no" is final.
    func itWasMe(_ m: Checkpoint) -> String? {
        guard let p = m.place, canStopProtecting(p), lookup(p + "/.git") == nil else { return nil }
        var all = mine
        guard let n = Optional(all[p] ?? 0), n >= 0 else { return nil }
        all[p] = n + 1; mine = all
        return n + 1 >= 2 ? p : nil
    }
    func keepProtecting(_ path: String) { mine[path] = -1 }
    private var mine: [String: Int] {
        get { FileManager.default.contents(atPath: store.root + "/mine.json").flatMap { try? JSONDecoder().decode([String: Int].self, from: $0) } ?? [:] }
        set { try? JSONEncoder().encode(newValue).write(to: URL(fileURLWithPath: store.root + "/mine.json"), options: .atomic) }
    }

    func add(_ paths: [String]) { if !paths.isEmpty { protect(config.folders + paths) } }
    func remove(_ path: String) { protect(config.folders.filter { $0 != path }) }
    var folders: [String] { config.folders.sorted { lastName($0).localizedStandardCompare(lastName($1)) == .orderedAscending } }
    /// Everyday folders that are not protected yet.
    var suggestions: [String] {
        ["Desktop", "Documents", "Downloads", "Pictures"].map { NSHomeDirectory() + "/" + $0 }.filter { p in lookup(p) != nil && !config.folders.contains { isInside(p, $0) } }
    }
    func chooseFolders() {
        let panel = NSOpenPanel()
        (panel.canChooseDirectories, panel.canChooseFiles, panel.allowsMultipleSelection) = (true, false, true)
        panel.prompt = "Protect"; panel.message = "Choose a folder to protect. Folders that are already protected stay protected."
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        if panel.runModal() == .OK { add(panel.urls.map(\.path)) }
    }
    static let isApp = Bundle.main.bundlePath.hasSuffix(".app") && ProcessInfo.processInfo.environment["OHPHEW_REHEARSE"] == nil  // a rehearsal must not touch the login items
    func refreshLogin() { startsAtLogin = !Self.isApp || SMAppService.mainApp.status == .enabled }
    func setLogin(_ on: Bool) {
        guard Self.isApp else { return }
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { self.error = "Could not change the login setting: \(error.localizedDescription)" }
        refreshLogin()
    }
    /// What the green shield would otherwise hide.
    var gaps: String? {
        guard let n = newest else { return nil }
        let parts = [n.skipped.isEmpty ? nil : "\(n.skipped.count) could not be read", n.cloudOnly == 0 ? nil : "\(n.cloudOnly) only in iCloud"].compactMap { $0 }
        return parts.isEmpty ? nil : "Not protected: " + parts.joined(separator: ", ")
    }
    func protectUsual() { add(["Desktop", "Documents"].map { NSHomeDirectory() + "/" + $0 }) }
    /// What happens during a pause is recorded as one moment when it ends, and raises no alarm.
    func togglePause() {
        let pause = !config.paused
        configure(record: pause && ready) { _, c in if c.paused != pause { c.paused = pause; c.resumed = pause ? nil : true } }
    }
    func restore(replaceNewer: Bool = false) {
        guard let info else { return }
        let picked = replaceNewer ? report?.newer : chosen.isEmpty ? nil : lines.filter { chosen.contains($0.id) }.map(\.change.path)
        perform("Putting things back…") { history in try Session(store: history.store, info: info).restore(picked, replaceNewer: replaceNewer) }
    }
    /// Shows how a file, or everything in a folder, looked before.
    func showOld(_ c: Change) {
        guard let info else { return }
        let store = store
        Task {
            let result: Result<[URL], Error> = await Task.detached {
                Result {
                    try store.locked {
                        let folder = store.root + "/preview.noindex"
                        try destroyStored(folder)
                        return try Session(store: store, info: info).oldVersion(of: c, into: folder).map { URL(fileURLWithPath: $0) }
                    }
                }
            }.value
            switch result {
            case .failure(let e): error = "\(e)"
            case .success(let l): (previews, preview) = (l, l.first)
            }
        }
    }
    func undoRestore() { perform("Undoing Restore…") { try $0.undoRestore() } }
}
