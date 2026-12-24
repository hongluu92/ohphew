"""make_tree.py DIR COUNT: COUNT made-up files of 0.5-8 KB, 100 per folder."""
import os, random, sys
root, n = sys.argv[1], int(sys.argv[2]); r = random.Random(1)
for i in range(n):
    d = f"{root}/part{i//2000:03d}/folder{i//100:04d}"
    if i % 100 == 0: os.makedirs(d)
    with open(f"{d}/file{i:06d}.txt", "wb") as f: f.write(r.randbytes(r.randint(512, 8192)))
