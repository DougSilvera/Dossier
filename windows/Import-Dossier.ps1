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
# client from inside a Claude session: run it from your own terminal.
#
# -Scope (all by default, firm, or an entry key) is passed to the Sync and the doctor it runs, so
# only that scope's entries are synced, and the key must be inside it. An enterprise key is
# imported only with -Scope set to that key. After cloning into a
# product that clients read, rerun Sync-Dossier -Apply: the clientRead deny rules are listed
# from disk, and until then the new folders are denied wholesale.

param([Parameter(Mandatory)] [string] $Key, [switch] $Apply, [string] $Scope = 'all')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Dossier.Common.ps1"
if (-not (Test-DsrPowerShell7)) { Write-DsrErr 'Import-Dossier needs PowerShell 7 (pwsh).'; exit 1 }

try { $reg = Read-DsrRegistry -Scope $Scope; $scopeEntries = @(Get-DsrScopeEntries $reg $Scope); Set-DsrScope $reg $Scope } catch { Write-DsrErr $_.Exception.Message; exit 1 }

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
if (-not @($repos).Count) { Write-DsrErr "$what has no repos in the registry. Add \"repos\": [{ \"remote\": \"<url>\" }] to its entry."; exit 1 }

Write-Host "Import $what into $root$(if (-not $Apply) { '  (dry run; -Apply to make changes)' })"
Write-Host '-- Sync-Dossier'
& "$PSScriptRoot\Sync-Dossier.ps1" -Apply:$Apply -Scope $Scope
if ($LASTEXITCODE -and $LASTEXITCODE -ne 2) { Write-DsrErr 'Sync-Dossier failed; nothing cloned.'; exit 1 }

Write-Host '-- repos'
$failed = 0
foreach ($r in $repos) {
    $dest = Join-Path $root $r.Dir
    if (Test-DsrScoped (Join-Path $dest '.git')) { Write-Host "  ok    $dest already cloned"; continue }
    if (Test-DsrScoped $dest) { Write-Host "  skip  $dest exists but isn't a git repo; move it aside and rerun"; $failed++; continue }
    if (-not $Apply) { Write-Host "  plan  clone $($r.Remote) -> $dest"; continue }
    & git clone -- $r.Remote $dest
    if ($LASTEXITCODE) { Write-Host "  FAIL  clone $($r.Remote)"; $failed++ } else { Write-Host "  done  clone $($r.Remote) -> $dest" }
}

if ($Apply) {
    Write-Host '-- Test-Dossier'
    & "$PSScriptRoot\Test-Dossier.ps1" -Scope $Scope
}
if ($failed) { exit 1 }
exit 0
