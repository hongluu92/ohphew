# Measurements

Mac mini (Mac16,10, M4, 16 GB), macOS 26.3, 24 Dec 2026. Made-up files of 0.5 to 8 KB, 100 per folder: 10k files = 60 MB, 100k = 598 MB.
Run on an APFS disk image unless noted, so free-space readings are not disturbed. Reproduce with `bench/run.sh`.

| Mechanism | Without admin | 10k files | 100k files | Extra disk | Misses |
|---|---|---|---|---|---|
| `clonefile()` on the folder | yes | 0.14 to 0.17 s (real disk: 0.11 s) | 2.7 to 4.2 s | 3.3 MB / 33 MB | access lists, setuid bits, folder dates; one unreadable file makes it refuse the whole folder |
| `copyfile()` recursive clone | yes | 0.82 s (real disk: 0.75 s) | 8.7 to 10.5 s | 3.3 MB / 33 MB | stops at the first unreadable file |
| plain copy, for comparison | yes | 3.5 s | not run | 60 MB | |
| APFS snapshot (`fs_snapshot_create`) | **no**: "Operation not permitted" | could not be timed | could not be timed | not measured | covers the whole disk, not chosen folders |
| FSEvents, deleting everything | yes | 10,107 events, 0 dropped, 0.1 s behind | 101,051 events, 0 dropped, 0.1 s behind | none | keeps no content, does not say who did it; moving a folder of 10k files gives 2 events |
| Listing the folder (`lstat`) | yes | 0.04 s | 0.16 to 0.18 s | none | |

`tmutil localsnapshot` was not run: it would snapshot the owner's whole disk.

## The finished tool (release build)

| | 10k files | 100k files |
|---|---|---|
| start | 0.2 to 0.7 s | 2.6 to 3.7 s |
| list changes | 0.06 s | 0.58 s |
| stop | 0.25 s | 4.6 s |
| restore 2,400 / 6,900 files | 0.27 s | 5.5 s |
| restore after everything was wiped | 0.29 s | 4.8 s |

All restores were identical by SHA-256 and metadata.
