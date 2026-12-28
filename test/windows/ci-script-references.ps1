# Windows resolves case variants to the same file. Both scans must return
# Git's spelling for the path filter and for reading the next dependency.
$scriptPaths = [Collections.Generic.HashSet[string]]::new([string[]]$tracked, [StringComparer]::OrdinalIgnoreCase)
if ($scriptPaths.Count -ne $tracked.Count) { throw 'Tracked paths collide on Windows.' }

function Get-ScriptReferences {
    param([string] $RelativePath, [string] $Text)
    $dir = ''
    $slash = $RelativePath.LastIndexOf('/')
    if ($slash -ge 0) { $dir = $RelativePath.Substring(0, $slash + 1) }
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($Text, '(?i)[''"](?:\$PSScriptRoot[/\\])?([\w.\\/-]+\.(?:ps1|psm1|cmd|cs|c|json|psd1|glsl|py|tsv))[''"]')) { $names.Add($m.Groups[1].Value) }
    foreach ($m in [regex]::Matches($Text, '(?i)(?<![\w.-])((?:scripts|test|dist|src|ci)[/\\][\w./\\-]+\.(?:ps1|psm1|cmd|cs|c|json|zig|py|tsv))\b')) { $names.Add($m.Groups[1].Value) }
    $canonical = $null
    foreach ($name in $names) {
        $relative = $name.Replace('\', '/')
        if ($relative.StartsWith('./')) { $relative = $relative.Substring(2) }
        foreach ($candidate in @("$dir$relative", $relative)) {
            if ($scriptPaths.TryGetValue($candidate, [ref]$canonical)) { [void] $found.Add($canonical); break }
        }
    }
    return @($found)
}

function Get-ScriptClosure {
    param([string[]] $Roots, [switch] $Hosted)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $canonical = $null
    foreach ($root in $Roots) {
        if ($scriptPaths.TryGetValue($root, [ref]$canonical) -and $seen.Add($canonical)) { $queue.Enqueue($canonical) }
    }
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        if ($current -match '\.(zig|tsv)$') { continue }   # Zig has its own scan. Role tables are data.
        $text = [IO.File]::ReadAllText((Join-Path $repoRoot $current))
        if ($Hosted -and $current -ceq 'test/windows/vt-probe-win32-conformance.ps1') {
            # Contracts.99-GuiHiddenLaunch pins the hosted refusal before
            # this -Runtime branch. Keep any other reference to its files.
            $ast = [Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
            $runtime = $ast.Find({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and
                $n.Clauses[0].Item1.Extent.Text -ceq '$Runtime' -and $n.Clauses[0].Item2.Extent.Text.Contains('$runtimeHarnesses') }, $true)
            if ($runtime) {
                $body = $runtime.Clauses[0].Item2.Extent
                $text = $text.Remove($body.StartOffset, $body.EndOffset - $body.StartOffset)
            }
        }
        foreach ($next in (Get-ScriptReferences $current $text)) {
            if ($seen.Add($next)) { $queue.Enqueue($next) }
        }
    }
    return @($seen)
}

function Get-JobRoots {
    param([string] $WorkflowPath, [string] $JobId)

    $text = [System.IO.File]::ReadAllText((Join-Path $repoRoot $WorkflowPath))
    $match = [regex]::Match($text, '(?ms)^  ' + [regex]::Escape($JobId) + ':\s*(?:#.*)?\r?\n.*?(?=^  \S[^\r\n]*:\s*(?:#.*)?$|\z)')
    if (-not $match.Success) { throw "Workflow job not found: $JobId in $WorkflowPath" }
    # A comment naming a script does not run it.
    $code = ($match.Value -split '\r?\n' | Where-Object { $_.TrimStart() -notlike '#*' }) -join "`n"
    $roots = foreach ($m in [regex]::Matches($code, '(?i)(?<![\w.-])((?:scripts|test|ci)[/\\][\w./\\-]+\.(?:ps1|psm1|cmd|cs|py|tsv))\b')) { $m.Groups[1].Value.Replace('\', '/') }
    return @($roots | Select-Object -Unique)
}
