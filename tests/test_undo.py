"""Black-box tests: drive the real command line on temp folders and compare every file by hash and metadata.
Run: swift build && python3 -m unittest discover -s tests"""
import contextlib, fcntl, json, os, random, shutil, signal, subprocess, tempfile, threading, time, unicodedata, unittest
from pathlib import Path
from tree import acls, describe, diff

BIN = os.environ.get("OHPHEW_BIN", str(Path(__file__).parent.parent / ".build/debug/ohphew"))


def enough_disk():
    """These tests must never be what fills somebody's disk."""
    s = os.statvfs(tempfile.gettempdir())
    return s.f_bavail * s.f_frsize > 3 << 30


class Case(unittest.TestCase):
    maxDiff = None

    def run(self, result=None):
        if not enough_disk(): raise SystemExit("Stopped: less than 3 GB free on this Mac.")
        return super().run(result)

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp(prefix="ohphew-test-"))
        self.addCleanup(self.clean)
        self.home, self.w = self.tmp + "/store", self.tmp + "/work"
        os.mkdir(self.w)

    def clean(self):
        for d in Path(self.tmp).glob("store*/*.noindex"): d.chmod(0o700)
        subprocess.run(["chflags", "-R", "nouchg", self.tmp], stderr=subprocess.DEVNULL)
        subprocess.run(["chmod", "-RN", self.tmp], stderr=subprocess.DEVNULL)
        subprocess.run(["chmod", "-R", "u+rwX", self.tmp], stderr=subprocess.DEVNULL)
        shutil.rmtree(self.tmp)

    def cli(self, *args, code=0, **env):
        r = subprocess.run([BIN, *args], capture_output=True, text=True, env={**os.environ, "OHPHEW_HOME": self.home, **env})
        if code is not None: self.assertEqual(r.returncode, code, f"{args}\n{r.stdout}{r.stderr}")
        return r.stdout + r.stderr

    @contextlib.contextmanager
    def storage(self):
        """Look into the app's storage, which is closed whenever the app is not using it. Waits its turn like the app does."""
        dirs = [d for d in (Path(self.home, n + ".noindex") for n in ("sessions", "undos", "checkpoints")) if d.exists()]
        if not dirs: yield; return
        with open(self.home + "/lock", "a") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            for d in dirs: d.chmod(0o700)
            try: yield
            finally:
                for d in dirs: d.chmod(0)

    def write(self, rel, data=b"x"):
        p = Path(self.w, rel); p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data if isinstance(data, bytes) else data.encode())
        os.utime(p, (1.6e9, 1.6e9 + len(rel)))
        return str(p)

    def read(self, rel): return Path(self.w, rel).read_text()
    def changes(self): return json.loads(self.cli("changes", "--json"))
    def lines(self): return [(c["kind"], os.path.relpath(c["path"], self.w), c["files"]) for c in self.changes()]

    def same(self, want, times=True, root=None, msg=""):
        self.assertEqual(diff(want, describe(root or self.w, times)), [], msg)

    def round_trip(self, agent, stop=True):
        """start, let `agent` loose, restore all, compare with before; undo the restore, compare with after; restore again."""
        before = describe(self.w); self.cli("start", self.w)
        agent(); after = describe(self.w)
        if stop: self.cli("stop")
        shown = self.lines()
        self.cli("restore", "--all"); self.same(before, msg="after restore")
        self.assertTrue(all(c["state"] == "restored" for c in self.changes()))
        self.cli("undo-restore"); self.same(after, msg="after undoing the restore")
        self.cli("restore", "--all"); self.same(before, msg="after restoring again")
        return shown

    def sample(self):
        for i in range(6): self.write(f"Invoices/2025/inv{i}.txt", f"invoice {i}")
        self.write("Invoices/summary.txt", "sum"); self.write("notes.txt", "notes"); self.write("photos/a/b/c/deep.jpg", os.urandom(9000))


class Changes(Case):
    def test_delete_nested_folder(self):
        self.sample()
        self.assertEqual(self.round_trip(lambda: shutil.rmtree(self.w + "/Invoices")), [("deleted", "Invoices", 7)])

    def test_wipe_protected_folder_itself(self):
        self.sample()
        before = describe(self.w); self.cli("start", self.w); shutil.rmtree(self.w)
        self.assertIn("Deleted  folder", self.cli("changes"))
        self.cli("restore", "--all"); self.same(before)
        self.cli("undo-restore"); self.assertFalse(os.path.exists(self.w))

    def test_overwrite(self):
        self.sample(); p = self.w + "/notes.txt"
        self.assertEqual(self.round_trip(lambda: Path(p).write_text("agent was here")), [("edited", "notes.txt", 1)])

    def test_overwrite_hidden_by_same_size_and_date(self):
        p = self.write("a.txt", "AAAA"); st = os.stat(p)
        def agent(): Path(p).write_text("BBBB"); os.utime(p, ns=(st.st_atime_ns, st.st_mtime_ns))
        self.assertEqual(self.round_trip(agent), [("edited", "a.txt", 1)])

    def test_truncate_and_empty_files(self):
        self.write("a.txt", "AAAA"); self.write("empty", "")
        def agent(): os.truncate(self.w + "/a.txt", 0); os.unlink(self.w + "/empty")
        self.round_trip(agent)

    def test_create(self):
        self.sample()
        def agent(): self.write("new/one.txt"); self.write("new/deep/two.txt"); self.write("Invoices/2025/report.md")
        self.assertEqual(sorted(self.round_trip(agent)), [("created", "Invoices/2025/report.md", 1), ("created", "new", 2)])

    def test_rename_and_move(self):
        self.sample()
        def agent():
            os.rename(self.w + "/notes.txt", self.w + "/ideas.txt")
            os.makedirs(self.w + "/Archive"); os.rename(self.w + "/Invoices/summary.txt", self.w + "/Archive/summary.txt")
        shown = self.round_trip(agent)
        self.assertIn(("moved", "ideas.txt", 1), shown); self.assertIn(("moved", "Archive/summary.txt", 1), shown)
        self.assertIn("Renamed", self.cli("changes"))

    def test_move_folder(self):
        self.sample()
        self.assertEqual(self.round_trip(lambda: os.rename(self.w + "/Invoices", self.w + "/photos/Old")), [("moved", "photos/Old", 7)])

    def test_move_folder_then_change_inside(self):
        self.sample()
        def agent():
            os.rename(self.w + "/Invoices", self.w + "/Bills"); os.unlink(self.w + "/Bills/summary.txt")
            Path(self.w, "Bills/2025/inv1.txt").write_text("changed"); self.write("Bills/2025/extra.txt")
        self.round_trip(agent)

    def test_swap_two_names(self):
        self.write("a", "1"); self.write("b", "22")
        def agent(): os.rename(self.w + "/a", self.w + "/t"); os.rename(self.w + "/b", self.w + "/a"); os.rename(self.w + "/t", self.w + "/b")
        self.round_trip(agent)

    def test_move_between_protected_folders(self):
        other = self.tmp + "/other"; os.mkdir(other); self.write("a.txt", "A"); Path(other, "b.txt").write_text("B")
        x, y = describe(self.w), describe(other)
        self.cli("start", self.w, other); os.rename(self.w + "/a.txt", other + "/a.txt")
        self.assertEqual([c["kind"] for c in self.changes()], ["moved"])
        self.cli("restore", "--all"); self.same(x); self.same(y, root=other)

    def test_case_only_rename(self):
        self.write("Report.txt", "r"); self.round_trip(lambda: os.rename(self.w + "/Report.txt", self.w + "/report.txt"))

    def test_file_replaced_by_folder_and_back(self):
        self.write("x", "file"); self.write("y/in/side.txt", "dir")
        def agent(): os.unlink(self.w + "/x"); self.write("x/new.txt"); shutil.rmtree(self.w + "/y"); self.write("y", "now a file")
        self.round_trip(agent)

    def test_unicode_names(self):
        for form in ("NFC", "NFD"):
            self.write(unicodedata.normalize(form, f"Hoá đơn tháng Mười {form}/Ảnh cưới – Nguyễn Thị Ánh.txt"), "vi")
        self.write("🧾 emoji/日本語 & 'quotes' \"x\"\n newline.txt", "u"); self.write(" leading space ", "s")
        def agent():
            for d in os.listdir(self.w): shutil.rmtree(f"{self.w}/{d}") if os.path.isdir(f"{self.w}/{d}") else os.unlink(f"{self.w}/{d}")
        self.round_trip(agent)

    def test_long_paths(self):
        d = self.w
        for _ in range(3): d += "/" + "n" * 200
        os.makedirs(d); Path(d, "f" * 200).write_text("deep")
        self.round_trip(lambda: shutil.rmtree(self.w + "/" + "n" * 200))

    def test_nothing_changed(self):
        self.sample(); self.cli("start", self.w); self.assertIn("Nothing changed", self.cli("changes"))

    def test_large_file(self):
        p = Path(self.w, "video.mov"); block = os.urandom(1 << 20)
        with p.open("wb") as f:
            for i in range(64): f.write(i.to_bytes(4, "big") + block)
        def agent():
            with p.open("r+b") as f: f.seek(50 << 20); f.write(b"damage")
        self.round_trip(agent)


class Metadata(Case):
    def test_symlinks(self):
        self.write("real/a.txt"); os.symlink("real/a.txt", self.w + "/link"); os.symlink("/nowhere/at/all", self.w + "/dangling"); os.symlink("real", self.w + "/dirlink")
        def agent():
            os.unlink(self.w + "/link"); os.symlink("/nowhere/else", self.w + "/link"); os.unlink(self.w + "/dangling"); os.unlink(self.w + "/dirlink")
        self.round_trip(agent)

    def test_restore_never_follows_a_link_out(self):
        self.write("docs/a.txt", "mine"); outside = self.tmp + "/outside"; os.mkdir(outside); Path(outside, "a.txt").write_text("not yours")
        before = describe(self.w); self.cli("start", self.w)
        shutil.rmtree(self.w + "/docs"); os.symlink(outside, self.w + "/docs")
        self.cli("stop"); self.cli("restore", "--all"); self.same(before)
        self.assertEqual(os.listdir(outside), ["a.txt"]); self.assertEqual(Path(outside, "a.txt").read_text(), "not yours")

    def test_permissions_tags_access_lists(self):
        self.sample(); p, d = self.w + "/notes.txt", self.w + "/Invoices"
        subprocess.run(["xattr", "-w", "com.apple.metadata:_kMDItemUserTags", "Red", p], check=True)
        subprocess.run(["xattr", "-w", "user.note", "folder tag", d], check=True)
        subprocess.run(["chmod", "+a", "everyone deny delete", d + "/summary.txt"], check=True)
        os.chmod(p, 0o604); n = acls(self.w); self.assertEqual(n, 0)
        def agent():
            os.chmod(p, 0o777); subprocess.run(["xattr", "-c", p]); subprocess.run(["xattr", "-c", d]); os.chmod(d, 0o700)
            subprocess.run(["chmod", "-N", d + "/summary.txt"]); os.chmod(self.w + "/photos/a/b/c/deep.jpg", 0o4755)
        listing = lambda: subprocess.run(["ls", "-leR", self.w], capture_output=True, text=True).stdout
        x = listing(); self.assertIn("deny delete", x)
        self.round_trip(agent); self.assertEqual(x, listing())

    def test_access_list_and_setuid_survive_folder_delete(self):
        self.sample(); f = self.w + "/Invoices/summary.txt"
        subprocess.run(["chmod", "+a", "everyone allow read", f], check=True); os.chmod(self.w + "/Invoices/2025/inv0.txt", 0o4755)
        x = subprocess.run(["ls", "-leR", self.w], capture_output=True, text=True).stdout
        self.round_trip(lambda: shutil.rmtree(self.w + "/Invoices"))
        self.assertEqual(x, subprocess.run(["ls", "-leR", self.w], capture_output=True, text=True).stdout)

    def test_read_only_folder_deleted(self):
        self.sample(); d = self.w + "/Invoices"; os.chmod(d + "/2025", 0o555); os.chmod(d, 0o555)
        def agent(): os.chmod(d, 0o755); os.chmod(d + "/2025", 0o755); shutil.rmtree(d)
        self.round_trip(agent)

    def test_file_deleted_from_read_only_folder(self):
        self.sample(); d = self.w + "/Invoices/2025"; os.chmod(d, 0o555)
        def agent(): os.chmod(d, 0o755); os.unlink(d + "/inv0.txt"); Path(d, "inv1.txt").write_text("z")
        self.round_trip(agent)

    def test_agent_makes_folder_read_only(self):
        self.sample(); d = self.w + "/Invoices/2025"
        def agent(): os.unlink(d + "/inv0.txt"); os.chmod(d, 0o555)
        self.round_trip(agent)

    def test_locked_file(self):
        p = self.write("locked.txt", "keep"); os.chflags(p, 2)
        def agent(): os.chflags(p, 0); Path(p).write_text("edited")
        self.round_trip(agent)

    def test_unreadable_file_is_reported_not_hidden(self):
        self.sample(); p = self.w + "/Invoices/secret"; Path(p).write_text("s"); os.chmod(p, 0)
        self.assertIn("Not protected", self.cli("start", self.w))
        shutil.rmtree(self.w + "/Invoices"); out = self.cli("restore", "--all", code=2)
        self.assertIn("no stored copy", out); self.assertEqual(self.read("Invoices/summary.txt"), "sum")

    def test_hard_links_keep_content(self):
        p = self.write("one", "same"); os.link(p, self.w + "/two"); before = describe(self.w)
        self.cli("start", self.w); Path(p).write_text("changed"); self.cli("restore", "--all"); self.same(before)


class Safety(Case):
    def test_newer_work_is_left_alone(self):
        self.sample(); self.cli("start", self.w)
        for i in range(6): Path(self.w, f"Invoices/2025/inv{i}.txt").write_text("agent")
        self.write("made/by-agent.txt"); os.unlink(self.w + "/notes.txt"); self.cli("stop")
        Path(self.w, "Invoices/2025/inv3.txt").write_text("my newer work"); Path(self.w, "notes.txt").write_text("I rewrote it"); self.write("made/mine.txt", "mine")
        mine = describe(self.w)
        out = self.cli("restore", "--all", code=2); self.assertIn("2 left alone", out)
        self.assertEqual(self.read("Invoices/2025/inv3.txt"), "my newer work"); self.assertEqual(self.read("notes.txt"), "I rewrote it")
        self.assertEqual(self.read("made/mine.txt"), "mine"); self.assertEqual(self.read("Invoices/2025/inv2.txt"), "invoice 2")
        self.assertFalse(os.path.exists(self.w + "/made/by-agent.txt"))
        self.cli("restore", "--all", "--replace-newer", code=None); self.assertEqual(self.read("Invoices/2025/inv3.txt"), "invoice 3")
        self.cli("undo-restore"); self.cli("undo-restore"); self.same(mine)

    def test_edit_after_restore_survives_undo_of_restore(self):
        self.sample(); self.cli("start", self.w); shutil.rmtree(self.w + "/Invoices"); Path(self.w, "notes.txt").write_text("agent")
        self.cli("restore", "--all"); Path(self.w, "Invoices/summary.txt").write_text("edited after restore"); Path(self.w, "notes.txt").write_text("me too")
        self.cli("undo-restore", code=2)
        self.assertEqual(self.read("Invoices/summary.txt"), "edited after restore"); self.assertEqual(self.read("notes.txt"), "me too")

    def test_choose_files(self):
        self.sample(); self.cli("start", self.w); shutil.rmtree(self.w + "/Invoices"); Path(self.w, "notes.txt").write_text("agent"); self.write("new.txt")
        after = describe(self.w)
        self.cli("restore", self.w + "/Invoices/2025/inv2.txt")
        self.assertEqual(os.listdir(self.w + "/Invoices/2025"), ["inv2.txt"]); self.assertEqual(self.read("notes.txt"), "agent"); self.assertTrue(os.path.exists(self.w + "/new.txt"))
        self.cli("undo-restore"); self.same(after)
        self.cli("restore", self.w + "/Invoices/2025/inv2.txt"); self.cli("restore", self.w + "/Invoices"); self.assertEqual(len(os.listdir(self.w + "/Invoices/2025")), 6)
        self.assertEqual(self.read("notes.txt"), "agent"); self.assertIn("No recorded change", self.cli("restore", self.w + "/photos", code=1))

    def test_file_changed_during_restore(self):
        """Pause between the check and the swap, edit the file, and make sure that edit wins."""
        self.sample(); self.cli("start", self.w); Path(self.w, "notes.txt").write_text("agent"); self.cli("stop")
        t = threading.Thread(target=lambda: self.cli("restore", "--all", code=2, OHPHEW_PAUSE="0:staged")); t.start()
        while not os.path.exists(self.home + "/paused"): time.sleep(0.01)
        Path(self.w, "notes.txt").write_text("typed while restoring"); t.join()
        self.assertEqual(self.read("notes.txt"), "typed while restoring")

    def test_busy_writer_never_loses_a_version(self):
        for i in range(300): self.write(f"f{i}", "old")
        self.cli("start", self.w)
        for i in range(300): Path(self.w, f"f{i}").write_text("agent")
        self.cli("stop"); wrote, go = {}, True
        def writer():
            n = 0
            while go:
                n += 1; i = random.randrange(300); fd = os.open(f"{self.w}/f{i}.tmp", os.O_CREAT | os.O_WRONLY); os.write(fd, f"user {n}".encode()); os.close(fd)
                os.rename(f"{self.w}/f{i}.tmp", f"{self.w}/f{i}"); wrote[i] = f"user {n}"
        t = threading.Thread(target=writer); t.start(); self.cli("restore", "--all", code=None); go = False; t.join()
        for i, text in wrote.items(): self.assertEqual(self.read(f"f{i}"), text)

    def test_two_at_once(self):
        self.sample(); self.cli("start", self.w); Path(self.w, "notes.txt").write_text("agent")
        t = threading.Thread(target=lambda: self.cli("restore", "--all", OHPHEW_PAUSE="0:staged")); t.start()
        while not os.path.exists(self.home + "/paused"): time.sleep(0.01)
        self.assertIn("Restored 0", self.cli("restore", "--all")); t.join(); self.assertEqual(self.read("notes.txt"), "notes")

    def test_refusals(self):
        self.sample(); self.cli("start", self.tmp, code=1); self.cli("start", self.w + "/notes.txt", code=1); self.cli("start", self.w + "/missing", code=1); self.cli("start", code=1)
        self.cli("start", self.w); self.assertIn("Already protecting", self.cli("start", self.w, code=1)); self.cli("restore", code=1)

    def test_forget_frees_storage(self):
        self.sample(); os.chflags(self.w + "/notes.txt", 2); os.chmod(self.w + "/Invoices", 0o555); self.cli("start", self.w); self.cli("stop")
        id = self.cli("sessions").split()[0]; self.cli("forget", id)
        with self.storage(): self.assertEqual(os.listdir(self.home + "/sessions.noindex"), [])


class Killed(Case):
    def scene(self):
        self.sample(); before = describe(self.w); self.cli("start", self.w)
        shutil.rmtree(self.w + "/photos"); Path(self.w, "notes.txt").write_text("agent"); os.rename(self.w + "/Invoices/summary.txt", self.w + "/s.txt")
        os.unlink(self.w + "/Invoices/2025/inv0.txt"); self.write("new/x.txt"); os.makedirs(self.w + "/Arch"); os.rename(self.w + "/Invoices/2025/inv1.txt", self.w + "/Arch/inv1.txt")
        self.cli("stop"); return before, describe(self.w)

    def test_killed_at_every_step(self):
        self.scene(); self.cli("restore", "--all")
        with self.storage(): plan = json.loads(Path(next(Path(self.home).glob("sessions.noindex/*/restore-000001/plan.json"))).read_text())
        n = len(plan["steps"]); self.assertGreaterEqual(n, 7)
        for i in range(n):
            for moment in ("staged", "applied"):
                with self.subTest(step=i, moment=moment):
                    self.clean(); os.makedirs(self.w); before, after = self.scene()
                    self.cli("restore", "--all", code=-signal.SIGKILL, OHPHEW_KILL=f"{i}:{moment}")
                    self.assertIn("interrupted", self.cli("changes")); self.same(before)
                    self.cli("undo-restore", code=-signal.SIGKILL, OHPHEW_KILL=f"{i}:{moment}")
                    self.cli("changes"); self.same(after)

    def test_killed_at_random_times(self):
        rnd = random.Random(7); hits = 0
        for i in range(1500): self.write(f"d{i % 30}/f{i}", f"old {i}")
        before = describe(self.w); self.cli("start", self.w)
        for i in range(0, 1500, 2): Path(self.w, f"d{i % 30}/f{i}").write_text("agent")
        self.cli("stop"); after = describe(self.w)
        for _ in range(6):
            p = subprocess.Popen([BIN, "restore", "--all"], env={**os.environ, "OHPHEW_HOME": self.home}, stdout=subprocess.DEVNULL)
            time.sleep(rnd.uniform(0.05, 0.5)); p.kill(); hits += p.wait() == -9
            self.cli("restore", "--all"); self.same(before); self.cli("undo-restore")
            if diff(after, describe(self.w)):  # the kill fell between two restores: one more undo is due
                self.cli("undo-restore")
            self.same(after)
        self.assertGreater(hits, 0)


class Fuzz(Case):
    def test_random_agents(self):
        """Random mixes of everything above; the seed is in the failure message."""
        for seed in eval(os.environ.get("FUZZ", "range(40)")):
            with self.subTest(seed=seed):
                self.clean(); os.makedirs(self.w); r = random.Random(seed)
                names = ["a", "b", "Ảnh", "đơn", "x y", "c.txt", "D"]
                spot = lambda: "/".join(r.choice(names) for _ in range(r.randint(1, 4)))
                def everything(kind=None):
                    out = [os.path.join(d, x) for d, ds, fs in os.walk(self.w) for x in ds + fs]
                    return [p for p in out if kind is None or kind == "f" and os.path.isfile(p)]
                def fresh():
                    try: self.write(spot(), r.randbytes(r.randint(0, 3000)))
                    except OSError: pass
                for _ in range(25): fresh()
                def agent():
                    for _ in range(r.randint(1, 25)):
                        things = everything()
                        if not things: break
                        p, act = r.choice(things), r.randrange(7)
                        if act == 0: shutil.rmtree(p) if os.path.isdir(p) and not os.path.islink(p) else os.unlink(p)
                        elif act in (1, 2):
                            q = os.path.join(self.w, spot())
                            try: os.makedirs(os.path.dirname(q), exist_ok=True); os.rename(p, q)
                            except OSError: pass
                        elif act == 3 and os.path.isfile(p) and not os.path.islink(p): Path(p).write_bytes(r.randbytes(50))
                        elif act == 4: fresh()
                        elif act == 5 and not os.path.islink(p): os.chmod(p, r.choice([0o755, 0o700, 0o744]))
                        elif act == 6 and os.path.isfile(p): os.unlink(p); os.symlink(r.choice(["a", "/nowhere"]), p)
                self.round_trip(agent, stop=r.random() < 0.5)


class Watched(Case):
    """The background history: nobody presses start."""
    def watch(self, *folders, ok=True, **env):
        p = subprocess.Popen([BIN, "watch", *folders], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                             env={**os.environ, "OHPHEW_HOME": self.home, "OHPHEW_QUIET": "0.6", **env})
        self.addCleanup(self.end, p); p.lines = []
        threading.Thread(target=lambda: p.lines.extend(iter(p.stdout.readline, "")), daemon=True).start()
        if ok: self.until(lambda: self.points(), "first checkpoint")
        return p

    def end(self, p, sig=signal.SIGTERM):
        if p.poll() is None: p.send_signal(sig); p.wait()

    def until(self, what, label, seconds=45):
        end = time.time() + seconds
        while time.time() < end:
            if got := what(): return got
            time.sleep(0.1)
        self.fail(f"waited in vain for: {label}")

    def points(self, parts=False):
        with self.storage(): return sorted(p for p in Path(self.home, "checkpoints.noindex").glob("*") if (p.suffix == ".part") == parts)
    def history(self): return json.loads(self.cli("history", "--json"))
    def moment(self, act):
        """Do something and wait until it shows up as one new moment."""
        n = len(self.points()); time.sleep(0.3); act(); self.until(lambda: len(self.points()) > n, "a new moment"); return self.history()[0]


class Automatic(Watched):
    def test_wiped_folder_comes_back_and_undo_can_be_undone(self):
        self.sample(); before = describe(self.w); self.watch(self.w)
        m = self.moment(lambda: shutil.rmtree(self.w + "/Invoices")); after = describe(self.w)
        self.assertEqual((m["deleted"], m["summary"], m["names"]), (7, "7 deleted", ["Invoices"]))
        undo = self.moment(lambda: self.cli("restore", "--at", "last", "--all")); self.same(before); self.assertTrue(undo["byUndo"])
        self.cli("undo-restore", "--at", "last"); self.same(after)

    def test_undo_one_old_moment_keeps_later_work(self):
        self.sample(); self.watch(self.w)
        bad = self.moment(lambda: [shutil.rmtree(self.w + "/Invoices"), Path(self.w, "notes.txt").write_text("agent")])["id"]
        self.moment(lambda: self.write("later.txt", "my later work")); self.moment(lambda: Path(self.w, "notes.txt").write_text("my own rewrite"))
        self.assertIn("1 left alone", self.cli("restore", "--at", bad, "--all", code=2))
        self.assertEqual(self.read("later.txt"), "my later work"); self.assertEqual(self.read("notes.txt"), "my own rewrite"); self.assertEqual(self.read("Invoices/summary.txt"), "sum")

    def test_undo_everything_since(self):
        self.sample(); before = describe(self.w); self.watch(self.w)
        first = self.moment(lambda: os.rename(self.w + "/Invoices", self.w + "/Bills"))["id"]
        self.moment(lambda: Path(self.w, "Bills/summary.txt").write_text("x")); self.moment(lambda: shutil.rmtree(self.w + "/Bills/2025"))
        self.cli("restore", "--since", first, "--all"); self.same(before)

    def test_one_file_from_a_moment(self):
        self.sample(); self.watch(self.w); self.moment(lambda: shutil.rmtree(self.w + "/Invoices"))
        self.cli("restore", "--at", "last", self.w + "/Invoices/2025/inv4.txt"); self.assertEqual(os.listdir(self.w + "/Invoices/2025"), ["inv4.txt"])


class Upkeep(Watched):
    """More of the same, in its own group so that both run side by side."""
    def test_catches_up_after_being_closed(self):
        self.sample(); before = describe(self.w); p = self.watch(self.w); self.end(p)
        shutil.rmtree(self.w + "/photos"); self.watch(); self.until(lambda: len(self.points()) == 2, "catching up")
        self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_protected_folder_itself_wiped_then_still_watched(self):
        self.sample(); before = describe(self.w); self.watch(self.w); self.moment(lambda: shutil.rmtree(self.w))
        self.moment(lambda: self.cli("restore", "--at", "last", "--all")); self.same(before)
        self.assertEqual(self.moment(lambda: os.unlink(self.w + "/notes.txt"))["names"], ["notes.txt"])

    def test_history_outlives_a_change_of_folders(self):
        self.sample(); before = describe(self.w); other = self.tmp + "/other"; os.mkdir(other); p = self.watch(self.w); m = self.moment(lambda: shutil.rmtree(self.w + "/Invoices"))["id"]; self.end(p)
        for folders in ((self.w, other), (other,)):
            n = len(self.points()); p = self.watch(*folders); self.until(lambda: len(self.points()) > n, "a copy of the new choice"); self.end(p); self.assertEqual([x["id"] for x in self.history()], [m])
        self.cli("restore", "--at", m, "--all"); self.same(before)

    def test_nothing_to_report(self):
        self.sample(); self.watch(self.w); p = self.write("temp"); os.unlink(p); Path(self.w, ".DS_Store").write_text("x"); time.sleep(3)
        self.assertEqual(len(self.points()), 1)

    def test_only_one_watcher(self):
        self.sample(); self.watch(self.w); q = self.watch(ok=False); self.assertEqual(q.wait(), 1)

    def test_folder_that_may_not_be_read_is_not_a_deletion(self):
        """What a refused privacy prompt looks like. It must not appear as "everything deleted"."""
        self.sample(); p = self.watch(self.w); os.chmod(self.w, 0); self.addCleanup(os.chmod, self.w, 0o755)
        self.until(lambda: any("does not let" in l for l in p.lines), "a clear problem"); self.assertEqual(len(self.points()), 1)
        os.chmod(self.w, 0o755); self.assertEqual(self.history(), [])

    def test_killed_while_recording(self):
        self.sample(); before = describe(self.w); p = self.watch(self.w); self.end(p); shutil.rmtree(self.w + "/Invoices")
        p = self.watch(ok=False, OHPHEW_KILL="record"); self.assertEqual(p.wait(), -signal.SIGKILL)
        parts = lambda: self.points(parts=True); self.assertEqual((len(parts()), self.history()), (1, []))
        self.watch(); self.until(self.history, "a moment"); self.assertEqual(parts(), [])
        self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_watcher_finishes_a_killed_restore(self):
        self.sample(); before = describe(self.w); self.watch(self.w); self.moment(lambda: [shutil.rmtree(self.w + "/Invoices"), os.unlink(self.w + "/notes.txt")])
        self.cli("restore", "--at", "last", "--all", code=-signal.SIGKILL, OHPHEW_KILL="0:applied")
        self.until(lambda: os.path.exists(self.w + "/notes.txt") and os.path.exists(self.w + "/Invoices"), "the rest of the restore"); time.sleep(0.5); self.same(before)

    def test_agent_hint(self):
        self.sample(); fake = self.tmp + "/claude"; shutil.copy("/bin/sleep", fake); self.watch(self.w)
        p = subprocess.Popen([fake, "30"]); self.addCleanup(self.end, p)
        self.assertIn("Claude", self.moment(lambda: self.write("n.txt"))["agents"])

    def age(self, hours):
        """Pretend checkpoint i was made hours[i] ago."""
        points = self.points()
        with self.storage():
            for p, h in zip(points, hours):
                f = p / "about.json"; c = json.loads(f.read_text()); c["time"] -= h * 3600; f.write_text(json.dumps(c))

    def test_old_history_is_thinned_but_still_undoes(self):
        self.sample(); p = self.watch(self.w); states = [describe(self.w)]
        for act in (lambda: self.write("one"), lambda: shutil.rmtree(self.w + "/Invoices"), lambda: self.write("two"), lambda: os.unlink(self.w + "/notes.txt")):
            self.moment(act); states.append(describe(self.w))
        self.end(p); hour = time.time() % 3600 / 3600  # so that the middle two fall into one clock hour
        self.age([24 * 9, 24 * 8, 30 + hour - 0.2, 30 + hour - 0.6, 26]); self.watch(); self.until(lambda: len(self.points()) == 3, "thinning")
        h = self.history(); self.assertEqual([m["summary"] for m in h], ["1 deleted", "7 deleted, 1 new"])
        self.cli("restore", "--since", h[-1]["id"], "--all"); self.same(states[1])

    def test_earlier_today_is_thinned_except_around_an_alarm(self):
        for i in range(30): self.write(f"r/{i}")
        self.sample(); p = self.watch(self.w)
        for act in (lambda: self.write("one"), lambda: self.write("two"), lambda: shutil.rmtree(self.w + "/r"), lambda: self.write("three")): self.moment(act); time.sleep(0.4)
        self.end(p); q = time.time() % 900 / 3600; early = 3 + q  # all of them in one quarter of an hour
        self.age([early - 0.02, early - 0.05, early - 0.08, early - 0.11, 1.5]); self.watch(); self.until(lambda: len(self.points()) == 4, "thinning")
        self.assertEqual([m["summary"] for m in self.history()], ["1 new", "30 deleted", "2 new"])
        self.cli("restore", "--at", self.history()[1]["id"], "--all"); self.assertEqual(len(os.listdir(self.w + "/r")), 30)

    def test_thinning_keeps_both_ends_of_every_choice_of_folders(self):
        """Without the first and the last copy of a choice, what happened under it could not be undone any more."""
        self.sample(); before = describe(self.w); other = self.tmp + "/other"; os.mkdir(other); p = self.watch(self.w)
        self.moment(lambda: self.write("one")); self.moment(lambda: os.unlink(self.w + "/notes.txt")); self.end(p)
        n = len(self.points()); p = self.watch(other); self.until(lambda: len(self.points()) > n, "the new choice")
        self.moment(lambda: Path(other, "x").write_text("x")); self.end(p)
        q = time.time() % 900 / 3600; self.age([3 + q - 0.02, 3 + q - 0.05, 3 + q - 0.08, 3 + q - 0.11, 3 + q - 0.14]); Path(other, "y").write_text("y")
        p = self.watch(); self.until(lambda: any("1 new" in l for l in p.lines), "a new moment")
        m = self.history(); self.assertEqual([x["summary"] for x in m], ["1 new", "1 new", "1 deleted, 1 new"]); self.cli("restore", "--at", m[2]["id"], "--all"); self.same(before)

    def test_folders_macos_protects_from_deletion_are_thinned_too(self):
        """Desktop and Documents carry "everyone deny delete", and so do their copies. That must stop neither the cleaning nor an alarm."""
        for i in range(30): self.write(f"r/{i}")
        self.sample()
        for d in ("", "/Invoices"): subprocess.run(["chmod", "+a", "everyone deny delete", self.w + d], check=True)
        p = self.watch(self.w)
        for n in ("one", "two", "three", "four"): self.moment(lambda: self.write(n))
        self.end(p); q = time.time() % 900 / 3600; self.age([3 + q - 0.02, 3 + q - 0.05, 3 + q - 0.08, 3 + q - 0.11, 1.5])
        before = describe(self.w); left = self.points()[0]
        with self.storage(): (left / "about.json").unlink()  # what version 0.3.0 left behind when it failed here
        shutil.rmtree(self.w + "/r"); p = self.watch()
        self.until(lambda: any("30 deleted" in l and "to undo" in l for l in p.lines), "the alarm"); self.until(lambda: len(self.points()) == 4, "thinning")
        self.assertNotIn(left, self.points()); self.assertEqual([l for l in p.lines if "Problem" in l], [])
        self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_low_disk_drops_old_history_but_never_the_last_hour(self):
        self.sample(); p = self.watch(self.w); self.moment(lambda: self.write("a")); self.moment(lambda: self.write("b")); before = describe(self.w)
        self.moment(lambda: shutil.rmtree(self.w + "/Invoices")); self.end(p); self.age([5, 3, 0.5, 0])
        self.watch(OHPHEW_MIN_FREE=str(1 << 60)); self.until(lambda: len(self.points()) == 3, "dropping"); time.sleep(1); self.assertEqual(len(self.points()), 3)
        self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_disk_that_is_full_for_a_moment_costs_no_history(self):
        self.sample(); p = self.watch(self.w); self.moment(lambda: self.write("a")); self.moment(lambda: self.write("b")); self.end(p); self.age([5, 3, 0.5])
        n, s = len(self.points()), os.statvfs(self.tmp); low = str(int(s.f_bavail * s.f_frsize * 1.6))   # too little, but not dangerously so
        self.watch(OHPHEW_MIN_FREE=low, OHPHEW_QUIET="6"); time.sleep(1); self.write("c"); self.until(lambda: len(self.points()) == n + 1, "the first change")
        self.assertNotIn("trimmed", Path(self.home, "config.json").read_text())
        time.sleep(15); self.write("d"); self.until(lambda: "trimmed" in Path(self.home, "config.json").read_text(), "old history to go, and a word about it"); self.assertLess(len(self.points()), n + 2)

    def test_accident_after_a_long_quiet_time(self):
        """The copy from before the accident is old, but it is the only one that still has the files."""
        for hours, env in ((24 * 30, {}), (5, {"OHPHEW_MIN_FREE": str(1 << 60)})):
            with self.subTest(hours=hours):
                self.home, self.w = f"{self.tmp}/store{hours}", f"{self.tmp}/work{hours}"; self.sample()
                before = describe(self.w); p = self.watch(self.w); self.end(p); self.age([hours])
                shutil.rmtree(self.w + "/Invoices"); p = self.watch(**env); self.until(lambda: any("deleted" in l for l in p.lines), "the accident"); time.sleep(1)
                self.end(p); self.cli("restore", "--at", "last", "--all"); self.same(before)


class Guard(Watched):
    """What keeps the history itself safe and useful."""
    def test_copies_survive_a_wiped_home_folder(self):
        self.sample(); before = describe(self.w); p = self.watch(self.w); self.end(p)
        subprocess.run(["rm", "-rf", self.home, self.w], stderr=subprocess.DEVNULL); self.assertFalse(os.path.exists(self.w))
        self.watch(); self.until(self.history, "a moment"); self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_home_folder_wiped_while_watching(self):
        self.sample(); before = describe(self.w); self.watch(self.w); time.sleep(0.3)
        subprocess.run(["rm", "-rf", self.home, self.w], stderr=subprocess.DEVNULL)
        self.until(lambda: len(self.points()) == 2, "the accident"); self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_manual_session_survives_too(self):
        self.sample(); before = describe(self.w); self.cli("start", self.w)
        shutil.rmtree(self.home, ignore_errors=True); shutil.rmtree(self.w); self.cli("restore", "--all"); self.same(before)

    def test_closed_again_after_every_command_even_a_failed_one(self):
        self.sample(); self.cli("start", self.w); self.cli("restore", self.w + "/nothing", code=1)
        for n in ("sessions", "undos", "checkpoints"): self.assertEqual(os.stat(f"{self.home}/{n}.noindex").st_mode & 0o777, 0, n)

    def test_history_says_what_was_restored(self):
        self.sample(); self.watch(self.w); marks = lambda: [("partly" if "partly restored" in l else "all" if "✓ restored" in l else "") for l in self.cli("history").splitlines()]
        self.moment(lambda: shutil.rmtree(self.w + "/Invoices")); m = self.history()[0]["id"]; self.assertEqual(marks(), [""])
        self.moment(lambda: self.cli("restore", "--at", m, self.w + "/Invoices/summary.txt")); self.assertEqual(marks(), ["", "partly"])
        self.moment(lambda: self.cli("restore", "--at", m, "--all")); self.assertEqual(marks(), ["", "", "all"])
        self.moment(lambda: self.cli("undo-restore", "--at", "last")); self.assertEqual(marks()[-1], "partly")

    def test_many_overwritten_files_raise_the_alarm(self):
        for i in range(40): self.write(f"reports/{i}.txt", f"report {i}")
        self.sample(); before = describe(self.w); p = self.watch(self.w)
        self.moment(lambda: self.write("notes.txt", "one edit")); self.assertFalse(any("to undo" in l for l in p.lines))
        self.cli("restore", "--at", "last", "--all"); self.until(lambda: len(self.points()) == 3, "the restore")
        m = self.moment(lambda: [Path(self.w, f"reports/{i}.txt").write_text("garbage") for i in range(40)])
        self.assertEqual((m["deleted"], m["edited"]), (0, 40)); self.until(lambda: any("to undo" in l for l in p.lines), "the alarm")
        self.cli("restore", "--at", "last", "--all"); self.same(before)

    def test_only_new_dates_are_no_alarm(self):
        for i in range(40): self.write(f"r/{i}.txt")
        p = self.watch(self.w); m = self.moment(lambda: [os.utime(f"{self.w}/r/{i}.txt") for i in range(40)])
        self.assertEqual(m["edited"], 0); time.sleep(0.5); self.assertFalse(any("to undo" in l for l in p.lines))

    def test_history_from_the_previous_version_is_still_read(self):
        self.sample(); before = describe(self.w); p = self.watch(self.w); self.moment(lambda: shutil.rmtree(self.w + "/Invoices")); self.end(p); points = self.points()
        with self.storage():
            for q in points: f = q / "about.json"; c = json.loads(f.read_text()); c.pop("edited", None); f.write_text(json.dumps(c))
        self.assertEqual(len(self.history()), 1); self.cli("restore", "--at", "last", "--all"); self.same(before)

    def libraries(self):
        self.write("app/package.json"); self.write("app/src/main.js", "code"); self.write("app/build/real.txt", "mine")
        for i in range(30): self.write(f"app/node_modules/lib{i}/index.js")
        self.write("py/.venv/pyvenv.cfg"); self.write("py/.venv/lib/x.py"); self.write("py/run.py", "code")
        self.write("trips/venv/photo.jpg", "a folder that merely has that name")

    def test_downloaded_libraries_are_left_out(self):
        self.libraries(); p = self.watch(self.w); base = self.points()[0]
        with self.storage(): kept = {str(f.relative_to(base / "0")) for f in (base / "0").rglob("*") if f.is_file()}
        self.assertEqual(kept, {"app/package.json", "app/src/main.js", "app/build/real.txt", "py/run.py", "trips/venv/photo.jpg"})
        shutil.rmtree(self.w + "/app/node_modules"); shutil.rmtree(self.w + "/py/.venv"); time.sleep(2.5); self.assertEqual(self.history(), [])
        self.moment(lambda: shutil.rmtree(self.w + "/app")); self.cli("restore", "--at", "last", "--all")
        self.assertEqual((self.read("app/src/main.js"), self.read("app/build/real.txt")), ("code", "mine"))

    def test_restoring_leaves_present_libraries_alone(self):
        self.libraries(); before = describe(self.w); self.cli("start", self.w)
        Path(self.w, "app/src/main.js").write_text("agent"); os.rename(self.w + "/app", self.w + "/moved"); self.write("new/node_modules/a/i.js"); self.write("new/x.js")
        after = describe(self.w); self.cli("stop"); self.cli("restore", "--all")
        self.assertEqual(self.read("app/src/main.js"), "code"); self.assertFalse(os.path.exists(self.w + "/new"))
        self.cli("undo-restore"); self.same(after); self.cli("restore", "--all")

    def test_copies_that_still_contain_libraries(self):
        """Made by a version that did not leave them out: that must not look like a mass deletion."""
        self.libraries(); p = self.watch(self.w); self.end(p); base = self.points()[0]
        with self.storage():
            shutil.copytree(self.w + "/app/node_modules", base / "0/app/node_modules"); l = base / "list"; old = l.read_bytes().split(b"\0")
            i = next(i for i, x in enumerate(old) if x.endswith(b"/app")) + 1; st = os.stat(self.w + "/app/node_modules")
            old[i:i] = [f"{st.st_mode} 0 0 {st.st_ino} 1 1 {self.w}/app/node_modules".encode(), f"33188 0 1 999 1 1 {self.w}/app/node_modules/x.js".encode()]; l.write_bytes(b"\0".join(old))
        self.watch(); time.sleep(1.5); self.assertEqual(self.history(), [])


class Alarm(Watched):
    """When to speak up: quickly although the folder is busy, once per accident, and not about everyday work."""
    def busy(self):
        stop = threading.Event(); self.addCleanup(stop.set); log = Path(self.w, "server.log")
        def run():
            while not stop.wait(0.3):
                try: log.open("a").write("tick\n")
                except OSError: pass
        threading.Thread(target=run, daemon=True).start()
    def alarms(self, p): return [l for l in p.lines if "to undo" in l]

    def test_quick_although_something_keeps_writing(self):
        for i in range(60): self.write(f"r/{i}.txt", f"report {i}"); self.write(f"q/{i}.txt", f"note {i}")
        for what, act in (("deleted", lambda: [os.unlink(f"{self.w}/r/{i}.txt") for i in range(60)]), ("edited", lambda: [Path(f"{self.w}/q/{i}.txt").write_text("garbage") for i in range(60)])):
            with self.subTest(what):
                p = self.watch(self.w, OHPHEW_QUIET="30"); self.busy(); time.sleep(3); act(); start = time.time()
                self.until(lambda: self.alarms(p), "the alarm", 10); self.assertLess(time.time() - start, 8); self.assertRegex(self.alarms(p)[0], f"6[01] {what}"); self.end(p)

    def test_folder_moved_away_while_busy(self):
        for i in range(30): self.write(f"r/{i}.txt", f"report {i}")
        p = self.watch(self.w, OHPHEW_QUIET="30"); self.busy(); time.sleep(1); os.rename(self.w + "/r", self.tmp + "/trash")
        self.until(lambda: self.alarms(p), "the alarm", 10)

    def test_slow_deletion_ends_up_as_one_moment(self):
        for i in range(80): self.write(f"r/{i}.txt", f"report {i}")
        before = describe(self.w); p = self.watch(self.w, OHPHEW_QUIET="30"); time.sleep(0.5)
        for i in range(80): os.unlink(f"{self.w}/r/{i}.txt"); time.sleep(0.3)
        self.until(lambda: any("80 deleted" in l for l in p.lines), "everything together"); self.assertGreater(len(self.alarms(p)), 1)
        self.assertEqual([m["deleted"] for m in self.history()], [80]); self.cli("restore", "--at", "last", "--all"); self.same(before)

    def git(self, *a): subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main", *a], cwd=self.w + "/app", check=True, capture_output=True)

    def test_everyday_work_is_quiet_but_real_losses_are_not(self):
        os.mkdir(self.w + "/app"); self.git("init"); self.write("app/package.json"); self.write("app/.gitignore", "dist\n"); self.git("add", "."); self.git("commit", "-m", "1"); self.git("checkout", "-b", "more")
        for i in range(40): self.write(f"app/src/{i}.js", f"code {i}")
        self.git("add", "."); self.git("commit", "-m", "2")
        for i in range(40): self.write(f"app/dist/{i}.js"); self.write(f"photos/dist/{i}.jpg", f"p{i}")
        p = self.watch(self.w)
        for act in (lambda: self.git("checkout", "main"), lambda: self.git("gc", "--prune=now"), lambda: shutil.rmtree(self.w + "/app/dist")):
            self.moment(act); time.sleep(0.3); self.assertEqual(self.alarms(p), [])
        self.moment(lambda: self.git("checkout", "more")); self.assertEqual(self.alarms(p), [])
        self.moment(lambda: shutil.rmtree(self.w + "/photos/dist")); self.until(lambda: len(self.alarms(p)) == 1, "photos are no build output")
        self.moment(lambda: shutil.rmtree(self.w + "/app/src")); self.until(lambda: len(self.alarms(p)) == 2, "deleted sources")

    def test_losing_the_git_history_itself_is_a_loss(self):
        os.mkdir(self.w + "/app"); self.git("init"); self.write("app/a"); self.git("add", "."); self.git("commit", "-m", "1"); p = self.watch(self.w)
        self.moment(lambda: shutil.rmtree(self.w + "/app/.git")); self.until(lambda: self.alarms(p), "the alarm")

    def test_history_knows_when_it_began_and_what_it_costs(self):
        self.write("big", b"x" * 500000); self.watch(self.w); time.sleep(1.2); start = time.time(); m = self.moment(lambda: os.unlink(self.w + "/big"))
        self.assertEqual(m["held"], 500000); self.assertAlmostEqual(m["since"] + 978307200, start, delta=2)


class Blame(Watched):
    """Which command did it: only what the agent reported, and "likely" only with evidence."""
    n = 0
    def note(self, command, event="PreToolUse", id=None, cwd=None, **more):
        if event == "PreToolUse": Blame.n += 1
        d = dict(hook_event_name=event, tool_name="Bash", tool_use_id=id or f"t{Blame.n}", cwd=cwd or self.w, tool_input=dict(command=command, **more))
        r = subprocess.run([BIN, "note"], input=json.dumps(d), capture_output=True, text=True, env={**os.environ, "OHPHEW_HOME": self.home})
        self.assertEqual((r.returncode, r.stdout, r.stderr), (0, "", ""))  # anything else could disturb the agent
    def ran(self, command, act, **k):
        def go(): self.note(command, **k); act(); self.note(command, "PostToolUse", **k)
        return self.moment(go).get("culprit")
    def log(self): return [json.loads(l) for l in Path(self.home, "commands.jsonl").read_text().split("\n") if l]
    def files(self, *names, n=8):
        for d in names:
            for i in range(n): self.write(f"{d}/{i}.txt", f"{d} {i}")

    def test_names_the_command_that_deleted(self):
        self.files("Photos", "Old Mail", "c", "d", "keep"); self.watch(self.w); wipe = lambda d: lambda: shutil.rmtree(f"{self.w}/{d}")
        self.note("ls -la"); self.note("ls -la", "PostToolUse")
        c = self.ran("cd ..; rm -rf work/Photos\n", wipe("Photos"), cwd=self.tmp)
        self.assertEqual((c["agent"], c["command"], c["likely"]), ("Claude Code", "cd ..; rm -rf work/Photos", True))
        self.assertIn("Likely Claude Code: rm -rf work/Photos", self.cli("history")); self.assertIn("Likely Claude Code", self.cli("changes", "--at", "last"))
        self.assertTrue(self.ran("rm -rf Old\\ Mail", wipe("Old Mail"), cwd=self.tmp)["likely"])
        self.assertRegex(self.ran("echo hello\n" * 40 + "rm -rf d", wipe("d"))["command"], "^…rm -rf d$")
        self.assertTrue(self.ran("find . -name '*.txt' -delete", wipe("c"))["likely"])

    def test_no_false_accusation(self):
        self.files("a", "b", "c", "d", "e", n=30); self.watch(self.w); wipe = lambda d: lambda: shutil.rmtree(f"{self.w}/{d}")
        self.assertFalse(self.ran("rm -rf /tmp/elsewhere/build", wipe("a"))["likely"])  # deletes, but something else
        self.assertFalse(self.ran("npm test", wipe("b"))["likely"])
        time.sleep(2.5); self.assertNotIn("culprit", self.moment(wipe("c")))            # nothing ran any more
        self.assertIsNone(self.ran("npm test", lambda: self.write("new.txt")))          # a new file is nothing to explain
        self.assertIsNone(self.ran("cat e/1.txt", lambda: os.unlink(self.w + "/e/1.txt")))  # no alarm and no evidence: say nothing

    def test_still_running_failed_and_in_the_background(self):
        self.files("a", "b", "c"); self.watch(self.w)
        self.assertTrue(self.moment(lambda: [self.note("rm -rf a; sleep 60"), shutil.rmtree(self.w + "/a")])["culprit"]["likely"])
        self.note("rm -rf a; sleep 60", "PostToolUseFailure"); self.assertIn("end", self.log()[-1])
        self.note("sh wipe.sh", run_in_background=True); self.note("sh wipe.sh", "PostToolUse", run_in_background=True); self.assertNotIn("end", self.log()[-1])

    def test_commands_are_private_and_soon_forgotten(self):
        self.files("a"); self.cli("sessions"); self.note("one"); f = Path(self.home, "commands.jsonl"); self.assertEqual(f.stat().st_mode & 0o777, 0o600)
        old = self.log()[0]; old["start"] -= 3700; f.write_text(json.dumps(old) + "\nnot json\n"); self.note("two"); self.assertEqual([e["command"] for e in self.log()], ["two"])
        f.write_text(json.dumps(old)); w = self.watch(self.w); self.until(lambda: not self.log(), "old commands to go although nothing changes"); self.end(w); self.note("two")
        many = [threading.Thread(target=self.note, args=(f"c{i}",), kwargs={"id": f"c{i}"}) for i in range(12)]; [t.start() for t in many]; [t.join() for t in many]
        self.assertEqual(len(self.log()), 13)
        for junk in ("", "[]", '{"tool_name":"Bash"}', '{"tool_name":"Edit","tool_use_id":"x","tool_input":{}}'):
            self.assertEqual(subprocess.run([BIN, "note"], input=junk, text=True, capture_output=True, env={**os.environ, "OHPHEW_HOME": self.home}).returncode, 0)
        self.assertEqual(len(self.log()), 13)
        text = self.cli("connect", "claude"); self.assertEqual(set(json.loads(text[text.index("{"):])["hooks"]), {"PreToolUse", "PostToolUse", "PostToolUseFailure"})


class OnPurpose(Watched):
    """The owner deletes things too: the Trash, a pause and folders that are left out."""
    def setUp(self): super().setUp(); self.trashed = []; self.addCleanup(self.empty_trash)
    def alarms(self, p): return [l for l in p.lines if "to undo" in l]
    def config(self, **k): f = Path(self.home, "config.json"); f.write_text(json.dumps({**json.loads(f.read_text()), **k}))
    def files(self, *names, n=30):
        for d in names:
            for i in range(n): self.write(f"{d}/{i}.txt", f"{d} {i}")
    def trash(self, *rel):
        """Really moves things to the Trash, as Finder does. They are taken out again at the end."""
        for r in rel:
            there = os.path.expanduser(f"~/.Trash/ohphew-test-{os.getpid()}-{time.time_ns()}"); os.rename(f"{self.w}/{r}", there); self.trashed.append(there)
    def empty_trash(self):
        while self.trashed: t = self.trashed.pop(); os.rename(t, f"{self.tmp}/{os.path.basename(t)}")
    def again(self, w, **k):
        """Changes the settings and starts watching again, as the app does."""
        self.end(w); n = len(self.points()); self.config(**k); w = self.watch(); self.until(lambda: len(self.points()) > n, "a new copy"); return w

    def test_trash_is_recorded_but_raises_no_alarm(self):
        self.files("a", "b", "c", "d"); before = describe(self.w); p = self.watch(self.w)
        m = self.moment(lambda: self.trash("a", *[f"b/{i}.txt" for i in range(25)]))
        self.assertEqual((m["summary"], m["trashed"], m["lost"]), ("55 moved to Trash", 55, 0)); time.sleep(0.3); self.assertEqual(self.alarms(p), [])
        self.cli("restore", "--at", "last", "--all"); self.same(before); time.sleep(2)
        m = self.moment(lambda: [self.trash("c"), shutil.rmtree(self.w + "/d")])   # the Trash hides no real loss
        self.assertEqual((m["summary"], m["lost"]), ("30 deleted, 30 moved to Trash", 30)); self.until(lambda: self.alarms(p), "the alarm")

    def test_agent_that_uses_the_trash_is_still_reported(self):
        self.files("a", "b"); p = self.watch(self.w)
        d = dict(hook_event_name="PreToolUse", tool_name="Bash", tool_use_id="t", cwd=self.w, tool_input=dict(command="trash a"))
        subprocess.run([BIN, "note"], input=json.dumps(d), text=True, env={**os.environ, "OHPHEW_HOME": self.home})
        m = self.moment(lambda: self.trash("a")); self.assertEqual((m["lost"], m["trashed"], m["culprit"]["likely"]), (30, 30, True)); self.until(lambda: self.alarms(p), "the alarm")

    def test_trash_is_remembered_when_moments_are_joined(self):
        self.files("a", "b"); w = self.watch(self.w); self.moment(lambda: self.trash("a")); self.moment(lambda: self.write("n1")); self.moment(lambda: self.write("n2")); self.end(w)
        self.empty_trash()
        with self.storage():
            for i, f in enumerate(sorted(Path(self.home, "checkpoints.noindex").glob("*/about.json"))):
                d = json.loads(f.read_text()); d["time"] = (time.time() - 978307200) // 3600 * 3600 - 2 * 86400 + i; f.write_text(json.dumps(d))
        w = self.watch(OHPHEW_MIN_FREE="0"); self.until(lambda: len(self.points()) < 4, "thinning"); self.end(w); m = [x for x in self.history() if x["deleted"]]
        self.assertEqual([(x["summary"], x["trashed"], x["lost"]) for x in m], [("30 moved to Trash, 1 new", 30, 0)])

    def test_pause(self):
        self.files("a", "b", "c"); w = self.watch(self.w); self.config(paused=True); n = len(self.points()); shutil.rmtree(self.w + "/a"); time.sleep(1.5)
        self.assertEqual(len(self.points()), n); w = self.again(w, paused=False, resumed=True)
        m = self.history()[0]; self.assertTrue(m["whilePaused"]); self.assertEqual(m["deleted"], 30); self.assertIn("while paused", self.cli("history")); self.assertEqual(self.alarms(w), [])
        self.moment(lambda: shutil.rmtree(self.w + "/b")); self.until(lambda: self.alarms(w), "the next one counts again")
        self.end(w); self.config(paused=False, resumed=True); w = self.watch()   # a pause in which nothing happened
        self.until(lambda: "resumed" not in json.loads(Path(self.home, "config.json").read_text()), "the end of the pause")
        self.moment(lambda: shutil.rmtree(self.w + "/c")); self.until(lambda: self.alarms(w), "an alarm")

    def test_left_out_folder(self):
        out = [self.w + "/app/build"]
        self.files("app/build", "app/src", "keep"); w = self.watch(self.w); self.moment(lambda: self.write("app/build/new.txt")); w = self.again(w, leftOut=out)
        with self.storage(): self.assertEqual({p.name for p in (sorted(Path(self.home, "checkpoints.noindex").iterdir())[-1] / "0/app").iterdir()}, {"src"})
        self.assertEqual(len(self.history()), 1)   # leaving it out is no deletion
        n = len(self.points()); shutil.rmtree(out[0]); time.sleep(1.5); self.files("app/build"); self.write("app/build/new.txt"); time.sleep(1.5); self.assertEqual(len(self.points()), n)
        self.cli("restore", "--at", "last", "--all", "--replace-newer"); self.assertFalse(os.path.exists(out[0] + "/new.txt"))   # older moments still work
        m = self.moment(lambda: shutil.rmtree(self.w + "/app")); self.assertEqual(m["deleted"], 30)
        self.cli("restore", "--at", "last", "--all"); self.assertEqual(self.read("app/src/3.txt"), "app/src 3"); self.assertFalse(os.path.exists(out[0])); time.sleep(2)
        self.files("app/build"); w = self.again(w, leftOut=[])
        self.moment(lambda: shutil.rmtree(out[0])); self.until(lambda: self.alarms(w), "the alarm")

    def test_left_out_folder_survives_what_happens_around_it(self):
        self.files("app/build", "app/src"); before = describe(self.w); self.again(self.watch(self.w), leftOut=[self.w + "/app/build"])
        m = self.moment(lambda: os.rename(self.w + "/app", self.w + "/x")); self.assertEqual(m["summary"], "30 moved or renamed")
        after = describe(self.w); self.cli("restore", "--at", "last", "--all"); self.same(before); self.cli("undo-restore", "--at", "last"); self.same(after)
        self.cli("restore", "--at", "last", "--all"); self.same(before); time.sleep(2)
        def edit(): Path(self.w, "app/src/1.txt").write_text("agent"); os.unlink(self.w + "/app/src/2.txt"); self.write("app/extra/build/1.txt"); self.write("app/build/more.txt", "mine")
        self.moment(edit); self.cli("restore", "--at", "last", "--all")
        self.assertEqual([self.read(f"app/{f}.txt") for f in ("src/1", "src/2", "build/more", "build/5")], ["app/src 1", "app/src 2", "mine", "app/build 5"])
        self.assertFalse(os.path.exists(self.w + "/app/extra"))   # only that one folder is left out, not every "build"


class Window(Watched):
    """The app itself. Opens windows for some seconds."""
    def test_app_claims_nothing_before_it_has_looked(self):
        self.sample(); w = self.watch(self.w); self.moment(lambda: shutil.rmtree(self.w + "/Invoices")); self.end(w)
        p = subprocess.run([BIN, "ui"], capture_output=True, text=True, timeout=40, env={**os.environ, "OHPHEW_HOME": self.home, "OHPHEW_HANG": "14", "OHPHEW_REHEARSE": f"wait;wait;state;shot:{os.environ.get('SHOTS', self.tmp)}/hang.png;" + "wait;" * 12 + "state"})
        early, late = [l for l in p.stdout.split("\n") if l.startswith("state:")]
        self.assertEqual(early, "state: Checking work | Not protecting yet | 0 | Not protecting yet: chec")
        self.assertRegex(late, r"^state: Protecting work \| 2 files .* \| 1 \| Everything is protected")

    def test_warns_before_history_has_to_go_and_says_when_it_did(self):
        self.sample(); w = self.watch(self.w); self.end(w); shots = os.environ.get("SHOTS", self.tmp)
        def ui(steps, floor): return [l for l in subprocess.run([BIN, "ui"], capture_output=True, text=True, timeout=120, env={**os.environ, "OHPHEW_HOME": self.home, "OHPHEW_MIN_FREE": str(floor), "OHPHEW_REHEARSE": "ready;wait;" + steps}).stdout.split("\n") if l.startswith("space")]
        self.assertEqual(ui("space", -(4 << 30)), ["space: none enough kept"])
        f = Path(self.home, "config.json"); f.write_text(json.dumps({**json.loads(f.read_text()), "trimmed": time.time() - 978307200}))
        s = os.statvfs(self.tmp); free = s.f_bavail * s.f_frsize
        self.assertEqual(ui(f"space:{shots}/space.png;shot:{shots}/low.png;seen;wait;wait;space", free), ["space: shown low trimmed", "space: none low kept"])
        self.assertNotIn("trimmed", f.read_text())

    def test_it_was_me_twice_offers_to_leave_the_folder_out(self):
        for i in range(30): self.write(f"app/build/{i}.o", f"{i}"); self.write(f"app/src/{i}.c", f"{i}")
        shots, make = os.environ.get("SHOTS", self.tmp), f"cd {self.w}/app && mkdir -p build && for i in $(seq 30)\ndo echo $i > build/$i.o\ndone"
        wipe, wait = f"run:rm -rf {self.w}/app/build", "wait;wait;wait"
        steps = (f"protect:{self.w};ready;{wipe};alarm:{shots}/a.png;mine;moments:1;run:{make};moments:2;{wipe};alarm:{shots}/a.png;mine;moments:3;alarm:{shots}/stop.png;stop;ready;panel;run:{make};{wait};{wipe};{wait};panel;state;"
                 f"folders;sheet:{shots}/folders.png;folders:off;again:{self.w}/app/build;ready;run:{make};moments:4;{wipe};alarm:{shots}/a.png;mine;panel;keep;moments:5;pause;run:rm -rf {self.w}/app/src;{wait};pause;moments:6;panel;state;shot:{shots}/paused.png")
        p = subprocess.run([BIN, "ui"], capture_output=True, text=True, timeout=400, env={**os.environ, "OHPHEW_HOME": self.home, "OHPHEW_QUIET": "0.6", "OHPHEW_REHEARSE": steps})
        got = [l for l in p.stdout.split("\n") if l and "unknown step" not in l]
        self.assertEqual([l for l in got if not l.startswith("state")], ["asked: nothing", f"asked: {self.w}/app/build", "panel: none", "panel: none", f"asked: {self.w}/app/build", "panel: shown", "panel: none"])
        self.assertTrue(self.history()[0]["whilePaused"])

    def test_only_one_app(self):
        def ui(home): p = subprocess.Popen([BIN, "ui"], stdout=subprocess.PIPE, text=True, env={**os.environ, "OHPHEW_HOME": home, "OHPHEW_REHEARSE": "wait;" * 20}); self.addCleanup(self.end, p); return p
        first = ui(self.home); time.sleep(1.5)
        many = [ui(self.home) for _ in range(3)]
        for p in many: self.assertEqual((p.wait(10), p.stdout.read().replace("unknown step wait\n", "")), (0, "OhPhew is already open.\n"))
        self.assertIsNone(first.poll()); self.end(first, signal.SIGKILL)   # a crash must not lock anyone out
        again = ui(self.home); time.sleep(1.5); self.assertIsNone(again.poll())


class DiskFull(Case):
    """Uses a small disk image of its own, never the real disk."""
    def setUp(self):
        self.outer = os.path.realpath(tempfile.mkdtemp(prefix="ohphew-disk-")); self.addCleanup(shutil.rmtree, self.outer)
        img = self.outer + "/d.sparseimage"; self.tmp = self.outer + "/mnt"
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "100m", "-type", "SPARSE", "-fs", "APFS", "-volname", "AUFull", img], check=True)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", self.tmp, img], check=True)
        self.addCleanup(subprocess.run, ["hdiutil", "detach", "-quiet", "-force", self.tmp])
        self.home, self.w = self.tmp + "/store", self.tmp + "/work"; os.mkdir(self.w)

    def fill(self):
        """Fill the disk to the last byte, the way a runaway agent would."""
        for size in (1 << 20, 4096, 1):
            try:
                with open(f"{self.tmp}/junk{size}", "wb", buffering=0) as f:
                    while f.write(b"j" * size): pass
            except OSError: pass

    def free_up(self):
        for p in Path(self.tmp).glob("junk*"):
            for _ in range(50):  # on a completely full APFS disk even deleting can fail for a moment
                try: p.unlink(); break
                except OSError: os.sync(); time.sleep(0.2)
        os.sync(); time.sleep(0.5)

    def edited(self, n):
        for i in range(n): self.write(f"d{i % 20}/f{i}", os.urandom(1500))
        before = describe(self.w); self.cli("start", self.w)
        for i in range(0, n, 2): Path(self.w, f"d{i % 20}/f{i}").write_bytes(os.urandom(1500))
        shutil.rmtree(self.w + "/d1"); self.cli("stop"); return before, describe(self.w)

    def test_restore_on_a_full_disk(self):
        before, _ = self.edited(2000); self.fill(); self.cli("restore", "--all"); self.same(before)

    def test_disk_too_full_or_filling_up_half_way(self):
        """Every file must be either the old or the agent's version, and finishing later must work."""
        before, after = self.edited(4000); seen = set()
        content = lambda t, p: (t.get(p) or (0,) * 6)[5]
        for room in (0, 800, 1200, 1600, 2000):
            Path(self.home, "reserve").unlink(missing_ok=True)
            Path(self.tmp, "room").write_bytes(b"r" * (room << 10)); self.fill(); os.unlink(self.tmp + "/room"); os.sync(); time.sleep(1)
            out = self.cli("restore", "--all", code=None); now = describe(self.w)
            for p in set(before) | set(after): self.assertIn(content(now, p), (content(before, p), content(after, p)))
            seen.add("half" if "disk is full. " in out else "nothing" if "nothing was changed" in out else "all")
            self.free_up(); self.cli("restore", "--all"); self.same(before, msg=f"room {room}")
            while diff(after, describe(self.w)): self.cli("undo-restore")
        print("\n  full disk outcomes:", seen); self.assertIn("half", seen)

    def test_start_and_stop_without_room(self):
        self.sample(); before = describe(self.w); self.fill()
        self.assertIn("Not enough free disk space", self.cli("start", self.w, code=1)); self.same(before)
        self.free_up(); self.cli("start", self.w); Path(self.w, "notes.txt").write_text("agent"); self.fill()
        self.cli("restore", "--all", code=None)
        self.free_up(); self.cli("restore", "--all"); self.same(before)


if __name__ == "__main__": unittest.main()
