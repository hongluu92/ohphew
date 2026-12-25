<p align="center"><img src="docs/icon.png" width="128" alt=""></p>

<h1 align="center">OhPhew</h1>

<p align="center"><b>The undo button for when AI agents wipe your Mac's folders.</b><br>
Free, open source, and everything stays on your Mac.</p>

![An agent deletes 132 files. OhPhew warns, one click, and everything is back.](docs/demo.gif)

You let an agent work on real files. One day it "tidies up" the wrong folder, and `rm` does not use the Trash.

OhPhew sits in the menu bar and remembers how your folders looked. When many files vanish at once it warns you within seconds, and one click puts them back.

## Install

```sh
brew install koryudev/tap/ohphew && ohphew ui
```

Homebrew builds it on your Mac, which takes about a minute. Then choose the folders to protect. Needs macOS 13 or later; so far it has been used and tested on macOS 26.

<details><summary>Without Homebrew</summary>

Needs Apple's command line tools (`xcode-select --install`).

```sh
git clone https://github.com/koryudev/ohphew && cd ohphew
scripts/make-app.sh && open dist/OhPhew.app
```
</details>

**Want to see it work first?** This uses made-up files in a temporary folder and touches nothing of yours. In the source folder:

```sh
scripts/demo.sh         # makes the files and opens the app
scripts/demo.sh wipe    # plays a careless agent
scripts/demo.sh clean   # removes the demo
```

## Why not just Git, the Trash or Time Machine?

Keep using them. Each one leaves a gap that agents fall into:

| | What it misses | What OhPhew does |
|---|---|---|
| **Trash** | `rm` and scripts skip it | Watches the folder, so it does not matter how a file went |
| **Git** | Files you never committed, and folders that are not repositories | Covers any folder you choose, with nothing to commit |
| **Time Machine** | Works about once an hour, and does not tell you that something went wrong | Copies about 20 seconds after changes settle, and warns you |
| **Claude Code's `/rewind`** | [Files that only Bash commands changed](https://code.claude.com/docs/en/checkpointing#bash-command-changes-not-tracked) | Works the same for every agent and every command |

## How it works

1. **Watch.** macOS tells OhPhew which files change. It does not need to know the agent, or hook into it.
2. **Clone.** Once changes settle, it makes a copy-on-write clone of your folders. APFS shares the data with the originals, so a clone is fast and small: [100,000 files took about 3 seconds and 33 MB](bench/results/measurements.md) on an M4 Mac mini.
3. **Compare.** Two clones in a row are one *moment*. If many files vanished or were overwritten between them, you get a warning.
4. **Swap back.** A restore moves items one atomic rename at a time and writes a journal, so if it is interrupted, it is finished later. What it replaces is kept, which is why you can undo the undo.

Everything from the last hour is kept, then one clone every 15 minutes for a day (and all around an alarm), then one an hour for a week. When less than about 3 GB is free for a while, the oldest go first, except the last hour. OhPhew warns you 2 GB before that, and tells you when it had to delete some. The history is in `~/Library/Application Support/OhPhew`.

## What it does

- **Warns about mass deletion and overwriting**, about two seconds after the last file, even while other files keep changing. Switching git branches and cleaning build output raise no alarm.
- **Puts things back exactly**: contents, dates, permissions, Finder tags and access lists.
- **Leaves your newer work alone.** A file that you edited after the accident is not overwritten, unless you ask for it.
- **Can undo the undo.** A restore deletes nothing, so it can be reversed too.
- **Stays out of your way when it was you.** What you move to the Trash is recorded without a warning, and so is what you do while it is paused. [More](#deleting-things-yourself)
- **Names the command that did it**, if you use Claude Code and [connect it](#which-agent-did-it).
- **Remembers up to a week** of changes, by day. Look at an old version first, restore one file, or everything.
- **Survives `rm -rf ~`.** Its copies are locked away while it is not using them.
- **Works with any agent**, or a script, or you at 2 a.m.: it watches the files, not the program.

No account, no admin password, no network access, no dependencies.

![The window lists what changed in one moment](docs/window.png)

## Please read this before you trust it

**It is an early version, and it is not a backup.** Keep Time Machine or another backup as well.

- The copies are on the same disk. A broken disk takes them along, and a program running as you could delete them on purpose.
- macOS does not say who made a change. With Claude Code connected, OhPhew makes a good guess; it is not proof. Your own edits from the same moment are listed too, and *Restore All* reverses them.
- It protects only the folders you choose, on the same disk as its storage, and not your whole home folder. Sent mail, databases and online services are out of reach.
- Work from the last moments before an accident may be missed: a copy is made about 20 seconds after changes settle, or every 5 minutes while they go on. Files that exist only in iCloud may not be protected.
- An agent that uses the Trash raises no warning, unless it is Claude Code and connected. The files are in the Trash and in the history.
- `node_modules` and Python's `.venv` are left out: install them again.
- The space of deleted files is freed only when their moment leaves the history. Hard links come back as separate files.

## Deleting things yourself

Just delete them. There is nothing to switch off first.

- **In Finder:** the files go to the Trash. OhPhew records it, so you can still change your mind, and raises no warning. If Claude Code is [connected](#which-agent-did-it) and seems to have done it, you are warned all the same.
- **In Terminal:** `rm` looks the same whoever types it, so OhPhew asks. Click *It Was Me*.
- **The same folder again and again**, such as build output: after the second *It Was Me*, OhPhew offers to stop protecting it. You can also right-click it in the list, or use *Leave Out a Subfolder…* under *Folders*. Files deleted there cannot be brought back. Copies made before that stay in the history for up to a week.

Leaving a folder out works only in the app, not on the command line, so that an agent does not do it in passing.

## Which agent did it?

```sh
ohphew connect claude      # shows what to add to ~/.claude/settings.json
```

Claude Code then tells OhPhew which shell commands it runs, and an alarm can say **Likely Claude Code: `rm -rf Photos`**. "Likely" means that the command deletes or changes files and points at the ones that are gone. If it only ran at the same time, the alarm says "was running" instead.

The commands stay on your Mac and are forgotten after an hour, except one that matches a change: it is kept with that moment. Commands can contain passwords, so look before you share a screenshot. Claude Code is the only agent so far, and files changed without a shell command are not matched.

## Command line

```sh
ohphew history                     # the moments when something changed
ohphew restore --at last --all     # or: --at ID PATH...
ohphew undo-restore --at last
ohphew watch ~/Projects            # keep watch without the app; Ctrl-C stops
```

Or set one restore point yourself: `ohphew start FOLDER`, `changes`, `stop`, `restore --all`. See `ohphew help`.

## Contributing

Has an agent broken something that OhPhew did not bring back? [Open an issue](https://github.com/koryudev/ohphew/issues): that is the most useful thing you can send.

`tests/run.sh` drives the real program on temporary folders and compares hashes, permissions, tags and dates. It covers full disks, being killed at every step, and random agents, and takes about a minute.

| Folder | What is in it |
|---|---|
| `Sources/ohphew/Core` | Copies, history, comparing, restoring and watching. No interface. |
| `Sources/ohphew/App` | The menu bar app |
| `Sources/ohphew/CLI` | The command line, and the start of the program |
| `scripts`, `packaging` | Build the app, demo, video; Homebrew formula |
| `tests`, `bench` | Tests and measurements |

## Author

Made by [koryudev](https://github.com/koryudev). [MIT license](LICENSE).
