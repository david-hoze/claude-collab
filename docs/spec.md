# `claude-collab` — Specification

## Overview

`claude-collab` is a cross-platform CLI tool that enables multiple Claude Code instances to coordinate while working in the same repository. It provides:

- A **file claim registry** so agents can see who's working on what
- A **resource reservation system** for exclusive operations (tests, builds, installs)
- A safe **git commit wrapper** that only commits an agent's own files

### Design philosophy

**Two primitives — claim and commit.**

Claim is the entry gate: it declares intent to edit a file and forces a pause on conflicts. Commit is the exit gate: for co-claimed files, it's a two-phase operation where the first agent to commit *stages* and the last agent triggers the actual `git commit` with everyone's changes.

No rigid locks on files, no mutexes — the only hard serialization is the physical `git commit` invocation (because git itself can't handle two simultaneous commits).

## File structure

```
.claude/agents/
├── registry.json            # Agent registry with file claims
├── resources.json           # Defined resources (test, build, install, ...)
├── reservations.json        # Active resource reservations
├── board.json               # The message board
├── <agent-hash>/
│   └── output.log           # Optional tee'd output
└── ...
```

## CLI commands

```
claude-collab init [HASH] [--name NAME]
claude-collab install
claude-collab files claim <AGENT> <path> [<path>...] [--shared]
claude-collab files unclaim <AGENT> <path> [<path>...]
claude-collab files status
claude-collab commit <AGENT> -m <message>
claude-collab reserve <AGENT> <resource> [--ttl SECONDS] [--timeout SECONDS] [--renew]
claude-collab release <AGENT> <resource>
claude-collab reservations
claude-collab post <AGENT> <message>
claude-collab board [--last N] [--json]
claude-collab list
claude-collab cleanup <AGENT>
claude-collab tee <AGENT>
```

`AGENT` is an agent's hash, its name, or `me`: the Claude Code session running the command (from `CLAUDE_CODE_SESSION_ID`), registered if it isn't yet.

Commands run from any folder of the repository. Paths may be absolute or relative to the current folder; they're stored relative to the repository's root.

All commands but `install` and `board` print JSON to stdout and diagnostics/warnings to stderr.

---

## Command reference

### `init [HASH] [--name NAME]`

Registers a new agent and sets up the working environment.

- `HASH` is optional — if omitted, a random hash is generated.
- `--name` sets a human-readable name for the agent (e.g., `--name "agent-a3f8b201"`). The name can be used instead of the hash in all subsequent commands.

1. Creates `.claude/agents/<hash>/` directory.
2. Creates `resources.json` with defaults if it doesn't exist:
   ```json
   {
     "test": { "default_ttl": 1800, "description": "Test suite" },
     "build": { "default_ttl": 1800, "description": "Build / compile" },
     "install": { "default_ttl": 1800, "description": "Package installation (npm, pip, etc.)" }
   }
   ```
3. Creates `reservations.json` as `{}` if it doesn't exist.
4. Adds an entry to `registry.json` (an agent that is already registered keeps its claims) with `started` timestamp, empty `claimed` map, `status: "active"`, and optional `agentName`.

**Output:** `{"ok": true, "hash": "<hash>", "agent_dir": ".claude/agents/<hash>"}`

### `install`

Installs hooks and configuration into the current repository for automatic multi-agent coordination.

Creates or updates:
- `CLAUDE_COLLAB.md`: agent-facing instructions (always this version's)
- `.claude/settings.json`: the hooks, merged into what's there; the entries and scripts of version 0.1 are removed
- `.claude/agents/resources.json`: default shared resources (if missing)
- `.claude/settings.json` also allows `Bash(claude-collab box:*)`, which only sets a limit (used when the user turned memory limits on)
- `.gitignore`: the registry and reservations, which only matter on this machine
- `CLAUDE.md`: a collaboration section (if it doesn't mention CLAUDE_COLLAB)

Running it again changes nothing that is up to date.

**Output:** Status messages to stdout describing what was created/updated.

### `hook <event>`

Run by Claude Code, which gives the event as JSON on stdin. The agent is the first 8 characters of the event's `session_id`. Uses `CLAUDE_PROJECT_DIR` to find the repository.

- `session-start`: registers the session and tells it its name, the other agents and the news on the board (a new agent gets the last 10 posts).
- `prompt` (UserPromptSubmit): tells the session what's new on the board.
- `pre-edit`: claims `file_path` (or `notebook_path`). If another agent has it, exits with code 2, which stops the edit and shows the reason to the agent. Files that git ignores, or that belong to another repository or a submodule, are skipped.
- `pre-shell` (PreToolUse of Bash and Monitor): does nothing unless the user turned memory limits on. Then it puts `claude-collab box NAME MB TOTAL` and a new line in front of the command (`updatedInput`, without a permission decision). Commands made only of light ones are left alone; a substitution, a subshell or a here-document never counts as light. A command may start when `start_mb` (or what it asks for with `# memory: N`) fits in the free memory, less what the running boxes may still take: a box younger than 30 seconds up to its `start_mb`, an older one as much again as it uses. Otherwise the hook looks again every second for `wait_seconds`, then denies the command with the reason.
- `post-tool` (PostToolUse and PostToolUseFailure; `post-bash` in 0.2): if the command contained `git commit`, releases this agent's claims on files that are now clean. Then tells the session what's new on the board. In a subagent (`agent_id` in the event) nothing is told, so the news stays for the session itself.
- `session-end`: does `cleanup` for this session only.

### `files claim <hash> <path> [<path>...] [--shared]`

Declares intent to edit one or more files. This is one of the two core primitives.

For each path:
- **Unclaimed:** added to this agent's claims. Success.
- **Already claimed by this agent:** no-op. Success.
- **Claimed by another agent, `--shared` NOT set:** prints a warning to stderr and rejects the claim. **Exit code 1.** The agent is expected to negotiate and retry with `--shared`.
- **Claimed by another agent, `--shared` IS set:** adds a co-claim. Both agents now share the file.

The `--shared` flag is an intentional friction point. Without it, a conflicting claim fails, forcing the agent to pause and negotiate before proceeding.

**Output:**
```json
{
  "ok": true,
  "claimed": ["src/auth.ts"],
  "shared": ["src/routes.ts"],
  "rejected": []
}
```

`ok` is `false` and exit code is 1 if any files were rejected.

### `files unclaim <hash> <path> [<path>...]`

Removes file claims.

**Output:** `{"ok": true, "unclaimed": ["src/auth.ts"]}`

### `files status`

Cross-references `git status` with the claim registry.

**Output:**
```json
{
  "ok": true,
  "files": [
    {"path": "src/auth.ts", "status": "M", "owner": "abc1"},
    {"path": "src/new.ts", "status": "??", "owner": "unclaimed"}
  ]
}
```

Exit code 3 if git fails.

### `commit <hash> -m <message>`

Commits this agent's claimed dirty files. This is the second core primitive.

**Rules:**
- **All-or-nothing per commit.** All of an agent's *unstaged* claimed dirty files are part of one commit. If any co-claimed file is waiting on another agent, those files are staged and wait.
- **Additional staging allowed.** An agent with pending staged files can stage *new* unstaged claims. Already-staged files (and their commit messages) are preserved untouched. Only if the agent has no new unstaged claims does the command error with exit code 1.
- Unclaimed dirty files are warned about but not staged.

**Behavior:**

1. If all of the agent's claimed files are already staged (no new work): error, exit code 1.
2. Collect the agent's claimed files that are dirty per `git status`.
3. Warn about any unclaimed dirty files (stderr only, not staged).
4. Check if any dirty claimed file is co-claimed where co-claimers haven't staged yet.
5. **If waiting is needed:** run `git add` for all dirty claimed files, mark them as staged in the registry with the commit message, and exit.
   ```json
   {"ok": true, "staged": ["src/auth.ts", "src/config.ts"], "waiting_on": {"src/auth.ts": ["d4e5"]}}
   ```
6. **If no waiting needed:** run `git add`, build the commit message, run `git commit` for exactly these files (anything else that's staged stays staged), clean up registry. Files the co-claimers staged along with the shared ones go into the same commit, unless they still wait for someone else. So do this agent's own staged files that no longer wait for anyone.
   ```json
   {"ok": true, "commit": "3f2a1b", "committed": ["src/auth.ts", "src/config.ts"]}
   ```

For co-claimed commits, messages from all co-claimers are joined with `|`:
```
[abc1] refactor validateToken + update config | [d4e5] add rate limiting
```

If a message has several lines, they're joined with blank lines instead.

Solo commits use the plain message without the agent prefix.

After a successful commit: solo-claimed files are unclaimed for this agent; co-claimed files are unclaimed for *all* co-claimers.

If git commit fails: nothing is cleaned up. Files remain staged in the registry.

**Example scenario:**

```
Agent abc1 claims src/auth.ts (shared with d4e5) and src/config.ts (solo).

abc1 finishes:
  $ claude-collab commit abc1 -m "refactor validateToken + update config"
  -> src/auth.ts co-claimed, d4e5 not staged -> WAITING
  -> stages ALL files (including solo src/config.ts)
  -> "Staged 2 files. Waiting on d4e5 for src/auth.ts."
  -> abc1 is free to keep working on new files.

abc1 claims and edits src/utils.ts while waiting:
  $ claude-collab files claim abc1 src/utils.ts
  $ claude-collab commit abc1 -m "add helper functions"
  -> src/utils.ts is a new unstaged claim -> stages it normally
  -> Already-staged files (src/auth.ts, src/config.ts) are untouched.

d4e5 finishes:
  $ claude-collab commit d4e5 -m "add rate limiting"
  -> src/auth.ts co-claimed, abc1 IS staged -> no waiting needed
  -> re-stages with latest versions on disk
  -> git commit with combined message
  -> unclaims for BOTH agents

abc1 sees the commit message. The previously-staged files are resolved.
```

### `reserve <hash> <resource> [--ttl SECONDS] [--timeout SECONDS] [--renew]`

Reserves a shared resource for exclusive use. Unlike file claims, resources are physically exclusive — two agents cannot run the test suite simultaneously.

Resources must be defined in `resources.json`. Attempting to reserve an undefined resource prints the available resources and exits with code 1.

- `--ttl`: Override the resource's default TTL (in seconds).
- `--timeout`: How long to wait if the resource is busy (default 30 seconds, polls every 500ms).
- `--renew`: Atomically release the resource before re-reserving. Use this instead of `release` + `reserve` to avoid a race condition where another agent grabs the resource between the two calls.

**Behavior:**

- **Unreserved:** reserves it immediately.
- **Already held by this agent:** refreshes the TTL.
- **Already held by this agent, `--renew` set:** atomically releases then re-reserves within a single lock acquisition. This avoids the race condition where another agent grabs the resource between a separate `release` and `reserve`.
- **Held by another agent, TTL expired:** fails at once (`stale_reservation`, exit code 1) and names the holder, who may still be using it. If the holder is no longer registered, takes it over.
- **Held by another agent, TTL valid:** waits (polling), retrying until freed or timeout.
- **Timeout reached:** exit code 2.

**Output:** `{"ok": true, "resource": "test", "ttl": 300}`

With TTL refresh: `{"ok": true, "resource": "test", "ttl": 300, "refreshed": true}`

### `release <hash> <resource>`

Releases a resource held by this agent.

- If held by another agent: error with exit code 1.
- If not reserved: no-op, success.

**Output:** `{"ok": true, "resource": "test"}`

### `reservations`

Lists all defined resources and their reservation status. Expired ones are shown as `expired`, with their holder.

**Output:**
```json
{
  "ok": true,
  "resources": [
    {"name": "test", "description": "Test suite", "status": "available"},
    {"name": "build", "description": "Build / compile", "status": "reserved", "holder": "abc1", "remaining": 245}
  ]
}
```

### `post <AGENT> <message>`

Puts a message for all agents on the board.

### `board [--last N] [--json]`

Shows the latest posts for everybody (default 20), as text or as JSON.

What is on it, besides the messages:

| Kind | From |
|------|------|
| `commit`, `pull`, `merge`, `checkout`, `reset`, `rebase`, ... | New entries in the log of the folder's HEAD (`.git/logs/HEAD`), with the files that differ. The steps of a rebase are one post |
| `push` | New "update by push" entries in the logs of the remotes' branches (`.git/logs/refs/remotes`), so also pushes from another worktree |
| `join`, `leave` | An agent registered or removed |
| `release` | A resource was released: only for agents whose `reserve` failed on it |

The logs are looked at in every hook but `pre-edit` and `session-end`, and after `commit`. An event is put under the agent's name if it's the commit `commit` made, or if the command the hook ran after contains `git` and the verb of the event; otherwise under "someone". What was in the logs when the board was made isn't posted. An agent is shown at most 15 posts at once, each cut at 500 characters.

### `list`

Lists all registered agents with their full info (start time, status, claimed files).

**Output:** `{"ok": true, "agents": { ... }}`

### `cleanup <hash>`

Removes an agent completely:
1. Unclaims all files.
2. Releases all reservations held by this agent.
3. Removes from `registry.json`.
4. Removes the agent's directory.

**Output:** `{"ok": true, "hash": "<hash>"}`

### `config [memory-limit on|off]`

Shows the user's own options and the file they're in, or turns the memory limit on or off, keeping the other settings. The file is `~/.config/claude-collab/config.json` (on Windows in `%APPDATA%`; `CLAUDE_COLLAB_CONFIG` names another). It's the user's, for all projects on the computer, and never in git. A file that can't be read is left alone, and there are no limits.

### `box <NAME> <MB> <TOTAL>`

Moves the shell that runs it into a new systemd scope `NAME.scope` with `MemoryMax` of `MB` and no swap, in `claudecollab.slice`, whose limit is `TOTAL`. Put in front of commands by the hook. If it can't, it says so on stderr and the command runs without a limit; the exit code is always 0.

### `tee <hash>`

Reads stdin line-by-line, writes to both stdout and `.claude/agents/<hash>/output.log`. For use as: `claude 2>&1 | claude-collab tee abc1`.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Success |
| 1 | General error (missing agent, claim conflict, pending commit, unknown resource, wrong holder) |
| 2 | Lock/reservation timeout |
| 3 | Git command failed |

Uncaught exceptions print `{"ok": false, "error": "..."}` and exit with code 1.

## JSON schemas

### Registry (`registry.json`)
```json
{
  "abc12345": {
    "started": "2025-01-15T10:00:00Z",
    "status": "active",
    "claimed": {
      "src/auth.ts": { "staged": false, "commit_msg": null },
      "src/utils.ts": { "staged": true, "commit_msg": "refactor auth" }
    }
  }
}
```

### Resources (`resources.json`)
```json
{
  "test": { "default_ttl": 1800, "description": "Test suite" },
  "build": { "default_ttl": 1800, "description": "Build / compile" }
}
```

### Board (`board.json`)
```json
{
  "next": 8,
  "posts": [
    { "id": 7, "time": "2025-01-15T10:00:00Z", "from": "abc12345", "name": "agent-abc12345",
      "kind": "message", "text": "changing the login", "commit": null, "to": null }
  ],
  "seen": { "abc12345": 7 },
  "marks": { "HEAD": "<old commit> <new commit> <seconds>", "origin/main": "..." },
  "waiting": { "build": ["def67890"] }
}
```
The last 200 posts are kept. `seen`: the last post each agent was shown. `marks`: the last entry of each git log that was looked at. `to`: the agents a post is for, or null for all.

### Reservations (`reservations.json`)
```json
{
  "test": {
    "holder": "abc12345",
    "acquired": "2025-01-15T10:00:00Z",
    "ttl": 300,
    "purpose": null
  }
}
```
