<p align="center">
  <img src="assets/logo.svg" alt="Dossier: one sealed Claude Code home per client" width="600">
</p>

One Claude Code config home per client engagement, picked by folder. Each client's instructions, memory, skills and MCP servers stay in its own home, and other homes are kept out of an enterprise-seat client's files. Windows, PowerShell 7.

Why it works this way: [DESIGN.md](DESIGN.md).

That separation stops accidents and honest mistakes, not a determined session or another program on the machine. On native Windows, Claude Code's sandbox doesn't run, so shell commands are checked by reading their text. Read [what this does not stop](DESIGN.md#what-this-does-not-stop) before you promise a client anything on the strength of it.

## Daily use

```powershell
cd ~\workspace\clients\<client>\<repo>
cc                      # starts Claude in that client's home, logged in as that client's account
cc -a <key>             # a specific home; refused in an enterprise client's folder unless it's that client
```

For an enterprise-seat client, `cc` refuses to start when the home is logged in to the wrong account, or when an API key, base URL, Bedrock or Vertex is configured, since the work would run under other terms. Fix the cause, or pass `--dossier-override` when you mean it (any other seat only gets a warning). The checks are `Test-DsrLaunchable` in `Dossier.Common.ps1`, which returns the problems and has no override, so the override exists in `cc` alone. `cc` also refuses to cross accounts from inside a Claude session; start those from your own terminal.

Plain `claude` is routed the same way, so typing it out of habit, or in VS Code's terminal, still lands in the right home. Set `DOSSIER_NO_CLAUDE_SHIM=1` before your profile loads to turn that off.

At session start, `dossier-guard` stays silent when the home matches the folder. A CRITICAL message means relaunch with `cc`. During the session, `dossier-shellguard` denies shell commands that would reach a folder the home is kept out of, which deny rules alone don't cover on Windows. It also asks before a delete that reaches outside `workspaceRoot`; deletes inside it run without a prompt. Two kinds of text get a lighter check. The quoted pattern of grep, rg, sed or Select-String is checked only for a denied path it names, unless it runs something (`$(…)`, a backtick, or a sed script that reads, writes or runs). The body of a quoted-marker heredoc that an interpreter reads as its script (`python - <<'EOF'` in the Bash tool) isn't judged for deletes or recursive searches unless it shells out (`os.system`, `subprocess`, perl's `system "…"`, `system qq{…}`, `exec { "rg" } …`, `system { $p } "rg", …` or `system rg => …`, ruby's `spawn(` and the like), but it is still checked for denied paths. Output that script writes to a file a later command runs (`python - <<'EOF' > x.sh && sh x.sh`) isn't followed, though the same script given with `python -c` is still judged. Where the guard can't read a command's quoting or structure for certain, it gives the text the full check.

## Setup

1. Copy `dossier.example.json` to `~/.dossier.json` and fill it in. The `firm` section is your own consultancy: its `key` is what `cc -a <key>` uses for your home. `seat` is `enterprise` when the client gives you a seat in their own Claude org, and `none` when the work runs on your firm's account.
2. Write your personal rules (true in every home) to the file named by `personalRules`.
3. Dry run, then apply:
   ```powershell
   pwsh -NoProfile -File windows\Sync-Dossier.ps1
   pwsh -NoProfile -File windows\Sync-Dossier.ps1 -Apply
   ```
   Run Sync from your own terminal. Inside a Claude session it writes nothing into an enterprise client's home or root: it lists those steps as skipped and exits 2. The firm home also gets `/dossier-sync`, which runs `Sync-Dossier -Apply -Scope firm` from a session so you don't retype it; an enterprise-seat home (such as a client's own Claude org) is never synced from a session and still needs this command from your own terminal.
4. Load `cc`: add `. <repo>\windows\Dossier.ps1` to `$PROFILE` (it also defines `dossier-console`, which starts the installed Dossier Console and refuses inside a Claude session), and `source <repo>/dossier.bash` to `~/.bashrc` for Git Bash.
5. Log in to each client home: `cc -a <key>`, then `/login` as the account the registry expects.
6. Check: `pwsh -NoProfile -File windows\Test-Dossier.ps1` should print `No FAIL.`

`Sync-Dossier`, `Test-Dossier` and `Import-Dossier` take `-Scope`: `all` (the default), `firm` (every entry that isn't an enterprise seat, plus the hub), or one entry's key. A run reads and writes nothing outside its scope, so `-Scope firm` never touches an enterprise client's home or root. Only `all` and `firm` runs rewrite the hub's engagement table. `Import-Dossier` takes an enterprise client only as `-Scope <key>`, from your own terminal.

An enterprise home with a `dossier-gui\trusted.json` is pinned: `Sync-Dossier` (all, or `-Scope <key>`) and `Import-Dossier` skip it with exit 2 unless run from that home's `dossier-gui\bin`, so a run from the repo never repoints its hooks. A run from the pinned copy refuses unless `-Scope` is its own key, and `bin` must be a real folder (a link there is refused, and the doctor fails it). Import exits 2 when its Sync skipped a pinned home. The `all` doctor skips such a home with one line (and fails it when `dossier-gui` or `bin` is a link). A pinned run installs agents, personal rules and shared skills (as copies, not links) from `dossier-gui\accepted\` instead of the roster and `~/.claude`, and refuses (exit 1, nothing written) when one is missing there or when the registry, the product listing or a product repo's HEAD no longer matches `trusted.json`. Sync also keeps Edit-only denies on its `dossier-gui\bin`, `trusted.json`, `accepted-registry.json` and `accepted\`.

Sync gives every home an `agents` folder, with or without agents to install; a firm-account home with agents links it to the firm home's. A firm-account home gets the registry's `sharedSkills` as links to `~/.claude\skills`. An enterprise home always gets copies (from `~/.claude\skills` until it is pinned, from `accepted\` after), each marked with `.dossier-copy` holding the folder's own name. In an enterprise home Sync replaces any link at a shared skill's name with a copy, not only one it made, and leaves the link's target untouched. Sync replaces or removes a copy only when the marker names that folder, and skips any other folder with a warning. A copy changed on disk between the plan and the apply is refused (exit 1) instead of applied. The doctor warns when a shared skill is still a link in an enterprise home, or when a home with no `trusted.json` that is not an enterprise seat holds a marked copy.

A terminal with `CLAUDE_CONFIG_DIR` (or another Claude session variable, such as `CLAUDE_CODE_SESSION_ID`) set counts as inside Claude, so Sync skips enterprise steps there and `cc` refuses some launches. Clear the variable, or open a fresh terminal. `CLAUDE_CODE_OAUTH_TOKEN` doesn't count. An editor's built-in terminal with the Claude Code extension may carry one of these variables too, so it counts as inside Claude; run `cc` for enterprise homes, and enterprise Sync and Import, from a plain terminal.

`Sync-Dossier` and `Import-Dossier` take `-Json`, which prints the plan as the only stdout, as `{scope, planHash, steps: [{entry, action, path}], outOfScope, skipped}`, with the usual text on stderr and the same exit codes. Import's steps include a `clone` for each repo to clone. `-Apply -PlanHash <hash>` plans once, refuses and writes nothing if the plan no longer hashes to the `planHash` you previewed, and otherwise applies that same plan, with no second read in between. The hash covers each step's path and a digest of what it writes, so a changed agent file, deny rule or personal rules file changes it, as does a new entry or repo. A home that doesn't exist yet is planned as an empty one, so one preview and one apply set it up. `Test-Dossier -Json` prints `{scope, findings: [{level, entry, message}]}`; the doctor writes nothing, so `-PlanHash` doesn't apply to it.

Fill in each client's rules in `~/workspace/clients/<client>/CLAUDE.md`, which Sync creates as a stub.

## Changing things

| To | Do |
|---|---|
| Add a client | Add it to the registry, run `Sync-Dossier -Apply`, then `cc -a <key>` and `/login` |
| Add a product | Add it under `products` with its `repos`, then `Import-Dossier -Key <key> -Apply`, then `cc -a <key>` and `/login` as the firm. List the paths clients may read in `clientRead`, and the product in each such client's `basedOn`; an enterprise-seat client also needs the product's `enterpriseRead: true`. |
| Bring your own agents | Put one Claude Code agent file per agent in a folder (your own git repo), give each `memory: user`, and add `"agents": { "source": "<folder>", "roles": { "lead": "<name>", "builder": "<name>", "reviewer": "<name>", "researcher": "<name>", "writer": "<name>", "designer": "<name>", "ops": "<name>", "hr": "<name>" } }` to the registry. Fill only the roles you want. `Sync-Dossier -Apply` installs them, each with its role's contract from `roles/`, in your firm home, links every other home on your firm's account to them, and gives each outside enterprise seat its own copies. |
| Change an agent | Edit it in your roster (or ask your `hr` agent to), commit, then `Sync-Dossier -Apply`. |
| Fork a product repo for a client | The product repo must be inside the product's `clientRead`. Clone or fork it into the client root, add it to the client's `repos` with `"from": { "product": "<key>", "repo": "<dir>" }`, then `Sync-Dossier -Apply`. Client sessions then get a note on how far the fork is behind, and the `dossier-product` skill for bringing changes forward. |
| Pull new folders into a product clients read | Rerun `Sync-Dossier -Apply`: the rules that hide everything outside `clientRead` are listed from disk, and the doctor fails until they're current. |
| Clone a client's or product's repos | List them in the entry's `repos`, then `Import-Dossier -Key <key> -Apply` (dry run without `-Apply`). For an enterprise-seat client, run it from your own terminal. |
| Change personal rules | Edit the `personalRules` file, then run `Sync-Dossier -Apply`. Never edit a home's `CLAUDE.md` directly. |
| Share allow rules across homes | Add `"permissions": { "allow": [...] }` to the registry, then `Sync-Dossier -Apply`. Every home gets them, except an entry with `"sharedPermissions": false`. A rule a home already had stays its own; Sync removes only rules it added. Shared ask rules are retired, since the shell guard decides deletes: the registry rejects `ask`, and Sync removes the ask rules it added before. |
| Give one home its own rules | Add `"permissions": { "allow": [], "ask": [], "deny": [] }` to that entry, then `Sync-Dossier -Apply`. They go to that home only; Sync removes only what it added, and computed denies always win. |
| Let agents edit the registry | Every home gets an Edit deny on `~/.dossier.json`, and every home but the firm's one on the roster folder. Set `"agentsEditRegistry": true` to drop the registry deny in firm-account homes (an enterprise home always keeps it), then `Sync-Dossier -Apply`. |
| Close or pause an entry | Set `"status": "paused"` or `"closed"` (default `active`; anything else is a registry error). Its deny rules stay. |
| See usage limits | Nothing to do: `Sync-Dossier -Apply` gives every home a status line showing 5h, 7d and context %, writes the same figures to `<home>\dossier-gui\limits.json`, and sets subagents' prompt cache to one hour. A home with its own `statusLine` keeps it. The doctor WARNs when a home has no status line or no `subagentPromptCacheTtl`, or Dossier's is out of date. See DESIGN.md, "Usage limits". |
| Give an engagement services to run | Put a `services.json` at its root (`{ "services": [ { "name", "start", "cwd", "port", "health", "log", "dependsOn" } ] }`; paths relative to the root, inside it). Any home whose agents include `ops` gets the `dossier-ops` skill and a `SessionEnd` hook from `Sync-Dossier -Apply`; services the ops agent starts are stopped when the session ends, and a crashed session's leftovers are reported at the next start. The doctor checks the file and the hook. See DESIGN.md, "Ops". |
| Turn the console's hooks on or off for a home | Nothing for on: once the console installer has written `<home>\dossier-gui\bin\dossier-gui-hook.ps1`, `Sync-Dossier -Apply` wires four async hooks (`SessionStart`, `SubagentStart`, `SubagentStop`, `Notification`) in every home where `gui` is enabled (the default). For off, set `"gui": false` on the entry (or `gui.enabled: false` globally) and Sync again; Sync also removes them if the script goes. Other hooks are never touched, and the doctor FAILs GUI hooks that have no script or sit in a disabled home. |
| Sync from inside a session | Type `/dossier-sync` in the firm home. It runs `Sync-Dossier -Scope firm -Apply` and shows the output; no preview step, and enterprise-seat homes are left for `Sync-Dossier -Apply` from your own terminal. Sync also wires the shell guard on `PreSkillShellCommand`, so a skill's injected commands are checked like any shell command. |
| Add an MCP server for one client | Inside that client's session: `claude mcp add --scope user ...` |
| Move existing repos into a client root | Close every session, IDE and terminal using them, then move with `[IO.Directory]::Move` from your own terminal. See DESIGN.md, "Lessons". |

## Tests

```powershell
pwsh -NoProfile -File windows\tests\Test-Kit.ps1
```

They run against a throwaway `USERPROFILE` and a stub `claude`, never your real homes.

To run only the area you changed, `-ListSections` prints the section names and `-Section <name>[,<name>]` runs the sections whose name starts with the text given. The first three sections (registry validation, sync dry run, sync apply) always run first, and a few sections pull in the earlier section they build on. Sections that need the whole kit's earlier state are refused with a message. The full kit stays the check before hand-off. The kit refuses to start if a `$sectionNeeds` name matches no section or more than one. Three shell-guard case loops (the guard, delete and text cases) run 8 at a time, the rest of the kit one by one; `-Serial` runs those three loops one by one for debugging.

The throwaway folder goes under `%TEMP%`. To put it somewhere else, for example inside your workspace so the kit's own cleanup deletes only there, pass `-ScratchRoot <folder>`. The kit makes a `dossier-test-<id>` folder under it and removes that folder when it finishes.
