# Sync-Dossier.ps1 - make the machine match ~/.dossier.json. Shows the plan; -Apply does it.
#
#   pwsh -File Sync-Dossier.ps1           # dry run
#   pwsh -File Sync-Dossier.ps1 -Apply
#
# For every entry it ensures:
#   - its roots and home exist
#   - its home's settings.json has the dossier guard SessionStart hook, the shell guard PreToolUse
#     hook for Bash and PowerShell, Read/Edit deny rules for what it must not see
#     (Get-DsrDeniedPaths), and additionalDirectories (Get-DsrReadableRoots). A client based on a
#     product gets Read denied on everything in the product outside clientRead, listed from
#     disk, so rerun Sync after a product's folders change. Also the registry's shared
#     permissions.allow rules, unless the entry sets sharedPermissions: false. Only rules this
#     script added before (tracked in <home>\dossier.managed.json) are ever removed; a shared
#     rule the home already had stays the user's. Ask rules it added before shared ask rules
#     were retired are removed. The entry's own permissions { allow, ask, deny } go to that
#     home only and are tracked the same way. Every home also gets Edit-only denies on the
#     registry (not a firm-account home when agentsEditRegistry is true) and, outside the
#     firm home, on the roster folder.
#   - its home's settings.json has the console's four async GUI hooks (SessionStart, SubagentStart,
#     SubagentStop, Notification) when gui is enabled for it and <home>\dossier-gui\bin\dossier-gui-hook.ps1
#     exists; they are removed when either stops being true. Recorded as guiHooks in dossier.managed.json.
#   - its home's settings.json has the dossier-statusline.ps1 status line (unless the home has
#     a statusLine of its own) and subagentPromptCacheTtl "1h" (unless the home set its own).
#   - its home's CLAUDE.md is the personal rules file, if the registry names one. A CLAUDE.md
#     this script didn't write is left alone and reported.
#   - a home whose agents include the ops role gets the dossier-ops skill (skills\dossier-ops, written
#     file by file, SKILL.md marked as dossier's) and two hooks running dossier-opsend.ps1: SessionEnd
#     (stops the services the skill started) and SessionStart (reports ones a crashed session left).
#     A home that loses the role loses the hooks and the skill.
#   - the firm home gets the dossier-sync skill (/dossier-sync), written from
#     skills\dossier-sync with this script's own path filled in. It runs this script with -Scope firm
#     -Apply. Its shell guard also runs on PreSkillShellCommand, so the skill's command is checked too.
#   - every home has an agents folder, created first (empty when the registry has no agents).
#   - client and product homes link the registry's sharedSkills from ~/.claude\skills, and
#     nothing else. An enterprise home gets copies instead, from ~/.claude\skills (from accepted\ when
#     pinned), each with a .dossier-copy marker naming its folder; only a folder whose marker names
#     itself is replaced or removed.
# Plus the hub CLAUDE.md (generated section only) and a CLAUDE.md stub in each client and product
# root that lacks one. Close Claude Code sessions in a home before applying to it.
#
# An enterprise home with <home>\dossier-gui\trusted.json is pinned: all and -Scope <key> skip it, writing
# and reading nothing there, and exit 2, unless Sync runs from <home>\dossier-gui\bin. A pinned run reads
# the agent files, personal rules and shared skills from <home>\dossier-gui\accepted\, never the roster or
# ~/.claude, and refuses (exit 1, nothing written) when accepted\ lacks one it needs. Just before writing it
# hashes the registry (as parsed at start), the product listing and the product repo heads and refuses on any
# difference from trusted.json's "inputs".
#
# Inside a Claude session (Test-DsrInsideClaude) nothing is written into an enterprise-seat
# entry's home or root: those steps print as skipped, and Sync exits 2. Run it from your own
# terminal to apply them.
#
# -Scope picks what a run may touch: all (the default), firm (every entry that isn't an
# enterprise seat, plus the hub table; enterprise entries are listed, never read), or one entry's
# key. Only all and firm write the hub's engagement table. A run never reads, lists or writes a
# path outside its scope.
#
# -Json prints the plan as the only stdout, {scope, planHash, steps, outOfScope, skipped}; the text
# goes to stderr and exit codes are unchanged. Dry run, it is the plan; with -Apply, what was
# applied. planHash covers each step's entry, action and path plus a digest of what it would write
# (file bytes, link target), so a change to what -Apply would write changes it. -Apply -PlanHash <h>
# plans once, refuses, writing nothing, if that plan's hash isn't h, then runs those same steps:
# nothing is read or planned again in between. A home that doesn't exist yet is planned as an
# empty one, so one preview and one apply set it up.
#
# Import-Dossier passes -Registry (the registry it already read) and -ExtraSteps (its clone steps,
# hashed with the plan).

param([switch] $Apply, [string] $Scope = 'all', [switch] $Json, [string] $PlanHash = '', $Registry = $null, [object[]] $ExtraSteps = @())
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Dossier.Common.ps1"
if (-not (Test-DsrPowerShell7)) { Write-DsrErr 'Sync-Dossier needs PowerShell 7 (pwsh).'; exit 1 }
if ($PlanHash -and -not $Apply) { Write-DsrErr '-PlanHash goes with -Apply: it checks the plan before writing.'; exit 1 }
if ($Json) { function Write-Host { [Console]::Error.WriteLine("$args") } }

try { $reg = if ($Registry) { $Registry } else { Read-DsrRegistry -Scope $Scope }; $scopeEntries = @(Get-DsrScopeEntries $reg $Scope); Set-DsrScope $reg $Scope } catch { Write-DsrErr $_.Exception.Message; exit 1 }
$refusal = Get-DsrPinRunRefusal $reg $Scope $PSScriptRoot; if ($refusal) { Write-DsrErr $refusal; exit 1 }
$script:defer = [bool]$PlanHash
$script:todo = @()
$templates = Join-Path (Split-Path $PSScriptRoot -Parent) 'templates'
$script:inside = Test-DsrInsideClaude
$script:pinnedKeys = @()
$script:pinRun = Enter-DsrPinRun $reg $Scope $PSScriptRoot
if ($script:pinRun) {
    $script:defer = $true
    if (-not (Test-DsrScoped (Get-DsrAcceptedDir $script:pinRun) Container)) {
        Write-DsrErr "Refused: '$($script:pinRun.Key)' has trusted.json but no accepted\ folder in $(Get-DsrPinDir $script:pinRun). Nothing was written."; exit 1
    }
    $missing = @(Get-DsrAcceptedMissing $reg $script:pinRun)
    if ($missing.Count) { Write-DsrErr "Refused: accepted\ in $(Get-DsrPinDir $script:pinRun) lacks $($missing -join ', '). Nothing was written; accept the inputs in the enterprise pane."; exit 1 }
}

function Skip([string] $Action, [string] $Path, [string] $Reason) {
    $script:skips += [ordered]@{ entry = $script:entryKey; action = $Action; path = $Path; reason = $Reason }
}

function Step([string] $What, [scriptblock] $Do, [string] $Path, $Content = $null) {
    $action = ($What -split ' ', 2)[0]
    if ($script:blocked) { $script:skipped += $script:entryKey; Skip $action $Path 'enterprise seat, Claude session'; Write-Host "  skip  $What (enterprise seat, Claude session)"; return }
    $script:changes++
    $digest = if ($null -eq $Content) { '' } else { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Content))).ToLowerInvariant() }
    $script:steps += [ordered]@{ entry = $script:entryKey; action = $action; path = $Path; digest = $digest }
    if ($script:defer) {
        # The step runs later in Sync's own session state; the caller's variables are locals of that run, so none can shadow Step's.
        $vars = @(Get-Variable -Scope 1 | Where-Object { $_.Options -eq 'None' -and $_.Name -cnotin 'args', 'input', '_', 'PSItem', 'this', 'MyInvocation', 'PSBoundParameters', 'PSCmdlet', '?', 'null', 'true', 'false', 'PSCommandPath', 'PSScriptRoot' } | ForEach-Object { [psvariable]::new($_.Name, $_.Value) })
        $script:todo += [pscustomobject]@{ What = $What; Do = $Do; Vars = $vars }
        Write-Host "  plan  $What"
    } elseif ($Apply) { & $Do; Write-Host "  done  $What" } else { Write-Host "  plan  $What" }
}

function Expand-Template([string] $Name, $Entry) {
    $t = (Read-DsrScoped (Join-Path $templates $Name))
    if ($Entry) {
        $t = $t.Replace('{{name}}', $Entry.Name).Replace('{{key}}', $Entry.Key).Replace('{{seat}}', $Entry.Seat)
        $t = $t.Replace('{{home}}', $Entry.Home).Replace('{{expectEmail}}', (Get-DsrExpectText $Entry))
        $t = $t.Replace('{{products}}', ($script:ProductsBegin + "`n" + (Get-ClientProductsSection $Entry) + $script:ProductsEnd + "`n`n"))
    }
    return $t
}

$script:ProductsBegin = '<!-- BEGIN GENERATED: Sync-Dossier products -->'
$script:ProductsEnd = '<!-- END GENERATED: Sync-Dossier products -->'

function Get-ClientProductsSection($Entry) {
    $based = @(Get-DsrProducts $reg | Where-Object { $_.Key -cin $Entry.BasedOn })
    if (-not $based.Count) { return '' }
    $list = ($based | ForEach-Object {
        $p = $_
        $paths = if (Test-DsrProductReadable $Entry $p) { (Get-DsrClientReadPaths $p | ForEach-Object { "``$_``" }) -join ', ' } else { 'nothing readable from this home yet' }
        $forks = @($Entry.Repos | Where-Object { $_.From -and $_.From.Product -ceq $p.Key } | ForEach-Object { "`n  - Repo ``$($_.Dir)`` is a fork of ``$(Join-Path $p.Roots[0] $_.From.Repo)``" })
        "- $($p.Name): $paths$($forks -join '')"
    }) -join "`n"
    return "## Products`n`nBuilt on these firm products. Only the paths listed are readable from this home, and none are editable. The session-start note and the dossier-product skill say how far each fork is behind.`n`n$list`n`nIf something here looks worth promoting back into a product, describe it to the user as a candidate and stop. Never copy this client's code, memory or tickets toward a product.`n"
}

function Sync-ClientProductsMd($Entry) {
    $file = Join-Path $Entry.Roots[0] 'CLAUDE.md'
    if (-not (Test-DsrScoped $file)) { return }
    $cur = (Read-DsrScoped $file)
    $i = $cur.IndexOf($script:ProductsBegin); $j = $cur.IndexOf($script:ProductsEnd)
    if ($i -lt 0 -or $j -lt $i) {
        if ($Entry.BasedOn.Count) { Skip 'write' $file 'no products markers'; Write-Host "  note  $file has no products markers; add $($script:ProductsBegin) and $($script:ProductsEnd) to keep its Products section current" }
        return
    }
    $next = $cur.Substring(0, $i + $script:ProductsBegin.Length) + "`n" + (Get-ClientProductsSection $Entry) + $cur.Substring($j)
    if ($next -ne $cur) { Step "write Products section in $file" { Write-DsrScoped $file $next } $file -Content $next }
}

$script:status = @{}
function Sync-ProductStatus($Entry) {
    $file = Get-DsrStatusFile $Entry
    if (-not $Entry.BasedOn.Count) {
        if (Test-DsrScoped $file) { Step "remove $file (no longer based on a product)" { Remove-DsrScoped $file } $file }
        return
    }
    # Working this out reads the client's repos; for an enterprise seat that happens only outside
    # a Claude session.
    if ($Entry.Seat -eq 'enterprise' -and $script:inside) { $script:skipped += $Entry.Key; Skip 'write' $file 'enterprise seat, Claude session'; Write-Host "  skip  product status for '$($Entry.Key)': an enterprise client's repos are read only from your own terminal"; return }
    $data = @(Get-DsrProductStatus $reg $Entry)
    $script:status[$Entry.Key] = $data
    $text = [ordered]@{ syncedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm'); products = $data } | ConvertTo-Json -Depth 10
    $stamp = '"syncedAt": "[^"]*"'
    if ((Test-DsrScoped $file) -and ((Read-DsrScoped $file) -replace $stamp, '') -eq ($text -replace $stamp, '')) { return }
    Step "write $file (product status)" { Write-DsrScoped $file $text -NoBackup } $file -Content ($text -replace $stamp, '')
}

function Sync-Agents($Entry) {
    if (Test-DsrSharesFirmAgents $Entry) { Sync-AgentsLink $Entry; return }
    $dir = Join-Path $Entry.Home 'agents'
    Ensure-Dir $dir
    $want = @(Get-DsrEntryAgents $reg $Entry)
    if ($script:pinRun) { foreach ($a in $want) { $a.Source = Join-Path (Get-DsrAcceptedDir $Entry) "agents\$($a.Name).md" } }
    $keep = @()
    foreach ($a in $want) {
        $dst = Join-Path $dir "$($a.Name).md"
        if (-not (Test-DsrScoped $a.Source)) { Skip 'write' $dst "no agent file at $($a.Source)"; Write-Host "  warn  agent '$($a.Name)' for role $($a.Role) has no file at $($a.Source)"; continue }
        $fm = Get-DsrAgentFrontmatter ((Read-DsrScoped $a.Source))
        if ($fm['name'] -cne $a.Name) { Skip 'write' $dst "name in $($a.Source) is '$($fm['name'])', not '$($a.Name)'"; Write-Host "  warn  $($a.Source) says name: '$($fm['name'])', but the registry calls it '$($a.Name)'; skipped"; continue }
        $keep += $dst
        $text = Get-DsrInstalledAgent $a
        if (-not (Test-DsrScoped $dst) -or (Read-DsrScoped $dst) -ne $text) { Step "write $dst ($($a.Role))" { Write-DsrScoped $dst $text -NoBackup } $dst -Content $text }
    }
    if (Test-DsrScoped $dir) {
        foreach ($f in @(Get-DsrScopedChildren $dir -Filter '*.md' -File)) {
            if ($f.FullName -in $keep) { continue }
            $text = Read-DsrScoped $f.FullName
            if ($text.Contains($script:DsrAgentMarker) -and (Get-DsrAgentFrontmatter $text)['name'] -ceq $f.BaseName) {
                Step "remove $($f.FullName) (no longer in this home's roles)" { Remove-DsrScoped $f.FullName } $f.FullName
            }
        }
    }
}

function Sync-AgentsLink($Entry) {
    $dir = Join-Path $Entry.Home 'agents'
    $target = Get-DsrFirmAgentsDir
    $item = Get-DsrScopedItem $dir
    $isOurLink = $item -and $item.LinkType -and (Test-DsrScopedSamePath ([string]@($item.Target)[0]) $target)
    if (-not $reg.Agents) {
        if ($isOurLink) { Step "replace $dir with an empty folder (no agents in the registry)" { Remove-DsrScoped $dir -Link; New-DsrScopedDir $dir } $dir }
        elseif (-not $item) { Ensure-Dir $dir }
        return
    }
    if ($isOurLink) { return }
    if ($item -and $item.LinkType) { Skip 'link' $dir "links to $(@($item.Target)[0]), not $target"; Write-Host "  warn  $dir links to $(@($item.Target)[0]), not $target; left alone"; return }
    if ($item) {
        $files = @(Get-DsrScopedChildren $dir)
        $own = @($files | Where-Object {
            if ($_.PSIsContainer) { return $true }
            $text = Read-DsrScoped $_.FullName
            -not ($text.Contains($script:DsrAgentMarker) -and (Get-DsrAgentFrontmatter $text)['name'] -ceq $_.BaseName)
        })
        if ($own.Count) { Skip 'link' $dir 'has agents of its own'; Write-Host "  warn  $dir has agents of its own ($(($own | ForEach-Object Name) -join ', ')); move them to your roster, then rerun Sync to link it"; return }
        Step "replace $dir with a link to $target" {
            foreach ($f in $files) { Remove-DsrScoped $f.FullName }
            Remove-DsrScoped $dir -Link
            New-DsrScopedDir $target
            New-DsrScopedJunction $dir $target
        } $dir -Content $target
        return
    }
    Step "link $dir -> $target" {
        New-DsrScopedDir $target
        New-DsrScopedJunction $dir $target
    } $dir -Content $target
}

$script:SkillName = 'dossier-product'
function Sync-ProductSkill($Entry) {
    $src = Join-Path (Split-Path $PSScriptRoot -Parent) "skills\$($script:SkillName)\SKILL.md"
    $dir = Join-Path $Entry.Home "skills\$($script:SkillName)"
    $dst = Join-Path $dir 'SKILL.md'
    $want = (Read-DsrScoped $src)
    if ($Entry.BasedOn.Count) {
        if (-not (Test-DsrScoped $dst) -or (Read-DsrScoped $dst) -ne $want) { Step "write $dst" { Write-DsrScoped $dst $want -NoBackup } $dst -Content $want }
    } elseif ((Test-DsrScoped $dst) -and (Read-DsrScoped $dst).Contains($script:DsrManagedMarker)) {
        Step "remove $dir (no longer based on a product)" { Remove-DsrScoped $dir -Recurse } $dir
    }
}

$script:OpsSkillName = 'dossier-ops'
function Test-EntryHasOps($Entry) { return [bool]@(Get-DsrEntryAgents $reg $Entry | Where-Object Role -eq 'ops').Count }

function Sync-OpsSkill($Entry) {
    $src = Join-Path (Split-Path $PSScriptRoot -Parent) "skills\$($script:OpsSkillName)"
    $dir = Join-Path $Entry.Home "skills\$($script:OpsSkillName)"
    if (Test-EntryHasOps $Entry) {
        foreach ($f in @(Get-DsrScopedChildren $src -File)) {
            $dst = Join-Path $dir $f.Name
            $want = (Read-DsrScoped $f.FullName)
            if (-not (Test-DsrScoped $dst) -or (Read-DsrScoped $dst) -ne $want) { Step "write $dst" { Write-DsrScoped $dst $want -NoBackup } $dst -Content $want }
        }
    } elseif ((Test-DsrScoped (Join-Path $dir 'SKILL.md')) -and (Read-DsrScoped (Join-Path $dir 'SKILL.md')).Contains($script:DsrManagedMarker)) {
        Step "remove $dir (no ops agent in this home)" { Remove-DsrScoped $dir -Recurse } $dir
    }
}

$script:SyncSkillName = 'dossier-sync'
function Sync-SyncSkill($Entry) {
    $dst = Join-Path $Entry.Home "skills\$($script:SyncSkillName)\SKILL.md"
    if ($Entry.Kind -ne 'firm') {
        if ((Test-DsrScoped $dst) -and (Read-DsrScoped $dst).Contains($script:DsrManagedMarker)) {
            Step "remove $(Split-Path $dst -Parent) (not the firm home)" { Remove-DsrScoped (Split-Path $dst -Parent) -Recurse } (Split-Path $dst -Parent)
        }
        return
    }
    $src = Join-Path (Split-Path $PSScriptRoot -Parent) "skills\$($script:SyncSkillName)\SKILL.md"
    $syncScript = (Join-Path $PSScriptRoot 'Sync-Dossier.ps1').Replace('\', '/')
    $want = (Read-DsrScoped $src).Replace('{{sync-command}}', "pwsh -NoProfile -File `"$syncScript`" -Scope firm -Apply")
    if (-not (Test-DsrScoped $dst) -or (Read-DsrScoped $dst) -ne $want) { Step "write $dst" { Write-DsrScoped $dst $want -NoBackup } $dst -Content $want }
}

function Set-OpsHook($Groups, [bool] $Want, [string] $Command, [string] $Matcher, [int] $Timeout = 0, [string] $Marker = 'dossier-opsend.ps1', [bool] $Async = $false) {
    $out = @(); $has = $false
    foreach ($g in @($Groups)) {
        $hooks = @($g.hooks | Where-Object { $null -ne $_ })
        $ours = @($hooks | Where-Object { [string]$_.command -like "*$Marker*" })
        if (-not $ours.Count) { $out += $g; continue }
        if (-not $Want) {
            $rest = @($hooks | Where-Object { $_ -notin $ours })
            if ($rest.Count) { $g.hooks = $rest; $out += $g }
            continue
        }
        $has = $true
        foreach ($h in $ours) { $h.command = $Command; if ($Timeout) { $h.timeout = $Timeout }; if ($Async) { $h.async = $true } }
        if ($Matcher) { $g.matcher = $Matcher } elseif ($g.Contains('matcher')) { $g.Remove('matcher') }
        $out += $g
    }
    if ($Want -and -not $has) {
        $h = [ordered]@{ type = 'command'; command = $Command }
        if ($Timeout) { $h.timeout = $Timeout }
        if ($Async) { $h.async = $true }
        $g = [ordered]@{}
        if ($Matcher) { $g.matcher = $Matcher }
        $g.hooks = @($h)
        $out += $g
    }
    return , $out
}

function Ensure-Dir([string] $Path) {
    if (-not (Test-DsrScoped $Path)) { Step "create $Path" { New-DsrScopedDir $Path } $Path }
}

function Sync-Settings($Entry) {
    $file = Join-Path $Entry.Home 'settings.json'
    $managedFile = Join-Path $Entry.Home 'dossier.managed.json'
    $s = [ordered]@{}
    if (Test-DsrScoped $file) { $s = (Read-DsrScoped $file) | ConvertFrom-Json -AsHashtable }
    if ($null -eq $s) { $s = [ordered]@{} }
    $before = $s | ConvertTo-Json -Depth 32
    $old = @{ deny = @(); additionalDirectories = @(); allow = @(); ask = @() }
    if (Test-DsrScoped $managedFile) {
        $m = (Read-DsrScoped $managedFile) | ConvertFrom-Json -AsHashtable
        if ($m) { foreach ($k in @($old.Keys)) { $old[$k] = @($m[$k] | Where-Object { $_ }) } }
    }

    $computedDeny = @(Get-DsrDenyRules $reg $Entry)
    $deny = @($computedDeny) + @($Entry.Permissions.Deny | Where-Object { $_ -notin $computedDeny } | Select-Object -Unique)
    $dirs = @(Get-DsrReadableRoots $reg $Entry | ForEach-Object { $_.Replace('\', '/') })
    $allow = @()
    if ($Entry.SharedPermissions) { $allow = @($reg.Permissions.Allow) }
    $allow = @($allow) + @($Entry.Permissions.Allow | Where-Object { $_ -notin $allow } | Select-Object -Unique)

    # The lead agent runs as the home's main session through the 'agent' setting. Only an
    # 'agent' value this script set is ever removed.
    $lead = @(Get-DsrEntryAgents $reg $Entry | Where-Object Role -eq 'lead' | ForEach-Object Name) | Select-Object -First 1
    $oldAgent = if (Test-DsrScoped $managedFile) { [string](((Read-DsrScoped $managedFile) | ConvertFrom-Json -AsHashtable).agent) } else { '' }
    if ($lead) { $s.agent = $lead }
    elseif ($oldAgent -and $s.Contains('agent') -and $s.agent -eq $oldAgent) { $s.Remove('agent') }

    if (-not $s.Contains('permissions') -or $null -eq $s.permissions) { $s.permissions = [ordered]@{} }
    $claimed = @{}
    foreach ($pair in @(@('deny', $deny), @('additionalDirectories', $dirs), @('allow', $allow), @('ask', @($Entry.Permissions.Ask | Select-Object -Unique)))) {
        $name = $pair[0]; $want = @($pair[1])
        $cur = @(); if ($s.permissions.Contains($name)) { $cur = @($s.permissions[$name] | Where-Object { $null -ne $_ }) }
        # A shared rule the home already had by hand stays the user's, so Sync never removes it.
        $claimed[$name] = @($want | Where-Object { $_ -in $old[$name] -or $_ -notin $cur })
        $kept = @($cur | Where-Object { $_ -notin $old[$name] -or $_ -in $want })
        $next = @($kept) + @($want | Where-Object { $_ -notin $kept })
        if ($next.Count) { $s.permissions[$name] = $next } elseif ($s.permissions.Contains($name)) { $s.permissions.Remove($name) }
    }
    if ($s.permissions.Count -eq 0) { $s.Remove('permissions') }

    $cmd = Get-DsrGuardCommand
    if (-not $s.Contains('hooks') -or $null -eq $s.hooks) { $s.hooks = [ordered]@{} }
    $groups = @(); if ($s.hooks.Contains('SessionStart')) { $groups = @($s.hooks.SessionStart | Where-Object { $null -ne $_ }) }
    $has = $false
    foreach ($g in $groups) {
        foreach ($h in @($g.hooks)) {
            if ([string]$h.command -like '*dossier-guard.ps1*') {
                $has = $true; $h.command = $cmd
                if ($g.Contains('matcher') -and -not (Test-DsrHooked @{ hooks = @{ SessionStart = @($g) } } 'SessionStart' 'dossier-guard.ps1' @('startup', 'resume', 'fork'))) { $g.Remove('matcher') }
            }
        }
    }
    if (-not $has) { $groups += [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = $cmd }) } }
    $ops = Test-EntryHasOps $Entry
    $opsCmd = 'pwsh -NoProfile -File "' + (Join-Path $PSScriptRoot 'dossier-opsend.ps1').Replace('\', '/') + '"'
    $groups = Set-OpsHook $groups $ops "$opsCmd -On Start" 'startup|resume'
    $guiScript = Join-Path $Entry.Home 'dossier-gui\bin\dossier-gui-hook.ps1'
    $gui = $Entry.Gui.Enabled -and (Test-DsrScoped $guiScript Leaf)
    $guiCmd = 'pwsh -NoProfile -File "' + $guiScript.Replace('\', '/') + '"'
    $groups = Set-OpsHook $groups $gui $guiCmd '' 0 'dossier-gui-hook.ps1' $true
    $s.hooks.SessionStart = $groups
    foreach ($ev in 'SubagentStart', 'SubagentStop', 'Notification') {
        $groups = @(); if ($s.hooks.Contains($ev)) { $groups = @($s.hooks[$ev] | Where-Object { $null -ne $_ }) }
        $groups = Set-OpsHook $groups $gui $guiCmd '' 0 'dossier-gui-hook.ps1' $true
        if ($groups.Count) { $s.hooks[$ev] = $groups } elseif ($s.hooks.Contains($ev)) { $s.hooks.Remove($ev) }
    }

    $groups = @(); if ($s.hooks.Contains('SessionEnd')) { $groups = @($s.hooks.SessionEnd | Where-Object { $null -ne $_ }) }
    $groups = Set-OpsHook $groups $ops "$opsCmd -On End" '' 10
    if ($groups.Count) { $s.hooks.SessionEnd = $groups } elseif ($s.hooks.Contains('SessionEnd')) { $s.hooks.Remove('SessionEnd') }

    $cmd = (Get-DsrShellGuardCommand) + ' -WorkspaceRoot "' + $reg.WorkspaceRoot.Replace('\', '/') + '"'
    $groups = @(); if ($s.hooks.Contains('PreToolUse')) { $groups = @($s.hooks.PreToolUse | Where-Object { $null -ne $_ }) }
    $has = $false
    foreach ($g in $groups) { foreach ($h in @($g.hooks)) { if ([string]$h.command -like '*dossier-shellguard.ps1*') { $has = $true; $h.command = $cmd; $h.onFailure = 'block'; $g.matcher = 'Bash|PowerShell' } } }
    if (-not $has) { $groups += [ordered]@{ matcher = 'Bash|PowerShell'; hooks = @([ordered]@{ type = 'command'; command = $cmd; onFailure = 'block' }) } }
    $s.hooks.PreToolUse = $groups

    $groups = @(); if ($s.hooks.Contains('PreSkillShellCommand')) { $groups = @($s.hooks.PreSkillShellCommand | Where-Object { $null -ne $_ }) }
    $has = $false
    foreach ($g in $groups) { foreach ($h in @($g.hooks)) { if ([string]$h.command -like '*dossier-shellguard.ps1*') { $has = $true; $h.command = $cmd; $h.onFailure = 'block'; $g.matcher = 'Bash|PowerShell' } } }
    if (-not $has) { $groups += [ordered]@{ matcher = 'Bash|PowerShell'; hooks = @([ordered]@{ type = 'command'; command = $cmd; onFailure = 'block' }) } }
    $s.hooks.PreSkillShellCommand = $groups

    # A statusLine whose command isn't dossier-statusline.ps1 is the user's and stays.
    $cmd = 'pwsh -NoProfile -File "' + (Join-Path $PSScriptRoot 'dossier-statusline.ps1').Replace('\', '/') + '"'
    $sl = if ($s.Contains('statusLine')) { $s.statusLine } else { $null }
    $ownStatusLine = $null -eq $sl -or ($sl -is [System.Collections.IDictionary] -and [string]$sl.command -like '*dossier-statusline.ps1*')
    if ($ownStatusLine) { $s.statusLine = [ordered]@{ type = 'command'; command = $cmd; refreshInterval = 30 } }
    else { Skip 'update' $file "statusLine not written by dossier"; Write-Host "  note  $file has a statusLine dossier didn't write; left alone, so limits.json isn't written for this home" }

    # Only a subagentPromptCacheTtl value this script set is ever changed.
    $oldTtl = if (Test-DsrScoped $managedFile) { [string](((Read-DsrScoped $managedFile) | ConvertFrom-Json -AsHashtable).subagentPromptCacheTtl) } else { '' }
    $ownTtl = -not $s.Contains('subagentPromptCacheTtl') -or $null -eq $s.subagentPromptCacheTtl -or ($oldTtl -and $s.subagentPromptCacheTtl -eq $oldTtl)
    if ($ownTtl) { $s.subagentPromptCacheTtl = '1h' }

    $after = $s | ConvertTo-Json -Depth 32
    $m = [ordered]@{ deny = @($computedDeny) + @($claimed.deny | Where-Object { $_ -in $Entry.Permissions.Deny -and $_ -notin $computedDeny }); additionalDirectories = $dirs }
    if ($claimed.allow.Count) { $m.allow = $claimed.allow }
    if ($claimed.ask.Count) { $m.ask = $claimed.ask }
    if ($lead) { $m.agent = $lead }
    if ($ownTtl) { $m.subagentPromptCacheTtl = '1h' }
    if ($gui) { $m.guiHooks = @('SessionStart', 'SubagentStart', 'SubagentStop', 'Notification') }
    $managed = $m | ConvertTo-Json -Depth 4
    $managedNow = if (Test-DsrScoped $managedFile) { (Read-DsrScoped $managedFile) } else { '' }
    if ($after -ne $before) {
        $what = "update $file ($($deny.Count) deny rules, $($dirs.Count) additional dirs, $(if ($allow.Count) { "$($allow.Count) allow rules, " })guard hooks$(if ($gui) { ', GUI hooks' })$(if ($ownStatusLine) { ', status line' })$(if ($lead) { ", main agent $lead" }))"
        Step $what { Write-DsrScoped $file $after } $file -Content $after
    }
    if ($managed -ne $managedNow) { Step "update $managedFile (rules dossier added)" { Write-DsrScoped $managedFile $managed } $managedFile -Content $managed }
}

function Sync-HomeClaudeMd($Entry) {
    if (-not $reg.PersonalRules) { return }
    $file = Join-Path $Entry.Home 'CLAUDE.md'
    $rules = if ($script:pinRun) { Join-Path (Get-DsrAcceptedDir $Entry) 'personal.md' } else { $reg.PersonalRules }
    if (-not (Test-DsrScoped $rules)) { Skip 'write' $file "personal rules file $rules doesn't exist"; Write-Host "  warn  personal rules file $rules doesn't exist; home CLAUDE.md files left alone"; return }
    $want = $script:DsrManagedMarker + "`n<!-- source: $(if ($script:pinRun) { "$rules - changes come in when they are accepted in the enterprise pane" } else { "$($reg.PersonalRules) - edit that, then run Sync-Dossier" }) -->`n`n" + (Read-DsrScoped $rules)
    if (Test-DsrScoped $file) {
        $cur = (Read-DsrScoped $file)
        if ($cur -eq $want) { return }
        if (-not $cur.StartsWith($script:DsrManagedMarker)) { Skip 'write' $file 'not written by dossier'; Write-Host "  skip  $file was not written by dossier; move its content into the personal rules or a client CLAUDE.md, then delete it"; return }
    }
    Step "write $file from personal rules" { Write-DsrScoped $file $want } $file -Content $want
}

function Sync-SharedSkills($Entry) {
    if ($Entry.Kind -eq 'firm') { return }
    $live = Join-Path (Get-DsrDefaultHome) 'skills'
    $src = if ($script:pinRun) { Join-Path (Get-DsrAcceptedDir $Entry) 'skills' } else { $live }
    $dst = Join-Path $Entry.Home 'skills'
    $copies = $Entry.Seat -eq 'enterprise'
    foreach ($name in $reg.SharedSkills) {
        $s = Join-Path $src $name; $d = Join-Path $dst $name
        if (-not (Test-DsrScoped $s)) { Skip 'link' $d "shared skill source $s doesn't exist"; Write-Host "  warn  shared skill $s doesn't exist"; continue }
        if ($copies) {
            $i = Get-DsrScopedItem $d
            if ($i -and -not $i.LinkType -and -not (Test-DsrSkillCopy $d)) { Skip 'copy' $d 'not written by dossier for this folder'; Write-Host "  skip  $d was not written by dossier for this folder; move it away, then run Sync again"; continue }
            $want = Get-DsrScopedTreeHash $s
            if ($i -and -not $i.LinkType -and (Get-DsrScopedTreeHash $d) -ceq $want) { continue }
            Step "copy $s -> $d" {
                if ((Get-DsrScopedTreeHash $s) -cne $want) { throw "$s changed since it was planned; nothing further was written. Preview again." }
                if ($i -and $i.LinkType) { Remove-DsrScoped $d -Link } elseif ($i) { Remove-DsrScoped $d -Recurse }
                New-DsrScopedDir $dst; Copy-DsrScopedTree $s $d
                if ((Get-DsrScopedTreeHash $d) -cne $want) { throw "$d differs from what was planned after the copy ($s changed meanwhile?). Preview again." }
            } $d -Content $want
        }
        elseif (-not (Test-DsrScoped $d)) { Step "link $d -> $s" { New-DsrScopedDir $dst; New-DsrScopedJunction $d $s } $d -Content $s }
    }
    if (Test-DsrScoped $dst) {
        foreach ($i in @(Get-DsrScopedChildren $dst)) {
            if ($i.Name -in $reg.SharedSkills) { continue }
            if ($i.LinkType) {
                $t = [string]@($i.Target)[0]
                if (-not ((Test-DsrUnder $t $src) -or ($script:pinRun -and (Test-DsrUnder $t $live)))) { continue }
                Step "unlink $($i.FullName) (no longer in sharedSkills)" { Remove-DsrScoped $i.FullName -Link } $i.FullName
            } elseif ($copies -and $i.PSIsContainer -and (Test-DsrSkillCopy $i.FullName)) {
                Step "remove $($i.FullName) (no longer in sharedSkills)" { Remove-DsrScoped $i.FullName -Recurse } $i.FullName
            }
        }
    }
}

function Sync-HubClaudeMd {
    $f = Find-DsrFirm $reg
    $file = Join-Path $f.HubRoot 'CLAUDE.md'
    $cur = if (Test-DsrScoped $file) { (Read-DsrScoped $file) } else { Expand-Template 'hub.CLAUDE.md' $null }
    $rows = @('| Key | Client | Seat | Root | Home | Login | Hub access | Contacts | Status |', '|---|---|---|---|---|---|---|---|---|')
    foreach ($e in @($reg.Entries | Where-Object Kind -eq 'client')) {
        $access = if ($e.Seat -eq 'enterprise') { 'metadata only' } else { 'read code' }
        $rows += "| $($e.Key) | $($e.Name) | $($e.Seat) | ``$($e.Roots[0])`` | ``$($e.Home)`` | $(Get-DsrExpectText $e) | $access | $($e.Contacts -join '; ') | $($e.Status) |"
    }
    $products = @(Get-DsrProducts $reg)
    if ($products.Count) {
        $rows += @('', '## Products', '', 'Firm-owned products, each with its own home. The hub reads and edits them and reads their memory. Clients based on one read only its clientRead paths, and never edit it.', '')
        $rows += @('| Key | Product | Root | Home | Login | Client read | Enterprise read | Based on by | Status |', '|---|---|---|---|---|---|---|---|---|')
        foreach ($p in $products) {
            $users = @($reg.Entries | Where-Object { $p.Key -cin $_.BasedOn } | ForEach-Object {
                $c = $_
                if (Test-DsrProductBlocked $c $p) { return "$($c.Key) (blocked: enterprise)" }
                $known = @($script:status[$c.Key] | Where-Object { $_.key -ceq $p.Key } | ForEach-Object { $_.forks })
                $forks = @($c.Repos | Where-Object { $_.From -and $_.From.Product -ceq $p.Key } | ForEach-Object {
                    $f = $_; $s = $known | Where-Object { $_.dir -ceq $f.Dir } | Select-Object -First 1
                    # The hub keeps enterprise clients to metadata: which product repo, not where they are on it.
                    if ($c.Seat -eq 'enterprise' -or -not $s) { "``$($f.Dir)`` from ``$($f.From.Repo)``" }
                    elseif ($s.state -eq 'ok') { "``$($f.Dir)`` @ $($s.base.Substring(0, 7)), $($s.behind) behind" }
                    else { "``$($f.Dir)`` $($s.state)" }
                })
                if ($forks.Count) { "$($c.Key) ($($forks -join '; '))" } else { $c.Key }
            })
            $read = if ($p.ClientRead.Count) { ($p.ClientRead | ForEach-Object { "``$_``" }) -join ', ' } else { 'nothing' }
            $rows += "| $($p.Key) | $($p.Name) | ``$($p.Roots[0])`` | ``$($p.Home)`` | $(Get-DsrExpectText $p) | $read | $(if ($p.EnterpriseRead) { 'yes' } else { 'no' }) | $($users -join ', ') | $($p.Status) |"
        }
    }
    $begin = '<!-- BEGIN GENERATED: Sync-Dossier -->'; $end = '<!-- END GENERATED -->'
    $i = $cur.IndexOf($begin); $j = $cur.IndexOf($end)
    if ($i -lt 0 -or $j -lt $i) { Skip 'write' $file 'no generated-section markers'; Write-Host "  skip  $file has no generated-section markers"; return }
    $next = $cur.Substring(0, $i + $begin.Length) + "`n" + ($rows -join "`n") + "`n" + $cur.Substring($j)
    if (-not (Test-DsrScoped $file) -or $next -ne $cur) { Step "write engagement table in $file" { Write-DsrScoped $file $next } $file -Content $next }
}

function Invoke-Plan {
    $script:changes = 0; $script:blocked = $false; $script:skipped = @(); $script:skips = @(); $script:steps = @(); $script:status = @{}
    Write-Host "Registry: $($reg.Path)$(if (-not $Apply) { '  (dry run; -Apply to make changes)' })$(if ($Scope -ine 'all') { "  scope: $Scope" })"
    foreach ($e in @($reg.Entries | Where-Object { $_.Seat -eq 'enterprise' -and $_.Key -cnotin @($scopeEntries | ForEach-Object Key) })) {
        Write-Host "[$($e.Key)] managed in its own pane; not in scope '$Scope'"
    }
    foreach ($e in $scopeEntries) {
        Write-Host "[$($e.Key)] home $($e.Home)"
        $script:entryKey = $e.Key
        if ((Test-DsrPinned $e) -and -not (Test-DsrPinnedCopy $e $PSScriptRoot)) {
            $bin = Join-Path (Get-DsrPinDir $e) 'bin'
            $script:skipped += $e.Key; $script:pinnedKeys += $e.Key
            Skip 'write' $e.Home 'managed by its pinned copy'
            Write-Host "  skip  $($e.Home) (managed by its pinned copy; run Sync from $bin or the enterprise pane)"
            continue
        }
        $script:blocked = $e.Seat -eq 'enterprise' -and $script:inside
        foreach ($r in $e.Roots) { Ensure-Dir $r }
        Ensure-Dir $e.Home
        if ($script:blocked -and -not (Test-DsrScoped $e.Home)) {
            Skip 'write' $e.Home 'enterprise seat, Claude session'
            Write-Host '  skip  (settings and CLAUDE.md for the new home)'; continue
        }
        Sync-Agents $e
        Sync-Settings $e
        Sync-HomeClaudeMd $e
        Sync-SharedSkills $e
        Sync-OpsSkill $e
        Sync-SyncSkill $e
        if ($e.Kind -ne 'firm') {
            $md = Join-Path $e.Roots[0] 'CLAUDE.md'
            if (-not (Test-DsrScoped $md)) { $t = Expand-Template "$($e.Kind).CLAUDE.md" $e; Step "create $md from template" { Write-DsrScoped $md $t } $md -Content $t }
        }
        if ($e.Kind -eq 'client') {
            Sync-ClientProductsMd $e
            Sync-ProductStatus $e
            Sync-ProductSkill $e
        }
        if ($e.Kind -eq 'product') {
            foreach ($c in @($reg.Entries | Where-Object { Test-DsrProductBlocked $_ $e })) {
                Write-Host "  warn  '$($c.Key)' is based on '$($e.Key)', but it is an enterprise seat and the product doesn't set enterpriseRead; it gets no access"
            }
        }
    }
    $script:blocked = $false
    $script:entryKey = 'hub'
    if ($Scope -ieq 'all' -or $Scope -ieq 'firm') {
        Write-Host '[hub]'
        Sync-HubClaudeMd
    } else {
        Write-Host "[hub] engagement table not written under scope '$Scope'; run Sync-Dossier (all) or -Scope firm"
    }
}

Invoke-Plan
if ($script:pinRun) {
    try { $stale = @(Get-DsrTrustMismatch $reg $script:pinRun) } catch { $stale = @("Refused: trusted.json could not be checked: $($_.Exception.Message)") }
    if ($stale.Count) { foreach ($l in $stale) { Write-DsrErr $l }; Write-DsrErr 'Nothing was written; accept the change in the enterprise pane, then run Sync again.'; exit 1 }
}
if ($PlanHash) {
    $now = Get-DsrPlanHash (@($script:steps) + @($ExtraSteps))
    if ($now -ine $PlanHash) { Write-DsrErr "Refused: the plan changed since it was previewed (hash $now, expected $PlanHash). Nothing was written; preview again."; exit 1 }
}
if ($script:defer -and $Apply) {
    $inj = $env:DOSSIER_TEST_INJECT_AFTER_CHECK
    if ($inj -and (($reg.PersonalRules -and $inj -ceq $reg.PersonalRules) -or ($script:pinRun -and (Test-DsrUnder $inj (Get-DsrAcceptedDir $script:pinRun))))) { Write-DsrScoped $inj ((Read-DsrScoped $inj) + "Injected.`n") -NoBackup }
    foreach ($t in $script:todo) {
        try { $null = $t.Do.InvokeWithContext($null, $t.Vars) } catch { Write-DsrErr "Failed: $($t.What): $($_.Exception.InnerException?.Message ?? $_.Exception.Message)"; exit 1 }
        Write-Host "  done  $($t.What)"
    }
}
if ($Json) {
    $outOfScope = @($reg.Entries | Where-Object { $_.Seat -eq 'enterprise' -and $_.Key -cnotin @($scopeEntries | ForEach-Object Key) } | ForEach-Object Key)
    [ordered]@{ scope = $Scope; planHash = (Get-DsrPlanHash (@($script:steps) + @($ExtraSteps))); steps = @($script:steps | ForEach-Object { [ordered]@{ entry = $_.entry; action = $_.action; path = $_.path } }); outOfScope = $outOfScope; skipped = @($script:skips) } | ConvertTo-Json -Depth 5
}

if ($script:changes -eq 0 -and -not $script:skipped.Count) { Write-Host 'In sync.' }
elseif ($script:changes -and -not $Apply) { Write-Host "$($script:changes) change(s) planned. Run with -Apply." }
foreach ($e in @($scopeEntries | Where-Object { $_.Kind -ne 'firm' -and $_.Key -cnotin $script:pinnedKeys })) {
    if ($Apply -and (Read-DsrIdentity $e.Home).Status -ne 'ok') { Write-Host "Next for '$($e.Key)': cc -a $($e.Key), then /login as $(Get-DsrExpectText $e)." }
}
if ($script:skipped.Count) {
    $sess = @($script:skipped | Where-Object { $_ -cnotin $script:pinnedKeys })
    if ($sess.Count) { Write-Host "$($sess.Count) change(s) skipped for $((@($sess | Select-Object -Unique)) -join ', '): enterprise homes aren't written from a Claude session. Run Sync-Dossier from your own terminal." }
    if ($script:pinnedKeys.Count) { Write-Host "Skipped $(($script:pinnedKeys | Select-Object -Unique) -join ', '): managed by its pinned copy. Run Sync from <home>\dossier-gui\bin or the enterprise pane." }
    exit 2
}
