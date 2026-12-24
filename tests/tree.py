"""Independent description of a folder: everything a restore must bring back. Shares no code with the app."""
import ctypes, hashlib, os, stat, subprocess

_c = ctypes.CDLL(None, use_errno=True)
_c.listxattr.restype = _c.getxattr.restype = ctypes.c_ssize_t
NOFOLLOW = 1


def xattrs(path):
    p = os.fsencode(path)
    n = _c.listxattr(p, None, 0, NOFOLLOW)
    if n <= 0: return ()
    buf = ctypes.create_string_buffer(n); _c.listxattr(p, buf, n, NOFOLLOW)
    out = []
    for name in sorted(x for x in buf.raw[:n].split(b"\0") if x):
        if name == b"com.apple.provenance": continue  # stamped by macOS itself on whoever writes; not user data
        size = _c.getxattr(p, name, None, 0, 0, NOFOLLOW)
        val = ctypes.create_string_buffer(max(size, 1)); _c.getxattr(p, name, val, size, 0, NOFOLLOW)
        out.append((name.decode(), val.raw[:size]))
    return tuple(out)


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while b := f.read(1 << 20): h.update(b)
    return h.hexdigest()


def describe(root, times=True):
    """{relative path (raw bytes): (type, mode, flags, xattrs, mtime_ns, content)}"""
    out = {}
    def visit(full, rel):
        st = os.lstat(full)
        kind = stat.S_IFMT(st.st_mode)
        content = sha(full) if stat.S_ISREG(st.st_mode) else os.readlink(full) if stat.S_ISLNK(st.st_mode) else None
        out[rel] = (kind, stat.S_IMODE(st.st_mode), st.st_flags & 0xFFFF, xattrs(full), st.st_mtime_ns if times else 0, content)
        if stat.S_ISDIR(st.st_mode):
            for name in sorted(os.listdir(full)): visit(full + b"/" + name, rel + b"/" + name if rel else name)
    visit(os.fsencode(root), b"")
    return out


def acls(root):
    return subprocess.run(["ls", "-leR", root], capture_output=True, text=True).stdout.count(" allow ")


def diff(a, b):
    lines = []
    for p in sorted(set(a) | set(b)):
        if a.get(p) != b.get(p): lines.append(f"{p!r}: {a.get(p)} -> {b.get(p)}")
    return lines
