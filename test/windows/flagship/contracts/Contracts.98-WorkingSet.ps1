# The working-set harness: test/windows/hidden-win11-working-set.ps1 runs one portable copy of the receipt-bound
# measurement build on a private desktop through one fixed workload and samples its memory. Checked here: its isolation
# (patterns over its code with the comments removed, each with a mutation that must fail it), the shared state guard's
# paths, the workload record verdict, its native layer's struct layout and the desktops that layer refuses (both compiled). No noctty is started.
$workingSetScript = Join-Path $repoRoot 'test\windows\hidden-win11-working-set.ps1'
# Ordinal string equality for every comparison of config, argv, path, receipt and hash text here (Sol and Opus,
# round 5): -ceq and -cne are culture-aware and skip a soft hyphen.
function Test-WorkingSetOrdinal([string] $A, [string] $B) { return [string]::Equals($A, $B, [StringComparison]::Ordinal) }
$workingSetStateGuard = Join-Path $repoRoot 'scripts\interactive-win11-state-guard.ps1'

function Get-WorkingSetCodeText([string] $Path) {
    $text = Get-Content -LiteralPath $Path -Raw
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw "The working-set harness does not parse: $Path" }
    $builder = [Text.StringBuilder]::new($text)
    foreach ($token in @($tokens | Where-Object { $_.Kind -eq 'Comment' } | Sort-Object { $_.Extent.StartOffset } -Descending)) {
        [void]$builder.Remove($token.Extent.StartOffset, $token.Extent.EndOffset - $token.Extent.StartOffset)
    }
    return $builder.ToString()
}
$workingSetText = Get-WorkingSetCodeText $workingSetScript
$workingSetGuardText = Get-WorkingSetCodeText $workingSetStateGuard

$workingSetRules = @(
    @{
        Description = 'the driver re-proves its isolation before it starts anything: a private desktop that is neither Default nor the input desktop, a job, and LOCALAPPDATA, APPDATA, TEMP and TMP inside the run'
        Pattern = '(?s)\$own = \[WorkingSetNative\]::CurrentDesktopName\(\)\s+\$inputDesktop = \[WorkingSetNative\]::InputDesktopName\(\).*?if \(\[string\]::Equals\(\$own, ''Default'', \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw .*?if \(\$null -eq \$inputDesktop\) \{ throw .*?if \(\[string\]::Equals\(\$own, \$inputDesktop, \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw .*?if \(-not \[WorkingSetNative\]::InJob\(\)\) \{ throw .*?foreach \(\$name in @\(''LOCALAPPDATA'', ''APPDATA'', ''TEMP'', ''TMP''\)\) \{.*?StartsWith\(\$runPrefix, \[StringComparison\]::OrdinalIgnoreCase\)\) \{\s+throw .*?\$check = \[WorkingSetNative\]::Spawn\(\$exe, \(''"\{0\}" \+version'''
        Mutation = @("if (-not [WorkingSetNative]::InJob()) { throw 'The driver is in no job.' }", '')
    }
    @{
        Description = 'the driver launches only the staged copy: the run''s own copy directory, the portable marker, no noctty.ico, the harness''s config, and the receipt''s bytes'
        Pattern = '(?s)if \(-not \[string\]::Equals\(\[IO\.Path\]::GetFullPath\(\$Bin\)\.TrimEnd\(''\\''\), \(Join-Path \$runPrefix ''copy''\), \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw .*?noctty\.portable.*?noctty\.ico.*?foreach \(\$wanted in @\(''keybind = clear'', ''clipboard-read = deny'', ''clipboard-write = deny'', ''copy-on-select = false'', ''auto-update = off''\)\) \{.*?\$build = Get-WorkingSetMeasureBuild \$MeasureRepo\s+if \(-not \(Test-WorkingSetCopy \$Bin \$build\)\) \{ throw .*?\$check = \[WorkingSetNative\]::Spawn\('
        Mutation = @("(Join-Path `$runPrefix 'copy')", "(Join-Path `$runPrefix 'elsewhere')")
    }
    @{
        Description = 'the shell is the config''s command, System32''s cmd.exe run directly with /D; the command line carries none; the clipboard is denied on the command line'
        Pattern = '(?s)"command = direct:\$cmdPath /D".*?\$launchArguments = @\(Get-InteractiveWin11LaunchArguments -Layout \$layout -UseConfiguredCommand\) \+ @\(\s*"--window-save-state=\$saveState", ''--clipboard-read=deny'', ''--clipboard-write=deny'',.*?if \(@\(\$launchArguments \| Where-Object \{ \$_ -like ''--command=\*'' -or \$_ -eq ''-e'' \}\)\.Count -ne 0\) \{ throw'
        Mutation = @("'--clipboard-read=deny', '--clipboard-write=deny',", "'--clipboard-read=deny',")
    }
    @{
        Description = 'only the session-capture workload saves session state; every other runs with --window-save-state=never'
        Pattern = '\$saveState = if \(\$Workload -eq ''session-capture''\) \{ ''always'' \} else \{ ''never'' \}'
        Mutation = @("{ 'always' } else { 'never' }", "{ 'always' } else { 'default' }")
    }
    @{
        Description = 'the copy carries no noctty.ico (so it cannot create a missing AppUserModelId key) and no crash tree'
        Pattern = '(?s)Get-ChildItem -LiteralPath \$source -Force \| Where-Object \{ \$_\.Name -notin @\(''noctty\.ico'', ''crash'', ''ghostty''\) \}.*?if \(Test-Path -LiteralPath \(Join-Path \$copy ''noctty\.ico''\)\) \{ throw'
        Mutation = @("Where-Object { `$_.Name -notin @('noctty.ico', 'crash', 'ghostty') }", "Where-Object { `$_.Name -notin @('crash', 'ghostty') }")
    }
    @{
        Description = 'the copy is portable: the noctty.portable marker sits beside its exe'
        Pattern = '\[IO\.File\]::WriteAllText\(\(Join-Path \$copy ''noctty\.portable''\), ''''\)'
        Mutation = @("'noctty.portable'", "'portable.marker'")
    }
    @{
        Description = 'the driver starts on a new private desktop inside the owned job; LOCALAPPDATA, APPDATA, TEMP and TMP point into the run until LaunchDriver has run, and nothing restores the real ones before it (council round 1, Opus mutation 02)'
        Pattern = '(?s)\$desktopName = ''noctty-ws-'' \+ \[guid\]::NewGuid\(\).*?\$job = \[WorkingSetNative\]::CreateRunJob\(\)\s+\$env:LOCALAPPDATA = Join-Path \$Run ''localappdata''; \$env:APPDATA = Join-Path \$Run ''appdata''\s+\$env:TEMP = Join-Path \$Run ''temp''; \$env:TMP = \$env:TEMP\s+\$pwsh = \(Get-Command pwsh\.exe\)\.Source\s+\$line = ''[^\r\n]+'' -f `\r?\n[^\r\n]+\r?\n\s+\$pi = \[WorkingSetNative\]::LaunchDriver\(\$pwsh, \$line, \$Run, "WinSta0\\\$desktopName", \$job\)\s+foreach \(\$name in \$saved\.Keys\)'
        Mutation = @('$pi = [WorkingSetNative]::LaunchDriver(', "foreach (`$name in `$saved.Keys) { [Environment]::SetEnvironmentVariable(`$name, `$saved[`$name], 'Process') }`n        `$pi = [WorkingSetNative]::LaunchDriver(")
    }
    @{
        Description = 'the outer half refuses a run whose recorded LOCALAPPDATA, APPDATA, TEMP or TMP was not inside the run, or was a real one'
        Pattern = '(?s)foreach \(\$name in @\(''LOCALAPPDATA'', ''APPDATA'', ''TEMP'', ''TMP''\)\) \{\s+\$dir = \[string\]\$record\.EffectiveDirs\.\$name\s+if \(-not \$dir -or -not .*?StartsWith\(\$Run\.TrimEnd\(''\\''\) \+ ''\\'', \[StringComparison\]::OrdinalIgnoreCase\) -or @\(\$realDirs \| Where-Object \{ \[string\]::Equals\(\$_, \$dir\.TrimEnd\(''\\''\), \[StringComparison\]::OrdinalIgnoreCase\) \}\)\.Count -gt 0\) \{\s+\$failed \+= '
        Mutation = @(' -or @($realDirs | Where-Object { [string]::Equals($_, $dir.TrimEnd(''\''), [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0', '')
    }
    # --- the guards and the verdict
    @{
        Description = 'the real startup ledger, product jump list and clipboard sequence go through the shared state guard, called with its own paths (no seam), and its failure fails the run (council round 1, Opus mutation 06)'
        Pattern = '(?s)\$stateGuard = Start-InteractiveWin11StateGuard -Harness ''hidden-win11-working-set'' -ReceiptDirectory \$Run\r?\n.*?try \{ Assert-InteractiveWin11StateGuard -Guard \$stateGuard \} catch \{ \$stateFailure = \$_\.Exception\.Message \}.*?if \(\$stateFailure\) \{ \$failed \+= \$stateFailure \}'
        Mutation = @("-ReceiptDirectory `$Run`n", "-ReceiptDirectory `$Run -LocalAppDataRoot (Join-Path `$Run 'localappdata')`n")
    }
    @{
        Description = 'the PowerShell history guard runs and its failure fails the run (council round 1, Opus mutation 05)'
        Pattern = '(?s)\$historyGuard = Start-WindowsHarnessHistoryGuard -Harness ''hidden-win11-working-set\.ps1''.*?try \{ Assert-WindowsHarnessHistoryGuard -Guard \$historyGuard \} catch \{ \$historyFailure = \$_\.Exception\.Message \}.*?if \(\$historyFailure\) \{ \$failed \+= \$historyFailure \}'
        Mutation = @('try { Assert-WindowsHarnessHistoryGuard -Guard $historyGuard } catch { $historyFailure = $_.Exception.Message }', '')
    }
    @{
        Description = 'the real session-state.json is guarded by size and time (session-capture saves session state)'
        Pattern = '(?s)\$sessionPath = Join-Path \$realLocal ''noctty\\session-state\.json''\s+\$sessionBefore = Get-Metadata \$sessionPath.*?\$sessionAfter = Get-Metadata \$sessionPath.*?SessionUnchanged = \[string\]::Equals\(\$sessionBefore, \$sessionAfter, \[StringComparison\]::Ordinal\).*?if \(-not \$guards\.SessionUnchanged\) \{ \$failed \+= '
        Mutation = @("`$sessionPath = Join-Path `$realLocal 'noctty\session-state.json'", "`$sessionPath = Join-Path `$Run 'session-state.json'")
    }
    @{
        Description = 'the outer half checks the record itself and says complete only when every guard, the driver and the record passed'
        Pattern = '(?s)\$failed \+= @\(Get-WorkingSetRecordProblems \$record \| ForEach-Object \{ "record: \$_" \}\).*?if \(\$failed\.Count -gt 0\) \{ throw \(''working-set harness: '' \+ \(\$failed -join ''; ''\)\) \}\s+Write-Host "working-set harness: \$Workload complete: \$Run"\s+\}'
        Mutation = @('$failed += @(Get-WorkingSetRecordProblems $record | ForEach-Object { "record: $_" })', '')
    }
    @{
        Description = 'the driver''s verdict includes the record check'
        Pattern = '(?s)\$problems = @\(Get-WorkingSetRecordProblems \(\[pscustomobject\]\$record\)\)\s+if \(\$problems\.Count -gt 0 -and -not \$record\.Error\) \{ \$record\.Error = \$problems -join ''; '' \}\s+return \$\(if \(\$record\.Error\) \{ 1 \} else \{ 0 \}\)'
        Mutation = @('if ($problems.Count -gt 0 -and -not $record.Error)', 'if ($false)')
    }
    # --- what the harness may not do
    @{
        Description = 'nothing in the harness uses real input, the foreground, the clipboard, Start-Process or a recursive delete'
        Pattern = '(?s)\A(?!.*(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|BringWindowToTop|OpenClipboard|SetClipboardData|GetClipboardData|EmptyClipboard|Set-Clipboard|Get-Clipboard|Windows\.Forms\.Clipboard|Windows\.Clipboard|Start-Process|Invoke-Item|Remove-Item\b[^\r\n;|]*\s-r\w*\b|Directory\]::Delete\(|\.Delete\(\s*\$true\s*\)))'
        Mutation = @('[WorkingSetNative]::Key($base, $nocttyPid, 0x74)', "[WorkingSetNative]::Key(`$base, `$nocttyPid, 0x74); [System.Windows.Forms.Clipboard]::SetText('x')")
    }
    @{
        Description = 'nor an abbreviated recursive delete (council round 1, Opus mutation 10)'
        Pattern = '(?s)\A(?!.*Remove-Item\b[^\r\n;|]*\s-r\w*\b)'
        Mutation = @("[IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), '')", "Remove-Item -LiteralPath `$copy -r -Force")
    }
    @{
        Description = 'nor a recursive directory delete through .NET'
        Pattern = '(?s)\A(?!.*Directory\]::Delete\()'
        Mutation = @("[IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), '')", "[IO.Directory]::Delete(`$copy, `$true)")
    }
    @{
        Description = 'a posted key goes only to a window this copy owns'
        Pattern = '(?s)public static void Key\(IntPtr h, int pid, int vk\) \{\s*int owner; uint tid = GetWindowThreadProcessId\(h, out owner\);[^\r\n]*\s*if \(tid == 0 \|\| owner != pid\) throw'
        Mutation = @('if (tid == 0 || owner != pid) throw', 'if (tid == 0) throw')
    }
    @{
        Description = 'the config clears every default binding, binds nothing that copies or pastes, and denies OSC 52 and updates'
        Pattern = '(?s)\$bindings = \[ordered\]@\{(?:(?!copy|paste)[^}])*\}.*?''auto-update = off''.*?''clipboard-read = deny''.*?''clipboard-write = deny''.*?''copy-on-select = false''.*?''keybind = clear''\s*foreach \(\$key in \$bindings\.Keys\) \{ foreach \(\$chord in \$chords\) \{ "keybind = \$chord\$key=\$\(\$bindings\[\$key\]\)" \} \}\s*\)\s+return \(\$lines -join "`n"\) \+ "`n"'
        Mutation = @("f7 = 'close_tab' }", "f7 = 'close_tab'; f9 = 'copy_to_clipboard' }")
    }
    @{
        Description = 'the UIA walk is complete only when it ended, the document holds the last block''s last line, and it counted the whole document (council round 1; Sol, round 2)'
        Pattern = '(?s)\$expectedLines = Get-ExpectedUiaLines.*?walk_complete = \(\$ended -and \$holdsFixture -and \$lines -eq \$expectedLines\)'
        Mutation = @('$ended -and $holdsFixture -and $lines -eq $expectedLines', '$ended')
    }
    @{
        Description = 'every driver launch names the driver''s own private desktop (Opus, round 2: m03, Default for $desktopPath)'
        Pattern = '\$desktopPath = "WinSta0\\\$DesktopName"'
        Mutation = @('$desktopPath = "WinSta0\$DesktopName"', '$desktopPath = ''WinSta0\Default''')
    }
    @{
        Description = 'the +version check and the copy are each launched on $desktopPath (Opus, round 2: m01, Default in the copy''s own launch)'
        Pattern = '(?s)\[WorkingSetNative\]::Spawn\(\$exe, \(''"\{0\}" \+version'' -f \$exe\), \$work, \$desktopPath, .*?\[WorkingSetNative\]::Spawn\(\$exe, \$commandLine, \$work, \$desktopPath, '
        Mutation = @('[WorkingSetNative]::Spawn($exe, $commandLine, $work, $desktopPath,', '[WorkingSetNative]::Spawn($exe, $commandLine, $work, ''WinSta0\Default'',')
    }
    @{
        Description = 'the native Spawn refuses any desktop but the caller''s own, read through GetThreadDesktop and UOI_NAME (Opus, round 2)'
        Pattern = '(?s)public static ProcessInfo Spawn\(.*?string own = "WinSta0\\\\" \+ CurrentDesktopName\(\);\s+if \(!string\.Equals\(desktop, own, StringComparison\.OrdinalIgnoreCase\)\) throw new Exception\("A child must start on the caller''s own desktop"\);.*?CreateProcessW\('
        Mutation = @('if (!string.Equals(desktop, own, StringComparison.OrdinalIgnoreCase)) throw new Exception("A child must start on the caller''s own desktop");', '')
    }
    @{
        Description = 'the native LaunchDriver refuses the caller''s own desktop, Default and the input desktop'
        Pattern = '(?s)public static ProcessInfo LaunchDriver\(.*?if \(input == null \|\| string\.Equals\(desktop, "WinSta0\\\\" \+ CurrentDesktopName\(\), StringComparison\.OrdinalIgnoreCase\) \|\| string\.Equals\(desktop, "WinSta0\\\\Default", StringComparison\.OrdinalIgnoreCase\) \|\| string\.Equals\(desktop, "WinSta0\\\\" \+ input, StringComparison\.OrdinalIgnoreCase\)\)\s+throw new Exception\("The driver must start on a private desktop[^"]*"\);.*?CreateProcessW\('
        Mutation = @('string.Equals(desktop, "WinSta0\\" + CurrentDesktopName(), StringComparison.OrdinalIgnoreCase) || ', '')
    }
    @{
        Description = 'nor [Diagnostics.Process]::Start, which names no desktop (Opus, round 2: m13)'
        Pattern = '(?s)\A(?!.*Process\]::Start\()'
        Mutation = @("[IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), '')", "[IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), ''); [Diagnostics.Process]::Start(`$exe)")
    }
    @{
        Description = 'the driver''s noctty.ico refusal itself, not the text of its message (Opus, round 2: m05)'
        Pattern = '-or \(Test-Path -LiteralPath \(Join-Path \$Bin ''noctty\.ico''\)\)\) \{ throw ''The copy is not a portable copy without noctty\.ico\.'' \}'
        Mutation = @(" -or (Test-Path -LiteralPath (Join-Path `$Bin 'noctty.ico'))", '')
    }
    @{
        Description = 'nor the [Diagnostics.Process] type at all, whose instance Start names no desktop either (Opus, round 3: m13b)'
        Pattern = '(?s)\A(?!.*(?:Diagnostics\.Process\]|New-Object\s+(?:System\.)?Diagnostics\.Process\b))'
        Mutation = @("[IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), '')", "`$p = [Diagnostics.Process]::new(); [void]`$p.Start(); [IO.File]::WriteAllText((Join-Path `$copy 'noctty.portable'), '')")
    }
)
$workingSetMutations = 0
foreach ($rule in $workingSetRules) {
    Assert-TextContract -Content $workingSetText -Pattern $rule.Pattern -Description $rule.Description -Context $workingSetScript
    $mutated = $workingSetText.Replace($rule.Mutation[0], $rule.Mutation[1])
    if ([string]::Equals($mutated, $workingSetText, [StringComparison]::Ordinal)) { throw "Working-set contract mutation changed nothing: $($rule.Description)" }
    if ($mutated -match $rule.Pattern) { throw "Working-set contract accepted a mutation: $($rule.Description)" }
    $workingSetMutations++
}

# Every launch names its desktop: the native source assigns the startup desktop exactly twice, each from the caller's
# `desktop` argument, and both launches refuse an empty one. The control is council round 1's (Sol): a second
# assignment that overwrites the value with null right before CreateProcessW.
$nativeSourceText = [regex]::Match($workingSetText, "(?s)@'\r?\n(using System;.*?public static class WorkingSetNative.*?)\r?\n'@").Groups[1].Value
if (-not $nativeSourceText) { throw 'The working-set harness must hold one WorkingSetNative source.' }
# InJob() could refer to an inherited job. Check the native driver's
# suspended launch, assignment to this run's job and first resume together.
function Test-WorkingSetDriverJob([string] $Source) {
    $code = [regex]::Replace($Source, '(?s)/\*.*?\*/|//[^\r\n]*', '')
    $job = [regex]::Match($code, '(?ms)public static IntPtr CreateRunJob\(\) \{.*?^    \}').Value
    $driver = [regex]::Match($code, '(?ms)public static ProcessInfo LaunchDriver\(.*?^    \}').Value
    return $job -cmatch 'var job = CreateJobObjectW\(IntPtr\.Zero, null\);' -and
        $job -cmatch 'limits\.basic\.flags = 0x2000 \| 0x400;\s+if \(!SetInformationJobObject\(job, 9, ref limits, \(uint\)Marshal\.SizeOf<JobLimits>\(\)\)\) \{\s+CloseHandle\(job\); throw [^\r\n]+\s+\}\s+return job;' -and
        [regex]::Matches($driver, '\bResumeThread\(').Count -eq 1 -and
        $driver -cmatch 'if \(!CreateProcessW\(app, new StringBuilder\(command\), IntPtr\.Zero, IntPtr\.Zero, false, 0x08000004, IntPtr\.Zero, cwd, ref si, out pi\)\)\s+throw [^\r\n]+\s+if \(!AssignProcessToJobObject\(job, pi\.process\) \|\| ResumeThread\(pi\.thread\) == 0xFFFFFFFF\) \{\s+TerminateProcess\(pi\.process, 1\);'
}
if (-not (Test-WorkingSetDriverJob $nativeSourceText)) { throw 'LaunchDriver must assign the suspended driver to the owned kill-on-close job before resuming it.' }
foreach ($control in @(
    @('0x2000 | 0x400', '0x400'),
    @('0x08000004', '0x08000000'),
    @('!AssignProcessToJobObject(job, pi.process) || ', ''),
    @('!AssignProcessToJobObject(job, pi.process) || ResumeThread(pi.thread) == 0xFFFFFFFF', 'ResumeThread(pi.thread) == 0xFFFFFFFF || !AssignProcessToJobObject(job, pi.process)')
)) {
    if (Test-WorkingSetDriverJob ($nativeSourceText.Replace($control[0], $control[1]))) { throw "Working-set job check accepted a change to $($control[0])." }
}
function Test-WorkingSetDesktopAssignments([string] $Source) {
    $assignments = @([regex]::Matches($Source, '(?<![\w])(?:si\.info\.)?desktop\s*=(?!=)\s*[^,;}\r\n]+') | ForEach-Object { $_.Value -replace '\s+', ' ' })
    $guards = [regex]::Matches($Source, 'if \(string\.IsNullOrEmpty\(desktop\)\) throw new Exception\("A launch must name its desktop"\);').Count
    return $assignments.Count -eq 2 -and $assignments[0] -ceq 'desktop = desktop' -and $assignments[1] -ceq 'si.info.desktop = desktop' -and $guards -eq 2
}
if (-not (Test-WorkingSetDesktopAssignments $nativeSourceText)) { throw 'Every launch must take its startup desktop from its caller, once, and refuse an empty one.' }
if (Test-WorkingSetDesktopAssignments ($nativeSourceText.Replace('si.attributes = list;', "si.attributes = list;`n            si.info.desktop = null;"))) {
    throw 'The desktop check accepted an assignment that overwrites the startup desktop with null.'
}

# The shared state guard holds the paths the harness no longer restates: the real startup ledger and the product jump
# list by its exact name, both compared after the run. The control is council round 1's (Opus mutation 07): the jump
# list's name changed.
function Test-WorkingSetStateGuardPaths([string] $Text) {
    return $Text -match '(?s)Startup = Join-Path \$LocalAppDataRoot ''noctty\\startup-attempts\.json''\s+ProductJumpList = Join-Path \$destinations ''c2214d6ebc43ff3f\.customDestinations-ms''.*?foreach \(\$name in @\(''Startup'', ''ProductJumpList''\)\) \{'
}
if (-not (Test-WorkingSetStateGuardPaths $workingSetGuardText)) { throw 'scripts/interactive-win11-state-guard.ps1 must guard the real startup ledger and the product jump list by their exact paths.' }
if (Test-WorkingSetStateGuardPaths ($workingSetGuardText.Replace('c2214d6ebc43ff3f.customDestinations-ms', '0000000000000000.customDestinations-ms'))) {
    throw 'The state-guard path check accepted another jump list name.'
}

# The pure functions, taken from the harness's AST and run with the harness's own constants (evaluated from its
# `$script:` assignments; the runner's script scope is restored afterwards, values and existence both).
$workingSetAst = [Management.Automation.Language.Parser]::ParseFile($workingSetScript, [ref]$null, [ref]$null)
function Get-WorkingSetFunction([string] $Name) {
    $found = @($workingSetAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $false))
    if ($found.Count -ne 1) { throw "The working-set harness must define $Name once." }
    return $found[0].Extent.Text
}
$constantNames = @('BlockLines', 'RowPageBytes', 'Cols', 'Rows', 'GridRows', 'FixedCycles', 'ChurnCycles', 'SessionCheckpoints', 'SessionBudgetBytes', 'SessionOverheadBytes', 'SessionLineCap', 'UiaHistoryCells', 'UiaHistoryMaxRows')
$constantLines = foreach ($name in $constantNames) {
    $line = [regex]::Match($workingSetText, "(?m)^\`$script:$name = \d+[ \t]*$").Value.Trim()
    if (-not $line) { throw "The working-set harness has no `$script:$name = <number> line." }
    $line
}
$savedScriptVars = @{}
foreach ($name in $constantNames) {
    $existing = Get-Variable -Scope Script -Name $name -ErrorAction SilentlyContinue
    $savedScriptVars[$name] = [pscustomobject]@{ Existed = $null -ne $existing; Value = $(if ($null -ne $existing) { $existing.Value } else { $null }) }
}
try {
. ([scriptblock]::Create(($constantLines -join "`n")))
$blocksText = Get-WorkingSetFunction 'Get-WorkloadBlocks'
$stagesText = Get-WorkingSetFunction 'Get-WorkloadStages'

# The record verdict: a complete synthetic record of each workload passes; each control (council round 1: a removed
# after stage, an unsettled stage, a stage off the base pane, the wrong grid, no close that took, a non-zero exit, a
# missed block, a short session or an incomplete UIA walk) must give a problem.
$problemsText = Get-WorkingSetFunction 'Get-WorkingSetRecordProblems'
& {
    . ([scriptblock]::Create($blocksText))
    . ([scriptblock]::Create($stagesText))
    . ([scriptblock]::Create($problemsText))
    . ([scriptblock]::Create((Get-WorkingSetFunction 'Get-ExpectedSessionLines')))
    . ([scriptblock]::Create((Get-WorkingSetFunction 'Get-ExpectedUiaLines')))
    # The formulas give what every run measured: 3,717 session lines at 140 columns and a 329-line walk at 140 x 43.
    if ((Get-ExpectedSessionLines) -ne 3717) { throw "Get-ExpectedSessionLines gives $(Get-ExpectedSessionLines), not the 3,717 measured." }
    if ((Get-ExpectedUiaLines) -ne 329) { throw "Get-ExpectedUiaLines gives $(Get-ExpectedUiaLines), not the 329 measured." }
    function New-WorkingSetRecord([string] $Name) {
        $limit = if ($Name -eq 'scrollback-max') { 1073741824 } else { 10000000 }
        $blocks = Get-WorkloadBlocks $Name $limit
        $cycles = switch ($Name) { 'fixed' { 20 } 'tab-churn' { 50 } 'session-capture' { 10 } default { 0 } }
        $stages = @(Get-WorkloadStages $Name $blocks | ForEach-Object { [pscustomobject]@{ name = $_; settled = -not $_.StartsWith('block-'); base_pane_only = $true } })
        return [pscustomobject]@{
            Schema = 2; Workload = $Name; Error = $null; Exit = 0; QuitPosts = 1; GridCols = 140; GridRows = 43
            ScrollbackLimitBytes = $limit; Blocks = $blocks; BlocksPlanned = $blocks; Cycles = $cycles; CyclesMissed = 0
            SessionSaves = $(if ($Name -eq 'session-capture') { 10 } else { 0 })
            SessionSnapshots = @(if ($Name -eq 'session-capture') { foreach ($k in 1..10) { [pscustomobject]@{ close_at_unix_ms = [uint64](1000 * $k); snapshot_at_unix_ms = [uint64](1000 * $k + 900); lines = 3717; fixture_lines = 3715 } } })
            Uia = $(if ($Name -eq 'uia-walk') { [pscustomobject]@{ walk_complete = $true; walk_ended = $true; holds_last_line = $true; walked_lines = 329 } } else { $null })
            LaunchConfigDefaultFiles = $false; LaunchConfigFile = 'C:\run\copy\config.ghostty'
            Transport = 'bundled'; ConptyDllSHA256 = 'aa'; PrefixConptyDllSHA256 = 'aa'; OpenConsoleSHA256 = 'bb'; PrefixOpenConsoleSHA256 = 'bb'
            Stages = $stages
        }
    }
    foreach ($name in 'fixed', 'scrollback-default', 'scrollback-max', 'uia-walk', 'session-capture', 'tab-churn') {
        $problems = @(Get-WorkingSetRecordProblems (New-WorkingSetRecord $name))
        if ($problems.Count -ne 0) { throw "A complete $name record gave problems: $($problems -join '; ')" }
    }
    $controls = @(
        @{ Name = 'a removed after stage'; Workload = 'scrollback-default'; Change = { param($r) $r.Stages = @($r.Stages | Where-Object { $_.name -ne 'after' }) } }
        @{ Name = 'an unsettled after stage'; Workload = 'fixed'; Change = { param($r) $r.Stages[-1].settled = $false } }
        @{ Name = 'a stage off the base pane'; Workload = 'tab-churn'; Change = { param($r) $r.Stages[-1].base_pane_only = $false } }
        @{ Name = 'the wrong grid'; Workload = 'uia-walk'; Change = { param($r) $r.GridRows = 30 } }
        @{ Name = 'the configured 45 rows'; Workload = 'fixed'; Change = { param($r) $r.GridRows = 45 } }
        @{ Name = 'no close that took'; Workload = 'fixed'; Change = { param($r) $r.QuitPosts = 0 } }
        @{ Name = 'a non-zero exit'; Workload = 'fixed'; Change = { param($r) $r.Exit = 1 } }
        @{ Name = 'a missed block'; Workload = 'scrollback-max'; Change = { param($r) $r.Blocks = 47 } }
        @{ Name = 'a planned block count off the limit'; Workload = 'scrollback-max'; Change = { param($r) $r.Blocks = 20; $r.BlocksPlanned = 20 } }
        @{ Name = 'a missed cycle'; Workload = 'tab-churn'; Change = { param($r) $r.Cycles = 49; $r.CyclesMissed = 1 } }
        @{ Name = 'a short session'; Workload = 'session-capture'; Change = { param($r) $r.SessionSaves = 9 } }
        @{ Name = 'a session snapshot from before its close'; Workload = 'session-capture'; Change = { param($r) $r.SessionSnapshots[4].snapshot_at_unix_ms = $r.SessionSnapshots[4].close_at_unix_ms - 10 } }
        @{ Name = 'a session snapshot no newer than the one before'; Workload = 'session-capture'; Change = { param($r) $r.SessionSnapshots[4].snapshot_at_unix_ms = $r.SessionSnapshots[3].snapshot_at_unix_ms } }
        @{ Name = 'a counted snapshot without its times'; Workload = 'session-capture'; Change = { param($r) $r.SessionSnapshots = @($r.SessionSnapshots | Select-Object -First 9) } }
        @{ Name = 'a halved session capture, 1,858 lines (Sol, round 2: the formatter''s retry)'; Workload = 'session-capture'; Change = { param($r) $r.SessionSnapshots[6].lines = 1858; $r.SessionSnapshots[6].fixture_lines = 1856 } }
        @{ Name = 'a checkpoint of the right length that is not the fixture (Opus, round 3)'; Workload = 'session-capture'; Change = { param($r) $r.SessionSnapshots[2].fixture_lines = 100 } }
        @{ Name = 'a UIA document of the history rows alone, 285 lines (Sol, round 2)'; Workload = 'uia-walk'; Change = { param($r) $r.Uia.walked_lines = 285 } }
        @{ Name = 'a UIA walk that never ended'; Workload = 'uia-walk'; Change = { param($r) $r.Uia.walk_ended = $false } }
        @{ Name = 'the in-box conhost'; Workload = 'fixed'; Change = { param($r) $r.Transport = 'inbox' } }
        @{ Name = 'default config files left on (Sol, round 3)'; Workload = 'uia-walk'; Change = { param($r) $r.LaunchConfigDefaultFiles = $true } }
        @{ Name = 'no generated config named'; Workload = 'fixed'; Change = { param($r) $r.LaunchConfigFile = $null } }
        @{ Name = 'a transport the log did not name'; Workload = 'tab-churn'; Change = { param($r) $r.Transport = $null } }
        @{ Name = 'a conpty.dll not the build''s'; Workload = 'scrollback-default'; Change = { param($r) $r.ConptyDllSHA256 = 'ab' } }
        @{ Name = 'no OpenConsole.exe digest'; Workload = 'fixed'; Change = { param($r) $r.OpenConsoleSHA256 = $null; $r.PrefixOpenConsoleSHA256 = $null } }
        @{ Name = 'an incomplete UIA walk'; Workload = 'uia-walk'; Change = { param($r) $r.Uia.walk_complete = $false } }
        @{ Name = 'an older schema'; Workload = 'fixed'; Change = { param($r) $r.Schema = 1 } }
    )
    # Self-validation cannot tell a complete scrollback-default record
    # from the wrong response to a UIA request. Both plan four blocks.
    $outer = $workingSetAst.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-WorkingSetOuterRun' }, $false)
    $binding = @($outer.Body.EndBlock.Statements | Where-Object {
        $_ -is [Management.Automation.Language.IfStatementAst] -and $_.Clauses[0].Item1.Extent.Text -ceq '$null -ne $record'
    })
    if ($binding.Count -ne 1) { throw 'Missing the outer working-set request check.' }
    $checkRequest = [scriptblock]::Create($binding[0].Extent.Text)
    $copy = $repoRoot
    $ScrollbackMaxBytes = 1073741824
    foreach ($fault in 'none', 'workload', 'record limit', 'launch limit', 'blocks', 'config', 'max', 'max limit') {
        $Workload = if ($fault -like 'max*') { 'scrollback-max' } else { 'scrollback-default' }
        $record = New-WorkingSetRecord $Workload
        $record.LaunchConfigFile = Join-Path $copy 'config.ghostty'
        $record | Add-Member LaunchScrollbackLimit $record.ScrollbackLimitBytes
        switch ($fault) {
            'workload' { $Workload = 'uia-walk' }
            'record limit' { $record.ScrollbackLimitBytes++ }
            'launch limit' { $record.LaunchScrollbackLimit++ }
            'blocks' { $record.BlocksPlanned++ }
            'config' { $record.LaunchConfigFile = Join-Path $copy 'other.ghostty' }
            'max limit' { $record.LaunchScrollbackLimit = 10000000 }
        }
        $failed = @()
        . $checkRequest
        if ($failed.Count -ne [int]($fault -notin 'none','max')) { throw "Wrong working-set request verdict for $fault." }
    }
    foreach ($control in $controls) {
        $record = New-WorkingSetRecord $control.Workload
        & $control.Change $record
        if (@(Get-WorkingSetRecordProblems $record).Count -eq 0) { throw "The record verdict accepted $($control.Name)." }
    }
}

} finally {
    foreach ($name in $savedScriptVars.Keys) {
        if ($savedScriptVars[$name].Existed) { Set-Variable -Scope Script -Name $name -Value $savedScriptVars[$name].Value }
        else { Remove-Variable -Scope Script -Name $name -ErrorAction SilentlyContinue }
    }
}

# The native layer: the harness's Add-Type source, compiled here under another class name, must give the SDK's x64
# layout string the harness checks at run time (psapi.h PROCESS_MEMORY_COUNTERS_EX2, processthreadsapi.h
# STARTUPINFOW and STARTUPINFOEXW, winnt.h JOBOBJECT_EXTENDED_LIMIT_INFORMATION, tlhelp32.h PROCESSENTRY32W,
# consoleapi2.h CONSOLE_SCREEN_BUFFER_INFO with COORD and SMALL_RECT).
$nativeSource = @($workingSetAst.FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'public static class WorkingSetNative' }, $true))
if ($nativeSource.Count -ne 1) { throw 'The working-set harness must hold one WorkingSetNative source.' }
$layoutWanted = [regex]::Match($workingSetText, "\`$script:SdkLayout = '([^']+)'").Groups[1].Value
if (-not (Test-WorkingSetOrdinal $layoutWanted 'MemoryCounters=96 peakWorkingSet@8 workingSet@16 privateUsage@72 sharedCommit@88 Startup=104 desktop@16 flags@60 show@64 output@88 error@96 StartupEx=112 attributes@104 JobLimits=144 limitFlags@16 ProcessEntry=568 processId@8 heapId@16 parentProcessId@32 exeFile@44 ScreenBufferInfo=22 cursor@4 wAttributes@8 window@10 maxWindow@18 Coord=4 SmallRect=8')) {
    throw 'The working-set harness''s SDK layout string changed.'
}
$contractClass = 'WorkingSetNativeContract' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Add-Type -TypeDefinition ($nativeSource[0].Value.Replace('public static class WorkingSetNative', "public static class $contractClass"))
$layoutActual = ($contractClass -as [type])::Layout()
if (-not (Test-WorkingSetOrdinal $layoutActual $layoutWanted)) { throw "The working-set native layer's layout is $layoutActual, not the SDK's." }

# The launch desktop at run time (Opus, round 2): the compiled native layer refuses a child on any desktop but the
# caller's own and on Default or the input desktop, and the driver on the caller's own desktop, Default or the input
# desktop. Every call names an executable that does not exist, so a missing refusal fails with CreateProcess and
# still starts nothing. Where this process has no readable desktop (a service session), the case is skipped.
$desktopProbe = $contractClass -as [type]
$ownDesktop = $null
try { $ownDesktop = $desktopProbe::CurrentDesktopName() } catch { $ownDesktop = $null }
if ($null -ne $ownDesktop) {
    $launchDir = Join-Path ([IO.Path]::GetTempPath()) ('ws-launch-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($launchDir)
    try {
        $missingExe = Join-Path $launchDir 'missing.exe'
        $launchLog = Join-Path $launchDir 'launch.log'
        function Get-LaunchRefusal([scriptblock] $Call) { try { & $Call; return 'launched' } catch { return $_.Exception.Message } }
        $foreign = 'WinSta0\ws-contract-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $got = Get-LaunchRefusal { $desktopProbe::Spawn($missingExe, '"x"', $launchDir, $foreign, $launchLog, $true) }
        if (-not $got.Contains("A child must start on the caller's own desktop")) { throw "Spawn did not refuse another desktop (got: $got)." }
        $got = Get-LaunchRefusal { $desktopProbe::Spawn($missingExe, '"x"', $launchDir, 'WinSta0\Default', $launchLog, $true) }
        if (-not ($got.Contains("A child must start on the caller's own desktop") -or $got.Contains('A child must not start on Default or the input desktop'))) { throw "Spawn did not refuse Default (got: $got)." }
        $got = Get-LaunchRefusal { $desktopProbe::LaunchDriver($missingExe, '"x"', $launchDir, 'WinSta0\Default', [IntPtr]::Zero) }
        if (-not $got.Contains('The driver must start on a private desktop')) { throw "LaunchDriver did not refuse Default (got: $got)." }
        $got = Get-LaunchRefusal { $desktopProbe::LaunchDriver($missingExe, '"x"', $launchDir, "WinSta0\$ownDesktop", [IntPtr]::Zero) }
        if (-not $got.Contains('The driver must start on a private desktop')) { throw "LaunchDriver did not refuse the caller's own desktop (got: $got)." }
        # The control: a private desktop's name passes the check and reaches CreateProcess, which fails on the
        # missing executable (when the input desktop cannot be read, LaunchDriver refuses that too).
        $got = Get-LaunchRefusal { $desktopProbe::LaunchDriver($missingExe, '"x"', $launchDir, $foreign, [IntPtr]::Zero) }
        $wantControl = if ($null -eq $desktopProbe::InputDesktopName()) { 'The driver must start on a private desktop' } else { 'CreateProcess failed' }
        if (-not $got.Contains($wantControl)) { throw "LaunchDriver's desktop check refused a private desktop, or launched (got: $got)." }
    } finally { [IO.Directory]::Delete($launchDir, $true) }
    $desktopCase = 'launch-desktop (Spawn: foreign, Default; LaunchDriver: Default, own; control: private)'
} else { $desktopCase = 'launch-desktop skipped (no readable desktop)' }
Write-Host "Working-set harness contract: $workingSetMutations rules, each with a rejected mutation; native layout $layoutActual; $desktopCase"
