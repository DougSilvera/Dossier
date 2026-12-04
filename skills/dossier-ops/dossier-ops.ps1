# dossier-ops.ps1 - start, stop and check the services in an engagement's services.json.
#
#   pwsh -NoProfile -File dossier-ops.ps1 start <name> | stop <name> | stop -All | status  [-Root <engagement root>]
#
# -Root defaults to the registered engagement root that holds the current folder; only that root's services.json
# is read, so one inside a repo is ignored.
# start -Keep records the service as kept: the SessionEnd hook leaves it running, and stop and status still see it.
# Only for when the user said so.
# start runs the service's command through cmd.exe in its cwd, detached, with stdout and stderr of the whole
# command line appended to its log. Each start is recorded in <config dir>\dossier-ops\running.json (pid and
# process start time, so a reused pid is never mistaken for it, plus this session's id and the owning Claude
# process); the SessionEnd hook stops what the session started. A start that can't be recorded is stopped.
# An unreadable ledger is never overwritten: a copy is kept as running.json.bad and the command fails.
# Keep it ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

param([string] $Verb = '', [string] $Name = '', [string] $Root = '', [switch] $All, [switch] $Keep)
$ErrorActionPreference = 'Stop'

function Stop-WithError([string] $Text) { [Console]::Error.WriteLine($Text); exit 1 }

$cfg = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path ($env:USERPROFILE ?? $HOME) '.claude' }
$ledger = Join-Path $cfg 'dossier-ops\running.json'

function Read-Ledger {
    if (-not (Test-Path -LiteralPath $ledger)) { return @() }
    try { return @(([IO.File]::ReadAllText($ledger) | ConvertFrom-Json).entries | Where-Object { $_ }) }
    catch {
        $why = $_.Exception.Message
        try { Copy-Item -LiteralPath $ledger -Destination "$ledger.bad" -Force } catch { }
        throw "The ledger $ledger is unreadable ($why); a copy is at $ledger.bad. Fix or delete it. Nothing was changed."
    }
}

function Edit-Ledger([scriptblock] $Edit) {
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($ledger.ToLowerInvariant()))).Replace('-', '').Substring(0, 16)
    $mutex = [Threading.Mutex]::new($false, "Global\dossier-ops-$hash")
    $held = $false
    try {
        try { $held = $mutex.WaitOne([TimeSpan]::FromSeconds(10)) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { throw 'another process is writing the ledger; try again.' }
        $next = @(& $Edit @(Read-Ledger))
        New-Item -ItemType Directory -Path (Split-Path $ledger -Parent) -Force | Out-Null
        $tmp = "$ledger.$([guid]::NewGuid().ToString('N')).tmp"
        try {
            [IO.File]::WriteAllText($tmp, ([ordered]@{ entries = $next } | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
            [IO.File]::Move($tmp, $ledger, $true)
        } catch {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
            throw
        }
    } finally { if ($held) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
}

function Test-Running($Entry) {
    try { return ((Get-Process -Id ([int]$Entry.pid) -ErrorAction Stop).StartTime.ToUniversalTime().Ticks -eq [long]$Entry.started) } catch { return $false }
}

function Get-ProcessStamp([int] $ProcessId) {
    try { return (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch { return $null }
}

function Stop-Tree($Entry) { & taskkill.exe /PID ([int]$Entry.pid) /T /F *> $null }

function Resolve-Inside([string] $Base, [string] $Relative, [string] $What) {
    $full = [IO.Path]::GetFullPath((Join-Path $Base $Relative))
    $prefix = [IO.Path]::GetFullPath($Base).TrimEnd('\') + '\'
    if ([IO.Path]::IsPathRooted($Relative) -or -not ($full + '\').StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { Stop-WithError "$What '$Relative' is not inside $Base." }
    return $full
}

function Test-PortOpen([int] $Port) {
    $c = [Net.Sockets.TcpClient]::new()
    try { return $c.ConnectAsync('127.0.0.1', $Port).Wait(1000) } catch { return $false } finally { $c.Dispose() }
}

# $true or $false; $null when the service lists neither a health check nor a port.
function Test-Health($Service) {
    $h = $Service.health
    if ($h -and $h.url) {
        try { return ([int](Invoke-WebRequest -Uri $h.url -UseBasicParsing -TimeoutSec 5 -SkipHttpErrorCheck).StatusCode -eq [int]($h.status ?? 200)) } catch { return $false }
    }
    $port = if ($h -and $h.port) { $h.port } else { $Service.port }
    if ($port) { return (Test-PortOpen ([int]$port)) }
    return $null
}

if ($Verb -notin 'start', 'stop', 'status') { Stop-WithError 'Usage: dossier-ops.ps1 start <name> | stop <name> | stop -All | status  [-Root <engagement root>]' }

function Find-EngagementRoot([string] $Dir) {
    $reg = if ($env:DOSSIER_CONFIG) { $env:DOSSIER_CONFIG } else { Join-Path ($env:USERPROFILE ?? $HOME) '.dossier.json' }
    try { $r = [IO.File]::ReadAllText($reg) | ConvertFrom-Json } catch { return $null }
    $full = {
        param($p)
        $p = ([string]$p).Replace('/', '\')
        if ($p -eq '~' -or $p.StartsWith('~\')) { $p = Join-Path ($env:USERPROFILE ?? $HOME) $p.Substring(1) }
        [IO.Path]::GetFullPath($p).TrimEnd('\')
    }
    $roots = @((@($r.firm.hubRoot) + @($r.clients | ForEach-Object root) + @($r.products | ForEach-Object root)) | Where-Object { $_ } | ForEach-Object { & $full $_ })
    $here = [IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'
    return $roots | Where-Object { $here.StartsWith($_ + '\', [StringComparison]::OrdinalIgnoreCase) } | Sort-Object Length -Descending | Select-Object -First 1
}

if (-not $Root) {
    $Root = Find-EngagementRoot (Get-Location).ProviderPath
    if (-not $Root) { Stop-WithError "$((Get-Location).ProviderPath) is not under a registered engagement root. Pass -Root <engagement root>." }
}
$Root = [IO.Path]::GetFullPath($Root).TrimEnd('\')
$file = Join-Path $Root 'services.json'
if (-not (Test-Path -LiteralPath $file)) { Stop-WithError "No services.json in $Root." }
try { $services = @(([IO.File]::ReadAllText($file) | ConvertFrom-Json).services | Where-Object { $_ }) } catch { Stop-WithError "$file doesn't parse: $($_.Exception.Message)" }
$mine = { param($e) [string]$e.root -ieq $Root }

function Find-Service([string] $N) {
    $s = $services | Where-Object { $_.name -ceq $N } | Select-Object -First 1
    if (-not $s) { Stop-WithError "No service '$N' in $file. Services: $(($services | ForEach-Object name) -join ', ')" }
    return $s
}

switch ($Verb) {
    'status' {
        foreach ($s in $services) {
            $e = Read-Ledger | Where-Object { (& $mine $_) -and $_.name -ceq $s.name -and (Test-Running $_) } | Select-Object -First 1
            $health = Test-Health $s
            $line = if ($e) { "running (pid $($e.pid), started by session $($e.session)$(if ($e.keep) { '; kept after the session ends' }))" } else { 'not started by Dossier' }
            if ($null -ne $health) { $line += if ($health) { '; healthy' } else { '; not answering' } }
            "{0}: {1}" -f $s.name, $line
        }
    }
    'stop' {
        if (-not $All -and -not $Name) { Stop-WithError 'stop needs a service name, or -All.' }
        if ($Name) { $null = Find-Service $Name }
        $stopped = [Collections.Generic.List[string]]::new()
        Edit-Ledger {
            param($entries)
            foreach ($e in $entries) {
                if (-not (& $mine $e) -or ($Name -and $e.name -cne $Name)) { $e; continue }
                if (Test-Running $e) { Stop-Tree $e; $stopped.Add($e.name) }
            }
        }
        if ($stopped.Count) { "stopped $($stopped -join ', ')" } else { 'nothing of ours was running' }
    }
    'start' {
        if (-not $Name) { Stop-WithError 'start needs a service name.' }
        $sessionId = $env:CLAUDE_CODE_SESSION_ID
        if (-not $sessionId) { Stop-WithError 'No CLAUDE_CODE_SESSION_ID, so the SessionEnd hook could not stop this service. Not started.' }
        $s = Find-Service $Name
        if (-not $s.start) { Stop-WithError "Service '$Name' has no start command." }
        $cwd = Resolve-Inside $Root ([string]($s.cwd ?? '.')) 'cwd'
        $log = Resolve-Inside $Root ([string]($s.log ?? ".dossier-ops\logs\$Name.log")) 'log'
        if (-not (Test-Path -LiteralPath $cwd -PathType Container)) { Stop-WithError "cwd $cwd doesn't exist." }
        $live = @(Read-Ledger | Where-Object { (& $mine $_) -and (Test-Running $_) })
        if ($live | Where-Object { $_.name -ceq $Name }) { "$Name is already running; nothing started."; return }
        foreach ($dep in @($s.dependsOn)) {
            if ($dep -and -not ($live | Where-Object { $_.name -ceq $dep })) { Stop-WithError "'$Name' depends on '$dep', which this session hasn't started. Start it first." }
        }
        if ($s.port -and (Test-PortOpen ([int]$s.port))) { Stop-WithError "Port $($s.port) already answers, and Dossier didn't start it. Find out what is using it; nothing started." }
        New-Item -ItemType Directory -Path (Split-Path $log -Parent) -Force | Out-Null
        Add-Content -LiteralPath $log -Value "[dossier-ops $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] start $Name"
        $p = Start-Process -FilePath $env:ComSpec -ArgumentList @('/d', '/s', '/c', "`"($($s.start)) >> `"$log`" 2>&1`"") -WorkingDirectory $cwd -WindowStyle Hidden -PassThru
        $stamp = Get-ProcessStamp $p.Id
        if ($stamp) {
            $owner = [int]$env:CLAUDE_PID
            $entry = [ordered]@{ name = $Name; root = $Root; pid = $p.Id; started = $stamp; session = $sessionId; ownerPid = $owner; ownerStarted = $(if ($owner) { Get-ProcessStamp $owner }); keep = [bool]$Keep; log = $log; at = (Get-Date).ToUniversalTime().ToString('o') }
            try { Edit-Ledger { param($entries) @($entries | Where-Object { Test-Running $_ }) + $entry } }
            catch { Stop-Tree ([pscustomobject]@{ pid = $p.Id }); Stop-WithError "Started $Name but couldn't record it ($($_.Exception.Message)); stopped it. Nothing is running." }
        }
        "started $Name (pid $($p.Id)), log $log"
        $ok = $null
        for ($i = 0; $i -lt 30; $i++) {
            if ($p.HasExited) { break }
            $ok = Test-Health $s
            if ($ok -ne $false) { break }
            Start-Sleep -Seconds 1
        }
        if ($p.HasExited) { "exited with code $($p.ExitCode); last log lines:"; Get-Content -LiteralPath $log -Tail 20; exit 1 }
        if ($ok -eq $true) { 'healthy' }
        elseif ($ok -eq $false) { 'running, but not answering after 30 s'; exit 1 }
        else { 'running (no health check listed)' }
    }
}
