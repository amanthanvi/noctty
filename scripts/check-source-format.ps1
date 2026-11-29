[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$repoRoot = Get-RepoRoot
$failures = [System.Collections.Generic.List[string]]::new()
$node = Get-Command node -ErrorAction SilentlyContinue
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
        try {
            $json = [System.IO.File]::ReadAllText($path)
            if ($null -ne $node) {
                $encodedPath = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($path))
                $script = @"
const fs = require('fs');
const path = Buffer.from(process.argv[2], 'base64').toString('utf8');
JSON.parse(fs.readFileSync(path, 'utf8'));
"@
                $encodedScript = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($script))
                & $node.Source -e "eval(Buffer.from(process.argv[1], 'base64').toString('utf8'))" $encodedScript $encodedPath
                if ($LASTEXITCODE -ne 0) { throw "node JSON.parse failed" }
            } else {
                [void]($json | ConvertFrom-Json)
            }
        }
        catch { $failures.Add("${relative}: invalid JSON: $($_.Exception.Message)") }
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
    $failures | Sort-Object -Unique | ForEach-Object { Write-Error $_ }
    exit 1
}
Write-Host 'PowerShell syntax, JSON validity and agent instruction size checks passed.' -ForegroundColor Green
