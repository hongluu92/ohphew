"""Times the finished tool end to end. Usage: tool.py BINARY WORKDIR COUNT (WORKDIR must be empty and disposable)."""
import os, shutil, subprocess, sys, time
sys.path.insert(0, os.path.dirname(__file__) + "/../tests")
from tree import describe, diff
bin, base, n = sys.argv[1], os.path.realpath(sys.argv[2]), sys.argv[3]
w = base + "/work"; os.makedirs(w); subprocess.run([sys.executable, os.path.dirname(__file__) + "/make_tree.py", w, n], check=True)
env = {**os.environ, "AGENT_UNDO_HOME": base + "/store"}
def cli(label, *a):
    t = time.time(); r = subprocess.run([bin, *a], env=env, capture_output=True, text=True); dt = time.time() - t
    print(f"  {label:<34}{dt:7.2f}s  {(r.stdout + r.stderr).strip().splitlines()[0][:80]}", flush=True)
before = describe(w); print(f"{n} files:"); cli("start", "start", w)
parts = sorted(os.listdir(w)); shutil.rmtree(f"{w}/{parts[0]}")
files = sorted(os.path.join(d, x) for d, _, fs in os.walk(w) for x in fs)
for p in files[::20]:
    with open(p, "ab") as h: h.write(b"agent")
cli("changes (folder gone + 5% edited)", "changes"); cli("stop", "stop"); cli("restore --all", "restore", "--all")
print("  identical by hash and metadata:", not diff(before, describe(w)))
cli("start again", "start", w)
for x in os.listdir(w): shutil.rmtree(f"{w}/{x}")
cli("restore --all after wiping all", "restore", "--all"); print("  identical:", not diff(before, describe(w)))
