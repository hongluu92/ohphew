// The automatic history: a chain of checkpoints. Two neighbours are one "moment" that can be undone on its own.
import Darwin
import Foundation

struct Checkpoint: Codable, Identifiable {
    var id: String
    var time: Date
    var folders: [String]
    var files: Int
    var skipped: [String] = [], cloudOnly = 0
    // What changed since the checkpoint before this one:
    var summary = "", names: [String] = [], deleted = 0
    var agents: [String] = []      // agents that were running meanwhile: a hint, not proof
    var byUndo = false             // includes a restore made with this app
    var edited: Int?               // files with new contents; missing in checkpoints of older versions
    // The same without what comes back by itself: git's own files, build output, a switched branch. The alarm goes by these.
    var lost: Int?, rewritten: Int?
    var held: Int64?               // size of the old versions that only the history still has
    var since: Date?               // when the first of these changes was noticed
    var culprit: Culprit?          // the command that was probably behind it, if an agent reports its commands
    var trashed: Int?              // of the deleted files, those that were in the Trash right after
    var whilePaused: Bool?         // happened while the owner had paused the app
    var place: String?             // the folder that all the losses were in
    var skip: Skip?                // folders inside `folders` that are left out
    func sameChoice(_ o: Checkpoint) -> Bool { sameChoice(o.folders, o.skip?.paths) }
    func sameChoice(_ f: [String], _ leftOut: [String]?) -> Bool { folders == f && (skip?.paths ?? []) == (leftOut ?? []) }
    /// Worth interrupting someone for. Who pauses the app or uses the Trash means it.
    var alarming: Bool { !byUndo && whilePaused != true && (manyDeleted || manyEdited) }
    var manyDeleted: Bool { let n = lost ?? deleted; return n >= 20 || n >= 5 && n * 3 >= files + n }
    /// Editing is normal work, so this takes much more than deleting: hundreds of files, or a good part of everything.
    var manyEdited: Bool { let n = rewritten ?? edited ?? 0; return n >= 200 || n >= 20 && n * 3 >= files }
}

final class History {
    struct Config: Codable, Equatable { 
        var folders: [String] = [], paused = false
        var resumed: Bool?         // the pause is over, but what changed during it is not recorded yet
        var leftOut: [String]?     // folders inside these that are not protected
        var trimmed: Date?         // when old history had to go because the disk was almost full, until the owner has seen it
    }
    static let keep: TimeInterval = 7 * 86400
    /// With less free space than this, old history goes. The warning comes 2 GB earlier.
    static let floor = Int64(ProcessInfo.processInfo.environment["OHPHEW_MIN_FREE"] ?? "") ?? 3 << 30
    static let warnBelow = floor.addingReportingOverflow(2 << 30).partialValue
    let store: Store
    init(_ store: Store) throws {
        self.store = store
        for d in [store.undos, store.checkpoints] where lookup(d) == nil { guard mkdir(d, 0o700) == 0 else { throw Failure(errno, d) } }
    }

    var config: Config {
        FileManager.default.contents(atPath: store.root + "/config.json").flatMap { try? JSONDecoder().decode(Config.self, from: $0) } ?? Config()
    }
    /// The settings lie outside the closed folders. If they were wiped, the history still knows what was protected.
    func recoverConfig() throws {
        guard lookup(store.root + "/config.json") == nil, let last = checkpoints().last else { return }
        try set(.init(folders: last.folders, leftOut: last.skip?.paths))
    }
    func set(_ c: Config) throws { try JSONEncoder().encode(c).write(to: URL(fileURLWithPath: store.root + "/config.json"), options: .atomic) }

    private func path(_ id: String) -> String { store.checkpoints + "/" + id }
    private func names(_ dir: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() }
    private func save(_ c: Checkpoint, in dir: String) throws { try JSONEncoder().encode(c).write(to: URL(fileURLWithPath: dir + "/about.json"), options: .atomic) }

    /// Kept, because the Trash may be empty by the time two moments become one.
    private func save(_ trashed: Set<UInt64>, in dir: String) throws { if !trashed.isEmpty { try JSONEncoder().encode(trashed).write(to: URL(fileURLWithPath: dir + "/trashed.json"), options: .atomic) } }
    private func trashed(_ id: String) -> Set<UInt64> { FileManager.default.contents(atPath: path(id) + "/trashed.json").flatMap { try? JSONDecoder().decode(Set<UInt64>.self, from: $0) } ?? [] }

    /// Oldest first.
    func checkpoints() -> [Checkpoint] {
        names(store.checkpoints).filter { !$0.hasSuffix(".part") }
            .compactMap { FileManager.default.contents(atPath: path($0) + "/about.json").flatMap { try? JSONDecoder().decode(Checkpoint.self, from: $0) } }
    }
    /// Checkpoints that something changed before; newest first. Each needs its predecessor to be undone.
    func moments() -> [Checkpoint] {
        let all = checkpoints()
        return zip(all, all.dropFirst()).filter { $0.sameChoice($1) && !$1.summary.isEmpty }.map(\.1).reversed()
    }

    /// Returns where something was deleted, overwritten or moved away. `trashed` are the numbers of the files known to have gone
    /// to the Trash; without it, macOS is asked.
    @discardableResult private func describe(_ c: inout Checkpoint, _ a: Tree, _ b: Tree, trashed known: Set<UInt64>? = nil) -> (gone: [String], trashed: Set<UInt64>) {
        let changes = compare(a, b), rows = summarize(changes, a, b)
        var disk = volume(store.root)
        let trashed = Set(changes.lazy.filter { $0.kind == .deleted && !$0.isFolder }.compactMap { a[$0.path]?.ino }.filter { id in
            known?.contains(id) ?? (place(of: id, on: &disk).map { $0.contains("/.Trash/") || $0.contains("/.Trashes/") } ?? false)
        })
        let inTrash = { (p: String) in a[p].map { trashed.contains($0.ino) } ?? false }
        let words = headline(rows, trashed: trashed.count)
        c.trashed = trashed.isEmpty ? nil : trashed.count
        c.summary = rows.isEmpty ? "" : words.isEmpty ? "folders changed" : words
        c.deleted = rows.filter { $0.kind == .deleted && (!$0.isFolder || $0.whole) }.reduce(0) { $0 + $1.files }
        c.edited = rows.lazy.filter { $0.kind == .edited && !$0.isFolder && $0.detail == nil }.count
        let switched = changes.lazy.filter { $0.kind == .edited && $0.path.hasSuffix("/.git/HEAD") }.map { parent(parent($0.path)) }
        let gone = changes.filter { ($0.kind == .deleted || $0.kind == .edited && $0.detail == nil) && !$0.isFolder }
        let real = gone.filter { g in !comesBack(g.path, a, b) && !switched.contains { isInside(g.path, $0) } }
        let deleted = real.filter { $0.kind == .deleted }
        c.rewritten = real.count - deleted.count
        // An agent that uses the Trash is still worth a warning, if it is known to have done it.
        c.lost = c.culprit?.likely == true ? deleted.count : deleted.lazy.filter { !inTrash($0.path) }.count
        let places = rows.filter { $0.whole ? $0.kind == .deleted : !$0.isFolder && ($0.kind == .deleted || $0.kind == .edited && $0.detail == nil) }.map { $0.whole ? $0.path : parent($0.path) }
        c.place = places.dropFirst().reduce(places.first) { p, q in var p = p!; while !isInside(q, p) { p = parent(p) }; return p }
        c.held = gone.reduce(0) { $0 + (a[$1.path]?.size ?? 0) }
        let order: [Change.Kind] = [.deleted, .edited, .moved, .created]
        c.names = order.flatMap { k in rows.filter { $0.kind == k } }.prefix(3).map { lastName($0.path) }
        return (rows.filter { $0.kind != .created }.map { $0.from ?? $0.path }, trashed)
    }

    /// Files that git or a build tool deletes and rewrites all the time. Folders with everyday names such as "build" count only
    /// next to a project file, and git's folder only while it still exists: losing all of it is a loss.
    private func comesBack(_ path: String, _ a: Tree, _ b: Tree) -> Bool {
        var p = parent(path)
        while p.count > 1 {
            switch lastName(p) {
            case ".git": if b[p] != nil { return true }
            case "__pycache__", ".next", ".build", "DerivedData", ".cache": return true
            case "dist", "build", "target", "out", "coverage":
                if ["package.json", "Cargo.toml", "Package.swift", "pyproject.toml", "setup.py", "CMakeLists.txt", "Makefile", "pom.xml", "build.gradle", "build.gradle.kts"].contains(where: { a[parent(p) + "/" + $0] != nil }) { return true }
            default: break
            }
            p = parent(p)
        }
        return false
    }

    /// Records the current state if anything changed since the last checkpoint. `joining` is a checkpoint that was made early,
    /// in the middle of the same accident: both become one moment, so that one restore brings everything back.
    func record(agents: [String] = [], since: Date? = nil, joining: String? = nil) throws -> Checkpoint? {
        try recoverConfig()
        let config = config, folders = config.folders
        guard !folders.isEmpty else { return nil }
        for n in names(store.checkpoints) where n.hasSuffix(".part") { try destroyStored(path(n)) }
        let all = checkpoints(), last = all.last.flatMap { $0.sameChoice(folders, config.leftOut) ? $0 : nil }
        let skip = Skip(paths: config.leftOut ?? [], ids: last?.skip?.ids ?? []).updated()
        // Only once the changes of the pause are safely recorded, or there are none.
        func pauseIsOver() throws { if config.resumed == true { var c = self.config; c.resumed = nil; try set(c) } }
        #if TESTHOOKS
        // Like macOS asking for permission: the first look at the folders hangs.
        if let s = ProcessInfo.processInfo.environment["OHPHEW_HANG"].flatMap(Double.init) { unsetenv("OHPHEW_HANG"); Thread.sleep(forTimeInterval: s) }
        #endif
        let entries = try folders.flatMap { try list($0, skip: skip) }
        var new = Checkpoint(id: newID(), time: Date(), folders: folders, files: entries.lazy.filter { !$0.isDir }.count, cloudOnly: entries.lazy.filter(\.cloudOnly).count, agents: agents)
        if !skip.paths.isEmpty { new.skip = skip }
        if config.paused || config.resumed == true { new.whilePaused = true }
        var trashed = Set<UInt64>()
        if let last {
            let old = try Tree.load(path(last.id), folders), now = Tree(entries), gone: [String]
            (gone, trashed) = describe(&new, old, now)
            if new.summary.isEmpty { try pauseIsOver(); return nil }
            new.since = since.map { max($0, last.time) } ?? last.time
            new.byUndo = undos().contains { t in lookup(t.dir + "/report.json").map { Double($0.mtime) / 1e9 > last.time.timeIntervalSince1970 } ?? false }
            // A mere coincidence in time is worth mentioning only when there is an alarm.
            if !gone.isEmpty, !new.byUndo, let c = store.commands.culprit(gone, from: new.since!, to: new.time), c.likely || new.alarming {
                new.culprit = c
                if c.likely, !trashed.isEmpty { describe(&new, old, now, trashed: trashed) }
            }
        }
        let part = path(new.id) + ".part"
        do {
            new.skipped = try store.capture(folders, entries, into: part, skip: skip)
            #if TESTHOOKS
            if ProcessInfo.processInfo.environment["OHPHEW_KILL"] == "record" { kill(getpid(), SIGKILL) }
            #endif
            try save(trashed, in: part)
            try save(new, in: part)
            try moveItem(part, path(new.id))
        } catch { try? destroyStored(part); throw error }
        try pauseIsOver()
        if let joining, last?.id == joining, !undos().contains(where: { $0.session.info.id.contains(joining) }) {
            var all = checkpoints()
            if all.count > 2, let early = all.first(where: { $0.id == joining }) { try drop(early, &all); return all.last }
        }
        return new
    }

    // MARK: Undo

    /// The state just before moment `first` compared with the state right after moment `last`.
    func session(_ first: String, _ last: String) throws -> Session {
        let all = checkpoints()
        guard let i = all.firstIndex(where: { $0.id == first }), let j = all.firstIndex(where: { $0.id == last }), i > 0, i <= j,
              all[i - 1].sameChoice(all[j]) else { throw Failure("That moment is no longer in the history.") }
        let a = all[i - 1], b = all[j]
        let skip = b.skip.map { Skip(paths: $0.paths, ids: $0.ids + (a.skip?.ids ?? [])).updated() }
        let s = Session(store: store, info: .init(id: a.id + "_" + b.id, folders: b.folders, started: a.time, stopped: b.time, skipped: a.skipped, cloudOnly: b.cloudOnly, files: a.files, skip: skip, before: path(a.id), after: path(b.id)))
        if lookup(s.dir) == nil { guard mkdir(s.dir, 0o700) == 0 else { throw Failure(errno, s.dir) } }
        return s
    }
    private func sessions() -> [Session] {
        names(store.undos).compactMap { id in
            let p = id.split(separator: "_").map(String.init)
            guard p.count == 2 else { return nil }
            return Session(store: store, info: .init(id: id, folders: [], started: Date(), stopped: Date(), before: path(p[0]), after: path(p[1])))
        }
    }
    private func undos() -> [Transaction] { sessions().flatMap(Transaction.all) }

    func recover() throws -> Report? { try sessions().compactMap { try $0.recover() }.last }

    /// The most recent restore from the history that has not been undone itself.
    private func latestRestore() -> Transaction? {
        undos().filter { !$0.undone && $0.report?.undoing == false && ($0.report?.files ?? 0) > 0 }
            .max { (lookup($0.dir + "/report.json")?.mtime ?? 0) < (lookup($1.dir + "/report.json")?.mtime ?? 0) }
    }
    var canUndoRestore: Bool { latestRestore() != nil }
    /// Moments with a restore that still stands: true when all of it came back, false when only some of it did.
    func restored() -> [String: Bool] {
        var out: [String: Bool] = [:]
        let all = moments()
        for t in undos() where !t.undone {
            guard let r = t.report, !r.undoing, r.files > 0 else { continue }
            let ends = t.session.info.id.split(separator: "_").map(String.init)
            for m in all where m.id > ends[0] && m.id <= ends[1] { out[m.id] = out[m.id] == true || r.complete }
        }
        return out
    }
    func undoRestore(replaceNewer: Bool = false) throws -> Report {
        guard let t = latestRestore() else { throw Failure("There is no restore to undo.") }
        return try t.session.undoRestore(replaceNewer: replaceNewer)
    }

    // MARK: Tidying up

    /// Everything from the last hour, one checkpoint per quarter of an hour for a day, then one an hour for a week, and always both
    /// ends of every choice of folders. In a busy
    /// folder of 25,000 files, keeping all of a day would take several GB. The first day keeps both sides of every alarm. Older history goes first when the disk runs low,
    /// but never the last hour: that is where an accident would be. Age counts from when the next checkpoint replaced it:
    /// after a quiet month, the copy from before today's accident is a month old and the only one that has the files.
    /// `patient`: the disk may only be full for a moment, as while something large is built, so nothing goes for that yet.
    func prune(now: Date = Date(), patient: Bool = false) throws {
        let busy = Set(sessions().filter { s in Transaction.all(s).contains { $0.report == nil } }.flatMap { [$0.info.before!, $0.info.after!].map(lastName) })
        // Left over when deleting one was interrupted.
        for n in names(store.checkpoints) where !n.hasSuffix(".part") && !busy.contains(n) && lookup(path(n) + "/about.json") == nil { try destroyStored(path(n)) }
        var all = checkpoints(), kept: [Int]?
        for (i, (c, next)) in zip(all, all.dropFirst()).enumerated().reversed() where !busy.contains(c.id) {
            // The first and the last copy of one choice of folders have no neighbour that could stand in for them.
            let end = !next.sameChoice(c) || i == 0 || !all[i - 1].sameChoice(c)
            let age = now.timeIntervalSince(next.time), step = age > 86400 ? 3600 : 900
            if age > Self.keep { try drop(c, &all); continue }
            if age <= 3600 { continue }
            let slot = [step, Int(c.time.timeIntervalSince1970) / step]
            if slot == kept, !end, age > 86400 || !(c.alarming || next.alarming) { try drop(c, &all) } else { kept = slot }
        }
        let before = all.count
        while !patient, freeSpace(store.root) < Self.floor, all.count > 1, case let c = all[0], now.timeIntervalSince(all[1].time) > 3600, !busy.contains(c.id) { try drop(c, &all) }
        if all.count < before { var c = config; c.trimmed = now; try set(c) }
        for s in sessions() where now.timeIntervalSince1970 - Double(lookup(s.dir)?.mtime ?? 0) / 1e9 > Self.keep && Transaction.all(s).allSatisfy({ $0.report != nil }) { try destroyStored(s.dir) }
    }
    /// Removing one checkpoint joins the moments on both sides of it.
    private func drop(_ c: Checkpoint, _ all: inout [Checkpoint]) throws {
        let i = all.firstIndex { $0.id == c.id }!
        if i > 0, all[i - 1].sameChoice(all[i + 1]) {
            var next = all[i + 1]
            let alarming = c.alarming || next.alarming, bin = trashed(c.id).union(trashed(next.id))
            if c.whilePaused == true || next.whilePaused == true { next.whilePaused = !alarming }
            next.agents = Array(Set(next.agents + c.agents)).sorted()
            next.byUndo = next.byUndo || c.byUndo
            if next.culprit == nil || c.culprit?.likely == true && next.culprit?.likely == false { next.culprit = c.culprit }
            let left = describe(&next, try Tree.load(path(all[i - 1].id), next.folders), try Tree.load(path(next.id), next.folders), trashed: bin).trashed
            try save(left, in: path(next.id))
            next.since = c.since ?? next.since
            try save(next, in: path(next.id))
            all[i + 1] = next
        }
        unlink(path(c.id) + "/about.json")
        try destroyStored(path(c.id))
        all.remove(at: i)
    }
    /// Roughly what the history takes: old versions, plus about 330 bytes for every file in every copy (see bench/results).
    func size() -> Int64 { checkpoints().reduce(0) { $0 + ($1.held ?? 0) + Int64($1.files) * 330 } }
    func forgetEverything() throws {
        for d in [store.undos, store.checkpoints] { for n in names(d) { try destroyStored(d + "/" + n) } }
    }
}
