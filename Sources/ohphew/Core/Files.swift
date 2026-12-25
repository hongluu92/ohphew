// Thin layer over the macOS file calls: listing a folder, cloning it faithfully, copying metadata, safe renames.
import CryptoKit
import Darwin
import Foundation

struct Failure: Error, CustomStringConvertible {
    let description: String
    var code: Int32 = 0
    init(_ text: String) { description = text }
    init(_ code: Int32, _ path: String) { self.code = code; description = "\(pretty(path)): \(String(cString: strerror(code)))" }
}

func pretty(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

func parent(_ path: String) -> String { String(path[..<(path.lastIndex(of: "/") ?? path.startIndex)]) }
func lastName(_ path: String) -> String { String(path[path.index(after: path.lastIndex(of: "/") ?? path.startIndex)...]) }
func isInside(_ path: String, _ folder: String) -> Bool { path == folder || path.hasPrefix(folder + "/") }

struct Entry {
    var path: String
    var mode: UInt16, flags: UInt32, size: Int64, ino: UInt64, mtime: Int64, ctime: Int64
    var type: UInt16 { mode & S_IFMT }
    var isDir: Bool { type == S_IFDIR }
    var cloudOnly: Bool { flags & UInt32(SF_DATALESS) != 0 }

    init(_ path: String, _ st: stat) {
        self.path = path
        mode = st.st_mode; flags = st.st_flags; ino = st.st_ino
        size = st.st_mode & S_IFMT == S_IFDIR ? 0 : st.st_size
        mtime = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        ctime = Int64(st.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(st.st_ctimespec.tv_nsec)
    }
    init?(line: Substring) {
        let f = line.split(separator: " ", maxSplits: 6, omittingEmptySubsequences: false)
        guard f.count == 7, let m = UInt16(f[0]), let fl = UInt32(f[1]), let s = Int64(f[2]), let i = UInt64(f[3]),
              let mt = Int64(f[4]), let ct = Int64(f[5]) else { return nil }
        (mode, flags, size, ino, mtime, ctime, path) = (m, fl, s, i, mt, ct, String(f[6]))
    }
    var line: String { "\(mode) \(flags) \(size) \(ino) \(mtime) \(ctime) \(path)" }
}

func lookup(_ path: String) -> Entry? {
    var st = stat()
    return lstat(path, &st) == 0 ? Entry(path, st) : nil
}

/// Finder rewrites .DS_Store whenever a folder is opened, so it is never reported as a change.
let ignoredName = ".DS_Store"

/// Downloaded libraries: large, quick to install again, and rewritten thousands of files at a time. They are neither stored
/// nor compared. Build folders are not on the list, because people also keep real work in folders called "build".
func isLibrary(_ path: String) -> Bool {
    let name = lastName(path)
    return name == "node_modules" || (name == ".venv" || name == "venv") && lookup(path + "/pyvenv.cfg") != nil
}

/// Folders inside the protected ones that someone chose to leave out. Known by path, so that a build folder that is deleted and
/// made again stays left out; and by number, so that it still is when the folder around it gets another name.
struct Skip: Codable {
    var paths: [String] = [], ids: [UInt64] = []
    func has(_ path: String, _ id: UInt64) -> Bool {
        !paths.isEmpty && (paths.contains(path) || ids.contains(id) && paths.contains { lastName($0) == lastName(path) })
    }
    /// The same folders with the numbers they have now; one that is gone keeps those it had.
    func updated() -> Skip { Skip(paths: paths, ids: Array(Set(ids + paths.compactMap { lookup($0)?.ino })).sorted()) }
}

/// Where the item with this number is now, even in the Trash, which apps may not list. APFS never uses a number twice.
func place(of id: UInt64, on volume: inout fsid_t) -> String? {
    var b = [CChar](repeating: 0, count: 4096)
    return fsgetpath(&b, b.count, &volume, id) > 0 ? String(cString: b) : nil
}
func volume(_ path: String) -> fsid_t { var s = statfs(); statfs(path, &s); return s.f_fsid }

/// Everything under `root` (parents before children). Empty if root does not exist. Libraries are left out and handed to
/// `library` instead; `complete` lists them too.
func list(_ root: String, skip: Skip = Skip(), complete: Bool = false, library: (String) -> Void = { _ in }) throws -> [Entry] {
    guard lookup(root) != nil else { return [] }
    var out: [Entry] = []
    let arg = strdup(root); defer { free(arg) }
    var argv: [UnsafeMutablePointer<CChar>?] = [arg, nil]
    guard let walk = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw Failure(errno, root) }
    defer { fts_close(walk) }
    var device: dev_t?
    while let e = fts_read(walk) {
        let info = Int32(e.pointee.fts_info)
        if info == FTS_DP { continue }
        let path = String(cString: e.pointee.fts_path)
        if info == FTS_DNR {
            // Never mistake "not allowed to look" for "everything was deleted".
            if path == root { throw Failure("macOS does not let OhPhew read \(pretty(root)). Allow it in System Settings, Privacy & Security, Files and Folders.") }
            continue
        }
        guard info != FTS_NS, info != FTS_ERR, let st = e.pointee.fts_statp?.pointee else { continue }  // vanished while listing
        if device == nil { device = st.st_dev }
        if st.st_dev != device { throw Failure("\(pretty(path)) is on another disk. Protect it separately.") }
        if path.hasSuffix("/" + ignoredName) { continue }
        if !complete, info == FTS_D, path != root, skip.has(path, UInt64(st.st_ino)) || isLibrary(path) { fts_set(walk, e, FTS_SKIP); library(path); continue }
        out.append(Entry(path, st))
    }
    return out
}

/// Identity of a file or whole folder. Survives renames, changes on any edit. Folder dates and permissions are left out
/// because putting children back alters them.
func fingerprint(_ items: ArraySlice<Entry>) -> String {
    guard let base = items.first?.path.utf8.count else { return "" }
    var h = SHA256()
    for e in items {
        let own = e.isDir ? "d \(e.ino)" : "\(e.mode) \(e.flags) \(e.size) \(e.ino) \(e.mtime)"
        h.update(data: Data("\(own) \(String(decoding: e.path.utf8.dropFirst(base), as: UTF8.self))\0".utf8))
    }
    return h.finalize().prefix(12).map { String(format: "%02x", $0) }.joined()
}
func fingerprint(_ path: String, _ skip: Skip = Skip()) throws -> String { fingerprint(try list(path, skip: skip)[...]) }

// MARK: Metadata

/// macOS adds these by itself when a file is written or opened.
private let systemAttributes: Set<String> = ["com.apple.provenance", "com.apple.lastuseddate#PS"]

func attributes(_ path: String) -> [String: Data] {
    let n = listxattr(path, nil, 0, XATTR_NOFOLLOW)
    guard n > 0 else { return [:] }
    var names = [CChar](repeating: 0, count: n)
    guard listxattr(path, &names, n, XATTR_NOFOLLOW) > 0 else { return [:] }
    var out: [String: Data] = [:]
    for raw in names.split(separator: 0) {
        let name = String(decoding: raw.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if systemAttributes.contains(name) { continue }
        let size = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
        var value = Data(count: max(size, 0))
        if size > 0 { _ = value.withUnsafeMutableBytes { getxattr(path, name, $0.baseAddress, size, 0, XATTR_NOFOLLOW) } }
        out[name] = value
    }
    return out
}

func accessList(_ path: String) -> String? {
    guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return nil }
    defer { acl_free(UnsafeMutableRawPointer(acl)) }
    guard let text = acl_to_text(acl, nil) else { return nil }
    defer { acl_free(text) }
    return String(cString: text)
}

private func copyAccessList(from src: String, to dst: String) {
    let acl = acl_get_link_np(src, ACL_TYPE_EXTENDED) ?? (accessList(dst) == nil ? nil : acl_init(0))
    guard let acl else { return }
    acl_set_link_np(dst, ACL_TYPE_EXTENDED, acl)
    acl_free(UnsafeMutableRawPointer(acl))
}

func setDate(_ path: String, _ modified: Int64) {
    let times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)), timespec(tv_sec: Int(modified / 1_000_000_000), tv_nsec: Int(modified % 1_000_000_000))]
    utimensat(AT_FDCWD, path, times, AT_SYMLINK_NOFOLLOW)
}

/// Makes the permissions, tags, access list and dates of folder `dst` equal to those of `src`.
func copyMetadata(from src: String, to dst: String) {
    guard let s = lookup(src) else { return }
    let want = attributes(src), have = attributes(dst)
    for name in have.keys where want[name] == nil { removexattr(dst, name, XATTR_NOFOLLOW) }
    for (name, v) in want where have[name] != v { _ = v.withUnsafeBytes { setxattr(dst, name, $0.baseAddress, v.count, 0, XATTR_NOFOLLOW) } }
    copyAccessList(from: src, to: dst)
    lchmod(dst, s.mode & 0o7777)
    lchflags(dst, s.flags & 0xFFFF)
    setDate(dst, s.mtime)
}

/// Files that exist only in iCloud must never be downloaded just because we looked at them.
func neverDownloadFromCloud() { setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) }

// MARK: Cloning

/// Copy-on-write copy of a file or folder: no file data is duplicated. clonefile() alone drops access lists, setuid bits
/// and folder dates, so those are repaired afterwards. Files that cannot be read are skipped and reported.
func clone(_ src: String, to dst: String, skip: Skip = Skip(), skipped: (String) -> Void) throws {
    // A folder with a library somewhere inside is rebuilt level by level, everything else is cloned in one go.
    var libraries = Set<String>(), around = Set<String>()
    _ = try list(src, skip: skip) { libraries.insert($0) }
    for l in libraries { var p = parent(l); while isInside(p, src), around.insert(p).inserted { p = parent(p) } }
    try cloneData(src, dst, libraries, around, skipped)
    var folders: [(String, Int64)] = []
    let cut = src.utf8.count
    for e in try list(src, skip: skip) {
        let copy = dst + String(decoding: e.path.utf8.dropFirst(cut), as: UTF8.self)
        if e.isDir { folders.append((copy, e.mtime)) }
        if e.mode & (S_ISUID | S_ISGID) != 0 { lchmod(copy, e.mode & 0o7777) }
        if let acl = acl_get_link_np(e.path, ACL_TYPE_EXTENDED) {
            acl_set_link_np(copy, ACL_TYPE_EXTENDED, acl)
            acl_free(UnsafeMutableRawPointer(acl))
        }
    }
    for (copy, date) in folders.reversed() { setDate(copy, date) }
}

private func cloneData(_ src: String, _ dst: String, _ libraries: Set<String>, _ around: Set<String>, _ skipped: (String) -> Void) throws {
    if libraries.contains(src) { return }
    if !around.contains(src) {
        if clonefile(src, dst, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        let code = errno
        if [ENOSPC, EDQUOT, EXDEV, EEXIST].contains(code) { throw Failure(code, dst) }
    }
    if lookup(src) == nil { return }  // vanished meanwhile
    guard let e = lookup(src), e.isDir, let names = try? FileManager.default.contentsOfDirectory(atPath: src) else { skipped(src); return }
    // One bad file makes clonefile refuse the whole folder: go one level down so only that file is lost.
    guard mkdir(dst, 0o700) == 0 else { throw Failure(errno, dst) }
    for name in names { try cloneData(src + "/" + name, dst + "/" + name, libraries, around, skipped) }
    copyMetadata(from: src, to: dst)
}

private func readOnlyFolderMode(_ path: String) -> UInt16? {
    guard let e = lookup(path), e.isDir, e.mode & S_IWUSR == 0 else { return nil }
    return e.mode & 0o7777
}

private func liftAccessList(_ path: String) -> acl_t? {
    guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED), let none = acl_init(0) else { return nil }
    acl_set_link_np(path, ACL_TYPE_EXTENDED, none)
    acl_free(UnsafeMutableRawPointer(none))
    return acl
}

/// Rename that never overwrites (or atomically swaps), never follows a symlink out of the folder, and copes with locked files.
func moveItem(_ a: String, _ b: String, swap: Bool = false) throws {
    let locked = UInt32(UF_IMMUTABLE | UF_APPEND)
    let fa = (lookup(a)?.flags ?? 0) & 0xFFFF, fb = swap ? (lookup(b)?.flags ?? 0) & 0xFFFF : 0
    if fa & locked != 0 { lchflags(a, fa & ~locked) }
    if fb & locked != 0 { lchflags(b, fb & ~locked) }
    // macOS refuses to move a read-only folder to another parent, even for its owner.
    let ma = readOnlyFolderMode(a), mb = swap ? readOnlyFolderMode(b) : nil
    if let ma { chmod(a, ma | S_IWUSR) }
    if let mb { chmod(b, mb | S_IWUSR) }
    let noSymlinks: UInt32 = 0x10  // RENAME_NOFOLLOW_ANY
    let rename = { renamex_np(a, b, UInt32(swap ? RENAME_SWAP : RENAME_EXCL) | noSymlinks) == 0 }
    var ok = rename(), code = errno
    if !ok && (code == EACCES || code == EPERM) {  // perhaps an access list that says "deny delete": lift it for the rename only
        let la = liftAccessList(a), lb = swap ? liftAccessList(b) : nil
        if la != nil || lb != nil {
            ok = rename(); code = errno
            if let la { acl_set_link_np(ok ? b : a, ACL_TYPE_EXTENDED, la); acl_free(UnsafeMutableRawPointer(la)) }
            if let lb { acl_set_link_np(ok ? a : b, ACL_TYPE_EXTENDED, lb); acl_free(UnsafeMutableRawPointer(lb)) }
        }
    }
    if let ma { chmod(ok ? b : a, ma) }
    if let mb { chmod(ok ? a : b, mb) }
    if fa & locked != 0 { lchflags(ok ? b : a, fa) }
    if fb & locked != 0 { lchflags(ok ? a : b, fb) }
    if !ok { throw Failure(code, code == EEXIST ? b : a) }
}

/// Deletes one of the app's own stored copies, including locked or read-only files in it, and folders with an access list
/// that forbids it: macOS puts "everyone deny delete" on Desktop and Documents, and a copy has it too.
func destroyStored(_ path: String) throws {
    guard lookup(path) != nil else { return }
    let arg = strdup(path); defer { free(arg) }
    var argv: [UnsafeMutablePointer<CChar>?] = [arg, nil]
    guard let walk = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw Failure(errno, path) }
    // A folder is seen before it is opened, so it can still be made readable in time.
    while let e = fts_read(walk) {
        guard Int32(e.pointee.fts_info) != FTS_DP, let item = e.pointee.fts_path, let st = e.pointee.fts_statp?.pointee else { continue }
        let name = String(cString: item)
        if st.st_flags & 0xFFFF != 0 { lchflags(item, 0) }
        if let acl = liftAccessList(name) { acl_free(UnsafeMutableRawPointer(acl)) }
        if Int32(e.pointee.fts_info) == FTS_D { chmod(item, 0o700) }
    }
    fts_close(walk)
    do { try FileManager.default.removeItem(atPath: path) } catch {
        guard lookup(path) != nil else { return }
        let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code
        throw Failure(Int32(code ?? Int(EIO)), path)
    }
}

func freeSpace(_ path: String) -> Int64 {
    var s = statfs()
    return statfs(path, &s) == 0 ? Int64(s.f_bavail) * Int64(s.f_bsize) : 0
}

func sameContent(_ a: String, _ b: String) -> Bool {
    let fa = open(a, O_RDONLY | O_NOFOLLOW), fb = open(b, O_RDONLY | O_NOFOLLOW)
    defer { close(fa); close(fb) }
    guard fa >= 0, fb >= 0 else { return false }
    let n = 1 << 18
    let x = UnsafeMutableRawPointer.allocate(byteCount: n * 2, alignment: 16); defer { x.deallocate() }
    while true {
        let p = read(fa, x, n), q = read(fb, x + n, n)
        if p != q || p < 0 { return false }
        if p == 0 { return true }
        if memcmp(x, x + n, p) != 0 { return false }
    }
}
