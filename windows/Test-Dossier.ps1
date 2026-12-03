# Test-Dossier.ps1 - read-only doctor. Exit 0 when nothing is FAIL, 1 otherwise.
#
#   pwsh -File Test-Dossier.ps1 [-Scope all|firm|<entry key>] [-Json]
#
# -Scope limits what the run reads, as in Sync-Dossier: firm checks every entry that isn't an
# enterprise seat and only looks at an enterprise entry's text (its registry paths, and the folders
# above its root); an entry key checks that entry alone. all skips a pinned enterprise home (one line,
# nothing under it read); run from its pinned copy with its key to check it.
#
# -Json prints {scope, findings:[{level, entry, message}]} as the only stdout: one finding for each
# line the text output prints (level ok, WARN or FAIL), entry null when it isn't about one entry.
# The text goes to stderr and the exit code is unchanged. There is no -PlanHash: the doctor writes
# nothing.
#
# FAIL  a home logged in to the wrong account; a home that links into another home; a CLAUDE.md
#       above a client or product root (it would load into every session there); missing deny
#       rules (including product folders added since the last Sync, the registry and the roster,
#       and the entry's own permissions.deny) or guard hooks, or a guard hook whose matcher
#       doesn't cover what it guards; an enterprise root readable from the firm home; one entry's
#       memory or transcripts stored in another entry's home; a client repo forked from a product
#       repo clients can't read in full; an item beside the client roots (also in a client-roots
#       folder outside the workspace), or a folder in a homes folder (the parent of a non-firm
#       home), that no entry registers (firm scope and all; names only, nothing inside a home is
#       read; the firm home, profile, workspace, roots and drive roots are never scanned as such
#       folders, and a home or client root sitting in one gets a WARN).
# WARN  Claude Code older than 2.1.314 (it does not run the shell guard on Monitor commands); a home not logged in yet; missing shared allow rules; a missing or out-of-date status line
#       or subagent cache TTL; other folders under the workspace in no registered root; a former
#       root (formerRoots) still on disk; a shared skill that is still a link in an enterprise
#       home; a marked skill copy in a non-enterprise home with no trusted.json; an enterprise
#       client based on a product that doesn't allow enterprise reads; registered repos not
#       cloned yet; a based-on client with no product status; a fork that shares no commit with
#       its product repo; leftover claude-multi-account-kit wiring.

param([string] $Scope = 'all', [switch] $Json)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Dossier.Common.ps1"
if (-not (Test-DsrPowerShell7)) { Write-DsrErr 'Test-Dossier needs PowerShell 7 (pwsh).'; exit 1 }
if ($Json) { function Write-Host { [Console]::Error.WriteLine("$args") } }

$script:fails = 0
$script:findings = @()
function Report([string] $Level, [string] $Text) {
    if ($Level -eq 'FAIL') { $script:fails++ }
    $m = [regex]::Match($Text, '^\[([^\]]+)\] (.*)$')
    $script:findings += [ordered]@{ level = $Level; entry = $(if ($m.Success) { $m.Groups[1].Value } else { $null }); message = $(if ($m.Success) { $m.Groups[2].Value } else { $Text }) }
    Write-Host ('{0,-5} {1}' -f $Level, $Text)
}
function Write-Findings { if ($Json) { [ordered]@{ scope = $Scope; findings = @($script:findings) } | ConvertTo-Json -Depth 4 } }

try { $reg = Read-DsrRegistry -Scope $Scope; $scopeEntries = @(Get-DsrScopeEntries $reg $Scope); Set-DsrScope $reg $Scope } catch { Report 'FAIL' "registry: $($_.Exception.Message)"; Write-Findings; exit 1 }
$refusal = Get-DsrPinRunRefusal $reg $Scope $PSScriptRoot; if ($refusal) { Report 'FAIL' $refusal; Write-Findings; exit 1 }
$pinRun = Enter-DsrPinRun $reg $Scope $PSScriptRoot
Report 'ok' "registry $($reg.Path): $($reg.Entries.Count) entries$(if ($Scope -ine 'all') { ", scope $Scope" })"
$homes = @($reg.Entries | ForEach-Object Home)
$scopeKeys = @($scopeEntries | ForEach-Object Key)
$outside = @($reg.Entries | Where-Object { $_.Seat -eq 'enterprise' -and $_.Key -cnotin $scopeKeys })
foreach ($o in $outside) { Report 'ok' "[$($o.Key)] managed in its own pane; not in scope '$Scope'" }
if ($Scope -ieq 'all') {
    $pinned = @($scopeEntries | Where-Object { Test-DsrPinned $_ })
    foreach ($p in @($pinned | Where-Object { Test-DsrPinBinLinked $_ })) { Report 'FAIL' "[$($p.Key)] pinned, but $(Get-DsrPinDir $p) or its bin is a link; the pinned copy must be a real folder" }
    foreach ($p in @($pinned | Where-Object { -not (Test-DsrPinBinLinked $_) })) { Report 'ok' "[$($p.Key)] pinned: managed by its pinned copy, not checked here; run Test from $(Join-Path (Get-DsrPinDir $p) 'bin') with -Scope $($p.Key) or use the enterprise pane" }
    $scopeEntries = @($scopeEntries | Where-Object { $_.Key -cnotin @($pinned | ForEach-Object Key) })
    $scopeKeys = @($scopeEntries | ForEach-Object Key)
}
$wide = $Scope -ieq 'all' -or $Scope -ieq 'firm'
$checked = @(@($scopeEntries) + @(if ($Scope -ieq 'firm') { $outside }))

foreach ($e in $scopeEntries) {
    $tag = "[$($e.Key)]"
    if (-not (Test-DsrScoped $e.Home)) { Report 'FAIL' "$tag home $($e.Home) doesn't exist (Sync-Dossier -Apply)"; continue }

    if ((Test-DsrPinned $e) -and (Test-DsrPinBinLinked $e)) { Report 'FAIL' "$tag pinned, but $(Get-DsrPinDir $e) or its bin is a link; the pinned copy must be a real folder" }
    elseif (Test-DsrPinned $e) {
        if (Test-DsrScoped (Join-Path (Get-DsrPinDir $e) 'accepted') Container) { Report 'ok' "$tag pinned: $(Get-DsrPinDir $e)\trusted.json" }
        else { Report 'FAIL' "$tag pinned (trusted.json) but $(Get-DsrPinDir $e)\accepted is missing; Sync refuses until it exists" }
    }

    $id = Read-DsrIdentity $e.Home
    $match = Test-DsrIdentityMatches $e $id
    if ($id.Status -ne 'ok') { Report 'WARN' "$tag not logged in ($($id.Status)); cc -a $($e.Key), then /login as $(Get-DsrExpectText $e)" }
    elseif ($match -eq $false) { Report 'FAIL' "$tag logged in as $($id.Email) ($($id.OrgName)), expected $(Get-DsrExpectText $e)" }
    elseif ($null -eq $match) { Report 'WARN' "$tag logged in as $($id.Email); no expectEmail/expectOrg, so a wrong login can't be detected" }
    else { Report 'ok' "$tag logged in as $($id.Email) ($($id.OrgName))" }

    foreach ($i in @(Get-DsrScopedChildren $e.Home -Quiet)) {
        if (-not $i.LinkType) { continue }
        $t = [string]@($i.Target)[0]
        if ((Test-DsrSharesFirmAgents $e) -and $i.Name -eq 'agents' -and (Test-DsrScopedSamePath $t(Get-DsrFirmAgentsDir))) { continue }
        foreach ($h in $homes) { if ($h -ne $e.Home -and (Test-DsrUnder $t $h)) { Report 'FAIL' "$tag $($i.FullName) links into another home ($t)" } }
    }

    $settingsFile = Join-Path $e.Home 'settings.json'
    $s = $null
    if (Test-DsrScoped $settingsFile) { try { $s = (Read-DsrScoped $settingsFile) | ConvertFrom-Json -AsHashtable } catch { Report 'FAIL' "$tag $settingsFile doesn't parse" } }
    $deny = @(); if ($s -and $s.permissions -and $s.permissions.deny) { $deny = @($s.permissions.deny) }
    $missing = @(@(Get-DsrDenyRules $reg $e) + @($e.Permissions.Deny) | Where-Object { $_ -notin $deny })
    if ($missing.Count) {
        $changed = @(Get-DsrProducts $reg | Where-Object { $pr = ConvertTo-DsrRulePath $_.Roots[0]; @($missing | Where-Object { $_ -like "Read($pr/*" }).Count } | ForEach-Object Key)
        $hint = if ($changed.Count) { " (product $($changed -join ', ') changed on disk since the last Sync; clients can read the new items until Sync-Dossier -Apply)" } else { '' }
        Report 'FAIL' "$tag missing deny rules: $($missing -join ', ')$hint"
    } else { Report 'ok' "$tag deny rules in place" }
    if ($e.SharedPermissions -and $reg.Permissions.Allow.Count) {
        $allow = @(); if ($s -and $s.permissions -and $s.permissions.allow) { $allow = @($s.permissions.allow) }
        $missingAllow = @($reg.Permissions.Allow | Where-Object { $_ -notin $allow })
        if ($missingAllow.Count) { Report 'WARN' "$tag missing shared allow rules: $($missingAllow -join ', ') (Sync-Dossier -Apply)" }
        else { Report 'ok' "$tag shared allow rules in place" }
    }
    $sessionSources = @('startup', 'resume', 'fork'); $shellTools = @('Bash', 'PowerShell')
    if (-not (Test-DsrHooked $s 'SessionStart' 'dossier-guard.ps1')) { Report 'FAIL' "$tag guard hook not wired in $settingsFile" }
    elseif (-not (Test-DsrHooked $s 'SessionStart' 'dossier-guard.ps1' $sessionSources)) { Report 'FAIL' "$tag guard hook in $settingsFile has a matcher that skips startup, resume or fork, so it doesn't check every session (Sync-Dossier -Apply)" }
    if (-not (Test-DsrHooked $s 'PreToolUse' 'dossier-shellguard.ps1')) { Report 'FAIL' "$tag shell guard hook not wired in $settingsFile" }
    elseif (-not (Test-DsrHooked $s 'PreToolUse' 'dossier-shellguard.ps1' $shellTools)) { Report 'FAIL' "$tag shell guard hook in $settingsFile has a matcher that skips Bash or PowerShell, so those commands go unchecked (Sync-Dossier -Apply)" }
    elseif (-not (Test-DsrHooked $s 'PreToolUse' "dossier-shellguard.ps1`" -WorkspaceRoot `"$($reg.WorkspaceRoot.Replace('\', '/'))`"" $shellTools)) { Report 'WARN' "$tag shell guard hook doesn't pass -WorkspaceRoot $($reg.WorkspaceRoot), so every delete asks (Sync-Dossier -Apply)" }

    $isMap = $s -is [System.Collections.IDictionary]
    $sl = if ($isMap -and $s.Contains('statusLine')) { $s.statusLine } else { $null }
    if ($null -eq $sl) { Report 'WARN' "$tag no statusLine in $settingsFile, so no limits.json for this home (Sync-Dossier -Apply)" }
    elseif ($sl -isnot [System.Collections.IDictionary] -or [string]$sl.command -notlike '*dossier-statusline.ps1*') { Report 'ok' "$tag statusLine is your own; Sync leaves it, and no limits.json is written for this home" }
    elseif ($sl.type -ne 'command' -or $sl.refreshInterval -ne 30) { Report 'WARN' "$tag statusLine in $settingsFile isn't dossier's current form (Sync-Dossier -Apply)" }
    else { Report 'ok' "$tag status line in place" }
    $ttl = if ($isMap -and $s.Contains('subagentPromptCacheTtl')) { $s.subagentPromptCacheTtl } else { $null }
    $tracked = ''
    $managedFile = Join-Path $e.Home 'dossier.managed.json'
    if (Test-DsrScoped $managedFile) { try { $tracked = [string]((Read-DsrScoped $managedFile) | ConvertFrom-Json -AsHashtable).subagentPromptCacheTtl } catch { } }
    if ($ttl -ceq '1h') { Report 'ok' "$tag subagent prompt cache TTL is 1h" }
    elseif ($null -eq $ttl) { Report 'WARN' "$tag subagentPromptCacheTtl isn't set in $settingsFile (Sync-Dossier -Apply)" }
    elseif ($tracked -and "$ttl" -eq $tracked) { Report 'WARN' "$tag subagentPromptCacheTtl is '$ttl', not '1h' (Sync-Dossier -Apply)" }
    else { Report 'ok' "$tag subagentPromptCacheTtl is your own value ('$ttl'); Sync leaves it" }

    $agents = @(Get-DsrEntryAgents $reg $e)
    $stale = @()
    if ($reg.Agents -and (Test-DsrSharesFirmAgents $e)) {
        $li = Get-DsrScopedItem (Join-Path $e.Home 'agents')
        if ($li -and $li.LinkType -and (Test-DsrScopedSamePath ([string]@($li.Target)[0]) (Get-DsrFirmAgentsDir))) { Report 'ok' "$tag agents: shared with the firm home" }
        else { Report 'WARN' "$tag agents folder isn't linked to the firm home's (Sync-Dossier -Apply)" }
        $agents = @($agents | Where-Object Role -eq 'lead')
    }
    foreach ($a in @($agents | Where-Object { -not (Test-DsrSharesFirmAgents $e) })) {
        if ($pinRun -and $e.Key -ceq $pinRun.Key) { $a.Source = Join-Path (Get-DsrAcceptedDir $e) "agents\$($a.Name).md" }
        if (-not (Test-DsrScoped $a.Source)) { Report 'WARN' "$tag agent '$($a.Name)' ($($a.Role)) has no file at $($a.Source)"; continue }
        $fm = Get-DsrAgentFrontmatter ((Read-DsrScoped $a.Source))
        if ($fm['name'] -cne $a.Name) { Report 'WARN' "$tag $($a.Source) says name: '$($fm['name'])', not '$($a.Name)'"; continue }
        if ($a.Role -ne 'lead' -and $fm['memory'] -ne 'user') { Report 'WARN' "$tag agent '$($a.Name)' has no 'memory: user', so it keeps no memory in this home" }
        $dst = Join-Path $e.Home "agents\$($a.Name).md"
        if (-not (Test-DsrScoped $dst) -or (Read-DsrScoped $dst) -ne (Get-DsrInstalledAgent $a)) { $stale += $a.Name }
    }
    if ($stale.Count) { Report 'WARN' "$tag agents out of date: $($stale -join ', ') (Sync-Dossier -Apply)" }
    elseif ($agents.Count -and -not (Test-DsrSharesFirmAgents $e)) { Report 'ok' "$tag agents: $(($agents | ForEach-Object { "$($_.Name) ($($_.Role))" }) -join ', ')" }
    $skillsDir = Join-Path $e.Home 'skills'
    if (Test-DsrScoped $skillsDir Container) {
        foreach ($k in @(Get-DsrScopedChildren $skillsDir -Quiet | Where-Object PSIsContainer)) {
            if ($e.Seat -eq 'enterprise') { if ($k.LinkType -and $k.Name -in $reg.SharedSkills) { Report 'WARN' "$tag shared skill $($k.FullName) is a link; an enterprise home keeps copies (Sync-Dossier -Apply)" } }
            elseif (-not $k.LinkType -and (Test-DsrScoped (Join-Path $k.FullName $script:DsrSkillMarker) Leaf) -and -not (Test-DsrScoped (Join-Path (Get-DsrPinDir $e) 'trusted.json') Leaf)) { Report 'WARN' "$tag $($k.FullName) is a dossier copy, but this home has no trusted.json; Sync leaves it alone, so it won't follow its source" }
        }
    }
    $lead = @($agents | Where-Object Role -eq 'lead' | ForEach-Object Name) | Select-Object -First 1
    if ($lead -and (-not $s -or $s.agent -ne $lead)) { Report 'WARN' "$tag main session should run as '$lead', but $settingsFile doesn't set it (Sync-Dossier -Apply)" }
    if ($e.Kind -eq 'firm' -and $s -and $s.permissions -and $s.permissions.additionalDirectories) {
        foreach ($d in @($s.permissions.additionalDirectories)) {
            foreach ($c in @($reg.Entries | Where-Object Seat -eq 'enterprise')) {
                if ((Test-DsrUnder $d $c.Roots[0]) -or (Test-DsrUnder $c.Roots[0] $d)) { Report 'FAIL' "[$($e.Key)] additionalDirectories includes $d, which covers enterprise client '$($c.Key)'" }
            }
        }
    }

    # Memory and transcripts are filed under <home>\projects\<slug of the folder>.
    $proj = Join-Path $e.Home 'projects'
    if (Test-DsrScoped $proj) {
        # Slugs lose the separators, so a folder belongs to the entry with the longest matching
        # slug: acme-labs' folders also start with acme's slug.
        $slugs = @(foreach ($o in $reg.Entries) { foreach ($r in @($o.Roots) + @($o.FormerRoots)) { [pscustomobject]@{ Key = $o.Key; Slug = (Get-DsrProjectSlug $r) } } }) |
            Sort-Object { $_.Slug.Length } -Descending
        $wrong = @{}
        foreach ($d in @(Get-DsrScopedChildren $proj -Directory | ForEach-Object Name)) {
            $hit = $slugs | Where-Object { $d -ieq $_.Slug -or $d.StartsWith("$($_.Slug)-", [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
            if ($hit -and $hit.Key -ne $e.Key) { $wrong[$hit.Key] = 1 + [int]$wrong[$hit.Key] }
        }
        foreach ($k in $wrong.Keys) { Report 'FAIL' "$tag holds $($wrong[$k]) project folder(s) for '$k': its memory or transcripts are in the wrong home" }
    }
}

foreach ($c in @($checked | Where-Object Kind -ne 'firm')) {
    $p = Split-Path $c.Roots[0] -Parent
    while ($p) {
        if (Test-DsrScoped (Join-Path $p 'CLAUDE.md')) { Report 'FAIL' "[$($c.Key)] $p\CLAUDE.md is above the $($c.Kind) root and loads into every session there" }
        $parent = Split-Path $p -Parent
        if (-not $parent -or $parent -eq $p) { break }
        $p = $parent
    }
}

foreach ($p in (Get-DsrProducts $reg)) {
    foreach ($c in @($reg.Entries | Where-Object { Test-DsrProductBlocked $_ $p })) {
        Report 'WARN' "[$($c.Key)] is based on product '$($p.Key)', but it is an enterprise seat and the product doesn't set enterpriseRead; it has no access"
    }
}

foreach ($c in @($checked | Where-Object { $_.Kind -eq 'client' -and $_.BasedOn.Count })) {
    foreach ($r in @($c.Repos | Where-Object From)) {
        $p = Find-DsrEntry $reg $r.From.Product
        if (-not (Test-DsrRepoClientReadable $p $r.From.Repo)) {
            Report 'FAIL' "[$($c.Key)] repo '$($r.Dir)' is a fork of '$($p.Key)/$($r.From.Repo)', but clientRead doesn't cover all of that repo; a fork carries its whole history to the client"
        }
    }
    if ($c.Key -cnotin $scopeKeys) { continue }
    $file = Get-DsrStatusFile $c
    if (-not (Test-DsrScoped $file)) { Report 'WARN' "[$($c.Key)] no product status yet; run Sync-Dossier -Apply$(if ($c.Seat -eq 'enterprise') { ' from your own terminal' })"; continue }
    try { $st = (Read-DsrScoped $file) | ConvertFrom-Json } catch { Report 'WARN' "[$($c.Key)] $file doesn't parse; run Sync-Dossier -Apply"; continue }
    foreach ($f in @($st.products | ForEach-Object { @($_.forks) } | Where-Object { $_ -and $_.state -eq 'no-shared-commit' })) {
        Report 'WARN' "[$($c.Key)] repo '$($f.dir)' is registered as a fork of '$($f.productRepo)', but shares no commit with it (a squashed import, or the wrong repo)"
    }
}

foreach ($o in @($scopeEntries | Where-Object Kind -ne 'firm')) {
    $missing = @($o.Repos | Where-Object { -not (Test-DsrScoped (Join-Path (Join-Path $o.Roots[0] $_.Dir) '.git')) } | ForEach-Object Dir)
    if ($missing.Count) { Report 'WARN' "[$($o.Key)] repos not cloned yet: $($missing -join ', ') (Import-Dossier -Key $($o.Key) -Apply)" }
}

if ($wide -and (Test-DsrScoped $reg.WorkspaceRoot)) {
    $roots = @($reg.Entries | ForEach-Object { $_.Roots })
    $homes = @($reg.Entries | ForEach-Object { $_.Home })
    $former = @($reg.Entries | ForEach-Object { $_.FormerRoots })
    $clientParents = @($reg.Entries | Where-Object Kind -eq 'client' | ForEach-Object { $_.Roots } | ForEach-Object { Split-Path $_ -Parent } | Where-Object { -not [string]::Equals($_, $reg.WorkspaceRoot, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -Unique)
    $loose = @(); $strays = @(); $stale = @(); $closedParents = @()
    $scan = [Collections.Generic.Queue[object]]::new(); $scan.Enqueue(@($reg.WorkspaceRoot, $false))
    $firmHome = ($reg.Entries | Where-Object Kind -eq 'firm' | Select-Object -First 1).Home
    $otherRoots = @($reg.Entries | Where-Object Kind -ne 'client' | ForEach-Object { $_.Roots })
    foreach ($cp in @($clientParents | Where-Object { -not (Test-DsrUnder $_ $reg.WorkspaceRoot) })) {
        $closed = @($firmHome, (Get-DsrUserHome)) | Where-Object { [string]::Equals((Resolve-DsrPath $cp), (Resolve-DsrPath $_), [StringComparison]::OrdinalIgnoreCase) }
        if (-not $closed) { $closed = [string]::Equals([IO.Path]::GetPathRoot($cp), $cp, [StringComparison]::OrdinalIgnoreCase) }
        if (-not $closed) { $closed = (Test-DsrUnder $reg.WorkspaceRoot $cp) -or @($otherRoots | Where-Object { (Test-DsrUnder $_ $cp) -or (Test-DsrUnder $cp $_) }).Count }
        if ($closed) { $closedParents += $cp } else { $scan.Enqueue(@($cp, $true)) }
    }
    while ($scan.Count) {
        $at = $scan.Dequeue(); $outside = $at[1]
        foreach ($i in @(Get-DsrScopedChildren $at[0] -Quiet)) {
            $x = $i.FullName
            if (@($roots | Where-Object { Test-DsrUnder $x $_ }).Count) { continue }
            if (@($homes | Where-Object { [string]::Equals($x, $_, [StringComparison]::OrdinalIgnoreCase) }).Count) { continue }
            if ($i.PSIsContainer -and -not $i.LinkType -and @($roots | Where-Object { Test-DsrUnder $_ $x }).Count) { $scan.Enqueue(@($x, $outside)); continue }
            $rel = if ($outside) { $x } else { [IO.Path]::GetRelativePath($reg.WorkspaceRoot, $x) }
            if (@($former | Where-Object { [string]::Equals($x, $_, [StringComparison]::OrdinalIgnoreCase) }).Count) { $stale += $rel; continue }
            if ($outside -or @($clientParents | Where-Object { [string]::Equals((Split-Path $x -Parent), $_, [StringComparison]::OrdinalIgnoreCase) }).Count) { $strays += $rel } else { $loose += $rel }
        }
    }
    if ($closedParents.Count) { Report 'WARN' "client roots sit in $(($closedParents | Select-Object -First 12) -join ', '), which is or holds the firm home, the profile, a drive root, the workspace or a root of another kind; that folder is not scanned for items beside the client roots" }
    if ($strays.Count) { Report 'FAIL' "$($strays.Count) item(s) beside the client roots in no registered root (a removed entry's leftover root?): $(($strays | Select-Object -First 12) -join ', ')$(if ($strays.Count -gt 12) { ', ...' })" }
    if ($stale.Count) { Report 'WARN' "$($stale.Count) former root(s) still exist: $(($stale | Select-Object -First 12) -join ', ')$(if ($stale.Count -gt 12) { ', ...' })" }
    if ($loose.Count) { Report 'WARN' "$($loose.Count) item(s) under $($reg.WorkspaceRoot) in no registered root (run in the firm home): $(($loose | Select-Object -First 12) -join ', ')$(if ($loose.Count -gt 12) { ', ...' })" }
}

if ($wide) {
    $firmHome = ($reg.Entries | Where-Object Kind -eq 'firm' | Select-Object -First 1).Home
    $roots = @($reg.Entries | ForEach-Object { $_.Roots })
    # A homes folder in one form, so a junction and its target are one folder: its real path, unless a hop on the way
    # leaves the scope (then the text). Only the folder itself is resolved, never anything inside a home.
    $formOf = @{}
    function Get-HomesFolderForm([string] $Dir) {
        if (-not $formOf.ContainsKey($Dir)) {
            $real = if (Test-DsrLinkHopsInScope $Dir) { Resolve-DsrRealPath $Dir } else { $null }
            $formOf[$Dir] = if ($real -and (Test-DsrInScope $real)) { $real } else { Resolve-DsrPath $Dir }
        }
        return $formOf[$Dir]
    }
    $homeParents = [ordered]@{}
    foreach ($e in @($reg.Entries | Where-Object Kind -ne 'firm')) {
        $pp = Split-Path $e.Home -Parent
        $form = Get-HomesFolderForm $pp
        if (-not $homeParents.Contains($form)) { $homeParents[$form] = [pscustomobject]@{ Dir = $pp; Keys = @() } }
        $homeParents[$form].Keys += $e.Key
    }
    foreach ($form in $homeParents.Keys) {
        $g = $homeParents[$form]; $pp = $g.Dir
        $closed = $false
        foreach ($q in @($pp, $form | Select-Object -Unique)) {
            if (@($firmHome, (Get-DsrUserHome)) | Where-Object { [string]::Equals((Resolve-DsrPath $q), (Resolve-DsrPath $_), [StringComparison]::OrdinalIgnoreCase) }) { $closed = $true }
            elseif ((Test-DsrUnder $reg.WorkspaceRoot $q) -or @($roots | Where-Object { (Test-DsrUnder $_ $q) -or (Test-DsrUnder $q $_) }).Count) { $closed = $true }
        }
        if ($closed) { Report 'WARN' "home of $(($g.Keys | ForEach-Object { "'$_'" }) -join ', ') is in $pp, which is or holds the firm home, the profile, the workspace or a root; that folder is not scanned for unregistered homes"; continue }
        if (-not (Test-DsrScoped $pp Container)) { continue }
        $registered = @($reg.Entries | ForEach-Object { Join-Path (Get-HomesFolderForm (Split-Path $_.Home -Parent)) (Split-Path $_.Home -Leaf) })
        $stray = @(Get-DsrScopedChildren $pp -Directory -Quiet | Where-Object { $n = Join-Path $form $_.Name; -not @($registered | Where-Object { [string]::Equals($_, $n, [StringComparison]::OrdinalIgnoreCase) }).Count } | ForEach-Object Name)
        if ($stray.Count) { Report 'FAIL' "$($stray.Count) folder(s) in $pp that no entry registers as its home (a removed entry's leftover home still holds credentials and transcripts): $(($stray | Select-Object -First 12) -join ', ')$(if ($stray.Count -gt 12) { ', ...' })" }
    }
}

if ($wide) {
    $cl = Get-DsrClaudeExe '2.1.314'
    if ($cl.BelowMin) { Report 'WARN' "Claude Code $($cl.Version) is older than 2.1.314, which doesn't run the shell guard on Monitor commands (update claude)" }
    elseif (-not $cl.Version) { Report 'ok' "Claude Code version not read ($($cl.Problem)); can't tell whether the shell guard sees Monitor commands (needs 2.1.314)" }
}

$kit = Join-Path (Get-DsrUserHome) '.claude-accounts.json'
if ($wide -and (Test-DsrScoped $kit)) { Report 'WARN' "$kit (claude-multi-account-kit) still exists; its cc copies ~/.claude settings and CLAUDE.md into other homes. Retire it." }

Write-Findings
if ($script:fails) { Write-Host "$($script:fails) FAIL"; exit 1 }
Write-Host 'No FAIL.'
exit 0
