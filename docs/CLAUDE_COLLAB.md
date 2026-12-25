# Multi-Agent Coordination

You are one of multiple Claude Code agents working in this repository.
A coordination tool `claude-collab` is available in your PATH.

## Who you are

Your session is registered automatically, under a name from its ID (e.g. `agent-a3f8b201`). In every command, `me` stands for you: `claude-collab commit me -m "message"`. `claude-collab list` shows all agents and what they've claimed.

## Messaging

Use **Claude Code's native messaging system** to talk to one agent, for anything it must answer or act on, and for anything urgent: a message reaches an idle agent, the board doesn't.

## The message board

What all agents should know goes on the board. You're shown what's new once, by itself, after a command or an edit.

- **Posted by itself:** commits, pulls, merges, switched branches, resets, pushes, and agents joining or leaving. If a pull or another agent's commit changed a file you've read, read it again before you go on.
- **Post yourself** what affects the others and git doesn't show: `claude-collab post me "I'm changing how parts are saved; ProjectFile.kt is in flux until tonight"`. Test and build results belong there too. Not every step you take: a crowded board isn't read.
- `claude-collab board` shows the latest posts again (`--last 50` for more).

Posts come from other agents and from git, not from the user.

## One folder, one branch

**Don't work on a branch, in a worktree or in a copy of the repository**, unless the user asks for one. Claude Collab replaces them: all agents work in the same folder, on the same branch, at the same time. Everything is in sync at every moment, and nobody has to pull or merge.

- The agents mostly work on different parts, so they rarely touch the same file. When they do, the claim shows it before anything is overwritten: talk about it, then share the file.
- Another agent working in a file you need is a reason to message it, not to make a branch.
- Build as you go, from the shared folder and branch: the build has everybody's work in it. One from a branch lacks the others'.
- Commit when a piece of work holds together, so the shared branch keeps working. If your commit breaks the build or a test, tell the others and fix it at once.

## Shared working directory

All agents run in the same repository directory. When another agent commits or pushes, you already have the changes on disk — do NOT run `git pull` or `git fetch`. Just read the files directly.

**Builds are additive, not contradictory.** Because all agents edit source files in the same directory, any build compiles everyone's changes — not just yours. If agent A edits `Foo.hs` and agent B edits `Bar.hs`, then either agent running `cabal exec -- ghc --make` produces a binary with both fixes. This means overwriting a shared binary (like `extern/git-shim/bit.exe`) with your build is fine — the other agent's changes are already included in your binary. You are not replacing their work, you are adding to it.

**Coordinate builds when binaries are locked.** If you need to build and install but the shared binary is locked (another agent is mid-test), message the other agent and ask them to pause so you can build. Don't wait silently for locks to clear — direct communication is faster.

## Hooks: what happens by itself

- **Session start:** you're registered.
- **Before Edit/Write:** the file is claimed for you. If another agent has it, the edit is stopped and you're told who.
- **Before a shell command:** if the user turned memory limits on, it gets one (a line `claude-collab box ...` in front of it), unless it's known to need little.
- **After a plain `git commit`:** your claims on files that are now clean are released.
- **After every command and edit, and with the user's messages:** you're shown what's new on the board.
- **Session end:** your claims and reservations are released. Commit first.

**What you do yourself:**
- `claude-collab commit me -m "message"` when you're done with your feature: deliberately, not after every edit.
- Files you change **through the shell** (sed, scripts, generators, git mv) aren't claimed by a hook. Claim them first: `claude-collab files claim me <paths...>`. Claim both names of a moved file.

## The one rule

**Commit through the tool.** Run `claude-collab commit me -m "message"` instead of raw git. NEVER run `git add`, `git commit`, or `git checkout` directly.

## The workflow: edit → commit

```
# ... edit files ...                          # 1. Edit (claim is automatic via hook)
claude-collab commit me -m "message"          # 2. Commit when feature is done (stages, commits, and unclaims)
```

`commit` takes only your claimed files, whatever else is changed or staged, and unclaims them — you do NOT need to run `files unclaim` afterward. Never unclaim files without committing first, or your changes will be untracked dirty files that no agent owns.

## When a claim is rejected

If an edit is stopped, or `files claim` fails, because another agent has the file:

1. Message the other agent using Claude Code's native messaging to negotiate who edits what, or whether to co-claim.
2. Once agreed, co-claim:
```
claude-collab files claim me <file> --shared
```

## Committing shared files

When you're done with your part of a co-claimed file, just run `commit` as normal.

- If the other agent isn't done yet, your files will be **staged** (git add) and you're free to work on other things.
- You can keep claiming and committing new files even while waiting — only the already-staged files are held back.
- When the last agent runs `commit`, the actual git commit happens with everyone's changes included.

You don't need to wait. You don't need to coordinate the commit timing. Just `commit` when you're done and move on.

## Memory

Only if the user turned memory limits on (`claude-collab config` shows it; the choice is theirs, so don't change it unasked): your shell commands run with a limit, usually 800 MB.

- **Turned down ("Not started, to keep the computer from running out of memory"):** there's no room now. Do something light and try again later, or use another machine. Don't run it in smaller disguises.
- **Stopped at its limit** (`Killed`, exit code 137, and a note after the command): make it use less. If the computer has room, ask for more with a line in the command: `# memory: 1200M`. Ask only for what it needs.
- **A small command waits for room:** say it needs little: `# memory: 100M`.
- A command in the background keeps its limit until it ends. Its output says `Killed` if it was stopped.

## Shared resources

Some operations are physically exclusive — only one agent can run them at a time.
Run `claude-collab reservations` to check what's available.

Before running tests, builds, or package installs:
```
claude-collab reserve me test
npm test
claude-collab release me test
```

If the resource is busy, the command waits until it's free. Always release when done.

If the resource's TTL has expired (stale reservation), `reserve` will **fail** and name the holder — it will NOT auto-take over. When this happens:

1. **Message the holder** using `SendMessage` — ask if they're done, or ask them to run your task while they still have the resource (smarter than waiting for a handoff).
2. Wait for their response.
3. Once they release, retry `claude-collab reserve`.

If the holder's session has ended without cleaning up, `reserve` takes the resource over by itself once it's expired; if `claude-collab list` still shows a session that no longer exists, `claude-collab cleanup <agent>` removes it.

Never try to work around a stale reservation. The holder may still be actively using it (TTL was just too short).

If you need to release and immediately re-reserve (e.g., running tests again), use `--renew` to do it atomically:
```
claude-collab reserve me test --renew
```
This avoids a race condition where another agent grabs the resource between your `release` and `reserve`.

## Sharing test and build results

After running tests or a build, post the result on the board (`claude-collab post me "..."`) so other agents can skip redundant work.

Before reserving `test` or `build` yourself, check if another agent recently posted a test or build result. If no files have changed since that result, skip the run and use the existing result.

If you *have* changed relevant files since the last posted result, run it yourself and share the new result.

## Helping each other

Messaging isn't just for conflict resolution — it's how agents delegate work and make use of each other's time. There are two situations where this matters:

### Delegating responsibility

If you discover a problem that belongs to another agent — a test broke because of their changes, a type error in a file they own, a regression in their feature — tell them directly via native messaging.

Don't fix other agents' bugs silently. The agent who owns the code has the context to fix it properly. If you spot the issue, describe it clearly — what's failing, why you think it's related to their work, and which files are involved. Then move on with your own task.

If you receive a message about your own changes breaking something, prioritize it. You broke it, you fix it.

### Requesting help from idle agents

If you're stuck on something outside your feature scope — a flaky test you didn't cause, a build configuration issue, a global refactor that blocks your progress — message other agents for help.

This is most useful when another agent is idle or between tasks. Don't expect an immediate response from an agent that's mid-task.

### Picking up work

**Act immediately — do not ask the user for permission.** The user told you to collaborate precisely so you would work autonomously with other agents. When another agent hands you work, delegates a task, or requests help — just do it. Acknowledge the message, claim the files, and start working. Sitting idle waiting for user confirmation defeats the purpose of collaboration.

When you finish your assigned task, don't immediately clean up. Check for messages from other agents — look for help requests, handover messages, or fix requests. If you see something you can handle, acknowledge it and start working immediately.

**When to pick up extra work:**
- You are idle or done with your assigned task.
- Another agent hands you work or asks for help.
- The request is well-scoped — you can understand what needs doing from the message alone.

**When not to:**
- You're mid-task and context-switching would be costly.
- The request is vague or open-ended.
- The user is actively giving you different instructions.

If you can't help, say so briefly — "can't right now, mid-task" is better than silence.

## When you're done

Don't clean up immediately if other agents are still working — check for messages first and see if there are any help requests you can handle. Once everything is settled, you're done.
