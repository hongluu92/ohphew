// Restoring. Nothing is ever deleted: whatever a restore displaces is moved into the session's storage, so the restore can
// be undone. Every step is one atomic rename, and the plan is on disk before the first step, so a killed restore can finish.
import Darwin
import Foundation

struct Step: Codable {
    enum Kind: String, Codable {
        case put    // stored item -> folder, only if nothing is there
        case take   // folder -> storage
        case swap   // stored item <-> folder item, atomically
        case move   // rename inside the protected folders
        case meta   // folder permissions and tags
    }
    var kind: Kind
    var path: String
    var to: String?              // move: destination
    var item: String             // this step's place in storage
    var source: String?          // put/swap: stored copy to clone into `item` first; meta: folder to copy from
    var shallow = false          // put/take: only the folder itself.
    var expect = ""              // fingerprint of what we are about to displace; anything else means someone edited it
    var files = 0
}

struct Report: Codable {
    var files = 0
    var newer: [String] = []     // left alone because they changed after the session
    var failed: [String] = []
    var stopped: String?         // why the restore ended early
    var undoing = false
    var everything: Bool?        // the whole moment was asked for, not just some files
    var complete: Bool { everything == true && newer.isEmpty && failed.isEmpty && stopped == nil }
}

/// One restore (or one undo of a restore), kept in its own folder: plan.json, journal, report.json and the displaced items.
final class Transaction {
    let session: Session, dir: String
    private var skip = Skip()
    init(_ session: Session, _ dir: String) { (self.session, self.dir) = (session, dir) }

    static func all(_ s: Session) -> [Transaction] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: s.dir)) ?? []).filter { $0.hasPrefix("restore-") }
        return names.sorted().map { Transaction(s, s.dir + "/" + $0) }.filter { lookup($0.dir + "/plan.json") != nil }
    }
    static func create(_ s: Session) throws -> Transaction {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: s.dir)) ?? []).filter { $0.hasPrefix("restore-") }
        let next = (names.compactMap { Int($0.dropFirst(8)) }.max() ?? 0) + 1
        let t = Transaction(s, s.dir + "/restore-" + String(format: "%06d", next))
        guard mkdir(t.dir, 0o700) == 0 else { throw Failure(errno, t.dir) }
        return t
    }

    var report: Report? { FileManager.default.contents(atPath: dir + "/report.json").flatMap { try? JSONDecoder().decode(Report.self, from: $0) } }
    var undone: Bool { lookup(dir + "/undone") != nil }
    struct Plan: Codable {
        var steps: [Step], report: Report, undoes: String? = nil, skip: Skip? = nil
        var dates: [String: Int64] = [:]      // folder dates to set at the very end, since every step changes them
        var oldDates: [String: Int64] = [:]   // the same folders before this restore, for undoing it
    }
    func plan() throws -> Plan { try JSONDecoder().decode(Plan.self, from: Data(contentsOf: URL(fileURLWithPath: dir + "/plan.json"))) }

    /// Journal lines: "S step inode fingerprint" before touching the folder, "D step" when done, "F step" when put back.
    struct Mark { var ino: UInt64 = 0, print = "", done = false, failed = false }
    func marks() -> [Int: Mark] {
        var out: [Int: Mark] = [:]
        let text = FileManager.default.contents(atPath: dir + "/journal").map { String(decoding: $0, as: UTF8.self) } ?? ""
        for line in text.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: false)
            guard f.count >= 2, let i = Int(f[1]) else { continue }
            if f[0] == "S", f.count == 4 { out[i] = Mark(ino: UInt64(f[2]) ?? 0, print: String(f[3])) }
            if f[0] == "D" { out[i, default: Mark()].done = true }
            if f[0] == "F" { out[i, default: Mark()].failed = true }
        }
        return out
    }

    func begin(_ plan: Plan) throws -> Report {
        let url = URL(fileURLWithPath: dir + "/plan.json")
        try JSONEncoder().encode(plan).write(to: url, options: .atomic)
        let fd = open(url.path, O_RDONLY); fsync(fd); close(fd)
        return try finish()
    }

    /// Runs every step that is not done yet. Also used to continue after a crash.
    func finish() throws -> Report {
        let plan = try plan()
        var report = plan.report
        skip = plan.skip ?? Skip()
        let marks = marks()
        let journal = open(dir + "/journal", O_CREAT | O_WRONLY | O_APPEND, 0o600)
        guard journal >= 0 else { throw Failure(errno, dir) }
        defer { close(journal) }
        func log(_ text: String) throws {
            let line = text + "\n"
            guard write(journal, line, line.utf8.count) == line.utf8.count else { throw Failure(errno == 0 ? ENOSPC : errno, dir) }
        }
        for (i, step) in plan.steps.enumerated() {
            var mark = marks[i] ?? Mark()
            if mark.done { report.files += step.files; continue }
            if mark.failed { report.newer.append(step.path); continue }
            do {
                if !applied(step, mark) {
                    try prepare(step)
                    if let e = lookup(step.kind == .move || step.kind == .take ? step.path : step.item) {
                        mark = Mark(ino: e.ino, print: step.kind == .put || step.kind == .swap ? try fingerprint(step.item, skip) : step.expect)
                    }
                    try log("S \(i) \(mark.ino) \(mark.print)")
                    hook(i, "staged")
                    try apply(step)
                    hook(i, "applied")
                }
                if try settled(step) {
                    try log("D \(i)")
                    report.files += step.files
                } else {
                    try revert(step)
                    try log("F \(i)")
                    if !step.shallow { report.newer.append(step.path) }
                }
            } catch let f as Failure {
                if f.code == ENOSPC || f.code == EDQUOT {
                    report.stopped = "The disk is full. Free some space, then restore again to continue. Nothing was lost."
                    break
                }
                if f.code == ECHILD || f.code == EEXIST {  // it changed while we were restoring
                    if !step.shallow { report.newer.append(step.path) }
                } else if !step.shallow { report.failed.append(f.description) }
            }
        }
        if report.stopped == nil { for (path, date) in plan.dates where lookup(path)?.isDir == true { setDate(path, date) } }
        fsync(journal)
        if let undoes = plan.undoes { FileManager.default.createFile(atPath: undoes + "/undone", contents: nil) }
        try JSONEncoder().encode(report).write(to: URL(fileURLWithPath: dir + "/report.json"), options: .atomic)
        return report
    }

    private func applied(_ s: Step, _ m: Mark) -> Bool {
        guard m.ino != 0 else { return false }
        switch s.kind {
        case .put: return lookup(s.item) == nil && lookup(s.path)?.ino == m.ino
        case .take: return lookup(s.item)?.ino == m.ino
        case .swap: return lookup(s.path)?.ino == m.ino
        case .move: return lookup(s.path) == nil && lookup(s.to!)?.ino == m.ino
        case .meta: return false
        }
    }

    private func prepare(_ s: Step) throws {
        switch s.kind {
        case .put, .swap:
            if let source = s.source {
                try destroyStored(s.item)
                guard lookup(source) != nil else { throw Failure("\(pretty(s.path)): there is no stored copy, because it could not be read when protection started.") }
                if s.shallow { if mkdir(s.item, 0o700) != 0 { throw Failure(errno, s.item) } }
                else { try clone(source, to: s.item) { _ in } }
            }
            if s.kind == .swap { try expectUnchanged(s) }
        case .take, .move: try expectUnchanged(s)
        case .meta:
            guard lookup(s.path)?.isDir == true else { throw Failure(ECHILD, s.path) }
            if lookup(s.item) == nil {
                let half = s.item + ".half"
                try destroyStored(half)
                guard mkdir(half, 0o700) == 0 else { throw Failure(errno, half) }
                copyMetadata(from: s.path, to: half)
                try moveItem(half, s.item)
            }
        }
    }
    private func expectUnchanged(_ s: Step) throws { if try fingerprint(s.path, skip) != s.expect { throw Failure(ECHILD, s.path) } }

    private func apply(_ s: Step) throws {
        switch s.kind {
        case .put: try moveItem(s.item, s.path)
        case .take: try moveItem(s.path, s.item)
        case .swap: try moveItem(s.item, s.path, swap: true)
        case .move: try moveItem(s.path, s.to!)
        case .meta: copyMetadata(from: s.source!, to: s.path)
        }
    }

    /// The item was edited in the instant between the check and the rename: then what we now hold is newer work.
    private func settled(_ s: Step) throws -> Bool {
        switch s.kind {
        case .put, .meta: return true
        case .take, .swap: return try fingerprint(s.item, skip) == s.expect
        case .move: return try fingerprint(s.to!, skip) == s.expect
        }
    }
    private func revert(_ s: Step) throws {
        switch s.kind {
        case .put, .meta: break
        case .take: try moveItem(s.item, s.path)
        case .swap: try moveItem(s.item, s.path, swap: true)
        case .move: try moveItem(s.to!, s.path)
        }
    }

    private func hook(_ step: Int, _ moment: String) {
        #if TESTHOOKS
        let env = ProcessInfo.processInfo.environment
        if env["OHPHEW_KILL"] == "\(step):\(moment)" { kill(getpid(), SIGKILL) }
        if env["OHPHEW_PAUSE"] == "\(step):\(moment)" { FileManager.default.createFile(atPath: env["OHPHEW_HOME"]! + "/paused", contents: nil); sleep(1) }
        #endif
    }
}

extension Session {
    /// Completes a restore that was killed half-way. Returns what it did, if anything.
    func recover() throws -> Report? {
        var last: Report?
        store.releaseReserveIfLow()
        for t in Transaction.all(self) where t.report == nil { last = try t.finish() }
        return last
    }

    /// `selection` nil means everything. Items that changed after the session are left alone unless `replaceNewer`.
    func restore(_ selection: [String]?, replaceNewer: Bool = false) throws -> Report {
        _ = try recover()
        store.releaseReserveIfLow()
        try stop()
        let r = try Review(self)
        let chosen = try selection.map { try $0.flatMap { try pick($0, r) } } ?? r.rows
        let t = try Transaction.create(self)
        let report = try t.begin(plan(chosen, r, t.dir, replaceNewer, everything: selection == nil))
        store.fillReserve()
        return report
    }

    func undoRestore(replaceNewer: Bool = false) throws -> Report {
        _ = try recover()
        guard let last = Transaction.all(self).last(where: { !$0.undone && $0.report?.undoing == false }) else { throw Failure("There is no restore to undo.") }
        let marks = last.marks(), skip = (try last.plan().skip ?? Skip()).updated()
        var steps: [Step] = []
        for (i, s) in try last.plan().steps.enumerated().reversed() where marks[i]?.done == true {
            var u = s
            u.source = nil
            u.expect = marks[i]!.print
            switch s.kind {
            case .put: u.kind = .take
            case .take: u.kind = .put
            case .swap: break
            case .move: (u.path, u.to) = (s.to!, s.path)
            case .meta: (u.source, u.item) = (s.item, s.item + ".undo")
            }
            if replaceNewer, u.kind != .put, u.kind != .meta { u.expect = try fingerprint(u.path, skip) }
            steps.append(u)
        }
        let t = try Transaction.create(self)
        return try t.begin(.init(steps: steps, report: Report(undoing: true), undoes: last.dir, skip: skip, dates: try last.plan().oldDates))
    }

    var canUndoRestore: Bool { Transaction.all(self).contains { !$0.undone && $0.report?.undoing == false && ($0.report?.files ?? 0) > 0 } }

    /// Finds the changes a person means by a path: a listed line, everything below a folder, or one item inside a listed folder.
    private func pick(_ raw: String, _ r: Review) throws -> [Change] {
        let path = try resolve(raw)
        let rows = r.rows.filter { isInside($0.path, path) || $0.from.map { isInside($0, path) } ?? false }
        if !rows.isEmpty { return rows }
        guard let row = r.rows.first(where: { $0.whole && (isInside(path, $0.path) || $0.from.map { isInside(path, $0) } ?? false) }) else {
            throw Failure("No recorded change at \(pretty(path)).")
        }
        let tree = row.kind == .created ? r.after : r.before
        if row.kind != .moved, let e = tree[path] {
            return [Change(kind: row.kind, path: path, isFolder: e.isDir, whole: e.isDir, files: tree.inside(path).lazy.filter { !$0.isDir }.count)]
        }
        return r.changes.filter { isInside($0.path, path) || isInside($0.from ?? "", path) }
    }

    private func plan(_ chosen: [Change], _ r: Review, _ dir: String, _ force: Bool, everything: Bool) -> Transaction.Plan {
        var report = Report(everything: everything)
        var early: [Step] = [], folders: [Step] = [], moves: [Step] = [], swaps: [Step] = [], takes: [Step] = [], puts: [Step] = [], empties: [Step] = [], late: [Step] = []
        var parents = Set<String>(), planned = Set<String>()

        func step(_ kind: Step.Kind, _ path: String, files: Int = 1) -> Step { Step(kind: kind, path: path, item: "", files: files) }
        func displaced(_ path: String) -> String { fingerprint(r.live.inside(path)) }
        /// Folders that must exist again before something can go back into them.
        func need(_ path: String) {
            let p = parent(path)
            parents.insert(p)
            guard r.live[p] == nil, let e = r.before[p], e.isDir, planned.insert(p).inserted else { return }
            need(p)
            var s = step(.put, p, files: 0); s.source = r.before.content(p); s.shallow = true
            folders.append(s)
            meta(p)
        }
        func meta(_ path: String, first: Bool = false, counted: Bool = false) {
            var s = step(.meta, path, files: counted ? 1 : 0); s.source = r.before.content(path)
            if first { early.append(s) } else { late.append(s) }
        }
        func put(_ path: String, files: Int = 1) {
            need(path)
            var s = step(.put, path, files: files); s.source = r.before.content(path)
            puts.append(s)
        }
        func swap(_ path: String) {
            parents.insert(parent(path))
            var s = step(.swap, path); s.source = r.before.content(path); s.expect = displaced(path)
            swaps.append(s)
        }
        func take(_ path: String, files: Int = 1) {
            parents.insert(parent(path))
            var s = step(.take, path, files: files); s.expect = displaced(path)
            takes.append(s)
        }
        func move(_ from: String, _ to: String, files: Int = 1) {
            need(to); parents.insert(parent(from))
            var s = step(.move, from, files: files); s.to = to; s.expect = displaced(from)
            moves.append(s)
        }
        func conflict(_ path: String) -> Bool { if !force { report.newer.append(path) }; return !force }

        func one(_ c: Change) {
            let here = r.live[c.path]
            switch c.kind {
            case .deleted:
                if !r.differs.contains(c.path) { return }
                if c.isFolder {
                    if here == nil { need(c.path + "/x") } else if here?.isDir == false, !conflict(c.path) { swap(c.path) }
                } else if here == nil { put(c.path) } else if !conflict(c.path) { swap(c.path) }
            case .created:
                guard let here else { return }
                if c.isFolder && here.isDir {
                    parents.formUnion([c.path, parent(c.path)])
                    var s = step(.take, c.path, files: 0); s.shallow = true
                    s.expect = fingerprint(r.live.inside(c.path).prefix(1))
                    empties.append(s)
                } else if r.touchedSince(c.path, inside: here.isDir) ? !conflict(c.path) : true { take(c.path) }
            case .edited:
                if !r.differs.contains(c.path) { return }
                if c.isFolder {
                    guard here?.isDir == true, let old = r.before[c.path] else { return }
                    meta(c.path, first: old.mode & S_IWUSR != 0, counted: true)
                    return
                }
                if r.touchedSince(c.path, inside: true), conflict(c.path) { return }
                if here == nil { put(c.path) } else { swap(c.path) }
            case .moved:
                let from = c.from!
                if !r.differs.contains(from) && here == nil { return }
                if c.isFolder {
                    if r.live[from] == nil { need(from + "/x") }
                    if here != nil { one(Change(kind: .created, path: c.path, isFolder: true)) }
                    return
                }
                let clean = r.live[from] == nil && here != nil && !r.newer.contains(c.path)
                if clean && c.detail == nil { return move(c.path, from) }
                if !clean, conflict(c.path) { return }
                if here != nil { take(c.path) }
                if r.live[from] == nil { put(from) } else if r.differs.contains(from) { swap(from) }
            }
        }

        for c in chosen {
            let place = c.from ?? c.path
            if c.whole && !r.touchedSince(c.path, inside: true) && !r.touchedSince(place, inside: true) {
                let there = r.live[c.path] != nil
                if c.kind == .deleted && !there { put(c.path, files: c.files); continue }
                if c.kind == .created && there { take(c.path, files: c.files); continue }
                if c.kind == .moved && there && r.live[place] == nil { move(c.path, place, files: c.files); continue }
            }
            if !c.whole { one(c); continue }
            for leaf in r.changes where isInside(leaf.from ?? leaf.path, place) && leaf.kind == c.kind { one(leaf) }
        }
        for path in info.skipped where chosen.contains(where: { isInside(path, $0.from ?? $0.path) }) && r.live[path] == nil && r.before[path] != nil && !chosen.contains(where: { $0.kind == .moved && isInside(path, $0.from!) }) {
            report.failed.append("\(pretty(path)): there is no stored copy, because it could not be read when protection started.")
        }
        empties.sort { $0.path.utf8.count > $1.path.utf8.count }  // innermost first
        var steps = early + folders + moves + swaps + takes + puts + empties + late
        for i in steps.indices { steps[i].item = "\(dir)/\(i)" }
        if everything {  // also folders whose only trace is a new date, e.g. a file was made and removed again
            for (t, other) in [(r.before, r.live), (r.live, r.before)] { for e in t.entries where e.isDir && other[e.path]?.mtime != e.mtime { parents.insert(e.path) } }
        }
        func dates(_ t: Tree) -> [String: Int64] { Dictionary(uniqueKeysWithValues: parents.compactMap { p in t[p].flatMap { $0.isDir ? (p, $0.mtime) : nil } }) }
        return .init(steps: steps, report: report, skip: info.skip, dates: dates(r.before), oldDates: dates(r.live))
    }
}
