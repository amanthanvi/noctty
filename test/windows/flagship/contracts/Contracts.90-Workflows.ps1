Invoke-ContractTable -Contracts @(
    @{
        File = (Join-Path $repoRoot '.github\dependabot.yml')
        Pattern = '(?m)package-ecosystem:\s*"npm"'
        Kind = 'WorkflowAbsent'
        Description = 'the dependency-free static site has no stale npm dependency updater'
    }
    @{
        File = $testWorkflow
        Content = {
            $testWorkflowText
        }
        Pattern = '(?ms)^on:\s+push:\s+branches: \[main\]\s+pull_request: \{\}'
        Kind = 'Text'
        Description = 'push CI is main-only while pull-request CI remains enabled'
    }
    @{
        File = "$testWorkflow :: checks site checks"
        Content = {
            (Get-YamlJobText -Content $testWorkflowText -Name 'checks' -Source $testWorkflow)
        }
        Pattern = '(?ms)- name: Deterministic site asset check.*?node scripts/build-site-assets\.mjs --check.*?if \(\$LASTEXITCODE -ne 0\) \{ exit \$LASTEXITCODE \}.*?- name: Site unit tests.*?node --test "site/tests/\*\*/\*\.test\.mjs".*?if \(\$LASTEXITCODE -ne 0\) \{ exit \$LASTEXITCODE \}'
        Kind = 'Text'
        Description = 'dependency-free site asset and recursively discovered unit-test gates run in fail-closed order'
    }
    @{
        File = "$testWorkflow :: Remote release copy checks"
        Content = {
            (Get-YamlStepBlock -Content $testWorkflowText -Name 'Remote release copy checks' -Source $testWorkflow)
        }
        Pattern = '(?ms)env:\s+GH_TOKEN: \$\{\{ github\.token \}\}.*?CheckRemoteLatest'
        Kind = 'Text'
        Description = 'scheduled remote verification authenticates gh'
    }
    @{
        File = "$releaseWorkflow :: windows-release :: Setup Zig"
        Content = {
            (Get-YamlStepBlock `
                    -Content (Get-YamlJobText -Content $releaseWorkflowText -Name 'windows-release' -Source $releaseWorkflow) `
                    -Name 'Setup Zig' `
                    -Source "$releaseWorkflow :: windows-release")
        }
        Pattern = '(?ms)with:\s+version: 0\.17\.1\s+.*?use-cache: false'
        Kind = 'Text'
        Description = 'release builds cannot restore failed Zig build caches'
    }
    @{
        File = "$testWorkflow :: windows-interactive :: Setup Zig"
        Content = {
            (Get-YamlStepBlock `
                    -Content (Get-YamlJobText -Content $testWorkflowText -Name 'windows-interactive' -Source $testWorkflow) `
                    -Name 'Setup Zig' `
                    -Source "$testWorkflow :: windows-interactive")
        }
        Pattern = '(?ms)with:\s+version: 0\.17\.1\s+.*?use-cache: false'
        Kind = 'Text'
        Description = 'ephemeral interactive retries cannot restore failed Zig build caches'
    }
    @{
        File = "$testWorkflow :: windows-interactive"
        Content = {
            (Get-YamlJobText -Content $testWorkflowText -Name 'windows-interactive' -Source $testWorkflow)
        }
        Pattern = '(?m)^\s*timeout-minutes:\s+60\s*$'
        Kind = 'Text'
        Description = 'full interactive validation has enough job budget for the accessibility soak'
    }
)
if (Test-Path -LiteralPath (Join-Path $repoRoot '.github\workflows\clean-artifacts.yml')) {
    throw 'The archived artifact-cleanup workflow must remain deleted; upload retention owns cleanup.'
}
$prettierIgnoreText = Get-Content -LiteralPath (Join-Path $repoRoot '.prettierignore') -Raw
$typosConfigText = Get-Content -LiteralPath (Join-Path $repoRoot 'typos.toml') -Raw
if ($prettierIgnoreText -match '\*\*/\*\.xcassets/' -or
    $typosConfigText -match '(?m)^\[type\.po\]$') {
    throw 'Removed macOS asset-catalog and gettext ignore rules must not return.'
}
$releaseWindowsJob = Get-YamlJobText `
    -Content $releaseWorkflowText `
    -Name 'windows-release' `
    -Source $releaseWorkflow
if ($releaseWindowsJob -match 'FORCE_JAVASCRIPT_ACTIONS_TO_NODE24') {
    throw 'The x64 release job must not carry the ARM64 JavaScript action runtime workaround.'
}
$windowsArmWorkflow = Join-Path $repoRoot '.github\workflows\windows-arm64.yml'
$windowsArmWorkflowText = Get-Content -LiteralPath $windowsArmWorkflow -Raw
$checksJob = Get-YamlJobText -Content $testWorkflowText -Name 'checks' -Source $testWorkflow

function Test-ThreadGateWorkflowSplit {
    param([string] $TestText, [string] $SelftestText)

    if ($TestText -match '(?m)^  selftest-(?:full|appending):' -or
        $SelftestText -notmatch '(?ms)^on:\s+workflow_dispatch:\s+pull_request:\s+paths:\s+- "ci/\*\*"\s+- "\.github/workflows/test\.yml"\s+- "\.github/workflows/thread-gate-selftest\.yml"' -or
        $SelftestText -match '(?m)^  push:' -or
        # No schedule until the jobs are sharded: neither finishes within a hosted job's limit (lead, 2026-11-22).
        $SelftestText -match '(?m)^\s*(?:schedule:|- cron:)' -or
        $SelftestText -notmatch '(?m)^  cancel-in-progress: \$\{\{ github\.event_name == ''pull_request'' \}\}\s*$' -or
        $SelftestText -notmatch 'github\.event\.pull_request\.number \|\| github\.run_id') { return $false }

    $pins = @(
        'actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1',
        'actions/setup-python@83679a892e2d95755f2dac6acb0bfd1e9ac5d548',
        'mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29',
        'mlugg/setup-zig@d1434d08867e3ee9daa34448df10607b98908d29',
        'actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9'
    )
    try {
        $job = Get-YamlJobText -Content $TestText -Name 'checks' -Source 'Test thread gate'
        $fastStep = Get-YamlStepBlock -Content $job -Name 'Fast thread-gate self-test' -Source 'Test thread gate'
        if ($fastStep -notmatch '(?m)^        timeout-minutes: 8\s*$' -or
            $fastStep -notmatch 'if \(\$selected -eq ''none''\) \{ return \}' -or
            $fastStep -notmatch 'python -I ci/selftest_jobs\.py \$paths' -or
            $fastStep -notmatch 'python -I ci/thread_gate_smoke\.py \$work\s+if \(\$LASTEXITCODE -ne 0\) \{ exit \$LASTEXITCODE \}') { return $false }

        foreach ($mode in 'full', 'appending') {
            $longJob = Get-YamlJobText -Content $SelftestText -Name "selftest-$mode" -Source 'Thread Gate Self-test'
            $minutes = if ($mode -eq 'full') { 295 } else { 185 }
            $uses = @([regex]::Matches($longJob, '(?m)^        uses: (\S+)') | ForEach-Object { $_.Groups[1].Value })
            if (($uses -join '|') -cne ($pins -join '|') -or
                $longJob -notmatch "(?m)^    timeout-minutes: $minutes\s*$" -or
                $longJob -notmatch 'python -I ci/selftest_jobs\.py \$paths') { return $false }
            $longStep = Get-YamlStepBlock -Content $longJob -Name "Run the $mode self-test" -Source 'Thread Gate Self-test'
            if ($longStep -notmatch '(?m)^        if: steps\.select\.outputs\.enabled == ''true''\s*$' -or
                $longStep -notmatch 'python -I ci/controls\.py @opts ') { return $false }
        }
    }
    catch {
        return $false
    }
    return $true
}

$selftestWorkflowText = Get-Content -LiteralPath (Join-Path $repoRoot '.github\workflows\thread-gate-selftest.yml') -Raw
if (-not (Test-ThreadGateWorkflowSplit $testWorkflowText $selftestWorkflowText)) {
    throw 'Test must gate its fast self-test and keep both long jobs in the independent workflow with their pinned actions.'
}
$selftestSplitControls = @(
    @{ TestText = $testWorkflowText + "`n  selftest-full:`n"; SelftestText = $selftestWorkflowText },
    @{ TestText = $testWorkflowText.Replace('python -I ci/thread_gate_smoke.py', 'python ci/thread_gate_smoke.py'); SelftestText = $selftestWorkflowText },
    @{ TestText = $testWorkflowText.Replace('timeout-minutes: 8', 'timeout-minutes: 12'); SelftestText = $selftestWorkflowText },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace('  workflow_dispatch:', "  push: {}`n  workflow_dispatch:") },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace('  workflow_dispatch:', "  schedule:`n    - cron: `"47 6 * * *`"`n  workflow_dispatch:") },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace('      - ".github/workflows/thread-gate-selftest.yml"', "      - `".github/workflows/thread-gate-selftest.yml`"`n  schedule:`n    - cron: `"47 6 * * *`"") },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace('github.event.pull_request.number', 'github.ref_name') },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace('actions/setup-python@83679a892e2d95755f2dac6acb0bfd1e9ac5d548', 'actions/setup-python@v6') },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace('timeout-minutes: 185', 'timeout-minutes: 8') },
    @{ TestText = $testWorkflowText; SelftestText = $selftestWorkflowText.Replace("if: steps.select.outputs.enabled == 'true'", 'if: always()') }
)
foreach ($mutation in $selftestSplitControls) {
    if (Test-ThreadGateWorkflowSplit @mutation) { throw 'The thread gate workflow split contract accepted a mutation.' }
}
Write-Host "Thread gate workflow split: $($selftestSplitControls.Count)/$($selftestSplitControls.Count) mutations rejected"

# A mutation for the step checks below: the named step's lines moved out of
# the job's steps sequence into a job-level block scalar (`<Key>: |`), where no
# step runs. A scan of the whole job text would still find its `- name:` line,
# so each check looks a step up in the steps sequence only
# (Get-YamlJobStepBlock).
function Move-YamlStepToJobMetadata {
    param(
        [Parameter(Mandatory)] [string] $JobText,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Key
    )

    $step = Get-YamlJobStepBlock -JobText $JobText -Name $Name -Source "moving '$Name' into job metadata"
    $body = $step.TrimEnd([char[]]"`r`n")
    $moved = $JobText.Replace($step, '').Replace("`n    steps:", "`n    ${Key}: |`n$body`n    steps:")
    if ($moved -ceq $JobText -or $moved -notmatch ("(?m)^    $([regex]::Escape($Key)): \|")) { throw "Moving '$Name' into job metadata changed nothing." }
    return $moved
}

# Pin the interpreter, isolated invocation, event inputs and the Win32 lint's
# enforce mode, which the Phase 0b switch (#753) set. Compare whole steps so
# extra arguments cannot override enforcement.
function Test-MigrationLintSteps {
    param([Parameter(Mandatory)] [string] $JobText)
    try {
        $steps = Get-YamlJobStepsText -JobText $JobText -Source 'migration lints'
        $python = Get-YamlStepBlock -Content $steps -Name 'Setup Python' -Source 'migration lints'
        $controls = Get-YamlStepBlock -Content $steps -Name 'Migration lint controls' -Source 'migration lints'
        $lints = Get-YamlStepBlock -Content $steps -Name 'Migration diff lints' -Source 'migration lints'
    }
    catch { return $false }
    if ($steps.IndexOf($python, [StringComparison]::Ordinal) -ge $steps.IndexOf($controls, [StringComparison]::Ordinal) -or
        $steps.IndexOf($controls, [StringComparison]::Ordinal) -ge $steps.IndexOf($lints, [StringComparison]::Ordinal)) { return $false }
    $activeLines = @($python -split '\r?\n' | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' }) -join "`n"
    $expectedPython = @'
      - name: Setup Python
        uses: actions/setup-python@83679a892e2d95755f2dac6acb0bfd1e9ac5d548 # v6.1.0
        with:
          python-version: "3.13"
'@
    if ($activeLines -cne $expectedPython.TrimEnd()) { return $false }
    $activeLines = @($controls -split '\r?\n' | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' }) -join "`n"
    $expectedControls = @'
      - name: Migration lint controls
        shell: pwsh
        run: python -I ci/test_lints.py
'@
    if ($activeLines -cne $expectedControls.TrimEnd()) { return $false }
    $activeLines = @($lints -split '\r?\n' | Where-Object { $_.Trim() -and $_ -notmatch '^\s*#' }) -join "`n"
    $expectedLints = @'
      - name: Migration diff lints
        shell: pwsh
        env:
          LINT_EVENT: ${{ github.event_name }}
          LINT_BASE: ${{ github.event.pull_request.base.sha }}
          LINT_HEAD: ${{ github.event.pull_request.head.sha || github.sha }}
          LINT_BEFORE: ${{ github.event.before }}
        run: python -I ci/run_lints.py --win32-mode enforce
'@
    # The Phase 0b switch (#753) made the lint blocking: report mode, which only prints its findings, is a weakening.
    return $activeLines -ceq $expectedLints.TrimEnd()
}
if (-not (Test-MigrationLintSteps -JobText $checksJob)) {
    throw 'Migration lints must pin Python 3.13, use isolated mode and exact event inputs, and enforce the Win32 lint.'
}
function Assert-MigrationLintMutations {
    param([Parameter(Mandatory)] [string] $JobText)
    $pythonStep = Get-YamlJobStepBlock -JobText $JobText -Name 'Setup Python' -Source 'migration lint controls'
    $lintStep = Get-YamlJobStepBlock -JobText $JobText -Name 'Migration diff lints' -Source 'migration lint controls'
    $mutations = @(
        $JobText.Replace('python -I ci/test_lints.py', 'python ci/test_lints.py'),
        $JobText.Replace('python -I ci/run_lints.py', 'python ci/run_lints.py'),
        $JobText.Replace('python-version: "3.13"', 'python-version: "3.14"'),
        $JobText.Replace('actions/setup-python@83679a892e2d95755f2dac6acb0bfd1e9ac5d548', 'actions/setup-python@v6'),
        $JobText.Replace('LINT_BASE: ${{ github.event.pull_request.base.sha }}', 'LINT_BASE: ${{ github.sha }}'),
        $JobText.Replace('LINT_HEAD: ${{ github.event.pull_request.head.sha || github.sha }}', 'LINT_HEAD: main'),
        $JobText.Replace('LINT_BEFORE: ${{ github.event.before }}', 'LINT_BEFORE: main'),
        $JobText.Replace('--win32-mode enforce', '--win32-mode enforce --win32-mode enforce'),
        $JobText.Replace('--win32-mode enforce', '--win32-mode report'),
        $JobText.Replace($pythonStep, '').Replace($lintStep, $lintStep + $pythonStep)
    )
    foreach ($key in @('concurrency', 'env')) {
        $mutations += Move-YamlStepToJobMetadata -JobText $JobText -Name 'Setup Python' -Key $key
    }
    foreach ($mutation in $mutations) {
        if ($mutation -ceq $JobText -or (Test-MigrationLintSteps -JobText $mutation)) {
            throw 'Migration lint workflow accepted a weakening mutation.'
        }
    }
    return $mutations.Count
}
$lintMutationCount = Assert-MigrationLintMutations -JobText $checksJob
Write-Host "Migration lint workflow: $lintMutationCount/$lintMutationCount weakening mutations rejected (enforce; report is one of them)"
foreach ($controlCase in @(
        @{ Name = 'Harness provenance and state controls (PowerShell 7)'; Shell = 'pwsh' },
        @{ Name = 'Harness provenance and state controls (Windows PowerShell 5.1)'; Shell = 'powershell' }
    )) {
    $step = Get-YamlStepBlock -Content $checksJob -Name $controlCase.Name -Source $testWorkflow
    if ($step -notmatch ('(?m)^ {8}shell: ' + $controlCase.Shell + '\s*$') -or
        $step -notmatch '(?m)^ {8}run: \|\r?\n {10}\./test/windows/interactive-win11-measure-contract\.ps1\r?\n {10}\./test/windows/interactive-win11-state-guard-contract\.ps1\s*$') {
        throw "Missing executable provenance and state controls: $($controlCase.Name)"
    }
}
foreach ($shellCase in @(
        @{ Name = 'PowerShell shell integration tests (PowerShell 7)'; Shell = 'pwsh'; Script = 'powershell-shell-integration' },
        @{ Name = 'PowerShell shell integration tests (Windows PowerShell 5.1)'; Shell = 'powershell'; Script = 'powershell-shell-integration' },
        @{ Name = 'Bash shell integration tests (Git Bash)'; Shell = 'pwsh'; Script = 'bash-shell-integration' }
    )) {
    $step = Get-YamlStepBlock -Content $checksJob -Name $shellCase.Name -Source $testWorkflow
    # Step fields sit at eight spaces; the lines of a `run: |` body sit deeper,
    # so a script name in a comment or string there does not count.
    if ($step -notmatch ('(?m)^ {8}shell: ' + $shellCase.Shell + '\s*$') -or
        $step -notmatch ('(?m)^ {8}run: \./test/windows/' + $shellCase.Script + '\.ps1\s*$')) {
        throw "Missing behavioural shell-integration coverage: $($shellCase.Name)"
    }
}
$hintsStep = Get-YamlStepBlock -Content $checksJob -Name 'Interactive hints contract checks' -Source $testWorkflow
if ($hintsStep -notmatch 'run: ./test/windows/Test-InteractiveWin11HintsContracts\.ps1') {
    throw 'Hosted CI must run the hints contracts.'
}
$pathFilterStep = Get-YamlStepBlock -Content $checksJob -Name 'CI script tests (path filter, gate, reports)' -Source $testWorkflow
if ($pathFilterStep -notmatch '(?m)^        run: \./test/windows/ci-scripts\.ps1\s*$') {
    throw 'The checks job must run the CI script tests.'
}
$libVtJob = Get-YamlJobText -Content $testWorkflowText -Name 'windows-lib-vt' -Source $testWorkflow
$libVtStep = Get-YamlStepBlock -Content $libVtJob -Name 'Run libghostty-vt and C API tests' -Source $testWorkflow
if ($libVtStep -notmatch 'run: zig build test-lib-vt -Demit-lib-vt=true --summary all') {
    throw 'CI must run the separate libghostty-vt graph and report its test count.'
}
# ZIG017-RUN-ENV-01: CI configures with a sentinel variable and fails if the
# build cache holds it (the end-to-end half of Contracts.21).
$sentinelStep = Get-YamlStepBlock -Content $libVtJob -Name 'The build configuration holds no environment copy' -Source $testWorkflow
if ($sentinelStep -notmatch '(?m)^        run: \./scripts/check-configure-environment\.ps1\s*$') {
    throw 'CI must check that a configure writes no environment copy into the build cache.'
}
# PLAN decision 15: the kept examples build on Windows (upstream's
# build-examples-cmake-windows, with the Zig examples).
$examplesJob = Get-YamlJobText -Content $testWorkflowText -Name 'windows-examples' -Source $testWorkflow
$examplesStep = Get-YamlStepBlock -Content $examplesJob -Name 'Build the libghostty-vt examples' -Source $testWorkflow
if ($examplesStep -notmatch '(?m)^        run: \./scripts/build-examples-windows\.ps1\s*$') {
    throw 'CI must build the libghostty-vt examples on Windows.'
}
# Required coverage must execute and propagate failures at both YAML levels.
# The experimental ConPTY job is intentionally excluded from this contract.
function Test-MandatoryWorkflowCoverage {
    param(
        [Parameter(Mandatory)] [string] $JobText,
        [Parameter(Mandatory)] [string[]] $StepNames
    )

    if ($JobText -match '(?m)^    [''"]?(?:if|continue-on-error)[''"]?[ \t]*:') { return $false }
    foreach ($name in $StepNames) {
        try { $step = Get-YamlJobStepBlock -JobText $JobText -Name $name -Source 'required coverage' } catch { return $false }
        if ($step -match '(?m)^        [''"]?(?:if|continue-on-error)[''"]?[ \t]*:') { return $false }
    }
    return $true
}
$coverageMutationCount = 0
foreach ($coverage in @(
        @{ Job = $checksJob; Steps = @(
                'Flagship verification contract checks',
                'Setup Python',
                'Migration lint controls',
                'Migration diff lints',
                'Armed renderer-state thread gate',
                'Thread role source checks',
                'Fast thread-gate self-test',
                'PowerShell shell integration tests (PowerShell 7)',
                'PowerShell shell integration tests (Windows PowerShell 5.1)',
                'Harness provenance and state controls (PowerShell 7)',
                'Harness provenance and state controls (Windows PowerShell 5.1)',
                'Bash shell integration tests (Git Bash)',
                'Cmd and Clink integration tests (portable)',
                'Interactive hints contract checks',
                'CI script tests (path filter, gate, reports)'
            ) }
    )) {
    if (-not (Test-MandatoryWorkflowCoverage -JobText $coverage.Job -StepNames $coverage.Steps)) {
        throw 'Required shell, hints, and library coverage must be unconditional and fail closed.'
    }
    foreach ($setting in @(
            'if: false', 'continue-on-error: true',
            "'if': false", "'continue-on-error': true",
            '"if": false', '"continue-on-error": true',
            'if : false', 'continue-on-error : true'
        )) {
        $mutations = @($coverage.Job.Replace('    steps:', "    $setting`n    steps:"))
        foreach ($name in $coverage.Steps) {
            $mutations += $coverage.Job.Replace("      - name: $name", "      - name: $name`n        $setting")
            # Once per step, not per setting: its lines moved into job metadata.
            if ($setting -ceq 'if: false') {
                foreach ($key in @('concurrency', 'env')) { $mutations += Move-YamlStepToJobMetadata -JobText $coverage.Job -Name $name -Key $key }
            }
        }
        foreach ($mutation in $mutations) {
            if (Test-MandatoryWorkflowCoverage -JobText $mutation -StepNames $coverage.Steps) {
                throw "Required coverage accepted a disabled or ignored mutation: $setting"
            }
            $coverageMutationCount++
        }
    }
}
Write-Host "Required workflow coverage: $coverageMutationCount/$coverageMutationCount disabling mutations rejected"
$conptyProbeStepName = 'Run opt-in ConPTY transport and key input probes'
$conptyProbeVariables = @('NOCTTY_RUN_CONPTY_TRANSPORT_TEST', 'NOCTTY_CONPTY_TRANSPORT_PROBE', 'NOCTTY_CONPTY_KEY_INPUT_PROBE')
function Test-ConptyProbeJob {
    param([Parameter(Mandatory)] [string] $JobText)

    try { $step = Get-YamlJobStepBlock -JobText $JobText -Name $conptyProbeStepName -Source 'opt-in ConPTY probes' }
    catch { return $false }
    if ($JobText -notmatch '(?m)^    continue-on-error: true\s*$' -or
        $JobText -notmatch '(?m)^    timeout-minutes: 20\s*$' -or
        $step -notmatch '(?m)^        timeout-minutes: 15\s*$' -or
        $step -notmatch '-Dtest-filter=ConPTY --summary all') { return $false }
    foreach ($probeVariable in $conptyProbeVariables) {
        if ($step -notmatch ($probeVariable + ': (?<quote>[''"])1\k<quote>')) { return $false }
    }
    return $true
}
$conptyJob = Get-YamlJobText -Content $testWorkflowText -Name 'windows-conpty-probes' -Source $testWorkflow
if (-not (Test-ConptyProbeJob -JobText $conptyJob)) {
    throw 'Experimental ConPTY coverage must be optional, bounded, and run the child dispatch test with its scoped probe variables.'
}
foreach ($probeVariable in $conptyProbeVariables) {
    if ($testWorkflowText.Replace($conptyJob, '') -match $probeVariable) { throw 'ConPTY probe variables must stay out of the required Windows jobs.' }
}
foreach ($key in @('concurrency', 'env')) {
    $moved = Move-YamlStepToJobMetadata -JobText $conptyJob -Name $conptyProbeStepName -Key $key
    if (Test-ConptyProbeJob -JobText $moved) { throw "Experimental ConPTY coverage accepted a probe step moved into job-level '$key'." }
}
Write-Host 'Experimental ConPTY probes: 2/2 misplaced-step mutations rejected'

# The compiled jobs are filtered by path. A filter may skip a job, never weaken
# it: the only job-level condition is the changes flag, nothing may ignore a
# failure, and its mandatory steps stay unconditional. The gate then requires
# exactly the jobs that carry a flag.
function Test-FilteredJobCoverage {
    param(
        [Parameter(Mandatory)] [string] $JobText,
        [Parameter(Mandatory)] [string] $Flag,
        [Parameter(Mandatory)] [string[]] $StepNames
    )

    if ($JobText -notmatch '(?m)^    needs: changes\s*$') { return $false }
    if ($JobText -notmatch ("(?m)^    if: needs\.changes\.outputs\.$Flag == 'true'\s*$")) { return $false }
    if ($JobText -match '(?m)^    [''"]?continue-on-error[''"]?[ \t]*:') { return $false }
    foreach ($name in $StepNames) {
        try { $step = Get-YamlJobStepBlock -JobText $JobText -Name $name -Source 'filtered job coverage' } catch { return $false }
        if ($step -match '(?m)^        [''"]?(?:if|continue-on-error)[''"]?[ \t]*:') { return $false }
    }
    return $true
}
$filteredJobs = @(
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'tests'; Flag = 'tests'; Steps = @('Zig formatting', 'Full Zig test suite', 'Native Win32 compositor tests') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'bench'; Flag = 'bench'; Steps = @('Headless benchmark regression gates') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'build'; Flag = 'build'; Steps = @('Build executable', 'Build ConPTY host spike', 'Verify default source-build shader mode', 'Verify source build stages the pinned ConPTY', 'Build without D3D11 beta') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'renderer-smoke'; Flag = 'renderer_smoke'; Steps = @('Build D3D11 lifecycle smoke tools', 'Hidden-desktop x64 WARP lifecycle smoke') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'cross-arm64'; Flag = 'cross_arm64'; Steps = @('Build ARM64 executable', 'Verify ARM64 source build stages the pinned ConPTY') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'windows-lib-vt'; Flag = 'lib_vt'; Steps = @('The build configuration holds no environment copy', 'Run libghostty-vt and C API tests') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'windows-examples'; Flag = 'lib_vt'; Steps = @('Build the libghostty-vt examples') }
    @{ Workflow = $testWorkflow; Text = $testWorkflowText; Job = 'windows-portable-smoke'; Flag = 'portable_smoke'; Steps = @('Run portable package CLI smoke') }
    @{ Workflow = $windowsArmWorkflow; Text = $windowsArmWorkflowText; Job = 'arm64-tests'; Flag = 'arm64_tests'; Steps = @('Verify native ARM64 runner', 'Run ARM64 Zig tests') }
    @{ Workflow = $windowsArmWorkflow; Text = $windowsArmWorkflowText; Job = 'arm64-build'; Flag = 'arm64_build'; Steps = @('Verify native ARM64 runner', 'Build and package ARM64 binaries', 'Run ARM64 CLI smoke', 'Build ARM64 D3D11 smoke tools', 'Hidden-desktop ARM64 WARP lifecycle smoke', 'Run packaged ARM64 CLI smoke') }
)
$filteredMutationCount = 0
foreach ($filtered in $filteredJobs) {
    $jobText = Get-YamlJobText -Content $filtered.Text -Name $filtered.Job -Source $filtered.Workflow
    if (-not (Test-FilteredJobCoverage -JobText $jobText -Flag $filtered.Flag -StepNames $filtered.Steps)) {
        throw "Filtered job '$($filtered.Job)' must carry exactly its changes flag '$($filtered.Flag)' and keep its mandatory steps unconditional and fail closed ($($filtered.Workflow))."
    }
    $mutations = @(
        $jobText.Replace("    if: needs.changes.outputs.$($filtered.Flag) == 'true'", '    if: true')
        $jobText.Replace("    if: needs.changes.outputs.$($filtered.Flag) == 'true'", "    if: needs.changes.outputs.$($filtered.Flag) != 'false'")
        $jobText.Replace('    needs: changes', '    needs: []')
        $jobText.Replace('    steps:', "    continue-on-error: true`n    steps:")
    )
    foreach ($name in $filtered.Steps) {
        foreach ($setting in @('if: false', 'continue-on-error: true')) {
            $mutations += $jobText.Replace("      - name: $name", "      - name: $name`n        $setting")
        }
        foreach ($key in @('concurrency', 'env')) { $mutations += Move-YamlStepToJobMetadata -JobText $jobText -Name $name -Key $key }
    }
    foreach ($mutation in $mutations) {
        if (Test-FilteredJobCoverage -JobText $mutation -Flag $filtered.Flag -StepNames $filtered.Steps) {
            throw "Filtered job '$($filtered.Job)' accepted a weakened mutation."
        }
        $filteredMutationCount++
    }
}
Write-Host "Filtered job coverage: $filteredMutationCount/$filteredMutationCount weakening mutations rejected"

# The build job's 'Build ConPTY host spike' step is the only build of the
# standalone ConPTY host (src/conpty_host.zig, built only with
# -Demit-conpty-host); the executable build before it leaves that source
# uncompiled. The coverage above keeps the step unconditional by its name, and
# this pins what it runs: its YAML lines, comments and blank lines aside, are
# exactly its name and this one command, so a step that keeps the name and
# drops, replaces or wraps the command fails. The step is looked up in the job's
# steps sequence only, so its lines moved into job metadata fail too.
function Test-ConptyHostBuildStep {
    param([Parameter(Mandatory)] [string] $JobText)

    try {
        $step = Get-YamlJobStepBlock -JobText $JobText -Name 'Build ConPTY host spike' -Source 'ConPTY host build step'
    }
    catch { return $false }
    $lines = @($step -split '\r?\n' | Where-Object { $_ -notmatch '\A[ \t]*(?:#.*)?\z' } | ForEach-Object { $_.TrimEnd() })
    return $lines.Count -eq 2 -and
        $lines[0] -ceq '      - name: Build ConPTY host spike' -and
        $lines[1] -ceq '        run: zig build -Demit-conpty-host=true'
}
$conptyHostBuildJob = Get-YamlJobText -Content $testWorkflowText -Name 'build' -Source $testWorkflow
if (-not (Test-ConptyHostBuildStep -JobText $conptyHostBuildJob)) {
    throw "The build job's 'Build ConPTY host spike' step must run exactly 'zig build -Demit-conpty-host=true' ($testWorkflow)."
}
$conptyHostCommand = '        run: zig build -Demit-conpty-host=true'
$conptyHostMutations = @(
    @{ Name = 'the command removed'; To = '' }
    @{ Name = 'the command replaced'; To = '        run: zig version' }
    @{ Name = 'the option turned off'; To = '        run: zig build -Demit-conpty-host=false' }
    @{ Name = 'the option dropped'; To = '        run: zig build' }
    @{ Name = 'the command commented out'; To = '        run: # zig build -Demit-conpty-host=true' }
    @{ Name = 'the failure ignored'; To = "$conptyHostCommand || exit 0" }
    @{ Name = 'a block scalar that runs something else'; To = "        run: |`n          zig version" }
    @{ Name = 'another working directory'; To = "        working-directory: src`n$conptyHostCommand" }
)
foreach ($key in @('concurrency', 'env')) {
    $conptyHostMutations += @{ Name = "the step's lines moved into a job-level ``${key}: |`` block scalar"; Job = (Move-YamlStepToJobMetadata -JobText $conptyHostBuildJob -Name 'Build ConPTY host spike' -Key $key) }
}
foreach ($mutation in $conptyHostMutations) {
    $mutant = if ($mutation.ContainsKey('Job')) { $mutation.Job } else { $conptyHostBuildJob.Replace($conptyHostCommand, $mutation.To) }
    if ($mutant -ceq $conptyHostBuildJob) { throw "ConPTY host build step mutation '$($mutation.Name)' changed nothing." }
    if (Test-ConptyHostBuildStep -JobText $mutant) { throw "ConPTY host build step accepted $($mutation.Name)." }
}
Write-Host "ConPTY host build step: command pinned; $($conptyHostMutations.Count)/$($conptyHostMutations.Count) mutations rejected"

# Every Zig job restores only verified dependency packages, never build output
# (a failed or cancelled job can save incomplete generated files).
foreach ($zigJob in @(
        @{ Workflow = $testWorkflow; Text = $testWorkflowText; Jobs = @('tests', 'bench', 'build', 'renderer-smoke', 'cross-arm64', 'windows-lib-vt', 'windows-examples', 'windows-conpty-probes', 'windows-portable-smoke', 'bench-trend') }
        @{ Workflow = $windowsArmWorkflow; Text = $windowsArmWorkflowText; Jobs = @('arm64-tests', 'arm64-build') }
    )) {
    foreach ($jobName in $zigJob.Jobs) {
        $jobText = Get-YamlJobText -Content $zigJob.Text -Name $jobName -Source $zigJob.Workflow
        $setup = Get-YamlStepBlock -Content $jobText -Name 'Setup Zig' -Source "$($zigJob.Workflow) :: $jobName"
        if ($setup -notmatch '(?ms)with:\s+version: 0\.17\.1\s+.*?use-cache: false') {
            throw "$($zigJob.Workflow) job '$jobName': Zig builds must not restore failed Zig build caches."
        }
        $cache = Get-YamlStepBlock -Content $jobText -Name 'Cache Zig dependency packages' -Source "$($zigJob.Workflow) :: $jobName"
        if ($cache -notmatch '(?m)^ {10}path: \$\{\{ github\.workspace \}\}\\\.zig-global-cache/p\s*$') {
            throw "$($zigJob.Workflow) job '$jobName': only the verified dependency package directory may be cached."
        }
    }
}

$gateStepName = 'Every needed job succeeded and every skipped job was not needed'
# The gate's own steps decide whether a skipped or failed job fails the run, so
# neither may be conditional or ignore failure, and the validating step must
# read the needs context it was given.
function Test-GateJobShape {
    param([Parameter(Mandatory)] [string] $JobText)

    try {
        $steps = Get-YamlJobStepsText -JobText $JobText -Source 'gate job'
        $step = Get-YamlStepBlock -Content $steps -Name $gateStepName -Source 'gate job'
    }
    catch { return $false }
    if ($steps -match '(?m)^        [''"]?(?:if|continue-on-error)[''"]?[ \t]*:') { return $false }
    return ($step -match '(?m)^          NEEDS_JSON: \$\{\{ toJSON\(needs\) \}\}\s*$') -and
        ($step -match '(?m)^        run: \./scripts/ci-gate\.ps1 -NeedsJson \$env:NEEDS_JSON -Expect \S+\s*$') -and
        ($step -match '(?m)^        shell: pwsh\s*$')
}

# The path filter, its outputs and the gates agree. The flags the workflows
# read are the ones Get-CiJobFlags prints, the changes job exposes each of them,
# and each gate requires exactly the jobs that carry one.
$knownFlags = & {
    . (Join-Path $repoRoot 'scripts\ci-changed-paths.ps1') -LibraryOnly
    @((Get-CiJobFlags -Selection (New-CiSelection $true)).Keys)
}
foreach ($gated in @(
        @{ Workflow = $testWorkflow; Text = $testWorkflowText; Gate = 'windows'; GateName = 'Windows Build And Tests'
            # The one filtered job the required gate leaves out: the
            # experimental probes, which may fail (continue-on-error).
            Own = @('windows-conpty-probes') }
        @{ Workflow = $windowsArmWorkflow; Text = $windowsArmWorkflowText; Gate = 'native-arm64'; GateName = 'Native Windows ARM64 Tests'; Own = @() }
    )) {
    $changesJob = Get-YamlJobText -Content $gated.Text -Name 'changes' -Source $gated.Workflow
    if ($changesJob -notmatch '(?m)^\s+run: \./scripts/ci-changed-paths\.ps1 -EventName \$env:EVENT_NAME -BaseSha \$env:BASE_SHA -HeadSha \$env:HEAD_SHA\s*$' -or
        $changesJob -notmatch '(?m)^\s+fetch-depth: 0\s*$' -or
        $changesJob -notmatch '(?m)^    runs-on: ubuntu-') {
        throw "$($gated.Workflow): the changes job must run the path filter on a full-history checkout."
    }
    $outputNames = @([regex]::Matches($changesJob, '(?m)^      (\w+): \$\{\{ steps\.filter\.outputs\.(\w+) \}\}\s*$') | ForEach-Object {
            if ($_.Groups[1].Value -cne $_.Groups[2].Value) { throw "$($gated.Workflow): changes output '$($_.Groups[1].Value)' reads '$($_.Groups[2].Value)'." }
            $_.Groups[1].Value
        })
    foreach ($output in $outputNames) {
        if ($output -cnotin $knownFlags) { throw "$($gated.Workflow): changes output '$output' is not a flag of scripts/ci-changed-paths.ps1." }
    }
    $gateJob = Get-YamlJobText -Content $gated.Text -Name $gated.Gate -Source $gated.Workflow
    # always(): the `main: CI gates` ruleset requires the gate, and under
    # !cancelled() a cancelled run skips it, which a required check reads as
    # passing.
    if ($gateJob -notmatch ("(?m)^    name: " + [regex]::Escape($gated.GateName) + "\s*$") -or
        $gateJob -notmatch '(?m)^    if: \$\{\{ always\(\) \}\}\s*$' -or
        $gateJob -notmatch '(?m)^    runs-on: ubuntu-' -or
        $gateJob -match '(?m)^    continue-on-error:') {
        throw "$($gated.Workflow): the gate job '$($gated.Gate)' must keep the name '$($gated.GateName)', run always (a cancelled run included) and never ignore failure."
    }
    if (-not (Test-GateJobShape -JobText $gateJob)) {
        throw "$($gated.Workflow): the gate job '$($gated.Gate)' must run scripts/ci-gate.ps1 on toJSON(needs) in an unconditional step that cannot ignore failure."
    }
    $gateMutations = @(
        $gateJob.Replace('      - name: Every needed job', "      - name: Every needed job`n        continue-on-error: true")
        $gateJob.Replace('      - name: Every needed job', "      - name: Every needed job`n        if: false")
        $gateJob.Replace('      - name: Checkout the gate script', "      - name: Checkout the gate script`n        continue-on-error: true")
        $gateJob.Replace('NEEDS_JSON: ${{ toJSON(needs) }}', "NEEDS_JSON: '{}'")
        $gateJob.Replace('-NeedsJson $env:NEEDS_JSON', '-NeedsJson ''{}''')
        $gateJob.Replace('./scripts/ci-gate.ps1', './scripts/ci-gate-disabled.ps1')
    )
    foreach ($key in @('concurrency', 'env')) {
        $gateMutations += Move-YamlStepToJobMetadata -JobText $gateJob -Name $gateStepName -Key $key
    }
    foreach ($gateMutation in $gateMutations) {
        if ($gateMutation -ceq $gateJob -or (Test-GateJobShape -JobText $gateMutation)) {
            throw "$($gated.Workflow): the gate job accepted a weakened mutation."
        }
    }
    $gateStep = Get-YamlJobStepBlock -JobText $gateJob -Name $gateStepName -Source $gated.Workflow
    $expectMatch = [regex]::Match($gateStep, '(?m)-Expect (?<list>\S+)\s*$')
    if (-not $expectMatch.Success) { throw "$($gated.Workflow): the gate job has no -Expect list." }
    $expected = @{}
    foreach ($entry in ($expectMatch.Groups['list'].Value -split ',')) {
        $job, $flag = $entry -split ':', 2
        $expected[$job] = $flag
    }
    $needsMatch = [regex]::Match($gateJob, '(?m)^    needs:\s*\[(?<list>[^\]]*)\]\s*$')
    $needed = @($needsMatch.Groups['list'].Value -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $neededText = ($needed | Sort-Object) -join ','
    $expectedText = ((@('changes') + @($expected.Keys)) | Sort-Object) -join ','
    if ($neededText -cne $expectedText) {
        throw "$($gated.Workflow): the gate's needs [$($needed -join ', ')] must be changes plus the jobs in -Expect [$(@($expected.Keys) -join ', ')]."
    }
    # Every job in the workflow that waits for the changes job is either gated
    # or named as having a check of its own.
    foreach ($jobMatch in [regex]::Matches($gated.Text, '(?m)^  (?<id>[\w-]+):\s*$')) {
        $id = $jobMatch.Groups['id'].Value
        $text = Get-YamlJobText -Content $gated.Text -Name $id -Source $gated.Workflow
        $flagMatch = [regex]::Match($text, "(?m)^    if: needs\.changes\.outputs\.(\w+) == 'true'\s*$")
        if (-not $flagMatch.Success) { continue }
        if ($flagMatch.Groups[1].Value -cnotin $knownFlags) { throw "$($gated.Workflow) job '$id' reads the unknown flag '$($flagMatch.Groups[1].Value)'." }
        if ($id -in $gated.Own) { continue }
        if (-not $expected.ContainsKey($id) -or $expected[$id] -cne $flagMatch.Groups[1].Value) {
            throw "$($gated.Workflow) job '$id' is filtered by '$($flagMatch.Groups[1].Value)' but the gate does not require it with that flag."
        }
    }
    foreach ($job in $expected.Keys) {
        if ($expected[$job] -ceq 'always') { continue }
        if ($expected[$job] -cnotin $knownFlags) { throw "$($gated.Workflow): the gate expects '$job' under the unknown flag '$($expected[$job])'." }
    }
}
$armTestStep = Get-YamlStepBlock -Content $windowsArmWorkflowText -Name 'Run ARM64 Zig tests' -Source $windowsArmWorkflow
$armBuildStep = Get-YamlStepBlock -Content $windowsArmWorkflowText -Name 'Build and package ARM64 binaries' -Source $windowsArmWorkflow
if ($armTestStep -notmatch '-Dcustom-shaders=true.*?--summary all' -or
    $armBuildStep -notmatch '-Optimize ReleaseFast') {
    throw 'ARM64 CI must test shaders and compile the release optimization mode.'
}
$releaseTests = Get-YamlStepBlock -Content $releaseWindowsJob -Name 'Run full test suite' -Source $releaseWorkflow
if ($releaseTests -notmatch '-Dcustom-shaders=true --summary all') {
    throw 'Release tests must use shipped shader support and report the test count.'
}
. (Join-Path $repoRoot 'scripts/windows-package-notices.ps1')
function Assert-InnoSetupSourceTags {
    param([string] $Text, [string] $Version)

    $expectedTag = 'is-' + $Version.Replace('.', '_')
    $tags = [regex]::Matches($Text, 'is-[0-9]+_[0-9]+_[0-9]+')
    if ($tags.Count -eq 0 -or @($tags | Where-Object Value -CNE $expectedTag).Count -ne 0) {
        throw 'The Inno Setup source tags must match the release pin.'
    }
}

function Assert-InnoSetupNoticePin {
    param([string] $WorkflowText, [string] $NoticesText)

    $expectedVersion = Get-ReleaseInnoSetupVersion -WorkflowText $WorkflowText
    $headings = [regex]::Matches(
        $NoticesText,
        '(?m)^={79}\r?\n33\. Inno Setup (?<version>[0-9]+\.[0-9]+\.[0-9]+) and Setup runtime components\r?\n={79}\r?$'
    )
    if ($headings.Count -ne 1 -or $headings[0].Groups['version'].Value -cne $expectedVersion) {
        throw 'Entry 33 must name the Inno Setup version pinned in the release workflow.'
    }
    Assert-InnoSetupSourceTags -Text $NoticesText -Version $expectedVersion
}
$innoNoticesText = Get-Content -LiteralPath (Join-Path $repoRoot 'dist/windows/THIRD-PARTY-NOTICES.txt') -Raw
Assert-InnoSetupNoticePin -WorkflowText $releaseWindowsJob -NoticesText $innoNoticesText

$innoPin = Get-ReleaseInnoSetupVersion -WorkflowText $releaseWindowsJob
$changedInnoPin = if ($innoPin -ceq '0.0.1') { '0.0.2' } else { '0.0.1' }
$changedInnoWorkflow = $releaseWindowsJob.Replace("innosetup --version=$innoPin ", "innosetup --version=$changedInnoPin ")
$staleTag = 'is-' + $changedInnoPin.Replace('.', '_')
$staleInnoLink = [regex]::new('is-[0-9]+_[0-9]+_[0-9]+').Replace($innoNoticesText, $staleTag, 1)
foreach ($mutation in @(
    @{
        Workflow = $changedInnoWorkflow
        Notices = $innoNoticesText
        Failure = 'Entry 33 must name the Inno Setup version pinned in the release workflow.'
    },
    @{
        Workflow = $releaseWindowsJob
        Notices = $staleInnoLink
        Failure = 'The Inno Setup source tags must match the release pin.'
    }
)) {
    try {
        Assert-InnoSetupNoticePin -WorkflowText $mutation.Workflow -NoticesText $mutation.Notices
        throw "Inno Setup notice pin control accepted a mutation: $($mutation.Failure)"
    }
    catch {
        if ($_.Exception.Message -cne $mutation.Failure) { throw }
    }
}

function Test-InnoSetupReleaseStep {
    param([string] $Step)

    $run = [regex]::Match($Step, '(?ms)^ {8}run: >\r?\n(?<script>(?: {10}[^\r\n]+\r?(?:\n|$))+)')
    $run.Success -and $run.Groups['script'].Value -cmatch '(?m)^ {10}\./scripts/build-package-windows\.ps1\r?$' -and
        [regex]::Matches($run.Groups['script'].Value, '(?m)^ {10}-RequirePinnedInnoSetup\r?$').Count -eq 1
}
foreach ($name in 'Build and package x64 release artifacts', 'Build and package ARM64 release artifacts') {
    $releaseBuildStep = Get-YamlStepBlock -Content $releaseWindowsJob -Name $name -Source $releaseWorkflow
    if (-not (Test-InnoSetupReleaseStep -Step $releaseBuildStep)) {
        throw 'The release packaging step must pass -RequirePinnedInnoSetup.'
    }
    if (Test-InnoSetupReleaseStep -Step $releaseBuildStep.Replace('-RequirePinnedInnoSetup', '')) {
        throw 'The workflow control accepted removal of -RequirePinnedInnoSetup.'
    }
}
$packagingWrapper = Get-Content -LiteralPath (Join-Path $repoRoot 'scripts/build-package-windows.ps1') -Raw
$forward = '$packageArgs.RequirePinnedInnoSetup = $true'
$pattern = '(?ms)if \(\$RequirePinnedInnoSetup\) \{\s*' + [regex]::Escape($forward) + '\s*\}.*?package-windows\.ps1.*?@packageArgs'
if ($packagingWrapper -cnotmatch $pattern -or $packagingWrapper.Replace($forward, '') -cmatch $pattern) {
    throw 'The build-package wrapper must forward -RequirePinnedInnoSetup.'
}
if ($armBuildStep -match '(?:^|\s)-(RequireInstaller|RequirePinnedInnoSetup|SkipInstaller)(?=[:\s]|$)') {
    throw 'The ARM64 PR packaging step must use the default installer policy.'
}

function Test-SetupLicenseAgreement {
    param([string] $AddendumText, [string] $InstallerText)

    (Get-CanonicalTextSha256 -Text $AddendumText) -ceq '225179095826800f030b3ede384b81299ba48dd50415d0f502295a0d047f9141' -and
        [regex]::Matches($InstallerText, '(?m)^LicenseFile=\{#OutputDir\}\\setup-license\.txt\r?$').Count -eq 1
}
$setupAddendumText = Get-Content -LiteralPath (Join-Path $repoRoot 'dist/windows/SETUP-RUNTIME-LICENSE.txt') -Raw
$setupScriptText = Get-Content -LiteralPath (Join-Path $repoRoot 'dist/windows/noctty.iss') -Raw
Assert-InnoSetupSourceTags -Text $setupAddendumText -Version $innoPin
if (-not (Test-SetupLicenseAgreement -AddendumText $setupAddendumText -InstallerText $setupScriptText) -or
    (Test-SetupLicenseAgreement -AddendumText ($setupAddendumText + 'changed') -InstallerText $setupScriptText) -or
    (Test-SetupLicenseAgreement -AddendumText $setupAddendumText -InstallerText $setupScriptText.Replace('{#OutputDir}\setup-license.txt', '{#StageDir}\LICENSE'))) {
    throw 'Setup must display the generated agreement with its approved runtime addendum.'
}
$setupAgreementOutput = '-OutputPath (Join-Path $stageBase "setup-license.txt")'
$setupAgreementPattern = '(?ms)Write-InnoSetupLicense.*?-LicensePath \$licensePath.*?-AddendumPath \(Join-Path \$repoRoot "dist/windows/SETUP-RUNTIME-LICENSE\.txt"\).*?' +
    [regex]::Escape($setupAgreementOutput) + '.*?& \$isccPath'
if ($windowsPackagerText -cnotmatch $setupAgreementPattern -or
    $windowsPackagerText.Replace($setupAgreementOutput, '') -cmatch $setupAgreementPattern) {
    throw 'Windows packaging must write the displayed Setup license before invoking ISCC.'
}
Invoke-ContractTable -Contracts @(
    @{
        File = $windowsArmWorkflow
        Content = {
            $windowsArmWorkflowText
        }
        Pattern = 'FORCE_JAVASCRIPT_ACTIONS_TO_NODE24: "true"'
        Kind = 'Text'
        Description = 'the JavaScript action runtime workaround remains scoped to Windows ARM64'
    }
)
foreach ($leafHarness in @($shaderHarness, (Join-Path $repoRoot 'test\windows\interactive-win11-shader-pacing.ps1'))) {
    # A leaf rebuild in measurement mode rebuilds the measurement generation,
    # never a product-AUMID zig-out build.
    if ((Get-Content -LiteralPath $leafHarness -Raw) -notmatch '(?s)if \(\$Rebuild\) \{\s*if \(Test-InteractiveWin11MeasureMode\) \{[^{}]*?Invoke-InteractiveWin11Build -RepoRoot \$repoRoot\s*\}\s*else \{.*?zig build -Demit-exe=true -Dcustom-shaders=true') {
        throw "Shader leaf rebuilds a product-AUMID build in measurement mode: $leafHarness"
    }
}
Invoke-ContractTable -Contracts @(
    @{
        File = $shaderHarness
        Pattern = 'zig build -Demit-exe=true -Dcustom-shaders=true'
        Kind = 'Workflow'
        Description = 'shader harness rebuilds the executable with custom shader support'
    }
    @{
        File = $shaderHarness
        Pattern = "(?s)custom shaders: enabled.*?R -ge 220.*?G -le 40.*?B -ge 220"
        Kind = 'Workflow'
        Description = 'shader harness verifies both the compiled capability and visible magenta output'
    }
    @{
        File = $shaderHarness
        Pattern = '(?ms)Show-StatefulHost \$hostHwnd\r?\n\s+\$shot = Save-StatefulScreenCapture -Hwnd \$surface\.Hwnd .*?Show-StatefulHost \$hostHwnd\r?\n\s+\$argb = Get-StatefulPixel'
        Kind = 'Workflow'
        Description = 'shader harness refocuses the host immediately before both screen-pixel captures'
    }
    @{
        File = "$testWorkflow :: Verify default source-build shader mode"
        Content = {
            (Get-YamlStepBlock -Content $testWorkflowText -Name 'Verify default source-build shader mode' -Source $testWorkflow)
        }
        Pattern = '(?ms)noctty\.com \+version.*?Build Config.*?custom shaders: disabled'
        Kind = 'Text'
        Description = 'default source build executes the CLI and reports custom shaders disabled'
    }
    @{
        File = (Join-Path $repoRoot 'scripts\dev-windows.cmd')
        Pattern = '(?s)if "%ZIG_GLOBAL_CACHE_DIR%"=="" set "ZIG_GLOBAL_CACHE_DIR=.*?if "%ZIG_LOCAL_CACHE_DIR%"=="" set "ZIG_LOCAL_CACHE_DIR='
        Kind = 'Workflow'
        Description = 'Windows bootstrap preserves caller-provided Zig cache isolation'
    }
    @{
        File = (Join-Path $repoRoot 'scripts\dev-windows.ps1')
        Pattern = '(?s)IsNullOrWhiteSpace\(\$env:ZIG_GLOBAL_CACHE_DIR\).*?IsNullOrWhiteSpace\(\$env:ZIG_LOCAL_CACHE_DIR\)'
        Kind = 'Workflow'
        Description = 'PowerShell Windows bootstrap preserves caller-provided Zig cache isolation'
    }
    @{
        File = "$testWorkflow :: Upload interactive evidence"
        Content = {
            (Get-YamlStepBlock -Content $testWorkflowText -Name 'Upload interactive evidence' -Source $testWorkflow)
        }
        Pattern = '(?ms)include-hidden-files: true.*?github\.workspace.*?\.sandbox/win11/\*\*/logs/\*\*'
        Kind = 'Text'
        Description = 'interactive evidence upload includes the actual hidden sandbox log tree'
    }
)
foreach ($paletteActionHarness in @($newTabHarness, $undoHarness, $resizeHarness)) {
    $tokens = $null
    $errors = $null
    $paletteActionAst = [System.Management.Automation.Language.Parser]::ParseFile(
        $paletteActionHarness,
        [ref] $tokens,
        [ref] $errors
    )
    if ($errors.Count -ne 0) {
        throw "Palette action harness does not parse: $paletteActionHarness ($($errors[0].Message))"
    }
    $paletteActionFunctions = @($paletteActionAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq 'Invoke-CommandPaletteAction'
    }, $true))
    if ($paletteActionFunctions.Count -ne 1) {
        throw "Palette action harness must define exactly one Invoke-CommandPaletteAction helper: $paletteActionHarness"
    }
    $paletteActionBody = $paletteActionFunctions[0].Body
    $paletteSubmitCalls = @($paletteActionBody.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Invoke-InteractiveWin11Message' -and
            $node.Extent.Text -match '-Hwnd\s+\$edit\.Hwnd' -and
            $node.Extent.Text -match '-Message\s+(?:\$wmChar|0x0102)' -and
            $node.Extent.Text -match '-WParam\s+\(\[UIntPtr\]\(\[uint64\](?:\$vkReturn|0x0D)\)\)' -and
            $node.Extent.Text -match '-Description\s+[''\"]palette WM_CHAR Enter[''\"]'
    }, $true))
    if ($paletteSubmitCalls.Count -ne 1) {
        throw "Palette action helper must submit exactly once through WM_CHAR Enter on its edit HWND: $paletteActionHarness"
    }
    if ($paletteActionBody.Extent.Text -match '(?i)paletteConfirmCommandId|\b2003\b') {
        throw "Palette action helper cannot reference the hidden accept-button command ID: $paletteActionHarness"
    }
}
Invoke-ContractTable -Contracts @(
    @{
        File = (Join-Path $repoRoot 'src\renderer\Thread.zig')
        Pattern = '(?s)\.blink => if \(t\.cursor_c\.state\(\) == \.dead\) \{\s*t\.cursor_h\.run\('
        Kind = 'Workflow'
        Description = 'cursor blink completion is rearmed only after libxev releases it'
    }
    @{
        File = (Join-Path $repoRoot 'src\renderer\Thread.zig')
        Pattern = '(?i)cursor_c_cancel|cursor_h\.(?:cancel|reset)\s*\('
        Kind = 'WorkflowAbsent'
        Description = 'cursor blink never cancels or resets an IOCP-owned completion'
    }
    @{
        File = $accessibilityChecker
        Pattern = '\[DateTimeOffset\]::TryParse\('
        Kind = 'Workflow'
        Description = 'accessibility evidence timestamp is semantically validated'
    }
    @{
        File = $accessibilityChecker
        Pattern = '(?m)^#requires -Version 7\.1\s*$'
        Kind = 'Workflow'
        Description = 'accessibility evidence requires PowerShell 7.1 or newer'
    }
    @{
        File = $testWorkflow
        Pattern = 'ref: \$\{\{ github\.event_name == ''pull_request'' && github\.event\.pull_request\.head\.sha \|\| github\.sha \}\}'
        Kind = 'Workflow'
        Description = 'Test workflow checkouts use the immutable PR head SHA for pull requests'
    }
    @{
        File = $testWorkflow
        Pattern = '(?ms)^permissions:\s+contents: read\s+concurrency:'
        Kind = 'Workflow'
        Description = 'Test workflow grants its GitHub token read-only repository contents access'
    }
    @{
        File = $testWorkflow
        Pattern = '(?ms)- name: Setup Node\.js\s+uses: actions/setup-node@949feb2413d6458794dcd2491c4babbbce0c15c1.*?node-version: 22.*?- name: Deterministic site asset check.*?node scripts/build-site-assets\.mjs --check.*?if \(\$LASTEXITCODE -ne 0\).*?- name: Site unit tests.*?node --test "site/tests/\*\*/\*\.test\.mjs".*?if \(\$LASTEXITCODE -ne 0\)'
        Kind = 'Workflow'
        Description = 'site checks use a pinned supported Node version and retain fail-closed command guards'
    }
    @{
        File = (Join-Path $repoRoot '.github\workflows\windows-arm64.yml')
        Pattern = 'ref: \$\{\{ github\.event_name == ''pull_request'' && github\.event\.pull_request\.head\.sha \|\| github\.sha \}\}'
        Kind = 'Workflow'
        Description = 'ARM64 workflow checkout uses the immutable PR head SHA for pull requests'
    }
    @{
        File = (Join-Path $repoRoot '.github\workflows\windows-arm64.yml')
        Pattern = '(?ms)Run ARM64 CLI smoke.*?Build Config.*?custom shaders: enabled.*?Run packaged ARM64 CLI smoke.*?Build Config.*?custom shaders: enabled'
        Kind = 'Workflow'
        Description = 'native and packaged ARM64 CLI smokes retain version output and shader capability coverage'
    }
)
$objectRoot = ConvertFrom-Json -InputObject '{"value":1}' -NoEnumerate
$arrayRoot = ConvertFrom-Json -InputObject '[{"value":1}]' -NoEnumerate
if ($objectRoot.GetType() -ne [System.Management.Automation.PSCustomObject] -or
    $arrayRoot.GetType() -eq [System.Management.Automation.PSCustomObject]) {
    throw 'PowerShell JSON root-kind preservation does not satisfy the evidence contract.'
}

# Design v7 §2.1 checks 1 and 2 (interactive offload; Opus on #740): the frozen set, the visible composite, the release
# readers and the workflows that run them: (1) each file's canonical-text SHA-256 (Get-CanonicalTextSha256, so CRLF and
# LF checkouts agree) is pinned here, and changing one is a deliberate re-pin reviewed against the design (release.yml's
# value is also Contracts.80's $releaseWorkflowSha256); (2) no frozen entry point names NOCTTY_GUI_LAUNCH_POLICY or a
# NOCTTY_GUI_HIDDEN_ variable, so none sets the hidden-desktop route's variables or passes a switch named for them.
# Since the maintainer's decision of 2026-11-22 no release or check requires an interactive run: the release readers
# are pinned in the form that reads no interactive evidence (ReleasePromotionContracts.ps1 refuses one that names it),
# and the composite stays dispatchable but optional.
# Of test.yml, §2.1 freezes only the `windows-interactive` job and the `run_interactive_win11` dispatch input it reads
# (`path#region` keys, Get-FrozenSetRegion), so an edit elsewhere in test.yml, a Dependabot pin bump or a scheduled
# job change, needs no re-pin (Opus on #740: the whole-file pin failed every such edit), and neither does another
# manual input beside it (Sol on #740: the pin covered the whole `workflow_dispatch` block).
$frozenSetSha256 = [ordered]@{
    '.github/workflows/test.yml#windows-interactive' = '58e386fb04f90d48ea19665efda93d22812e977c8c78903555bafb67fe705c37'
    '.github/workflows/test.yml#run_interactive_win11' = '8110a2478d5a88e5efbb6abeb16b4da1a44255ff7489b1f18c2e99ef8820750f'
    '.github/workflows/release.yml' = '7a8baca1e8f6056678afe2f855fb1aa461251ebf24cd36f69f37af4d6937fe98'
    'test/windows/interactive-win11-job.ps1' = '8cf5b41cba40803748b193c09a9e19d42b47e5ece2e0262cd2c9f497a2cb0253'
    'test/windows/interactive-win11-validate.ps1' = 'cf24651acd8cf091201fc2f81ad1286f389543502c76124c8d2d08d97d0d4d66'
    'test/windows/flagship/Invoke-InteractiveWin11.ps1' = '189560bc3bc0f67fd26937fd31084176dafe60352703505e26eea5f39459e7ff'
    'test/windows/flagship/scenarios/interactive-win11.json' = '7c0ffbf3a98781a96d2ff0b4e158f0d0aaebd5bb58adfa8fec9418a8766a214a'
    'scripts/release-evidence.ps1' = 'c45bdc54b959084374a47c322307274858c6708adeeabcfdf26ffb362aa1b9e6'
    'scripts/release-manifest.ps1' = 'c28c3af0a2880652ceacccad439e2a989717e6c2ee54327395bf8e231b01e3a7'
    'scripts/release-write-manifest.ps1' = '2871cce6d6a06bcae5f547726738822847a2247abd200225efe8a2c121e91e78'
    'scripts/release-promote.ps1' = 'b3c794cfde7622e6ea2f3461e74b2b17eebe332d881ac3595fb9edb1f8ffde44'
    'scripts/check-accessibility-evidence.ps1' = '22433132e0cd0052f7ad31ba01079a8ad32dc918aa46d122041109d8f10d32e2'
}
# The frozen part of a file: the whole text, or for test.yml one job (Get-YamlJobText) or the one dispatch input the
# job reads: its line under `workflow_dispatch:` `inputs:` and the lines indented below it, never the other inputs.
function Get-FrozenSetRegion([string] $Text, [string] $Region) {
    if (-not $Region) { return $Text }
    if ($Region -ceq 'run_interactive_win11') {
        # Blank lines between the inputs are part of the block (CodeRabbit on #740).
        $dispatch = [regex]::Match($Text, '(?m)^  workflow_dispatch:[^\r\n]*\r?\n(?:(?:    [^\r\n]*|[ \t]*)\r?\n)*', 'None', [TimeSpan]::FromSeconds(5))
        if (-not $dispatch.Success) { return $null }
        $inputs = @([regex]::Matches($dispatch.Value, '(?m)^      run_interactive_win11:[^\r\n]*\r?\n(?:        [^\r\n]*\r?\n)*', 'None', [TimeSpan]::FromSeconds(5)))
        return $(if ($inputs.Count -eq 1) { $inputs[0].Value } else { $null })
    }
    try { $job = Get-YamlJobText -Content $Text -Name $Region -Source "frozen set region $Region" } catch { return $null }
    # The job ends at the next job key or at the end of the file: Get-YamlJobText also takes a top-level key after it
    # and the blank and comment lines before the next job (Opus on #740: a job appended after `windows-interactive`
    # with a leading comment failed the pin). A comment indented inside the job stays the job's.
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($line in [regex]::Split($job, '(?<=\n)')) { if ($line.Length -gt 0) { $lines.Add($line) } }
    for ($at = 1; $at -lt $lines.Count; $at++) {
        if ($lines[$at] -cmatch '\A[^\s#]') { $lines.RemoveRange($at, $lines.Count - $at); break }
    }
    while ($lines.Count -gt 1 -and $lines[$lines.Count - 1] -cmatch '\A(?: {0,2}#[^\r\n]*)?\s*\z') { $lines.RemoveAt($lines.Count - 1) }
    return ($lines -join '')
}
function Get-FrozenSetProblems([System.Collections.IDictionary] $Texts) {
    $found = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $frozenSetSha256.Keys) {
        $path, $region = $key -split '#', 2
        $text = $Texts[$path]
        if ($null -eq $text) { $found.Add("frozen set: $path is missing."); continue }
        $subject = Get-FrozenSetRegion $text $region
        if ($null -eq $subject) { $found.Add("frozen set: $key is missing."); continue }
        $actual = Get-CanonicalTextSha256 -Text $subject
        if (-not [string]::Equals($actual, $frozenSetSha256[$key], [StringComparison]::Ordinal)) {
            $found.Add("frozen set: $key changed (canonical SHA-256 $actual); re-pin it only with a design change that unfreezes it.")
        }
    }
    foreach ($path in @($frozenSetSha256.Keys | ForEach-Object { ($_ -split '#', 2)[0] } | Select-Object -Unique)) {
        $text = $Texts[$path]
        if ($null -eq $text) { continue }
        foreach ($name in @('NOCTTY_GUI_LAUNCH_POLICY', 'NOCTTY_GUI_HIDDEN_')) {
            if ($text.IndexOf($name, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $found.Add("frozen set: $path names $name.") }
        }
    }
    return , $found.ToArray()
}
$frozenSetTexts = [ordered]@{}
foreach ($path in @($frozenSetSha256.Keys | ForEach-Object { ($_ -split '#', 2)[0] } | Select-Object -Unique)) {
    $full = Join-Path $repoRoot $path.Replace('/', '\')
    $frozenSetTexts[$path] = $(if ([IO.File]::Exists($full)) { [IO.File]::ReadAllText($full) } else { $null })
}
$frozenSetProblems = Get-FrozenSetProblems $frozenSetTexts
if ($frozenSetProblems.Count -ne 0) { throw ($frozenSetProblems -join ' ') }
# Controls: a CRLF checkout passes; one changed byte fails (1); an injected variable or switch fails (2) by name.
$frozenSetCrlf = [ordered]@{}
foreach ($path in $frozenSetTexts.Keys) { $frozenSetCrlf[$path] = $frozenSetTexts[$path].Replace("`r`n", "`n").Replace("`n", "`r`n") }
if ((Get-FrozenSetProblems $frozenSetCrlf).Count -ne 0) { throw 'The frozen-set pin refused a CRLF checkout of the same files.' }
foreach ($control in @(
        @{ Name = 'one changed byte'; Path = 'scripts/release-promote.ps1'; Change = { param($t) $t.Substring(0, 40) + [char]([int]$t[40] -bxor 1) + $t.Substring(41) }; Expect = 'scripts/release-promote.ps1 changed' }
        @{ Name = 'the launch-policy variable set'; Path = 'test/windows/interactive-win11-job.ps1'; Change = { param($t) "`$env:NOCTTY_GUI_LAUNCH_POLICY = 'x'`n" + $t }; Expect = 'interactive-win11-job.ps1 names NOCTTY_GUI_LAUNCH_POLICY' }
        @{ Name = 'an edit inside the frozen windows-interactive job'; Path = '.github/workflows/test.yml'; Change = { param($t) $t.Replace("    runs-on: [self-hosted, Windows, X64, noctty-interactive]`n    timeout-minutes: 60", "    runs-on: [self-hosted, Windows, X64, noctty-interactive]`n    timeout-minutes: 61").Replace("    runs-on: [self-hosted, Windows, X64, noctty-interactive]`r`n    timeout-minutes: 60", "    runs-on: [self-hosted, Windows, X64, noctty-interactive]`r`n    timeout-minutes: 61") }; Expect = 'test.yml#windows-interactive changed' }
        @{ Name = 'the dispatch input it reads defaulted on'; Path = '.github/workflows/test.yml'; Change = { param($t) [regex]::Replace($t, '(?m)^(        default: )false(\r?)$', '${1}true$2', 'None', [TimeSpan]::FromSeconds(5)) }; Expect = 'test.yml#run_interactive_win11 changed' }
        @{ Name = 'the dispatch input it reads renamed'; Path = '.github/workflows/test.yml'; Change = { param($t) $t.Replace('      run_interactive_win11:', '      run_interactive_win12:') }; Expect = 'test.yml#run_interactive_win11 is missing' }
        @{ Name = 'a hosted variable in the Test workflow'; Path = '.github/workflows/test.yml'; Change = { param($t) $t.Replace("`njobs:", "`nenv:`n  noctty_gui_hidden_desktop: x`njobs:") }; Expect = 'test.yml names NOCTTY_GUI_HIDDEN_' }
    )) {
    $frozenSetMutated = [ordered]@{}
    foreach ($path in $frozenSetTexts.Keys) { $frozenSetMutated[$path] = $frozenSetTexts[$path] }
    $frozenSetMutated[$control.Path] = & $control.Change $frozenSetTexts[$control.Path]
    $frozenSetControlProblems = Get-FrozenSetProblems $frozenSetMutated
    if ([string]::Equals($frozenSetMutated[$control.Path], $frozenSetTexts[$control.Path], [StringComparison]::Ordinal) -or
        @($frozenSetControlProblems | Where-Object { $_.Contains($control.Expect) }).Count -eq 0) {
        throw "The frozen-set pin accepted $($control.Name)."
    }
}
# The positive half (Opus on #740): an edit to a job §2.1 does not freeze (the bench job's timeout) passes.
$frozenSetOther = [ordered]@{}
foreach ($path in $frozenSetTexts.Keys) { $frozenSetOther[$path] = $frozenSetTexts[$path] }
$frozenBench = Get-YamlJobText -Content $frozenSetTexts['.github/workflows/test.yml'] -Name 'bench' -Source 'test.yml'
$frozenBenchEdited = [regex]::Replace($frozenBench, '(?m)^(    timeout-minutes: )(\d+)', { param($m) $m.Groups[1].Value + ([int]$m.Groups[2].Value + 34) }, 'None', [TimeSpan]::FromSeconds(5))
if ([string]::Equals($frozenBench, $frozenBenchEdited, [StringComparison]::Ordinal)) { throw 'The frozen-set positive control changed nothing in the bench job.' }
$frozenSetOther['.github/workflows/test.yml'] = $frozenSetTexts['.github/workflows/test.yml'].Replace($frozenBench, $frozenBenchEdited)
$frozenOtherProblems = Get-FrozenSetProblems $frozenSetOther
if ($frozenOtherProblems.Count -ne 0) { throw "The frozen-set pin refused an edit to a job it does not freeze: $($frozenOtherProblems -join ' ')" }
# A job appended after the frozen one, with a leading comment, or after a blank line, passes (Opus on #740).
foreach ($frozenLater in @(
        @('', '  # A later job, introduced by a comment.', '  later-job:', '    runs-on: ubuntu-latest', '    steps:', '      - run: echo later'),
        @('', '', '  later-job:', '    runs-on: ubuntu-latest', '    steps:', '      - run: echo later'),
        @('', '# A top-level comment.', 'env:', '  LATER: 1'))) {
    $frozenSetLater = [ordered]@{}
    foreach ($path in $frozenSetTexts.Keys) { $frozenSetLater[$path] = $frozenSetTexts[$path] }
    $frozenLaterYml = $frozenSetTexts['.github/workflows/test.yml']
    $frozenLaterNl = $(if ($frozenLaterYml.Contains("`r`n")) { "`r`n" } else { "`n" })
    $frozenSetLater['.github/workflows/test.yml'] = $frozenLaterYml.TrimEnd("`r", "`n") + $frozenLaterNl + ($frozenLater -join $frozenLaterNl) + $frozenLaterNl
    $frozenLaterProblems = Get-FrozenSetProblems $frozenSetLater
    if ($frozenLaterProblems.Count -ne 0) { throw "The frozen-set pin refused a job or key appended after the frozen job: $($frozenLaterProblems -join ' ')" }
}
# The last line of the frozen job itself is still the job's: changing it fails.
$frozenSetLast = [ordered]@{}
foreach ($path in $frozenSetTexts.Keys) { $frozenSetLast[$path] = $frozenSetTexts[$path] }
$frozenLastJob = Get-FrozenSetRegion $frozenSetTexts['.github/workflows/test.yml'] 'windows-interactive'
$frozenLastBody = $frozenLastJob.TrimEnd("`r", "`n")
$frozenSetLast['.github/workflows/test.yml'] = $frozenSetTexts['.github/workflows/test.yml'].Replace($frozenLastJob, $frozenLastBody + 'x' + $frozenLastJob.Substring($frozenLastBody.Length))
$frozenLastProblems = Get-FrozenSetProblems $frozenSetLast
if (@($frozenLastProblems | Where-Object { $_.Contains('test.yml#windows-interactive changed') }).Count -eq 0) { throw 'The frozen-set pin accepted a change to the frozen job''s last line.' }
# And another manual input, before or after the one the job reads, passes (Sol on #740).
$frozenTestYml = $frozenSetTexts['.github/workflows/test.yml']
$frozenInputNl = $(if ($frozenTestYml.Contains("`r`n")) { "`r`n" } else { "`n" })
$frozenExtraInput = (@('      run_unrelated_check:', '        description: An unrelated manual input', '        required: false', '        default: false', '        type: boolean') -join $frozenInputNl) + $frozenInputNl
foreach ($frozenPlace in @('before', 'after', 'a blank line before')) {
    $frozenSetInput = [ordered]@{}
    foreach ($path in $frozenSetTexts.Keys) { $frozenSetInput[$path] = $frozenSetTexts[$path] }
    $frozenInputs = [regex]::Match($frozenTestYml, '(?m)^    inputs:\r?\n', 'None', [TimeSpan]::FromSeconds(5))
    $frozenAfterInput = [regex]::Match($frozenTestYml, '(?m)^      run_interactive_win11:[^\r\n]*\r?\n(?:        [^\r\n]*\r?\n)*', 'None', [TimeSpan]::FromSeconds(5))
    if (-not $frozenInputs.Success -or -not $frozenAfterInput.Success) { throw 'The frozen-set input control found no dispatch input to place beside.' }
    $frozenAt = $(if ($frozenPlace -ceq 'after') { $frozenAfterInput.Index + $frozenAfterInput.Length } else { $frozenInputs.Index + $frozenInputs.Length })
    $frozenInsert = $(if ($frozenPlace -ceq 'a blank line before') { $frozenExtraInput + $frozenInputNl } else { $frozenExtraInput })
    $frozenSetInput['.github/workflows/test.yml'] = $frozenTestYml.Insert($frozenAt, $frozenInsert)
    $frozenInputProblems = Get-FrozenSetProblems $frozenSetInput
    if ($frozenInputProblems.Count -ne 0) { throw "The frozen-set pin refused an unrelated manual input placed $frozenPlace the one it freezes: $($frozenInputProblems -join ' ')" }
}
