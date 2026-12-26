$paletteThemeTokens = $null
$paletteThemeErrors = $null
$paletteThemeAst = [System.Management.Automation.Language.Parser]::ParseInput(
    $paletteThemeHarnessText,
    [ref]$paletteThemeTokens,
    [ref]$paletteThemeErrors
)
if ($paletteThemeErrors.Count -ne 0) {
    throw "Palette theme harness does not parse: $($paletteThemeErrors[0].Message)"
}
$paletteThemeBody = Get-HistoryGuardedScriptBody `
    -Ast $paletteThemeAst `
    -Harness 'interactive-win11-palette-theme.ps1'

# Exercise the envelope validator with source only; none of these probes runs
# a guard, reads history, or launches a harness. Nested scenario code remains
# nested after unwrapping, so it cannot acquire direct body ownership.
$historyGuardProbeText = @'
. (Join-Path $PSScriptRoot '..\..\scripts\windows-harness-history.ps1')
$windowsHarnessHistoryGuard = Start-WindowsHarnessHistoryGuard -Harness 'history-contract.ps1'
try {
    if ($false) { function Nested-Probe {} }
    function Direct-Probe {}
} finally {
    Assert-WindowsHarnessHistoryGuard -Guard $windowsHarnessHistoryGuard
}
'@
$historyGuardProbeTokens = $null
$historyGuardProbeErrors = $null
$historyGuardProbeAst = [System.Management.Automation.Language.Parser]::ParseInput(
    $historyGuardProbeText, [ref]$historyGuardProbeTokens, [ref]$historyGuardProbeErrors
)
if ($historyGuardProbeErrors.Count -ne 0) { throw 'History guard positive probe must parse.' }
$historyGuardProbeBody = Get-HistoryGuardedScriptBody -Ast $historyGuardProbeAst -Harness 'history-contract.ps1'
$historyGuardDirectProbe = @(Get-NamedFunctionDefinitions -Ast $historyGuardProbeAst -Name 'Direct-Probe')
$historyGuardNestedProbe = @(Get-NamedFunctionDefinitions -Ast $historyGuardProbeAst -Name 'Nested-Probe')
if (-not [object]::ReferenceEquals($historyGuardProbeBody, $historyGuardProbeAst.EndBlock.Statements[2].Body) -or
    -not [object]::ReferenceEquals($historyGuardDirectProbe[0].Parent, $historyGuardProbeBody) -or
    [object]::ReferenceEquals($historyGuardNestedProbe[0].Parent, $historyGuardProbeBody)) {
    throw 'History guard unwrapping must return only the direct outer try body without flattening nested code.'
}
$historyGuardAssertion = 'Assert-WindowsHarnessHistoryGuard -Guard $windowsHarnessHistoryGuard'
$historyGuardStart = '$windowsHarnessHistoryGuard = Start-WindowsHarnessHistoryGuard -Harness ''history-contract.ps1'''
$historyGuardRejectionProbes = [ordered]@{
    'missing envelope' = 'function Direct-Probe {}'
    'nested envelope' = 'if ($true) {' + "`n" + $historyGuardProbeText + "`n}"
    'wrong import' = $historyGuardProbeText.Replace('windows-harness-history.ps1', 'other.ps1')
    'missing start' = $historyGuardProbeText.Replace($historyGuardStart, '')
    'nested start' = $historyGuardProbeText.Replace($historyGuardStart, '').Replace('try {', ('try { ' + $historyGuardStart))
    'wrong start variable' = $historyGuardProbeText.Replace($historyGuardStart, $historyGuardStart.Replace('$windowsHarnessHistoryGuard =', '$other ='))
    'scoped start variable' = $historyGuardProbeText.Replace($historyGuardStart, $historyGuardStart.Replace('$windowsHarnessHistoryGuard =', '$script:windowsHarnessHistoryGuard ='))
    'wrong harness' = $historyGuardProbeText.Replace('history-contract.ps1', 'other.ps1')
    'extra start arguments' = $historyGuardProbeText.Replace($historyGuardStart, ($historyGuardStart + ' -Paths fake'))
    'start pipeline' = $historyGuardProbeText.Replace($historyGuardStart, ($historyGuardStart + ' | Out-Null'))
    'outer catch' = $historyGuardProbeText.Replace('} finally {', '} catch {} finally {')
    'missing finally' = $historyGuardProbeText.Replace(('finally {' + "`n    " + $historyGuardAssertion), 'catch {')
    'conditional assertion' = $historyGuardProbeText.Replace($historyGuardAssertion, ('if ($false) { ' + $historyGuardAssertion + ' }'))
    'wrong assertion variable' = $historyGuardProbeText.Replace($historyGuardAssertion, 'Assert-WindowsHarnessHistoryGuard -Guard $other')
    'scoped assertion variable' = $historyGuardProbeText.Replace($historyGuardAssertion, 'Assert-WindowsHarnessHistoryGuard -Guard $script:windowsHarnessHistoryGuard')
    'extra assertion argument' = $historyGuardProbeText.Replace($historyGuardAssertion, ($historyGuardAssertion + ' -ErrorAction SilentlyContinue'))
    'redirected assertion' = $historyGuardProbeText.Replace($historyGuardAssertion, ($historyGuardAssertion + ' 2>$null'))
    'additional finally statement' = $historyGuardProbeText.Replace($historyGuardAssertion, ($historyGuardAssertion + '; Write-Host extra'))
    'finally trap' = $historyGuardProbeText.Replace($historyGuardAssertion, ('trap { continue }; ' + $historyGuardAssertion))
    'additional root try' = $historyGuardProbeText + "`ntry {} finally {}"
    'work before guard' = 'Write-Host before' + "`n" + $historyGuardProbeText
    'work after guard' = $historyGuardProbeText + "`nWrite-Host after"
    'root trap' = 'trap { continue }' + "`n" + $historyGuardProbeText
    'named end block' = 'end {' + "`n" + $historyGuardProbeText + "`n}"
    'duplicate start' = $historyGuardProbeText.Replace('try {', ('try { ' + $historyGuardStart))
    'duplicate assertion' = $historyGuardProbeText.Replace('try {', ('try { ' + $historyGuardAssertion))
}
foreach ($historyGuardProbe in $historyGuardRejectionProbes.GetEnumerator()) {
    $historyGuardProbeAst = [System.Management.Automation.Language.Parser]::ParseInput(
        $historyGuardProbe.Value, [ref]$historyGuardProbeTokens, [ref]$historyGuardProbeErrors
    )
    if ($historyGuardProbeErrors.Count -ne 0) { throw "History guard negative probe must parse: $($historyGuardProbe.Key)" }
    $historyGuardProbeRejected = $false
    try {
        [void](Get-HistoryGuardedScriptBody -Ast $historyGuardProbeAst -Harness 'history-contract.ps1')
    } catch {
        $historyGuardProbeRejected = $true
    }
    if (-not $historyGuardProbeRejected) { throw "History guard envelope accepted mutation: $($historyGuardProbe.Key)" }
}

$paletteMainTries = @($paletteThemeBody.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.TryStatementAst] -and
        $null -ne $_.Finally
})
if ($paletteMainTries.Count -ne 1) {
    throw 'Palette theme harness must own one top-level fail-closed cleanup try/finally.'
}
$paletteMainTry = $paletteMainTries[0]
$presentationReadyAssignments = @($paletteThemeAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        (Get-VariableExpressionName -Node $node.Left) -eq 'hcPresentationReady'
}, $true))
$presentationReadyFalse = @($presentationReadyAssignments | Where-Object {
    $_.Right.Extent.Text.Trim() -ceq '$false'
})
$presentationReadyTrue = @($presentationReadyAssignments | Where-Object {
    $_.Right.Extent.Text.Trim() -ceq '$true'
})
$presentationReadyMutationCommands = @($paletteThemeAst.FindAll({
    param($node)
    if ($node -isnot [System.Management.Automation.Language.CommandAst] -or
        $node.Extent.Text -notmatch '(?i)hcPresentationReady') {
        return $false
    }
    $name = $node.GetCommandName()
    if ([string]::IsNullOrWhiteSpace($name)) { return $false }
    return (($name -split '\\')[-1]) -match
        '^(?i)(?:(?:Set|New|Remove|Clear)-Variable|sv|nv|rv|clv)$'
}, $true))
$hcRestoredIfs = @($paletteMainTry.Finally.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.IfStatementAst] -and
        $_.Clauses.Count -eq 1 -and
        $_.Clauses[0].Item1.Extent.Text.Trim() -ceq '$hcRestored'
})
$hcPresentationReadyIfs = @($paletteMainTry.Finally.Statements | Where-Object {
    $_ -is [System.Management.Automation.Language.IfStatementAst] -and
        $_.Clauses.Count -eq 1 -and
        $_.Clauses[0].Item1.Extent.Text.Trim() -ceq '$hcPresentationReady'
})
$restoreCanaryCalls = @(Get-NamedCommands `
    -Ast $paletteMainTry.Finally `
    -Name 'Invoke-PostHighContrastPresentationCanary' |
    Where-Object {
        Test-CommandHasStringArgument `
            -Command $_ `
            -Value 'palette-theme-restore-canary'
    })
$restoreProofTry = if ($presentationReadyTrue.Count -eq 1) {
    $ancestor = $presentationReadyTrue[0].Parent
    while ($null -ne $ancestor -and
        $ancestor -isnot [System.Management.Automation.Language.TryStatementAst]) {
        $ancestor = $ancestor.Parent
    }
    $ancestor
} else {
    $null
}
$restoreProofStatements = if ($null -ne $restoreProofTry) {
    @($restoreProofTry.Body.Statements)
} else {
    @()
}
$restoreCanaryStatement = if ($restoreCanaryCalls.Count -eq 1 -and
    $null -ne $restoreProofTry) {
    Get-DirectStatementBlockChild `
        -Node $restoreCanaryCalls[0] `
        -StatementBlock $restoreProofTry.Body
} else {
    $null
}
$restoreCanaryIndex = [Array]::IndexOf(
    $restoreProofStatements,
    $restoreCanaryStatement
)
$presentationReadyIndex = if ($presentationReadyTrue.Count -eq 1) {
    [Array]::IndexOf($restoreProofStatements, $presentationReadyTrue[0])
} else {
    -1
}
$markerRemoveCommands = @(Get-NamedCommands `
    -Ast $paletteThemeAst `
    -Name 'Remove-Item' |
    Where-Object {
        $pathArgument = Get-CommandParameterArgument `
            -Command $_ `
            -Name 'LiteralPath'
        (Get-VariableExpressionName -Node $pathArgument) -eq 'hcRecoveryPath'
    })
$presentationMarkerRemovals = if ($hcPresentationReadyIfs.Count -eq 1) {
    @(Get-NamedCommands `
        -Ast $hcPresentationReadyIfs[0].Clauses[0].Item2 `
        -Name 'Remove-Item' |
        Where-Object {
            $pathArgument = Get-CommandParameterArgument `
                -Command $_ `
                -Name 'LiteralPath'
            (Get-VariableExpressionName -Node $pathArgument) -eq 'hcRecoveryPath'
        })
} else {
    @()
}
if ($presentationReadyAssignments.Count -ne 2 -or
    $presentationReadyFalse.Count -ne 1 -or
    $presentationReadyTrue.Count -ne 1 -or
    $presentationReadyMutationCommands.Count -ne 0 -or
    $hcRestoredIfs.Count -ne 1 -or
    $hcPresentationReadyIfs.Count -ne 1 -or
    $restoreCanaryCalls.Count -ne 1 -or
    $null -eq $restoreProofTry -or
    $restoreCanaryIndex -lt 0 -or
    $presentationReadyIndex -ne ($restoreCanaryIndex + 1) -or
    $markerRemoveCommands.Count -ne 2 -or
    $presentationMarkerRemovals.Count -ne 1) {
    throw 'High Contrast recovery-marker cleanup must be gated exclusively by a direct successful presentation proof, without variable-command alias indirection.'
}

$recoveryCanaryCalls = @(Get-NamedCommands `
    -Ast $paletteMainTry.Body `
    -Name 'Invoke-PostHighContrastPresentationCanary' |
    Where-Object {
        Test-CommandHasStringArgument `
            -Command $_ `
            -Value 'palette-theme-recovery-canary'
    })
$recoveryMarkerRemovals = @($markerRemoveCommands | Where-Object {
    $presentationMarkerRemovals -notcontains $_
})
$recoveryBlock = if ($recoveryCanaryCalls.Count -eq 1) {
    Get-ContainingStatementBlock -Node $recoveryCanaryCalls[0]
} else {
    $null
}
$recoveryStatements = if ($null -ne $recoveryBlock) {
    @($recoveryBlock.Statements)
} else {
    @()
}
$recoveryCanaryStatement = if ($null -ne $recoveryBlock -and
    $recoveryCanaryCalls.Count -eq 1) {
    Get-DirectStatementBlockChild `
        -Node $recoveryCanaryCalls[0] `
        -StatementBlock $recoveryBlock
} else {
    $null
}
$recoveryRemoveStatement = if ($null -ne $recoveryBlock -and
    $recoveryMarkerRemovals.Count -eq 1) {
    Get-DirectStatementBlockChild `
        -Node $recoveryMarkerRemovals[0] `
        -StatementBlock $recoveryBlock
} else {
    $null
}
if ($recoveryCanaryCalls.Count -ne 1 -or
    $recoveryMarkerRemovals.Count -ne 1 -or
    [Array]::IndexOf($recoveryStatements, $recoveryRemoveStatement) -ne
        ([Array]::IndexOf($recoveryStatements, $recoveryCanaryStatement) + 1)) {
    throw 'Interrupted High Contrast recovery must retain its marker until the fresh-process presentation canary succeeds.'
}
