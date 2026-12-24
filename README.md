# Agent Undo (working name)

**An undo button for when an AI agent changes files on your Mac.**

An agent wipes a folder. You click once. Everything is back.

![An agent deleted the photos and invoices](docs/1-agent-wiped-it.png)
![One click later](docs/2-everything-is-back.png)

Status: prototype. Do not rely on it as your only copy of anything.

## Try it safely

```sh
./demo.sh          # made-up files in a temp folder, protected, window opens (first build takes about half a minute)
./demo.sh wipe     # play a careless agent
./demo.sh clean    # remove the demo
```

Needs macOS 13 or later and Apple's command line tools (`xcode-select --install`).

## Use it

```sh
swift build -c release
.build/release/agent-undo ui                 # the window
.build/release/agent-undo start ~/Projects   # or the command line
.build/release/agent-undo changes
.build/release/agent-undo restore --all      # or: restore PATH...
.build/release/agent-undo undo-restore
```

It looks at the files, not at the agent, so it should work with any of them, including desktop agents that click around. So far it has been tried with Claude Code.

## How it works

- **Start** makes a copy-on-write clone of the chosen folders. File data is shared with the originals, so 100,000 files take about 3 seconds and 33 MB.
- **Agent is done** makes a second clone. Anything edited after that is yours and is kept.
- **Restore** swaps items back one atomic rename at a time. Nothing is deleted: what a restore displaces is kept, so the restore can be undone too. If it is interrupted, the next command finishes it.
- **Newer work wins.** A file that changed after the agent finished is left alone and reported, unless you ask to replace it (your version is saved first).

No admin password, no account, no network access, no dependencies. Copies live in `~/Library/Application Support/AgentUndo`; `agent-undo forget ID` deletes them.

## What it cannot do

- **It cannot tell who made a change.** Edits you or another app make while a session runs are listed together with the agent's. macOS reveals that only to approved security software.
- **It cannot undo anything outside your chosen folders** or outside this Mac: sent email, payments, posts, databases, other apps' cloud data. Restoring a file in a synced folder syncs the restored version.
- Only what existed when you pressed Start is protected. Between Start and Restore there is one restore point, not a full history.
- It is not a backup. The copies are on the same disk. They are closed (no permissions) whenever Agent Undo is not using them, so an accidental `rm -rf` of your home folder leaves them behind, but a program running as you could still open and delete them on purpose, or hit the moment they are in use.
- Downloaded libraries (`node_modules`, and `.venv` or `venv` made by Python) are not protected: install them again. Build folders are protected like everything else.
- The folders must be on the same disk as the storage. Your whole home folder cannot be chosen, only folders inside it.
- Space used by files the agent deleted is not freed until you forget the session.
- Files that exist only in iCloud may not be protected. Folders in active use (databases, photo libraries) are not copied at one single instant.
- Hard links come back as separate files.

## Tests

`tests/run.sh` drives the real command line on temp folders and compares SHA-256 hashes, permissions, tags, access lists and dates: deletes, overwrites, moves, symlinks, Unicode names, locked files, edits during a restore, a full disk (on its own 100 MB disk image), being killed at every step, and random agents. Measurements are in [bench/results](bench/results/measurements.md).

## License

MIT
