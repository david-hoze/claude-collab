# Changelog

## Unreleased

- **Memory limits for shell commands**, for who wants them (Linux with systemd): `claude-collab config memory-limit on`. They're off until you turn them on, and it's your own choice for your computer, not the project's. With them, every shell command an agent runs gets a memory limit of its own, except those known to need little (`ls`, `cd`, `git status`…), so one that grows too big is stopped alone instead of the system closing terminals with the agents in them. A command waits until there's room, and is turned down when there isn't. Run `claude-collab install` again in each project for the hook.
- `claude-collab config` shows your own options and their file (`~/.config/claude-collab/config.json`).
- The README and the agents' guide (`CLAUDE_COLLAB.md`) say what Claude Collab is for: agents work together in one folder on one branch, instead of on branches of their own. Run `claude-collab install` again in each project to update the guide.

## 0.3.0.0 — 2026-12-24

A message board: every agent hears what the others should know, once, after its next command or edit and with the user's next message. Run `claude-collab install` again in each project to update its hooks and `.gitignore`.

**New**

- `claude-collab post me "..."` posts a message for all agents, and `claude-collab board` shows the latest posts.
- What happens in git is posted by itself, with the files it changed: commits, pulls, merges, switched branches, resets and rebases in the project's folder, and pushes. It's read from git's own logs, so it doesn't matter who did it or how. The agent is named when it committed through the tool, or when its command names the git command; otherwise it's "someone".
- An agent that joins sees the last posts. The others see who joins and leaves.
- An agent that found a resource taken is told when it's released.

## 0.2.0.0 — 2026-12-24

Two agents in one repository now really are kept apart. Run `claude-collab install` again in each project to update its hooks.

**Fixed**

- The settings written by `install` used a hook format Claude Code doesn't accept, and existing settings were left without hooks. `install` now merges the hooks into them.
- The edit hook claimed files for the last agent in the list instead of the session doing the edit, and let the edit through when another agent had the file. It now claims for its own session and stops the edit.
- The end of one session unregistered every agent.
- Files claimed by the hook (absolute paths) were never committed, and the same file under two paths wasn't seen as a conflict. All paths are now relative to the repository's root, and commands work from any folder in it.
- New files in new folders, and files with spaces or accents in their names, weren't committed.
- `commit` also committed whatever else was staged. It now commits exactly the agent's files (and, for a shared commit, what the other agents staged with it).
- Claims made at the same moment could be lost: the registry is now locked.
- Registering again (a resumed or compacted session) erased the agent's claims.
- Staged files could never be committed once the agent they were shared with had left.
- Exit codes 2 (timeout) and 3 (git failed) came out as 1, with a second line of JSON.
- `reservations` deleted expired reservations, so another agent could take a resource still in use. They're now shown as `expired`, and `reserve` fails on them at once instead of waiting. One whose holder is gone is taken over.
- A claim under a mistyped agent name created that agent. It's now an error.

**New**

- `me` stands for the current Claude Code session in every command.
- The hooks are part of the program (`claude-collab hook ...`): no bash scripts or `jq`.
- After a plain `git commit`, the agent's committed files are released.
- `--version`. Programs for Linux, Windows and macOS are built, tested and released by GitHub.

**Removed**

- `install.sh` and `hooks/` (use `claude-collab install`).

## 0.1.0.0 — 2026-03-02

Initial release.

- **File claims** — declare which files an agent is editing, with conflict detection and co-claiming (`--shared`)
- **Resource reservations** — exclusive access to shared resources (test suite, build) with TTL, timeout, and `--renew`
- **Safe git commits** — only commits an agent's own claimed files; two-phase commit for co-claimed files (first agent stages, last agent commits with combined message)
- **Automatic hooks** — `install` command sets up Claude Code hooks for auto-registration, auto-claiming, and auto-cleanup
- **Agent names** — `init --name` for human-readable agent identifiers, usable in place of hashes
- **Cross-platform** — works on Windows, macOS, and Linux; mkdir-based locking, normalized path handling
