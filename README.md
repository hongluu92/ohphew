# Agent Undo

**An undo button for when an AI agent changes files on your Mac.**

An agent wipes a folder. You click once. Everything is back.

![An alert says that 132 files were just deleted](docs/1-alert.png)
![The window shows what changed](docs/2-what-changed.png)
![One click later everything is back](docs/3-everything-is-back.png)

**Status:** early version, used and tested on macOS 26. It is not a backup: do not rely on it as your only copy of anything.

## Try it safely

```sh
scripts/demo.sh          # made-up files in a temp folder, protected, window opens (first build takes about half a minute)
scripts/demo.sh wipe     # play a careless agent
scripts/demo.sh clean    # remove the demo
```

Needs macOS 13 or later and Apple's command line tools (`xcode-select --install`).

## Use it

```sh
scripts/make-app.sh      # builds "dist/Agent Undo.app": open it and choose folders
```

The app keeps watch from the menu bar. It remembers a week of changes, warns when many files are deleted or overwritten at once, shows the old version of a file, and restores one moment without touching later work.

The same from the command line:

```sh
swift build -c release
.build/release/agent-undo watch ~/Projects            # keep a history; Ctrl-C stops
.build/release/agent-undo history                     # the moments when something changed
.build/release/agent-undo restore --at last --all     # or: --at ID PATH...
.build/release/agent-undo undo-restore --at last
```

It looks at the files, not at the agent, so it should work with any of them, including desktop agents that click around. So far it has been tried with Claude Code.

## How it works

- **When files change** and things calm down, the app makes a copy-on-write clone of the chosen folders. File data is shared with the originals, so 100,000 files take about 3 seconds and 33 MB.
- **When many files go at once** it does not wait: about two seconds after the last one it makes the clone and warns, even if other files keep changing. Git's own files, build output and switched branches raise no alarm.
- **Two clones in a row** are one moment. Restoring it keeps everything that was edited after it.
- **History** keeps everything from the last hour, a clone every 15 minutes for a day (and all around an alarm), then one an hour for a week, and less if the disk runs low. The window shows about how much space it takes.
- **Restore** swaps items back one atomic rename at a time. Nothing is deleted: what a restore displaces is kept, so the restore can be undone too. If it is interrupted, the next command finishes it.
- **Newer work wins.** A file that changed after the agent finished is left alone and reported, unless you ask to replace it (your version is saved first).

No admin password, no account, no network access, no dependencies. Copies live in `~/Library/Application Support/AgentUndo`; `agent-undo forget ID` deletes them.

## What it cannot do

- **It cannot tell who made a change.** Edits you or another app make while a session runs are listed together with the agent's. macOS reveals that only to approved security software.
- **It cannot undo anything outside your chosen folders** or outside this Mac: sent email, payments, posts, databases, other apps' cloud data. Restoring a file in a synced folder syncs the restored version.
- Only what existed at the last clone is protected. A file that was made and deleted again within seconds may be missed.
- It is not a backup. The copies are on the same disk. They are closed (no permissions) whenever Agent Undo is not using them, so an accidental `rm -rf` of your home folder leaves them behind, but a program running as you could still open and delete them on purpose, or hit the moment they are in use.
- Downloaded libraries (`node_modules`, and `.venv` or `venv` made by Python) are not protected: install them again. Build folders are protected like everything else.
- The folders must be on the same disk as the storage. Your whole home folder cannot be chosen, only folders inside it.
- Space used by deleted files is freed only when their moment leaves the history, or when you `forget` a session you started by hand.
- Files that exist only in iCloud may not be protected. Folders in active use (databases, photo libraries) are not copied at one single instant.
- Hard links come back as separate files.

## Tests

`tests/run.sh` drives the real command line on temp folders and compares SHA-256 hashes, permissions, tags, access lists and dates: deletes, overwrites, moves, symlinks, Unicode names, locked files, edits during a restore, a full disk (on its own 100 MB disk image), being killed at every step, and random agents. Measurements are in [bench/results](bench/results/measurements.md).

## Source code

| Folder | What is in it |
|---|---|
| `Sources/agent-undo/Core` | Copies, history, comparing, restoring and watching. No interface. |
| `Sources/agent-undo/App` | The menu bar app |
| `Sources/agent-undo/CLI` | The command line, and the start of the program |
| `Resources` | Icon and `Info.plist` |
| `scripts` | Build the app, draw the icon, run the demo |
| `tests`, `bench` | Tests and measurements |

## License

MIT
