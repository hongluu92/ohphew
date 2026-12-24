<p align="center"><img src="docs/icon.png" width="128" alt=""></p>

<h1 align="center">OhPhew</h1>

<p align="center"><b>The undo button for when AI agents wipe your Mac's folders.</b><br>
Free, open source, and everything stays on your Mac.</p>

![An agent deletes 132 files. OhPhew warns, one click, and everything is back.](docs/demo.gif)

You let an agent work on real files. One day it "tidies up" the wrong folder, and `rm` does not use the Trash.

OhPhew sits in the menu bar and remembers how your folders looked. When many files vanish at once it warns you within seconds, and one click puts them back.

## Install

```sh
brew install hongluu92/tap/ohphew && ohphew ui
```

Homebrew builds it on your Mac, which takes about a minute. Then choose the folders to protect. Needs macOS 13 or later; so far it has been used and tested on macOS 26.

<details><summary>Without Homebrew</summary>

Needs Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/hongluu92/ohphew && cd ohphew
scripts/make-app.sh && open dist/OhPhew.app
```
</details>

**Want to see it work first?** This uses made-up files in a temporary folder and touches nothing of yours. In the source folder:

```sh
scripts/demo.sh         # makes the files and opens the app
scripts/demo.sh wipe    # plays a careless agent
scripts/demo.sh clean   # removes the demo
```

## What it does

- **Warns about mass deletion and overwriting**, about two seconds after the last file, even while other files keep changing. Switching git branches and cleaning build output raise no alarm.
- **Puts things back exactly**: contents, dates, permissions, Finder tags and access lists.
- **Leaves your newer work alone.** A file that you edited after the accident is not overwritten, unless you ask for it.
- **Can undo the undo.** A restore deletes nothing, so it can be reversed too.
- **Remembers up to a week** of changes, by day. Look at an old version first, restore one file, or everything.
- **Survives `rm -rf ~`.** Its copies are locked away while it is not using them.
- **Works with any agent**, or a script, or you at 2 a.m.: it watches the files, not the program.

No account, no admin password, no network access, no dependencies.

![The window lists what changed in one moment](docs/window.png)

## Please read this before you trust it

**It is an early version, and it is not a backup.** Keep Time Machine or another backup as well.

- The copies are on the same disk. A broken disk takes them along, and a program running as you could delete them on purpose.
- It cannot tell who made a change. Your own edits from the same moment are listed too, and *Restore All* reverses them.
- It protects only the folders you choose, on the same disk as its storage, and not your whole home folder. Sent mail, databases and online services are out of reach.
- A file that is made and deleted again within seconds may be missed. Files that exist only in iCloud may not be protected.
- `node_modules` and Python's `.venv` are left out: install them again.
- The space of deleted files is freed only when their moment leaves the history. Hard links come back as separate files.

## How it works

When files change, OhPhew makes a copy-on-write clone of your folders. APFS shares the data with the originals, so protecting [100,000 files took about 3 seconds and 33 MB](bench/results/measurements.md) on an M4 Mac mini. Two clones in a row are one *moment* that you can undo.

Everything from the last hour is kept, then one clone every 15 minutes for a day (and all around an alarm), then one an hour for a week. The oldest go first when the disk runs low.

A restore swaps items one atomic rename at a time and writes a journal, so if it is interrupted, it is finished later. The history is in `~/Library/Application Support/OhPhew`.

## Command line

```sh
ohphew history                     # the moments when something changed
ohphew restore --at last --all     # or: --at ID PATH...
ohphew undo-restore --at last
ohphew watch ~/Projects            # keep watch without the app; Ctrl-C stops
```

Or set one restore point yourself: `ohphew start FOLDER`, `changes`, `stop`, `restore --all`. See `ohphew help`.

## Contributing

Has an agent broken something that OhPhew did not bring back? [Open an issue](https://github.com/hongluu92/ohphew/issues): that is the most useful thing you can send.

`tests/run.sh` drives the real program on temporary folders and compares hashes, permissions, tags and dates. It covers full disks, being killed at every step, and random agents, and takes about a minute.

| Folder | What is in it |
|---|---|
| `Sources/ohphew/Core` | Copies, history, comparing, restoring and watching. No interface. |
| `Sources/ohphew/App` | The menu bar app |
| `Sources/ohphew/CLI` | The command line, and the start of the program |
| `scripts`, `packaging` | Build the app, demo, video; Homebrew formula |
| `tests`, `bench` | Tests and measurements |

## Author

Made by [hongluu92](https://github.com/hongluu92). [MIT license](LICENSE).
