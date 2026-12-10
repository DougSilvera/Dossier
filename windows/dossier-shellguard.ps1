# dossier-shellguard.ps1 - PreToolUse and PreSkillShellCommand hook for Bash and PowerShell: holds shell commands to the
# home's own Read/Edit deny rules. Sync-Dossier.ps1 wires it into every home's settings.json.
#
# Claude Code's sandbox would enforce those rules on shell commands at the OS level, but it doesn't
# run on native Windows, and without it deny rules only cover the file tools and a few recognized
# Bash commands (cat, head, tail, sed, tee). This is a tripwire for honest mistakes, not a
# boundary: it reads the command text, so a path built at run time, a script that opens files
# itself, or a link into a denied folder gets past it. It denies a command that
#   - names a denied path, absolute or relative to the session's folder, in Windows, Git Bash or
#     WSL form, through ~, $HOME, $env:USERPROFILE or %USERPROFILE%
#   - has a wildcard whose fixed part is a folder holding a denied path
#   - searches or copies recursively from a folder holding a denied path
# The quoted pattern of grep, rg, sed or Select-String is only checked for a named denied path,
# and the delete and recursive checks skip the body of a quoted-marker heredoc fed to python and
# the like. What that script prints into a file that a later command runs (> x.sh && sh x.sh)
# isn't followed. Text whose quoting or structure the guard can't read for certain gets the full check.
# A path with an Edit rule and no Read rule (a product path a client may read) only stops commands
# that look like writes and name it, or run from inside it.
# A delete that passes those checks runs without a prompt when every path it names is inside
# -WorkspaceRoot. One that names a path outside it, a variable, command output or nothing at all
# (xargs, a pipe into Remove-Item) asks the user instead.
# Its own failures let the command through, with a note, except a delete, which asks.

param([string] $WorkspaceRoot)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Dossier.Common.ps1"

# A PreSkillShellCommand hook can only block, so a question becomes a deny there.
function Get-HookEvent { if ($in.hook_event_name -eq 'PreSkillShellCommand') { 'PreSkillShellCommand' } else { 'PreToolUse' } }

function Out-Deny([string] $Reason) {
    $o = [ordered]@{ hookSpecificOutput = [ordered]@{ hookEventName = Get-HookEvent; permissionDecision = 'deny'; permissionDecisionReason = $Reason } }
    [Console]::Out.Write(($o | ConvertTo-Json -Depth 5 -Compress))
    exit 0
}

function Out-Ask([string] $Reason) {
    $o = [ordered]@{ hookSpecificOutput = [ordered]@{ hookEventName = Get-HookEvent; permissionDecision = $(if ((Get-HookEvent) -eq 'PreToolUse') { 'ask' } else { 'deny' }); permissionDecisionReason = $Reason } }
    [Console]::Out.Write(($o | ConvertTo-Json -Depth 5 -Compress))
    exit 0
}

function Expand-HomeVars([string] $Text) {
    $userHome = Get-DsrUserHome
    foreach ($v in '${env:USERPROFILE}', '$env:USERPROFILE', '${HOME}', '$HOME', '%USERPROFILE%') {
        $Text = [regex]::Replace($Text, [regex]::Escape($v) + '(?![A-Za-z0-9_])', $userHome.Replace('$', '$$'), 'IgnoreCase')
    }
    return $Text
}

function ConvertTo-PathText([string] $Text) {
    # One spelling for every path form: backslashes, single separators, drive letters.
    $Text = $Text.Replace('/', '\') -replace '\\{2,}', '\'
    return [regex]::Replace($Text, '(?<![A-Za-z0-9:._~-])\\(?:mnt\\)?([A-Za-z])(?=\\|$|[\s"''`;|&)])', '$1:')
}

function Add-BraceWords([string] $Text) {
    # Bash expands {a,b} lists and {a..c} or {1..3} ranges before the command runs, so the words
    # they make are checked too. Not in PowerShell, where braces are no expansion. A quoted brace
    # is no expansion; a quoted part beside a list is kept. Lists past the cap are left alone.
    if ($in.tool_name -eq 'PowerShell') { return $Text }
    $part = '"[^"]*"|''[^'']*'''
    $done = [regex]::Replace($Text, "(?<![^\s;|&()<>])(?:[^\s`"'``;|&()<>{]|$part)*\{(?:[^\s`"'``;|&()<>]|$part)*", {
        param($m)
        $quoted = $m.Value.IndexOfAny([char[]]'"''') -ge 0
        $list = @(if ($quoted) { [regex]::Replace($m.Value, $part, { param($q) $q.Value.Replace('{', [string][char]1).Replace(',', [string][char]2).Replace('}', [string][char]3) }) } else { $m.Value })
        while ($true) {
            $next = [Collections.Generic.List[string]]::new(); $changed = $false
            foreach ($x in $list) {
                $b = [regex]::Match($x, '\{(?:([^{}]*,[^{}]*)|(-?\d+)\.\.(-?\d+)|([A-Za-z])\.\.([A-Za-z]))\}')
                if (-not $b.Success) { $next.Add($x); continue }
                $changed = $true
                $alts = if ($b.Groups[1].Success) { $b.Groups[1].Value.Split(',') }
                    elseif ($b.Groups[2].Success) {
                        if ($b.Groups[2].Length -gt 9 -or $b.Groups[3].Length -gt 9 -or [Math]::Abs([int]$b.Groups[3].Value - [int]$b.Groups[2].Value) -ge 200) {
                            $next.Add($x.Substring(0, $b.Index) + [char]1 + $b.Value.Substring(1, $b.Length - 2) + [char]3 + $x.Substring($b.Index + $b.Length)); continue
                        }
                        [int]$b.Groups[2].Value..[int]$b.Groups[3].Value
                    }
                    else { $from = [int][char]$b.Groups[4].Value; $to = [int][char]$b.Groups[5].Value; $from..$to | ForEach-Object { [string][char]$_ } }
                foreach ($alt in $alts) { $next.Add($x.Substring(0, $b.Index) + $alt + $x.Substring($b.Index + $b.Length)) }
                if ($next.Count -gt 200) { return $m.Value }
            }
            if (-not $changed) { break }
            $list = $next
        }
        $out = $list -join ' '
        if ($quoted -or $out.Contains([char]1)) { $out = $out.Replace([string][char]1, '{').Replace([string][char]2, ',').Replace([string][char]3, '}') }
        return $out
    })
    if ($done -ceq $Text) { return $Text }
    return $Text + "`n" + $done
}

function Remove-Escapes([string] $Text, [bool] $KeepDollar = $false) {
    # Bash drops the backslash of an escape and joins a line continuation (cl\ients is clients).
    # PowerShell does the same with a backtick; there a backslash is a separator.
    if ($in.tool_name -eq 'PowerShell') { return [regex]::Replace($Text, '`(?:\r?\n|(.))', '$1') }
    return [regex]::Replace($Text, $(if ($KeepDollar) { '\\(?:\r?\n|([^$]))' } else { '\\(?:\r?\n|(.))' }), '$1')
}

function Get-DashNames([string] $Text) {
    # The variables a Bash command assigns a value that starts with a dash (x=-r, x=$'-r', x=\-r), read
    # only where an assignment is: before the command word of a statement. One more than the cap
    # means too many to read.
    $names = [Collections.Generic.List[string]]::new()
    $assign = [regex]'\G\s*(?:(?:then|do|else|if|elif|while|until|time|!)\s+)*(?:(?:export|local|declare|typeset|readonly)(?=\s)\s*(?:-[A-Za-z]+\s+)*)?(?<n>[A-Za-z_]\w*)\+?=(?<v>(?:\\[\s\S]|\$''(?:[^''\\]|\\[\s\S])*''|"(?:[^"\\]|\\[\s\S])*"|''[^'']*''|[^\s"''\\])*)'
    foreach ($st in ($Text -split '[;&|){}\r\n]+|(?<!=)\(+')) {
        for ($m = $assign.Match($st, 0); $m.Success; $m = $assign.Match($st, $m.Index + $m.Length)) {
            if ($m.Groups['v'].Value -match '^\(?(?:\$?["'']|\\)*-' -and $m.Groups['n'].Value -notin $names) { $names.Add($m.Groups['n'].Value); if ($names.Count -gt 32) { return $names } }
        }
    }
    return $names
}

$deleteVerb = '(?i)^(.*[\\/])?(rm|rmdir|del|erase|rd|ri|Remove-Item|unlink|shred)(\.exe)?$|(\.|::)Delete$'
$cdVerb = '(?i)^(cd|chdir|Set-Location|sl|pushd|Push-Location|popd|Pop-Location|cd\.\.|cd\\)$'
$printer = '(?i)^(echo|printf|Write-Host|Write-Output|grep|rg|Select-String)(\.exe)?$'
$shellWord = '(?i)^(.*[\\/])?(sh|bash|zsh|dash|pwsh|powershell|cmd|wsl|iex|Invoke-Expression)(\.exe)?$'
$wrapper = '(?i)^(.*[\\/])?(sudo|command|exec|nohup|time|env|xargs)(\.exe)?$'
$interpreter = '(?i)^(.*[\\/])?(python[0-9.]*|py|node|perl|ruby|php|Rscript|lua)(\.exe)?$'
$shellOut = '(?i)os\.(system|popen|exec|spawn)|subprocess|popen|pty\.spawn|child_process|execSync|spawnSync|shell_exec|passthru|proc_open|Open3|\b(?:system|spawn|exec)\s*(?:["''($]|\{\s*["''$@]|qw\b|q[qw]?[^\w\s]|\w+\s*=>)|\bqx\b|%x[^\w\s]|`'
$searcher = '(?i)^(.*[\\/])?(grep|egrep|fgrep|rg|sed|Select-String|sls)(\.exe)?$'
$sedCmd = '(?:(?:\d+|\$|/(?:[^/\\]|\\.)*/)(?:\s*,\s*(?:\d+|\$|/(?:[^/\\]|\\.)*/))?\s*!?\s*)?(?:[pdPDnNgGhHxlq=]|s(?<d>[^\s\w\\])(?:(?!\k<d>)[^\\]|\\.)*\k<d>(?:(?!\k<d>)[^\\]|\\.)*\k<d>[gpiImM0-9]*)'
# A sed script the guard may hide: only addresses, s/// without the e or w flag, and commands
# that read or write no file and run nothing.
$plainSed = "^\s*$sedCmd(?:\s*;\s*$sedCmd)*\s*;?\s*$"

function Test-ShellFeed([string] $Text) {
    # Whether text piped into this command runs as shell commands: a shell, or a wrapper (sudo, env) running one.
    $words = @([regex]::Matches($Text, '"[^"]*"|''[^'']*''|\S+') | ForEach-Object { $_.Value.Trim('"', "'") })
    if (-not $words.Count) { return $false }
    if ($words[0] -match $shellWord) { return $true }
    if ($words[0] -match '(?i)(^|[\\/])sed(\.exe)?$' -and @($words | Select-Object -Skip 1 | Where-Object { $_ -match '^(\d+|\$)?e$' }).Count) { return $true }
    return $words[0] -match $wrapper -and @($words | Select-Object -Skip 1 | Where-Object { $_ -match $shellWord }).Count -gt 0
}

function Hide-HeredocBody([string] $Command) {
    # The body of a heredoc fed to an interpreter (python - <<'EOF') is its script, not shell
    # commands, when the marker is quoted so the shell expands nothing in it. A body fed to a
    # shell, piped anywhere, that shells out itself, or that never ends, stays in. Anything this
    # scan can't read for certain keeps every body: a tool other than Bash, a << it can't parse,
    # or a body inside ( ), { }, a loop or an if, or after $( ${ $[ (( <( >( @( or a backtick.
    if ($in.tool_name -ne 'Bash') { return $Command }
    $quoted = '\\[\s\S]|\$''(?:[^''\\]|\\[\s\S])*''|"(?:[^"\\]|\\[\s\S])*"|''[^'']*'''
    $scan = [regex]"$quoted|(?<![^\s;&|(])#[^\n]*|(?<!<)<<(?!<)(?<dash>-?)[ \t]*(?:(?:'(?<q>[^']+)'|`"(?<q>[^`"\\$``]+)`"|\\(?<q>[\w.-]+)|(?<u>[\w.-]+))(?=[\s;&|<>()]|$))?|[;&|()]|\n"
    $unsure = '\$[({\[]|[<>@!+*?]\(|\(\(|`|(^|[\s;&|(])(\{|do|then|else|elif|case|alias|function)(?=\s|$)|>\s*(?:\S*[/\\])?(python[0-9.]*|py|node|perl|ruby|php|Rscript|lua)(\.exe)?(?=[\s"'';&|]|$)|(^|[\s;&|(])(cp|mv|ln|install)\s[^;&|\n]*[\s/\\](python[0-9.]*|py|node|perl|ruby|php|Rscript|lua)(\.exe)?(?=[\s"'';&|]|$)|(^|[\s;&|(])tee[ \t]+(?:[^;&|\n]*[ \t/\\])?(python[0-9.]*|py|node|perl|ruby|php|Rscript|lua)(\.exe)?(?=[\s"'';&|]|$)|(^|[\s;&|(])dd\s[^;&|\n]*\bof=(?:\S*[/\\])?(python[0-9.]*|py|node|perl|ruby|php|Rscript|lua)(\.exe)?(?=[\s"'';&|]|$)'
    # A function definition f() { } is told apart from quoted text and comments, unless a quote is its name.
    $isUnsure = { param($s)
        $s -match $unsure -or ($s -replace '["''\\]', '') -match $unsure -or
        [regex]::Replace($s, "$quoted|(?<![^\s;&|(])#[^\n]*", { param($m) if ($m.Value[0] -ne '#' -and $s.Substring($m.Index + $m.Length) -match '^\s*\(') { $m.Value } else { ' ' } }) -match '[\w"'']\s*\(\s*\)'
    }
    $pending = @(); $cut = @(); $sep = 0; $pos = 0; $shown = ''; $depth = 0
    while ($pos -lt $Command.Length) {
        $m = $scan.Match($Command, $pos)
        if (-not $m.Success) { break }
        $shown += $Command.Substring($pos, $m.Index + $m.Length - $pos)
        $pos = $m.Index + $m.Length
        $v = $m.Value
        if ($v.StartsWith('<<')) {
            if (-not $m.Groups['q'].Success -and -not $m.Groups['u'].Success) { return $Command }
            $before = [regex]::Replace($Command.Substring($sep, $m.Index - $sep), $quoted, 'Q')
            # Only when the interpreter reads its script from the heredoc: python flags that take no
            # value, then nothing or - and the script's own arguments.
            $fed = @($before.Trim() -split '\s+')
            $words = @($fed | Select-Object -Skip 1)
            $dash = [array]::IndexOf($words, '-')
            $flags = if ($dash -ge 0) { @($words | Select-Object -First $dash) } else { $words }
            $ok = $m.Groups['q'].Success -and $depth -eq 0 -and $fed[0] -match $interpreter -and
                -not @($flags | Where-Object { $_ -ne '-u' -and -not ($fed[0] -match '(?i)python|(^|[\\/])py(\.exe)?$' -and $_ -cmatch '^-[IuBEsSOqbd]+$') }).Count
            $pending += [pscustomobject]@{ Marker = if ($m.Groups['q'].Success) { $m.Groups['q'].Value } else { $m.Groups['u'].Value }; Dash = [bool]$m.Groups['dash'].Value; Ok = $ok; At = $m.Index + $m.Length }
        }
        elseif ($v -match '^[;&|()]$') { $sep = $pos; if ($v -eq '(') { $depth++ } elseif ($v -eq ')') { $depth-- } }
        elseif ($v -eq "`n") {
            foreach ($h in $pending) {
                $rest = ($Command.Substring($h.At, $m.Index - $h.At) -replace '\\\r?\n', ' ').TrimEnd()
                $end = -1; $at = $pos
                while ($at -le $Command.Length) {
                    $nl = $Command.IndexOf("`n", $at); $stop = if ($nl -lt 0) { $Command.Length } else { $nl }
                    $l = $Command.Substring($at, $stop - $at).TrimEnd("`r")
                    if ($h.Dash) { $l = $l.TrimStart("`t") }
                    if ($l -ceq $h.Marker) { $end = $at; break }
                    if ($nl -lt 0) { break }
                    $at = $nl + 1
                }
                if ($end -lt 0) { return $Command }
                $body = $Command.Substring($pos, $end - $pos)
                # Any pipe out of it can run what it prints (| sh, | source /dev/stdin, | while read).
                if ($h.Ok -and $rest -notmatch '\|' -and $body -notmatch $shellOut -and -not (& $isUnsure $shown)) { $cut += , @($pos, $end) }
                else { $shown += $body }
                $nl = $Command.IndexOf("`n", $end); $pos = if ($nl -lt 0) { $Command.Length } else { $nl + 1 }
                $shown += $Command.Substring($end, $pos - $end)
            }
            $pending = @(); $sep = $pos
        }
    }
    if ($pending.Count) { return $Command }
    for ($i = $cut.Count - 1; $i -ge 0; $i--) { $Command = $Command.Remove($cut[$i][0], $cut[$i][1] - $cut[$i][0]) }
    return $Command
}

function Hide-Pattern([string] $Command, [bool] $Keep = $false) {
    # The quoted pattern of grep, rg, sed or Select-String is text to match, not a path. Where the
    # masker can't read the command for certain it masks nothing: a tool other than Bash or
    # PowerShell, a heredoc, or $( ${ $[ <( >( or a backtick (in PowerShell $( @( or a here-string).
    # A sed script that reads, writes or runs stays in too.
    $ps = $in.tool_name -eq 'PowerShell'
    if (-not $ps -and $in.tool_name -ne 'Bash') { return $Command }
    if ($ps -and $Command -match '[$@]\(|@[''"]') { return $Command }
    if (-not $ps -and $Command -match '\$[({\[]|[<>]\(|`|(?<!<)<<(?!<)') { return $Command }
    $esc = if ($ps) { '`' } else { '\\' }
    $words = if ($ps) { '(?:`[\s\S]|"(?:[^"`]|`[\s\S])*"|''[^'']*''|[^\s;&|"''`])+|[;&|\r\n]' } else { '(?:\\[\s\S]|\$''(?:[^''\\]|\\[\s\S])*''|"(?:[^"\\]|\\[\s\S])*"|''[^'']*''|[^\s;&|"''\\])+|[;&|\r\n]' }
    $tokens = @([regex]::Matches($Command, $words))
    $dashNames = if ($ps) { @() } else { @(Get-DashNames $Command) }
    $isSls = { param($c) $c -match '(?i)(^|[\\/])(Select-String|sls)$' }
    # GNU long options may be cut to any prefix (--rege=x is --regexp=x).
    $isLong = { param($v, $names) $v -cmatch '^--([a-z][a-z-]*)(=|$)' -and @($names | Where-Object { $_.StartsWith($Matches[1]) }).Count }
    # A statement that names its pattern by an option anywhere has no positional pattern: grep and
    # rg reorder options, and Select-String binds a positional to -Path once -Pattern is named.
    # rg --files and --type-list take no pattern, so every word in that statement is a path.
    $named = @{}; $noPattern = @{}; $id = 0; $cmd = $null; $ended = $false
    foreach ($w in $tokens) {
        $v = $w.Value
        if ($v -match '^[;&|\r\n]$') { $id++; $cmd = $null; $ended = $false; continue }
        if ($null -eq $cmd) { $cmd = $v.TrimStart('('); continue }
        if ($v -ceq '--') { $ended = $true }
        if ($ended) { continue }
        if ($cmd -match '(?i)(^|[\\/])rg(\.exe)?$' -and $v -cin '--files', '--type-list') { $noPattern[$id] = $true }
        if (& $isSls $cmd) { if ($v -match '(?i)^-Patt') { $named[$id] = $true } }
        elseif ($v -cmatch '^-[A-Za-z]*[ef]' -or (& $isLong $v 'regexp', 'expression', 'file')) { $named[$id] = $true }
    }
    $chars = $Command.ToCharArray()
    $searching = $false; $start = $true; $id = 0
    foreach ($w in $tokens) {
        $v = $w.Value
        if ($v -match '^[;&|\r\n]$') { $start = $true; $id++; continue }
        if ($start) { $start = $false; $cmd = $v.TrimStart('('); $searching = $cmd -match $searcher -and -not $noPattern[$id]; $sls = & $isSls $cmd; $sed = $cmd -match '(?i)(^|[\\/])sed(\.exe)?$'; $given = [bool]$named[$id]; $next = ''; $ended = $false; continue }
        if (-not $searching) { continue }
        # A redirection is no pattern, and a bare < or > takes the next word.
        if ($v -match '^\d*[<>]') { $next = if ($v -match '^\d*[<>]+$') { 'skip' } else { '' }; continue }
        $mask = $false
        if ($next -eq 'skip') { $next = ''; continue }
        if ($next -eq 'pattern') { $next = ''; $mask = $true }
        elseif ($ended) { if (-not $given) { $mask = $true; $given = $true } }
        elseif ($v -ceq '--') { $ended = $true; continue }
        elseif ($sls) {
            if ($v -match '(?i)^-Patt(e|er|ern)?$') { $next = 'pattern'; $given = $true; continue }
            elseif ($v -match '(?i)^-Patt(e|er|ern)?:') { $mask = $true; $given = $true }
            elseif ($v -match '(?i)^-(\w+)$' -and @('Path', 'PSPath', 'LP', 'LiteralPath', 'Encoding' | Where-Object { $_.StartsWith($Matches[1], 'OrdinalIgnoreCase') }).Count) { $next = 'skip'; continue }
            elseif ($v.StartsWith('-')) { continue }
            elseif (-not $given) { $mask = $true; $given = $true }
        }
        elseif ((& $isLong $v 'regexp', 'expression') -and $v -notmatch '=') { $next = 'pattern'; $given = $true; continue }
        elseif (& $isLong $v 'regexp', 'expression') { $mask = $true; $given = $true }
        elseif ((& $isLong $v 'file') -and $v -notmatch '=') { $next = 'skip'; $given = $true; continue }
        elseif ((& $isLong $v 'file') -or $v -cmatch '^-[ef].|^-[A-Za-z]*[ef][A-Za-z]*$') {
            # -e or -f alone, in a cluster (-ve) or with its value attached (-efoo): the pattern is given.
            $given = $true
            if ($v -cmatch '^-[a-dg-zA-Z]*[ef]$') { $next = if ($v[-1] -ceq 'e') { 'pattern' } else { 'skip' } }
            continue
        }
        elseif ($v.StartsWith('-')) { if ($v -cmatch '^-[ABCDdmgtT]$' -or ($v -notmatch '=' -and (& $isLong $v 'glob', 'iglob', 'type', 'type-not', 'max-count', 'exclude-from', 'ignore-file', 'pre'))) { $next = 'skip' }; continue }
        elseif ($v -cmatch '^["'']-') { continue }
        elseif (-not $given) { $mask = $true; $given = $true }
        $plain = $v -replace ($esc + '[\s\S]'), ''
        # PowerShell hands a quoted glob to an msys grep, which expands it itself.
        if (-not $mask -or $plain -notmatch '["'']' -or (-not $ps -and $v -match '^"\$(\w+)"$' -and $Matches[1] -in $dashNames) -or ($ps -and $cmd -match '(?i)(^|[\\/])(e?grep|fgrep)(\.exe)?$' -and $plain -match '[*?\[]' -and $plain.Contains('/')) -or ($plain -replace '"[^"]*"|''[^'']*''', '') -match '[<>]' -or $v -match '\$\(|`' -or ($Keep -and -not $ps -and ($plain -replace '"[^"]*"|''[^'']*''', '') -match '\$[{A-Za-z_0-9@*#]')) { continue }
        if ($sed -and -not ($v -match '^''(.*)''$|^"(.*)"$' -and ($Matches[1] + $Matches[2]) -match $plainSed)) { continue }
        for ($c = $w.Index; $c -lt $w.Index + $w.Length; $c++) { $chars[$c] = ' ' }
    }
    return [string]::new($chars)
}

function Get-SearchPaths([string[]] $W, [bool] $Rg) {
    # The words of a grep or rg command that can be paths: not options, option values or the
    # pattern. An option the guard doesn't know takes the next word as its value, so that word
    # is never a path.
    $value = if ($Rg) { 'ACEefgjMmrtTd' } else { 'ABCDdefm' }
    $flag = if ($Rg) { 'abcFhHiIlLnNopPqsSuUvVwxz0' } else { 'EFGPivwxyczZLlonqsbHhrRIaUuTV0123456789' }
    $longValue = if ($Rg) { 'after-context before-context context encoding regexp file glob iglob jobs max-count max-columns max-depth maxdepth max-filesize replace type type-not type-add type-clear threads sort sortr color colors pre pre-glob path-separator ignore-file engine context-separator field-context-separator field-match-separator dfa-size-limit regex-size-limit hyperlink-format generate' } else { 'regexp file include exclude exclude-from exclude-dir max-count after-context before-context context label binary-files devices directories group-separator' }
    $longFlag = if ($Rg) { 'hidden no-ignore no-ignore-vcs no-ignore-dot no-ignore-global no-ignore-parent no-ignore-files no-ignore-exclude no-messages no-heading heading line-number no-line-number with-filename no-filename count count-matches files-with-matches files-without-match files type-list fixed-strings ignore-case smart-case case-sensitive word-regexp line-regexp invert-match only-matching quiet text binary follow null column no-column json stats trim pretty vimgrep multiline multiline-dotall no-config unrestricted one-file-system sort-files no-unicode pcre2 no-pcre2 crlf null-data passthru no-binary no-follow debug trace version help search-zip no-search-zip byte-offset include-zero block-buffered line-buffered mmap no-mmap auto-hybrid-regex no-require-git require-git glob-case-insensitive no-glob-case-insensitive no-encoding no-pre no-context-separator' } else { 'recursive dereference-recursive ignore-case no-ignore-case invert-match word-regexp line-regexp count color colour files-with-matches files-without-match only-matching quiet silent no-messages byte-offset with-filename no-filename line-number initial-tab null text null-data extended-regexp fixed-strings basic-regexp perl-regexp line-buffered unix-byte-offsets version help' }
    $longValue = @($longValue -split ' '); $all = $longValue + @($longFlag -split ' ')
    $paths = [Collections.Generic.List[string]]::new(); $given = $false; $ends = $false; $skip = $false
    foreach ($t in @($W | Select-Object -Skip 1)) {
        if ($skip) { $skip = $false; continue }
        if (-not $ends -and $t -ceq '--') { $ends = $true; continue }
        if ($ends -or $t.Length -lt 2 -or -not $t.StartsWith('-')) { $paths.Add($t); continue }
        if ($t.StartsWith('--')) {
            $n = $t.Substring(2); $attached = $n.EndsWith('~v'); if ($attached) { $n = $n.Substring(0, $n.Length - 2) }
            $hit = @(if ($n -in $all) { $n } else { $all | Where-Object { $n -and $_.StartsWith($n) } })
            if ($hit.Count -eq 1 -and $hit[0] -in 'regexp', 'file', 'files', 'type-list') { $given = $true }
            if (-not $attached -and ($hit.Count -ne 1 -or $hit[0] -in $longValue)) { $skip = $true }
        }
        else {
            for ($k = 1; $k -lt $t.Length; $k++) {
                if ($value.Contains($t[$k])) { if ($t[$k] -ceq 'e' -or $t[$k] -ceq 'f') { $given = $true }; $skip = $k -eq $t.Length - 1; break }
                if (-not $flag.Contains($t[$k])) { $skip = $k -eq $t.Length - 1; break }
            }
        }
    }
    if (-not $given -and $paths.Count) { $paths.RemoveAt(0) }
    return $paths
}

function Get-DeleteTargets([string[]] $Tokens, [int] $From, [string] $Verb) {
    $cmdFlags = $Verb -match '(?i)^(del|erase|rd|rmdir)(\.exe)?$'
    $call = $Verb -match '(?i)Delete$'
    $ends = $false
    for ($k = $From; $k -lt $Tokens.Count; $k++) {
        $t = $Tokens[$k]
        if ($t -eq '(') { if (-not $call) { '$(' }; continue }
        if ($t -in ')', '{', '}') { continue }
        if (-not $ends -and $t -eq '--') { $ends = $true; continue }
        if (-not $ends -and $t -match '^-[A-Za-z]+:(.+)$') { $t = $Matches[1] }
        elseif (-not $ends -and $t.StartsWith('-')) { continue }
        if ($cmdFlags -and $t -match '^/[A-Za-z?](:.*)?$') { continue }
        if ($t -match '(?i)^\$(true|false|null)$') { continue }
        $t
    }
}

function Join-Base([string] $Base, [string] $Path) {
    if ([IO.Path]::IsPathRooted($Path) -or $Path -eq '~' -or $Path.StartsWith('~\')) { return $Path }
    return [IO.Path]::Combine($Base, $Path)
}

$unresolved = '[$`%(]|^(//|\\\\)|^~[^/\\]|^[A-Za-z][\w.\\-]+:'

function Move-Base([string] $Base, [string] $To) {
    # Where a cd, git -C or --work-tree to $To leaves relative paths; '' when that isn't known.
    if (-not $To -or $To -eq '-' -or $To -match $unresolved) { return '' }
    $d = ConvertTo-PathText $To
    if (-not $Base -and (Join-Base 'x' $d) -ne $d) { return '' }
    return Join-Base $Base $d
}

function Read-CdWord([string] $Raw) {
    # The one word the shell makes of a cd destination: brace list, escapes and quotes resolved. A
    # list that makes more words fails the cd, so the folder isn't known.
    if ($in.tool_name -ne 'PowerShell') {
        $x = Add-BraceWords $Raw
        if ($x -cne $Raw) {
            $alts = @(($x -split "`n")[-1] -split ' ' | Where-Object { $_ })
            if ($alts.Count -ne 1) { return '' }
            $Raw = $alts[0]
        }
    }
    # In Bash, a destination with backslash separators and no slash is a Windows path, not escapes; so is
    # one that starts with a drive, where a $HOME was expanded to it.
    if ($in.tool_name -ne 'PowerShell') {
        if ($Raw -match '^["'']?[A-Za-z]:\\' -or ($Raw -notmatch '/' -and $Raw -match '\\')) { return $Raw -replace '["'']', '' }
    }
    return (Remove-Escapes $Raw) -replace '["'']', ''
}

function Select-CdWords([string[]] $Words) {
    foreach ($x in $Words) {
        if ($x -in ')', '{', '}') { continue }
        if ($x -match '^-[A-Za-z]+:(.+)$') { $Matches[1] } elseif ($x -ne '-' -and $x.StartsWith('-')) { continue } else { $x }
    }
}

function Get-CommandPosition([string[]] $T, [int] $K, [bool] $Loose) {
    # 'yes' where a shell runs the word as a command, 'no' only where it is an argument to a
    # command that prints or searches text (echo rm), 'maybe' everywhere else.
    if ($K -eq 0 -or $T[$K - 1] -match '(?i)^(\{|\(|\.|!|then|do|else|if|while|until|sudo|command|builtin|exec|nohup|time|env|eval|iex|Invoke-Expression|xargs|-exec|-execdir|-ok|-okdir|/c|/k|-c|-Command)$') { return 'yes' }
    if (-not $Loose -and $T[0] -match $printer -and -not @($T -eq '--pre').Count) { return 'no' }
    return 'maybe'
}

function Test-DeleteTarget([string] $Token, [string] $Base, [string] $Workspace) {
    if ($Token -match '[$`%]') { return "'$Token' is a variable or command output" }
    if ($Token -match '^(//|\\\\)') { return "'$Token' is a network or device path" }
    if ($Token -match '^~[^/\\]') { return "'$Token' is a ~ form the guard doesn't resolve" }
    if ($Token -match '^[A-Za-z][\w.\\-]+:') { return "'$Token' is not a plain file path" }
    $p = ConvertTo-PathText $Token
    $wild = $p.IndexOfAny([char[]]'*?[')
    if ($wild -ge 0) { $cut = $p.Substring(0, $wild).LastIndexOf('\'); $p = if ($cut -ge 0) { $p.Substring(0, $cut + 1) } else { '.' } }
    if (-not $Base -and (Join-Base 'x' $p) -ne $p) { return "'$Token' is relative to a folder the guard can't follow" }
    try { $p = Resolve-DsrRealPath (Join-Base $Base $p) } catch { return "'$Token' can't be resolved" }
    if (-not $p) { return "'$Token' can't be resolved" }
    foreach ($d in @(@($denied) + @($editOnly) | Where-Object { $_ })) {
        if ((Test-DsrUnder $d $p) -or (Test-DsrUnder $p $d)) { Out-Deny "dossier-shellguard: deleting '$Token' would reach $d, which this home is kept out of or may only read. Don't work around that; tell the user." }
    }
    if (-not $Workspace) { return "no workspace root was given to the guard" }
    if ([string]::Equals($p, $Workspace, [StringComparison]::OrdinalIgnoreCase)) { return "'$Token' is the whole workspace" }
    if (Test-DsrUnder $p $Workspace) { return $null }
    return "'$Token' is outside $Workspace"
}

function Get-DeleteVerdict([string] $Command, [string] $Cwd, [string] $Workspace, [Collections.Generic.List[object]] $Trail = $null) {
    # Why the deletes in $Command need the user's OK; nothing when every target is inside $Workspace.
    # $Trail, when given, gets each statement's text with the folder it starts and ends in.
    $statements = (Expand-HomeVars $Command) -replace '[0-9*]?>>?\s*(&[0-9]|[^\s;|&]+)', ' ' -split '[;&\r\n]+'
    $segments = @(foreach ($st in $statements) {
        $parts = $st -split '\|'
        # Text piped into a shell runs as commands, so every word in the statement counts.
        $feeds = @($parts | Select-Object -Skip 1 | Where-Object { Test-ShellFeed $_ }).Count -gt 0
        for ($i = 0; $i -lt $parts.Count; $i++) { [pscustomobject]@{ Text = $parts[$i]; Piped = $i -gt 0; Feeds = $feeds } }
    })
    # The folder relative paths resolve against; a cd moves it for the statements after it, and
    # one the guard can't follow leaves it unknown ('').
    $here = $Cwd; $hereX = $Cwd
    foreach ($s in $segments) {
        $seg = $s.Text
        # rg --pre runs a program on every file it searches, so its value is a command.
        $ms = [regex]::Matches($seg, '"[^"]*"|''[^'']*''|[(){}]|[^\s"'',(){}]+')
        $tokens = @($ms | ForEach-Object { if ($_.Value -match '^--pre=(.*)$') { '--pre'; $Matches[1] } else { $_.Value } } | Where-Object { $_ })
        $t = @($tokens | ForEach-Object { $_.Trim('"', "'") })
        # A quoted command (cmd /c "rd /s /q x", bash -c "rm x") is judged as a command of its own.
        # Text that is only printed or searched is skipped, unless double quotes hold $( or a
        # backtick, which both shells run.
        $printed = $t.Count -and $t[0] -match $printer -and -not $s.Feeds -and -not @($t -eq '--pre').Count
        foreach ($q in $tokens) {
            if ($q -match '^["''].*\s' -and (-not $printed -or $q -match '^".*(\$\(|`)')) { Get-DeleteVerdict $q.Trim('"', "'") $here $Workspace; if ($hereX -cne $here) { Get-DeleteVerdict $q.Trim('"', "'") $hereX $Workspace } }
        }
        $before = $here; $beforeX = $hereX
        $at = { param($re) for ($k = 0; $k -lt $t.Count; $k++) { if ($t[$k] -match $re) { return $k } }; return -1 }
        $git = & $at '(?i)^git(\.exe)?$'; $find = & $at '(?i)^find(\.exe)?$'; $xargs = & $at '(?i)^xargs(\.exe)?$'
        $loose = { param($k) $s.Feeds -or ($xargs -ge 0 -and $k -gt $xargs) -or ($find -ge 0 -and $k -gt $find) }
        # A quoted word is a command only where one is run: first in the segment (after & or .).
        $verbs = @(for ($k = 0; $k -lt $t.Count; $k++) {
            $w = $tokens[$k].TrimStart('`')
            if ($w -notmatch $deleteVerb) { if ($t[$k] -match $deleteVerb -and ($k -eq 0 -or $t[$k - 1] -in '.', '--pre')) { $k }; continue }
            if ($w -match '(?i)Delete$' -or $tokens[$k].StartsWith('`') -or (Get-CommandPosition $t $k (& $loose $k)) -ne 'no') { $k }
        })

        for ($k = 0; $k -lt $t.Count; $k++) {
            if ($tokens[$k] -notmatch $cdVerb) { continue }
            $pos = Get-CommandPosition $t $k (& $loose $k)
            if ($pos -eq 'no') { continue }
            if ($t[$k] -match '(?i)^cd\.\.$') { $here = if ($pos -eq 'yes') { Move-Base $here '..' } else { '' }; $hereX = if ($pos -eq 'yes') { Move-Base $hereX '..' } else { '' }; continue }
            if ($t[$k] -match '(?i)^cd\\$') { $here = ''; $hereX = ''; continue }
            # Tokens that touch make one word (../"clients", cl{i..i}ents); a ( or ) stands alone.
            $words = [Collections.Generic.List[string]]::new(); $heads = [Collections.Generic.List[string]]::new()
            for ($j = $k + 1; $j -lt $t.Count; $j++) {
                if ($words.Count -and $ms.Count -eq $tokens.Count -and $ms[$j].Index -eq $ms[$j - 1].Index + $ms[$j - 1].Length -and $tokens[$j] -notin '(', ')' -and $tokens[$j - 1] -notin '(', ')') { $words[$words.Count - 1] = $(if ($tokens[$j] -match '^["'']') { $words[$words.Count - 1].TrimEnd('$') } else { $words[$words.Count - 1] }) + $tokens[$j]; $heads[$heads.Count - 1] = $t[$j] } else { $words.Add($tokens[$j]); $heads.Add($t[$j]) }
            }
            # The destination as each token reads on its own ($heads) is followed beside the joined word
            # with its escapes and quotes resolved, never in its place.
            $dest = @(Select-CdWords $heads); $destX = @(Select-CdWords $words)
            if ($pos -eq 'maybe' -or $t[$k] -match '(?i)^(popd|Pop-Location)$' -or -not $dest.Count -or $dest -contains '(') { $here = ''; $hereX = ''; continue }
            $here = Move-Base $here $dest[-1]
            $hereX = if ($destX.Count) { Move-Base $hereX (Read-CdWord $destX[-1]) } else { '' }
        }
        if ($null -ne $Trail) { $Trail.Add([pscustomobject]@{ Text = $seg; Before = $before; After = $here; BeforeX = $beforeX; AfterX = $hereX }) }

        $targets = @(); $base = $here; $judged = $false
        if ($git -ge 0) {
            if (@($t[0..$git] | Where-Object { $_ -match '^GIT_(DIR|WORK_TREE)=' }).Count) { $base = '' }
            $k = $git + 1
            while ($k -lt $t.Count -and $t[$k].StartsWith('-')) {
                $o = $t[$k]; $v = $null
                if ($o -match '^(--[\w-]+)=(.*)$') { $o = $Matches[1]; $v = $Matches[2] }
                elseif ($o -cin '-C', '-c', '--git-dir', '--work-tree', '--namespace', '--super-prefix', '--config-env' -and $k + 1 -lt $t.Count) { $k++; $v = $t[$k] }
                if ($o -cin '-C', '--work-tree') { $base = Move-Base $base $v }
                elseif ($o -ceq '--git-dir') { $base = '' }
                $k++
            }
            if ($k -lt $t.Count -and $t[$k] -in 'rm', 'clean') {
                $judged = $true
                $targets = @(Get-DeleteTargets $t ($k + 1) 'git')
                if (-not $targets.Count) { $targets = @('.') }
            }
        }
        if (-not $judged -and $find -ge 0 -and ($t -contains '-delete' -or @($verbs | Where-Object { $_ -gt $find }).Count)) {
            $judged = $true
            $k = $find + 1
            while ($k -lt $t.Count -and $t[$k] -cmatch '^-([HLP]|D|O\d*)$') { if ($t[$k] -ceq '-D') { $k++ }; $k++ }
            for (; $k -lt $t.Count -and -not $t[$k].StartsWith('-') -and $t[$k] -notin '!', '\', '('; $k++) { $targets += $t[$k] }
            if (-not $targets.Count) { $targets = @('.') }
        }
        if (-not $judged -and $xargs -ge 0 -and @($verbs | Where-Object { $_ -gt $xargs }).Count) {
            "xargs $($t[$verbs[-1]]) deletes paths it reads from its input"; continue
        }
        if (-not $judged) {
            foreach ($v in $verbs) {
                $named = @(Get-DeleteTargets $t ($v + 1) $t[$v])
                # With no path named, only a pipe or the object a .Delete() is called on supplies one.
                if (-not $named.Count) { if ($s.Piped -or $t[$v] -match '(?i)Delete$') { "$($t[$v]) deletes what it's handed, so its targets aren't known" }; continue }
                $targets += $named
            }
        }
        foreach ($x in $targets) { Test-DeleteTarget $x $base $Workspace; if ($base -ceq $here -and $hereX -cne $here) { Test-DeleteTarget $x $hereX $Workspace } }
    }
}

function Complete-Guard {
    $ws = if ($WorkspaceRoot) { Resolve-DsrRealPath $WorkspaceRoot } else { '' }
    $why = @(Get-DeleteVerdict (Hide-HeredocBody $command) $cwd $ws | Where-Object { $_ } | Select-Object -Unique)
    # The first pass read relative words from the session's folder; a cd moves them for the statements after it.
    # The statements are cut from the command with its patterns hidden, so a quoted | or ; isn't a cut.
    if ($denied.Count -or $editOnly.Count) {
        $trail = [Collections.Generic.List[object]]::new()
        $null = Get-DeleteVerdict (Hide-Pattern (Hide-HeredocBody $command)) $cwd $ws $trail
        foreach ($r in $trail) {
            foreach ($b in @($r.Before, $r.After, $r.BeforeX, $r.AfterX) | Select-Object -Unique) {
                if (-not $b -or $b -eq $cwd) { continue }
                if ($denied.Count) { Test-NamedPaths (Add-BraceWords $r.Text) $b }
                if ($editOnly.Count) { Test-WritePaths (Add-BraceWords $r.Text) $b }
            }
        }
    }
    if ($why.Count) { Out-Ask ("dossier-shellguard: this delete reaches past the workspace, so it needs the user's OK: " + ($why -join '; ') + '.') }
    exit 0
}

function ConvertFrom-RulePath([string] $Rule, [string] $Kind) {
    # Read(//c/x/y/**) -> C:\x\y ; Read(~/x) -> <home>\x ; anything else (project-relative, inner wildcards) -> $null
    $m = [regex]::Match($Rule, '^\s*(' + $Kind + ')\((.*)\)\s*$')
    if (-not $m.Success) { return $null }
    $p = $m.Groups[2].Value -replace '/\*\*?$', ''
    if ($p -match '[*?\[]') { return $null }
    if ($p -match '^//([A-Za-z])(/.*)?$') { return Resolve-DsrPath ($Matches[1].ToUpper() + ':' + $(if ($Matches[2]) { $Matches[2] } else { '/' })) }
    if ($p -eq '~' -or $p.StartsWith('~/')) { return Resolve-DsrPath $p }
    return $null
}

try {
    $in = [Console]::In.ReadToEnd() | ConvertFrom-Json
    $command = [string]$in.tool_input.command
    if (-not $command) { exit 0 }
    $cwd = if ($in.cwd) { [string]$in.cwd } else { (Get-Location).ProviderPath }

    $homePath = if ($env:CLAUDE_CONFIG_DIR) { Resolve-DsrPath $env:CLAUDE_CONFIG_DIR } else { Resolve-DsrPath '~/.claude' }
    $settingsFile = Join-Path $homePath 'settings.json'
    if (-not (Test-Path -LiteralPath $settingsFile)) { Complete-Guard }
    $s = [IO.File]::ReadAllText($settingsFile) | ConvertFrom-Json
    $rules = @(); if ($s -and $s.permissions -and $s.permissions.deny) { $rules = @($s.permissions.deny) }
    $denied = @($rules | ForEach-Object { ConvertFrom-RulePath ([string]$_) 'Read' } | Where-Object { $_ } | Select-Object -Unique)
    $editOnly = @($rules | ForEach-Object { ConvertFrom-RulePath ([string]$_) 'Edit' } | Where-Object { $_ } | Select-Object -Unique |
        Where-Object { $p = $_; -not @($denied | Where-Object { Test-DsrUnder $p $_ }).Count })
    if (-not $denied.Count -and -not $editOnly.Count) { Complete-Guard }

    $text = ConvertTo-PathText (Expand-HomeVars $command)

    function Get-Hit([string] $Path) { foreach ($d in $denied) { if (Test-DsrUnder $Path $d) { return $d } }; return $null }
    function Get-Holder([string] $Path) { foreach ($d in $denied) { if ((Test-DsrUnder $d $Path) -and -not (Test-DsrUnder $Path $d)) { return $d } }; return $null }
    function Test-NamedPaths([string] $Pre, [string] $Base) {
        # A word that names a denied path, or holds a wildcard that can reach one. Relative words are
        # read from $Base, or from the session's folder when it is empty. Quotes are dropped in a
        # second pass, so "clients"/* is read as the one word the shell makes of it, and escapes in a third.
        $from = if ($Base) { " (after a cd, from $Base)" }
        $text = ConvertTo-PathText $Pre
        $joined = ConvertTo-PathText ($Pre -replace '["'']', '')
        $unescaped = ConvertTo-PathText ((Remove-Escapes $Pre) -replace '["'']', '')
        $views = @($text); if ($joined -cne $text) { $views += $joined }
        $extra = $unescaped -cne $text -and $unescaped -cne $joined
        if ($extra) { $views += $unescaped }
        foreach ($view in $views) {
            foreach ($m in [regex]::Matches($view, '[^\s"''`;|&()<>,=]+')) {
                # What follows an @ is a path too, for curl's -d @file, -F f=@file and -H @file.
                $names = [Collections.Generic.List[string]]::new()
                if (-not $m.Value.StartsWith('-')) { $names.Add($m.Value) }
                for ($at = $m.Value.IndexOf('@'); $at -ge 0; $at = $m.Value.IndexOf('@', $at + 1)) { $names.Add($m.Value.Substring($at + 1)) }
                foreach ($t in $names) {
                    # A URL-shaped word with .. segments is a path to Windows, which collapses them past the scheme.
                    $url = $t -match '^[A-Za-z][A-Za-z0-9+.-]+:'
                    if ($t.StartsWith('-') -or ($url -and $t -notmatch '\\\.\.(\\|$)')) { continue }
                    $wild = if ($url) { -1 } else { $t.IndexOfAny([char[]]'*?[') }
                    try {
                        if ($wild -ge 0) {
                            # Dropping the separators of a Windows path in Bash leaves C:Temp*, which is no path.
                            if ($extra -and $view -ceq $unescaped -and $t -match '^[A-Za-z]:[^\\]') { continue }
                            $fixed = $t.Substring(0, $wild); $cut = $fixed.LastIndexOf('\')
                            $fixed = if ($cut -ge 0) { $fixed.Substring(0, $cut + 1) } else { '.' }
                            $p = Resolve-DsrPath $(if ($Base) { Join-Base $Base $fixed } else { $fixed })
                            $h = (Get-Hit $p) ?? (Get-Holder $p)
                            if ($h) { Out-Deny ("dossier-shellguard: the wildcard in '$t' can reach $h$from. " + ($script:why -f $h)) }
                            continue
                        }
                        $p = Resolve-DsrPath $(if ($Base) { Join-Base $Base $t } else { $t })
                    } catch { continue }
                    if (-not $p) { continue }
                    $h = Get-Hit $p
                    if ($h) { Out-Deny ("dossier-shellguard: '$t' is inside $h$from. " + ($script:why -f $h)) }
                }
            }
        }
    }
    $why = 'This home''s deny rules keep it out of {0}. Don''t work around that; tell the user, who can relaunch with cc in the folder that owns it.'

    foreach ($d in $denied) {
        if ($text -match ('(?i)' + [regex]::Escape($d) + '(?=$|[\\\s"''`;|&)>,*?\]])')) { Out-Deny ("dossier-shellguard: the command names $d. " + ($why -f $d)) }
    }
    $pre = Add-BraceWords (Expand-HomeVars (Hide-Pattern $command))
    $text = ConvertTo-PathText $pre

    if (Test-Path -LiteralPath $cwd) { Set-Location -LiteralPath $cwd; [Environment]::CurrentDirectory = (Get-Location).ProviderPath }

    # Edit-only paths (a product path a client may read) stop commands that look like writes.
    $writes = '(?i)(^|[\s;|&(])((Set-Content|Add-Content|Out-File|New-Item|Remove-Item|Move-Item|Copy-Item|Rename-Item|Clear-Content|ni|rm|rmdir|del|mv|cp|mkdir|touch|tee|truncate|ln|patch|git\s+(-C\s+\S+\s+)?(add|commit|push|pull|merge|rebase|reset|checkout|switch|restore|clean|apply|am|stash|cherry-pick|revert|rm|mv|init|clone))(?=\s|$)|sed\s+[^;|&]*-i)|(?<![0-9])>(?!&)'
    function Test-WritePaths([string] $Pre, [string] $Base) {
        # Read like Test-NamedPaths: quotes dropped in a second pass, escapes in a third, relative words from $Base.
        $views = @(ConvertTo-PathText $Pre; ConvertTo-PathText ($Pre -replace '["'']', ''); ConvertTo-PathText ((Remove-Escapes $Pre) -replace '["'']', '')) | Select-Object -Unique
        foreach ($view in $views) {
            if ($view -notmatch $writes) { continue }
            $here = Resolve-DsrPath $(if ($Base) { $Base } else { $cwd })
            foreach ($d in $editOnly) { if (Test-DsrUnder $here $d) { Out-Deny "dossier-shellguard: this home may read $d but not change it, and this command looks like a write from inside it. Tell the user; changes to it go through its owner's home." } }
            foreach ($t in ($view -split '[\s"''`;|&()<>,=]+')) {
                if (-not $t -or $t.StartsWith('-') -or $t -match '^[A-Za-z][A-Za-z0-9+.-]+:') { continue }
                $w = $t -replace '[*?\[].*$', ''
                try { $p = Resolve-DsrPath $(if ($Base) { Join-Base $Base $w } else { $w }) } catch { continue }
                if (-not $p) { continue }
                foreach ($d in $editOnly) { if (Test-DsrUnder $p $d) { Out-Deny "dossier-shellguard: this home may read $d but not change it, and this command looks like a write to '$t'. Tell the user; changes to it go through its owner's home." } }
            }
        }
    }
    if ($editOnly.Count) { Test-WritePaths $pre '' }

    Test-NamedPaths $pre ''

    # Only what the shell runs can be recursive: not an interpreter's heredoc script. Matched before
    # ConvertTo-PathText, which turns dir's /s into a drive.
    $runText = Expand-HomeVars (Hide-Pattern (Hide-HeredocBody $command) $true)
    $shellPre = Add-BraceWords $runText
    $shellText = ConvertTo-PathText $shellPre
    $shellJoined = ConvertTo-PathText ($shellPre -replace '["'']', '')
    $shellEsc = ConvertTo-PathText ((Remove-Escapes $shellPre) -replace '["'']', '')
    # The rest of one command: quoted words whole, escapes and line continuations, no newline or
    # separator. A quote with no partner is plain text. Bash strips quotes, so "-r" is still a flag.
    # A newline inside brackets, braces or a here-string or after a trailing comma, or an unknown
    # tool, gets the broad form.
    $ps = $in.tool_name -eq 'PowerShell'
    $tail = if ($ps) { '(?:`(?:\r\n|[\s\S])|"(?:[^"`]|`[\s\S])*"|''[^'']*''|"(?![^"]*")|''(?![^'']*'')|[^;|&\r\n"''`])*' } else { '(?:\\(?:\r\n|[\s\S])|"(?:[^"\\]|\\[\s\S])*"|\$''(?:[^''\\]|\\[\s\S])*''|''[^'']*''|"(?![^"]*")|''(?![^'']*'')|\$(?!''(?:[^''\\]|\\[\s\S])*'')|[^;|&\r\n"''\\$])*' }
    # A flag counts after whitespace, or when it is glued to a word that holds anything the shell
    # or PowerShell expands or joins ($ { } ( ) , a quote beside the flag): that word may become -r.
    $glue = '\S*[^\s\w.\-/\\:~="'']\S*'
    $open = if ($ps) { "(?<=(?:[\s`"'\)\]\}]|$glue)-?)" } else { "(?:(?:\\|[`"'])-?|(?<=(?:\s|$glue)-?))" }
    $broad = $false
    if ($in.tool_name -notin 'Bash', 'PowerShell' -or ($runText -match '\n' -and $runText -match $(if ($ps) { '\(|@[''"]|\{|<#|,\s*(?:#|\r?\n)' } else { '[(`]|\$[{\[]' }))) { $tail = '[^;|&]*'; $open = ''; $broad = $true }
    # A flag cluster may hold quotes, since Bash joins ls -l"R" into -lR. -Depth (any prefix from -De)
    # implies -Recurse, and a splatted @name may hold either.
    $cl = '-(?:[a-zA-Z]|"[a-zA-Z]*"|''[a-zA-Z]*'')*(?:[rR]|"[a-zA-Z]*[rR][a-zA-Z]*"|''[a-zA-Z]*[rR][a-zA-Z]*'')'
    $dp = 'de(?:p(?:t(?:h)?)?)?(?![A-Za-z])'
    $sp = '(?<=[\s(])@[A-Za-z_]'
    # In Bash an unquoted $var may hold a flag (x="-r ."; grep foo $x).
    # Also an expansion inside double quotes where the word starts with a dash (-"$x", "-$x"), $(cmd) and ${!x}.
    $var = if ($ps) { '(?!)' } else { '(?:\$(?<=[\s(](?:[^\s"''\\$]|\\[\s\S]|\$(?![{(A-Za-z_0-9@*#''])|\$''(?:[^''\\]|\\[\s\S])*''|''[^'']*''|"(?:[^"\\]|\\[\s\S])*")*\$)(?:\{!?|\(\s*)?[A-Za-z_0-9@*#]|"(?:(?<=[\s(]-(?:[^\s"''\\$]|\\[\s\S]|\$(?![{(A-Za-z_0-9@*#''])|\$''(?:[^''\\]|\\[\s\S])*''|''[^'']*''|"(?:[^"\\]|\\[\s\S])*"){0,6}")|(?<=[\s(]")(?=-))(?:[^"\\]|\\[\s\S])*\$(?:\{!?)?[A-Za-z_0-9@*#])' }
    $flag = '(?:<open>-(?:r|<dp>)|<sp>)'
    $dir = 'dir\b<tail>(<flag>|(?<=(?:\s|\bdir)(?:/[^\s/;|&"'']*)*)/s(?=[\s/;|&)"'']|$))'
    $verbs = '((rg|ag|find|tree|du|robocopy|xcopy|tar|zip|7z|Compress-Archive)(?=<e>)|Copy-Item\b<tail>(?:<open>-r|<sp>)|cp\s+(?:<cl>|<tail><var>)|(?:e|f)?grep\s<tail>(?:<open><cl>|<open>-[a-zA-Z]*d\s*["'']?rec|<var>)|ls\s<tail>(?:<open><cl>|<open>-<dp>|<sp>|<var>)|Get-ChildItem\b<tail><flag>|gci\b<tail><flag>|<dir>|Select-String\b<tail><open>-r)'
    # A quoted command after a shell's -c (sh -c "rg x") is a command too, and so is perl's
    # system qq{rg x}, exec { "rg" } ..., system { $p } "rg", "x" and system rg => "x".
    $recursive = '(?i)(^|[\s;|&(])<v1>|["''`](?<=(?:/[ck]|-[a-zA-Z]*[ck]|-Command|\b(?:GIT_)?PAGER\s*=|core\.pager[=\s]|\b(?:system|spawn|exec|popen)(?:File)?(?:Sync)?(?:[\s(]*\{[^{}]*\})?[\s({]*)\s*.)<v2>|(?<=\b(?:system|spawn|exec|popen)(?:[\s(]*\{[^{}]*\})?[\s(]*q[qw]?)[^\w\s]<v2>|(?<=\b(?:system|spawn|exec)\s+)<v3>|(?<=\b(?:GIT_)?PAGER=|core\.pager=)<v2>|(?<=\bsed\s[^;|&\r\n]{0,200}[/e''"])<v2>'.Replace('<v1>', $verbs.Replace('<e>', '\s|$')).Replace('<v2>', $verbs.Replace('<e>', '[\s"''}\])>]|$')).Replace('<v3>', $verbs.Replace('<e>', '\s|$|=>')).Replace('<dir>', $dir).Replace('<flag>', $flag).Replace('<dp>', $dp).Replace('<sp>', $sp).Replace('<var>', $var).Replace('<cl>', $cl).Replace('<tail>', $tail).Replace('<open>', $open)
    # Where the broad form applies, a ; | or & inside quotes doesn't end the command either.
    # The words a brace list makes are read too, unless they are too many to match in time.
    $scanText = if ($shellPre.Length -le 10000) { $shellPre } else { $runText }
    $scan = if ($broad) { [regex]::Replace($scanText, $(if ($ps) { '"(?:[^"`]|`[\s\S])*"' } else { '"(?:[^"\\]|\\[\s\S])*"' }) + '|''[^'']*''', { param($q) $q.Value -replace '[;|&]', ' ' }) } else { $scanText }
    # Text past the cap is too long to match in the hook's time, so it counts as recursive.
    $skipped = $false
    $long = $runText.Length -gt 5000 -or $shellPre.Length -gt 10000
    # Text piped or fed by <<< into a shell runs as commands, quoted or not (echo "rg x ." | sh). So does text with
    # its escapes dropped (gr\ep -r x ., sed 1e\ rg\ x\ .).
    if (-not $long) {
        $skipped = $scan.Length - $scan.Replace('\', '').Length -gt 200
        $plainScan = if ($skipped) { $scan } else { Remove-Escapes $scan $true }
        if ($plainScan -cne $scan) { $scan += "`n" + $plainScan }
        # A quoted "$x" is a flag when the same command gives x a value that starts with a dash; too many names count as long.
        if (-not $ps) {
            $dn = @(Get-DashNames $scan)
            if ($dn.Count -gt 32) { $long = $true }
            elseif ($dn.Count) { $alt = $dn -join '|'; $dashScan = [regex]::Replace($scan, '"\$(?:(?:' + $alt + ')|\{(?:' + $alt + ')\})"', '-r'); if ($dashScan -cne $scan) { $scan += "`n" + $dashScan } }
        }
        foreach ($st in ($runText -split '[;&\r\n]+')) {
            if (@($st -split '\|' | Select-Object -Skip 1 | Where-Object { Test-ShellFeed $_ }).Count -or ($st -match '^(.*?)<<<' -and (Test-ShellFeed ($Matches[1] -split '\|')[-1]))) { $scan += "`n" + ($scan -replace '["'']', '' -replace '<<<', '<<< '); break }
        }
    }
    $hit = $long -or $scan -match $recursive
    if ($hit -or $skipped) {
        $holders = @(foreach ($t in (($shellText -split '[\s"''`;|&()<>,={}]+') + $(if ($shellJoined -cne $shellText) { $shellJoined -split '[\s"''`;|&()<>,={}]+' }) + $(if ($shellEsc -cne $shellText -and $shellEsc -cne $shellJoined) { $shellEsc -split '[\s"''`;|&()<>,={}]+' }))) {
            if (-not $t -or $t.StartsWith('-') -or $t -match '^[A-Za-z][A-Za-z0-9+.-]+:' -or $t.IndexOfAny([char[]]'*?[') -ge 0) { continue }
            try { $p = Resolve-DsrPath $t } catch { continue }
            if ($p -and (Test-Path -LiteralPath $p)) { $p }
        })
        # A recursive command runs from the session's folder unless it names an existing folder of
        # its own: not an option's value, a /x switch, a searcher's pattern or a find expression.
        $segs = @(if (-not $long -and -not $broad) { [regex]::Matches((Expand-HomeVars (Hide-HeredocBody $command)), "(?:$recursive)$tail") })
        $own = $segs.Count -gt 0
        # The words of a command that can be paths: not options, an option's value, a /x switch, a
        # pattern or a find expression. 7z a x.7z with no file after it archives the whole folder,
        # so $lead words are skipped.
        $pick = { param([string[]] $w, [bool] $search, [bool] $find, [int] $lead)
            for ($i = 1; $i -lt $w.Count; $i++) {
                $t = $w[$i]
                if ($find -and $t -match '^[-!]') { break }
                if ($t.StartsWith('-') -or $t -match '^(/[A-Za-z?](:\S*)?)+$' -or $t -match '^[A-Za-z][A-Za-z0-9+.-]+:' -or $t.IndexOfAny([char[]]'*?[') -ge 0) { continue }
                if ($w[$i - 1] -match '(?i)^((?-i:-[ABCefgmtT])|--(glob|iglob|type|type-not|max-count|exclude|include|exclude-dir|pre|ignore-file)|-(Filter|Include|Exclude|Destination|Depth|Attributes|Pattern|Encoding|Context))$') { continue }
                if ($search) { $search = $false; continue }
                if ($lead -gt 0) { $lead--; continue }
                $t
            }
        }
        $exists = { param($words)
            foreach ($t in $words) {
                if ($t -match '^(/[A-Za-z?](:\S*)?)+$' -or $t -match '^[A-Za-z][A-Za-z0-9+.-]+:' -or $t.IndexOfAny([char[]]'*?[') -ge 0) { continue }
                try { $p = Resolve-DsrPath (ConvertTo-PathText $t) } catch { continue }
                if ($p -and (Test-Path -LiteralPath $p)) { return $true }
            }
            return $false
        }
        foreach ($m in $segs) {
            $w = @($m.Value -split '[\s"''`;|&()<>,=]+' | Where-Object { $_ })
            $search = $w[0] -match '(?i)(^|[\\/])(grep|egrep|fgrep|rg|ag|Select-String|sls)(\.exe)?$' -and -not @($w | Where-Object { $_ -match '(?i)^(-e|-f|--regexp|--file|-Patt|--files$|--type-list$)' }).Count
            $find = $w[0] -match '(?i)(^|[\\/])find(\.exe)?$'
            $named = & $exists @(& $pick $w $search $find 0)
            # Read again more strictly; both readings have to find a folder. The words are as the
            # shell sees them: a redirection's target isn't searched, \-e and line continuations
            # join up, --opt=value is one word, a backtick command is a $ word. A word that may be
            # the folder itself ($pwd, ~+, a splat, a command's output) or a brace list that adds
            # words leaves the folder unknown.
            $v = [regex]::Replace($m.Value, '\d*[<>]+&?\s*(?:"[^"]*"|''[^'']*''|[^\s;|&<>"'']+)', ' ')
            $v = $v -replace '(?<![^\s"''])[\\`](?=-)|\\\r?\n|`\r?\n', '' -replace '(?<![^\s"''(])(--[A-Za-z][\w-]*)=(?:"[^"]*"|''[^'']*''|[^\s"''])*', '$1~v'
            if (-not $ps) { $v = $v.Replace('`', '$') }
            # Quoted text stays one word and holds no brace expansion. A match that opens on a quote
            # is a command quoted after -c: its words are the quote's contents.
            $v = $v -replace '^["'']', ' '
            $w =@([regex]::Matches($v, '(?:"[^"]*"|''[^'']*''|[^\s"''`;|&()<>,=])+') | ForEach-Object { $_.Value -replace '["'']', '' } | Where-Object { $_ })
            $paths =@(if ($w[0] -match '(?i)(^|[\\/])(grep|egrep|fgrep|rg)(\.exe)?$') { Get-SearchPaths $w ($w[0] -match '(?i)(^|[\\/])rg(\.exe)?$') }
                else { & $pick $w ($w[0] -match '(?i)(^|[\\/])(ag|Select-String|sls)(\.exe)?$' -and -not @($w | Where-Object { $_ -match '(?i)^(-Patt|--files$|--type-list$)' }).Count) $find ($w[0] -match '(?i)(^|[\\/])7z(\.exe)?$' ? 2 : 0) })
            $unknown = ($v -replace '"[^"]*"|''[^'']*''', 'Q') -match '\{[^{}\s]*(?:,|\.\.)' -or @($paths | Where-Object { $_ -match '[$%]|^~[+-]|^@[A-Za-z_]' -or ($ps -and $_ -match '(?i)^(Get-Location|gl|pwd)$') }).Count
            if (-not ($named -and -not $unknown -and (& $exists $paths))) { $own = $false }
        }
        if ($skipped -and -not $hit) { $holders = @() }
        if (-not $own) { $holders += Resolve-DsrPath $cwd }
        foreach ($p in $holders) {
            $h = Get-Holder $p
            if ($h) { Out-Deny ("dossier-shellguard: a recursive command from $p would reach $h. Point it at a narrower folder. " + ($why -f $h)) }
        }
    }
    Complete-Guard
} catch {
    $err = $_.Exception.Message
    if ($command) {
        # With no workspace root, every delete in the command gives a reason.
        $doubt = try { [bool]@(Get-DeleteVerdict (Hide-HeredocBody $command) $cwd '' | Where-Object { $_ }).Count } catch { $true }
        if ($doubt) { Out-Ask "dossier-shellguard could not check this command ($err), and it may delete files, so it needs the user's OK." }
    }
    if ((Get-HookEvent) -ne 'PreToolUse') { Out-Deny "dossier-shellguard could not check this command ($err), so it was not run." }
    $o = @{ systemMessage = "[dossier-shellguard] could not check this command ($err); it ran unchecked." }
    [Console]::Out.Write(($o | ConvertTo-Json -Compress))
}
exit 0
