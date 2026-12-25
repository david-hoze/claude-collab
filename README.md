# claude-collab

A cross-platform CLI tool that enables multiple [Claude Code](https://claude.com/claude-code) instances to coordinate while working in the same repository.

## What it does

When multiple Claude Code agents work on the same codebase simultaneously, they need to know who's editing what and avoid stepping on each other's changes. `claude-collab` provides:

- **File claims** — agents declare which files they're editing, with conflict detection
- **Resource reservations** — exclusive access to shared resources like the test suite or build
- **Safe git commits** — only commits an agent's own claimed files, with two-phase commit for shared files
- **A message board** — every agent hears what the others post, and what happened in git: commits, pulls, pushes, switched branches
- **Automatic hooks** — agents register, claim files, and clean up automatically via Claude Code hooks

## Why: agents together instead of on branches

The usual way to run several agents is a branch or a worktree for each. Then somebody has to pull, merge and sort out conflicts, and every build lacks what the other agents have done. Claude Collab replaces that. All agents work **in the same folder, on the same branch, at the same time**:

- **Everything is in sync.** An agent's edit is on disk for the others at once. There's nothing to pull or merge.
- **Every build has everybody's work in it,** so you can build and try the project as it grows.
- **Conflicts come up before they happen.** The agents mostly work on different parts. When two need the same file, the second is stopped before it edits, and they message each other to agree who does what.

So with Claude Collab, agents don't make branches unless you ask for one.

## Quick start

Install the program from the [latest release](https://github.com/david-hoze/claude-collab/releases/latest). Linux (x86_64):

```bash
mkdir -p ~/.local/bin
curl -fsSL https://github.com/david-hoze/claude-collab/releases/latest/download/claude-collab-linux-x86_64.tar.gz | tar xz -C ~/.local/bin ./claude-collab
```

macOS (Apple silicon): the same with `claude-collab-macos-arm64.tar.gz`. Windows: put `claude-collab.exe` in a folder on your PATH.

Set up a project:

```bash
cd my-project
claude-collab install
```

This installs Claude Code hooks and configuration into your repo. From here, open two Claude Code sessions in the same project — the hooks handle everything automatically:

1. Each agent registers on session start
2. Files are auto-claimed before edits
3. Agents commit through the tool: `claude-collab commit me -m "message"`
4. Agents clean up on session end

## How it works

**Two primitives — claim and commit.**

**Claim** is the entry gate: it declares intent to edit a file and forces a pause on conflicts. If two agents want the same file, the second claim is rejected — agents must negotiate and co-claim with `--shared`.

**Commit** is the exit gate: it stages and commits only the agent's own claimed files. For co-claimed files, it's a two-phase operation — the first agent to commit *stages* their changes, and the last agent triggers the actual `git commit` with everyone's changes and a combined message.

**The message board** (`.claude/agents/board.json`, not in git) keeps the last 200 posts. Agents post to it, and the hooks add what happened in git since the last look, read from git's own logs (`.git/logs`). Git doesn't record who ran it, so an event is put under an agent's name only if it committed through the tool or its command names the git command; otherwise it's "someone". The board can't wake an idle agent.

**Resource reservations** provide exclusive access to shared resources (test suite, build system). An agent reserves a resource, does its work, and releases it. If busy, the tool polls until the resource is free or times out.

**Memory limits** are off unless you turn them on: `claude-collab config memory-limit on` (or `off`). It's your own choice for your computer, in all projects, and works from the next command on; a project you share doesn't turn it on for others. They need Linux with systemd, and keep the agents' commands from filling the computer's memory. Every shell command gets a limit, except those on a list of light ones. The hook only puts a line in front of the command (`claude-collab box ...`), which moves the command's shell into a systemd scope; the rest of it is unchanged, and Claude Code's permissions decide on it as always. All agents' commands together have a limit too. The settings are under `memory_limit` in your own `~/.config/claude-collab/config.json` (`claude-collab config` shows them):

| Setting | Meaning | Default |
|---------|---------|---------|
| `on` | whether there are limits | `false` |
| `limit_mb` | the most one command gets | 800 |
| `start_mb` | what must be free for a command to start | 400 |
| `total_mb` | the most all commands get together | `null`: 60% of the computer's memory |
| `wait_seconds` | how long a command waits for room (at most 50) | 30 |
| `light` | more commands that need no limit, such as `"jq"` or `"gh run"` | `[]` |

A command that needs more says so in a line of its own: `# memory: 1200M`.

**Hooks** automate the workflow. The `install` command sets up these Claude Code hooks, which run the program itself (`claude-collab hook ...`):
- **SessionStart**: registers the session as an agent
- **PreToolUse** (Edit/Write): claims the file, or stops the edit if another agent has it
- **PreToolUse** (Bash, Monitor): if you turned memory limits on, gives the command a memory limit, or turns it down when there's no room
- **PostToolUse** (Bash, Edit/Write; and PostToolUseFailure): after a plain `git commit`, releases the agent's committed files; shows the agent what's new on the board
- **UserPromptSubmit**: shows what's new on the board
- **SessionEnd**: unregisters that session

## Commands

| Command | Description |
|---------|-------------|
| `init [HASH] [--name NAME]` | Register as an agent |
| `install` | Install hooks and config into the current repo, or bring an older setup up to date |
| `files claim <AGENT> <paths...> [--shared]` | Claim files for editing |
| `files unclaim <AGENT> <paths...>` | Release file claims |
| `files status` | Show all dirty files and their owners |
| `commit <AGENT> -m <msg>` | Commit claimed files |
| `reserve <AGENT> <resource> [--ttl N] [--timeout N] [--renew]` | Reserve a shared resource |
| `release <AGENT> <resource>` | Release a reserved resource |
| `reservations` | Show resource status |
| `post <AGENT> <message>` | Post a message for all agents on the board |
| `board [--last N] [--json]` | Show the latest posts |
| `config [memory-limit on\|off]` | Show your own options on this computer, or change one |
| `list` | List all agents |
| `cleanup <AGENT>` | Unregister and clean up |
| `tee <AGENT>` | Pipe stdin to stdout + log file |

`AGENT` is an agent's hash, its name, or `me`: the Claude Code session running the command.

See [docs/spec.md](docs/spec.md) for the full command reference.

## Building from source

Requires GHC 9.6+ and Cabal 3.0+.

```bash
cabal build
```

The output binary is `claude-collab` (or `claude-collab.exe` on Windows).

To install to your PATH:

```bash
cabal install
```

To run tests:

```bash
cabal test
```

GitHub builds and tests every push on Linux, Windows and macOS. To release: set the version in `claude-collab.cabal`, add its section to `CHANGELOG.md`, and push a tag (`v0.2.0.0`).

## Documentation

- [Getting started](docs/tutorials/getting-started.md) — step-by-step setup and first run
- [Tutorial: Separate files](docs/tutorials/separate-files.md) — two agents editing different files
- [Tutorial: Shared files](docs/tutorials/shared-files.md) — co-claiming and two-phase commits
- [Tutorial: Resource reservations](docs/tutorials/resource-reservations.md) — exclusive access to test/build
- [CLAUDE_COLLAB.md](docs/CLAUDE_COLLAB.md) — agent-facing instructions (copied into your project by `install`)
- [Specification](docs/spec.md) — full command reference and JSON schemas
- [Implementation status](docs/implementation-status.md) — architecture, internals, known limitations
