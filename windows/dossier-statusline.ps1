# dossier-statusline.ps1 - status line command: Sync-Dossier.ps1 wires it into every home's settings.json.
# Reads Claude Code's status line JSON on stdin, writes the usage figures to <home>\dossier-gui\limits.json
# and prints one short line: 5h %, 7d %, context %. Always exits 0.
#
# rate_limits is present only for claude.ai subscribers, and only after the session's first API response;
# each window may be absent on its own. Missing figures are written as null and printed as --.

$ErrorActionPreference = 'Stop'

function Get-Field($Obj, [string[]] $Path) {
    foreach ($p in $Path) {
        if ($Obj -isnot [System.Collections.IDictionary] -or -not $Obj.Contains($p)) { return $null }
        $Obj = $Obj[$p]
    }
    return $Obj
}

function Format-Pct($Value) {
    if ($null -eq $Value) { return '--' }
    try { return '{0:0}%' -f [double]$Value } catch { return '--' }
}

$in = $null
try { $in = [Console]::In.ReadToEnd() | ConvertFrom-Json -AsHashtable } catch { $in = $null }
if ($in -isnot [System.Collections.IDictionary]) { [Console]::Out.Write('5h -- | 7d -- | ctx --'); exit 0 }

$limits = [ordered]@{
    updated_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    session_id = Get-Field $in 'session_id'
    five_hour = [ordered]@{ used_percentage = Get-Field $in 'rate_limits', 'five_hour', 'used_percentage'; resets_at = Get-Field $in 'rate_limits', 'five_hour', 'resets_at' }
    seven_day = [ordered]@{ used_percentage = Get-Field $in 'rate_limits', 'seven_day', 'used_percentage'; resets_at = Get-Field $in 'rate_limits', 'seven_day', 'resets_at' }
    context_window = [ordered]@{
        used_percentage = Get-Field $in 'context_window', 'used_percentage'
        remaining_percentage = Get-Field $in 'context_window', 'remaining_percentage'
        context_window_size = Get-Field $in 'context_window', 'context_window_size'
    }
    cost = [ordered]@{ total_cost_usd = Get-Field $in 'cost', 'total_cost_usd' }
}

try {
    # The home comes from the session's own CLAUDE_CONFIG_DIR (unset means ~/.claude), never from stdin.
    $homeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
    $dir = Join-Path $homeDir 'dossier-gui'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $file = Join-Path $dir 'limits.json'
    $tmpFile = Join-Path $dir ("limits.{0}.tmp" -f [guid]::NewGuid().ToString('N'))
    [IO.File]::WriteAllText($tmpFile, ($limits | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    try { [IO.File]::Move($tmpFile, $file, $true) } catch { Remove-Item -LiteralPath $tmpFile -ErrorAction SilentlyContinue }
} catch { }

[Console]::Out.Write("5h $(Format-Pct $limits.five_hour.used_percentage) | 7d $(Format-Pct $limits.seven_day.used_percentage) | ctx $(Format-Pct $limits.context_window.used_percentage)")
exit 0
