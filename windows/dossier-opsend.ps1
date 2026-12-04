# dossier-opsend.ps1 - hooks for the services the dossier-ops skill starts. Always exits 0.
# Sync-Dossier.ps1 wires it into every home where the ops role is installed.
#
#   -On End    SessionEnd: stops the services in <config dir>\dossier-ops\running.json that belong to the
#              ending session (its session id, or the Claude process it runs in, since /clear changes the id),
#              only when the service's pid and process start time both still match (a reused pid is left
#              alone), kills the process tree, and drops those entries. Kept services and other sessions'
#              entries stay. A /clear or /resume stops nothing: the Claude process isn't exiting.
#   -On Start  SessionStart: SessionEnd doesn't fire when a session crashes, so this reports services still
#              running from another session whose Claude process is gone. It never stops anything.
#
# A missing or corrupt ledger is tolerated: nothing to do, and a corrupt one is left as it is.
# Keep it ASCII: Windows PowerShell 5.1 misreads UTF-8 without a BOM.

param([ValidateSet('Start', 'End')] [string] $On = 'End')
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Dossier.Common.ps1"

function Out-Ops([string] $ForPerson, [string] $ForModel) {
    [Console]::Out.Write(([ordered]@{
        systemMessage = "[dossier-ops] $ForPerson"
        hookSpecificOutput = [ordered]@{ hookEventName = 'SessionStart'; additionalContext = $ForModel }
    } | ConvertTo-Json -Depth 5 -Compress))
}

function Get-Stamp([int] $ProcessId) {
    try { return (Get-Process -Id $ProcessId -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch { return $null }
}

function Test-Running($Entry) {
    $s = Get-Stamp ([int]$Entry.pid)
    return ($null -ne $s -and $s -eq [long]$Entry.started)
}

function Test-OwnerAlive($Entry) {
    if (-not $Entry.ownerPid) { return $false }
    $s = Get-Stamp ([int]$Entry.ownerPid)
    return ($null -ne $s -and (-not $Entry.ownerStarted -or $s -eq [long]$Entry.ownerStarted))
}

# The nearest Claude process above this one (pid and start time), or $null. Stops at the first Claude image,
# and at a parent created after its child (a reused pid).
function Get-ClaudeAncestor {
    $procs = @{}
    try { foreach ($p in @(Get-CimInstance Win32_Process -Property ProcessId, ParentProcessId, Name, ExecutablePath, CommandLine, CreationDate -ErrorAction Stop)) { $procs[[int]$p.ProcessId] = $p } }
    catch { return $null }
    $cur = $procs[[int]$PID]; $seen = @{}
    while ($cur -and -not $seen[[int]$cur.ProcessId]) {
        $seen[[int]$cur.ProcessId] = $true
        $parent = $procs[[int]$cur.ParentProcessId]
        if (-not $parent -or $parent.CreationDate -gt $cur.CreationDate) { return $null }
        if (Test-DsrClaudeImage $parent) { return [pscustomobject]@{ Pid = [int]$parent.ProcessId; Started = Get-Stamp ([int]$parent.ProcessId) } }
        $cur = $parent
    }
    return $null
}

try {
    $in = $null
    try { $in = [Console]::In.ReadToEnd() | ConvertFrom-Json } catch { }
    $sessionId = if ($in -and $in.session_id) { [string]$in.session_id } else { '' }
    $cfg = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path ($env:USERPROFILE ?? $HOME) '.claude' }
    $ledger = Join-Path $cfg 'dossier-ops\running.json'
    if (-not $sessionId -or -not (Test-Path -LiteralPath $ledger)) { exit 0 }
    if ($On -eq 'End' -and $in.reason -cin 'clear', 'resume') { exit 0 }
    try { $entries = @(([IO.File]::ReadAllText($ledger) | ConvertFrom-Json).entries | Where-Object { $_ }) } catch { exit 0 }

    if ($On -eq 'Start') {
        $gone = @($entries | Where-Object { -not $_.keep -and $_.session -cne $sessionId -and (Test-Running $_) -and -not (Test-OwnerAlive $_) })
        if ($gone.Count) {
            $list = ($gone | ForEach-Object { "$($_.name) (pid $($_.pid), $($_.root))" }) -join '; '
            Out-Ops "$($gone.Count) service(s) from an earlier session are still running: $list." "Dossier ops: these services were started by a session that is gone and are still running: $list. Tell the user; stop one only when they say so (the dossier-ops skill's stop)."
        }
        exit 0
    }

    $claude = Get-ClaudeAncestor
    $belongs = {
        param($e)
        $e.session -ceq $sessionId -or
        ($claude -and $null -ne $claude.Started -and $e.ownerPid -and [int]$e.ownerPid -eq $claude.Pid -and (-not $e.ownerStarted -or [long]$e.ownerStarted -eq $claude.Started))
    }
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($ledger.ToLowerInvariant()))).Replace('-', '').Substring(0, 16)
    $mutex = [Threading.Mutex]::new($false, "Global\dossier-ops-$hash")
    $held = $false
    try {
        try { $held = $mutex.WaitOne([TimeSpan]::FromSeconds(5)) } catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { exit 0 }
        $entries = @(([IO.File]::ReadAllText($ledger) | ConvertFrom-Json).entries | Where-Object { $_ })
        $mine = @($entries | Where-Object { -not $_.keep -and (& $belongs $_) })
        foreach ($e in @($mine | Where-Object { Test-Running $_ })) { & taskkill.exe /PID ([int]$e.pid) /T /F *> $null }
        if ($mine.Count) {
            $rest = @($entries | Where-Object { $_ -notin $mine })
            $tmp = "$ledger.$([guid]::NewGuid().ToString('N')).tmp"
            try {
                [IO.File]::WriteAllText($tmp, ([ordered]@{ entries = $rest } | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
                [IO.File]::Move($tmp, $ledger, $true)
            } catch { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }; throw }
        }
    } finally { if ($held) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
} catch { }
exit 0
