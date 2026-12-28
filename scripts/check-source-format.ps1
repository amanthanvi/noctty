[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$repoRoot = Get-RepoRoot
$failures = [System.Collections.Generic.List[string]]::new()
$node = Get-Command node -ErrorAction SilentlyContinue
$jsonPaths = [System.Collections.Generic.List[string]]::new()
$tracked = @(& git -C $repoRoot ls-files --cached --others --exclude-standard -- '*.ps1' '*.psm1' '*.json')
if ($LASTEXITCODE -ne 0) { throw 'git ls-files failed' }

foreach ($relative in $tracked) {
    $path = Join-Path $repoRoot $relative
    if ($relative.EndsWith('.ps1') -or $relative.EndsWith('.psm1')) {
        $tokens = $null
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        foreach ($parseError in $errors) { $failures.Add("${relative}: $($parseError.Message)") }
    }
    elseif ($relative.EndsWith('.json')) {
        if ($null -ne $node) {
            $jsonPaths.Add($relative)
        } else {
            try { [void]([System.IO.File]::ReadAllText($path) | ConvertFrom-Json) }
            catch { $failures.Add("${relative}: invalid JSON") }
        }
    }
}

# Check all files in one Node process. Use a single JSON document on stdin
# so paths need no shell quoting and cannot exceed the command-line limit.
if ($jsonPaths.Count -gt 0) {
    # Use single quotes in the JavaScript. Windows PowerShell 5.1 strips
    # embedded double quotes from native arguments.
    $validate = @'
const fs = require('fs');
// Windows PowerShell 5.1 can prepend a UTF-8 BOM to the pipe.
// Strip it only from the path list. Parse each file unchanged.
const paths = JSON.parse(fs.readFileSync(0, 'utf8').replace(/^\uFEFF/, ''));
const failures = [];
paths.forEach((path, index) => {
    try { JSON.parse(fs.readFileSync(path, 'utf8')); }
    catch (err) {
        // Quoted input can mimic a position. Only use a trailing parser location.
        const position = err.message.match(/position \d+(?: \(line \d+ column \d+\))?$/);
        const reason = err.code || (position ? position[0] : 'invalid syntax');
        failures.push({ index, reason });
    }
});
console.log(JSON.stringify(failures));
'@
    $paths = foreach ($relative in $jsonPaths) { Join-Path $repoRoot $relative }
    $invalid = & {
        $OutputEncoding = [Text.UTF8Encoding]::new($false)
        ConvertTo-Json -InputObject @($paths) -Compress | & $node.Source -e $validate
        if ($LASTEXITCODE -ne 0) { throw 'node JSON validation failed' }
    }
    foreach ($item in ($invalid | ConvertFrom-Json)) {
        $failures.Add("$($jsonPaths[$item.index]): invalid JSON: $($item.reason)")
    }
}

# The root agent instruction file is loaded into every agent session and every
# subagent, so its size is paid on every request, and Codex stops reading project
# instruction files at 32 KB. It stays under this budget (AGENTS.md states the
# same number): move reference material to docs/agents/ and lessons to
# docs/agents/log/ instead of growing it. Counted as UTF-8 bytes with LF endings,
# so a CRLF checkout measures the same.
$agentInstructionBudget = 16384
$agentInstructionFile = Join-Path $repoRoot 'AGENTS.md'
if (-not (Test-Path -LiteralPath $agentInstructionFile)) {
    $failures.Add('AGENTS.md: the root agent instruction file is missing')
}
else {
    $agentInstructionText = [System.IO.File]::ReadAllText($agentInstructionFile).Replace("`r`n", "`n")
    $agentInstructionBytes = [System.Text.Encoding]::UTF8.GetByteCount($agentInstructionText)
    if ($agentInstructionBytes -gt $agentInstructionBudget) {
        $failures.Add("AGENTS.md: $agentInstructionBytes bytes exceeds the $agentInstructionBudget-byte budget; move reference material to docs/agents/ and lessons to docs/agents/log/")
    }
}

if ($failures.Count -gt 0) {
    $failures | Sort-Object -Unique | ForEach-Object { Write-Error $_ -ErrorAction Continue }
    exit 1
}
Write-Host 'PowerShell syntax, JSON validity and agent instruction size checks passed.' -ForegroundColor Green
