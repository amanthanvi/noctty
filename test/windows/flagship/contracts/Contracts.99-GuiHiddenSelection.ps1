# The hidden-desktop GUI suite's selection and boundaries (interactive offload PR 1; design v7 §4.3, §4.5). Pinned
# here, each rule with a control that must be refused (and, where a rule could over-reach, one that must pass):
#   (a) .github/workflows/gui-hidden.yml's shape: its triggers, no workflow-level `paths:` (PKG-65), contents: read,
#       test.yml's concurrency, the three jobs and their conditions, the helper self-test before the suite step, the
#       gate's verdict step and its arguments, the upload allowlist and its 90-day retention, and action pins
#       identical to test.yml's;
#   (b) no hosted script or helper declares or bypasses a real-input or foreground operation. Those live in
#       scripts/interactive-win11-realinput.ps1, which a hosted run refuses to load (Contracts.30-HarnessLib.ps1);
#   (c) no hosted script or helper calls Show-StatefulHost;
#   (d) the plan and the flagship scenario agree.
# Which paths start the suite is test/windows/ci-scripts.ps1's.
# Nothing here starts noctty or touches a desktop.
$guiHiddenProblems = & {
    $problems = [System.Collections.Generic.List[string]]::new()

    $planPath = Join-Path $repoRoot 'test\windows\gui-hidden-plan.json'
    $scenarioPath = Join-Path $repoRoot 'test\windows\flagship\scenarios\gui-hidden.json'
    $workflowPath = Join-Path $repoRoot '.github\workflows\gui-hidden.yml'
    $testWorkflowPath = Join-Path $repoRoot '.github\workflows\test.yml'
    $plan = Get-Content -LiteralPath $planPath -Raw | ConvertFrom-Json
    $leafEntries = @($plan.leaves | ForEach-Object { [string]$_.script })

    # ---- (a) the workflow -----------------------------------------------------------------------------------------
    function Get-GuiHiddenWorkflowProblems([string] $Text, [string] $TestText) {
        $found = [System.Collections.Generic.List[string]]::new()
        $need = {
            param([string] $Pattern, [string] $What)
            if ($Text -notmatch $Pattern) { $found.Add("gui-hidden.yml: $What") }
        }
        # A step of a job by name, or $null when the job holds it other than once (a mutation can drop it).
        $findStep = {
            param([string] $JobText, [string] $Name, [string] $Job)
            if ([regex]::Matches($JobText, '(?m)^      - name:[ \t]+' + [regex]::Escape($Name) + '[ \t]*\r?$').Count -ne 1) { return $null }
            return Get-YamlStepBlock -Content $JobText -Name $Name -Source "gui-hidden.yml :: $Job"
        }
        & $need '(?m)^on:\r?\n  push:\r?\n    branches: \[main\]\r?\n  pull_request: \{\}\r?\n  schedule:\r?\n    - cron: "[0-9 *]+"\r?\n  workflow_dispatch:\r?\n    inputs:\r?\n      soak_seconds:\r?\n' 'triggers on push to main, every pull request, a schedule and dispatch with soak_seconds'
        if ($Text -match '(?m)^\s*(?:paths|paths-ignore|branches-ignore)\s*:') { $found.Add('gui-hidden.yml: no paths, paths-ignore or branches-ignore filter (PKG-65: a skipped workflow leaves a required check pending)') }
        & $need '(?m)^permissions:\r?\n  contents: read\r?\n\r?\n' 'top-level permissions are contents: read alone'
        if ([regex]::Matches($Text, '(?m)^\s*[a-z-]+: write\s*$').Count -ne 0 -or [regex]::Matches($Text, '(?m)^\s*permissions:').Count -ne 1) { $found.Add('gui-hidden.yml: no other permissions block and no write permission') }
        $concurrency = '(?m)^concurrency:\r?\n  group: (?<group>.+)\r?\n  cancel-in-progress: (?<cancel>.+)\r?\n'
        $mine = [regex]::Match($Text, $concurrency)
        $theirs = [regex]::Match($TestText, $concurrency)
        if (-not $mine.Success -or -not $theirs.Success -or $mine.Groups['group'].Value -cne $theirs.Groups['group'].Value -or $mine.Groups['cancel'].Value -cne $theirs.Groups['cancel'].Value) {
            $found.Add('gui-hidden.yml: concurrency is test.yml''s (a push to main is never cancelled)')
        }
        $jobsAt = [regex]::Match($Text, '(?m)^jobs:\s*$')
        $jobsText = $(if ($jobsAt.Success) { $Text.Substring($jobsAt.Index) } else { '' })
        $jobNames = @([regex]::Matches($jobsText, '(?m)^  ([a-z][a-z0-9-]*):\s*$') | ForEach-Object { $_.Groups[1].Value })
        if (($jobNames -join ',') -cne 'changes,suite,gui-hidden-gate') { $found.Add("gui-hidden.yml: exactly the jobs changes, suite and gui-hidden-gate (found $($jobNames -join ','))") ; return , $found.ToArray() }
        $changes = Get-YamlJobText -Content $Text -Name 'changes' -Source 'gui-hidden.yml'
        $suite = Get-YamlJobText -Content $Text -Name 'suite' -Source 'gui-hidden.yml'
        $gate = Get-YamlJobText -Content $Text -Name 'gui-hidden-gate' -Source 'gui-hidden.yml'
        $headRef = [regex]::Escape('ref: ${{ github.event_name == ''pull_request'' && github.event.pull_request.head.sha || github.sha }}')
        foreach ($job in @(@{ Name = 'changes'; Text = $changes }, @{ Name = 'suite'; Text = $suite }, @{ Name = 'gui-hidden-gate'; Text = $gate })) {
            if ($job.Text -notmatch "(?m)^          $headRef\s*$") { $found.Add("gui-hidden.yml: $($job.Name) checks out the explicit pull request head, as test.yml does") }
            if ($job.Text -notmatch '(?m)^          persist-credentials: false\s*$') { $found.Add("gui-hidden.yml: $($job.Name) checks out with persist-credentials: false") }
        }
        if ($changes -notmatch '(?m)^      gui: \$\{\{ steps\.filter\.outputs\.gui \}\}\s*$' -or $changes -notmatch '(?m)^          fetch-depth: 0\s*$') { $found.Add('gui-hidden.yml: changes outputs gui from the filter step and fetches the whole history') }
        if ($changes -match '(?m)^    (?:if|needs|continue-on-error):') { $found.Add('gui-hidden.yml: changes always runs, on its own') }
        $filter = Get-YamlStepBlock -Content $changes -Name 'Decide whether the change needs the GUI suite' -Source 'gui-hidden.yml :: changes'
        if ($filter -notmatch '(?m)^        id: filter\s*$' -or $filter -notmatch '(?m)^        run: \./scripts/ci-changed-paths\.ps1 -EventName \$env:EVENT_NAME -BaseSha \$env:BASE_SHA -HeadSha \$env:HEAD_SHA\s*$') { $found.Add('gui-hidden.yml: the filter step runs scripts/ci-changed-paths.ps1 with the event, base and head') }
        # An upload step's `path: |` block scalar, its lines one pattern each: every line after it that is blank or
        # indented past `path:`, so a path after a blank separator is read too (CodeRabbit on #740: the old pattern
        # stopped at the first blank line). A folded `path: >` (one string) or none gives no paths.
        $uploadPaths = {
            param([string] $Step)
            $found = [System.Collections.Generic.List[string]]::new()
            if ($null -eq $Step) { return , $found.ToArray() }
            $stepLines = @($Step -split '\r?\n')
            $at = @(for ($i = 0; $i -lt $stepLines.Count; $i++) { if ($stepLines[$i] -match '\A          path: \|[+-]?\s*\z') { $i } })
            if ($at.Count -eq 1) {
                for ($i = $at[0] + 1; $i -lt $stepLines.Count; $i++) {
                    $line = $stepLines[$i]
                    if ($line.Trim().Length -eq 0) { continue }
                    if (-not $line.StartsWith('           ', [StringComparison]::Ordinal)) { break }
                    $found.Add($line.Trim())
                }
            }
            return , $found.ToArray()
        }
        # The upload lists exactly these three patterns, one per line: the upload action reads one pattern a line, so a
        # line that holds all three joined by '|' matches nothing (CodeRabbit on #740: a '|' join accepted that line).
        $expectedUpload = @('${{ runner.temp }}/gui-hidden/result.json', '${{ runner.temp }}/gui-hidden/result.json.sha256', '${{ runner.temp }}/gui-hidden/receipts/**') -join "`n"
        if ($suite -notmatch '(?m)^    name: Windows Server 2025 Hidden-Desktop GUI\s*$' -or $suite -notmatch '(?m)^    needs: changes\s*$' -or
            [regex]::Matches($suite, '(?m)^    if:').Count -ne 1 -or $suite -notmatch "(?m)^    if: needs\.changes\.outputs\.gui == 'true'\s*$" -or
            $suite -notmatch '(?m)^    runs-on: windows-2025\s*$' -or $suite -match '(?m)^    continue-on-error:') {
            $found.Add('gui-hidden.yml: suite is "Windows Server 2025 Hidden-Desktop GUI" on windows-2025, needs changes, and runs on the gui flag alone')
        }
        # The helper self-test (design v7 §3 row 0, §11; Sol and Opus on #740) runs in the suite job, before the suite
        # step, on every run of the job.
        $selfTest = & $findStep $suite 'Interactive harness helper self-test' 'suite'
        $selfTestAt = $suite.IndexOf('      - name: Interactive harness helper self-test', [StringComparison]::Ordinal)
        $runnerAt = $suite.IndexOf('      - name: Hidden-desktop GUI suite', [StringComparison]::Ordinal)
        if ($null -eq $selfTest -or $selfTest -notmatch '(?m)^        shell: pwsh\s*$' -or $selfTest -notmatch '(?m)^        id: selftest\s*$' -or
            $selfTest -notmatch '(?m)^        run: pwsh -NoProfile -NonInteractive -File test/windows/interactive-win11\.ps1\s*$' -or
            $selfTest -match '(?m)^        (?:if|continue-on-error):' -or $selfTestAt -lt 0 -or $runnerAt -lt 0 -or $selfTestAt -gt $runnerAt) {
            $found.Add('gui-hidden.yml: the suite job runs test/windows/interactive-win11.ps1 (the helper self-test) unconditionally, before the suite step')
        }
        # A failed self-test still leaves a record: the next step publishes an error result for it, between the suite
        # step and the upload (the lead on #740: the first hosted failure uploaded nothing).
        $publish = & $findStep $suite 'Publish an error result when the job failed without one' 'suite'
        $publishAt = $suite.IndexOf('      - name: Publish an error result when the job failed without one', [StringComparison]::Ordinal)
        $uploadAt = $suite.IndexOf('      - name: Upload the suite''s result and receipts', [StringComparison]::Ordinal)
        if ($null -eq $publish -or $publish -notmatch '(?m)^        if: failure\(\)\s*$' -or $publish -notmatch '(?m)^        shell: pwsh\s*$' -or
            $publish -notmatch '(?m)^          SELFTEST_OUTCOME: \$\{\{ steps\.selftest\.outcome \}\}\s*$' -or
            $publish -notmatch '(?m)^        run: pwsh -NoProfile -File test/windows/gui-hidden-publish-error\.ps1 -Kind \$\(if \(\$env:SELFTEST_OUTCOME -ceq ''failure''\) \{ ''helper-self-test'' \} else \{ ''suite-no-result'' \}\) -Out \(Join-Path \$env:RUNNER_TEMP ''gui-hidden''\)\s*$' -or
            $publish -match '(?m)^        continue-on-error:' -or $publishAt -lt $runnerAt -or $uploadAt -lt $publishAt) {
            $found.Add('gui-hidden.yml: after the suite step and before the upload, a job that failed without a complete result publishes one through test/windows/gui-hidden-publish-error.ps1, apart from the runner')
        }
        $run = Get-YamlStepBlock -Content $suite -Name 'Hidden-desktop GUI suite' -Source 'gui-hidden.yml :: suite'
        if ($run -notmatch '(?m)^        run: pwsh -NoProfile -File test/windows/gui-hidden-runner\.ps1 -MeasureRepo \$env:GITHUB_WORKSPACE -Work \(Join-Path \$env:RUNNER_TEMP ''gui-hidden-work''\) -Out \(Join-Path \$env:RUNNER_TEMP ''gui-hidden''\) -Build\s*$' -or
            $run -match '(?m)^        (?:if|continue-on-error):') { $found.Add('gui-hidden.yml: the suite step runs the runner with -Build into RUNNER_TEMP\gui-hidden, unconditionally') }
        $symboliser = & $findStep $suite 'Build the thread-role symboliser' 'suite'
        $compare = & $findStep $suite 'Composite thread-role pairs and controls' 'suite'
        $symboliserAt = $suite.IndexOf('      - name: Build the thread-role symboliser', [StringComparison]::Ordinal)
        $compareAt = $suite.IndexOf('      - name: Composite thread-role pairs and controls', [StringComparison]::Ordinal)
        if ($symboliserAt -le $runnerAt -or $compareAt -le $symboliserAt -or $compareAt -ge $publishAt -or
            $symboliser -notmatch '(?m)^        run: \./scripts/dev-windows\.cmd zig build -Demit-exe=false -Demit-test-exe=true --summary all\s*$' -or
            $symboliser -match '(?m)^        (?:if|continue-on-error):' -or $compare -match '(?m)^        (?:if|continue-on-error):' -or
            $compare -notmatch '(?m)^          \$env:NOCTTY_THREAD_ROLE_IMAGES = Split-Path -Parent \$measure\.Exe\s*$' -or
            -not $compare.Contains('$env:NOCTTY_THREAD_ROLE_SOURCE_ROOT = $measure.Source + ''\''') -or
            $compare -notmatch 'python -I ci/role_compare3\.py --runs ci/role-runs\.tsv --run composite --compiler 0\.17 \$manifest ci/lock-inventory-threads\.tsv \$symbolised --table-scope 1b 2>&1\)' -or
            $compare -notmatch "(?m)^            NoKey = 'gui-hidden-role-no-key'\s*$" -or
            $compare -notmatch "(?m)^            NoLaunch = 'gui-hidden-role-no-launch'\s*$" -or
            $compare -notmatch '-Leaves role-pairs -RoleControl \$case') {
            $found.Add('gui-hidden.yml: the suite builds its symboliser, uses the measurement images and gates the composite comparison and both controls')
        }
        $scope = & $findStep $suite 'Record result scope' 'suite'
        $scopeAt = $suite.IndexOf('      - name: Record result scope', [StringComparison]::Ordinal)
        if ($scopeAt -le $publishAt -or $scopeAt -ge $uploadAt -or
            $scope -notmatch '(?m)^        if: always\(\)\s*$' -or
            $scope -notmatch 'hidden-desktop runner result only\. See the Actions job for the thread-role comparison and controls\.' -or
            $scope -notmatch 'Set-Content -LiteralPath \(Join-Path \$receipts ''scope\.txt''\)') {
            $found.Add('gui-hidden.yml: the uploaded suite receipts state the scope of the runner result')
        }
        $upload = Get-YamlStepBlock -Content $suite -Name 'Upload the suite''s result and receipts' -Source 'gui-hidden.yml :: suite'
        $paths = & $uploadPaths $upload
        if (($paths -join "`n") -cne $expectedUpload) { $found.Add('gui-hidden.yml: the upload holds exactly the result, its hash and the receipts (design §4.5 allowlist), no log directory') }
        if ($upload -notmatch '(?m)^        if: always\(\)\s*$' -or $upload -notmatch '(?m)^          name: gui-hidden-\$\{\{ github\.run_id \}\}-\$\{\{ github\.run_attempt \}\}\s*$' -or
            $upload -notmatch '(?m)^          if-no-files-found: warn\s*$') { $found.Add('gui-hidden.yml: the upload runs always, is named per run and attempt, and warns on no files') }
        if ([regex]::Matches($upload, '(?m)^          retention-days: 90\s*$').Count -ne 1 -or [regex]::Matches($Text, 'retention-days:').Count -ne 1) { $found.Add('gui-hidden.yml: the one upload is kept 90 days (PLAN §8.1)') }
        # The gate's verdict is its named step, and that step runs whenever the job does (CodeRabbit on #740: a verdict
        # step limited to manual runs let a pull request's gate pass on checkout alone).
        $verdict = & $findStep $gate 'Every needed job succeeded and every skipped job was not needed' 'gui-hidden-gate'
        if ($gate -notmatch '(?m)^    name: gui-hidden-gate\s*$' -or $gate -notmatch '(?m)^    needs: \[changes, suite\]\s*$' -or
            $gate -notmatch '(?m)^    if: \$\{\{ always\(\) \}\}\s*$' -or $gate -match '(?m)^    continue-on-error:' -or $null -eq $verdict -or
            $verdict -notmatch '(?m)^        run: \./scripts/ci-gate\.ps1 -NeedsJson \$env:NEEDS_JSON -Expect changes:always,suite:gui\s*$' -or
            $verdict -notmatch '(?m)^          NEEDS_JSON: \$\{\{ toJSON\(needs\) \}\}\s*$' -or
            $verdict -match '(?m)^        (?:if|continue-on-error):') {
            $found.Add('gui-hidden.yml: gui-hidden-gate needs both jobs and runs under always(), and its verdict step runs scripts/ci-gate.ps1 -Expect changes:always,suite:gui with no step-level if or continue-on-error')
        }
        foreach ($use in [regex]::Matches($Text, '(?m)^\s*(?:-\s+)?uses:\s+(?<action>[^\s@]+)@(?<ref>[^\s#]+)')) {
            $pin = "uses: $($use.Groups['action'].Value)@$($use.Groups['ref'].Value)"
            if ($use.Groups['ref'].Value -cnotmatch '^[0-9a-f]{40}$' -or -not $TestText.Contains($pin)) { $found.Add("gui-hidden.yml: $pin is pinned to the same full commit SHA test.yml uses") }
        }
        return , $found.ToArray()
    }
    $workflowText = [IO.File]::ReadAllText($workflowPath)
    $testText = [IO.File]::ReadAllText($testWorkflowPath)
    foreach ($problem in (Get-GuiHiddenWorkflowProblems $workflowText $testText)) { $problems.Add($problem) }
    $workflowControls = @(
        @{ Name = 'a workflow-level paths filter'; Old = "  pull_request: {}`n"; New = "  pull_request:`n    paths: ['src/**']`n" }
        @{ Name = 'a log directory in the upload'; Old = "            `${{ runner.temp }}/gui-hidden/receipts/**`n"; New = "            `${{ runner.temp }}/gui-hidden/receipts/**`n            `${{ runner.temp }}/gui-hidden-work/**/logs/**`n" }
        @{ Name = 'the retention dropped'; Old = "          retention-days: 90`n"; New = '' }
        @{ Name = 'a shorter retention'; Old = 'retention-days: 90'; New = 'retention-days: 14' }
        @{ Name = 'the suite gated on more than its flag'; Old = "    if: needs.changes.outputs.gui == 'true'"; New = "    if: needs.changes.outputs.gui == 'true' && github.event_name != 'schedule'" }
        @{ Name = 'the gate under !cancelled()'; Old = '    if: ${{ always() }}'; New = '    if: ${{ !cancelled() }}' }
        @{ Name = 'the gate without the suite flag'; Old = '-Expect changes:always,suite:gui'; New = '-Expect changes:always' }
        @{ Name = 'a write permission'; Old = "permissions:`n  contents: read`n"; New = "permissions:`n  contents: read`n  actions: write`n" }
        @{ Name = 'a cancelled push to main'; Old = "  cancel-in-progress: true`n"; New = '  cancel-in-progress: ${{ github.ref_name != ''main'' }}' + "`n" }
        @{ Name = 'an unpinned action'; Old = 'actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9'; New = 'actions/upload-artifact@v7' }
        @{ Name = 'an extra upload path after a blank line'; Old = "            `${{ runner.temp }}/gui-hidden/receipts/**`n"; New = "            `${{ runner.temp }}/gui-hidden/receipts/**`n`n            `${{ runner.temp }}/gui-hidden-work/**`n" }
        @{ Name = 'the verdict step limited to manual runs'; Old = "      - name: Every needed job succeeded and every skipped job was not needed`n"; New = "      - name: Every needed job succeeded and every skipped job was not needed`n        if: github.event_name == 'workflow_dispatch'`n" }
        @{ Name = 'the verdict step allowed to fail'; Old = "      - name: Every needed job succeeded and every skipped job was not needed`n"; New = "      - name: Every needed job succeeded and every skipped job was not needed`n        continue-on-error: true`n" }
        @{ Name = 'the helper self-test dropped'; Old = "      - name: Interactive harness helper self-test`n        id: selftest`n        shell: pwsh`n        run: pwsh -NoProfile -NonInteractive -File test/windows/interactive-win11.ps1`n"; New = '' }
        @{ Name = 'the helper self-test limited to pushes'; Old = "      - name: Interactive harness helper self-test`n"; New = "      - name: Interactive harness helper self-test`n        if: github.event_name == 'push'`n" }
        @{ Name = 'the helper self-test allowed to fail'; Old = "      - name: Interactive harness helper self-test`n"; New = "      - name: Interactive harness helper self-test`n        continue-on-error: true`n" }
        @{ Name = 'the self-test without the id the error step reads'; Old = "        id: selftest`n"; New = '' }
        @{ Name = 'the role comparison outside the gate'; Old = "      - name: Composite thread-role pairs and controls`n"; New = "      - name: Composite thread-role pairs and controls`n        continue-on-error: true`n" }
        @{ Name = 'the role comparison against non-measurement images'; Old = '$env:NOCTTY_THREAD_ROLE_IMAGES = Split-Path -Parent $measure.Exe'; New = '$env:NOCTTY_THREAD_ROLE_IMAGES = Split-Path -Parent $symboliser' }
        @{ Name = 'the role comparison with a source prefix ending before the separator'; Old = '$env:NOCTTY_THREAD_ROLE_SOURCE_ROOT = $measure.Source + ''\'''; New = '$env:NOCTTY_THREAD_ROLE_SOURCE_ROOT = $measure.Source' }
        @{ Name = 'the role comparison without its no-key control'; Old = "            NoKey = 'gui-hidden-role-no-key'`n"; New = '' }
        @{ Name = 'the role comparison without its no-launch control'; Old = "            NoLaunch = 'gui-hidden-role-no-launch'`n"; New = '' }
        @{ Name = 'the runner scope statement left out of the receipts'; Old = "      - name: Record result scope`n"; New = "      - name: Do not record result scope`n" }
        @{ Name = 'no error result for a job that failed without one'; Old = "      - name: Publish an error result when the job failed without one`n"; New = "      - name: Publish nothing`n" }
        @{ Name = 'the error result published on every run'; Old = "      - name: Publish an error result when the job failed without one`n        if: failure()`n"; New = "      - name: Publish an error result when the job failed without one`n        if: always()`n" }
        @{ Name = 'the error result published only for a failed self-test (a suite that died without a result left none)'; Old = "      - name: Publish an error result when the job failed without one`n        if: failure()`n"; New = "      - name: Publish an error result when the job failed without one`n        if: failure() && steps.selftest.outcome == 'failure'`n" }
        @{ Name = 'the error result published from cmd, which does not run its Join-Path'; Old = "      - name: Publish an error result when the job failed without one`n        if: failure()`n        shell: pwsh`n"; New = "      - name: Publish an error result when the job failed without one`n        if: failure()`n        shell: cmd`n" }
        @{ Name = 'the error result published through the runner, which a runner that does not parse cannot do'; Old = 'run: pwsh -NoProfile -File test/windows/gui-hidden-publish-error.ps1 -Kind '; New = 'run: pwsh -NoProfile -File test/windows/gui-hidden-runner.ps1 -PublishError ' }
        @{ Name = 'the result''s hash left out of the suite''s upload'; Old = "            `${{ runner.temp }}/gui-hidden/result.json.sha256`n            `${{ runner.temp }}/gui-hidden/receipts/**`n          # Kept 90 days"; New = "            `${{ runner.temp }}/gui-hidden/receipts/**`n          # Kept 90 days" }
        @{ Name = 'the suite''s upload paths on one line joined by |'; Old = "            `${{ runner.temp }}/gui-hidden/result.json`n            `${{ runner.temp }}/gui-hidden/result.json.sha256`n            `${{ runner.temp }}/gui-hidden/receipts/**`n          # Kept 90 days"; New = "            `${{ runner.temp }}/gui-hidden/result.json|`${{ runner.temp }}/gui-hidden/result.json.sha256|`${{ runner.temp }}/gui-hidden/receipts/**`n          # Kept 90 days" }
    )
    $lfWorkflow = $workflowText.Replace("`r`n", "`n")
    # A validator returns its problems as one array object (`return , $found.ToArray()`), so a mutation's count is
    # read from the assigned result: `@(<call>).Count` is 1 for an empty result (measured, pwsh 7.6.10; CodeRabbit on
    # #740), and a control counted that way could never report an accepted mutation.
    foreach ($control in $workflowControls) {
        if (-not $lfWorkflow.Contains($control.Old)) { $problems.Add("gui-hidden.yml workflow control '$($control.Name)' lost its anchor."); continue }
        $mutated = $lfWorkflow.Replace($control.Old, $control.New)
        $controlProblems = Get-GuiHiddenWorkflowProblems $mutated $testText
        if ($controlProblems.Count -eq 0) { $problems.Add("The gui-hidden.yml shape check accepted $($control.Name).") }
    }

    # ---- (b, c) the runner, leaves and their literal dependencies -----------------------------------------------
    $tracked = @(& git -C $repoRoot ls-files)
    if ($LASTEXITCODE -ne 0 -or -not $tracked.Count) { throw 'Cannot enumerate GUI suite dependencies.' }
    . (Join-Path $repoRoot 'test\windows\ci-script-references.ps1')
    $roots = @(Get-JobRoots -WorkflowPath '.github/workflows/gui-hidden.yml' -JobId 'suite')
    $files = @(Get-ScriptClosure -Roots $roots -Hosted)
    foreach ($required in $leafEntries + @('test/windows/gui-hidden-runner.ps1', 'test/windows/hidden-win11-local-lib.ps1', 'scripts/interactive-win11-realinput.ps1')) {
        if ($files -cnotcontains $required) { $problems.Add("The hosted script scan missed $required.") }
    }

    # Contracts.30 checks the module's loader and hosted refusal. Its public
    # methods are the only permitted receivers, whatever another class is named.
    $banned = $realInputBannedEntryPoints + $realInputBannedMethods
    function Get-GuiHiddenInputProblems([string] $Text, [switch] $CSharp) {
        if ($CSharp) {
            & $realInputBannedDeclarations $Text
            $native = & $realInputCSharpCode $Text
            if ($native -match '\b(?:class|struct)\s+InteractiveWin11RealInput\b') { 'duplicate real-input class' }
            if ($native -match ('(?<!::)\b(' + ($banned -join '|') + ')\s*\(')) { "native call $($Matches[1])" }
            return
        }
        # Scan decoded literals independently. PowerShell can escape a C#
        # quote, and comment markers in another literal do not apply here.
        $ast = [Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        $names = 'InteractiveWin11RealInput|' + ($banned -join '|')
        foreach ($literal in $ast.FindAll({ param($n)
            ($n -is [Management.Automation.Language.StringConstantExpressionAst] -or
             $n -is [Management.Automation.Language.ExpandableStringExpressionAst]) -and $n.Value -match $names
        }, $true)) {
            Get-GuiHiddenInputProblems $literal.Value -CSharp
        }
        foreach ($member in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.MemberExpressionAst] -and
                $n.Member -is [Management.Automation.Language.StringConstantExpressionAst] -and $n.Member.Value -in $banned }, $true)) {
            if (-not $member.Static -or $member.Expression -isnot [Management.Automation.Language.TypeExpressionAst] -or
                $member.Expression.TypeName.FullName -ine 'InteractiveWin11RealInput') { "unapproved call to $($member.Member.Value)" }
        }
        if (@(Get-NamedCommands -Ast $ast -Name 'Show-StatefulHost').Count) { 'Show-StatefulHost takes the foreground' }
    }
    foreach ($path in $files) {
        if ($path -ceq 'scripts/interactive-win11-realinput.ps1' -or $path -notmatch '\.(?:ps1|psm1|cs)$') { continue }
        $code = Get-Content -LiteralPath (Join-Path $repoRoot $path) -Raw
        foreach ($issue in (Get-GuiHiddenInputProblems $code -CSharp:($path -like '*.cs'))) { $problems.Add("$path violates hosted isolation: $issue.") }
    }
    foreach ($control in @(
        '[OtherNative]::SetForegroundWindow($h)'
        '[void][Unrelated]::SendInput(1, $inputs, $size)'
        '$type::ForceForeground($h, $true, $true)'
        'Show-StatefulHost $h'
        'Add-Type ''class Other { [DllImport("user32.dll", EntryPoint="SendInput")] static extern void Inject(); }'''
        'Add-Type "class Other { [DllImport(`"user32.dll`", EntryPoint=`"SendInput`")] static extern void Inject(); }"'
        'Add-Type ''class Other { string url="https://example.invalid"; void Run() { Native.SendInput(); } }'''
        'Add-Type ''class Other { string glob="logs/*"; [DllImport("user32.dll", EntryPoint="SendInput")] static extern void Inject(); string tail="*/out"; }'''
    )) {
        if (@(Get-GuiHiddenInputProblems $control).Count -eq 0) { $problems.Add("The hosted input scan missed $control.") }
    }
    if (@(Get-GuiHiddenInputProblems 'class Other { static extern bool SetForegroundWindow(IntPtr hwnd); }' -CSharp).Count -eq 0 -or
        @(Get-GuiHiddenInputProblems 'class Other { void Run() { Native.SendInput(); } }' -CSharp).Count -eq 0 -or
        @(Get-GuiHiddenInputProblems '[InteractiveWin11RealInput]::SetForegroundWindow($h) # Show-StatefulHost $h').Count -ne 0) {
        $problems.Add('The hosted input scan must reject native helpers and allow the guarded receiver and comments.')
    }

    # ---- (d) the plan and the scenario ----------------------------------------------------------------------------
    function Get-GuiHiddenPlanProblems($Plan, $Scenario) {
        $found = [System.Collections.Generic.List[string]]::new()
        if ($Plan.schemaVersion -ne 1 -or $Plan.scenario -cne 'windows.gui-hidden.suite' -or $Scenario.id -cne 'windows.gui-hidden.suite') { $found.Add('the plan is version 1 and names the scenario windows.gui-hidden.suite, which the flagship scenario is') }
        $ids = @($Plan.leaves | ForEach-Object { [string]$_.id })
        if (@($ids | Sort-Object -Unique).Count -ne $ids.Count) { $found.Add('the plan''s leaf ids are unique') }
        if ($ids -cnotcontains 'role-pairs') { $found.Add('the plan includes the role-pairs leaf') }
        $steps = @($Scenario.steps | ForEach-Object { [string]$_.id })
        if (($ids -join ',') -cne ($steps -join ',')) { $found.Add("the plan's leaf ids ($($ids -join ',')) are the flagship scenario's step ids ($($steps -join ',')), in order") }
        foreach ($leaf in @($Plan.leaves)) {
            if ($leaf.id -ceq 'role-pairs') {
                if ($leaf.script -cne 'test/windows/gui-hidden-role-pairs.ps1' -or $leaf.sandbox -cne 'role-pairs' -or
                    $leaf.roleDump -isnot [bool] -or -not $leaf.roleDump -or $leaf.expectedShells -ne 1 -or
                    @($leaf.arguments) -icontains '-NoKey') {
                    $found.Add('role-pairs runs its leaf with a Boolean roleDump opt-in, one expected shell and the key enabled')
                }
            } elseif ($leaf.PSObject.Properties.Name -ccontains 'roleDump') {
                $found.Add("leaf $($leaf.id): only role-pairs may specify roleDump")
            }
            if ([string]$leaf.script -cnotmatch '\Atest/windows/[A-Za-z0-9-]+\.ps1\z' -or -not (Test-Path -LiteralPath (Join-Path $repoRoot ([string]$leaf.script).Replace('/', '\')) -PathType Leaf)) { $found.Add("leaf $($leaf.id): its script is an existing test/windows/*.ps1") }
            if ($leaf.expectedShells -isnot [long] -and $leaf.expectedShells -isnot [int] -or $leaf.expectedShells -lt 0) { $found.Add("leaf $($leaf.id): expectedShells is a whole number") }
            if ($leaf.timeoutSeconds -isnot [long] -and $leaf.timeoutSeconds -isnot [int] -or $leaf.timeoutSeconds -le 0) { $found.Add("leaf $($leaf.id): timeoutSeconds is positive") }
            if (@($leaf.arguments | Where-Object { $_ -isnot [string] }).Count -ne 0) { $found.Add("leaf $($leaf.id): arguments are strings") }
            if ($leaf.id -ceq 'undo') {
                # GUI-HIDDEN-UNDO-DEADLINE-01 sizes the hosted leaf's own deadline.
                $arguments = @($leaf.arguments)
                $deadlineIndex = [array]::IndexOf($arguments, '-TimeoutSeconds')
                if (@($arguments -ieq '-TimeoutSeconds').Count -ne 1 -or $deadlineIndex -lt 0 -or
                    $deadlineIndex + 1 -ge $arguments.Count -or $arguments[$deadlineIndex + 1] -cne '30') {
                    $found.Add('undo explicitly sets -TimeoutSeconds 30 for the hosted run')
                }
                if ($leaf.timeoutSeconds -le 30) { $found.Add('undo outer timeoutSeconds exceeds its 30-second internal deadline') }
            }
        }
        return , $found.ToArray()
    }
    $scenario = Get-Content -LiteralPath $scenarioPath -Raw | ConvertFrom-Json
    foreach ($problem in (Get-GuiHiddenPlanProblems $plan $scenario)) { $problems.Add("gui-hidden-plan.json: $problem") }
    $planText = Get-Content -LiteralPath $planPath -Raw
    $planControls = @(
        @{ Name = 'a duplicate leaf id'; Change = { param($p) $p.leaves[1].id = $p.leaves[0].id } }
        @{ Name = 'a leaf the scenario does not list'; Change = { param($p) $p.leaves[0].id = 'not-in-the-scenario' } }
        @{ Name = 'a missing leaf script'; Change = { param($p) $p.leaves[0].script = 'test/windows/no-such-leaf.ps1' } }
        @{ Name = 'role-pairs without a dump'; Change = { param($p) ($p.leaves | Where-Object id -CEQ 'role-pairs').roleDump = $false } }
        @{ Name = 'a dump on another leaf'; Change = { param($p) $p.leaves[0] | Add-Member -NotePropertyName roleDump -NotePropertyValue $true } }
        @{ Name = 'undo falling back to its standalone deadline'; Change = { param($p) ($p.leaves | Where-Object id -CEQ 'undo').arguments = @('-ResetState') } }
        @{ Name = 'undo with a shortened internal deadline'; Change = { param($p) ($p.leaves | Where-Object id -CEQ 'undo').arguments = @('-TimeoutSeconds', '15', '-ResetState') } }
        @{ Name = 'undo with an outer deadline equal to the inner deadline'; Change = { param($p) ($p.leaves | Where-Object id -CEQ 'undo').timeoutSeconds = 30 } }
        @{ Name = 'role-pairs without an expected shell'; Change = { param($p) ($p.leaves | Where-Object id -CEQ 'role-pairs').expectedShells = 0 } }
    )
    foreach ($control in $planControls) {
        $mutated = $planText | ConvertFrom-Json
        & $control.Change $mutated
        # Assigned, never wrapped in @(): see the workflow controls.
        $controlProblems = Get-GuiHiddenPlanProblems $mutated $scenario
        if ($controlProblems.Count -eq 0) { $problems.Add("The plan check accepted $($control.Name).") }
    }

    return , $problems.ToArray()
}
foreach ($problem in @($guiHiddenProblems)) {
    Add-ContractFailure -Description $problem -SourceFragment $script:CurrentContractFragment
}
