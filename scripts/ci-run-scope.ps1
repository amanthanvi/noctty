#requires -Version 7.0
<#
.SYNOPSIS
Decides whether a Test run can leave out its compiled jobs because another run already covered them.

.DESCRIPTION
The `changes` job runs this before scripts/ci-changed-paths.ps1, which reads the answer from CI_RUN_SCOPE:

  full    the path filter and the event decide, as they always did
  checks  no compiled job runs; the `checks` job still does

A nightly is `checks` when the last nightly that finished on the same commit passed. The Monday nightly is always
full, so a new runner image is tried within a week, and a nightly that failed is followed by a full one. A re-run
is always full: it keeps its run ID, so its own failed attempt is no longer listed as finished.

Every doubt is `full`: another event, an unreadable answer, an error. A `checks` run uploads no portable smoke
artifact, and release.yml and scripts/release-evidence.ps1 refuse a Test run without one, so it can never stand in
for a full run as release evidence.
#>
[CmdletBinding()]
param(
    [string] $EventName = $env:GITHUB_EVENT_NAME,
    [string] $Repository = $env:GITHUB_REPOSITORY,
    [string] $Sha = $env:GITHUB_SHA,
    [string] $RunId = $env:GITHUB_RUN_ID,
    [string] $RunAttempt = $env:GITHUB_RUN_ATTEMPT,
    # The day decides the weekly full nightly (the tests set it).
    [datetimeoffset] $Now = [datetimeoffset]::UtcNow,
    # Dot-source for the function only.
    [switch] $LibraryOnly
)

# @{ Scope; Reason }. $Api takes an API path and returns the parsed JSON.
function Get-CiRunScope {
    param(
        [string] $EventName,
        [string] $Repository,
        [string] $Sha,
        [string] $RunId,
        [string] $RunAttempt,
        [datetimeoffset] $Now = [datetimeoffset]::UtcNow,
        [Parameter(Mandatory)] [scriptblock] $Api
    )

    if ($EventName -cne 'schedule') { return @{ Scope = 'full'; Reason = "event '$EventName'" } }
    if ($RunAttempt -cne '1') { return @{ Scope = 'full'; Reason = "attempt '$RunAttempt' of this run" } }
    if ($Sha -cnotmatch '^[0-9a-f]{40}$') { return @{ Scope = 'full'; Reason = 'no commit to look up' } }
    if ($Now.UtcDateTime.DayOfWeek -eq [DayOfWeek]::Monday) { return @{ Scope = 'full'; Reason = 'the weekly full nightly' } }
    # Newest first. GitHub filters by commit; check it again, since the answer lets jobs be skipped.
    $listing = & $Api "repos/$Repository/actions/workflows/test.yml/runs?event=schedule&status=completed&head_sha=$Sha&per_page=20"
    $last = @($listing.workflow_runs | Where-Object {
            $null -ne $_ -and [string] $_.id -cne $RunId -and $_.event -ceq 'schedule' -and $_.head_sha -ceq $Sha
        }) | Select-Object -First 1
    if ($null -eq $last) { return @{ Scope = 'full'; Reason = 'no earlier nightly on this commit' } }
    if ($last.conclusion -cne 'success') { return @{ Scope = 'full'; Reason = "nightly $($last.id) on this commit ended '$($last.conclusion)'" } }
    return @{ Scope = 'checks'; Reason = "nightly $($last.id) passed on this commit" }
}

if ($LibraryOnly) { return }

$ErrorActionPreference = 'Stop'
try {
    $decision = Get-CiRunScope -EventName $EventName -Repository $Repository -Sha $Sha -RunId $RunId -RunAttempt $RunAttempt -Now $Now -Api {
        param($Path)
        $json = gh api $Path
        if ($LASTEXITCODE -ne 0) { throw "gh api failed with exit code $LASTEXITCODE" }
        $json | ConvertFrom-Json
    }
}
catch {
    # Reusing a run is an optimisation. When the lookup fails, run everything.
    Write-Warning "Could not look up earlier runs ($($_.Exception.Message)); running every job."
    $decision = @{ Scope = 'full'; Reason = 'lookup failed' }
}
Write-Host "Run scope: $($decision.Scope) ($($decision.Reason))"
if ($env:GITHUB_ENV) { [System.IO.File]::AppendAllText($env:GITHUB_ENV, "CI_RUN_SCOPE=$($decision.Scope)`n") }
if ($env:GITHUB_STEP_SUMMARY) { [System.IO.File]::AppendAllText($env:GITHUB_STEP_SUMMARY, "Run scope: **$($decision.Scope)** ($($decision.Reason))`n`n") }
# Actions ends a pwsh step with `exit $LASTEXITCODE`; a failed lookup was handled above.
$global:LASTEXITCODE = 0
