// Compares two states of the protected folders and says in plain words what is different.
import Darwin
import Foundation

/// One state of all protected folders. `content` maps a path to where its bytes are kept (the folder itself, or a stored copy).
struct Tree {
    var entries: [Entry]
    var stored: [(folder: String, copy: String)] = []
    private(set) var index: [String: Int] = [:]
    private(set) var end: [Int] = []  // entries[i..<end[i]] is everything inside entry i

    init(_ entries: [Entry], stored: [(folder: String, copy: String)] = []) {
        self.entries = entries; self.stored = stored
        index.reserveCapacity(entries.count)
        end = Array(repeating: entries.count, count: entries.count)
        var open: [Int] = []
        for (i, e) in entries.enumerated() {
            while let last = open.last, !isInside(e.path, entries[last].path) { end[last] = i; open.removeLast() }
            index[e.path] = i
            if e.isDir { open.append(i) } else { end[i] = i + 1 }
        }
    }
    subscript(path: String) -> Entry? { index[path].map { entries[$0] } }
    func inside(_ path: String) -> ArraySlice<Entry> { index[path].map { entries[$0..<end[$0]] } ?? [] }
    func content(_ path: String) -> String {
        for s in stored where isInside(path, s.folder) { return s.copy + path.dropFirst(s.folder.count) }
        return path
    }
}

struct Change: Codable {
    enum Kind: String, Codable { case created, deleted, edited, moved }
    var kind: Kind
    var path: String
    var from: String?          // moved: where it was
    var isFolder = false
    var whole = false          // stands for the folder and everything in it
    var files = 1              // number of files this line covers
    var detail: String?
    var modified: Double?      // seconds since 1970, when known

    /// One plain line. Paths are shown from the protected folder down.
    func words(_ folders: [String]) -> String {
        let pretty = { (p: String) in shortened(p, folders) }
        let thing = isFolder ? "folder " : ""
        let count = whole ? " (\(files) file\(files == 1 ? "" : "s"))" : ""
        let extra = detail.map { " [\($0)]" } ?? ""
        switch kind {
        case .created: return "Created  \(thing)\(pretty(path))\(count)\(extra)"
        case .deleted: return "Deleted  \(thing)\(pretty(path))\(count)\(extra)"
        case .edited: return "Edited   \(thing)\(pretty(path))\(extra)"
        case .moved:
            let renamed = parent(from!) == parent(path)
            return "\(renamed ? "Renamed " : "Moved   ") \(thing)\(pretty(from!)) → \(renamed ? lastName(path) : pretty(path))\(count)\(extra)"
        }
    }
}

func shortened(_ path: String, _ folders: [String]) -> String {
    guard let f = folders.first(where: { isInside(path, $0) }) else { return pretty(path) }
    if path == f { return lastName(f) }
    return folders.count == 1 ? String(path.dropFirst(f.count + 1)) : lastName(f) + path.dropFirst(f.count)
}

/// "7 files deleted, 1 edited, 2 moved or renamed, 3 new"
func headline(_ rows: [Change], trashed: Int = 0) -> String {
    var n: [Change.Kind: Int] = [:]
    for r in rows where !r.isFolder || r.whole || r.kind == .edited { n[r.kind, default: 0] += r.files }
    if let d = n[.deleted], trashed > 0 { n[.deleted] = d > trashed ? d - trashed : nil }
    var parts = [(Change.Kind.deleted, "deleted"), (.edited, "edited"), (.moved, "moved or renamed"), (.created, "new")].compactMap { k, w in n[k].map { "\($0) \(w)" } }
    if trashed > 0 { parts.insert("\(trashed) moved to Trash", at: n[.deleted] == nil ? 0 : 1) }
    return parts.joined(separator: ", ")
}

/// nil when both are the same; otherwise what differs.
private func difference(_ x: Entry, _ a: Tree, _ y: Entry, _ b: Tree) -> String? {
    if x.type != y.type { return "replaced by a different kind of item" }
    if x.ino == y.ino && x.ctime == y.ctime && x.size == y.size { return nil }  // macOS bumps ctime on every change
    if x.cloudOnly || y.cloudOnly { return x.size == y.size && x.mtime == y.mtime ? nil : "" }  // moved to or from iCloud is no edit
    let p = a.content(x.path), q = b.content(y.path)
    if x.type == S_IFREG && (x.size != y.size || !sameContent(p, q)) { return "" }
    if x.type == S_IFLNK && (try? FileManager.default.destinationOfSymbolicLink(atPath: p)) != (try? FileManager.default.destinationOfSymbolicLink(atPath: q)) { return "link points elsewhere" }
    if x.mode != y.mode { return "permissions changed" }
    if (x.flags ^ y.flags) & 0xFFFF & ~UInt32(UF_TRACKED | UF_COMPRESSED) != 0 { return "lock or hidden setting changed" }
    if attributes(p) != attributes(q) || accessList(p) != accessList(q) { return "tags or access changed" }
    if !x.isDir && x.mtime != y.mtime { return "only the date changed" }
    return nil
}

/// Every changed item, one by one. Items inside a folder that turned into something else are covered by that folder.
func compare(_ a: Tree, _ b: Tree) -> [Change] {
    let both = a.entries.filter { b.index[$0.path] != nil }
    var notes = [String?](repeating: nil, count: both.count)
    notes.withUnsafeMutableBufferPointer { out in
        nonisolated(unsafe) let out = out
        DispatchQueue.concurrentPerform(iterations: (both.count + 255) / 256) { chunk in
            for i in chunk * 256..<min(both.count, (chunk + 1) * 256) { out[i] = difference(both[i], a, b[both[i].path]!, b) }
        }
    }
    var out: [Change] = []
    var replaced: [String] = []
    for (x, note) in zip(both, notes) {
        guard let note else { continue }
        let y = b[x.path]!
        if x.type != y.type { replaced.append(x.path) }
        out.append(Change(kind: .edited, path: x.path, isFolder: x.isDir && y.isDir, detail: note.isEmpty ? nil : note, modified: Double(y.mtime) / 1e9))
    }
    let covered = { (p: String) in replaced.contains { isInside(p, $0) } }
    let gone = a.entries.filter { b.index[$0.path] == nil && !covered($0.path) }
    var goneByID = Dictionary(gone.map { ($0.ino, $0) }, uniquingKeysWith: { x, _ in x })
    for y in b.entries where a.index[y.path] == nil && !covered(y.path) {
        if let x = goneByID[y.ino], x.type == y.type {
            goneByID[y.ino] = nil
            let note = difference(x, a, y, b)
            out.append(Change(kind: .moved, path: y.path, from: x.path, isFolder: y.isDir, detail: note.map { $0.isEmpty ? "and edited" : $0 }))
        } else {
            out.append(Change(kind: .created, path: y.path, isFolder: y.isDir, modified: Double(y.mtime) / 1e9))
        }
    }
    let moved = Set(out.compactMap(\.from))
    for x in gone where !moved.contains(x.path) { out.append(Change(kind: .deleted, path: x.path, isFolder: x.isDir)) }
    return out
}

/// Turns item-by-item changes into short lines: a folder that was wholly created, deleted or moved becomes one line.
func summarize(_ changes: [Change], _ a: Tree, _ b: Tree) -> [Change] {
    var kindAt: [String: Change] = [:]  // by old path for deleted/moved, by new path for created
    for c in changes where c.kind != .edited { kindAt[c.from ?? c.path] = c }
    var out: [Change] = []
    func fileCount(_ s: ArraySlice<Entry>) -> Int { s.lazy.filter { !$0.isDir }.count }
    let order = changes.sorted { ($0.from ?? $0.path).utf8.count < ($1.from ?? $1.path).utf8.count }  // parents first
    var wholeOld = Set<String>(), wholeNew = Set<String>()
    func under(_ path: String, _ set: Set<String>) -> Bool {
        if set.isEmpty { return false }
        var p = parent(path)
        while !p.isEmpty { if set.contains(p) { return true }; p = parent(p) }
        return false
    }
    for c in order {
        if c.kind == .deleted || c.kind == .moved, under(c.from ?? c.path, wholeOld) { continue }
        if c.kind == .created, under(c.path, wholeNew) { continue }
        var c = c
        if c.isFolder && c.kind != .edited {
            let old = a.inside(c.from ?? c.path), new = b.inside(c.path)
            switch c.kind {
            case .deleted: c.whole = old.allSatisfy { kindAt[$0.path]?.kind == .deleted }
            case .created: c.whole = new.allSatisfy { kindAt[$0.path]?.kind == .created }
            case .moved:
                c.whole = c.detail == nil && old.count == new.count && old.allSatisfy {
                    guard let m = kindAt[$0.path], m.kind == .moved, m.detail == nil else { return false }
                    return m.path == c.path + $0.path.dropFirst(c.from!.count)
                }
            case .edited: break
            }
            if c.whole {
                c.files = fileCount(c.kind == .created ? new : old)
                if c.kind == .created { wholeNew.insert(c.path) } else { wholeOld.insert(c.from ?? c.path) }
            }
        }
        out.append(c)
    }
    return out.sorted { $0.path < $1.path }
}
