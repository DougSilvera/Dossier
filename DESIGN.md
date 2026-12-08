# Dossier

Status: in use since 2026-11. 1614 tests in `windows/tests/Test-Kit.ps1`.

## Problem

Consultants run Claude Code for their own firm and for several clients on one machine. Some clients give you a seat in their own Claude Enterprise or Team org; others don't, and that work runs under the firm's account. We need:

- a firm **hub** that knows every client engagement exists,
- per-client config, memory, skills and MCP servers that never leak into the firm or another client,
- automatic selection of the right account and config by folder,
- a data boundary that follows the client's seat.

## Model

A **home** is a Claude Code config directory (`CLAUDE_CONFIG_DIR`). It holds the login, user settings, the user `CLAUDE.md`, skills, agents, user-scope MCP servers, auto-memory and transcripts. A home is not an account: several homes can be logged in to the same account.

Every client gets its own home, whatever account it bills. Isolation comes from the home; the account only decides billing and whose data terms apply.

| Home | Logged in as | Used for |
|---|---|---|
| `~/.claude` | The firm | Hub, firm-internal work, sandbox |
| `~/.claude-homes/<client>` (seat: enterprise) | The client's org seat | That client only |
| `~/.claude-homes/<client>` (seat: none) | The firm | That client only |
| `~/.claude-homes/<product>` | The firm | One firm product |

`~/.claude` is the firm home because Claude Code keeps the default home's state file at `~/.claude.json`, outside the directory, and the launcher can't treat it as just another home.

## Products

A product is firm-owned work that client work is built on: a reusable codebase, a methods library, or both in one repo. It is its own engagement, with its own home, memory, skills and MCP servers, and its defaults are the opposite of a client's. The hub sees all of it, clients see only what the product lists, and content flows one way, toward clients.

- **Registry:** a `products` list beside `clients`, each with `key`, `name`, `root`, optional `home` (default `~/.claude-homes/<key>`), `expectEmail`/`expectOrg` (default: the firm's), `repos`, `clientRead`, `enterpriseRead` (default false) and `status` (`active`, `paused` or `closed`). A client lists the products it is built on in `basedOn`.
- **Folder:** `~/workspace/products/<key>/`, a sibling of the hub and `clients/`. Inside the hub, the hub's `CLAUDE.md` would load into every product session, and client homes deny the hub.
- **Hub access:** the firm home reads and edits every product root, and reads each product home's memory and transcripts (`<home>/projects`, through `additionalDirectories`). It may not edit a product home, or read its login.
- **Product home:** denied every client's root and home (no-seat clients included), the hub and the firm home. Client lessons reach a product only when the user carries them there.
- **Client access:** a client reads a product's `clientRead` paths (relative to the product root) only when it lists the product in `basedOn`, and an enterprise-seat client only when the product also sets `enterpriseRead: true`, because its sessions run under the client's org terms. An empty `clientRead` means clients read nothing. No client ever edits a product or reads its home.
- **How `clientRead` is enforced:** Claude Code's deny rules always beat allow rules, and the `!` exception syntax isn't documented for absolute paths, so a client can't be denied the root and allowed a subfolder. Sync instead lists the product from disk and denies `Read` on everything outside `clientRead`: at each level from the root down to each `clientRead` path, every sibling folder and file, including `.git`, `.claude` and the root `CLAUDE.md`. A `clientRead` path or registered repo that doesn't exist yet is denied at its first missing folder. `Edit` is denied on the whole root. The `clientRead` paths go in the client's `additionalDirectories`.
- **Drift:** anything added at a listed level after Sync (a folder from a `git pull`, say) is readable by based-on clients until the next Sync. The doctor recomputes the rules from disk and fails with "product changed on disk since the last Sync", so rerun Sync after pulling a product that clients read.
- **Instructions:** the product root's `CLAUDE.md` (Sync writes a stub) holds working notes about the product; each repo's own `CLAUDE.md` holds its conventions. A based-on client's stub lists the product and the paths it may read.
- **Promoting from clients:** manual. The hub, product and client `CLAUDE.md` stubs say to report a client pattern worth promoting as a candidate to the user, and to move nothing from a client toward a product unless the user says so in that turn. Client and product homes are kept apart by deny rules. The firm home can read no-seat clients and edit products, so there it's an instruction only.

### Client repos built on a product

A client repo starts from scratch, or as a clone or fork of a product code repo. A fork carries that repo's whole history, so the product repo must sit entirely inside `clientRead`; the doctor fails a fork of a repo that doesn't.

- **Registry:** a client repo that forks a product repo says so with `"from": { "product": "<key>", "repo": "<product repo dir>" }`. The product must be in the client's `basedOn`, and the repo one of the product's `repos`. Nothing about the product goes into the client's own repo.
- **Base, detected:** Sync takes the newest product commit in the client repo's history (not merely its object store, which a fetch fills without merging) as the fork's base, a bare commit hash. Bringing product changes forward moves it with no registry edit. A squashed import shares no commit; the doctor warns instead of guessing.
- **Status file:** Sync writes `<client home>/dossier.products.json`: per product, the readable paths, the heads of fully readable product repos, and per fork its base, the number of product commits since and the names of files changed since. Never commit messages, which can name prospects. Sync reads both sides' git data as a script outside the client's deny rules, and only these results cross. For an enterprise seat it does this only outside a Claude session.
- **Session note:** the guard gives a based-on client session a model-only note from the status file: its products, readable paths, and how far each fork is behind as of the last Sync.
- **Client `CLAUDE.md`:** Sync keeps a Products section between `<!-- BEGIN GENERATED: Sync-Dossier products -->` and `<!-- END GENERATED: Sync-Dossier products -->`. New client stubs have the markers; an existing file gets a note on how to add them.
- **Skill:** Sync copies `skills/dossier-product` into based-on client homes, and removes it when `basedOn` empties. It covers reading the status file, comparing with the product, and bringing product changes forward (`git fetch <product repo path>`, a merge left uncommitted for the user), and never writing toward the product.
- **Hub table:** "Based on by" lists each client's forks. For a no-seat client it shows the base and distance; for an enterprise client only which product repo, since the hub keeps enterprise clients to metadata.

`Import-Dossier -Key <key> -Apply` brings a client or product onto the machine: Sync, clone each listed repo that isn't there yet, then the doctor. It refuses an enterprise-seat client from inside a Claude session.

## Agents

Dossier defines a small team of **roles**. Each person brings their own **agents** to fill them: their names, voices and working habits live in that person's own roster, not in Dossier.

| Role | Job |
|---|---|
| `lead` | The home's main session: takes requests, briefs teammates, checks what they return. |
| `builder` | Changes code in small tested steps and stops at a reviewable diff. |
| `reviewer` | Reviews for correctness; never reviews its own work. |
| `researcher` | Finds out what's true, with sources. |
| `writer` | Writes and edits documentation; every claim checked against the code. |
| `designer` | Designs how things look, move and read, from tokens and sources; stops at the asset. |
| `ops` | Runs and watches local services. |
| `hr` | Creates and changes the agents themselves, in the roster only. |

- **Roster:** a folder of Claude Code agent files, one per agent, ideally the person's own git repo. The registry's `agents` section names it and maps roles to agents: `"agents": { "source": "~/.dossier/agents", "roles": { "lead": "<name>", "builder": "<name>", ... } }`. An agent's file name and its frontmatter `name` must match the mapping.
- **Role contracts:** Dossier ships one per role in `roles/`, plus `roles/_common.md` for every role (the three memory layers, boundaries, no commits or comments without the user's word). Sync installs each agent into a home as the roster's file followed by its role's contract and the common rules, after a marker. Agents load the session's `CLAUDE.md` files too, so personal and engagement rules apply to them.
- **One team per account:** Sync installs every agent the roster fills into the firm home. Every other home on the firm's own account (products, no-seat clients) links its `agents` folder to the firm home's: one definition of each agent, no copies, and an edit there is live everywhere at once. Only an outside enterprise seat gets its own copies, Sync-maintained: all roles but `lead` and `hr` by default, or the entry's `agentRoles`. Sync removes an agent file it no longer installs only when it carries the marker and its `name:` is the file's own name, so a copy made under another name is left alone. Every home has an `agents` folder: Sync creates it first, in every scope, and with no agents in the registry a linked home's link becomes an empty real folder. Sync replaces a linked home's old Dossier copies (marked, `name:` the file's own name) with the link, and leaves a home with any other file or folder in `agents`, a marked copy under another file name included, unlinked, with a warning. The doctor accepts this one link into the firm home and flags a home that should have it.
- **`hr`:** accepted in `agentRoles` only on the firm, since it edits the roster and a client home must never write to it. Linked homes can still see its definition, so its contract tells it to stop when its memory folder shows it isn't in the user's own home.
- **Lead:** Sync sets the home's `agent` setting to the lead, so the main session runs as it. A custom agent's prompt likely replaces Claude Code's default system prompt, so the lead is opt-in outside the firm home (`agentRoles` with `lead`). Sync removes only an `agent` value it set.
- **`agentNames`:** an enterprise seat can fill a role with its own agent from the roster, such as a different lead, with `"agentNames": { "lead": "<name>" }`; the firm and every other home keep the roster's. Only an enterprise seat accepts it, since other homes link to the firm's agents. A name can't be the roster's agent for another role, one name can't fill two roles, and `hr` can't be renamed. `agentRoles` still decides which roles the home gets, so a renamed lead needs `lead` there too.
- **Memory follows the home** (checked on Windows with Claude Code 2.1.328: an agent with `memory: user` in a home set by `CLAUDE_CONFIG_DIR` writes to `<home>/agent-memory/<name>/`). Linked homes share definitions, not memory, so what an agent learns for one client stays in that client's home. The doctor warns about an agent without `memory: user`.
- **Dispatch follows `cc`:** the lead hands work to teammates inside its own home, and to a no-seat client's home with `cc -a <key> --at-root -p`, where the same agents use that home's memory. An enterprise client's team is started by the user in that client's home; nothing dispatches into it.
- **Memory layers:** an agent writes its own memory freely; it proposes engagement conventions (that root's `CLAUDE.md`) and personal rules, and waits for the user's OK.

### Sync from a session: the dossier-sync skill

`skills/dossier-sync/SKILL.md`, invoked as `/dossier-sync`, runs `Sync-Dossier.ps1 -Scope firm -Apply` from a session so the command doesn't have to be typed again. Sync installs it into the firm home only (user-level, `SKILL.md` carrying the managed marker) and removes a managed copy from any other home. Client and product homes deny the hub root, where the checkout lives, so the guard would block the skill's own command there. Sync fills in its own path, always double-quoted, from the checkout it runs from, so the repo holds no user path. The file sets `disable-model-invocation: true` (Claude can't call it; only a typed `/dossier-sync` runs it), has no `$ARGUMENTS` or other placeholder (arguments are spliced raw into `!` command text, so none are accepted), and lists the exact command, and nothing else, in `allowed-tools`, so it runs at load without a prompt and without the auto-mode classifier. A non-zero exit aborts the skill; `-Scope firm` leaves enterprise entries out of scope instead of skipping them, so a normal run exits 0 inside a session. Its injected command is checked by the shell guard on `PreSkillShellCommand`.

An enterprise-seat home is never written from a session, by design (see the data rule), so `/dossier-sync` doesn't touch it. Run `Sync-Dossier -Apply` (or `-Scope <key>`) from your own terminal for those, as before. There is no preview command: the injected command runs before anyone can read a plan, so look at a plan with `Sync-Dossier` (dry run) from a terminal.

### Ops: services.json, the dossier-ops skill, session-end cleanup

- **`services.json`** sits at an engagement's root next to its `CLAUDE.md` (the hub's root for the firm). Optional: absent means no recorded services. `{ "services": [ { name, start, cwd, port, health, log, dependsOn } ] }`: `start` is a cmd.exe command line; `cwd` and `log` are relative to the root and must stay inside it (`log` defaults to `.dossier-ops/logs/<name>.log`, appended to so a restart keeps the evidence); `health` is `{ url, status }` or `{ port }`; `dependsOn` names other services. The doctor only reads it: FAIL on JSON that doesn't parse, no `services` list, a service with no name, or a `cwd` or `log` outside the root; WARN on unknown keys, a service with no `start`, a `dependsOn` naming a service not in the list, or a `services.json` at the root of one of the entry's `repos` (the helper ignores it).
- **The `dossier-ops` skill** (`skills/dossier-ops/`: `SKILL.md` and the helper `dossier-ops.ps1` with `start`, `stop`, `status`) is installed by Sync into every home whose agents include the `ops` role, enterprise copies included, and removed again when the role goes (only when `SKILL.md` carries the managed marker). It is not in the registry's `sharedSkills`. The helper starts a service detached through `cmd /c`, appends the output of the whole command line to the log, refuses on a missing dependency or a port already answering, waits up to 30 s for the health check, and records pid, process start time, session id (`CLAUDE_CODE_SESSION_ID`) and the owning Claude pid and its start time in `<home>\dossier-ops\running.json`. The ledger lives in the home because the home is what a session and its hooks share, it is outside every repo, and each home has its own. Writes wait up to 10 s for the ledger lock (an abandoned lock counts as held); a start that can't be recorded is stopped, so nothing runs untracked. The helper reads only the engagement root's `services.json`, found as the registered root holding the current folder (or `-Root`); one inside a repo is ignored. `start -Keep`, for when the user says to leave a service running, records the entry with `keep: true`: `status` shows it, `stop` can stop it, a second `start` refuses, and the SessionEnd hook skips it.
- **Session-exit cleanup.** Sync wires `windows/dossier-opsend.ps1` as a `SessionEnd` hook (no matcher, 10 s timeout) in those homes. It stops only ledger entries that belong to the ending session, by session id or by the recorded Claude process (pid and start time; only the nearest Claude process above the hook counts, so a `claude -p` run from another session's shell stops nothing of its parent's, and `/clear` gives a new session id), and only when the service's own pid and start time both still match (a reused pid is left alone); it kills the process tree and drops those entries. Kept entries and other sessions' entries stay. A `/clear` or `/resume` (`reason: clear` or `resume`) stops nothing. The ledger is replaced by writing a temp file and swapping it in; a missing or corrupt ledger is a no-op for the hook, and the helper never overwrites a corrupt one: it keeps `running.json.bad` and fails. `SessionEnd` doesn't fire when a session crashes, so the same script on `SessionStart` (`startup|resume`) reports services still running from another session whose Claude process is gone; it never stops anything. The doctor FAILs a home with the skill but no `SessionEnd` hook, and WARNs when the `SessionStart` report hook or the skill is missing in a home with an ops agent.

## Data rule

| Client seat | Hub may | Hub may not |
|---|---|---|
| `enterprise` | Read the registry entry (name, path, contacts, status) | Read the client's files, memory or transcripts; run client MCP servers |
| `none` | Also read the client's code (`additionalDirectories`) | Load the client's `CLAUDE.md` or MCP config into hub sessions |

Enforcement, strongest first:

1. **`cc` refuses** to open an enterprise client's folder, or an `--add-dir` into it, in any home but that client's. It decides ownership on the physical path, so a junction, symlink, `subst` drive, `\\?\` path or local admin share into a client root counts as that root.
2. **`cc` refuses to cross accounts from inside a session.** A Claude session can't start an enterprise client's home, and an enterprise client's session can't start any other home, because the started session's output flows back to the caller. No-seat clients can still be handed work from the hub with `cc -a <client> --at-root -p "..."`.
3. **`cc` refuses an enterprise home on the wrong terms:** logged in to an account other than `expectEmail`/`expectOrg`, or with `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_BASE_URL`, `CLAUDE_CODE_USE_BEDROCK` or `CLAUDE_CODE_USE_VERTEX` set in the shell or the home's settings. `--dossier-override` starts it anyway, deliberately. The checks are one function, `Test-DsrLaunchable` (`Dossier.Common.ps1`), which returns the problems as strings and takes no override, so a pane can share it; `cc` alone decides that an enterprise seat refuses (unless overridden) and any other seat warns. A home that isn't logged in yet starts, so you can `/login`.
4. **The `dossier-guard` SessionStart hook** flags any session whose home doesn't own its folder, even when the login is the same. It covers launches that bypass `cc`.
5. **Deny rules.** Each home's user `settings.json` gets `Read`/`Edit` deny rules for everything it must not see. The firm home denies every enterprise root and every client home. A client or product home denies every other client's and product's root and home, the hub, `~/.claude` and `~/.claude.json`, except a based-on client's `clientRead` paths (see Products). Rules live at user scope, so they apply in every session of that home wherever it starts.
6. **The `dossier-shellguard` PreToolUse hook** holds Bash and PowerShell commands to the same deny rules, read from the home's `settings.json`. Without it, deny rules cover only the file tools and the few Bash commands Claude Code recognizes (`cat`, `head`, `tail`, `sed`, `tee`). It denies a command that names a denied path (absolute, relative to the session folder, Git Bash or WSL form, through `~`, `$HOME`, `$env:USERPROFILE` or `%USERPROFILE%`), has a wildcard that can reach one (quotes are dropped first, so `"clients"/*` counts as `clients/*`), or searches recursively from a folder that holds one (`rg` in `~/workspace`). A delete that passes those checks (`rm`, `rmdir`, `del`, `erase`, `rd`, `ri`, `Remove-Item`, `unlink`, `shred`, `.Delete(`, `find -delete`, `git rm`, `git clean`, including through `cmd /c` or `bash -c`) runs without a prompt when every path it names is inside `workspaceRoot`, which Sync passes to the hook. One that names a path outside it, a variable or command output, or no path at all (`xargs rm`, a pipe into `Remove-Item`) gets `ask`, which prompts even though `Bash` and `PowerShell` are allowed. It costs about half a second per shell command. The same script is also wired on `PreSkillShellCommand` (matcher `Bash|PowerShell`, `onFailure: "block"`), which Claude Code runs before a skill's injected `!` command; `PreToolUse` never sees those. That hook can only block, so the guard answers under its own event name (`hookEventName`, from the input) and a question it would ask on `PreToolUse` becomes a deny there. The doctor FAILs a home with no such hook, or one whose matcher skips Bash or PowerShell.

### What this does not stop

- **Shell reads the shell guard can't see.** It reads the command text, so a path built at run time, a script that opens files on its own (`os.walk('.')` from a parent folder), or a link into a denied folder gets past it. It's a tripwire for honest mistakes. OS-level enforcement is Claude Code's sandbox, which applies `Read` deny rules to every shell command, but the sandbox runs only on macOS, Linux and WSL2. On native Windows `sandbox.enabled` is ignored and commands run unsandboxed, and `sandbox.failIfUnavailable` would stop Claude Code from starting at all, so Sync sets neither.
- **A determined session.** The session checks in 2, and Sync's and Import's refusals for enterprise entries, rely on `Test-DsrInsideClaude`: any variable a session hands its children set (`CLAUDECODE`, `CLAUDE_CONFIG_DIR` and the other `CLAUDE_CODE_*` ones in `$DsrSessionVars`, but not `CLAUDE_CODE_OAUTH_TOKEN`, which people set themselves for long-lived logins), or a Claude Code process (`claude.exe`, or a `@anthropic-ai\claude-code` or `claude-agent-sdk-` path) up the parent chain. A process started outside the session on its behalf (through Explorer or Task Scheduler) carries none of those variables and has no Claude parent, and a session that clears every counted variable and breaks the parent chain gets past them. A `CLAUDE_CONFIG_DIR` (or another counted variable) you set in your own terminal also counts as inside a session; `DOSSIER_NO_ANCESTOR_WALK=1` skips the parent walk (the test kit sets it). They stop accidents and honest mistakes, not an adversary on the machine.
- **Clients' lessons reaching a product through the firm home.** The hub may edit products and may read no-seat clients' code, so nothing but its instructions stops it copying one into the other. It must report candidates and wait for the user's word.
- **Product folders added since the last Sync.** See "Drift" under Products. The doctor catches them; nothing blocks them in between.
- **Writes the shell guard can't recognize.** For a product path a client may read, the shell guard blocks commands that look like writes (common write cmdlets and commands, `>` redirects, `sed -i`, git commands that change files or history) and name it or run from inside it. Anything else that writes gets past it.
- **Shell guard false positives on prose.** It reads the whole command text, so text that merely contains a word like `find` or `tree` can trip the recursive-search check, as can prose with `**bold**` or a regex like `\*\*S5` (read as a wildcard from a folder that holds a denied one). Quoted search patterns and the body of a quoted-marker heredoc that an interpreter runs (`python - <<'EOF'`) are exempt. A command that defines a function or alias, opens a `case`, or copies or redirects a shell over an interpreter's name (quoted, backslash-escaped or not) before the heredoc keeps the body in, so it is judged as shell; other ways to redefine `python` (a hash entry, `eval`, a sourced file, or `PATH`) aren't tracked, a known gap; a copy made with `tee` or `dd of=` counts like one made with `cp`. In Bash a brace list or a range of letters or whole numbers (`{a,b}`, `{r..s}`, `{1..3}`) is expanded, with any quoted part beside it kept, before the command is read, so a folder it builds or names is checked; a quoted list, a list in PowerShell and one that makes more than 200 words are not expanded (the word count is no limit on time: several hundred words of nested lists can take a minute or more to check, and the shell guard sets no timeout of its own). A `cd` into a folder is not followed, so `cd ../clients && cat acme/a` passes with or without braces. Which word of a `grep` or `rg` is the folder it searches is read from the options the guard knows; an option it doesn't know takes the next word as its value, a redirect target is not searched, and `$pwd`, `~+`, a splat, command output or a brace list next to a folder leaves the folder unknown, so the command counts as searching from the session's folder; each word in a brace list is also checked as a folder. `tar`, `du`, `tree` and the other recursive commands still read an unknown option's value as a folder. `-Depth`, a splatted `@name`, `-d recurse`, a quoted `"-r"` and a quoted letter in a cluster (`-l"R"`) count as recursive, and so does a quoted command after a shell's `-c` (`sh -c "rg x"`). A recursive flag glued to a word holding `$`, braces, brackets, parentheses, a comma or a quote is read as a flag; one glued to a plain name (`Sync-Dossier.ps1`) is not. A `cat` heredoc, an unquoted marker, a heredoc to any other command, and text in the command line itself are not exempt; write long text with the file tools. Text a script writes into a `.sh` or other file that a later command runs isn't followed.
- **Monitor commands and WebSocket watches.** Claude Code 2.1.314 and later runs a `Bash`-matcher hook on shell commands started with the Monitor tool and sends it ordinary Bash input (`tool_name` `Bash`, `tool_input.command`), so the shell guard checks them like any Bash command; the existing `Bash|PowerShell` matcher needs no change. Older versions skip the hook for Monitor, and the doctor WARNs when the installed `claude` is older than 2.1.314. A WebSocket watch has no shell command, so the shell guard's Bash-matcher hook doesn't run for it; only permission rules govern it.
- **Deny rules through links.** `cc` and the guard resolve links; whether Claude Code's own deny-rule matching does is untested. Open client work by its real path.

## Usage limits

Sync writes two more settings into each home's `settings.json` (an enterprise home only from your own terminal, like everything else):

- **`statusLine`**: `{ "type": "command", "command": "pwsh -NoProfile -File \"<repo>/windows/dossier-statusline.ps1\"", "refreshInterval": 30 }`. `refreshInterval` re-runs it every 30 seconds, so it stays current while the lead waits on background agents and no events fire. A `statusLine` whose command isn't `dossier-statusline.ps1` is the user's: Sync leaves it and prints a note, and that home gets no `limits.json`.
- **`subagentPromptCacheTtl: "1h"`**: subagents, workflows and other requests outside the main conversation keep their prompt cache for an hour instead of five minutes (Claude Code 2.1.242 or later). Tracked in `dossier.managed.json`; a value the home set itself stays.

The doctor checks both for every home in scope: WARN when `statusLine` is missing or is Dossier's in an old form (not `type: command`, or `refreshInterval` not 30), and when `subagentPromptCacheTtl` is missing or is a value Sync tracked that no longer reads `1h`. A `statusLine`, or a TTL, that is the home's own is reported `ok`, not WARN, since Sync leaves it alone.

The status line script prints `5h 23% | 7d 41% | ctx 8%` (`--` for a figure Claude Code didn't send) and writes `<home>\dossier-gui\limits.json`, through a temp file (`limits.tmp`, one fixed name, so a run killed mid-write leaves a file the next run overwrites) and a rename, taking the home from the session's `CLAUDE_CONFIG_DIR` (unset means `~/.claude`), never from its input:

```json
{
  "updated_at": "2026-11-30T15:04:05Z",
  "session_id": "...",
  "five_hour": { "used_percentage": 23.5, "resets_at": 1738425600 },
  "seven_day": { "used_percentage": 41.2, "resets_at": 1738857600 },
  "context_window": { "used_percentage": 8, "remaining_percentage": 92, "context_window_size": 200000 },
  "cost": { "total_cost_usd": 0.01234 }
}
```

`resets_at` is Unix epoch seconds. Claude Code sends `rate_limits` only to claude.ai subscribers, only after the session's first response, and drops a window once it resets; any figure it didn't send is `null`. Every session in a home writes the same file, so the limits are the account's latest and the context and cost are those of whichever session wrote last (`session_id`). The lead reads it before dispatching work, and later the console will. Other homes' deny rules already cover it, since they deny the whole home.

## Folder layout

```
~/workspace/
  hub/                    hub root; CLAUDE.md = engagement registry (generated section)
    dossier/              this repo
  clients/
    <client>/             client root; CLAUDE.md = client-wide rules, never committed to client repos
      <repo>/ ...
  products/
    <product>/            product root; its own home; CLAUDE.md = working notes, not committed
      <repo>/
  sandbox/                personal experiments; firm home
```

The hub is a sibling of `clients/`, not a parent, because Claude Code loads every ancestor `CLAUDE.md`. Nothing goes in `~/workspace/CLAUDE.md`.

## Instruction layers

| Layer | File | Content |
|---|---|---|
| Personal | each home's `CLAUDE.md`, generated from one personal source | Rules that are true everywhere (git, comments, mentions) |
| Client | `clients/<client>/CLAUDE.md` | Client standing orders: DBs, environments, ticket process, docs |
| Product | `products/<product>/CLAUDE.md` | Working notes on a firm product: what clients may read, open decisions |
| Repo | the repo's own `CLAUDE.md` | Team convention, owned by the client's repo |

Settings and `.mcp.json` are not inherited from parent folders, so client-wide MCP servers and settings go in the client's home (user scope), not the client root.

## What's committed vs. local

| Committed (this repo) | Local only |
|---|---|
| Registry schema and `dossier.example.json` | `~/.dossier.json` (the person's real registry) |
| Templates for hub, client and product `CLAUDE.md` | The person's personal rules source (`~/.dossier/personal.md`) |
| Launcher, guard hooks, sync, doctor, tests | Logins (`.credentials.json`, `.claude.json`) |
| | Memory, transcripts, client secrets, backups |

## Tools (`windows/`, PowerShell 7)

| Tool | What it does |
|---|---|
| `Dossier.ps1` | Dot-source from `$PROFILE`: defines `cc`, `cc-<key>`, and a `claude` that goes through the launcher (opt out with `DOSSIER_NO_CLAUDE_SHIM=1`). Git Bash: `source dossier.bash`. |
| `Invoke-Dossier.ps1` | The launcher. Picks the home that owns the folder, applies the refusals above (the login and environment checks are `Test-DsrLaunchable`), clears only the variables a session hands its children, never copies between homes. `cc` itself runs what `Get-DsrClaudeBin` returns (`CLAUDE_BIN`, else the `claude` on PATH) and checks no version; `Get-DsrClaudeExe` (`Dossier.Common.ps1`) is a helper for the panes and the doctor: it resolves that same binary, through an npm `.cmd` shim, to the real `claude.exe`, reads its version from the package or `--version`, and reports a version below `gui.minClaudeVersion` without throwing (a pre-release of the minimum, such as `2.1.331-beta.1`, is below it). |
| `Sync-Dossier.ps1` | Makes the machine match the registry: roots, homes, deny rules, `additionalDirectories`, shared allow rules, per-entry `permissions` and the registry and roster Edit-only denies (and removes the shared ask rules it added before they were retired), guard hooks (a matcher on either that doesn't cover what it guards is reset), the usage status line and subagent cache TTL, personal `CLAUDE.md`, shared skills (links in a firm-account home, marked copies in an enterprise home), every home's `agents` folder (created first, empty when the registry has no agents), hub tables, client and product stubs. Dry run unless `-Apply`; `-Json` and `-PlanHash` as in Scope. Only removes rules it added (tracked in `<home>\dossier.managed.json`); never overwrites a `CLAUDE.md` it didn't write. Every file it rewrites keeps a timestamped `.bak`. Inside a Claude session it writes nothing into an enterprise entry's home or root (settings, agents, `CLAUDE.md`, skills, folders): it prints those steps as `skip`, says to run it from your own terminal, and exits 2. |
| `Test-Dossier.ps1` | Read-only doctor: logins, cross-home links, ancestor `CLAUDE.md`, deny rules, shared allow rules, guard hooks and whether their matchers cover what they guard, the status line and subagent cache TTL, one entry's memory in another's home (including `formerRoots`), unregistered folders (see "Folder scans" below), product folders added since the last Sync, products blocked for an enterprise client, repos not cloned yet, leftover kit wiring. |
| `Import-Dossier.ps1` | Clones a registered client's or product's `repos` into its root after a Sync, then runs the doctor. Dry run unless `-Apply`. Never touches an existing folder. |
| `dossier-guard.ps1` | SessionStart hook. Silent to the person when everything matches; gives a based-on client session a model-only product note. |
| `dossier-shellguard.ps1` | PreToolUse hook for Bash and PowerShell. Denies commands that reach a path the home's `Read` deny rules cover, and writes to a path it may only read. Asks before a delete that reaches outside `workspaceRoot` or names a path it can't resolve; silent otherwise. |
| `dossier-shellguard.ps1` (second wiring) | Same script on `PreSkillShellCommand`: checks the injected commands of a skill, such as `/dossier-sync`. Can only block, so an `ask` becomes a deny. |
| `dossier-opsend.ps1` | SessionEnd hook: stops the services the dossier-ops skill started in the ending session. SessionStart hook (`-On Start`): reports ones a crashed session left running. See Ops. |
| `dossier-statusline.ps1` | Status line command. Prints 5h, 7d and context %, and writes the home's `dossier-gui\limits.json` (see Usage limits). |
| `tests/Test-Kit.ps1` | Checks against a throwaway `USERPROFILE` and a stub `claude`. |

Setting up a home: `Sync-Dossier -Apply`, then `cc -a <key>` and `/login` as the expected account, then `Test-Dossier`.

### Scope

`Sync-Dossier`, `Test-Dossier` and `Import-Dossier` take `-Scope`: `all` (the default, today's behaviour), `firm` (every entry that isn't an enterprise seat, plus the hub table), or one entry's key. The three scripts never list, read, test or write a path outside their scope. For `firm` that is every enterprise entry's home, roots and `formerRoots`; for an enterprise key it is every other entry's home and roots, except the product roots and the firm home's `skills` that flow to it and the Dossier copy the run comes from (templates, role contracts, the product skill). Under an enterprise key, `Dossier.Common.ps1` still resolves firm-side paths for real, outside the guard: `Read-DsrRegistry` for the other non-enterprise entries, and every lookup of the firm home (`Get-DsrDefaultHome`, which the deny-list build, `Set-DsrScope` and the shared-skills step call). Both only test existence and follow links; neither reads file contents. Every `*-DsrScoped` helper checks the path text and then walks it one hop at a time (`Assert-DsrInScope` does this for every helper through `Test-DsrLinkHopsInScope`; the two helpers that read or remove a link itself, `Get-DsrScopedItem` and `Remove-DsrScoped -Link`, walk only to its parent): every component and every link target, in turn, is checked against the scope before the link is followed, and only then does the helper touch the disk. A hop that leaves the scope (an in-scope junction whose target is a junction into an enterprise home), a path component or target that can't be read, or a chain of more than 16 links is refused, the same as a textual out-of-scope path, so the enterprise home is never opened. `Set-DsrScope` arms the guard; every filesystem call in the three scripts goes through the `*-DsrScoped` helpers in `Dossier.Common.ps1`, which throw on a path outside the scope, and the test kit fails on a raw `Test-Path`, `Get-ChildItem` and the like in those scripts. Firm scope lists enterprise entries as "managed in its own pane" and, in the doctor, reads nothing under them. Import runs its own scope's Sync and doctor, and refuses an enterprise key unless `-Scope` is that key (the message says to rerun with it). Only `all` and `firm` runs write the hub's engagement table; a single-key run, enterprise or not, leaves it alone and says so.

**Folder scans (doctor, `all` and `firm` only).** Two scans look for folders no entry owns, and both list names only. A key-scope run does neither (an enterprise key checks its own home only). Root scan: under `workspaceRoot`, an item in no registered root is a WARN, except an item directly in the parent folder of a client entry's root (`clients\`, derived from the registry, never hard-coded), which is a FAIL: it is usually the leftover root of a removed entry. Registered homes there, and a client root directly in `workspaceRoot` (not a dedicated client-roots folder), do not make the folder a FAIL; an entry's `formerRoots` folder still on disk is a WARN, but a folder that holds a registered root is entered first, so a former root that holds the entry's live root is scanned and a leftover beside that root still FAILs. Homes scan: the parent folders of every non-firm entry's home (such as `~/.claude-homes`) are the homes folders, and any child folder no entry registers as its home is a FAIL, since a removed entry's home still holds credentials and transcripts. A folder is never scanned as a homes folder when it is the firm home, the user profile, or is or holds `workspaceRoot`, or is, holds or sits inside a registered root; a non-firm home directly in one gets a single WARN instead, so the folders beside it (`Documents`, `clients`, `products`) never fail. Firm scope lists the homes folder (the scope guard already allows a folder above an enterprise home) and matches enterprise homes by registry text; nothing inside an enterprise home is touched. Homes folders are compared in one form, the real path of the folder itself (resolved only when every hop to it is in scope, else its text), so a homes folder that is a junction and its target are one folder: non-firm homes are real-resolved by the registry and enterprise homes are text, and without this each would look like a second homes folder and every home in it an unregistered one. A client-roots folder outside workspaceRoot (the parent of a client entry's root) is scanned the same way as clients\, and every item in it that is in no registered root is a FAIL, shown with its full path. It is never scanned when it is the firm home, the profile or a drive root, is or holds workspaceRoot, or is, holds or sits inside the root of an entry that isn't a client; a single WARN names it instead. Like the root scan, it runs only when workspaceRoot exists.

Known limit: a volume mount point (a folder that is a mount of a volume, target `Volume{guid}\`) isn't a path the hop walk can read, so it is passed as not a link, and the OS then follows it. It is out of scope only if a mount point leads into an enterprise home, and Dossier doesn't create or check for them.

### Pinned enterprise homes

An enterprise home is pinned once `<home>\dossier-gui\trusted.json` exists (`Test-DsrPinned`, in scope only). A run is from the pinned copy when Sync's `$PSScriptRoot` is under `<home>\dossier-gui\bin` (`Test-DsrPinnedCopy`, real paths) and neither `dossier-gui` nor `bin` is a link (`Test-DsrPinBinLinked`; the doctor FAILs a pinned home with a linked bin). Sync, Import and the doctor each refuse (exit 1, nothing written) when they run from an enterprise entry's `dossier-gui\bin` with any `-Scope` but that key, or from behind a link there (`Get-DsrPinRunRefusal`: path text, plus the link status of that bin only; same pattern as Import's enterprise-key refusal). The decision is made from the run's own side: a run whose own real path is under any `dossier-gui\bin` refuses unless `-Scope` is an enterprise key whose pinned copy it is, so a junctioned home, where the registry text of another scope doesn't resolve to that path, can't slip through. `all` and `-Scope <key>` run from anywhere else skip a pinned home: one `skip` line with a pointer to the pinned copy, a `skipped` entry in `-Json`, exit 2, and nothing under the home read or planned, so its hook commands and `trusted.json` stay as they are. The other homes in an `all` run sync as usual; `firm` never touches it. Import refuses such a key the same way (exit 2, before Sync and any clone). When Import's own Sync skips a pinned home (any scope, inside Claude too), Import still plans and runs its clones as before and exits 2, never 0. A run from the pinned copy does that home's steps, reading its content inputs from `accepted\` and checking `trusted.json` (next section); it refuses (exit 1, nothing written) when `accepted\` is missing. The doctor in `all` skips a pinned home the same way: one `ok` line pointing at the pinned copy, nothing under the home read but the link status of `dossier-gui` and its `bin` and the existence of `trusted.json`; a link there is a FAIL (still one line for the home). `-Scope <key>` from the repo still checks the home in full. Import's doctor is that `all` doctor.

### accepted\ and trusted.json

A run from a pinned copy (`Enter-DsrPinRun`: `-Scope` is the entry's key, `trusted.json` exists, `Test-DsrPinnedCopy`) closes the scope guard's opening to the firm home's `skills` folder, and Sync reads its content inputs only from `<home>\dossier-gui\accepted\`, in the shapes of the sources, so the pane can write it from the bytes it displayed:

| Path under `accepted\` | Source it stands for | Used for |
|---|---|---|
| `personal.md` | the registry's `personalRules` file | the home `CLAUDE.md` |
| `agents\<name>.md` | `<agents.source>\<name>.md` | the home's agent copies |
| `skills\<name>\` | `<~/.claude>\skills\<name>\` | the home's shared skills, copied to `<home>\skills\<name>\` with a `.dossier-copy` marker file (never a link, so a write through the home's folder can't reach `accepted\`); any link at a registered skill's name (not only one Sync made) or a copy that differs is replaced, and a link's target is left untouched; a folder is replaced or removed only when its marker names that folder, and any other folder, marked or not, is left alone with a skip. The apply step hashes `accepted\skills\<name>` again and refuses (exit 1, nothing further written) if it is not the tree that was planned, and hashes the new copy against the plan after writing it, failing the step on a mismatch |
| `avatars\<name>\` | `<agents.source>\avatars\<name>\` | reserved; Sync reads no avatars yet |

Roles, templates and the product skill come from the pinned copy. Before planning, Sync refuses (exit 1, nothing written) if `personal.md` (when the registry names personal rules), a registered shared skill's folder, or an installed agent's file is missing (`Get-DsrAcceptedMissing`). A pinned `-Apply` always plans first and writes after the check, as `-PlanHash` does. Agent frontmatter checks and the `.bak` rules are unchanged. The home `CLAUDE.md` source line names the accepted `personal.md` and says changes come in when accepted in the enterprise pane. Cleanup of `skills\` in a pinned run also removes an unregistered link into `~/.claude\skills` left by an earlier terminal run (path text only; the target is never probed) and an unregistered copy that carries the marker. The doctor from the pinned copy compares agent copies with `accepted\agents\`, not the roster.

`trusted.json` is `{"version": 1, "inputs": {<name>: <sha256 hex>, ...}}` plus any fields the pane keeps for itself (commit ids, `bin` hashes, `Console.ps1`, roster, avatars), which Sync ignores. `Get-DsrTrustHashes` produces `inputs`, for the pane to write and Sync to check:

| Name | Hashed (compact JSON, SHA-256) |
|---|---|
| `registry:entry` | the entry's own object in `clients` |
| `registry:workspaceRoot`, `registry:permissions.allow` (null when `sharedPermissions` is off), `registry:agents.source`, `registry:agents.roles`, `registry:sharedSkills`, `registry:personalRules`, `registry:gui` | that global field |
| `registry:product:<key>` | `root`, `clientRead`, `enterpriseRead`, `repos` of each product the entry is based on |
| `registry:other:<key>` | `roots`, `home`, `formerRoots` of every other entry, as resolved (the deny rules are built from these) |
| `listing:<key>` | the sorted `Get-DsrProductReadDenies` list of each readable based-on product (the `clientRead` listing on disk) |
| `git:<key>` | `paths` and each readable repo's `dir`, `path` and HEAD, from `Get-DsrProductStatus -NoForks` (the product side only; the client's own repos are never read, inside Claude or not) |

Registry values are hashed from the object `Read-DsrRegistry` parsed (`Raw`), not a fresh read of the file, so Import's single read and Sync's own read are checked alike; the listing and repo heads are read from disk when the check runs. Property order inside a hashed object follows the file, so reordering keys counts as a change. After planning and before any write (a dry run too), Sync compares the computed names with `inputs`, in both directions (a name present on one side only is a mismatch), and refuses with exit 1 and one `Refused: <name> changed since it was accepted (hash <now>, expected <trusted>).` line per difference, as `-PlanHash` refuses a changed plan. A `trusted.json` that can't be parsed or has no `inputs` map is refused the same way. `accepted\` bytes are not hashed by Sync; the pane's own hashes cover them.

Sync adds Edit-only denies on `<home>\dossier-gui\bin`, `trusted.json` and `accepted\` to an enterprise home's own settings in every run that writes them, pinned or not (`Get-DsrDeniedPaths`, the `EditOnly` pattern), so the doctor's missing-deny check covers them. The doctor reports a pinned home, and FAILs one with no `accepted\`.

### Registry fields and the writer

`Read-DsrRegistry` validates these (a registry error names the field) and exposes them on the result and its entries:

- **`gui`** (top level): `enabled`, `hostAuth` (`none`, `subscription` or `apiKey`; default `none`), `avatars`, `retentionDays`, `onTop` (entry keys), `terminal` (`wt` or `conhost`), `minClaudeVersion` (`x.y.z`). An entry's own `gui` is `false` or `{ hostAuth, avatars }` and defaults to the global one (`Entry.Gui`). An enterprise seat's resolved `hostAuth` must be `none` or `subscription`; `apiKey` there, its own or inherited from the global `gui`, is a registry error whether its GUI is on or off.
- **`permissions`** per entry (`{ allow, ask, deny }`, lists of rule strings): Sync adds them to that home only and tracks them in `dossier.managed.json` like the shared rules, removing them when dropped. A rule the home already had stays its own. Computed denies are always kept, so an allow can't open one.
- **`status`**: `active` (default), `paused` or `closed`, on products and clients. Deny rules are computed whatever it is.
- **`agentsEditRegistry`** (top level, default false). Every home gets an Edit-only deny on the registry file, except a firm-account home when this is true; an enterprise home always keeps it. Every home but the firm's gets an Edit-only deny on the roster folder. The shell guard reads Edit denies from settings, so command-line writes are covered with no guard change. The doctor's missing-deny check covers both, and the entry's own `permissions.deny`.
- Trust hashes: an enterprise entry's `gui`, `permissions` and `status` are in `registry:entry` (its raw entry); the global `gui` is `registry:gui`. `agentsEditRegistry` feeds no hash, since that home keeps the deny either way.

`Set-DsrRegistryEntry -Pane <key> -Key <key> -Changes @{ field = value } -ExpectedHash <hash>` is the one registry writer (CONSOLE.md 2.2). `ExpectedHash` is `Hash` from the `Read-DsrRegistry` the edit began with. It takes a named mutex, refuses if the file's hash differs, edits only that entry's object, validates the candidate text with `Read-DsrRegistry -Text`, writes a temp file beside the registry and swaps it in with `File.Replace`, keeping a timestamped `.bak`; every other entry keeps its values, key order and line endings, but not its exact text: `//` comments are dropped and the file is rewritten in one indented layout (one-line objects and arrays are expanded). The `.bak` holds the old text. A `$null` value removes the field. `key` and `seat` are never written. Allowed fields (`$DsrBoundaryFields`, `$DsrEnterpriseOwnFields`, D7): on an enterprise entry, the firm side may write only the boundary fields (`root`, `home`, `formerRoots`, `expectEmail`, `expectOrg`), and the enterprise pane only its own entry and only the rest; any other entry takes any field. It returns `{ Key, Fields, Hash, Backup }` and throws `Refused: ...` writing nothing. There is no CLI wrapper.

### Json and plan hash

`-Json` on Sync and Import prints `{scope, planHash, steps, outOfScope, skipped}` as the only stdout; every text line goes to stderr, and exit codes don't change. `steps` come from the same `Step` calls that print `plan` or `done` lines, so the text and the JSON describe one plan: `{entry, action, path}`, where `action` is the step's verb (`write`, `create`, `update`, `remove`, `link`, `unlink`, `replace`; Import adds `clone`) and the hub table's entry is `hub`. Dry run it is the plan; with `-Apply`, what was applied. `outOfScope` is the enterprise entries the run left out (the ones the text names as "managed in its own pane"). `skipped` is `{entry, action, path, reason}` for every step the text reports as skipped, left alone or noted: an enterprise step inside a Claude session, a `CLAUDE.md` Sync didn't write (or can't, with no personal rules file), a client `CLAUDE.md` or a hub file with no markers, a roster agent with no file or whose name differs, an agents folder that links elsewhere or holds agents of its own, a shared skill that doesn't exist, a status line Sync left alone, an Import clone blocked by an existing folder or failed. `path` is what the step would have touched. Import's `steps` are Sync's followed by a `clone` for each repo not yet cloned.

`planHash` is the SHA-256 (hex) of the listed steps as compact JSON, each reduced to `entry`, `action`, `path` and a digest of what it would write, sorted ordinally. The digest is the SHA-256 of the file text a write puts down (the product status file without its `syncedAt` stamp) or of a link's target, and empty for a step that creates a folder or removes something. So any change to what Apply would write changes the hash, and it carries no timestamps, no `.bak` names and no discovery order. The digests are not in the `-Json` output. A settings update is two steps, `settings.json` and `dossier.managed.json`.

`-Apply -PlanHash <h>` is one pass: `Step` collects each step with the content it will write instead of running it, the plan is hashed once, and if that hash isn't `h` Sync exits 1 with "the plan changed" having written nothing; otherwise it runs those same steps. Nothing is read or planned again between the check and the writes, so a file or registry edit made after the check can't change what lands; the next run sees it as a pending step. Import reads the registry once and passes it, with its clone steps, to a single Sync run (`-Registry`, `-ExtraSteps`), which hashes the plan with the clones. The collected steps run in Sync's own session state with the caller's variables as locals, so they work whether Sync is run with `pwsh -File` or invoked from a prompt; a step that fails stops the run with exit 1 and no `done` line. `DOSSIER_TEST_INJECT_AFTER_CHECK`, set to the exact personal rules path (any other value does nothing), makes Sync itself append a line to that file between the check and the writes, so the kit can show a late change does not land; it runs no code from the environment. `-PlanHash` without `-Apply` is refused. A home that doesn't exist yet is planned as an empty one in the preview and the `-PlanHash` run alike, so one preview and one apply set it up and the hash covers it. `Test-Dossier -Json` prints `{scope, findings:[{level, entry, message}]}`, one finding per text line, `entry` null when the line has no `[key]` tag; it writes nothing, so `-PlanHash` doesn't apply to it.

`Read-DsrRegistry -Scope` resolves an enterprise entry's home, roots and `formerRoots` as text (`Resolve-DsrPath`) outside `all` and that entry's own key, so reading the registry never probes them. The cost: a junction, `subst` drive, 8.3 name or admin share that leads into an enterprise root or home isn't recognized for that entry, and the nesting and overlap checks compare text, not physical paths, for those entries. Enterprise scope and `all` still resolve real paths. `Invoke-Dossier`, `dossier-guard.ps1` and `Dossier.ps1` call `Read-DsrRegistry` with no scope, so they keep real-path resolution; their refusal of a link into an enterprise root depends on it.

## Differences from claude-multi-account-kit

The kit links a canonical home into satellites so everything is shared. That's the right default for one person's several subscriptions and the wrong one for client work. Its launcher also re-copies `~/.claude`'s `settings.json` and `CLAUDE.md` into every other home on each launch, and its guard treats the same login in a different home as OK. Both are wrong here, so this repo has its own launcher and guard. Dossier shares no code with the kit. The kit's ideas (one `CLAUDE_CONFIG_DIR` per account, reading the login from `.claude.json`, clearing inherited variables, choosing by folder) were the model for ours, and its usage tools still work alongside.

## Migrating a machine

Moving an existing machine onto Dossier:

1. Run `Sync-Dossier -Apply`, then log each client home in.
2. From your own terminal, move each client's repos into its root, client assets out of `~/.claude` (`projects/<slug>` renamed to the new path, client skills, the client's `skills/synced` bucket, client-specific settings), and repair git worktrees.
3. Move client rules out of `~/.claude/CLAUDE.md` into the client root, and personal rules into `personalRules`. Delete `~/.claude/CLAUDE.md`, then Sync writes the managed copy.
4. Run `Test-Dossier`. `formerRoots` makes it find leftover memory under old paths.

## Lessons

From setting this up on the first machine:

- **Move folders with `[IO.Directory]::Move`, never `Move-Item`.** When a folder rename is refused (hidden items, a locked file, a sandbox), `Move-Item` falls back to moving the folder's items one by one and stops at the first failure. That split a repo in two, with `.git` and the root files in the new folder and everything else in the old one. `Directory.Move` either renames the whole folder or changes nothing.
- **Don't move or write client content from a Claude session.** It's the wrong account for that data, and a session's file tools are denied inside an enterprise root anyway. Run moves from your own terminal.
- **After any failed move, check both sides** at the level that could have moved: file counts, `.git` internals, `git rev-parse`. "The folder still exists" proves nothing.
- **`pwsh -File` doesn't expand `~`, and it splits `--opt=C:\x` at the drive colon** (it reads `-name:value`). Use full paths in commands you hand to someone; the launcher rejoins the split.
- **`git clone` from a local path hard-links object files**, so cleanup that deletes "links" as if they were folders breaks on them.
- **Org-synced skills live in `skills/synced/<org-uuid>_*`** in the home that was logged in to that org. A home that changes accounts keeps the old org's bucket until you move it.

## Open questions

- Does any client need more than one home (for example, separate engagements)?
- Team use: a shared client list plus personal overrides, once a second person adopts this.
