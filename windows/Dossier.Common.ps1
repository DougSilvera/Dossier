# Dossier.Common.ps1 - helpers shared by every dossier tool. Dot-source it; don't run it.
# Keep it ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM, and hooks are sometimes
# wired to `powershell` by mistake.

$script:DsrGuardScript = Join-Path $PSScriptRoot 'dossier-guard.ps1'
$script:DsrShellGuardScript = Join-Path $PSScriptRoot 'dossier-shellguard.ps1'
$script:DsrManagedMarker = '<!-- managed by dossier -->'
$script:DsrAgentMarker = '<!-- managed by dossier: role contract below. Edit the agent in your roster, then run Sync-Dossier. -->'
$script:DsrRoles = @('lead', 'builder', 'reviewer', 'researcher', 'writer', 'designer', 'ops', 'hr')

# Variables a Claude Code session hands to its children. Everything else CLAUDE_* is the
# user's own configuration and must reach the child untouched.
$script:DsrSessionVars = '^(CLAUDECODE|CLAUDE_CONFIG_DIR|CLAUDE_PID|CLAUDE_CODE_(CHILD_SESSION|ENTRYPOINT|SESSION_ID|SESSION_ATTENDED|SSE_PORT|MESSAGING_SOCKET|MESSAGING_TOKEN|OAUTH_TOKEN))$'

# Inside a Claude Code session: a session variable is set, or a process up the parent chain is
# Claude Code. A process started outside the session (Explorer, Task Scheduler) on its behalf,
# with the variables cleared, isn't seen.
# DOSSIER_NO_ANCESTOR_WALK skips the parent walk; the test kit sets it, because the kit itself
# may run under a Claude session.
function Test-DsrClaudeImage($Proc) {
    if ([string]$Proc.Name -ieq 'claude.exe') { return $true }
    return ("$($Proc.ExecutablePath) $($Proc.CommandLine)" -match '\\@anthropic-ai\\(claude-code\\|claude-agent-sdk-)')
}

function Test-DsrClaudeAncestor {
    if ($env:DOSSIER_NO_ANCESTOR_WALK) { return $false }
    $procs = @{}
    try { foreach ($p in @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, ExecutablePath, CommandLine, CreationDate -ErrorAction Stop)) { $procs[[int]$p.ProcessId] = $p } }
    catch { return $false }
    $cur = $procs[[int]$PID]; $seen = @{}
    while ($cur -and -not $seen[[int]$cur.ProcessId]) {
        $seen[[int]$cur.ProcessId] = $true
        $parent = $procs[[int]$cur.ParentProcessId]
        # A parent created after its child is a reused pid, not the real parent.
        if (-not $parent -or $parent.CreationDate -gt $cur.CreationDate) { return $false }
        if (Test-DsrClaudeImage $parent) { return $true }
        $cur = $parent
    }
    return $false
}

function Test-DsrInsideClaude {
    # CLAUDE_CODE_OAUTH_TOKEN is the one session variable users set themselves (long-lived logins).
    foreach ($v in @(Get-ChildItem Env:)) {
        if ($v.Value -and $v.Name -match $script:DsrSessionVars -and $v.Name -ne 'CLAUDE_CODE_OAUTH_TOKEN') { return $true }
    }
    return (Test-DsrClaudeAncestor)
}

function Test-DsrPowerShell7 { return ($PSVersionTable.PSVersion.Major -ge 7) }

function Write-DsrErr([string] $Message) { [Console]::Error.WriteLine($Message) }

# SHA-256 (hex) of the plan's steps as compact JSON, each step reduced to entry, action, path and
# the digest of what it writes, and the steps sorted ordinally, so the order a run happened to find
# them in doesn't matter.
function Get-DsrPlanHash($Steps) {
    $lines = [string[]]@($Steps | ForEach-Object { [ordered]@{ entry = [string]$_.entry; action = [string]$_.action; path = [string]$_.path; digest = [string]$_.digest } | ConvertTo-Json -Compress })
    [Array]::Sort($lines, [StringComparer]::Ordinal)
    $bytes = [Text.Encoding]::UTF8.GetBytes('[' + ($lines -join ',') + ']')
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-DsrUserHome {
    # Claude Code (Node's os.homedir) uses USERPROFILE on Windows. Tests point it at a temp dir.
    if ($env:USERPROFILE) { return $env:USERPROFILE.TrimEnd('\') }
    return $HOME
}

function Resolve-DsrPath([string] $Path) {
    # Textual: expands ~, makes relative paths absolute against the current folder, normalizes.
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $p = $Path.Trim()
    if ($p -eq '~') { $p = Get-DsrUserHome }
    elseif ($p.StartsWith('~/') -or $p.StartsWith('~\')) { $p = Join-Path (Get-DsrUserHome) $p.Substring(2) }
    $p = $p.Replace('/', '\')
    if (-not [IO.Path]::IsPathRooted($p)) {
        $p = Join-Path $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath $p
    }
    $p = [IO.Path]::GetFullPath($p)
    if ($p.Length -gt 3) { $p = $p.TrimEnd('\') }
    return $p
}

function ConvertFrom-DsrDevicePath([string] $Path) {
    # \\?\C:\x -> C:\x, \\?\UNC\h\s -> \\h\s, and this machine's admin shares back to drive letters.
    $p = $Path
    if ($p.StartsWith('\\?\UNC\')) { $p = '\\' + $p.Substring(8) }
    elseif ($p.StartsWith('\\?\') -or $p.StartsWith('\\.\')) { $p = $p.Substring(4) }
    $local = @('localhost', '127.0.0.1', '::1', '[::1]', $env:COMPUTERNAME) | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_) }
    $m = [regex]::Match($p, '^\\\\(' + ($local -join '|') + ')\\([A-Za-z])\$(\\.*)?$', 'IgnoreCase')
    if ($m.Success) { $p = $m.Groups[2].Value + ':' + $(if ($m.Groups[3].Value) { $m.Groups[3].Value } else { '\' }) }
    return $p
}

function Initialize-DsrNative {
    if ('DsrNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
public static class DsrNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern uint GetFinalPathNameByHandleW(SafeFileHandle handle, StringBuilder buffer, uint length, uint flags);
    public static string FinalPath(string path) {
        // access 0 = attributes only; share all; OPEN_EXISTING; BACKUP_SEMANTICS so directories open.
        using (SafeFileHandle h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero)) {
            if (h.IsInvalid) return null;
            StringBuilder sb = new StringBuilder(32768);
            uint n = GetFinalPathNameByHandleW(h, sb, 32768, 0);
            return (n == 0 || n >= 32768) ? null : sb.ToString();
        }
    }
}
'@
}

function Resolve-DsrRealPath([string] $Path) {
    # The physical path: junctions, symlinks, subst drives, 8.3 names and local admin shares
    # resolved through the deepest existing ancestor; the part that doesn't exist is kept as
    # written. Ownership is decided on this, so a link into a client root counts as that root.
    $p = Resolve-DsrPath (ConvertFrom-DsrDevicePath $Path)
    if (-not $p) { return $p }
    $existing = $p; $rest = ''
    while ($existing -and -not (Test-Path -LiteralPath $existing)) {
        $parent = Split-Path $existing -Parent
        $rest = (Split-Path $existing -Leaf) + $(if ($rest) { '\' + $rest } else { '' })
        if (-not $parent -or $parent -eq $existing) { return $p }
        $existing = $parent
    }
    Initialize-DsrNative
    $final = [DsrNative]::FinalPath($existing)
    if (-not $final) { return $p }
    $final = ConvertFrom-DsrDevicePath $final
    if ($rest) { $final = Join-Path $final $rest }
    return (Resolve-DsrPath $final)
}

function Test-DsrSamePath([string] $A, [string] $B) {
    if (-not $A -or -not $B) { return $false }
    return [string]::Equals((Resolve-DsrRealPath $A), (Resolve-DsrRealPath $B), [StringComparison]::OrdinalIgnoreCase)
}

function Test-DsrUnder([string] $Path, [string] $Prefix) {
    # Textual, on whole segments: C:\w\clients\acme does not cover C:\w\clients\acme-old.
    # Callers pass paths already resolved with Resolve-DsrRealPath.
    $a = Resolve-DsrPath $Path; $b = Resolve-DsrPath $Prefix
    if (-not $a -or -not $b) { return $false }
    if ([string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    return $a.StartsWith($b.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)
}

function Get-DsrDefaultHome { return (Resolve-DsrRealPath '~/.claude') }

function Test-DsrDefaultHome([string] $HomePath) { return (Test-DsrSamePath $HomePath (Get-DsrDefaultHome)) }

function Get-DsrProjectSlug([string] $Path) {
    # How Claude Code names a folder under <home>\projects: every non-alphanumeric becomes '-'.
    return ((Resolve-DsrPath $Path) -replace '[^A-Za-z0-9]', '-')
}

function ConvertTo-DsrRulePath([string] $Path) {
    # Permission rules use POSIX form; '//' marks an absolute path. C:\x\y -> //c/x/y
    $p = Resolve-DsrPath $Path
    return '//' + $p.Substring(0, 1).ToLower() + $p.Substring(2).Replace('\', '/')
}

function Get-DsrRegistryPath {
    if ($env:DOSSIER_CONFIG) {
        if (-not ([IO.Path]::IsPathRooted($env:DOSSIER_CONFIG) -or $env:DOSSIER_CONFIG.StartsWith('~'))) { throw "DOSSIER_CONFIG must be an absolute path, not '$($env:DOSSIER_CONFIG)'" }
        return (Resolve-DsrPath $env:DOSSIER_CONFIG)
    }
    return (Join-Path (Get-DsrUserHome) '.dossier.json')
}

function Resolve-DsrRegistryPath([string] $Value, [string] $What, [switch] $Text) {
    # Registry paths must be ~/... or an absolute local drive path, so ownership never depends
    # on the folder a tool happens to run in. -Text resolves without touching the disk.
    if ([string]::IsNullOrWhiteSpace($Value)) { throw "$What is empty" }
    $v = $Value.Trim()
    if (-not ($v -eq '~' -or $v.StartsWith('~/') -or $v.StartsWith('~\') -or $v -match '^[A-Za-z]:[\\/]')) {
        throw "$What must start with ~/ or a drive letter, not '$Value'"
    }
    $p = if ($Text) { Resolve-DsrPath (ConvertFrom-DsrDevicePath $v) } else { Resolve-DsrRealPath $v }
    if ($p -notmatch '^[A-Za-z]:\\') { throw "$What resolves to $p, which is not on a local drive" }
    return $p
}

function Read-DsrRepos($Raw, [string] $What) {
    return @(foreach ($r in @($Raw)) {
        if ($null -eq $r) { continue }
        $remote = [string]$r.remote
        if ([string]::IsNullOrWhiteSpace($remote) -or $remote.StartsWith('-')) { throw "$What repos: remote '$remote' is empty or starts with -" }
        $dir = [string]($r.dir ?? (($remote.TrimEnd('/') -split '[/:\\]')[-1] -replace '\.git$', ''))
        if ($dir -notmatch '^[A-Za-z0-9._-]+$' -or $dir -in @('.', '..')) { throw "$What repos: folder name '$dir' for $remote is not a plain name; set dir" }
        $from = $null
        if ($null -ne $r.from) {
            if (-not $r.from.product -or -not $r.from.repo) { throw "$What repos: '$dir' from needs both product and repo" }
            $from = [pscustomobject]@{ Product = [string]$r.from.product; Repo = [string]$r.from.repo }
        }
        [pscustomobject]@{ Remote = $remote; Dir = $dir; From = $from }
    })
}

function Read-DsrRegistry([string] $Scope = 'all', $Text = $null) {
    # Returns the registry with paths resolved and one Entries list: the firm first, then
    # products, then clients. Throws a readable message on any problem.
    # An enterprise entry's paths resolve as text, never probing the disk, unless Scope is 'all'
    # or that entry's own key. Callers that need real paths (cc, the guard, the profile) pass nothing.
    # Text validates registry text that isn't on disk yet (Set-DsrRegistryEntry's candidate); Hash is
    # the SHA-256 of the text parsed, whichever it came from.
    $path = Get-DsrRegistryPath
    if ($null -eq $Text -and -not (Test-Path -LiteralPath $path)) { throw "no registry at $path (copy dossier.example.json there, or set DOSSIER_CONFIG)" }
    try { if ($null -eq $Text) { $Text = [IO.File]::ReadAllText($path) }; $raw = $Text | ConvertFrom-Json }
    catch { throw "cannot parse $path : $($_.Exception.Message)" }
    if ($null -eq $raw) { throw "$path is empty" }

    if (-not $raw.workspaceRoot) { throw "$path has no workspaceRoot" }
    if (-not $raw.firm) { throw "$path has no firm section" }
    $f = $raw.firm
    $firmKey = [string]($f.key ?? 'firm')
    if ($firmKey -cnotmatch '^[a-z0-9][a-z0-9-]*\z') { throw "firm.key '$firmKey' must be lowercase letters, digits and -" }
    if ($f.home -and -not (Test-DsrDefaultHome ([string]$f.home))) {
        throw "firm.home must be ~/.claude: Claude Code keeps that home's state file at ~/.claude.json, outside the directory, so it can only be the default home."
    }
    if (-not $f.hubRoot) { throw "$path has no firm.hubRoot" }

    $entries = New-Object System.Collections.Generic.List[object]
    $hub = Resolve-DsrRegistryPath ([string]$f.hubRoot) 'firm.hubRoot'
    $firmRoots = @($hub)
    if ($f.sandboxRoot) { $firmRoots += Resolve-DsrRegistryPath ([string]$f.sandboxRoot) 'firm.sandboxRoot' }

    $agents = $null
    if ($null -ne $raw.agents) {
        if (-not $raw.agents.source) { throw "agents has no source (the folder holding your agent files)" }
        $roles = [ordered]@{}
        foreach ($prop in @(if ($raw.agents.roles) { $raw.agents.roles.PSObject.Properties })) {
            if ($prop.Name -cnotin $script:DsrRoles) { throw "agents.roles '$($prop.Name)' is not a role; roles are $($script:DsrRoles -join ', ')" }
            $n = [string]$prop.Value
            if ($n -cnotmatch '^[a-z0-9][a-z0-9-]*\z') { throw "agents.roles.$($prop.Name) '$n' must be an agent name: lowercase letters, digits and -" }
            if ($n -in @($roles.Values)) { throw "agent '$n' fills two roles; give each role its own agent" }
            $roles[$prop.Name] = $n
        }
        $agents = [pscustomobject]@{ Source = (Resolve-DsrRegistryPath ([string]$raw.agents.source) 'agents.source'); Roles = $roles }
    }
    function Read-AgentRoles($Raw, [string] $Kind, [string] $What) {
        if ($null -eq $Raw.PSObject.Properties['agentRoles']) { return $null }
        $list = @(@($Raw.agentRoles) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        foreach ($r in $list) {
            if ($r -cnotin $script:DsrRoles) { throw "$What agentRoles '$r' is not a role" }
            if ($r -eq 'hr' -and $Kind -ne 'firm') { throw "$What agentRoles can't include hr: hr edits your roster and lives only in the firm home" }
        }
        return $list
    }
    function Read-AgentNames($Raw, [string] $Kind, [string] $Seat, [string] $What) {
        if ($null -eq $Raw.agentNames) { return $null }
        if ($Kind -ne 'client' -or $Seat -ne 'enterprise') { throw "$What agentNames needs an enterprise-seat client: other homes link to the firm's agents, so they can't have agents of their own" }
        if ($Raw.agentNames -isnot [System.Management.Automation.PSCustomObject]) { throw "$What agentNames must map roles to agent names" }
        $names = [ordered]@{}
        foreach ($prop in $Raw.agentNames.PSObject.Properties) {
            $role = $prop.Name; $n = [string]$prop.Value
            if ($role -cnotin $script:DsrRoles) { throw "$What agentNames '$role' is not a role" }
            if ($role -eq 'hr') { throw "$What agentNames can't include hr: hr edits your roster and lives only in the firm home" }
            if ($n -cnotmatch '^[a-z0-9][a-z0-9-]*\z') { throw "$What agentNames.$role '$n' must be an agent name: lowercase letters, digits and -" }
            if ($agents) { foreach ($k in $agents.Roles.Keys) { if ($k -ne $role -and $agents.Roles[$k] -eq $n) { throw "$What agentNames.$role '$n' is the roster's $k; give each role its own agent" } } }
            if ($n -in @($names.Values)) { throw "$What agentNames: agent '$n' fills two roles; give each role its own agent" }
            $names[$role] = $n
        }
        return $names
    }
    function Read-SharedPermissions($Raw, [string] $What) {
        $v = $Raw.sharedPermissions
        if ($null -eq $v) { return $true }
        if ($v -isnot [bool]) { throw "$What sharedPermissions must be true or false" }
        return $v
    }
    $perms = [pscustomobject]@{ Allow = @() }
    if ($null -ne $raw.permissions) {
        foreach ($prop in $raw.permissions.PSObject.Properties) {
            if ($prop.Name -ceq 'ask') { throw "permissions.ask is retired: the shell guard now decides deletes, so Sync no longer shares ask rules. Remove it from $path; Sync removes the ask rules it added before" }
            if ($prop.Name -cne 'allow') { throw "permissions.$($prop.Name) is not shared by Sync; only allow is" }
            $perms.($prop.Name) = @(@($prop.Value) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        }
    }

    $editRegistry = $false
    if ($null -ne $raw.agentsEditRegistry) {
        if ($raw.agentsEditRegistry -isnot [bool]) { throw "agentsEditRegistry must be true or false" }
        $editRegistry = $raw.agentsEditRegistry
    }

    $gui = [pscustomobject]@{ Enabled = $true; HostAuth = 'none'; Avatars = $true; RetentionDays = $null; OnTop = @(); Terminal = $null; MinClaudeVersion = $null }
    if ($null -ne $raw.gui) {
        if ($raw.gui -isnot [System.Management.Automation.PSCustomObject]) { throw "gui must be an object" }
        foreach ($prop in $raw.gui.PSObject.Properties) {
            $v = $prop.Value
            switch -CaseSensitive ($prop.Name) {
                'enabled' { if ($v -isnot [bool]) { throw "gui.enabled must be true or false" }; $gui.Enabled = $v }
                'avatars' { if ($v -isnot [bool]) { throw "gui.avatars must be true or false" }; $gui.Avatars = $v }
                'hostAuth' { if ($v -cnotin @('none', 'subscription', 'apiKey')) { throw "gui.hostAuth must be none, subscription or apiKey, not '$v'" }; $gui.HostAuth = $v }
                'retentionDays' { if (($v -isnot [int] -and $v -isnot [long]) -or $v -lt 0) { throw "gui.retentionDays must be a whole number of days" }; $gui.RetentionDays = [int]$v }
                'onTop' { $gui.OnTop = @(foreach ($k in @($v)) { if ($k -isnot [string] -or -not $k) { throw "gui.onTop must list entry keys" }; $k }) }
                'terminal' { if ($v -cnotin @('wt', 'conhost')) { throw "gui.terminal must be wt or conhost, not '$v'" }; $gui.Terminal = $v }
                'minClaudeVersion' { if ($v -isnot [string] -or $v -notmatch '^\d+\.\d+\.\d+$') { throw "gui.minClaudeVersion must look like 2.1.331" }; $gui.MinClaudeVersion = $v }
                default { throw "gui.$($prop.Name) is not a gui field" }
            }
        }
    }
    function Read-EntryGui($Raw, [string] $Seat, [string] $What) {
        $out = [pscustomobject]@{ Enabled = $gui.Enabled; HostAuth = $gui.HostAuth; Avatars = $gui.Avatars }
        if ($null -ne $Raw.gui) {
            if ($Raw.gui -is [bool]) {
                if ($Raw.gui) { throw "$What gui must be false or an object" }
                $out.Enabled = $false
            } elseif ($Raw.gui -isnot [System.Management.Automation.PSCustomObject]) { throw "$What gui must be false or an object" }
            else {
                foreach ($prop in $Raw.gui.PSObject.Properties) {
                    $v = $prop.Value
                    switch -CaseSensitive ($prop.Name) {
                        'hostAuth' { if ($v -cnotin @('none', 'subscription', 'apiKey')) { throw "$What gui.hostAuth must be none, subscription or apiKey, not '$v'" }; $out.HostAuth = $v }
                        'avatars' { if ($v -isnot [bool]) { throw "$What gui.avatars must be true or false" }; $out.Avatars = $v }
                        default { throw "$What gui.$($prop.Name) is not an entry gui field; use hostAuth and avatars, or false" }
                    }
                }
            }
        }
        if ($Seat -eq 'enterprise' -and $out.HostAuth -cnotin @('none', 'subscription')) { throw "$What is an enterprise seat, so its hostAuth must be none or subscription, not '$($out.HostAuth)'" }
        return $out
    }
    function Read-EntryPermissions($Raw, [string] $What) {
        $out = [pscustomobject]@{ Allow = @(); Ask = @(); Deny = @() }
        if ($null -eq $Raw.permissions) { return $out }
        if ($Raw.permissions -isnot [System.Management.Automation.PSCustomObject]) { throw "$What permissions must be an object with allow, ask and deny" }
        $names = @{ allow = 'Allow'; ask = 'Ask'; deny = 'Deny' }
        foreach ($prop in $Raw.permissions.PSObject.Properties) {
            if ($prop.Name -cnotin @('allow', 'ask', 'deny')) { throw "$What permissions.$($prop.Name) is not a rule list; use allow, ask and deny" }
            $rules = @(@($prop.Value) | Where-Object { $null -ne $_ })
            foreach ($r in $rules) { if ($r -isnot [string] -or [string]::IsNullOrWhiteSpace($r)) { throw "$What permissions.$($prop.Name) must list rule strings" } }
            $out.($names[$prop.Name]) = $rules
        }
        return $out
    }
    function Read-EntryStatus($Raw, [string] $What) {
        $s = [string]($Raw.status ?? 'active')
        if ($s -cnotin @('active', 'paused', 'closed')) { throw "$What status '$s' must be active, paused or closed" }
        return $s
    }

    if ($null -ne $raw.PSObject.Properties['templates']) { throw "$path has a 'templates' section; templates are now 'products', each with its own home and a clientRead list" }

    $entries.Add([pscustomobject]@{
        Key = $firmKey; Name = [string]($f.name ?? 'Firm'); Kind = 'firm'; Seat = 'firm'
        Home = (Get-DsrDefaultHome); Roots = $firmRoots; FormerRoots = @(); HubRoot = $hub
        ExpectEmail = [string]$f.expectEmail; ExpectOrg = [string]$f.expectOrg
        Contacts = @(); Status = 'active'; BasedOn = @(); Repos = @(); ClientRead = @(); EnterpriseRead = $false
        AgentRoles = (Read-AgentRoles $f 'firm' 'firm'); AgentNames = (Read-AgentNames $f 'firm' 'firm' 'firm'); SharedPermissions = (Read-SharedPermissions $f 'firm')
        Permissions = (Read-EntryPermissions $f 'firm'); Gui = (Read-EntryGui $f 'firm' 'firm')
    })

    foreach ($p in @($raw.products)) {
        if ($null -eq $p) { continue }
        $key = [string]$p.key
        if ($key -cnotmatch '^[a-z0-9][a-z0-9-]*\z') { throw "product key '$key' must be lowercase letters, digits and -" }
        if ($key -eq $firmKey) { throw "product key '$key' is the firm's key" }
        if (@($entries | Where-Object { $_.Key -eq $key }).Count) { throw "product key '$key' appears twice" }
        if (-not $p.root) { throw "product '$key' has no root" }
        if ($null -ne $p.enterpriseRead -and $p.enterpriseRead -isnot [bool]) { throw "product '$key' enterpriseRead must be true or false" }
        $homePath = Resolve-DsrRegistryPath ([string]($p.home ?? "~/.claude-homes/$key")) "product '$key' home"
        if (Test-DsrUnder $homePath (Get-DsrDefaultHome)) { throw "product '$key' home cannot be ~/.claude or inside it; that is the firm home" }
        $clientRead = @(foreach ($cr in @($p.clientRead)) {
            if ($null -eq $cr) { continue }
            $v = ([string]$cr).Trim().Replace('/', '\').Trim('\')
            if (-not $v -or $v -match '^[A-Za-z]:' -or $v.StartsWith('~') -or $v -match '[*?\[\]]' -or @($v -split '\\' | Where-Object { $_ -in @('', '.', '..') }).Count) {
                throw "product '$key' clientRead '$cr' must be a plain relative path inside the product root"
            }
            $v
        })
        $entries.Add([pscustomobject]@{
            Key = $key; Name = [string]($p.name ?? $key); Kind = 'product'; Seat = 'firm'
            Home = $homePath; Roots = @(Resolve-DsrRegistryPath ([string]$p.root) "product '$key' root")
            FormerRoots = @(); HubRoot = $null
            ExpectEmail = [string]($p.expectEmail ?? $f.expectEmail); ExpectOrg = [string]($p.expectOrg ?? $f.expectOrg)
            Contacts = @(@($p.contacts) | Where-Object { $_ }); Status = (Read-EntryStatus $p "product '$key'")
            BasedOn = @(); Repos = @(Read-DsrRepos $p.repos "product '$key'")
            ClientRead = $clientRead; EnterpriseRead = [bool]$p.enterpriseRead
            AgentRoles = (Read-AgentRoles $p 'product' "product '$key'"); AgentNames = (Read-AgentNames $p 'product' 'firm' "product '$key'"); SharedPermissions = (Read-SharedPermissions $p "product '$key'")
            Permissions = (Read-EntryPermissions $p "product '$key'"); Gui = (Read-EntryGui $p 'firm' "product '$key'")
        })
    }

    foreach ($c in @($raw.clients)) {
        if ($null -eq $c) { continue }
        $key = [string]$c.key
        if ($key -cnotmatch '^[a-z0-9][a-z0-9-]*\z') { throw "client key '$key' must be lowercase letters, digits and -" }
        if ($key -eq $firmKey) { throw "client key '$key' is the firm's key" }
        if (@($entries | Where-Object { $_.Key -eq $key }).Count) { throw "client key '$key' appears twice" }
        $basedOn = @(@($c.basedOn) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        foreach ($b in $basedOn) { if (-not @($entries | Where-Object { $_.Kind -eq 'product' -and $_.Key -ceq $b }).Count) { throw "client '$key' basedOn '$b', which is not a product in the registry" } }
        if ($c.seat -notin @('enterprise', 'none')) { throw "client '$key' seat must be 'enterprise' or 'none', not '$($c.seat)'" }
        if (-not $c.root) { throw "client '$key' has no root" }
        $asText = ($c.seat -eq 'enterprise' -and $Scope -ine 'all' -and $Scope -ine $key)
        $homePath = Resolve-DsrRegistryPath ([string]($c.home ?? "~/.claude-homes/$key")) "client '$key' home" -Text:$asText
        if (Test-DsrUnder $homePath (Get-DsrDefaultHome)) { throw "client '$key' home cannot be ~/.claude or inside it; that is the firm home" }
        if ($c.seat -eq 'enterprise' -and -not ($c.expectEmail -or $c.expectOrg)) {
            throw "client '$key' has an enterprise seat but no expectEmail or expectOrg, so a wrong login could not be detected"
        }
        $entries.Add([pscustomobject]@{
            Key = $key; Name = [string]($c.name ?? $key); Kind = 'client'; Seat = [string]$c.seat
            Home = $homePath; Roots = @(Resolve-DsrRegistryPath ([string]$c.root) "client '$key' root" -Text:$asText)
            FormerRoots = @(@($c.formerRoots) | Where-Object { $_ } | ForEach-Object { Resolve-DsrRegistryPath ([string]$_) "client '$key' formerRoots" -Text:$asText })
            HubRoot = $null
            ExpectEmail = [string]$c.expectEmail; ExpectOrg = [string]$c.expectOrg
            Contacts = @(@($c.contacts) | Where-Object { $_ }); Status = (Read-EntryStatus $c "client '$key'")
            BasedOn = $basedOn; Repos = @(Read-DsrRepos $c.repos "client '$key'"); ClientRead = @(); EnterpriseRead = $false
            AgentRoles = (Read-AgentRoles $c 'client' "client '$key'"); AgentNames = (Read-AgentNames $c 'client' ([string]$c.seat) "client '$key'"); SharedPermissions = (Read-SharedPermissions $c "client '$key'")
            Permissions = (Read-EntryPermissions $c "client '$key'"); Gui = (Read-EntryGui $c ([string]$c.seat) "client '$key'")
        })
    }

    foreach ($e in @($entries | Where-Object Kind -eq 'client')) {
        foreach ($rp in @($e.Repos | Where-Object From)) {
            $p = $entries | Where-Object { $_.Kind -eq 'product' -and $_.Key -ceq $rp.From.Product } | Select-Object -First 1
            if (-not $p) { throw "client '$($e.Key)' repo '$($rp.Dir)' is from '$($rp.From.Product)', which is not a product in the registry" }
            if ($p.Key -cnotin $e.BasedOn) { throw "client '$($e.Key)' repo '$($rp.Dir)' is from '$($p.Key)', but the client isn't basedOn it" }
            if ($rp.From.Repo -cnotin @($p.Repos | ForEach-Object Dir)) { throw "client '$($e.Key)' repo '$($rp.Dir)' is from '$($p.Key)/$($rp.From.Repo)', which is not one of that product's repos" }
        }
    }

    $workspace = Resolve-DsrRegistryPath ([string]$raw.workspaceRoot) 'workspaceRoot'
    $all = @(foreach ($e in $entries) { foreach ($r in $e.Roots) { [pscustomobject]@{ Key = $e.Key; Root = $r } } })
    foreach ($x in $all) {
        foreach ($y in $all) {
            if ($x.Key -ne $y.Key -and (Test-DsrUnder $x.Root $y.Root)) { throw "root $($x.Root) ('$($x.Key)') is inside $($y.Root) ('$($y.Key)'); roots must not nest" }
        }
    }
    foreach ($e in $entries) {
        if ($e.Kind -ne 'firm') {
            foreach ($r in $e.Roots) { if ((Test-DsrUnder $e.Home $r) -or (Test-DsrUnder $r $e.Home)) { throw "home of '$($e.Key)' overlaps its own root; a home holds credentials and must sit outside every root" } }
        }
        foreach ($o in $entries) {
            if ($o.Key -eq $e.Key) { continue }
            if ((Test-DsrUnder $e.Home $o.Home) -or (Test-DsrUnder $o.Home $e.Home)) { throw "homes of '$($e.Key)' and '$($o.Key)' overlap; every entry needs its own" }
            foreach ($r in $o.Roots) {
                if ($e.Kind -ne 'firm' -and ((Test-DsrUnder $e.Home $r) -or (Test-DsrUnder $r $e.Home))) { throw "home of '$($e.Key)' overlaps the root of '$($o.Key)'" }
                foreach ($fr in $e.FormerRoots) { if (Test-DsrUnder $r $fr) { throw "formerRoots $fr of '$($e.Key)' covers the root of '$($o.Key)'" } }
            }
        }
        foreach ($fr in $e.FormerRoots) { if (Test-DsrUnder $workspace $fr) { throw "formerRoots $fr of '$($e.Key)' covers the whole workspace" } }
    }

    return [pscustomobject]@{
        Path          = $path
        Hash          = (Get-DsrTextHash $Text)
        Scope         = $Scope
        Gui           = $gui
        AgentsEditRegistry = $editRegistry
        WorkspaceRoot = $workspace
        PersonalRules = if ($raw.personalRules) { Resolve-DsrRegistryPath ([string]$raw.personalRules) 'personalRules' } else { $null }
        SharedSkills  = @(@($raw.sharedSkills) | Where-Object { $_ } | ForEach-Object { [string]$_ })
        Agents        = $agents
        Permissions   = $perms
        Entries       = $entries.ToArray()
        Raw           = $raw
    }
}

# Who may write which fields of an entry through Set-DsrRegistryEntry (CONSOLE.md D7). key and seat are
# never written here. An enterprise entry's boundary fields belong to the firm side and every other field
# to the enterprise pane, which writes its own entry only; any other entry takes every other field.
$script:DsrBoundaryFields = @('root', 'home', 'formerRoots', 'expectEmail', 'expectOrg')
$script:DsrEnterpriseOwnFields = @('name', 'contacts', 'status', 'gui', 'permissions', 'agentNames', 'agentRoles', 'sharedPermissions', 'basedOn', 'repos')

# The registry writer (CONSOLE.md 2.2): $Pane is the key of the pane calling, $Changes maps fields of entry
# $Key to new values (a $null value removes the field), $ExpectedHash is the registry's Hash from the
# Read-DsrRegistry the edit began with. Refuses, writing nothing, when the file has changed since, when the
# pane may not write a field, or when the result wouldn't read back. Returns { Key, Fields, Hash, Backup }.
function Set-DsrRegistryEntry([string] $Pane, [string] $Key, $Changes, [string] $ExpectedHash, [int] $WaitSeconds = 10) {
    $path = Get-DsrRegistryPath
    $mutex = [Threading.Mutex]::new($false, 'Global\DossierRegistry-' + (Get-DsrTextHash $path.ToLowerInvariant()).Substring(0, 16))
    $held = $false
    try {
        try { $held = $mutex.WaitOne([TimeSpan]::FromSeconds($WaitSeconds)) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw "Refused: another process is writing the registry; try again." }
        if (-not (Test-Path -LiteralPath $path)) { throw "Refused: no registry at $path." }
        $text = [IO.File]::ReadAllText($path)
        if ((Get-DsrTextHash $text) -ine $ExpectedHash) { throw "Refused: $path changed since it was read; read it again and redo the edit." }

        try { $cur = Read-DsrRegistry -Scope 'firm' -Text $text } catch { throw "Refused: the registry doesn't validate: $($_.Exception.Message)" }
        $paneEntry = Find-DsrEntry $cur $Pane; $target = Find-DsrEntry $cur $Key
        if (-not $paneEntry -or $paneEntry.Key -cne $Pane) { throw "Refused: '$Pane' is not an entry in the registry." }
        if (-not $target -or $target.Key -cne $Key) { throw "Refused: '$Key' is not an entry in the registry." }
        if ($Changes -isnot [System.Collections.IDictionary] -or -not $Changes.Count) { throw "Refused: no changes given." }
        $fromEnterprise = $paneEntry.Seat -eq 'enterprise'
        if ($fromEnterprise -and $target.Key -cne $paneEntry.Key) { throw "Refused: the '$Pane' pane may write only its own entry." }
        $allowed = if ($target.Seat -ne 'enterprise') { $null } elseif ($fromEnterprise) { $script:DsrEnterpriseOwnFields } else { $script:DsrBoundaryFields }
        $bad = @($Changes.Keys | Where-Object { $_ -cin @('key', 'seat') -or ($null -ne $allowed -and $_ -cnotin $allowed) })
        if ($bad.Count) { throw "Refused: the '$Pane' pane may not write $($bad -join ', ') of '$Key'." }

        $root = [Text.Json.Nodes.JsonNode]::Parse($text, $null, [Text.Json.JsonDocumentOptions]@{ CommentHandling = 'Skip'; AllowTrailingCommas = $true })
        $node = $null
        if ($target.Kind -eq 'firm') { $node = $root['firm'] }
        else {
            $list = $root[$(if ($target.Kind -eq 'product') { 'products' } else { 'clients' })]
            if ($list -is [Text.Json.Nodes.JsonObject]) { $list = , $list }
            foreach ($n in $list) { if ($null -eq $node -and $n -is [Text.Json.Nodes.JsonObject] -and [string]$n['key'] -ceq $Key) { $node = $n } }
        }
        if ($null -eq $node) { throw "Refused: '$Key' has no object in the registry." }
        foreach ($k in $Changes.Keys) {
            if ($null -eq $Changes[$k]) { $null = $node.Remove($k) }
            else { $node[$k] = [Text.Json.Nodes.JsonNode]::Parse((ConvertTo-Json -InputObject $Changes[$k] -Depth 10 -Compress)) }
        }
        $opts = [Text.Json.JsonSerializerOptions]::new()
        $opts.WriteIndented = $true
        $opts.Encoder = [Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
        $eol = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
        $next = $root.ToJsonString($opts).Replace("`r`n", "`n").Replace("`n", $eol) + $(if ($text -match '\n\z') { $eol } else { '' })

        $scope = if ($fromEnterprise) { $Pane } else { 'firm' }
        try { $null = Read-DsrRegistry -Scope $scope -Text $next } catch { throw "Refused: the edit would leave the registry invalid: $($_.Exception.Message)" }

        $tmp = "$path.$([guid]::NewGuid().ToString('N')).tmp"
        $bak = '{0}.{1:yyyyMMdd-HHmmss-fff}.bak' -f $path, (Get-Date)
        try {
            [IO.File]::WriteAllText($tmp, $next, [Text.UTF8Encoding]::new($false))
            [IO.File]::Replace($tmp, $path, $bak)
        } catch {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            throw
        }
        return [pscustomobject]@{ Key = $Key; Fields = @($Changes.Keys); Hash = (Get-DsrTextHash $next); Backup = $bak }
    } finally {
        if ($held) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

function Get-DsrEntryAgents($Reg, $Entry) {
    # The agents a home gets, as @{ Role; Name; Source }. By default the firm home gets every
    # role the roster fills; other homes get all but lead (it replaces the main session's
    # prompt, so it is opt-in) and hr (it edits the roster, so it stays in the firm home).
    # Homes that share the firm's agents see all of them through the link; for those this
    # list only decides the lead. An enterprise entry's agentNames puts its own agent in a role.
    if (-not $Reg.Agents) { return @() }
    $names = $Entry.AgentNames
    $filled = @($Reg.Agents.Roles.Keys) + @(if ($null -ne $names) { $names.Keys })
    $want = if ($null -ne $Entry.AgentRoles) { $Entry.AgentRoles }
            elseif ($Entry.Kind -eq 'firm') { $filled }
            else { @($filled | Where-Object { $_ -notin @('lead', 'hr') }) }
    return @(foreach ($role in $script:DsrRoles) {
        if ($role -notin $want -or $role -notin $filled) { continue }
        $name = if ($null -ne $names -and $names.Contains($role)) { $names[$role] } else { $Reg.Agents.Roles[$role] }
        [pscustomobject]@{ Role = $role; Name = $name; Source = (Join-Path $Reg.Agents.Source "$name.md") }
    })
}

function Test-DsrSharesFirmAgents($Entry) {
    # Homes on the firm's own account (products, no-seat clients) link to the firm home's agents:
    # one definition of each agent, memory still per home. Only an outside enterprise seat gets
    # its own copies.
    return ($Entry.Kind -ne 'firm' -and $Entry.Seat -ne 'enterprise')
}

function Get-DsrFirmAgentsDir { return (Join-Path (Get-DsrDefaultHome) 'agents') }

function Get-DsrAgentFrontmatter([string] $Text) {
    $m = [regex]::Match($Text, '\A﻿?---\r?\n(.*?)\r?\n---', 'Singleline')
    $out = @{}
    if (-not $m.Success) { return $out }
    foreach ($line in ($m.Groups[1].Value -split '\r?\n')) {
        $kv = [regex]::Match($line, '^([A-Za-z][A-Za-z0-9_-]*):\s*(.*)$')
        if ($kv.Success) { $out[$kv.Groups[1].Value] = $kv.Groups[2].Value.Trim().Trim('"', "'") }
    }
    return $out
}

function Get-DsrInstalledAgent($Agent) {
    # The agent file a home gets: the roster's file as written, then the role contract and the
    # rules common to every role, after a marker so Sync knows the file is its own.
    $roles = Join-Path (Split-Path $PSScriptRoot -Parent) 'roles'
    $src = [IO.File]::ReadAllText($Agent.Source).TrimEnd()
    $contract = [IO.File]::ReadAllText((Join-Path $roles "$($Agent.Role).md")).TrimEnd()
    $common = [IO.File]::ReadAllText((Join-Path $roles '_common.md')).TrimEnd()
    return "$src`n`n$($script:DsrAgentMarker)`n`n$contract`n`n$common`n"
}

function Find-DsrEntry($Reg, [string] $Key) {
    return ($Reg.Entries | Where-Object { $_.Key -ieq $Key } | Select-Object -First 1)
}

function Get-DsrProducts($Reg) { return @($Reg.Entries | Where-Object Kind -eq 'product') }

function Test-DsrProductReadable($Client, $Product) {
    # A client may read a product's clientRead paths only if it is based on the product, and an
    # enterprise-seat client only if the product allows enterprise reads. Only the firm and the
    # product's own home may edit a product.
    if ($Client.Kind -ne 'client' -or $Product.Key -cnotin $Client.BasedOn -or -not $Product.ClientRead.Count) { return $false }
    return ($Client.Seat -eq 'none' -or $Product.EnterpriseRead)
}

function Test-DsrProductBlocked($Client, $Product) {
    return ($Client.Kind -eq 'client' -and $Product.Key -cin $Client.BasedOn -and $Client.Seat -eq 'enterprise' -and -not $Product.EnterpriseRead)
}

function Get-DsrClientReadPaths($Product) {
    return @($Product.ClientRead | ForEach-Object { Join-Path $Product.Roots[0] $_ })
}

function Test-DsrRepoClientReadable($Product, [string] $Dir) {
    # A product repo a client forks must be readable in full: the fork carries its whole history.
    $path = Join-Path $Product.Roots[0] $Dir
    return [bool]@(Get-DsrClientReadPaths $Product | Where-Object { Test-DsrUnder $path $_ }).Count
}

function Get-DsrStatusFile($Entry) { return (Join-Path $Entry.Home 'dossier.products.json') }

function Get-DsrForkStatus([string] $ClientRepo, [string] $ProductRepo) {
    # The base is the newest product commit in the client repo's history (not merely its object
    # store, which a fetch fills without merging).
    $o = [ordered]@{ state = ''; base = $null; behind = 0; changed = @() }
    if (-not (Test-DsrScoped (Join-Path $ClientRepo '.git'))) { $o.state = 'not-cloned'; return $o }
    if (-not (Test-DsrScoped (Join-Path $ProductRepo '.git'))) { $o.state = 'product-not-cloned'; return $o }
    $mine = [Collections.Generic.HashSet[string]]::new([string[]]@(git -C $ClientRepo rev-list HEAD 2>$null))
    foreach ($sha in @(git -C $ProductRepo rev-list HEAD 2>$null)) { if ($mine.Contains($sha)) { $o.base = $sha; break } }
    if (-not $o.base) { $o.state = 'no-shared-commit'; return $o }
    $o.behind = [int](git -C $ProductRepo rev-list --count "$($o.base)..HEAD")
    $o.changed = @(git -C $ProductRepo diff --name-only $o.base HEAD)
    $o.state = 'ok'
    return $o
}

function Get-DsrProductStatus($Reg, $Client, [switch] $NoForks) {
    # What a client home may know about the products it is based on: only readable paths, heads
    # of fully readable repos, and for each fork its base, distance and changed file names.
    # Never commit messages.
    return @(foreach ($p in @(Get-DsrProducts $Reg | Where-Object { $_.Key -cin $Client.BasedOn })) {
        $x = [ordered]@{ key = $p.Key; name = $p.Name; readable = (Test-DsrProductReadable $Client $p) }
        if ($x.readable) {
            $x.paths = @(Get-DsrClientReadPaths $p)
            $x.repos = @(foreach ($r in $p.Repos) {
                if (-not (Test-DsrRepoClientReadable $p $r.Dir)) { continue }
                $rp = Join-Path $p.Roots[0] $r.Dir
                [ordered]@{ dir = $r.Dir; path = $rp; head = $(if (Test-DsrScoped (Join-Path $rp '.git')) { [string](git -C $rp rev-parse HEAD 2>$null) } else { $null }) }
            })
            if (-not $NoForks) { $x.forks = @(foreach ($cr in @($Client.Repos | Where-Object { $_.From -and $_.From.Product -ceq $p.Key })) {
                $f = [ordered]@{ dir = $cr.Dir; productRepo = $cr.From.Repo }
                $s = if (Test-DsrRepoClientReadable $p $cr.From.Repo) { Get-DsrForkStatus (Join-Path $Client.Roots[0] $cr.Dir) (Join-Path $p.Roots[0] $cr.From.Repo) } else { [ordered]@{ state = 'product-repo-not-readable' } }
                foreach ($k in $s.Keys) { $f[$k] = $s[$k] }
                $f
            }) }
        }
        $x
    })
}

function Get-DsrProductReadDenies($Product) {
    # Deny rules always beat allow rules, so a client's view of a product is everything under the
    # root that isn't on, or above, a clientRead path, listed from disk: siblings at each level
    # down to each clientRead path. A clientRead path or registered repo that doesn't exist yet
    # is denied at its first missing folder. Anything else added later stays readable until the
    # next Sync; the doctor catches that as missing deny rules.
    $root = $Product.Roots[0]
    $allowed = @(Get-DsrClientReadPaths $Product)
    if (-not (Test-DsrScoped $root Container)) { return @(@{ Path = $root; IsFile = $false; EditOnly = $false }) }
    $out = New-Object System.Collections.Generic.List[object]
    $queue = [Collections.Generic.Queue[string]]::new(); $queue.Enqueue($root)
    while ($queue.Count) {
        foreach ($i in @(Get-DsrScopedChildren $queue.Dequeue() -Quiet | Sort-Object Name)) {
            $p = $i.FullName
            if (@($allowed | Where-Object { Test-DsrUnder $p $_ }).Count) { continue }
            if ($i.PSIsContainer -and -not $i.LinkType -and @($allowed | Where-Object { Test-DsrUnder $_ $p }).Count) { $queue.Enqueue($p); continue }
            $out.Add(@{ Path = $p; IsFile = -not $i.PSIsContainer; EditOnly = $false })
        }
    }
    foreach ($r in $Product.Repos) {
        $d = Join-Path $root $r.Dir
        if (-not (Test-DsrScoped $d) -and -not @($allowed | Where-Object { (Test-DsrUnder $_ $d) -or (Test-DsrUnder $d $_) }).Count) { $out.Add(@{ Path = $d; IsFile = $false; EditOnly = $false }) }
    }
    foreach ($a in $allowed) {
        if (Test-DsrScoped $a) { continue }
        $c = $a
        while (-not (Test-DsrScoped (Split-Path $c -Parent))) { $c = Split-Path $c -Parent }
        if (-not @($out | Where-Object { Test-DsrUnder $c $_.Path }).Count) { $out.Add(@{ Path = $c; IsFile = $false; EditOnly = $false }) }
    }
    return $out.ToArray()
}

function Find-DsrFirm($Reg) {
    return ($Reg.Entries | Where-Object { $_.Kind -eq 'firm' } | Select-Object -First 1)
}

function Find-DsrEntryByHome($Reg, [string] $HomePath) {
    $h = Resolve-DsrRealPath $HomePath
    return ($Reg.Entries | Where-Object { [string]::Equals($_.Home, $h, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
}

function Find-DsrOwner($Reg, [string] $Cwd) {
    # Who owns a folder: @{ Entry; State; Path } with State = owned | unregistered | outside.
    $real = Resolve-DsrRealPath $Cwd
    foreach ($e in $Reg.Entries) {
        foreach ($r in $e.Roots) { if (Test-DsrUnder $real $r) { return @{ Entry = $e; State = 'owned'; Path = $real } } }
    }
    if (Test-DsrUnder $real $Reg.WorkspaceRoot) { return @{ Entry = $null; State = 'unregistered'; Path = $real } }
    return @{ Entry = $null; State = 'outside'; Path = $real }
}

# --- scope: which entries a Sync, Test or Import run may touch. 'all' is every entry, 'firm' every
# entry that isn't an enterprise seat, and an entry key is that entry alone. Set-DsrScope arms a
# guard; the *Scoped helpers below check each path against it before touching the disk. With no
# scope set they behave as the plain cmdlets, so cc, the guard hooks and the profile are unaffected.
$script:DsrScope = $null

function Get-DsrScopeEntries($Reg, [string] $Scope) {
    if ($Scope -ieq 'all') { return @($Reg.Entries) }
    if ($Scope -ieq 'firm') { return @($Reg.Entries | Where-Object { $_.Seat -ne 'enterprise' }) }
    $e = Find-DsrEntry $Reg $Scope
    if (-not $e) { throw "unknown scope '$Scope'; use firm, all or an entry key ($(($Reg.Entries | ForEach-Object Key) -join ', '))" }
    return @($e)
}

function Set-DsrScope($Reg, [string] $Scope) {
    $own = @(Get-DsrScopeEntries $Reg $Scope)
    $forbidden = @(); $allowed = @()
    if ($Scope -ieq 'all') { }
    elseif ($own.Count -eq 1 -and $own[0].Seat -eq 'enterprise' -and $Scope -ine 'firm') {
        # Another entry's home and roots are closed. What flows firm to enterprise stays open:
        # product roots (clientRead paths, repo git data), the firm home's skills, and this Dossier copy.
        $forbidden = @(foreach ($o in @($Reg.Entries | Where-Object { $_.Key -ne $own[0].Key })) { $o.Home; $o.Roots; $o.FormerRoots })
        $allowed = @(@(Get-DsrProducts $Reg | ForEach-Object { $_.Roots[0] }) + (Join-Path (Get-DsrDefaultHome) 'skills') + (Split-Path $PSScriptRoot -Parent))
    } else {
        $forbidden = @(foreach ($o in @($Reg.Entries | Where-Object { $_.Seat -eq 'enterprise' })) { $o.Home; $o.Roots; $o.FormerRoots })
    }
    $script:DsrScope = [pscustomobject]@{ Name = $Scope; Forbidden = @($forbidden | Where-Object { $_ }); Allowed = @($allowed | Where-Object { $_ }) }
}

function Assert-DsrTextInScope([string] $Path) {
    if (-not $script:DsrScope -or -not $script:DsrScope.Forbidden.Count) { return }
    $p = ConvertFrom-DsrDevicePath $Path
    foreach ($f in $script:DsrScope.Forbidden) {
        if (-not (Test-DsrUnder $p $f)) { continue }
        if (@($script:DsrScope.Allowed | Where-Object { Test-DsrUnder $p $_ }).Count) { continue }
        throw "scope '$($script:DsrScope.Name)' does not cover $Path"
    }
}

function Test-DsrTextInScope([string] $Path) { try { Assert-DsrTextInScope $Path; return $true } catch { return $false } }

function Assert-DsrInScope([string] $Path, [switch] $NoFollow) {
    Assert-DsrTextInScope $Path
    # -NoFollow: the caller reads or removes the last component's link status without following it
    $hops = if ($NoFollow) { Split-Path $Path -Parent } else { $Path }
    if ($hops -and -not (Test-DsrLinkHopsInScope $hops)) { throw "scope '$($script:DsrScope.Name)' does not cover $Path (a link on the way leaves it)" }
}

function Test-DsrInScope([string] $Path) { try { Assert-DsrInScope $Path; return $true } catch { return $false } }

function Test-DsrLinkHopsInScope([string] $Path) {
    # Reads the link status of each component of the path, and of each link's target in turn,
    # without following any link, and checks every one against the scope first. False when a
    # hop leaves the scope, a target can't be read, or the chain is longer than 16 links.
    if (-not $script:DsrScope -or -not $script:DsrScope.Forbidden.Count) { return $true }
    $todo = [Collections.Generic.Stack[string]]::new(); $todo.Push($Path); $budget = 16
    while ($todo.Count) {
        $p = Resolve-DsrPath (ConvertFrom-DsrDevicePath $todo.Pop())
        if (-not $p -or -not (Test-DsrTextInScope $p)) { return $false }
        $cur = [IO.Path]::GetPathRoot($p)
        $segs = @($p.Substring($cur.Length).Split('\', [StringSplitOptions]::RemoveEmptyEntries))
        for ($i = 0; $i -lt $segs.Count; $i++) {
            $cur = Join-Path $cur $segs[$i]
            $item = Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue -ErrorVariable gi
            if (-not $item) { if ($gi.Count -and $gi[0].Exception -isnot [Management.Automation.ItemNotFoundException]) { return $false }; break }
            if (-not $item.LinkType -or $item.LinkType -eq 'HardLink') { continue }
            $target = [string]@($item.Target)[0]
            if (-not $target -or --$budget -lt 0) { return $false }
            if (-not [IO.Path]::IsPathRooted($target)) { $target = Join-Path (Split-Path $cur -Parent) $target }
            $rest = if ($i + 1 -lt $segs.Count) { @($segs[($i + 1)..($segs.Count - 1)]) } else { @() }
            $todo.Push((@($target) + $rest) -join '\')
            break
        }
    }
    return $true
}

function Test-DsrScopedSamePath([string] $A, [string] $B) {
    if (-not (Test-DsrInScope $A) -or -not (Test-DsrInScope $B)) { return $false }
    return (Test-DsrSamePath $A $B)
}

function Test-DsrScoped([string] $Path,[string] $PathType = 'Any') { Assert-DsrInScope $Path; return (Test-Path -LiteralPath $Path -PathType $PathType) }

# An enterprise home is pinned once <home>\dossier-gui\trusted.json exists. Call these only for an entry in scope.
function Get-DsrPinDir($Entry) { return (Join-Path $Entry.Home 'dossier-gui') }

function Test-DsrPinned($Entry) { return ($Entry.Seat -eq 'enterprise' -and (Test-DsrScoped (Join-Path (Get-DsrPinDir $Entry) 'trusted.json') Leaf)) }

function Test-DsrPinBinLinked($Entry) {
    foreach ($p in @((Get-DsrPinDir $Entry), (Join-Path (Get-DsrPinDir $Entry) 'bin'))) { if ((Get-DsrScopedItem $p).LinkType) { return $true } }
    return $false
}

function Test-DsrPinnedCopy($Entry, [string] $ScriptRoot) { return ((Test-DsrUnder (Resolve-DsrRealPath $ScriptRoot) (Resolve-DsrRealPath (Join-Path (Get-DsrPinDir $Entry) 'bin'))) -and -not (Test-DsrPinBinLinked $Entry)) }

# Refuses a run from an enterprise entry's dossier-gui\bin unless its scope is that key, or when the copy sits behind a link.
# Path text only; the one read is the link status of that bin and its dossier-gui folder.
function Get-DsrPinRunRefusal($Reg, [string] $Scope, [string] $ScriptRoot) {
    $real = Resolve-DsrRealPath $ScriptRoot
    foreach ($e in @($Reg.Entries | Where-Object Seat -eq 'enterprise')) {
        $bin = Join-Path (Get-DsrPinDir $e) 'bin'
        if (-not ((Test-DsrUnder $ScriptRoot $bin) -or (Test-DsrUnder $real $bin))) { continue }
        foreach ($p in @((Get-DsrPinDir $e), $bin)) {
            if ((Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue).LinkType) { return "Refused: $(Get-DsrPinDir $e) or its bin is a link, and the pinned copy must be a real folder. Nothing was written." }
        }
        if ($Scope -cne $e.Key) { return "Refused: this is the pinned copy of '$($e.Key)'; run it with -Scope $($e.Key). Nothing was written." }
    }
    foreach ($p in @($real, $ScriptRoot)) {
        if ($p -notmatch '(?i)[\\/]dossier-gui[\\/]bin([\\/]|$)') { continue }
        $own = @($Reg.Entries | Where-Object { $_.Seat -eq 'enterprise' -and $_.Key -ceq $Scope })
        if (-not $own.Count -or -not (Test-DsrPinnedCopy $own[0] $ScriptRoot)) { return "Refused: this runs from a dossier-gui\bin folder that is not the pinned copy of '$Scope'. Nothing was written." }
        break
    }
    return $null
}

# Arms the scope a pinned run of the enterprise entry $Entry uses: Set-DsrScope for its key, then the firm skills folder
# closed, since a pinned run's content inputs come from accepted\. Arms by itself, so callers need no Set-DsrScope first
# and any scope armed before is replaced. Does not check that the entry is pinned or that the caller is the pinned copy.
function Set-DsrPinRunScope($Reg, $Entry) {
    Set-DsrScope $Reg $Entry.Key
    $skills = Join-Path (Get-DsrDefaultHome) 'skills'
    $script:DsrScope.Allowed = @($script:DsrScope.Allowed | Where-Object { -not [string]::Equals($_, $skills, [StringComparison]::OrdinalIgnoreCase) })
}

# A run from the pinned copy of the enterprise entry named by -Scope: returns that entry with the pinned-run scope armed.
function Enter-DsrPinRun($Reg, [string] $Scope, [string] $ScriptRoot) {
    $e = @(Get-DsrScopeEntries $Reg $Scope | Where-Object { $_.Seat -eq 'enterprise' -and $_.Key -ceq $Scope })[0]
    if (-not $e -or -not (Test-DsrPinned $e) -or -not (Test-DsrPinnedCopy $e $ScriptRoot)) { return $null }
    Set-DsrPinRunScope $Reg $e
    return $e
}

function Get-DsrAcceptedDir($Entry) { return (Join-Path (Get-DsrPinDir $Entry) 'accepted') }

# The accepted\ inputs a pinned Sync needs and doesn't find: personal.md, skills\<name>\, agents\<name>.md.
function Get-DsrAcceptedMissing($Reg, $Entry) {
    $acc = Get-DsrAcceptedDir $Entry
    $missing = @()
    if ($Reg.PersonalRules -and -not (Test-DsrScoped (Join-Path $acc 'personal.md') Leaf)) { $missing += 'personal.md' }
    foreach ($n in $Reg.SharedSkills) { if (-not (Test-DsrScoped (Join-Path $acc "skills\$n") Container)) { $missing += "skills\$n" } }
    foreach ($a in @(Get-DsrEntryAgents $Reg $Entry)) { if (-not (Test-DsrScoped (Join-Path $acc "agents\$($a.Name).md") Leaf)) { $missing += "agents\$($a.Name).md" } }
    return $missing
}

function Get-DsrTextHash([string] $Text) { return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant() }

# The inputs trusted.json pins that can't be snapshotted into accepted\, as name -> SHA-256. Registry values come from
# the text Read-DsrRegistry parsed ($Reg.Raw), never a fresh read; the listing and git data are read from disk now.
# The client's own repos are not read: only the product side is hashed.
# -AsText returns name -> the exact string hashed, for the registry:* names only (no listing: or git:, which aren't read).
function Get-DsrTrustHashes($Reg, $Entry, [switch] $AsText) {
    $h = [ordered]@{}
    function Put([string] $Name, $Value) {
        $t = ConvertTo-Json -InputObject $Value -Depth 10 -Compress
        $h[$Name] = $(if ($AsText) { $t } else { Get-DsrTextHash $t })
    }
    $raw = $Reg.Raw
    Put 'registry:entry' (@($raw.clients | Where-Object { $_.key -ceq $Entry.Key })[0])
    Put 'registry:workspaceRoot' $raw.workspaceRoot
    Put 'registry:permissions.allow' $(if ($Entry.SharedPermissions) { $raw.permissions.allow } else { $null })
    Put 'registry:agents.source' $raw.agents.source
    Put 'registry:agents.roles' $raw.agents.roles
    Put 'registry:sharedSkills' $raw.sharedSkills
    Put 'registry:personalRules' $raw.personalRules
    Put 'registry:gui' $raw.gui
    foreach ($p in @($raw.products | Where-Object { $_ -and $_.key -cin $Entry.BasedOn })) {
        Put "registry:product:$($p.key)" ([ordered]@{ root = $p.root; clientRead = $p.clientRead; enterpriseRead = $p.enterpriseRead; repos = $p.repos })
    }
    foreach ($o in @($Reg.Entries | Where-Object { $_.Key -cne $Entry.Key })) {
        Put "registry:other:$($o.Key)" ([ordered]@{ roots = $o.Roots; home = $o.Home; formerRoots = $o.FormerRoots })
    }
    if ($AsText) { return $h }
    foreach ($p in @(Get-DsrProducts $Reg | Where-Object { $_.Key -cin $Entry.BasedOn -and (Test-DsrProductReadable $Entry $_) })) {
        $names = [string[]]@(Get-DsrProductReadDenies $p | ForEach-Object { "$($_.Path)|$($_.IsFile)" })
        [Array]::Sort($names, [StringComparer]::Ordinal)
        Put "listing:$($p.Key)" $names
    }
    foreach ($s in @(Get-DsrProductStatus $Reg $Entry -NoForks | Where-Object { $_.readable })) { Put "git:$($s.key)" ([ordered]@{ paths = $s.paths; repos = $s.repos }) }
    return $h
}

# Lines saying which pinned inputs differ from trusted.json's "inputs" map; empty when they all match.
# Other top-level fields in trusted.json belong to the pane and are not read.
function Get-DsrTrustMismatch($Reg, $Entry) {
    $file = Join-Path (Get-DsrPinDir $Entry) 'trusted.json'
    try { $t = (Read-DsrScoped $file) | ConvertFrom-Json -AsHashtable } catch { return @("Refused: $file can't be read: $($_.Exception.Message)") }
    if ($t -isnot [System.Collections.IDictionary] -or $t['inputs'] -isnot [System.Collections.IDictionary]) { return @("Refused: $file has no inputs map.") }
    $now = Get-DsrTrustHashes $Reg $Entry
    $names = @($now.Keys) + @($t['inputs'].Keys | Where-Object { $_ -notin $now.Keys })
    return @(foreach ($n in $names) {
        $a = [string]$now[$n]; $b = [string]$t['inputs'][$n]
        if ($a -ine $b) { "Refused: $n changed since it was accepted (hash $(if ($a) { $a } else { 'none' }), expected $(if ($b) { $b } else { 'none' }))." }
    })
}

$script:DsrSkillMarker = '.dossier-copy'

# SHA-256 over a folder's files (relative path and content), ignoring the marker; links inside are not followed.
function Get-DsrScopedTreeHash([string] $Path) {
    Assert-DsrInScope $Path
    $root = (Get-Item -LiteralPath $Path -Force).FullName.TrimEnd('\')
    $lines = [string[]]@(foreach ($f in Get-ChildItem -LiteralPath $Path -Recurse -File -Force) {
        $rel = $f.FullName.Substring($root.Length + 1)
        if ($rel -cne $script:DsrSkillMarker) { "$rel|$((Get-FileHash -LiteralPath $f.FullName).Hash)" }
    })
    [Array]::Sort($lines, [StringComparer]::Ordinal)
    return (Get-DsrTextHash ($lines -join "`n"))
}

# Copies the files of $From into a new folder $To and marks it as dossier's, so a later Sync may replace or remove it.
function Copy-DsrScopedTree([string] $From, [string] $To) {
    Assert-DsrInScope $From; Assert-DsrInScope $To
    $root = (Get-Item -LiteralPath $From -Force).FullName.TrimEnd('\')
    New-Item -ItemType Directory -Path $To -Force | Out-Null
    foreach ($f in Get-ChildItem -LiteralPath $From -Recurse -File -Force) {
        $dst = Join-Path $To $f.FullName.Substring($root.Length + 1)
        New-Item -ItemType Directory -Path (Split-Path $dst -Parent) -Force | Out-Null
        Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
    }
    [IO.File]::WriteAllText((Join-Path $To $script:DsrSkillMarker), (Split-Path $To -Leaf))
}

# True only when the marker names this very folder: a copy made from it under another name carries the marker along.
function Test-DsrSkillCopy([string] $Dir) {
    $m = Join-Path $Dir $script:DsrSkillMarker
    return ((Test-DsrScoped $m Leaf) -and ([IO.File]::ReadAllText($m).Trim() -ieq (Split-Path $Dir -Leaf)))
}

function Read-DsrScoped([string] $Path) { Assert-DsrInScope $Path; return [IO.File]::ReadAllText($Path) }

function Get-DsrScopedItem([string] $Path) { Assert-DsrInScope $Path -NoFollow; return (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue) }

function Get-DsrScopedChildren([string] $Path, [string] $Filter = '', [switch] $File, [switch] $Directory, [switch] $Quiet) {
    Assert-DsrInScope $Path
    $a = @{ LiteralPath = $Path; Force = $true }
    if ($Filter) { $a.Filter = $Filter }
    if ($File) { $a.File = $true }
    if ($Directory) { $a.Directory = $true }
    if ($Quiet) { $a.ErrorAction = 'SilentlyContinue' }
    return @(Get-ChildItem @a)
}

function New-DsrScopedDir([string] $Path) { Assert-DsrInScope $Path; New-Item -ItemType Directory -Path $Path -Force | Out-Null }

function New-DsrScopedJunction([string] $Path, [string] $Target) { Assert-DsrInScope $Path; New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null }

function Remove-DsrScoped([string] $Path, [switch] $Recurse, [switch] $Link) {
    Assert-DsrInScope $Path -NoFollow:$Link
    if ($Link) { [IO.Directory]::Delete($Path) }
    elseif ($Recurse) { Remove-Item -LiteralPath $Path -Recurse -Force }
    else { Remove-Item -LiteralPath $Path }
}

function Write-DsrScoped([string] $Path, [string] $Text, [switch] $NoBackup) {
    Assert-DsrInScope $Path
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not $NoBackup -and (Test-Path -LiteralPath $Path)) { Copy-Item -LiteralPath $Path -Destination ("{0}.{1:yyyyMMdd-HHmmss-fff}.bak" -f $Path, (Get-Date)) -Force }
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Get-DsrStateFile([string] $HomePath) {
    if (Test-DsrDefaultHome $HomePath) { return ((Get-DsrDefaultHome) + '.json') }
    return (Join-Path $HomePath '.claude.json')
}

function Read-DsrIdentity([string] $HomePath) {
    # Which account a home is logged in to, from oauthAccount in its state file.
    # Status: ok | no-state-file | unreadable | no-login
    $file = Get-DsrStateFile $HomePath
    $out = [pscustomobject]@{ Status = ''; File = $file; Email = ''; Org = ''; OrgName = '' }
    if (-not (Test-DsrScoped $file)) { $out.Status = 'no-state-file'; return $out }
    try { $j = Read-DsrScoped $file | ConvertFrom-Json } catch { $out.Status = 'unreadable'; return $out }
    if ($null -eq $j -or -not $j.PSObject.Properties['oauthAccount'] -or -not $j.oauthAccount) { $out.Status = 'no-login'; return $out }
    $out.Email = [string]$j.oauthAccount.emailAddress
    $out.Org = [string]$j.oauthAccount.organizationUuid
    $out.OrgName = [string]$j.oauthAccount.organizationName
    $out.Status = 'ok'
    return $out
}

function Test-DsrIdentityMatches($Entry, $Identity) {
    # $true / $false, or $null when the entry sets no expectation.
    if (-not $Entry.ExpectEmail -and -not $Entry.ExpectOrg) { return $null }
    if ($Identity.Status -ne 'ok') { return $false }
    if ($Entry.ExpectEmail -and -not [string]::Equals($Entry.ExpectEmail, $Identity.Email, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if ($Entry.ExpectOrg -and -not [string]::Equals($Entry.ExpectOrg, $Identity.Org, [StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $true
}

function Get-DsrExpectText($Entry) { return (@($Entry.ExpectEmail, $Entry.ExpectOrg | Where-Object { $_ }) -join ' / ') }

$script:DsrProviderVars = @('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX')
$script:DsrProviderCodes = @('apiKeySet', 'authTokenSet', 'baseUrlSet', 'bedrockSet', 'vertexSet')

# The problems that would send a launch to the wrong account or terms, as {Code, Message}; none means launchable.
# No override here: an enterprise seat's caller decides what a problem means. A home that isn't logged in yet is no problem.
function Test-DsrLaunchable($Entry) {
    $problems = New-Object System.Collections.Generic.List[object]
    $id = Read-DsrIdentity $Entry.Home
    if ($id.Status -eq 'ok' -and (Test-DsrIdentityMatches $Entry $id) -eq $false) { $problems.Add([pscustomobject]@{ Code = 'loginMismatch'; Message = "$($Entry.Home) is logged in as $($id.Email), expected $(Get-DsrExpectText $Entry). Run /logout, then /login." }) }
    $homeEnv = @{}
    $settingsFile = Join-Path $Entry.Home 'settings.json'
    if (Test-Path -LiteralPath $settingsFile) {
        try { $se = ([IO.File]::ReadAllText($settingsFile) | ConvertFrom-Json -AsHashtable).env; if ($se) { $homeEnv = $se } } catch { }
    }
    for ($i = 0; $i -lt $script:DsrProviderVars.Count; $i++) {
        $v = $script:DsrProviderVars[$i]
        $where = @()
        if ([Environment]::GetEnvironmentVariable($v)) { $where += 'this shell' }
        if ($homeEnv.Contains($v) -and $homeEnv[$v]) { $where += "$settingsFile env" }
        if ($where) { $problems.Add([pscustomobject]@{ Code = $script:DsrProviderCodes[$i]; Message = "$v is set in $($where -join ' and '); requests may not go to '$($Entry.Key)'s subscription login." }) }
    }
    return $problems.ToArray()
}

# What cc launches: $env:CLAUDE_BIN when set, else `claude` on PATH. $null when neither.
function Get-DsrClaudeBin {
    if ($env:CLAUDE_BIN) { return $env:CLAUDE_BIN }
    return Get-Command claude -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
}

# Resolves the binary cc launches (Get-DsrClaudeBin), through an npm .cmd shim, to the real claude.exe and reads its version.
# Never throws: Problem says why Path or Version is empty, and BelowMin is $true when Version is under $MinVersion.
# A pre-release (2.1.314-beta.1) is below its own release; Text is the version as read, label included.
function Get-DsrClaudeExe([string] $MinVersion = '') {
    $r = [pscustomobject]@{ Shim = $null; Path = $null; Version = $null; Text = $null; BelowMin = $false; Problem = $null }
    try {
        $bin = Get-DsrClaudeBin
        if (-not $bin) { $r.Problem = 'claude not found on PATH'; return $r }
        if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) {
            $found = Get-Command $bin -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source
            if ($found) { $bin = $found }
        }
        if (-not (Test-Path -LiteralPath $bin -PathType Leaf)) { $r.Problem = "CLAUDE_BIN names no file: $bin"; return $r }
        $r.Shim = $bin
        $exe = if ($bin -match '\.exe$') { $bin } else { Join-Path (Split-Path $bin -Parent) 'node_modules\@anthropic-ai\claude-code\bin\claude.exe' }
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { $r.Problem = "no claude.exe behind $bin"; return $r }
        $r.Path = $exe
        $pkg = Join-Path (Split-Path $exe -Parent) '..\package.json'
        $text = ''
        if ($bin -notmatch '\.exe$' -and (Test-Path -LiteralPath $pkg -PathType Leaf)) { $text = [string](([IO.File]::ReadAllText($pkg) | ConvertFrom-Json).version) }
        else {
            $psi = [Diagnostics.ProcessStartInfo]::new($exe); $psi.ArgumentList.Add('--version')
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
            $p = [Diagnostics.Process]::Start($psi)
            $out = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
            if ($p.WaitForExit(10000)) { $text = $out.Result } else { $p.Kill(); $r.Problem = "$exe --version did not answer" }
        }
        $m = [regex]::Match($text, '\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?')
        if (-not $m.Success) { if (-not $r.Problem) { $r.Problem = "couldn't read a version for $exe" }; return $r }
        $r.Text = $m.Value
        $r.Version = [version]($m.Value -replace '-.*$', '')
        if ($MinVersion -and ($r.Version -lt [version]$MinVersion -or ($m.Groups[1].Success -and $r.Version -eq [version]$MinVersion))) { $r.BelowMin = $true }
    } catch { $r.Problem = $_.Exception.Message }
    return $r
}

function Get-DsrDeniedPaths($Reg, $Entry) {
    # What a home must not read or edit, as @{ Path; IsFile; EditOnly }.
    #   The firm: enterprise-seat client roots, every client's home, edits to product homes, and
    #   product logins. It reads products, and their homes' memory, in full.
    #   A client or product: every other client's and product's root and home, the hub, and the
    #   firm home and state file. A client reading a product (Test-DsrProductReadable) instead
    #   gets Edit denied on its root and Read denied on everything outside clientRead.
    #   An enterprise client's own home: Edit-only on dossier-gui\bin, trusted.json, accepted-registry.json and accepted\.
    #   Every home: Edit-only on the registry, except a firm-account home when agentsEditRegistry is
    #   on (an enterprise home keeps it); every home but the firm's: Edit-only on the roster folder.
    $out = New-Object System.Collections.Generic.List[object]
    function Add([string] $Path, [bool] $IsFile = $false, [bool] $EditOnly = $false) { $out.Add(@{ Path = $Path; IsFile = $IsFile; EditOnly = $EditOnly }) }
    if ($Entry.Seat -eq 'enterprise' -or -not $Reg.AgentsEditRegistry) { Add $Reg.Path $true $true }
    if ($Entry.Kind -ne 'firm' -and $Reg.Agents) { Add $Reg.Agents.Source $false $true }
    if ($Entry.Seat -eq 'enterprise') {
        $pin = Get-DsrPinDir $Entry
        Add (Join-Path $pin 'bin') $false $true; Add (Join-Path $pin 'trusted.json') $true $true; Add (Join-Path $pin 'accepted-registry.json') $true $true; Add (Join-Path $pin 'accepted') $false $true
    }
    foreach ($e in $Reg.Entries) {
        if ($e.Key -eq $Entry.Key) { continue }
        if ($e.Kind -eq 'firm') {
            Add $e.HubRoot; Add $e.Home; Add (Get-DsrStateFile $e.Home) $true
        } elseif ($e.Kind -eq 'client') {
            if ($Entry.Kind -ne 'firm' -or $e.Seat -eq 'enterprise') { foreach ($r in $e.Roots) { Add $r } }
            Add $e.Home
        } elseif ($Entry.Kind -eq 'firm') {
            Add $e.Home $false $true
            Add (Join-Path $e.Home '.credentials.json') $true; Add (Get-DsrStateFile $e.Home) $true
        } else {
            Add $e.Home
            if (Test-DsrProductReadable $Entry $e) {
                Add $e.Roots[0] $false $true
                foreach ($d in (Get-DsrProductReadDenies $e)) { $out.Add($d) }
            } else { Add $e.Roots[0] }
        }
    }
    return $out.ToArray()
}

function Get-DsrDenyRules($Reg, $Entry) {
    return @(foreach ($d in (Get-DsrDeniedPaths $Reg $Entry)) {
        $p = ConvertTo-DsrRulePath $d.Path
        if (-not $d.IsFile) { $p += '/**' }
        if (-not $d.EditOnly) { "Read($p)" }
        "Edit($p)"
    })
}

function Get-DsrReadableRoots($Reg, $Entry) {
    # Extra folders a home may read without --add-dir. The firm: no-seat clients, every product
    # root and every product home's memory. A client: the clientRead paths of products it may
    # read that exist. A product: none.
    if ($Entry.Kind -eq 'firm') {
        return @(
            @($Reg.Entries | Where-Object { $_.Seat -eq 'none' } | ForEach-Object { $_.Roots })
            foreach ($p in (Get-DsrProducts $Reg)) { $p.Roots[0]; Join-Path $p.Home 'projects' }
        )
    }
    if ($Entry.Kind -ne 'client') { return @() }
    return @(foreach ($p in (Get-DsrProducts $Reg)) {
        if (Test-DsrProductReadable $Entry $p) { Get-DsrClientReadPaths $p | Where-Object { Test-DsrScoped $_ } }
    })
}

function Get-DsrGuardCommand { return 'pwsh -NoProfile -File "' + $script:DsrGuardScript.Replace('\', '/') + '"' }

function Get-DsrShellGuardCommand { return 'pwsh -NoProfile -File "' + $script:DsrShellGuardScript.Replace('\', '/') + '"' }

function Test-DsrHooked($Settings, [string] $Event, [string] $Script, [string[]] $Tools = @()) {
    if (-not $Settings -or -not $Settings.hooks -or -not $Settings.hooks.$Event) { return $false }
    foreach ($g in @($Settings.hooks.$Event)) {
        # Claude Code's matcher: empty or * matches everything; only letters, digits, _, -, spaces, ,
        # and | is an exact name or list split on | or ,; anything else is a case-sensitive regex.
        $m = [string]$g.matcher
        $uncovered = @($Tools | Where-Object {
            if ($m -eq '' -or $m -eq '*') { return $false }
            if ($m -cmatch '^[A-Za-z0-9_ ,|-]+$') { return $_ -cnotin ($m -split '\s*[|,]\s*') }
            try { return $_ -cnotmatch $m } catch { return $true }
        })
        if ($uncovered.Count) { continue }
        foreach ($h in @($g.hooks)) { if ([string]$h.command -like "*$Script*") { return $true } }
    }
    return $false
}
