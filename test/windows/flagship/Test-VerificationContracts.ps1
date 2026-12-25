#requires -Version 7.3

[CmdletBinding()]
param(
    # Run only the fragments whose names start like these, for example `-Only 80,98-Soak`, and Contracts.00, which the
    # others read. For editing: the last line then says PARTIAL, and a partial pass is not evidence.
    [string[]] $Only
)

. (Join-Path $PSScriptRoot '..\..\..\scripts\windows-harness-history.ps1')
$windowsHarnessHistoryGuard = Start-WindowsHarnessHistoryGuard -Harness 'Test-VerificationContracts.ps1'
try {


$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $root))
$contractsRoot = Join-Path $root 'contracts'

. (Join-Path $contractsRoot 'ContractHelpers.ps1')
Initialize-ContractFailureCollection
$script:FlagshipScenarioIds = $null

$fragments = @(Get-ChildItem -LiteralPath $contractsRoot -Filter 'Contracts.*.ps1' |
    Sort-Object Name)
if ($fragments.Count -eq 0) {
    Add-ContractFailure `
        -Description 'No verification contract fragments were found.' `
        -SourceFragment 'Test-VerificationContracts.ps1'
}

# The fragments run in this scope and could assign $Only. The last line reads this name, which an assignment cannot change.
Set-Variable -Name contractRunIsPartial -Value $PSBoundParameters.ContainsKey('Only') -Option ReadOnly
if ($contractRunIsPartial) {
    $onlyPatterns = @($Only -split ',' | Where-Object { $_.Trim() } | ForEach-Object { 'Contracts.{0}*' -f ($_.Trim() -replace '^.*Contracts\.') })
    if ($onlyPatterns.Count -eq 0) { throw '-Only names no contract fragment.' }
    foreach ($onlyPattern in $onlyPatterns) {
        if (-not ($fragments.Name -like $onlyPattern)) { throw "No contract fragment matches '$onlyPattern'." }
    }
    $fragments = @($fragments | Where-Object {
        $onlyName = $_.Name
        $onlyName -like 'Contracts.00-*' -or @($onlyPatterns | Where-Object { $onlyName -like $_ }).Count -ne 0
    })
}

foreach ($fragment in $fragments) {
    $script:CurrentContractFragment = $fragment.Name
    $contractFragmentTimer = [Diagnostics.Stopwatch]::StartNew()
    try {
        . $fragment.FullName
    }
    catch {
        $detail = $_.Exception.Message
        if (-not [string]::IsNullOrWhiteSpace($_.InvocationInfo.PositionMessage)) {
            $detail += "`n$($_.InvocationInfo.PositionMessage.Trim())"
        }
        Add-ContractFailure `
            -Description $_.Exception.Message `
            -SourceFragment $fragment.Name `
            -Detail $detail
    }
    Write-Host ('{0,6:n1} s  {1}' -f $contractFragmentTimer.Elapsed.TotalSeconds, $script:CurrentContractFragment)
}

# Every fixture the fragments registered shares one filtered Zig build (CI skips it).
$script:CurrentContractFragment = 'Zig fixture batch'
try {
    Invoke-ZigFixtureBatch -RepoRoot $repoRoot
}
catch {
    Add-ContractFailure `
        -Description $_.Exception.Message `
        -SourceFragment $script:CurrentContractFragment `
        -Detail $_.InvocationInfo.PositionMessage
}

if ($null -eq $script:FlagshipScenarioIds) {
    Add-ContractFailure `
        -Description 'Foundation contract did not publish FlagshipScenarioIds.' `
        -SourceFragment 'Test-VerificationContracts.ps1'
}

if ($script:ContractFailures.Count -gt 0) {
    foreach ($failure in $script:ContractFailures) {
        [Console]::Error.WriteLine(
            "CONTRACT FAILURE [$($failure.SourceFragment)] $($failure.Description)"
        )
        if (-not [string]::IsNullOrWhiteSpace($failure.Detail)) {
            [Console]::Error.WriteLine("  $($failure.Detail)")
        }
    }
    [Console]::Error.WriteLine(
        "flagship verification contracts: FAIL ($($script:ContractFailures.Count) failures)"
    )
    exit 1
}

if ($contractRunIsPartial) {
    Write-Host "flagship verification contracts: PARTIAL, not evidence ($($fragments.Count) fragments, no failure). Run without -Only before you push."
    exit 0
}

Write-Host "flagship verification contracts: PASS ($($script:FlagshipScenarioIds.Count) scenarios)"
exit 0

} finally {
    Assert-WindowsHarnessHistoryGuard -Guard $windowsHarnessHistoryGuard
}
