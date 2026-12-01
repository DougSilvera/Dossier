# Import-Dossier.ps1 - bring a registered client or product's repos onto this machine.
# Shows the plan; -Apply does it.
#
#   pwsh -File Import-Dossier.ps1 -Key base-product           # dry run
#   pwsh -File Import-Dossier.ps1 -Key base-product -Apply
#
# The entry must already be in the registry, with its repos listed:
#   "repos": [{ "remote": "git@host:org/repo.git", "dir": "optional folder name" }]
# Runs Sync-Dossier (roots, homes, rules), clones each repo that isn't in <root>\<dir> yet, then
# runs Test-Dossier. Never touches a folder that already exists. Refuses an enterprise-seat
# client from inside a Claude session: run it from your own terminal. A pinned enterprise home
# (<home>\dossier-gui\trusted.json) is refused with exit 2 unless Import runs from its
# <home>\dossier-gui\bin.
#
# -Scope (all by default, firm, or an entry key) is passed to the Sync and the doctor it runs, so
# only that scope's entries are synced, and the key must be inside it. An enterprise key is
# imported only with -Scope set to that key. After cloning into a
# product that clients read, rerun Sync-Dossier -Apply: the clientRead deny rules are listed
# from disk, and until then the new folders are denied wholesale.
#
# -Json prints {scope, planHash, steps, outOfScope, skipped} as the only stdout: the Sync steps,
# then a clone step for each repo to clone; the text goes to stderr. -Apply -PlanHash <h> reads the
# registry once, hands it and the clone steps to a single Sync run, and that run writes nothing
# and clones nothing unless its plan, the clone steps included, hashes to h; then it applies that
# same plan.

param([Parameter(Mandatory)] [string] $Key, [switch] $Apply, [string] $Scope = 'all', [switch] $Json, [string] $PlanHash = '')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Dossier.Common.ps1"
if (-not (Test-DsrPowerShell7)) { Write-DsrErr 'Import-Dossier needs PowerShell 7 (pwsh).'; exit 1 }
if ($PlanHash -and -not $Apply) { Write-DsrErr '-PlanHash goes with -Apply: it checks the plan before anything runs.'; exit 1 }
if ($Json) { function Write-Host { [Console]::Error.WriteLine("$args") } }

try { $reg = Read-DsrRegistry -Scope $Scope; $scopeEntries = @(Get-DsrScopeEntries $reg $Scope); Set-DsrScope $reg $Scope } catch { Write-DsrErr $_.Exception.Message; exit 1 }

$refusal = Get-DsrPinRunRefusal $reg $Scope $PSScriptRoot; if ($refusal) { Write-DsrErr $refusal; exit 1 }
$null = Enter-DsrPinRun $reg $Scope $PSScriptRoot
$entry = Find-DsrEntry $reg $Key
if (-not $entry -or $entry.Kind -eq 'firm') {
    Write-DsrErr "No client or product '$Key' in $($reg.Path). Add it first, for example:"
    Write-DsrErr '  "products": [{ "key": "<key>", "name": "<name>", "root": "~/workspace/products/<key>", "clientRead": [], "enterpriseRead": false, "repos": [{ "remote": "<ssh url>" }] }]'
    exit 1
}
if ($entry.Seat -eq 'enterprise' -and $Scope -cne $entry.Key) {
    Write-DsrErr "Refused: '$($entry.Key)' is an enterprise seat, imported only in its own scope. Rerun with -Scope $($entry.Key), from your own terminal."
    exit 1
}
if ($entry.Key -cnotin @($scopeEntries | ForEach-Object Key)) {
    Write-DsrErr "Refused: '$($entry.Key)' is not in scope '$Scope'."
    exit 1
}
$root = $entry.Roots[0]; $repos = $entry.Repos
$what = if ($entry.Kind -eq 'product') { "product '$($entry.Key)'" } else { "client '$($entry.Key)' ($($entry.Seat) seat)" }
if ($entry.Seat -eq 'enterprise' -and (Test-DsrInsideClaude)) {
    Write-DsrErr "Refused: '$($entry.Key)' is an enterprise seat, and this is a Claude session. Run Import-Dossier from your own terminal."
    exit 1
}
if ((Test-DsrPinned $entry) -and -not (Test-DsrPinnedCopy $entry $PSScriptRoot)) {
    Write-DsrErr "Refused: '$($entry.Key)' is managed by its pinned copy. Run Import from $(Join-Path (Get-DsrPinDir $entry) 'bin') or the enterprise pane. Nothing was written."
    exit 2
}
if (-not @($repos).Count) { Write-DsrErr "$what has no repos in the registry. Add \"repos\": [{ \"remote\": \"<url>\" }] to its entry."; exit 1 }

function Get-ClonePlan {
    foreach ($r in $repos) {
        $dest = Join-Path $root $r.Dir
        $state = if (Test-DsrScoped (Join-Path $dest '.git')) { 'cloned' } elseif (Test-DsrScoped $dest) { 'blocked' } else { 'todo' }
        [pscustomobject]@{ Remote = $r.Remote; Dest = $dest; State = $state }
    }
}

$clonePlan = @(Get-ClonePlan)
$cloneSteps = @($clonePlan | Where-Object State -eq 'todo' | ForEach-Object { [ordered]@{ entry = $entry.Key; action = 'clone'; path = $_.Dest } })

function Invoke-Sync([bool] $Live, [switch] $Capture) {
    $global:LASTEXITCODE = 0
    $out = & "$PSScriptRoot\Sync-Dossier.ps1" -Apply:$Live -Scope $Scope -Json:$Capture -Registry $reg -PlanHash $PlanHash -ExtraSteps $cloneSteps
    $script:syncExit = $LASTEXITCODE
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 2) { Write-DsrErr 'Sync-Dossier failed; nothing cloned.'; exit 1 }
    if ($Capture) { return (($out -join "`n") | ConvertFrom-Json) }
}

Write-Host "Import $what into $root$(if (-not $Apply) { '  (dry run; -Apply to make changes)' })"
Write-Host '-- Sync-Dossier'
$sync = Invoke-Sync $Apply -Capture:$Json

Write-Host '-- repos'
$failed = 0; $steps = @(); $skips = @()
foreach ($c in $clonePlan) {
    $step = [ordered]@{ entry = $entry.Key; action = 'clone'; path = $c.Dest }
    if ($c.State -eq 'cloned') { Write-Host "  ok    $($c.Dest) already cloned"; continue }
    if ($c.State -eq 'blocked') { Write-Host "  skip  $($c.Dest) exists but isn't a git repo; move it aside and rerun"; $skips += [ordered]@{ entry = $entry.Key; action = 'clone'; path = $c.Dest; reason = "exists but isn't a git repo" }; $failed++; continue }
    if (-not $Apply) { Write-Host "  plan  clone $($c.Remote) -> $($c.Dest)"; $steps += $step; continue }
    & git clone -- $c.Remote $c.Dest
    if ($LASTEXITCODE) { Write-Host "  FAIL  clone $($c.Remote)"; $skips += [ordered]@{ entry = $entry.Key; action = 'clone'; path = $c.Dest; reason = 'clone failed' }; $failed++ } else { Write-Host "  done  clone $($c.Remote) -> $($c.Dest)"; $steps += $step }
}

if ($Apply) {
    Write-Host '-- Test-Dossier'
    & "$PSScriptRoot\Test-Dossier.ps1" -Scope $Scope
}
if ($Json) {
    $all = @($sync.steps) + $steps
    [ordered]@{ scope = $Scope; planHash = $sync.planHash; steps = $all; outOfScope = @($sync.outOfScope); skipped = @($sync.skipped) + $skips } | ConvertTo-Json -Depth 5
}
if ($failed) { exit 1 }
exit $(if ($script:syncExit -eq 2) { 2 } else { 0 })
