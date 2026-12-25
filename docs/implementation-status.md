# Implementation Status

## Architecture

Written in Haskell (GHC 9.6), built with Cabal. Single binary: `claude-collab` / `claude-collab.exe`.

### Module layout

```
app/
├── Main.hs                    # CLI parser (optparse-applicative)
├── ClaudeCollab/
│   ├── Types.hs               # Data types, JSON instances, path constants
│   ├── Lock.hs                # mkdir-based locking
│   ├── Registry.hs            # registry.json read/write
│   ├── Board.hs               # The message board, and reading git's logs for it
│   ├── Git.hs                 # git status/add/commit wrappers
│   ├── Paths.hs              # Repository root, paths relative to it
│   ├── Config.hs             # The user's own options
│   ├── Memory.hs             # Memory limits: light commands, room, boxes
│   ├── Hook.hs               # The Claude Code hooks
│   ├── Commands.hs            # All command implementations
│   └── Install.hs             # Install hooks, config, and resources into a repo
test/
└── Spec.hs                    # Test suite
```

### Dependencies

- `optparse-applicative` — CLI parsing
- `aeson` / `aeson-pretty` — JSON
- `directory` — file/directory operations
- `process` — git subprocess execution
- `time` — timestamps
- `filepath` — path manipulation
- `bytestring` / `text` — string handling
- `containers` — Map

## Concurrency & atomicity

### mkdir locks

The only locking mechanism. `mkdir` is atomic on NTFS, ext4, APFS, and HFS+. Four lock directories:

| Lock | Path | Stale timeout | Used by |
|------|------|---------------|---------|
| Git | `.claude/agents/.git-lock/` | 120s | `commit` (one at a time) |
| Registry | `.claude/agents/.registry-lock/` | 10s | every change to `registry.json` |
| Board | `.claude/agents/.board-lock/` | 10s | every change to `board.json` |
| Reserve | `.claude/agents/.reserve-lock/` | 5s | `reserve`, `release`, `cleanup` |

Behavior: spin-retry every 20ms. If the lock directory is older than the stale timeout, force-break it (rmdir + retry).

### Atomic file writes

All JSON file writes use write-to-temp-then-rename.

### Registry writes

Every read-modify-write of `registry.json` holds the registry lock. `commit` decides on a snapshot, runs git without that lock, and then removes only the claims it saw in the snapshot.

## Path handling

File paths are stored relative to the repository's root, with forward slashes, whichever way they were given. Folders are resolved through symbolic links; a link that is itself in the repository stays itself.

## Git integration

Uses `readProcessWithExitCode` to run:
- `git status --porcelain -z --untracked-files=all --no-renames`: exact names, every new file by itself
- `git add` / `git rm --cached`: stages specific files, deleted ones too
- `git commit -m <message> -- <files>`: commits only these files
- `git rev-parse --short HEAD`: the commit's hash
- `git rev-parse --git-path logs/...`: where git's logs are; `git diff --name-only`: what a pull or commit changed

## Test coverage

Tests across 5 sections:

| Section | Coverage |
|---------|----------|
| Lock | Acquire/release, bracket pattern |
| Registry | Empty read, write/read, modify |
| Reservations | Defaults, reserve, release, expiry detection, holder check |
| Integration | Claim, conflict detection, co-claim, git operations |
| End to end | The real program: hooks, commits, shared files, simultaneous claims, reservations, the board (posts, commits, pushes, pulls, resets), install |

Tests run in a temporary directory with a fresh git repo.

## Known limitations

- Files changed through the shell aren't claimed by a hook; the agent has to claim them.
- Files in submodules aren't claimed or committed.
- The board can't wake an idle agent, and what happens in git is posted when an agent next runs a command.
- Git's logs don't say who ran git: a push from inside a script, or from a command still running in the background, is by "someone".
- With git's `reftable` storage, or with `core.logAllRefUpdates` off, there are no logs to read, so nothing from git is posted.
- A session that crashes stays registered until `cleanup`.
- git can't commit selected files in the middle of a merge, so `commit` fails there.
- The `purpose` field on reservations is declared in the type but never set by any command.
- No `--purpose` flag on `reserve`.
- `tee` appends to the log file without rotation or size limits.
