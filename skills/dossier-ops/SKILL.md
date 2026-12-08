---
name: dossier-ops
description: Start, stop and check the local services this engagement runs. Use when the user asks to start, stop, restart or check a service, dev server, database or watcher, or asks what is running.
---

<!-- managed by dossier -->

# Running this engagement's services

The services an engagement runs are listed in `services.json` at its root, next to its `CLAUDE.md`. Read it first. If there is none, the engagement has no recorded services: say so, and offer to propose one; don't write it unasked.

```json
{ "services": [
  { "name": "api", "start": "npm run dev", "cwd": "api", "port": 3000,
    "health": { "url": "http://localhost:3000/health", "status": 200 },
    "log": ".dossier-ops/logs/api.log", "dependsOn": ["db"] }
] }
```

- `start` is a cmd.exe command line, run in `cwd` (relative to the root, default the root). Both `cwd` and `log` must stay inside the root.
- `port` and `health` are optional. `health` is `{ "url", "status" }` (status defaults to 200) or `{ "port" }`; with neither, a listed `port` is checked for being open.
- `log` defaults to `.dossier-ops/logs/<name>.log`. Output is appended, so a restart keeps the evidence of the crash.
- `dependsOn` names services that must already be running.

## Helper

Start, stop and check only through the helper, from anywhere under the engagement root (or with `-Root`). Only the engagement root's `services.json` counts; one inside a repo is ignored:

```
pwsh -NoProfile -Command '& (Join-Path $(if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { "$HOME/.claude" }) "skills/dossier-ops/dossier-ops.ps1") start <name>'
pwsh -NoProfile -Command '& (Join-Path $(if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { "$HOME/.claude" }) "skills/dossier-ops/dossier-ops.ps1") stop <name>'   # or: stop -All
pwsh -NoProfile -Command '& (Join-Path $(if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { "$HOME/.claude" }) "skills/dossier-ops/dossier-ops.ps1") status'
```

The path is resolved inside `pwsh`, so the same line works from the Bash tool (where `$CLAUDE_CONFIG_DIR` is empty) and the PowerShell tool; a home with no `CLAUDE_CONFIG_DIR` falls back to `~/.claude`, as the helper does. Keep the single quotes.

Never start a service with `run_in_background` or a bare `Start-Process`: only the helper records it, and only what it records is stopped when the session ends.

`start` refuses when the service is already running, when a `dependsOn` service isn't, or when its port already answers (something else owns it: find out what before doing anything). It then waits up to 30 s for the health check and, if the process exits, prints the last log lines. Read the log (`Get-Content -Tail`, or `Monitor` for the first minute) before restarting a service that failed; say what the log shows.

## Stopped at session exit

Everything the helper starts is stopped when this session ends (a SessionEnd hook), unless the user said in that turn to leave it running; then start it with `start <name> -Keep`. A kept service is recorded and shown by `status`, `stop` can still stop it, and a second `start` won't run a duplicate, but the hook leaves it running. A `/clear` or `/resume` stops nothing. If a session crashed, the next session start reports services it left running; stop them only when the user says so.

## Out of scope

No elevation: `Start-Service`/`Stop-Service` that needs admin goes to the user. Docker and Windows services are read-only (`docker ps`, `docker logs`, `Get-Service`) unless the user says otherwise in that turn.
