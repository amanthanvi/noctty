# The soak (PLAN.md §3.5): test/windows/interactive-win11-soak.ps1 runs one portable copy on a private
# desktop for hours and records a run directory; ci/soak_judge.py judges it, and ci/test_soak_judge.py,
# which CI's checks job runs on a pinned Python, holds the judge's controls. Checked here: what the harness
# may do (patterns over its code with the comments removed, each with a mutation that must fail it), that a
# copy which left on its own is never recorded as a clean quit, and the CI step. No noctty is started.
$soakScript = Join-Path $repoRoot 'test\windows\interactive-win11-soak.ps1'
$soakWorkflow = Join-Path $repoRoot '.github\workflows\test.yml'

function Get-SoakCodeText([string] $Path) {
    $text = Get-Content -LiteralPath $Path -Raw
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw "The soak harness does not parse: $Path" }
    $builder = [Text.StringBuilder]::new($text)
    foreach ($token in @($tokens | Where-Object { $_.Kind -eq 'Comment' } | Sort-Object { $_.Extent.StartOffset } -Descending)) {
        [void]$builder.Remove($token.Extent.StartOffset, $token.Extent.EndOffset - $token.Extent.StartOffset)
    }
    return $builder.ToString()
}
$soakText = Get-SoakCodeText $soakScript

# Each rule: the pattern the harness's code must match, and a mutation (old text, new text) of the code
# that a correct rule must reject; the mutation must change the text.
$soakRules = @(
    @{
        Description = 'the copy starts with the launch helper''s isolation (its containment, its own class, --single-instance=false), --window-save-state=never and the clipboard denied on the command line'
        Pattern = '(?s)Get-InteractiveWin11SandboxLayout -RepoRoot \$repoRoot -SandboxName \$SandboxName.*?\$launchArguments = @\(Get-InteractiveWin11LaunchArguments -Layout \$layout -UseConfiguredCommand\) \+ @\(\s*"--command=direct:\$cmdPath /D", ''--window-save-state=never'', ''--clipboard-read=deny'', ''--clipboard-write=deny''\).*?\$commandLine = \(''"\{0\}" '' -f \$exe\) \+ \(@\(\$launchArguments \|'
        Mutation = @("'--clipboard-read=deny', '--clipboard-write=deny'", "'--clipboard-read=deny'")
    }
    @{
        Description = 'every pane runs System32''s cmd.exe directly with /D, so no cmd AutoRun runs (a bare --command=cmd.exe goes through Exec''s outer cmd /c)'
        Pattern = '(?s)\$cmdPath = Join-Path \(\[Environment\]::GetFolderPath\(''System''\)\) ''cmd\.exe''.*?"--command=direct:\$cmdPath /D".*?if \(@\(\$launchArguments \| Where-Object \{ \$_ -like ''--command=\*'' \}\)\.Count -ne 1\) \{ throw'
        Mutation = @('"--command=direct:$cmdPath /D"', '"--command=cmd.exe"')
    }
    @{
        Description = 'the copy carries no noctty.ico (so it cannot create a missing AppUserModelId key) and no crash tree of an earlier run'
        Pattern = '(?s)Get-ChildItem -LiteralPath \$Bin -Force \| Where-Object \{ \$_\.Name -notin @\(''noctty\.ico'', ''crash'', ''ghostty''\) \}.*?if \(Test-Path -LiteralPath \(Join-Path \$copy ''noctty\.ico''\)\) \{ throw'
        Mutation = @("Where-Object { `$_.Name -notin @('noctty.ico', 'crash', 'ghostty') }", "Where-Object { `$_.Name -notin @('noctty.ico') }")
    }
    @{
        Description = 'the clipboard sequence number is recorded before and after each run'
        Pattern = '(?s)\$before = \[ordered\]@\{[^\r\n]*Clipboard = \[HiddenLocal\]::GetClipboardSequenceNumber\(\) \}.*?\$after = \[ordered\]@\{[^\r\n]*Clipboard = \[HiddenLocal\]::GetClipboardSequenceNumber\(\) \}.*?ClipboardSequenceBefore = \$before\.Clipboard; ClipboardSequenceAfter = \$after\.Clipboard'
        Mutation = @('ClipboardSequenceAfter = $after.Clipboard', 'ClipboardSequenceAfter = $before.Clipboard')
    }
    @{
        Description = 'the driver refuses to run off its private desktop, and every process it starts names that desktop'
        Pattern = '(?s)if \(\[SoakNative\]::CurrentDesktopName\(\) -cne \$DesktopName\) \{ throw .*?\$desktopPath = "WinSta0\\\$DesktopName".*?Spawn\(\$exe, \(''"\{0\}" \+version'' -f \$exe\), \$work, \$desktopPath,.*?Spawn\(\$exe, \$commandLine, \$work, \$desktopPath,'
        Mutation = @('$desktopPath = "WinSta0\$DesktopName"', '$desktopPath = "WinSta0\Default"')
    }
    @{
        Description = 'the soak job kills descendants on close and ends an unhandled exception without a dialog'
        Pattern = '(?s)public static IntPtr CreateSoakJob\(\) \{[^}]*limits\.basic\.flags = 0x2000 \| 0x400;\s+if \(!SetInformationJobObject\(job, 9, ref limits,'
        Mutation = @('limits.basic.flags = 0x2000 | 0x400;', 'limits.basic.flags = 0x2000;')
    }
    @{
        Description = 'the driver starts on a new private desktop inside the owned job, with LOCALAPPDATA and APPDATA redirected into the run'
        Pattern = '(?s)\$desktopName = ''noctty-soak-'' \+ \[guid\]::NewGuid\(\).*?\$job = \[SoakNative\]::CreateSoakJob\(\).*?\$env:LOCALAPPDATA = Join-Path \$Run ''localappdata''; \$env:APPDATA = Join-Path \$Run ''appdata''.*?\[HiddenLocal\]::Launch\(\$pwsh, \$line, \$Run, "WinSta0\\\$desktopName", \$job\)'
        Mutation = @("`$env:LOCALAPPDATA = Join-Path `$Run 'localappdata'; ", '')
    }
    @{
        Description = 'the copy is portable: the noctty.portable marker sits beside its exe'
        Pattern = '\[IO\.File\]::WriteAllText\(\(Join-Path \$copy ''noctty\.portable''\), ''''\)'
        Mutation = @("'noctty.portable'", "'portable.marker'")
    }
    @{
        Description = 'nothing in the harness uses real input, the foreground, the clipboard, Start-Process or a recursive delete'
        Pattern = '(?s)\A(?!.*(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|BringWindowToTop|OpenClipboard|SetClipboardData|GetClipboardData|Set-Clipboard|Get-Clipboard|Start-Process|Invoke-Item|Remove-Item\b[^\r\n;|]*\s-Recurse\b))'
        Mutation = @('[SoakNative]::Key($From, $Vk)', '[SoakNative]::Key($From, $Vk); Set-Clipboard -Value x')
    }
    @{
        Description = 'nor a recursive delete with -Recurse after its path'
        Pattern = '(?s)\A(?!.*Remove-Item\b[^\r\n;|]*\s-Recurse\b)'
        Mutation = @("[IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), '')", "Remove-Item -LiteralPath `$copy -Recurse")
    }
    @{
        Description = 'the soak config clears every default binding, binds nothing that copies or pastes, and denies OSC 52 and updates'
        Pattern = '(?s)\$bindings = \[ordered\]@\{(?:(?!copy|paste)[^}])*\}.*?''auto-update = off''.*?''clipboard-read = deny''.*?''clipboard-write = deny''.*?''copy-on-select = false''.*?''keybind = clear''\s*foreach \(\$key in \$bindings\.Keys\) \{ foreach \(\$chord in \$chords\) \{ "keybind = \$chord\$key=\$\(\$bindings\[\$key\]\)" \} \}\s*\) \| Set-Content'
        Mutation = @("f8 = 'clear_screen'", "f8 = 'clear_screen'; f9 = 'copy_to_clipboard'")
    }
    @{
        Description = 'the driver ends through Invoke-SoakQuit, and a WM_CLOSE goes only to a window the soaked process still owns, so a post that took means the copy was there to be asked (council round 3, Sol)'
        Pattern = '(?s)public static bool PostClose\(IntPtr h, int pid\) \{\s*int owner; GetWindowThreadProcessId\(h, out owner\);\s*return owner == pid && PostMessageW\(h, 0x10, IntPtr\.Zero, IntPtr\.Zero\);.*?\$quit = Invoke-SoakQuit -Alive \{ \[SoakNative\]::Alive\(\$process\) \}.*?-Post \{ param\(\$Window\) \[SoakNative\]::PostClose\(\$Window, \$nocttyPid\) \}.*?\$end = \$quit\.End'
        Mutation = @('return owner == pid && PostMessageW', 'return PostMessageW')
    }
    @{
        Description = 'the soak starts the real history guard before launch and checks the same guard after the run'
        Pattern = '(?ms)^\s*\$historyGuard = Start-WindowsHarnessHistoryGuard -Harness ''interactive-win11-soak\.ps1''\r?$.*?\[HiddenLocal\]::Launch\(.*?\$historyFailure = \$null\s+try \{ Assert-WindowsHarnessHistoryGuard -Guard \$historyGuard \} catch \{ \$historyFailure = \$_\.Exception\.Message \}.*?HistoryUnchanged = \$null -eq \$historyFailure.*?if \(\$historyFailure\) \{ \$failed \+= \$historyFailure \}'
        Mutation = @('Assert-WindowsHarnessHistoryGuard -Guard $historyGuard', '$null')
    }
    @{
        Description = 'the real startup ledger, jump list and PowerShell history are checked after the run, and a change fails it'
        Pattern = '(?s)StartupUnchanged = \$before\.Startup -ceq \$after\.Startup.*?JumpListUnchanged = .*?HistoryUnchanged = .*?if \(-not \$guards\.StartupUnchanged\).*?if \(-not \$guards\.JumpListUnchanged\).*?if \(\$historyFailure\).*?throw \(''soak harness: '''
        Mutation = @('if (-not $guards.StartupUnchanged) {', 'if ($false -and -not $guards.StartupUnchanged) {')
    }
)
$soakMutations = 0
foreach ($rule in $soakRules) {
    Assert-TextContract -Content $soakText -Pattern $rule.Pattern -Description $rule.Description -Context $soakScript
    $mutated = $soakText.Replace($rule.Mutation[0], $rule.Mutation[1])
    if ([string]::Equals($mutated, $soakText, [StringComparison]::Ordinal)) { throw "Soak contract mutation changed nothing: $($rule.Description)" }
    if ($mutated -match $rule.Pattern) { throw "Soak contract accepted a mutation: $($rule.Description)" }
    $soakMutations++
}

$soakAst = [Management.Automation.Language.Parser]::ParseFile($soakScript, [ref]$null, [ref]$null)
$soakSource = @($soakAst.FindAll({ param($n) $n -is [Management.Automation.Language.StringConstantExpressionAst] -and $n.Value.Contains('public static class SoakNative') }, $true))
if ($soakSource.Count -ne 1) { throw 'Missing unique soak native layer.' }
$soakType = 'SoakContract' + [guid]::NewGuid().ToString('N')
Add-Type -TypeDefinition ($soakSource[0].Value.Replace('public static class SoakNative', "public static class $soakType"))
$soakNative = $soakType -as [type]
if ($soakNative::JobLimitsSize -ne 144) { throw 'Unexpected soak job limits layout.' }
# Only this newly created, empty job is queried or closed.
$soakJob = $soakNative::CreateSoakJob()
try {
    if ($soakNative::JobLimitFlags($soakJob) -ne 0x2400) { throw 'The soak job lost a required limit.' }
} finally { [void]$soakNative::CloseHandle($soakJob) }

# The quit's end row (council round 3, Sol: a copy that left on its own between the last liveness check and the
# posts read as a clean quit). The harness's Invoke-SoakQuit, taken from its AST, runs with test doubles: `quit`
# only when a post took and the exit followed; no window, or a post that failed, then an exit is `unasked`.
$quitAst = @($soakAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SoakQuit' }, $false))
if ($quitAst.Count -ne 1) { throw 'The soak harness must define Invoke-SoakQuit once.' }
# End rows hold a tab, and pwsh 7.6's -ceq ignores control characters (PWSH-CEQ-ICU), so rows compare ordinally.
function Test-SoakQuitRow([string] $Got, [string] $Want) { return [string]::Equals($Got, $Want, [StringComparison]::Ordinal) }
if (Test-SoakQuitRow "quit`t0" 'quit0') { throw 'The quit row check ignores the tab in an end row.' }
$quitCases = @(
    @{ Name = 'no window to post to, then the handle signals with 0'; Alive = $true; Windows = @(); Posts = @(); Waits = $true; Want = "unasked`t0" }
    @{ Name = 'the window vanished, the post failed, then the handle signals with 0'; Alive = $true; Windows = @(7); Posts = @($false); Waits = $true; Want = "unasked`t0" }
    @{ Name = 'a post took, then the copy ended with 0'; Alive = $true; Windows = @(7); Posts = @($true); Waits = $true; Want = "quit`t0" }
    @{ Name = 'one of two posts took'; Alive = $true; Windows = @(7, 8); Posts = @($false, $true); Waits = $true; Want = "quit`t0" }
    @{ Name = 'the copy had ended before the quit'; Alive = $false; Windows = @(7); Posts = @($true); Waits = $true; Want = "early`t0" }
    @{ Name = 'a post took and the bound ran out'; Alive = $true; Windows = @(7); Posts = @($true); Waits = $false; Want = "stuck`t-" }
)
& {
    . ([scriptblock]::Create($quitAst[0].Extent.Text))
    foreach ($case in $quitCases) {
        $script:quitPostIndex = 0; $script:quitStopped = $false
        $result = Invoke-SoakQuit -Alive { $case.Alive } -Windows { $case.Windows } `
            -Post { param($Window) $taken = $case.Posts[$script:quitPostIndex]; $script:quitPostIndex++; $taken } `
            -Wait { $case.Waits } -ExitCode { 0 } -Stop { $script:quitStopped = $true }
        if (-not (Test-SoakQuitRow $result.End $case.Want)) { throw "Invoke-SoakQuit gave '$($result.End -replace "`t", ' ')' for $($case.Name); want '$($case.Want -replace "`t", ' ')'." }
        if (($case.Want -like 'stuck*') -ne $script:quitStopped) { throw "Invoke-SoakQuit's stop ran wrongly for $($case.Name)." }
    }
}
$quitControl = $quitAst[0].Extent.Text.Replace("if (`$quitPosts -gt 0) { 'quit' } else { 'unasked' }", "'quit'")
if ([string]::Equals($quitControl, $quitAst[0].Extent.Text, [StringComparison]::Ordinal)) { throw 'The quit control changed nothing.' }
$controlCaught = & {
    . ([scriptblock]::Create($quitControl))
    -not (Test-SoakQuitRow (Invoke-SoakQuit -Alive { $true } -Windows { @() } -Post { $false } -Wait { $true } -ExitCode { 0 } -Stop { }).End "unasked`t0")
}
if (-not $controlCaught) { throw 'The quit test doubles did not catch a quit recorded with no post.' }

# CI runs the judge's controls on a pinned interpreter, unconditionally (PLAN.md §6.5: setup-python at a
# commit SHA, Python 3.13, each tool with -I). The interpreter is the checks job's one Python setup, the step the
# migration lints share (Contracts.90 pins its text); a second setup-python in the job would give the tools two
# interpreters (PR #727, rebased over #721).
$soakChecks = Get-YamlJobText -Content (Get-Content -LiteralPath $soakWorkflow -Raw) -Name 'checks' -Source $soakWorkflow
$setupStep = Get-YamlStepBlock -Content $soakChecks -Name 'Setup Python' -Source $soakWorkflow
$testStep = Get-YamlStepBlock -Content $soakChecks -Name 'Soak judge tests' -Source $soakWorkflow
if ($setupStep -notmatch '(?m)^        uses: actions/setup-python@[0-9a-f]{40} # v\S+\s*$' -or
    $setupStep -notmatch '(?m)^          python-version: [''"]3\.13[''"]\s*$') {
    throw 'The soak judge''s interpreter must be actions/setup-python pinned to a commit SHA with Python 3.13.'
}
if ([regex]::Matches($soakChecks, '(?m)^\s+uses: actions/setup-python@').Count -ne 1) {
    throw 'The checks job must set up Python once, so the soak judge and the lints share one pinned interpreter.'
}
if ($testStep -notmatch '(?m)^        run: python -I ci/test_soak_judge\.py\s*$') { throw 'CI must run the soak judge''s tests with python -I.' }
foreach ($step in @($setupStep, $testStep)) {
    if ($step -match '(?m)^        [''"]?(?:if|continue-on-error)[''"]?[ \t]*:') { throw 'The soak judge steps must be unconditional and fail closed.' }
}
if ($soakChecks.IndexOf('- name: Setup Python' + "`n", [StringComparison]::Ordinal) -lt 0 -and $soakChecks.IndexOf('- name: Setup Python' + "`r`n", [StringComparison]::Ordinal) -lt 0) {
    throw 'The checks job has no step named exactly Setup Python.'
}
if ($soakChecks.IndexOf($setupStep, [StringComparison]::Ordinal) -gt $soakChecks.IndexOf($testStep, [StringComparison]::Ordinal)) {
    throw 'The soak judge''s interpreter must be set up before its tests run.'
}
Write-Host "Soak contracts: $($soakRules.Count) rules, $soakMutations/$soakMutations mutations rejected"
