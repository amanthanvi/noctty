#requires -Version 7.0
<#
.SYNOPSIS
Decides whether a run can leave out its compiled jobs because another run already covered them.

.DESCRIPTION
The `changes` job runs this before scripts/ci-changed-paths.ps1, which reads the answer from CI_RUN_SCOPE:

  full    the path filter and the event decide, as they always did
  checks  no compiled job runs; the `checks` job still does

A nightly is `checks` when the last nightly that finished on the same commit passed. The Monday nightly is always
full, so a new runner image is tried within a week, and a nightly that failed is followed by a full one. A re-run,
of a nightly or of a push, is always full: it keeps its run ID, so its own failed attempt is no longer listed as
finished, and a person who re-runs a push wants the full matrix.

A push to main is `checks` when it merged a pull request whose head has exactly the same files, and the required gate
(-Gate) passed on that head in a pull request run of this same workflow file. Main then holds the bytes that run tested. A release preparation (one that changes
site/version.js) is always full, because release.yml needs a full run of that exact commit.

Every doubt is `full`: another event, a squashed or direct push, an unreadable answer, an error. A `checks` run uploads
no portable smoke artifact, and release.yml and scripts/release-evidence.ps1 refuse a Test run without one, so it can
never stand in for a full run as release evidence.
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
    # The required check whose pass on a pull request head covers a merge of the same files.
    [string] $Gate,
    # This workflow, as owner/repo/.github/workflows/<file>@<ref>: a gate of the same name from another file does not count.
    [string] $WorkflowRef = $env:GITHUB_WORKFLOW_REF,
    # Dot-source for the functions only.
    [switch] $LibraryOnly
)

# What a push to main merged: the pull request head, whether its files are the merge's, and whether it prepares a
# release. $null for a commit that is no two-parent merge.
function Get-CiMerge {
    param([Parameter(Mandatory)] [string] $Sha, [string] $RepoRoot = '.')
    $parents = @("$(& git -C $RepoRoot rev-list --parents -n 1 $Sha)" -split ' ' | Select-Object -Skip 1)
    if ($LASTEXITCODE -ne 0) { throw "git rev-list failed with exit code $LASTEXITCODE" }
    if ($parents.Count -ne 2) { return $null }
    $trees = @(& git -C $RepoRoot rev-parse "$Sha^{tree}" "$($parents[1])^{tree}")
    if ($LASTEXITCODE -ne 0 -or $trees.Count -ne 2) { throw "git rev-parse failed with exit code $LASTEXITCODE" }
    $release = @(& git -C $RepoRoot diff --name-only $parents[0] $Sha -- site/version.js)
    if ($LASTEXITCODE -ne 0) { throw "git diff failed with exit code $LASTEXITCODE" }
    return @{ Head = $parents[1]; SameTree = $trees[0] -ceq $trees[1]; Release = $release.Count -ne 0 }
}

# The scope of a push to main. $Merge is Get-CiMerge's answer.
function Get-CiPushScope {
    param([string] $Repository, [string] $Gate, [string] $WorkflowRef, [string] $RunAttempt, [object] $Merge, [Parameter(Mandatory)] [scriptblock] $Api)

    if ([string]::IsNullOrWhiteSpace($Gate)) { return @{ Scope = 'full'; Reason = 'no gate to look up' } }
    if ($WorkflowRef -cnotmatch '/(?<path>\.github/workflows/(?<file>[A-Za-z0-9._-]+))@') { return @{ Scope = 'full'; Reason = 'this workflow file is unknown' } }
    $workflow = @{ File = $Matches.file; Path = $Matches.path }
    if ($RunAttempt -cne '1') { return @{ Scope = 'full'; Reason = "attempt '$RunAttempt' of this run" } }
    if ($null -eq $Merge) { return @{ Scope = 'full'; Reason = 'not a merge commit' } }
    if ($Merge.Release) { return @{ Scope = 'full'; Reason = 'a release preparation' } }
    if (-not $Merge.SameTree) { return @{ Scope = 'full'; Reason = 'main moved since the pull request branched' } }
    $runs = & $Api "repos/$Repository/actions/workflows/$($workflow.File)/runs?event=pull_request&head_sha=$($Merge.Head)&per_page=100"
    $suites = @($runs.workflow_runs | Where-Object {
            $null -ne $_ -and $_.path -ceq $workflow.Path -and $_.event -ceq 'pull_request' -and $_.head_sha -ceq $Merge.Head
        } | ForEach-Object { [long] $_.check_suite_id })
    if ($suites.Count -eq 0) { return @{ Scope = 'full'; Reason = "no pull request run of $($workflow.File) on the head" } }
    $listing = & $Api "repos/$Repository/commits/$($Merge.Head)/check-runs?check_name=$([uri]::EscapeDataString($Gate))&filter=latest&per_page=100"
    # The newest one those runs reported through GitHub Actions, the app the ruleset names (15368), under exactly the
    # gate's name.
    $last = @($listing.check_runs | Where-Object {
            $null -ne $_ -and $_.name -ceq $Gate -and $_.head_sha -ceq $Merge.Head -and $_.app.id -eq 15368 -and
            [long] $_.check_suite.id -in $suites
        } | Sort-Object { [long] $_.id } -Descending) | Select-Object -First 1
    if ($null -eq $last) { return @{ Scope = 'full'; Reason = "no '$Gate' on the pull request head" } }
    if ($last.status -cne 'completed' -or $last.conclusion -cne 'success') { return @{ Scope = 'full'; Reason = "'$Gate' on the pull request head is $($last.status) $($last.conclusion)" } }
    return @{ Scope = 'checks'; Reason = "'$Gate' passed on the same files at $($Merge.Head)" }
}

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
$api = {
    param($Path)
    $json = gh api $Path
    if ($LASTEXITCODE -ne 0) { throw "gh api failed with exit code $LASTEXITCODE" }
    $json | ConvertFrom-Json
}
try {
    $decision = if ($EventName -ceq 'push') {
        Get-CiPushScope -Repository $Repository -Gate $Gate -WorkflowRef $WorkflowRef -RunAttempt $RunAttempt -Merge (Get-CiMerge -Sha $Sha) -Api $api
    }
    else {
        Get-CiRunScope -EventName $EventName -Repository $Repository -Sha $Sha -RunId $RunId -RunAttempt $RunAttempt -Now $Now -Api $api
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
