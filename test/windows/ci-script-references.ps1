# Shared by ci-scripts and the hidden GUI contract. Both callers provide
# $repoRoot and an ordinal $trackedSet. Follow literal file names only.
function Get-ScriptReferences {
    param([string] $RelativePath, [string] $Text)
    $dir = ''
    $slash = $RelativePath.LastIndexOf('/')
    if ($slash -ge 0) { $dir = $RelativePath.Substring(0, $slash + 1) }
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($Text, '[''"](?:\$PSScriptRoot[/\\])?([\w.\\/-]+\.(?:ps1|psm1|cmd|cs|c|json|psd1|glsl))[''"]')) { $names.Add($m.Groups[1].Value) }
    foreach ($m in [regex]::Matches($Text, '(?<![\w.-])((?:scripts|test|dist|src)[/\\][\w./\\-]+\.(?:ps1|psm1|cmd|cs|c|json|zig))\b')) { $names.Add($m.Groups[1].Value) }
    foreach ($name in $names) {
        $relative = $name.Replace('\', '/')
        if ($relative.StartsWith('./')) { $relative = $relative.Substring(2) }
        foreach ($candidate in @("$dir$relative", $relative)) {
            if ($trackedSet.Contains($candidate)) { [void] $found.Add($candidate); break }
        }
    }
    return @($found)
}

function Get-ScriptClosure {
    param([string[]] $Roots, [switch] $Hosted)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $queue = [System.Collections.Generic.Queue[string]]::new()
    foreach ($root in $Roots) { if ($trackedSet.Contains($root) -and $seen.Add($root)) { $queue.Enqueue($root) } }
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        if ($current -like '*.zig') { continue }   # the Zig side is the literal scan above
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
    $roots = foreach ($m in [regex]::Matches($code, '(?<![\w.-])(?:\./)?((?:scripts|test)/[\w./-]+\.(?:ps1|psm1|cmd|cs))')) { $m.Groups[1].Value }
    return @($roots | Select-Object -Unique)
}
