# Frame pacing under the per-copy rules: test/windows/bench-frame-pacing.ps1 measures bench-windows.ps1's
# frame_time_p95_ms with a fresh portable copy of the receipt-bound measurement build per run. With -Visible it installs
# system-wide input hooks, takes the foreground and sends input on the real desktop, so its limits are checked here:
# what it may do (patterns over its code with the comments removed, each with a mutation that must fail it); its hook
# and foreground members, pinned one by one; its config, visible-run refusal, foreground lock, input gate and input
# watch, run on synthetic inputs and stand-ins; the outer half's supervision; and its native layer's struct layout,
# desktop rules and owned job (compiled). No noctty is started: the launch cases name an executable that does not
# exist, and the owned-job case runs System32's cmd.exe /D /C exit 0 on a private desktop of its own.
$framePacingScript = Join-Path $repoRoot 'test\windows\bench-frame-pacing.ps1'
# Ordinal string equality for every comparison of config, argv, path and source text here.
function Test-FramePacingOrdinal([string] $A, [string] $B) { return [string]::Equals($A, $B, [StringComparison]::Ordinal) }

function Get-FramePacingCodeText([string] $Path) {
    $text = Get-Content -LiteralPath $Path -Raw
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw "A frame-pacing source does not parse: $Path" }
    $builder = [Text.StringBuilder]::new($text)
    foreach ($token in @($tokens | Where-Object { $_.Kind -eq 'Comment' } | Sort-Object { $_.Extent.StartOffset } -Descending)) {
        [void]$builder.Remove($token.Extent.StartOffset, $token.Extent.EndOffset - $token.Extent.StartOffset)
    }
    return $builder.ToString()
}
$framePacingText = Get-FramePacingCodeText $framePacingScript

$framePacingRules = @(
    # --- admission, the copy and what the driver may launch
    @{
        Description = 'the outer half admits only the receipt-bound measurement build and refuses an inherited NOCTTY_ or GHOSTTY_ variable before it creates anything'
        Pattern = '(?s)function Invoke-FramePacingOuter \{\s+\$build = Get-WorkingSetMeasureBuild \$MeasureRepo\s+\$inherited = @\(\[Environment\]::GetEnvironmentVariables\(''Process''\)\.Keys [^\r\n]+\s+if \(\$inherited\.Count -ne 0\) \{ throw .*?\[void\]\(New-Item -ItemType Directory -Path \$root\)'
        Mutation = @('if ($inherited.Count -ne 0) { throw "This environment', 'if ($inherited.Count -lt 0) { throw "This environment')
    }
    @{
        Description = 'each run copies the build without noctty.ico, checks the copied app and CLI against the receipt, then marks it portable'
        Pattern = '(?s)function Invoke-FramePacingOuterRun\(\$build, \[string\] \$Run, \[long\] \$QuietSince, \[string\] \$WatchEvent, \[long\] \$LockNeededMs, \[long\] \$InputMarker\) \{\s+\$stagingClock = \[Diagnostics\.Stopwatch\]::StartNew\(\).*?Where-Object \{ \$_\.Name -notin @\(''noctty\.ico'', ''crash'', ''ghostty''\) \}.*?if \(Test-Path -LiteralPath \(Join-Path \$copy ''noctty\.ico''\)\) \{ throw [^\r\n]+\}\s+if \(-not \(Test-WorkingSetCopy \$copy \$build\)\) \{ throw [^\r\n]+\}\s+\[IO\.File\]::WriteAllText\(\(Join-Path \$copy ''noctty\.portable''\), ''''\)'
        Mutation = @('if (-not (Test-WorkingSetCopy $copy $build)) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the copy leaves noctty.ico behind'
        Pattern = 'Where-Object \{ \$_\.Name -notin @\(''noctty\.ico'', ''crash'', ''ghostty''\) \}'
        Mutation = @("@('noctty.ico', 'crash', 'ghostty')", "@('crash', 'ghostty')")
    }
    @{
        Description = 'the driver is given the staged copy, never the build itself'
        Pattern = '(?s)\$line = ''"\{0\}" -NoProfile -NonInteractive -File "\{1\}" -Driver -MeasureRepo "\{2\}" -Bin "\{3\}" -Run "\{4\}"[^\r\n]*'' -f `\s+\$pwsh, \$PSCommandPath, \$build\.Repo, \$copy, \$Run,'
        Mutation = @('$build.Repo, $copy, $Run,', '$build.Repo, $source, $Run,')
    }
    @{
        Description = 'the driver starts with LOCALAPPDATA, APPDATA, TEMP and TMP inside the run, in the owned job, on the run''s desktop'
        Pattern = '(?s)\$job = \[FramePacingNative\]::CreateRunJob\(\)\s+\$env:LOCALAPPDATA = Join-Path \$Run ''localappdata''; \$env:APPDATA = Join-Path \$Run ''appdata''\s+\$env:TEMP = Join-Path \$Run ''temp''; \$env:TMP = \$env:TEMP\s+.*?\$pi = \[FramePacingNative\]::LaunchDriver\(\$pwsh, \$line, \$Run, "WinSta0\\\$desktopName", \$job, \[bool\]\$Visible\)'
        Mutation = @("`$env:TEMP = Join-Path `$Run 'temp'", "`$env:TEMP = `$saved['TEMP']")
    }
    @{
        Description = 'the driver re-proves its isolation before it starts anything: its desktop (a dry run''s private one, neither Default nor the input desktop; a visible run''s Default while it is the input desktop), a job, and the four directories inside the run'
        Pattern = '(?s)\$own = \[FramePacingNative\]::CurrentDesktopName\(\)\s+\$inputDesktop = \[FramePacingNative\]::InputDesktopName\(\)\s+if \(-not \[string\]::Equals\(\$own, \$DesktopName, \[StringComparison\]::Ordinal\)\) \{ throw [^\r\n]+\}\s+if \(\$null -eq \$inputDesktop\) \{ throw [^\r\n]+\}\s+if \(\$Visible\) \{\s+if \(-not \[string\]::Equals\(\$own, ''Default'', \[StringComparison\]::OrdinalIgnoreCase\) -or -not \[string\]::Equals\(\$inputDesktop, ''Default'', \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw [^\r\n]+\}\s+\} else \{\s+if \(-not \$own\.StartsWith\(''noctty-fp-'', \[StringComparison\]::Ordinal\)\) \{ throw [^\r\n]+\}\s+if \(\[string\]::Equals\(\$own, ''Default'', \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw [^\r\n]+\}\s+if \(\[string\]::Equals\(\$own, \$inputDesktop, \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw [^\r\n]+\}\s+\}\s+if \(-not \[FramePacingNative\]::InJob\(\)\) \{ throw [^\r\n]+\}.*?foreach \(\$name in @\(''LOCALAPPDATA'', ''APPDATA'', ''TEMP'', ''TMP''\)\) \{.*?StartsWith\(\$runPrefix, \[StringComparison\]::OrdinalIgnoreCase\)\) \{\s+throw '
        Mutation = @("if (-not [FramePacingNative]::InJob()) { throw 'The driver is in no job.' }", '')
    }
    @{
        Description = 'a dry run''s driver refuses the input desktop'
        Pattern = '(?s)\} else \{\s+if \(-not \$own\.StartsWith\(''noctty-fp-'', \[StringComparison\]::Ordinal\)\) \{ throw [^\r\n]+\}\s+if \(\[string\]::Equals\(\$own, ''Default'', \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw [^\r\n]+\}\s+if \(\[string\]::Equals\(\$own, \$inputDesktop, \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw '
        Mutation = @("if ([string]::Equals(`$own, `$inputDesktop, [StringComparison]::OrdinalIgnoreCase)) { throw 'The driver is on the input desktop.' }", '')
    }
    @{
        Description = 'the driver refuses any inherited NOCTTY_ or GHOSTTY_ variable (NOCTTY_CONPTY among them), so the copy''s only ones are the four it sets'
        Pattern = '\$inherited = @\(\[Environment\]::GetEnvironmentVariables\(''Process''\)\.Keys \| Where-Object \{ \(\[string\]\$_\)\.StartsWith\(''NOCTTY_'', \[StringComparison\]::OrdinalIgnoreCase\) -or \(\[string\]\$_\)\.StartsWith\(''GHOSTTY_'', \[StringComparison\]::OrdinalIgnoreCase\) \}\)\s+if \(\$inherited\.Count -ne 0\) \{ throw "The driver inherited'
        Mutation = @('if ($inherited.Count -ne 0) { throw "The driver inherited', 'if ($inherited.Count -lt 0) { throw "The driver inherited')
    }
    @{
        Description = 'the driver launches only the staged copy: the run''s copy directory, the portable marker, no noctty.ico, the config byte for byte, the receipt''s bytes'
        Pattern = '(?s)if \(-not \[string\]::Equals\(\[IO\.Path\]::GetFullPath\(\$Bin\)\.TrimEnd\(''\\''\), \(Join-Path \$runPrefix ''copy''\), \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw .*?noctty\.portable.*?noctty\.ico.*?if \(-not \(Test-FramePacingConfigBytes \$configPath \$Run\)\) \{ throw .*?\$build = Get-WorkingSetMeasureBuild \$MeasureRepo\s+if \(-not \(Test-WorkingSetCopy \$Bin \$build\)\) \{ throw '
        Mutation = @('if (-not (Test-FramePacingConfigBytes $configPath $Run)) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the copy''s config sets exactly one command, System32''s cmd.exe with /D, and no initial-command'
        Pattern = '\$configCommands = @\(\[IO\.File\]::ReadAllLines\(\$configPath\) \| Where-Object \{ \$_ -match ''\^\\s\*\(initial-\)\?command\\s\*='' \}\)\s+\$cmdPath = Join-Path \(\[Environment\]::GetFolderPath\(''System''\)\) ''cmd\.exe''\s+if \(\$configCommands\.Count -ne 1 -or -not \[string\]::Equals\(\$configCommands\[0\], "command = direct:\$cmdPath /D", \[StringComparison\]::Ordinal\)\) \{ throw'
        Mutation = @('if ($configCommands.Count -ne 1 -or', 'if ($configCommands.Count -lt 1 -or')
    }
    @{
        Description = 'a staged copy holding a legacy config is refused'
        Pattern = '\$stray = @\(Get-WorkingSetStrayConfigs \$Bin\); if \(\$stray\.Count -gt 0\) \{ throw '
        Mutation = @('if ($stray.Count -gt 0) { throw', 'if ($stray.Count -lt 0) { throw')
    }
    # --- the visible part
    @{
        Description = 'the driver evaluates the visible part''s preconditions on its own session before any launch: a dry run must be refused, a visible run must not be'
        Pattern = '(?s)\$facts = Get-FramePacingSessionFacts \$QuietSinceTick \$ForegroundLockNeededMs [^\r\n]+\s+\$record\.Composition = \$facts\.Composition\s+\$record\.NotificationState = \$facts\.NotificationState\s+\$record\.ForegroundLockTimeoutMs = \$facts\.ForegroundLockTimeoutMs\s+\$record\.VisibleRefusal = Get-FramePacingVisibleRefusal \$facts\s+if \(\$Visible -and \$record\.VisibleRefusal\) \{ throw [^\r\n]+\}\s+if \(-not \$Visible -and -not \$record\.VisibleRefusal\) \{ throw [^\r\n]+\}.*?Assert-Quiet ''\+version''\s+\$check = \[FramePacingNative\]::Spawn\('
        Mutation = @('if (-not $Visible -and -not $record.VisibleRefusal) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'a visible run whose preconditions fail on the driver''s session launches nothing, not even +version'
        Pattern = '(?s)\$record\.VisibleRefusal = Get-FramePacingVisibleRefusal \$facts\s+if \(\$Visible -and \$record\.VisibleRefusal\) \{ throw "INCONCLUSIVE: [^\r\n]+\}.*?\$check = \[FramePacingNative\]::Spawn\('
        Mutation = @('if ($Visible -and $record.VisibleRefusal) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the outer half refuses -Visible off an unlocked, composed, local, idle Default before it creates anything, keeps the tick it saw idle, its idle time and a clock from then, and draws the series'' marker'
        Pattern = '(?s)\$quietSince = \[long\]-1\s+\$watchEvent = \$null\s+\$lockNeeded = \[long\]-1\s+\$inputMarker = \[long\]0\s+\$admissionIdleMs = \[long\]-1\s+\$seriesClock = \[Diagnostics\.Stopwatch\]::StartNew\(\)\s+\$harnessSha256 = Get-FramePacingLoadedHarnessSha256\s+if \(\$Visible\) \{\s+\$facts = Get-FramePacingSessionFacts -1 -1 \$null\s+\$lockNeeded = Get-FramePacingLockNeedMs \$facts\.IdleMs \$facts\.MinIdleMs \$Runs\s+\$facts\.ForegroundLockNeededMs = \$lockNeeded\s+Write-Host [^\r\n]+\s+\$refusal = Get-FramePacingVisibleRefusal \$facts\s+if \(\$refusal\) \{ throw [^\r\n]+\}\s+\$quietSince = \[long\]\$facts\.LastInputTick\s+\$admissionIdleMs = \[long\]\$facts\.IdleMs\s+\$seriesClock\.Restart\(\)\s+\$watchEvent = [^\r\n]+\s+\$inputMarker = New-FramePacingInputMarker\s+\}.*?\[void\]\(New-Item -ItemType Directory -Path \$root\)'
        Mutation = @('if ($refusal) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the series'' marker is random, nonzero (Opus on #741: a zero extra info must never match) and within 31 bits (UNLOCK-HOOK-01: an injected mouse event''s extra info reaches the hook with only its low 32 bits)'
        Pattern = 'function New-FramePacingInputMarker \{\s+\$bytes = \[byte\[\]\]::new\(4\)\s+do \{ \[Security\.Cryptography\.RandomNumberGenerator\]::Fill\(\$bytes\); \$marker = \[long\]\(\[BitConverter\]::ToUInt32\(\$bytes, 0\) -band 0x7FFFFFFF\) \} while \(\$marker -eq 0\)\s+return \$marker\s+\}'
        Mutation = @(' } while ($marker -eq 0)', ' } while ($false)')
    }
    @{
        Description = 'the visible series'' input watch starts before anything is staged, with the series'' marker, refuses the series when the hooks do not install, checks the series'' first run, and is stopped whenever the series may have started it, a refused start included (the lead, Sol and CodeRabbit on #741)'
        Pattern = '(?s)if \(\$Visible\) \{\s+\[FramePacingNative\]::ResetWatchCounts\(\)\s+Start-FramePacingInputWatch \{ param\(\[string\] \$Name\) \[FramePacingNative\]::StartWatch\(\$Name, 5000, \[IntPtr\]\$inputMarker\) \} \$watchEvent\s+\$break = Test-FramePacingInputGate \(New-FramePacingOuterPort\) [^\r\n]+\s+if \(\$break\) \{ throw [^\r\n]+\}\s+\}.*?\[void\]\(New-Item -ItemType Directory -Path \$root\).*?finally \{\s+if \(\$Visible -and -not \[FramePacingNative\]::StopWatch\(\)\) \{ Write-Host [^\r\n]+\}'
        Mutation = @('if ($Visible -and -not [FramePacingNative]::StopWatch()) {', 'if ($false) {')
    }
    @{
        Description = 'a hook that fails to install refuses -Visible, with no fallback to the tick alone'
        Pattern = 'function Start-FramePacingInputWatch\(\[scriptblock\] \$Start, \[string\] \$EventName\) \{\s+if \(-not \(& \$Start \$EventName\)\) \{ throw ''-Visible is refused: [^\r\n]+\}\s+\}'
        Mutation = @('if (-not (& $Start $EventName)) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the outer half''s gate runs before the series'' first run'
        Pattern = '(?s)\[FramePacingNative\]::StartWatch\(\$Name, 5000, \[IntPtr\]\$inputMarker\) \} \$watchEvent\s+\$break = Test-FramePacingInputGate \(New-FramePacingOuterPort\) [^\r\n]+\s+if \(\$break\) \{ throw "-Visible is refused: \$break\." \}'
        Mutation = @('if ($break) { throw "-Visible is refused: $break." }', '')
    }
    @{
        Description = 'a visible driver opens the series'' three watches before anything is launched, and starts nothing without them or the marker; every handle is set before the try that closes it (Greptile and CodeRabbit on #741)'
        Pattern = '(?s)\$process = \[IntPtr\]::Zero\s+\$watch = \[IntPtr\]::Zero\s+\$mouseWatch = \[IntPtr\]::Zero\s+\$keyWatch = \[IntPtr\]::Zero\s+try \{.*?\$desktopPath = "WinSta0\\\$DesktopName"\s+if \(\$Visible\) \{\s+if \(\[string\]::IsNullOrEmpty\(\$InputWatchEvent\)\) \{ throw [^\r\n]+\}\s+\$watch = \[FramePacingNative\]::OpenWatch\(\$InputWatchEvent\)\s+if \(\$watch -eq \[IntPtr\]::Zero\) \{ throw [^\r\n]+\}\s+\$mouseWatch = \[FramePacingNative\]::OpenMouseWatch\(\$InputWatchEvent\)\s+\$keyWatch = \[FramePacingNative\]::OpenKeyWatch\(\$InputWatchEvent\)\s+if \(\$mouseWatch -eq \[IntPtr\]::Zero -or \$keyWatch -eq \[IntPtr\]::Zero\) \{ throw [^\r\n]+\}\s+if \(\$InputMarker -eq 0\) \{ throw [^\r\n]+\}\s+\}\s+\$port = New-FramePacingPort \$watch \$mouseWatch \$keyWatch \$InputMarker.*?Assert-Quiet ''\+version'''
        Mutation = @("if (`$watch -eq [IntPtr]::Zero) { throw 'The visible driver cannot open", "if (`$false) { throw 'The visible driver cannot open")
    }
    @{
        Description = 'a visible driver that cannot open the marked-input watches, or has no marker, starts nothing (CodeRabbit, Opus and the lead on #741)'
        Pattern = 'if \(\$mouseWatch -eq \[IntPtr\]::Zero -or \$keyWatch -eq \[IntPtr\]::Zero\) \{ throw ''The visible driver cannot open the series'''' marked-input watches; it starts nothing\.'' \}\s+if \(\$InputMarker -eq 0\) \{ throw '
        Mutation = @('if ($mouseWatch -eq [IntPtr]::Zero -or $keyWatch -eq [IntPtr]::Zero) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the driver''s port hands the native foreground the watch, the mouse watch and the marker, and the native key probe the watch, the key watch and the marker'
        Pattern = '(?s)\$outcome = \[FramePacingNative\]::Foreground\(\$HostWindow, \$OwnerPid, \$BoundMs, \$ExpectedTick, \$this\.Watch, \$this\.MouseWatch, \[IntPtr\]\$this\.Marker, \[ref\]\$unlock\).*?\$outcome = \[FramePacingNative\]::KeyProbe\(\$HostWindow, \$OwnerPid, \$BoundMs, \$ExpectedTick, \$this\.Watch, \$this\.KeyWatch, \[IntPtr\]\$this\.Marker, \[ref\]\$tick\)'
        Mutation = @('$this.MouseWatch, [IntPtr]$this.Marker, [ref]$unlock', '$this.MouseWatch, [IntPtr]::Zero, [ref]$unlock')
    }
    @{
        Description = 'a mouse hook that never saw the harness''s own unlock, or a keyboard hook that never saw its key probe, refuses the run outright, never only inconclusive (CodeRabbit and the lead on #741)'
        Pattern = '(?s)\$script:MouseHookMissed = ''The input watch''''s mouse hook did not see the harness''''s own unlock[^\r\n]+\s+\$script:KeyHookMissed = ''The input watch''''s keyboard hook did not see the harness''''s own key probe[^\r\n]+.*?if \(\[string\]::Equals\(\[string\]\$result\.Outcome, ''unlock-not-seen-by-hook'', \[StringComparison\]::Ordinal\)\) \{ throw \$script:MouseHookMissed \}\s+return \[string\]\$result\.Outcome.*?if \(\[string\]::Equals\(\[string\]\$result\.Outcome, ''key-probe-not-seen-by-hook'', \[StringComparison\]::Ordinal\)\) \{ throw \$script:KeyHookMissed \}\s+return \[string\]\$result\.Outcome'
        Mutation = @("if ([string]::Equals([string]`$result.Outcome, 'key-probe-not-seen-by-hook', [StringComparison]::Ordinal)) { throw", "if (`$false) { throw")
    }
    @{
        Description = 'the keyboard probe runs behind the gate, with the tick the run expects, and its own tick becomes the one the run expects (the lead on #741)'
        Pattern = 'function Invoke-FramePacingKeyProbe\(\$Port, \$Ticks, \[IntPtr\] \$HostWindow, \[int\] \$NocttyPid\) \{\s+Assert-FramePacingInputGate \$Port \$Ticks ''the keyboard probe''\s+\$result = \$Port\.KeyProbe\(\$HostWindow, \$NocttyPid, \$script:ForegroundBoundMs, \[long\]\$Ticks\.Unlock\)\s+if \(\[long\]\$result\.ProbeTick -ge 0\) \{ \$Ticks\.Unlock = \[long\]\$result\.ProbeTick \}'
        Mutation = @("Assert-FramePacingInputGate `$Port `$Ticks 'the keyboard probe'", '')
    }
    @{
        Description = 'the outer half''s gate runs before each visible driver''s launch, and a break, a staging overrun or a job closed on real input is inconclusive when it is the run''s only problem (CodeRabbit, Opus and Sol on #741)'
        Pattern = '(?s)if \(\$Visible -and -not \$notLaunched\) \{\s+\$notLaunched = Test-FramePacingInputGate \(New-FramePacingOuterPort\) [^\r\n]+\s+\}\s+if \(\$notLaunched\) \{ throw "INCONCLUSIVE: \$notLaunched\." \}\s+\$pi = \[FramePacingNative\]::LaunchDriver\(.*?\$stop = if \(\$notLaunched\) \{ [^\r\n]+ \} elseif \(\$inputStopped\) \{ \$inputStopped \} else \{ \$null \}\s+\$stopFailure = Get-FramePacingInputStop \$guardFailures \$outerFailures \$\(if \(\$notLaunched\) \{ \$outerError \} else \{ \$null \}\) \$stop \(Test-FramePacingHookMissed \$driverError\)\s+if \(\$stopFailure\) \{ \$status = ''inconclusive''; \$outerFailures = @\(\$stopFailure\); \$problems = @\(\) \}'
        Mutation = @('if ($notLaunched) { throw "INCONCLUSIVE: $notLaunched." }', '')
    }
    @{
        Description = 'the clipboard reading is the shared guard''s own samples and verdict, a 0/0 reading unobservable, never held, with no second reading (Opus on #741, round 9; Sol on #744: a resample as the control)'
        Pattern = '(?s)ClipboardSequenceBefore = \$stateGuard\.ClipboardBefore; ClipboardSequenceAfter = \$\(if \(\$null -ne \$stateGuard\.PSObject\.Properties\[''ClipboardAfter''\]\) \{ \$stateGuard\.ClipboardAfter \} else \{ \$null \}\)\s+ClipboardObservable = \$\(if \(\$null -ne \$stateGuard\.PSObject\.Properties\[''ClipboardObservable''\]\) \{ \[bool\]\$stateGuard\.ClipboardObservable \} else \{ \$false \}\).*?Write-Host \(Format-InteractiveWin11ClipboardReading \$guards\.ClipboardSequenceBefore \$guards\.ClipboardSequenceAfter\)'
        Mutation = @('ClipboardSequenceAfter = $(if ($null -ne $stateGuard.PSObject.Properties[''ClipboardAfter'']) { $stateGuard.ClipboardAfter } else { $null })', 'ClipboardSequenceAfter = [HiddenLocal]::GetClipboardSequenceNumber()')
    }
    @{
        Description = 'the outer half supervises the driver through SuperviseDriver, which terminates the run''s job the moment it sees the real-input latch; only comments come before the job''s cleanup, so no grace or wait on the driver precedes the close, and LatchToKillMs runs from the observation until StopOwnedJob has seen no process left and closed the handle (the lead, Sol and Opus on #741, rounds 5 and 6)'
        Pattern = '(?s)while \(\$true\) \{\s+\[long\]\$observed = 0; \[long\]\$closed = 0\s+\$state = \[FramePacingNative\]::SuperviseDriver\(\$pi\.process, \$job, 1000, \[ref\]\$observed, \[ref\]\$closed\)\s+if \(\$state -eq 1 -or \$state -eq 2\) \{\s+if \(\$state -eq 2\) \{ \$cleanup = ''[^''\r\n]+'' \}\s+try \{ \$ownedProcesses = \[HiddenLocal\]::StopOwnedJob\(\$job\); if \(\$state -eq 1 -and \$frequency -gt 0\) \{ \$latchToKillMs = \[Math\]::Round\(\(\[FramePacingNative\]::PerformanceCounter\(\) - \$observed\) \* 1000\.0 / \$frequency, 3\) \} \} catch \{ if \(-not \$cleanup\) \{ \$cleanup = \$_\.Exception\.Message \} \} finally \{ \$job = \[IntPtr\]::Zero \}\s+\[void\]\[HiddenLocal\]::WaitForSingleObject\(\$pi\.process, 5000\)\s+break\s+\}\s+if \(\$state -eq 0\) \{ break \}\s+if \(\$state -ne 0x102\) \{ throw ''The wait on the driver failed\.'' \}'
        Mutation = @('if ($state -eq 1 -or $state -eq 2) {', 'if ($state -eq 2) {')
    }
    @{
        Description = 'after the driver, real input stops the run whatever the driver''s exit says: the supervision''s state and the hooks'' real-input count, read once the job''s cleanup is done (the lead on #741, round 5)'
        Pattern = '(?s)if \(\$desktop -ne \[IntPtr\]::Zero\) \{ \[void\]\[HiddenLocal\]::CloseDesktop\(\$desktop\) \}\s+\}\s+\$inputStopped = Get-FramePacingSupervisionStop \$state \$\(if \(\$Visible\) \{ \[FramePacingNative\]::RealInputs\(\) \} else \{ \[long\]0 \}\)\s+\$sessionAfter = Get-Metadata \$sessionPath.*?OwnedJobCleanup = \$cleanup; DriverExit = \$driverExit; LatchToKillMs = \$latchToKillMs.*?\$stop = if \(\$notLaunched\) \{ [^\r\n]+ \} elseif \(\$inputStopped\) \{ \$inputStopped \} else \{ \$null \}'
        Mutation = @('Get-FramePacingSupervisionStop $state $(if ($Visible) { [FramePacingNative]::RealInputs() } else { [long]0 })', 'Get-FramePacingSupervisionStop $state ([long]0)')
    }
    @{
        Description = 'a visible driver reads the foreground lock again right before the copy''s launch, after +version''s wait, and launches nothing when it would not outlast the series (Sol on #741, round 5)'
        Pattern = '(?s)Wait-FramePacingProcess \$check\.process 60000 ''\+version''.*?if \(\$Visible\) \{\s+\$record\.ForegroundLockTimeoutAtLaunchMs = \[FramePacingNative\]::ForegroundLockTimeout\(\)\s+\$lockShortfall = Get-FramePacingLockShortfall \$record\.ForegroundLockTimeoutAtLaunchMs \$ForegroundLockNeededMs\s+if \(\$lockShortfall\) \{ throw "INCONCLUSIVE: right before the copy''s launch, [^\r\n]+\}\s+\}\s+\$tracePath = Join-Path \$Run ''render-trace\.json'''
        Mutation = @('if ($lockShortfall) { throw "INCONCLUSIVE: right before', 'if ($false) { throw "INCONCLUSIVE: right before')
    }
    @{
        Description = 'only a visible run takes the foreground, through the input gate, then the gate again and the keyboard probe; a dry run records it as skipped and measures the probe''s effect on cmd instead'
        Pattern = '(?s)if \(\$Visible\) \{\s+if \(\$record\.DisplayPowerBefore -ne \$script:DisplayOn\) \{ throw "INCONCLUSIVE: [^\r\n]+\}.*?\$record\.Foreground = Invoke-FramePacingForeground \$port \$record\.InputTicks \$hostWindow \$nocttyPid.*?Assert-Quiet ''the copy in front''\s+\$record\.KeyProbe = Invoke-FramePacingKeyProbe \$port \$record\.InputTicks \$hostWindow \$nocttyPid.*?\} else \{\s+\$record\.Foreground = ''skipped'''
        Mutation = @("Assert-Quiet 'the copy in front'", '')
    }
    @{
        Description = 'a visible run takes the foreground only with the display on and no screen saver; a copy already in front is allowed only when no window held the foreground before its launch (Opus on #741)'
        Pattern = 'if \(\$record\.DisplayPowerBefore -ne \$script:DisplayOn\) \{ throw "INCONCLUSIVE: [^\r\n]+\}\s+\$record\.ForegroundBeforeUnlock = \[FramePacingNative\]::IsForeground\(\$hostWindow\)\s+if \(\$record\.ForegroundBeforeUnlock\) \{\s+if \(\[string\]::Equals\(\[string\]\$record\.ForegroundBeforeLaunch, ''none'', \[StringComparison\]::Ordinal\)\) \{ \$record\.ForegroundTakenFromNone = \$true \}\s+else \{ throw ''INCONCLUSIVE: [^\r\n]+\}\s+\}\s+\$record\.ScreenSaverBeforeUnlock = \[FramePacingNative\]::ScreenSaverRunning\(\)\s+if \(\$record\.ScreenSaverBeforeUnlock -ne 0\) \{ throw "'
        Mutation = @('if ($record.DisplayPowerBefore -ne $script:DisplayOn) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'a visible run reads whether any window held the foreground right before the copy''s launch (Opus on #741)'
        Pattern = 'if \(\$Visible\) \{ \$record\.ForegroundBeforeLaunch = \$\(if \(\[FramePacingNative\]::AnyForeground\(\)\) \{ ''a window'' \} else \{ ''none'' \}\) \}\s+Assert-Quiet ''the copy''''s launch'''
        Mutation = @("else { 'none' }", "else { 'a window' }")
    }
    @{
        Description = 'a screen saver before the unlock stops the run before the foreground (Opus on #741)'
        Pattern = '\$record\.ScreenSaverBeforeUnlock = \[FramePacingNative\]::ScreenSaverRunning\(\)\s+if \(\$record\.ScreenSaverBeforeUnlock -ne 0\) \{ throw "INCONCLUSIVE: [^\r\n]+\}\s+\$record\.Foreground = Invoke-FramePacingForeground'
        Mutation = @('if ($record.ScreenSaverBeforeUnlock -ne 0) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'a minimized window is not a foreground (Opus on #741)'
        Pattern = 'if \(\[FramePacingNative\]::IsIconic\(\$hostWindow\)\) \{ \$record\.Foreground = ''minimized'' \}'
        Mutation = @("if ([FramePacingNative]::IsIconic(`$hostWindow)) { `$record.Foreground = 'minimized' }", '')
    }
    @{
        Description = 'a visible run whose foreground did not take is not measured'
        Pattern = 'if \(-not \[string\]::Equals\(\[string\]\$record\.Foreground, ''ok'', \[StringComparison\]::Ordinal\)\) \{ throw "INCONCLUSIVE: '
        Mutation = @("if (-not [string]::Equals([string]`$record.Foreground, 'ok', [StringComparison]::Ordinal)) { throw `"INCONCLUSIVE: ", "if (`$false) { throw `"INCONCLUSIVE: ")
    }
    @{
        Description = 'the foreground call is bounded: the window must be this copy''s, the watches and the marker must be given, not hung and answer WM_NULL first, and the calls run on a worker joined within the bound (VISIBLE-PACING-CERT-01 trap 1)'
        Pattern = '(?s)public static string Foreground\(IntPtr hwnd, int pid, int boundMs, long expectedTick, IntPtr watch, IntPtr mouseWatch, IntPtr marker, out long unlockTick\) \{\s+unlockTick = -1;\s+if \(Owner\(hwnd\) != pid\) return "not-this-copy";\s+if \(watch == IntPtr\.Zero \|\| mouseWatch == IntPtr\.Zero \|\| marker == IntPtr\.Zero\) return "no-input-watch";\s+if \(IsHungAppWindow\(hwnd\) \|\| !Responsive\(hwnd, \(uint\)boundMs\)\) return "hung";.*?worker\.IsBackground = true;\s+worker\.Start\(\);\s+if \(!worker\.Join\(boundMs\)\) \{ cancel\.Set\(\); return "timeout"; \}'
        Mutation = @('if (!worker.Join(boundMs)) { cancel.Set(); return "timeout"; }', 'worker.Join();')
    }
    @{
        Description = 'a timeout cancels the worker''s remaining steps: it reads the cancellation before its input and its foreground call, and stops (CodeRabbit and the lead on #741)'
        Pattern = '(?s)static string Halt\(ManualResetEvent cancel, IntPtr watch, string why\) \{\s+if \(cancel\.WaitOne\(0\)\) return "cancelled";\s+return RealInputSignalled\(watch\) \? why : null;\s+\}'
        Mutation = @('if (cancel.WaitOne(0)) return "cancelled";', '')
    }
    @{
        Description = 'the timeout sets the worker''s cancellation before the caller returns'
        Pattern = 'if \(!worker\.Join\(boundMs\)\) \{ cancel\.Set\(\); return "timeout"; \}'
        Mutation = @('{ cancel.Set(); return "timeout"; }', '{ return "timeout"; }')
    }
    @{
        Description = 'each worker acts on its own duplicates of its watch handles and closes them when it ends, so a caller that gave up on it may close its own (CodeRabbit and Sol on #741)'
        Pattern = '(?s)IntPtr real = DuplicateOwn\(watch\), mouse = DuplicateOwn\(mouseWatch\);\s+if \(real == IntPtr\.Zero \|\| mouse == IntPtr\.Zero\) \{ CloseOwn\(real\); CloseOwn\(mouse\); return "no-input-watch"; \}.*?\} finally \{ CloseOwn\(real\); CloseOwn\(mouse\); \}.*?IntPtr real = DuplicateOwn\(watch\), key = DuplicateOwn\(keyWatch\);\s+if \(real == IntPtr\.Zero \|\| key == IntPtr\.Zero\) \{ CloseOwn\(real\); CloseOwn\(key\); return "no-input-watch"; \}.*?\} finally \{ CloseOwn\(real\); CloseOwn\(key\); \}'
        Mutation = @('} finally { CloseOwn(real); CloseOwn(mouse); }', '} finally { }')
    }
    @{
        Description = 'the native foreground and key probe refuse to run without the series'' watches and marker'
        Pattern = 'if \(Owner\(hwnd\) != pid\) return "not-this-copy";\s+if \(watch == IntPtr\.Zero \|\| mouseWatch == IntPtr\.Zero \|\| marker == IntPtr\.Zero\) return "no-input-watch";(?s:.*?)if \(Owner\(hwnd\) != pid\) return "not-this-copy";\s+if \(watch == IntPtr\.Zero \|\| keyWatch == IntPtr\.Zero \|\| marker == IntPtr\.Zero\) return "no-input-watch";'
        Mutation = @(' || mouseWatch == IntPtr.Zero || marker == IntPtr.Zero) return "no-input-watch";', ') return "no-input-watch";')
    }
    @{
        Description = 'the foreground call refuses a hung or unresponsive window before any cross-thread call'
        Pattern = '(?s)public static string Foreground\(IntPtr hwnd, int pid, int boundMs, long expectedTick, IntPtr watch, IntPtr mouseWatch, IntPtr marker, out long unlockTick\) \{\s+unlockTick = -1;\s+if \(Owner\(hwnd\) != pid\) return "not-this-copy";\s+if \(watch == IntPtr\.Zero \|\| mouseWatch == IntPtr\.Zero \|\| marker == IntPtr\.Zero\) return "no-input-watch";\s+if \(IsHungAppWindow\(hwnd\) \|\| !Responsive\(hwnd, \(uint\)boundMs\)\) return "hung";'
        Mutation = @('if (IsHungAppWindow(hwnd) || !Responsive(hwnd, (uint)boundMs)) return "hung";', '')
    }
    @{
        Description = 'the foreground is unlocked by one marked absolute mouse move to the cursor''s own pixel, built in one place and aimed before the gate, never an Alt tap (PROBE-ALT-TAP-01) nor a zero-delta move the mouse hook never sees (UNLOCK-HOOK-01), and only when SendInput inserted it'
        Pattern = '(?s)CursorPoint aim;\s+var unlock = UnlockHere\(marker, out aim\);\s+if \(unlock == null\) \{ outcome = "unlock-unaimed"; return; \}\s+long before = LastInputTick\(\);.*?if \(SendInput\(1, unlock, Marshal\.SizeOf<Input>\(\)\) != 1\) \{ outcome = "unlock-not-inserted"; return; \}.*?static Input\[\] UnlockInput\(IntPtr marker, int nx, int ny\) \{\s+var unlock = new Input\[\] \{ new Input \{ type = 0 \} \};\s+unlock\[0\]\.mouse\.dx = nx; unlock\[0\]\.mouse\.dy = ny;\s+unlock\[0\]\.mouse\.flags = 0xC001;[^\r\n]*\s+unlock\[0\]\.mouse\.extra = marker;\s+return unlock;\s+\}.*?static Input\[\] UnlockHere\(IntPtr marker, out CursorPoint aim\) \{\s+aim = new CursorPoint\(\);\s+if \(SetThreadDpiAwarenessContext\(new IntPtr\(-4\)\) == IntPtr\.Zero\) return null;[^\r\n]*\s+if \(!GetCursorPos\(out aim\)\) return null;\s+int left = GetSystemMetrics\(76\), top = GetSystemMetrics\(77\), width = GetSystemMetrics\(78\), height = GetSystemMetrics\(79\);\s+if \(width <= 0 \|\| height <= 0\) return null;\s+return UnlockInput\(marker, Normalize\(aim\.x, left, width\), Normalize\(aim\.y, top, height\)\);\s+\}'
        Mutation = @('new Input { type = 0 }', 'new Input { type = 1 }')
    }
    @{
        Description = 'the keyboard probe is VK_NONAME down and up, marked, built in one place, and only counted when SendInput inserted both (the lead on #741)'
        Pattern = '(?s)if \(SendInput\(2, KeyProbeInput\(marker\), Marshal\.SizeOf<KeyInput>\(\)\) != 2\) \{ outcome = "key-probe-not-inserted"; return; \}.*?static KeyInput\[\] KeyProbeInput\(IntPtr marker\) \{\s+var probe = new KeyInput\[\] \{ new KeyInput \{ type = 1 \}, new KeyInput \{ type = 1 \} \};\s+probe\[0\]\.keybd\.vk = 0xFC; probe\[0\]\.keybd\.extra = marker;\s+probe\[1\]\.keybd\.vk = 0xFC; probe\[1\]\.keybd\.flags = 0x0002; probe\[1\]\.keybd\.extra = marker;\s+return probe;\s+\}'
        Mutation = @('probe[0].keybd.vk = 0xFC;', 'probe[0].keybd.vk = 0x41;')
    }
    @{
        Description = 'the native foreground checks the series'' tick (valid, and the series'') and the input watch on its worker right before its one input, and sends nothing when either moved (Sol, Opus and the lead on #741)'
        Pattern = 'long before = LastInputTick\(\);\s+if \(before < 0 \|\| before != expectedTick\) \{ outcome = "input-before-unlock"; return; \}\s+WaitForSingleObject\(mouse, 0\);[^\r\n]*\s+if \(\(outcome = Halt\(cancel, real, "real-input-before-unlock"\)\) != null\) return;\s+if \(\(outcome = CursorAway\(aim, "unlock-raced"\)\) != null\) return;\s+if \(SendInput\(1, unlock, Marshal\.SizeOf<Input>\(\)\) != 1\)'
        Mutation = @('if (before < 0 || before != expectedTick) { outcome = "input-before-unlock"; return; }', '')
    }
    @{
        Description = 'the cursor is read again between the gate''s last check and the unlock''s SendInput, and the unlock is sent only if it is still on the aimed pixel (Sol and the lead on #746: an absolute move replaces motion)'
        Pattern = 'if \(\(outcome = Halt\(cancel, real, "real-input-before-unlock"\)\) != null\) return;\s+if \(\(outcome = CursorAway\(aim, "unlock-raced"\)\) != null\) return;\s+if \(SendInput\(1, unlock, Marshal\.SizeOf<Input>\(\)\) != 1\)'
        Mutation = @(('                if ((outcome = CursorAway(aim, "unlock-raced")) != null) return;' + "`n"), '')
    }
    @{
        Description = 'after the hook''s sight of the unlock the cursor is read once more, and a cursor off the aimed pixel stops the run before the foreground (Opus on #746)'
        Pattern = 'if \(\(outcome = ProbeSeen\("unlock", before, now, hookSaw\)\) != null\) return;\s+if \(\(outcome = CursorAway\(aim, "unlock-moved-cursor"\)\) != null\) return;\s+if \(LastInputTick\(\) != now\)'
        Mutation = @(('                if ((outcome = CursorAway(aim, "unlock-moved-cursor")) != null) return;' + "`n"), '')
    }
    @{
        Description = 'the cursor check fails closed on a failed read and compares both coordinates, keeping nothing (Sol and Opus on #746)'
        Pattern = 'static string CursorAway\(CursorPoint aim, string why\) \{\s+CursorPoint now;\s+return GetCursorPos\(out now\) && now\.x == aim\.x && now\.y == aim\.y \? null : why;\s+\}'
        Mutation = @('return GetCursorPos(out now) && now.x == aim.x && now.y == aim.y ? null : why;', 'return GetCursorPos(out now) || now.x == aim.x ? null : why;')
    }
    @{
        Description = 'a failed switch to per-monitor DPI awareness aims nothing, so the run fails with unlock-unaimed (Opus on #746)'
        Pattern = 'if \(SetThreadDpiAwarenessContext\(new IntPtr\(-4\)\) == IntPtr\.Zero\) return null;'
        Mutation = @('if (SetThreadDpiAwarenessContext(new IntPtr(-4)) == IntPtr.Zero) return null;', 'SetThreadDpiAwarenessContext(new IntPtr(-4));')
    }
    @{
        Description = 'the input gate runs right before each launch on Default (+version, the copy, the grid probe), against the series'' tick or the unlock''s (Sol''s High on #741): the copy'
        Pattern = '(?s)function Assert-Quiet\(\[string\] \$Before\) \{ if \(\$Visible\) \{ Assert-FramePacingInputGate \$port \$record\.InputTicks \$Before \} \}.*?Assert-Quiet ''\+version''\s+\$check = \[FramePacingNative\]::Spawn\(.*?Assert-Quiet ''the copy''''s launch''\s+\$pi = \[FramePacingNative\]::Spawn\(\$exe, \$commandLine.*?Assert-Quiet ''the grid probe''\s+\$probe = \[FramePacingNative\]::Spawn\('
        Mutation = @("Assert-Quiet 'the copy''s launch'", '')
    }
    @{
        Description = 'the input gate runs right before each launch on Default: the grid probe'
        Pattern = '(?s)function Assert-Quiet\(\[string\] \$Before\) \{ if \(\$Visible\) \{ Assert-FramePacingInputGate \$port \$record\.InputTicks \$Before \} \}.*?Assert-Quiet ''\+version''\s+\$check = \[FramePacingNative\]::Spawn\(.*?Assert-Quiet ''the copy''''s launch''\s+\$pi = \[FramePacingNative\]::Spawn\(\$exe, \$commandLine.*?Assert-Quiet ''the grid probe''\s+\$probe = \[FramePacingNative\]::Spawn\('
        Mutation = @("Assert-Quiet 'the grid probe'", '')
    }
    @{
        Description = 'the input gate runs right before each launch on Default: +version'
        Pattern = '(?s)function Assert-Quiet\(\[string\] \$Before\) \{ if \(\$Visible\) \{ Assert-FramePacingInputGate \$port \$record\.InputTicks \$Before \} \}.*?Assert-Quiet ''\+version''\s+\$check = \[FramePacingNative\]::Spawn\(.*?Assert-Quiet ''the copy''''s launch''\s+\$pi = \[FramePacingNative\]::Spawn\(\$exe, \$commandLine.*?Assert-Quiet ''the grid probe''\s+\$probe = \[FramePacingNative\]::Spawn\('
        Mutation = @("Assert-Quiet '+version'", '')
    }
    @{
        Description = 'the gate applies to a visible run only and reads the run''s own ticks'
        Pattern = 'function Assert-Quiet\(\[string\] \$Before\) \{ if \(\$Visible\) \{ Assert-FramePacingInputGate \$port \$record\.InputTicks \$Before \} \}'
        Mutation = @('if ($Visible) { Assert-FramePacingInputGate', 'if ($false) { Assert-FramePacingInputGate')
    }
    @{
        Description = 'the unlock must be seen twice before the foreground: a valid tick that moved, and the mouse hook''s sight of the marked event; then the tick is read again and the watch and cancellation checked, and activation is waited for before "refused" (CodeRabbit, Sol and the lead on #741)'
        Pattern = '(?s)if \(SendInput\(1, unlock, Marshal\.SizeOf<Input>\(\)\) != 1\) \{ outcome = "unlock-not-inserted"; return; \}\s+long now = WaitTickMove\(before, 1000\);(?:\s+//[^\r\n]*)*\s+if \(now >= 0 && now != before\) tick = now;\s+bool hookSaw = WaitForSingleObject\(mouse, 1000\) == 0;\s+if \(\(outcome = ProbeSeen\("unlock", before, now, hookSaw\)\) != null\) return;\s+if \(\(outcome = CursorAway\(aim, "unlock-moved-cursor"\)\) != null\) return;\s+if \(LastInputTick\(\) != now\) \{ outcome = "input-before-foreground"; return; \}\s+if \(\(outcome = Halt\(cancel, real, "real-input-before-foreground"\)\) != null\) return;\s+SetForegroundWindow\(hwnd\);\s+Responsive\(hwnd, 500\);\s+var activation = System\.Diagnostics\.Stopwatch\.StartNew\(\);\s+while \(GetForegroundWindow\(\) != hwnd && activation\.ElapsedMilliseconds < 500\) \{\s+if \(\(outcome = Halt\(cancel, real, "real-input-during-activation"\)\) != null\) return;\s+Thread\.Sleep\(10\);\s+\}\s+outcome = GetForegroundWindow\(\) == hwnd \? "ok" : "refused";'
        Mutation = @('if ((outcome = ProbeSeen("unlock", before, now, hookSaw)) != null) return;', '')
    }
    @{
        Description = 'the tick is read again right before the foreground call (Sol on #741)'
        Pattern = 'if \(LastInputTick\(\) != now\) \{ outcome = "input-before-foreground"; return; \}\s+if \(\(outcome = Halt\(cancel, real, "real-input-before-foreground"\)\) != null\) return;\s+SetForegroundWindow\(hwnd\);'
        Mutation = @('if (LastInputTick() != now) { outcome = "input-before-foreground"; return; }', '')
    }
    @{
        Description = 'the key probe checks the copy is in front, the tick and the watch right before its one input, then needs a valid tick that moved and the keyboard hook''s sight of the marked key (the lead and CodeRabbit on #741)'
        Pattern = '(?s)WaitForSingleObject\(key, 0\);[^\r\n]*\s+if \(GetForegroundWindow\(\) != hwnd\) \{ outcome = "not-in-front"; return; \}\s+long before = LastInputTick\(\);\s+if \(before < 0 \|\| before != expectedTick\) \{ outcome = "input-before-key-probe"; return; \}\s+if \(\(outcome = Halt\(cancel, real, "real-input-before-key-probe"\)\) != null\) return;\s+if \(SendInput\(2, KeyProbeInput\(marker\), Marshal\.SizeOf<KeyInput>\(\)\) != 2\) \{ outcome = "key-probe-not-inserted"; return; \}\s+long now = WaitTickMove\(before, 1000\);(?:\s+//[^\r\n]*)*\s+if \(now >= 0 && now != before\) tick = now;\s+bool hookSaw = WaitForSingleObject\(key, 1000\) == 0;\s+if \(\(outcome = ProbeSeen\("key-probe", before, now, hookSaw\)\) != null\) return;\s+outcome = "ok";'
        Mutation = @('if ((outcome = ProbeSeen("key-probe", before, now, hookSaw)) != null) return;', '')
    }
    @{
        Description = 'the harness''s own input is seen only from two valid, different ticks and the hook of its kind''s sight of it (tabled below)'
        Pattern = 'public static string ProbeSeen\(string what, long before, long now, bool hookSaw\) \{\s+if \(before < 0 \|\| now < 0 \|\| now == before\) return what \+ "-not-observed";\s+if \(!hookSaw\) return what \+ "-not-seen-by-hook";\s+return null;\s+\}'
        Mutation = @('if (!hookSaw) return what + "-not-seen-by-hook";', '')
    }
    # --- the copy's launch
    @{
        Description = 'the copy''s argv is exactly the expected list, on the final command line and on the copy''s own command line read back by PID'
        Pattern = '(?s)\$expectedArgv = Get-FramePacingExpectedArgv \$exe "noctty-interactive-\$\(\$layout\.SandboxId\)" \$configPath\s+if \(-not \(Test-WorkingSetArgv \(\[FramePacingNative\]::SplitCommandLine\(\$commandLine\)\) \$expectedArgv\)\) \{ throw .*?\$pi = \[FramePacingNative\]::Spawn\(\$exe, \$commandLine, .*?\$launched = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = \$nocttyPid" -ErrorAction Stop\s+\$launchedLine = \[string\]\$launched\.CommandLine\s+if \(-not \(Test-WorkingSetArgv \(\[FramePacingNative\]::SplitCommandLine\(\$launchedLine\)\) \$expectedArgv\)\) \{ throw '
        Mutation = @('if (-not (Test-WorkingSetArgv ([FramePacingNative]::SplitCommandLine($launchedLine)) $expectedArgv)) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'what runs is the run''s own copy: the executable''s path derived from the run is checked before any launch (Sol''s uncopied-build mutation on #741)'
        Pattern = '(?s)\$copyExe = Join-Path \(\$runPrefix \+ ''copy''\) ''noctty\.exe''\s+\$exe = Join-Path \$Bin ''noctty\.exe''\s+if \(-not \[string\]::Equals\(\[IO\.Path\]::GetFullPath\(\$exe\), \$copyExe, \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw .*?if \(-not \[string\]::Equals\(\[string\]\$launched\.ExecutablePath, \$copyExe, \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw '
        Mutation = @("`$exe = Join-Path `$Bin 'noctty.exe'", "`$exe = Join-Path `$build.Bin 'noctty.exe'")
    }
    @{
        Description = 'what runs is the run''s own copy: the launched image is read back by PID'
        Pattern = '(?s)\$copyExe = Join-Path \(\$runPrefix \+ ''copy''\) ''noctty\.exe''.*?if \(-not \[string\]::Equals\(\[string\]\$launched\.ExecutablePath, \$copyExe, \[StringComparison\]::OrdinalIgnoreCase\)\) \{ throw '
        Mutation = @('if (-not [string]::Equals([string]$launched.ExecutablePath, $copyExe, [StringComparison]::OrdinalIgnoreCase)) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the final command line is checked against the expected list before the launch'
        Pattern = '(?s)if \(-not \(Test-WorkingSetArgv \(\[FramePacingNative\]::SplitCommandLine\(\$commandLine\)\) \$expectedArgv\)\) \{ throw .*?\$pi = \[FramePacingNative\]::Spawn\(\$exe, \$commandLine, '
        Mutation = @('if (-not (Test-WorkingSetArgv ([FramePacingNative]::SplitCommandLine($commandLine)) $expectedArgv)) { throw', 'if ($false) { throw')
    }
    @{
        Description = 'the launch helper is asked for no shell (-UseConfiguredCommand), and the harness adds only its own isolation, the clipboard denial and the generated config'
        Pattern = '\$launchArguments = @\(Get-InteractiveWin11LaunchArguments -Layout \$layout -UseConfiguredCommand\) \+ @\(\s+''--window-save-state=never'', ''--clipboard-read=deny'', ''--clipboard-write=deny'',\s+''--config-default-files=false'', "--config-file=\$configPath"\)'
        Mutation = @('-UseConfiguredCommand) + @(', ') + @(')
    }
    @{
        Description = 'the command line must not set the shell'
        Pattern = 'if \(@\(\$launchArguments \| Where-Object \{ \$_ -like ''--command=\*'' -or \$_ -eq ''-e'' \}\)\.Count -ne 0\) \{ throw '
        Mutation = @("if (@(`$launchArguments | Where-Object { `$_ -like '--command=*' -or `$_ -eq '-e' }).Count -ne 0) { throw", "if (`$false) { throw")
    }
    @{
        Description = 'a workload key is two posts to this copy''s own window and nothing else: no AttachThreadInput, no keyboard-state reset (the lead on #741)'
        Pattern = 'public static void PostKey\(IntPtr h, int pid, int vk\) \{\s+if \(Owner\(h\) != pid\) throw new Exception\("The window is not this copy''s"\);\s+if \(!PostMessageW\(h, 0x100, new IntPtr\(vk\), new IntPtr\(1\)\)\) throw new Exception\("Key-down post failed"\);\s+if \(!PostMessageW\(h, 0x101, new IntPtr\(vk\), new IntPtr\(0xC0000001L\)\)\) throw new Exception\("Key-up post failed"\);\s+\}'
        Mutation = @('if (Owner(h) != pid) throw new Exception("The window is not this copy''s");', '')
    }
    @{
        Description = 'no PowerShell runs under the copy: the copy''s children and its shell''s, for both PowerShells'
        Pattern = 'foreach \(\$parent in @\(\$nocttyPid\) \+ @\(\$shells\)\) \{ foreach \(\$name in @\(''powershell\.exe'', ''pwsh\.exe''\)\) \{ \$record\.PowerShellUnderCopy \+= @\(\[FramePacingNative\]::Children\(\$parent, \$name\)\)\.Count \} \}'
        Mutation = @("@('powershell.exe', 'pwsh.exe')", "@('powershell.exe')")
    }
    @{
        Description = 'a visible series'' later runs check the session''s input against the tick the last run''s own unlock and probe left, each launch rechecks the lock against the series'' time so far, and each driver gets the series'' watch, bound and marker (Sol on #741)'
        Pattern = '(?s)\$needNow = Get-FramePacingLockNeedMs \(\$admissionIdleMs \+ \$seriesClock\.ElapsedMilliseconds\) \$facts\.MinIdleMs \(\$Runs - \$i \+ 1\)\s+\$shortfall = Get-FramePacingLockShortfall \(\[FramePacingNative\]::ForegroundLockTimeout\(\)\) \$needNow\s+if \(\$shortfall\) \{\s+\$results\.Add\([^\r\n]+\)\s+Write-Host [^\r\n]+\s+break\s+\}.*?\$result = Invoke-FramePacingOuterRun \$build \(Join-Path \$root "run-\$i"\) \$quietSince \$watchEvent \$needNow \$inputMarker\s+.*?\$results\.Add\(\$result\)\s+if \(\$Visible -and \$null -ne \$result\.Record -and \$null -ne \$result\.Record\.InputTicks -and \$null -ne \$result\.Record\.InputTicks\.Unlock\) \{ \$quietSince = \[long\]\$result\.Record\.InputTicks\.Unlock \}.*?-QuietSinceTick \{9\}'' -f `\s+[^\r\n]+\$QuietWaitSeconds, \$QuietSince\s+if \(\$Visible\) \{ \$line \+= " -Visible -InputWatchEvent \$WatchEvent -ForegroundLockNeededMs \$LockNeededMs -InputMarker \$InputMarker" \}'
        Mutation = @('{ $quietSince = [long]$result.Record.InputTicks.Unlock }', '{ }')
    }
    @{
        Description = 'a launch whose lock would not outlast the remaining runs is not made, and the series stops inconclusive (Sol on #741)'
        Pattern = 'if \(\$shortfall\) \{\s+\$results\.Add\(\[pscustomobject\]@\{ Run = \(Join-Path \$root "run-\$i"\); Status = ''inconclusive''; Failures = @\("inconclusive: \$shortfall; run \$i was not launched"\); Record = \$null \}\)'
        Mutation = @('if ($shortfall) {', 'if ($false) {')
    }
    @{
        Description = 'the outer half checks the driver runs in the run''s own job right after the launch (Sol on #741)'
        Pattern = '\$pi = \[FramePacingNative\]::LaunchDriver\(\$pwsh, \$line, \$Run, "WinSta0\\\$desktopName", \$job, \[bool\]\$Visible\)\s+if \(-not \[FramePacingNative\]::InJobOf\(\$pi\.process, \$job\)\) \{ \[FramePacingNative\]::Terminate\(\$pi\.process, 1\); throw [^\r\n]+\}'
        Mutation = @('if (-not [FramePacingNative]::InJobOf($pi.process, $job)) {', 'if ($false) {')
    }
    @{
        Description = 'LaunchDriver resumes the driver only once it is a member of the run''s own job (the contract''s owned-job case runs it)'
        Pattern = 'if \(!AssignProcessToJobObject\(job, pi\.process\) \|\| !InJobOf\(pi\.process, job\) \|\| ResumeThread\(pi\.thread\) == 0xFFFFFFFF\) \{'
        Mutation = @('|| !InJobOf(pi.process, job) ||', '||')
    }
    @{
        Description = 'both launches take their desktop''s admission from DesktopRefusal with the live names (tabled below)'
        Pattern = '(?s)string refusal = DesktopRefusal\(desktop, "WinSta0\\\\" \+ CurrentDesktopName\(\), InputDesktopName\(\), visible, true\);\s+if \(refusal != null\) throw new Exception\(refusal\);.*?string refusal = DesktopRefusal\(desktop, "WinSta0\\\\" \+ CurrentDesktopName\(\), InputDesktopName\(\), visible, false\);\s+if \(refusal != null\) throw new Exception\(refusal\);'
        Mutation = @('visible, false);', 'visible, true);')
    }
    # --- the guards, the series and the summary
    @{
        Description = 'each run keeps the shared state guard, the history guard and the real session file''s metadata, and a changed one is a tripped guard'
        Pattern = '(?s)\$sessionBefore = Get-Metadata \$sessionPath\s+\$stateGuard = Start-InteractiveWin11StateGuard -Harness ''bench-frame-pacing'' -ReceiptDirectory \$Run\s+\$historyGuard = Start-WindowsHarnessHistoryGuard -Harness ''bench-frame-pacing\.ps1''.*?try \{ Assert-InteractiveWin11StateGuard -Guard \$stateGuard \} catch \{ \$stateFailure = \$_\.Exception\.Message \}.*?try \{ Assert-WindowsHarnessHistoryGuard -Guard \$historyGuard \} catch \{ \$historyFailure = \$_\.Exception\.Message \}.*?if \(\$stateFailure\) \{ \$guardFailures \+= \$stateFailure \}\s+if \(-not \$guards\.SessionUnchanged\) \{ \$guardFailures \+= [^\r\n]+\}\s+if \(\$historyFailure\) \{ \$guardFailures \+= \$historyFailure \}.*?\$status = Get-FramePacingRunStatus @\(\$guardFailures\) @\(\$outerFailures\) \$driverExit \$driverError @\(\$problems\)'
        Mutation = @("if (-not `$guards.SessionUnchanged) { `$guardFailures += 'the real session-state.json changed' }", '')
    }
    @{
        Description = 'the history guard''s verdict reaches the run''s status'
        Pattern = '(?s)try \{ Assert-WindowsHarnessHistoryGuard -Guard \$historyGuard \} catch \{ \$historyFailure = \$_\.Exception\.Message \}.*?if \(\$historyFailure\) \{ \$guardFailures \+= \$historyFailure \}'
        Mutation = @('if ($historyFailure) { $guardFailures += $historyFailure }', '')
    }
    @{
        Description = 'the outer half checks the record''s mode and where the copy ran from (each directory inside the run, none a real one)'
        Pattern = '(?s)if \(-not \[string\]::Equals\(\[string\]\$record\.Mode, \$wantMode, \[StringComparison\]::Ordinal\)\) \{ \$outerFailures \+= .*?foreach \(\$name in @\(''LOCALAPPDATA'', ''APPDATA'', ''TEMP'', ''TMP''\)\) \{\s+\$dir = \[string\]\$record\.EffectiveDirs\.\$name\s+if \(-not \$dir -or .*?@\(\$realDirs \| Where-Object '
        Mutation = @('$dir = [string]$record.EffectiveDirs.$name', '$dir = Join-Path $Run $name')
    }
)

# The harness's floor is PowerShell 7.2, as #739's (utf8NoBOM, the generic Marshal members); `#requires` is a comment
# token, so this reads the first line.
# The native readers behind the visible run's gates, each pinned with a mutation a careless edit would make (Opus on
# #741): the one input read, the display's power state, the shell's notification state, the display hold, the screen
# saver, the foreground lock, and the input watch (both hooks needed, a manual-reset event only a driver may wait on,
# the injected flags).
$framePacingRules += @(
    @{
        Description = 'the session''s last input and its age come from one GetLastInputInfo read (CodeRabbit on #741)'
        Pattern = 'public static long\[\] LastInputNow\(\) \{\s+var li = new LastInput \{ size = \(uint\)Marshal\.SizeOf<LastInput>\(\) \};\s+if \(!GetLastInputInfo\(ref li\)\) return new long\[\] \{ -1, -1 \};\s+return new long\[\] \{ \(long\)li\.time, \(long\)unchecked\(GetTickCount\(\) - li\.time\) \};\s+\}'
        Mutation = @('return new long[] { (long)li.time, (long)unchecked(GetTickCount() - li.time) };', 'return new long[] { LastInputTick(), (long)unchecked(GetTickCount() - li.time) };')
    }
    @{
        Description = 'the display''s power state is GUID_CONSOLE_DISPLAY_STATE''s value from WM_POWERBROADCAST, read only when it carries one'
        Pattern = '(?s)if \(m == 0x0218 && w\.ToInt64\(\) == 0x8013 && l != IntPtr\.Zero && Marshal\.ReadInt32\(l, 16\) >= 4\) state = Marshal\.ReadInt32\(l, 20\);.*?Guid setting = new Guid\("6FE69556-704A-47A0-8F24-C28D936FDA47"\);'
        Mutation = @('new Guid("6FE69556-704A-47A0-8F24-C28D936FDA47")', 'new Guid("02731015-4510-4526-99E6-E5A17EBD1AEA")')
    }
    @{
        Description = 'an unreadable notification state is -1, never the accepted 5'
        Pattern = 'public static int NotificationState\(\) \{ int s; return SHQueryUserNotificationState\(out s\) == 0 \? s : -1; \}'
        Mutation = @('SHQueryUserNotificationState(out s) == 0 ? s : -1;', 'SHQueryUserNotificationState(out s) == 0 ? s : 5;')
    }
    @{
        Description = 'the display hold asks for the display (ES_DISPLAY_REQUIRED) and the system, continuously'
        Pattern = 'public static bool HoldDisplay\(\) \{ return SetThreadExecutionState\(0x80000000 \| 0x2 \| 0x1\) != 0; \}'
        Mutation = @('SetThreadExecutionState(0x80000000 | 0x2 | 0x1)', 'SetThreadExecutionState(0x80000000 | 0x1)')
    }
    @{
        Description = 'an unreadable screen-saver state is -1, never "none running" (Opus on #741)'
        Pattern = 'public static int ScreenSaverRunning\(\) \{ uint v; return SpiUint\(0x0072, 0, out v, 0\) \? \(v != 0 \? 1 : 0\) : -1; \}'
        Mutation = @('(v != 0 ? 1 : 0) : -1;', '(v != 0 ? 1 : 0) : 0;')
    }
    @{
        Description = 'an unreadable foreground lock is -1, which the visible check refuses (Sol on #741)'
        Pattern = 'public static long ForegroundLockTimeout\(\) \{ uint v; return SpiUint\(0x2000, 0, out v, 0\) \? \(long\)v : -1; \}'
        Mutation = @('? (long)v : -1;', '? (long)v : int.MaxValue;')
    }
    @{
        Description = 'both SPI reads go through SystemParametersInfoW with a UINT out value'
        Pattern = '\[DllImport\("user32\.dll", EntryPoint="SystemParametersInfoW", SetLastError=true\)\] static extern bool SpiUint\(uint action, uint param, out uint value, uint winIni\);'
        Mutation = @('EntryPoint="SystemParametersInfoW"', 'EntryPoint="SystemParametersInfoA"')
    }
    @{
        Description = 'the input watch needs both hooks installed, and installs nothing once cancelled (the lead, Sol and CodeRabbit on #741)'
        Pattern = 'IntPtr kh = IntPtr\.Zero, mh = IntPtr\.Zero;\s+try \{\s+if \(!cancel\.WaitOne\(0\)\) \{\s+IntPtr module = GetModuleHandleW\(IntPtr\.Zero\);\s+kh = SetWindowsHookExW\(13, keyboardProc, module, 0\);\s+mh = SetWindowsHookExW\(14, mouseProc, module, 0\);\s+\}\s+installed = kh != IntPtr\.Zero && mh != IntPtr\.Zero;'
        Mutation = @('installed = kh != IntPtr.Zero && mh != IntPtr.Zero;', 'installed = kh != IntPtr.Zero || mh != IntPtr.Zero;')
    }
    @{
        Description = 'a watch cancelled during startup installs no hook late (Sol and CodeRabbit on #741)'
        Pattern = 'if \(!cancel\.WaitOne\(0\)\) \{\s+IntPtr module = GetModuleHandleW\(IntPtr\.Zero\);\s+kh = SetWindowsHookExW\(13'
        Mutation = @('if (!cancel.WaitOne(0)) {', 'if (true) {')
    }
    @{
        Description = 'the hooks come out on every path of the watch thread, in its finally, and StartWatch is released even when the thread throws (Sol on #741)'
        Pattern = '(?s)ready\.Set\(\);\s+if \(installed && !cancel\.WaitOne\(0\)\) \{ Msg msg; while \(GetMessageW\(out msg, IntPtr\.Zero, 0, 0\) > 0\) \{ \} \}\s+\} finally \{\s+if \(kh != IntPtr\.Zero\) UnhookWindowsHookEx\(kh\);\s+if \(mh != IntPtr\.Zero\) UnhookWindowsHookEx\(mh\);\s+ready\.Set\(\);\s+\}'
        Mutation = @("                if (kh != IntPtr.Zero) UnhookWindowsHookEx(kh);`n                if (mh != IntPtr.Zero) UnhookWindowsHookEx(mh);`n", '')
    }
    @{
        Description = 'StartWatch is false unless the hooks are in place within its bound'
        Pattern = 'if \(!ready\.WaitOne\(ms\) \|\| !installed\) \{ StopWatch\(\); return false; \}'
        Mutation = @('if (!ready.WaitOne(ms) || !installed) {', 'if (!ready.WaitOne(ms)) {')
    }
    @{
        Description = 'StopWatch cancels the watch and closes its events only after its thread has unhooked; a thread that will not end keeps them, and StopWatch says so (CodeRabbit and Sol on #741)'
        Pattern = '(?s)public static bool StopWatch\(\) \{\s+if \(watchThread != null\) \{\s+watchCancel\.Set\(\);\s+uint tid = watchThreadId;\s+if \(tid != 0\) PostThreadMessageW\(tid, 0x0012, IntPtr\.Zero, IntPtr\.Zero\);[^\r\n]*\s+if \(!watchThread\.Join\(2000\)\) return false;\s+watchThread = null; watchThreadId = 0; watchCancel = null;\s+\}\s+if \(watchEvent != IntPtr\.Zero\) \{ CloseHandle\(watchEvent\); watchEvent = IntPtr\.Zero; \}\s+if \(mouseEvent != IntPtr\.Zero\) \{ CloseHandle\(mouseEvent\); mouseEvent = IntPtr\.Zero; \}\s+if \(keyEvent != IntPtr\.Zero\) \{ CloseHandle\(keyEvent\); keyEvent = IntPtr\.Zero; \}\s+inputMarker = IntPtr\.Zero;\s+return true;\s+\}'
        Mutation = @('if (!watchThread.Join(2000)) return false;', 'watchThread.Join(2000);')
    }
    @{
        Description = 'the series'' real-input event is manual-reset and starts clear, so one driver''s read never clears it for the next; its two marked-input events are auto-reset, so each driver''s wait sees a new marked event; a watch needs a marker'
        Pattern = 'if \(watchThread != null \|\| marker == IntPtr\.Zero\) return false;\s+IntPtr real = CreateEventW\(IntPtr\.Zero, true, false, eventName\);\s+if \(real == IntPtr\.Zero\) return false;\s+IntPtr mouse = CreateEventW\(IntPtr\.Zero, false, false, eventName \+ "-mouse"\);\s+IntPtr key = CreateEventW\(IntPtr\.Zero, false, false, eventName \+ "-key"\);'
        Mutation = @('CreateEventW(IntPtr.Zero, true, false, eventName)', 'CreateEventW(IntPtr.Zero, false, false, eventName)')
    }
    @{
        Description = 'the marked-input events are auto-reset (a manual-reset one would show an old marked event as this run''s)'
        Pattern = 'IntPtr mouse = CreateEventW\(IntPtr\.Zero, false, false, eventName \+ "-mouse"\);\s+IntPtr key = CreateEventW\(IntPtr\.Zero, false, false, eventName \+ "-key"\);'
        Mutation = @('CreateEventW(IntPtr.Zero, false, false, eventName + "-mouse")', 'CreateEventW(IntPtr.Zero, true, false, eventName + "-mouse")')
    }
    @{
        Description = 'a driver opens the series'' events for SYNCHRONIZE only: it can wait on them, never set or clear the real-input one'
        Pattern = 'public static IntPtr OpenWatch\(string eventName\) \{ return OpenEventW\(0x00100000, false, eventName\); \}\s+public static IntPtr OpenMouseWatch\(string eventName\) \{ return OpenEventW\(0x00100000, false, eventName \+ "-mouse"\); \}\s+public static IntPtr OpenKeyWatch\(string eventName\) \{ return OpenEventW\(0x00100000, false, eventName \+ "-key"\); \}'
        Mutation = @('OpenEventW(0x00100000, false, eventName)', 'OpenEventW(0x001F0003, false, eventName)')
    }
    @{
        Description = 'a driver reads the watch without waiting, and anything but WAIT_TIMEOUT counts as input: a failed wait, or a zero or closed handle, never reads as quiet (Sol on #741)'
        Pattern = 'public static bool RealInputSignalled\(IntPtr watch\) \{ return watch == IntPtr\.Zero \|\| WaitForSingleObject\(watch, 0\) != 0x102; \}'
        Mutation = @('WaitForSingleObject(watch, 0) != 0x102;', 'WaitForSingleObject(watch, 0) == 0;')
    }
    @{
        Description = 'real input is an event without LLKHF_INJECTED (0x10) or LLMHF_INJECTED (0x01) and only it sets the real-input event; an injected one is counted, and only one carrying the series'' marker sets the marked event of its kind; Classify keeps nothing but counts (Opus, Sol and CodeRabbit on #741)'
        Pattern = 'static void Classify\(bool keyboard, uint flags, IntPtr extra\) \{\s+bool injected = keyboard \? \(flags & 0x10\) != 0 : \(flags & 0x01\) != 0;\s+if \(!injected\) \{ Interlocked\.Increment\(ref realInputs\); if \(watchEvent != IntPtr\.Zero\) SetEvent\(watchEvent\); return; \}\s+Interlocked\.Increment\(ref injectedInputs\);\s+if \(inputMarker == IntPtr\.Zero \|\| extra != inputMarker\) return;\s+if \(keyboard\) \{ Interlocked\.Increment\(ref markedKeys\); if \(keyEvent != IntPtr\.Zero\) SetEvent\(keyEvent\); \}\s+else \{ Interlocked\.Increment\(ref markedMice\); if \(mouseEvent != IntPtr\.Zero\) SetEvent\(mouseEvent\); \}\s+\}'
        Mutation = @('if (inputMarker == IntPtr.Zero || extra != inputMarker) return;', '')
    }
    @{
        Description = 'the keyboard hook reads two words of the event, its flags at 8 and its extra info at 16, never the key code, scan code or time (the lead and Opus on #741)'
        Pattern = 'public static IntPtr KeyboardEvent\(int code, IntPtr wParam, IntPtr lParam\) \{\s+if \(code >= 0\) Classify\(true, \(uint\)Marshal\.ReadInt32\(lParam, 8\), Marshal\.ReadIntPtr\(lParam, 16\)\);\s+return CallNextHookEx\(IntPtr\.Zero, code, wParam, lParam\);\s+\}'
        Mutation = @('Classify(true, (uint)Marshal.ReadInt32(lParam, 8), Marshal.ReadIntPtr(lParam, 16));', 'Classify(true, (uint)Marshal.ReadInt32(lParam, 0), Marshal.ReadIntPtr(lParam, 16));')
    }
    @{
        Description = 'the mouse hook reads two words of the event, its flags at 12 and its extra info at 24, never the position, wheel data or time (the lead and Opus on #741)'
        Pattern = 'public static IntPtr MouseEvent\(int code, IntPtr wParam, IntPtr lParam\) \{\s+if \(code >= 0\) Classify\(false, \(uint\)Marshal\.ReadInt32\(lParam, 12\), Marshal\.ReadIntPtr\(lParam, 24\)\);\s+return CallNextHookEx\(IntPtr\.Zero, code, wParam, lParam\);\s+\}'
        Mutation = @('Classify(false, (uint)Marshal.ReadInt32(lParam, 12), Marshal.ReadIntPtr(lParam, 24));', 'Classify(false, (uint)Marshal.ReadInt32(lParam, 0), Marshal.ReadIntPtr(lParam, 24));')
    }
)

# The PowerShell gates read the hooks (Opus on #741: with either port's RealInputSeen returning $false every gate
# falls back to the tick alone), the series' event names are fresh, the copy's own foreground before the unlock is
# refused, and the outer half checks the hooks' count after each run.
$framePacingRules += @(
    @{
        Description = 'the driver''s port reads the series'' real-input event (Opus''s P7 on #741)'
        Pattern = 'Add-Member -InputObject \$port -MemberType ScriptMethod -Name RealInputSeen -Value \{ \[FramePacingNative\]::RealInputSignalled\(\$this\.Watch\) \}'
        Mutation = @('-Name RealInputSeen -Value { [FramePacingNative]::RealInputSignalled($this.Watch) }', '-Name RealInputSeen -Value { $false }')
    }
    @{
        Description = 'the outer half''s port reads the hooks'' real-input count (Opus''s P8 on #741)'
        Pattern = 'Add-Member -InputObject \$port -MemberType ScriptMethod -Name RealInputSeen -Value \{ \[FramePacingNative\]::RealInputs\(\) -gt 0 \}'
        Mutation = @('-Name RealInputSeen -Value { [FramePacingNative]::RealInputs() -gt 0 }', '-Name RealInputSeen -Value { $false }')
    }
    @{
        Description = 'each series names its events afresh (Opus''s P15 on #741)'
        Pattern = '\$watchEvent = ''Local\\noctty-frame-pacing-input-'' \+ \[guid\]::NewGuid\(\)\.ToString\(''N''\)'
        Mutation = @("'Local\noctty-frame-pacing-input-' + [guid]::NewGuid().ToString('N')", "'Local\noctty-frame-pacing-input'")
    }
    @{
        Description = 'a copy that took the foreground from another window before the harness''s unlock makes the run inconclusive; one that took it when no window held it is recorded (Opus on #741)'
        Pattern = '\$record\.ForegroundBeforeUnlock = \[FramePacingNative\]::IsForeground\(\$hostWindow\)\s+if \(\$record\.ForegroundBeforeUnlock\) \{\s+if \(\[string\]::Equals\(\[string\]\$record\.ForegroundBeforeLaunch, ''none'', \[StringComparison\]::Ordinal\)\) \{ \$record\.ForegroundTakenFromNone = \$true \}\s+else \{ throw ''INCONCLUSIVE: [^\r\n]+\}\s+\}'
        Mutation = @("else { throw 'INCONCLUSIVE: the copy took the foreground", "else { Write-Host 'INCONCLUSIVE: the copy took the foreground")
    }
    @{
        Description = 'the outer half reads the hooks'' marked counts of each kind around each visible run and stops a series whose unlock or key probe the hook of its kind did not count (Opus and CodeRabbit on #741)'
        Pattern = '(?s)\$mouseBefore = if \(\$Visible\) \{ \[FramePacingNative\]::MarkedMouseInputs\(\) \} else \{ \[long\]0 \}\s+\$keyBefore = if \(\$Visible\) \{ \[FramePacingNative\]::MarkedKeyInputs\(\) \} else \{ \[long\]0 \}\s+\$result = Invoke-FramePacingOuterRun [^\r\n]+\s+if \(\$Visible\) \{\s+\$silence = Get-FramePacingHookSilence \$result\.Record \$mouseBefore \(\[FramePacingNative\]::MarkedMouseInputs\(\)\) \$keyBefore \(\[FramePacingNative\]::MarkedKeyInputs\(\)\) \(\[FramePacingNative\]::RealInputs\(\)\)\s+if \(\$silence\) \{ \$result\.Status = Get-FramePacingSilencedStatus \$result\.Status \$silence; \$result\.Failures = @\(@\(\$result\.Failures\) \+ \$silence\.Line\) \}\s+\}\s+\$results\.Add\(\$result\)'
        Mutation = @('if ($silence) { $result.Status =', 'if ($false) { $result.Status =')
    }
    @{
        Description = 'the display''s power state is what its notification said, never a constant (Opus''s N9 on #741)'
        Pattern = 't\.IsBackground = true; t\.Start\(\); t\.Join\(ms \+ 1000\);\s+return state;'
        Mutation = @("t.Join(ms + 1000);`n        return state;", "t.Join(ms + 1000);`n        return 1;")
    }
)

# The foreground lock must outlast the series (Greptile on #741): the admission computes the series' bound before its
# refusal and hands it to each driver, and the driver's deadline is the constant the bound is built from.
$framePacingRules += @(
    @{
        Description = 'the admission computes the series'' lock bound from the idle time it saw and the requested runs before it decides, and says both values'
        Pattern = '\$lockNeeded = Get-FramePacingLockNeedMs \$facts\.IdleMs \$facts\.MinIdleMs \$Runs\s+\$facts\.ForegroundLockNeededMs = \$lockNeeded\s+Write-Host "frame pacing: the foreground lock is [^\r\n]+\s+\$refusal = Get-FramePacingVisibleRefusal \$facts'
        Mutation = @('$facts.ForegroundLockNeededMs = $lockNeeded', '$facts.ForegroundLockNeededMs = 0')
    }
    @{
        Description = 'the driver''s deadline is the constant the run bound is built from'
        Pattern = '\$driverClock = \[Diagnostics\.Stopwatch\]::StartNew\(\)(?s).*?if \(\$driverClock\.ElapsedMilliseconds -ge \$script:DriverDeadlineMs\) \{ throw ''The driver ran past 30 minutes; the owned job was closed\.'' \}'
        Mutation = @('if ($driverClock.ElapsedMilliseconds -ge $script:DriverDeadlineMs) {', 'if ($driverClock.ElapsedMilliseconds -ge 3600000) {')
    }
    @{
        Description = 'the lock bound is the idle time (at least the minimum) plus every run''s longest duration'
        Pattern = 'function Get-FramePacingLockNeedMs\(\[long\] \$IdleMs, \[long\] \$MinIdleMs, \[int\] \$Runs\) \{\s+return \[long\]\[Math\]::Max\(\$IdleMs, \$MinIdleMs\) \+ \[long\]\$Runs \* \[long\]\$script:RunBoundMs\s+\}'
        Mutation = @(' + [long]$Runs * [long]$script:RunBoundMs', ' + [long]$script:RunBoundMs')
    }
)

foreach ($key in @(@('the command key', '0x74'), @('the start key', '0x75'), @("the dry run''s key probe", '0xFC'))) {
    $quietGate = "Assert-Quiet '$($key[0])'"
    $framePacingRules += @{
        Description = "the visible input gate is the last statement before posting $($key[0])"
        Pattern = '(?m)^[ \t]*' + [regex]::Escape($quietGate) + '\s+\[FramePacingNative\]::PostKey\(\$pane, \$nocttyPid, ' + $key[1] + '\)'
        Mutation = @($quietGate, '')
    }
}

$framePacingFirstLine = Get-Content -LiteralPath $framePacingScript -TotalCount 1
if (-not (Test-FramePacingOrdinal $framePacingFirstLine '#requires -Version 7.2')) { throw "The frame-pacing harness must require PowerShell 7.2, not '$framePacingFirstLine'." }
$framePacingMutations = 0
foreach ($rule in $framePacingRules) {
    Assert-TextContract -Content $framePacingText -Pattern $rule.Pattern -Description $rule.Description -Context $framePacingScript
    $mutated = $framePacingText.Replace($rule.Mutation[0], $rule.Mutation[1])
    if ([string]::Equals($mutated, $framePacingText, [StringComparison]::Ordinal)) { throw "Frame-pacing contract mutation changed nothing: $($rule.Description)" }
    if ($mutated -match $rule.Pattern) { throw "Frame-pacing contract accepted a mutation: $($rule.Description)" }
    $framePacingMutations++
}

# The foreground is taken in one place only and the keyboard probe sent from one, and the native layer sends two inputs,
# the unlock (an absolute move to the cursor's own pixel, UNLOCK-HOOK-01) and the VK_NONAME probe (the lead on #741), each from its one SendInput declaration: no Alt
# (VK_MENU) and nothing typed through SendInput anywhere in the harness. Controls: a second call, and another input
# added to the source, are both caught.
function Test-FramePacingInputDiscipline([string] $Text) {
    $foregroundCalls = [regex]::Matches($Text, '\[FramePacingNative\]::Foreground\(').Count
    $probeCalls = [regex]::Matches($Text, '\[FramePacingNative\]::KeyProbe\(').Count
    $sendInputs = [regex]::Matches($Text, '\bSendInput\(').Count
    $posts = [regex]::Matches($Text, '(?i)\[FramePacingNative\]::PostKey\s*\(').Count
    return $posts -eq 3 -and $foregroundCalls -eq 1 -and $probeCalls -eq 1 -and $sendInputs -eq 4 -and -not $Text.Contains('KEYEVENTF') -and -not $Text.Contains('VK_MENU') -and -not $Text.Contains('SendUnicodeText') -and -not $Text.Contains('SendKeys')
}
if (Test-FramePacingInputDiscipline ($framePacingText + '; [FramePacingNative]::PostKey($pane, $nocttyPid, 0x74)')) { throw 'The input discipline check accepted an ungated fourth key.' }
if (-not (Test-FramePacingInputDiscipline $framePacingText)) { throw 'The harness must take the foreground in one place and send no input but the one unlock and the key probe.' }
if (Test-FramePacingInputDiscipline ($framePacingText + "`n[FramePacingNative]::Foreground(`$h, 1, 1)")) { throw 'The input discipline check accepted a second foreground call.' }
if (Test-FramePacingInputDiscipline ($framePacingText.Replace('if (SendInput(1, unlock,', 'SendInput(1, keys, 40); if (SendInput(1, unlock,'))) { throw 'The input discipline check accepted a third SendInput.' }
# No other input API at all (Opus on #741: a declared keybd_event with a numeric VK passed the old check): neither
# keybd_event nor mouse_event, no cursor placement, no BlockInput, no key code for Alt. Each appended to the source
# is caught.
$framePacingInputApis = @('keybd_event', 'mouse_event', 'SetCursorPos', 'SetPhysicalCursorPos', 'BlockInput', 'KEYEVENTF', 'VK_MENU', 'SendKeys', 'SendUnicodeText')
function Get-FramePacingInputApis([string] $Text) { return @($framePacingInputApis | Where-Object { $Text.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
if (@(Get-FramePacingInputApis $framePacingText).Count -ne 0) { throw "The frame-pacing harness names another input API: $(@(Get-FramePacingInputApis $framePacingText) -join ', ')." }
foreach ($api in $framePacingInputApis) { if (@(Get-FramePacingInputApis ($framePacingText + "`n[DllImport(`"user32.dll`")] static extern void $api();")).Count -ne 1) { throw "The input-API check missed $api." } }
# Every native call that inserts input or moves the foreground has the worker's stop check (the timeout's
# cancellation, then the input watch) as the statement right before it, on its own line, and there are exactly three
# (Opus and CodeRabbit on #741): the unlock's SendInput, the one SetForegroundWindow and the key probe's SendInput.
# Calls are found in the C# source with its comments and string and character literals blanked, with any whitespace
# before the parenthesis (CodeRabbit on #741), and each call is checked, not each line, so a second call on a guarded
# line fails. Nothing attaches to another thread's input, resets key state or raises a window (the lead on #741): no
# AttachThreadInput, SetKeyboardState or BringWindowToTop at all. The controls: Opus's N1 (a SetForegroundWindow before
# the tick check), a second SetForegroundWindow on the guarded line, the check before the foreground dropped, an
# attach added away from any call, a BringWindowToTop added behind its own check, and a spaced `SetForegroundWindow (`
# in IsForeground, outside the pinned worker (CodeRabbit), each caught.
function Get-FramePacingCsCode([string] $Text) {
    $start = $Text.IndexOf('public static class FramePacingNative', [StringComparison]::Ordinal)
    $end = $Text.IndexOf("`n'@", $start, [StringComparison]::Ordinal)
    $chars = $Text.Substring($start, $end - $start).ToCharArray()
    $i = 0
    while ($i -lt $chars.Length) {
        $c = $chars[$i]
        if ($c -eq [char]'/' -and $i + 1 -lt $chars.Length -and $chars[$i + 1] -eq [char]'/') {
            while ($i -lt $chars.Length -and $chars[$i] -ne [char]"`n") { $chars[$i] = [char]' '; $i++ }
            continue
        }
        if ($c -eq [char]'/' -and $i + 1 -lt $chars.Length -and $chars[$i + 1] -eq [char]'*') {
            while ($i -lt $chars.Length -and -not ($chars[$i] -eq [char]'*' -and $i + 1 -lt $chars.Length -and $chars[$i + 1] -eq [char]'/')) { if ($chars[$i] -ne [char]"`n") { $chars[$i] = [char]' ' }; $i++ }
            if ($i -lt $chars.Length) { $chars[$i] = [char]' '; $chars[$i + 1] = [char]' '; $i += 2 }
            continue
        }
        if ($c -eq [char]'"' -or $c -eq [char]"'") {
            $quote = $c
            $chars[$i] = [char]' '; $i++
            while ($i -lt $chars.Length -and $chars[$i] -ne $quote) {
                if ($chars[$i] -eq [char]'\' -and $i + 1 -lt $chars.Length) { $chars[$i] = [char]' '; $i++ }
                if ($chars[$i] -ne [char]"`n") { $chars[$i] = [char]' ' }
                $i++
            }
            if ($i -lt $chars.Length) { $chars[$i] = [char]' ' }
            $i++
            continue
        }
        $i++
    }
    return [string]::new($chars)
}
function Get-FramePacingUnguardedCalls([string] $Text) {
    $code = Get-FramePacingCsCode $Text
    $count = 0
    foreach ($call in [regex]::Matches($code, '\b(SendInput|SetForegroundWindow|BringWindowToTop)\s*\(')) {
        $lineStart = $code.LastIndexOf("`n", [Math]::Max(0, $call.Index - 1)) + 1
        $prefix = $code.Substring($lineStart, $call.Index - $lineStart)
        if ($prefix -match 'static extern') { continue }
        $count++
        if ($prefix -notmatch '^\s*(if \()?$') { "not on its own line: $($prefix.Trim())$($call.Value)"; continue }
        $previousEnd = [Math]::Max(0, $lineStart - 1)
        $previousStart = $code.LastIndexOf("`n", [Math]::Max(0, $previousEnd - 1)) + 1
        $previous = $code.Substring($previousStart, $previousEnd - $previousStart).Trim()
        # The unlock's race re-read may sit between the gate and its call (Sol and the lead on #746), and only it.
        if ($previous -match '^if \(\(outcome = CursorAway\(aim, +\)\) != null\) return;$') {
            $previousEnd = [Math]::Max(0, $previousStart - 1)
            $previousStart = $code.LastIndexOf("`n", [Math]::Max(0, $previousEnd - 1)) + 1
            $previous = $code.Substring($previousStart, $previousEnd - $previousStart).Trim()
        }
        if ($previous -notmatch '^if \(\(outcome = Halt\(cancel, real, +\)\) != null\) return;$') { "unguarded: $($call.Value)" }
    }
    if ($count -ne 3) { "$count input or foreground calls, not 3" }
    $raising = [regex]::Matches($code, '\b(AttachThreadInput|SetKeyboardState|BringWindowToTop)\s*\(').Count
    if ($raising -ne 0) { "$raising AttachThreadInput, SetKeyboardState or BringWindowToTop names" }
}
$framePacingUnguarded = @(Get-FramePacingUnguardedCalls $framePacingText)
if ($framePacingUnguarded.Count -ne 0) { throw "The native input and foreground calls are not each behind the worker's stop check: $($framePacingUnguarded -join '; ')." }
foreach ($control in @(
        @{ Name = 'Opus''s N1, a SetForegroundWindow before the tick check'; Old = '                long before = LastInputTick();'; New = "                SetForegroundWindow(hwnd);`n                long before = LastInputTick();" }
        @{ Name = 'a second SetForegroundWindow on the guarded line'; Old = '                SetForegroundWindow(hwnd);'; New = '                SetForegroundWindow(hwnd); SetForegroundWindow(hwnd);' }
        @{ Name = 'the check before the foreground dropped'; Old = "                if ((outcome = Halt(cancel, real, `"real-input-before-foreground`")) != null) return;`n                SetForegroundWindow(hwnd);"; New = '                SetForegroundWindow(hwnd);' }
        @{ Name = 'an attach added away from any call'; Old = '                if (now >= 0 && now != before) tick = now;'; New = "                if (now >= 0 && now != before) tick = now;`n                AttachThreadInput(GetCurrentThreadId(), 0, false);" }
        @{ Name = 'a BringWindowToTop behind its own check'; Old = '                SetForegroundWindow(hwnd);'; New = "                SetForegroundWindow(hwnd);`n                if ((outcome = Halt(cancel, real, `"real-input-before-foreground`")) != null) return;`n                BringWindowToTop(hwnd);" }
        @{ Name = 'a spaced SetForegroundWindow in IsForeground (CodeRabbit)'; Old = 'public static bool IsForeground(IntPtr hwnd) { return GetForegroundWindow() == hwnd; }'; New = 'public static bool IsForeground(IntPtr hwnd) { SetForegroundWindow (hwnd); return GetForegroundWindow() == hwnd; }' }
    )) {
    $mutated = $framePacingText.Replace($control.Old, $control.New)
    if ([string]::Equals($mutated, $framePacingText, [StringComparison]::Ordinal)) { throw "The call-site control changed nothing: $($control.Name)." }
    if (@(Get-FramePacingUnguardedCalls $mutated).Count -eq 0) { throw "The call-site check accepted $($control.Name)." }
}
# The unlock's tick and the probe's are each set once on their worker, from the observed tick (Sol on #741: a late
# re-read must not replace it). The control: a re-read before the outcome.
function Test-FramePacingNativeTick([string] $Text) { return [regex]::Matches($Text, '(?<![\w.$])(?<!long )tick = (?!\$)').Count -eq 2 -and [regex]::Matches($Text, '(?m)^                if \(now >= 0 && now != before\) tick = now;$').Count -eq 2 }
if (-not (Test-FramePacingNativeTick $framePacingText)) { throw 'The native worker must set the unlock''s tick once, from the observed tick.' }
if (Test-FramePacingNativeTick ($framePacingText.Replace('                outcome = GetForegroundWindow() == hwnd ? "ok" : "refused";', "                tick = LastInputTick();`n                outcome = GetForegroundWindow() == hwnd ? `"ok`" : `"refused`";"))) { throw 'The native-tick check accepted a re-read before the outcome.' }
# The hooks see nothing but each event's flags and extra info and keep nothing but the counts (the lead, Sol and Opus
# on #741): exactly two installs, each of a proc assigned once, to KeyboardEvent or MouseEvent, whose bodies the rules
# above pin to those two reads and the next hook; an event's memory is read four times in all, at the two callbacks'
# flags and extra info offsets; no code marshals either hook struct; and the hooks come out twice, in the watch thread's finally. Only the outer half's visible branch starts the
# watch, once; no driver and no dry run does. The controls: a lambda installed in place of a callback, a third
# install, a struct marshalled, and Sol's three mutations (a keyboard field retained, a second StartWatch on the dry
# path, both unhook calls deleted), each caught.
function Get-FramePacingHookReads([string] $Text) {
    if ([regex]::Matches($Text, '\bSetWindowsHookExW\(').Count -ne 3) { 'not exactly the declaration and two installs' }
    foreach ($proc in @(@('keyboardProc', 'KeyboardEvent'), @('mouseProc', 'MouseEvent'))) {
        if ([regex]::Matches($Text, "\b$($proc[0]) = ").Count -ne 1 -or -not $Text.Contains("$($proc[0]) = $($proc[1]);")) { "$($proc[0]) is not $($proc[1]), once" }
    }
    if ([regex]::Matches($Text, 'PtrToStructure<(KbdHook|MouseHook)>').Count -ne 0) { 'a hook struct is marshalled' }
    $reads = @([regex]::Matches($Text, 'Marshal\.\w+\(lParam\b[^)]*\)') | ForEach-Object { $_.Value })
    if (($reads -join ' ') -ne 'Marshal.ReadInt32(lParam, 8) Marshal.ReadIntPtr(lParam, 16) Marshal.ReadInt32(lParam, 12) Marshal.ReadIntPtr(lParam, 24)') { "an event's memory is read beyond each callback's flags and extra info ($($reads -join ', '))" }
    if ([regex]::Matches($Text, '\bUnhookWindowsHookEx\(').Count -ne 3 -or -not ($Text -match '\} finally \{\s+if \(kh != IntPtr\.Zero\) UnhookWindowsHookEx\(kh\);\s+if \(mh != IntPtr\.Zero\) UnhookWindowsHookEx\(mh\);')) { 'the hooks do not come out in the watch thread''s finally' }
    $starts = [regex]::Matches($Text, '\[FramePacingNative\]::StartWatch\(')
    if ($starts.Count -ne 1 -or -not ($Text -match '(?s)if \(\$Visible\) \{\s+\[FramePacingNative\]::ResetWatchCounts\(\)\s+Start-FramePacingInputWatch \{ param\(\[string\] \$Name\) \[FramePacingNative\]::StartWatch\(\$Name, 5000, \[IntPtr\]\$inputMarker\) \} \$watchEvent')) { 'the watch is started other than once, in the outer half''s visible branch' }
}
$framePacingHookReads = @(Get-FramePacingHookReads $framePacingText)
if ($framePacingHookReads.Count -ne 0) { throw "The input watch's hooks may read more than each event's flags: $($framePacingHookReads -join '; ')." }
foreach ($control in @(
        @{ Name = 'a lambda installed in place of the keyboard callback'; Old = 'keyboardProc = KeyboardEvent;'; New = 'keyboardProc = (c, w, l) => CallNextHookEx(IntPtr.Zero, c, w, l);' }
        @{ Name = 'a third install'; Old = '                    mh = SetWindowsHookExW(14, mouseProc, module, 0);'; New = "                    mh = SetWindowsHookExW(14, mouseProc, module, 0);`n                    SetWindowsHookExW(2, keyboardProc, module, 0);" }
        @{ Name = 'a hook struct marshalled'; Old = 'static void Classify(bool keyboard, uint flags, IntPtr extra) {'; New = "static KbdHook last;`n    static void Classify(bool keyboard, uint flags, IntPtr extra) { last = Marshal.PtrToStructure<KbdHook>(IntPtr.Zero);" }
        @{ Name = 'Sol''s retained keyboard field'; Old = '    public static IntPtr KeyboardEvent(int code, IntPtr wParam, IntPtr lParam) {'; New = "    static uint lastKey;`n    static void Retain(IntPtr lParam) { lastKey = (uint)Marshal.ReadInt32(lParam, 0); }`n    public static IntPtr KeyboardEvent(int code, IntPtr wParam, IntPtr lParam) {" }
        @{ Name = 'Sol''s second StartWatch on the dry path'; Old = '        [void](New-Item -ItemType Directory -Path $root)'; New = "        if (-not `$Visible) { [void][FramePacingNative]::StartWatch(`$watchEvent, 5000) }`n        [void](New-Item -ItemType Directory -Path `$root)" }
        @{ Name = 'Sol''s deletion of both unhook calls'; Old = "                if (kh != IntPtr.Zero) UnhookWindowsHookEx(kh);`n                if (mh != IntPtr.Zero) UnhookWindowsHookEx(mh);`n"; New = '' }
    )) {
    $mutated = $framePacingText.Replace($control.Old, $control.New)
    if ([string]::Equals($mutated, $framePacingText, [StringComparison]::Ordinal)) { throw "The hook-read control changed nothing: $($control.Name)." }
    if (@(Get-FramePacingHookReads $mutated).Count -eq 0) { throw "The hook-read check accepted $($control.Name)." }
}
# What the harness may not do (#739's list and the bench's fixture paths): start a process through Start-Process or
# Process.Start, touch the clipboard, stop a process by name, build, or start a PowerShell fixture in the copy. The
# control: each forbidden form appended to the text is caught.
$framePacingForbidden = @('Start-Process', 'Diagnostics.Process]::Start', '[Diagnostics.Process]::new', 'Set-Clipboard', 'Get-Clipboard', 'Clipboard]::', 'Stop-Process', 'Get-Process -Name', 'Invoke-InteractiveWin11Build', 'ExecutionPolicy', "'-e'," , 'powershell.exe -')
function Get-FramePacingForbidden([string] $Text) { return @($framePacingForbidden | Where-Object { $Text.Contains($_) }) }
$framePacingFound = @(Get-FramePacingForbidden $framePacingText)
if ($framePacingFound.Count -ne 0) { throw "The frame-pacing harness uses a forbidden form: $($framePacingFound -join ', ')." }
foreach ($form in $framePacingForbidden) {
    if (@(Get-FramePacingForbidden ($framePacingText + "`n$form")).Count -ne 1) { throw "The forbidden-form check missed '$form'." }
}

$framePacingAst = [Management.Automation.Language.Parser]::ParseFile($framePacingScript, [ref]$null, [ref]$null)
function Get-FramePacingFunctionText($Ast, [string] $Name, [string] $Source) {
    $found = @($Ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true))
    if ($found.Count -ne 1) { throw "$Source must define $Name once (found $($found.Count))." }
    return $found[0].Extent.Text
}
# Capture the real summary writer's two JSON outputs in memory. A failure
# after a completed run must withhold that run's timings from pacing.json.
function Test-FramePacingPublication([string] $Writer) {
    Set-StrictMode -Version Latest
    $Visible = $false
    $Runs = 2
    foreach ($name in 'Get-FramePacingExitCode','Get-FramePacingVoidReasons','Test-FramePacingHarnessChanged') {
        . ([scriptblock]::Create((Get-FramePacingFunctionText $framePacingAst $name 'bench-frame-pacing.ps1')))
    }
    . ([scriptblock]::Create($Writer))
    function Get-FramePacingSeries {
        return @{ Pooled=@(17); P95=17; Median=13; MixedBuild=@(); MixedEnvironment=@(); Workloads=@('fixture'); Modes=@(); Groups=@() }
    }
    function Set-Content {
        param([string] $LiteralPath, $Encoding, [Parameter(ValueFromPipeline)] $Value)
        process { $files[(Split-Path -Leaf $LiteralPath)] = $Value | ConvertFrom-Json }
    }
    $build = @{ Head='fixture'; ExeSha256='exe' }
    $good = @{ Run='one'; Status='complete'; Failures=@(); Record=[pscustomobject]@{ HarnessSha256='same'; DisplayMode='dry'; IntervalCount=1; P95Ms=17 } }
    foreach ($status in 'complete','failed') {
        $files = @{}
        $last = @{ Run='two'; Status=$status; Failures=@(); Record=$(if ($status -eq 'complete') { $good.Record }) }
        $exitCode = Write-FramePacingSummary $repoRoot $build @($good,$last) $null $null $false $false 'same' 6>$null
        $public = $files['pacing.json']
        if ($status -eq 'complete') {
            if ($exitCode -ne 0 -or $public.dry_run_p95_ms -ne 17 -or $files.Count -ne 1) { throw 'Clean dry run lost its timing.' }
        } elseif ($exitCode -ne 1 -or $public.PSObject.Properties.Name -contains 'dry_run_p95_ms' -or
            $public.Verdict -cne 'failed' -or $public.ExitCode -ne 1 -or $public.Reasons -notcontains 'run-failed' -or
            $public.PSObject.Properties.Name -match 'p95|median|intervals|runs|groups' -or
            $files['diagnostics.json'].Runs[0].p95_ms -ne 17 -or $null -ne $files['diagnostics.json'].dry_run_p95_ms) {
            return $false
        }
    }
    # Exercise the measurement writer without a desktop or an input watch.
    $Visible = $true
    foreach ($inputCount in 0,1) {
        $files = @{}
        $exitCode = Write-FramePacingSummary $repoRoot $build @($good,$good) $inputCount 0 $false $false 'same' 6>$null
        $public = $files['pacing.json']
        if ($inputCount -eq 0) {
            if ($exitCode -ne 0 -or $public.frame_time_p95_ms -ne 17 -or $public.frame_time_median_ms -ne 13) { return $false }
        } elseif ($exitCode -ne 2 -or $public.PSObject.Properties.Name -match 'p95|median|intervals|runs|groups' -or
            $public.Verdict -cne 'voided' -or $public.ExitCode -ne 2 -or $public.Reasons -notcontains 'hook-count') {
            return $false
        }
    }
    return $true
}
$summaryWriter = Get-FramePacingFunctionText $framePacingAst 'Write-FramePacingSummary' 'bench-frame-pacing.ps1'
if (-not (Test-FramePacingPublication $summaryWriter) -or
    (Test-FramePacingPublication $summaryWriter.Replace('$inputSeen = $Visible -and', '$inputSeen = $false -and')) -or
    (Test-FramePacingPublication $summaryWriter.Replace('$withheld = $voided -or $exitCode -ne 0','$withheld = $voided'))) {
    throw 'The frame pacing verdict must distinguish completed, failed and input-voided series.'
}

# A C# member's text from its signature through its closing brace (braces balanced, as these members' are).
function Get-FramePacingCsMember([string] $Text, [string] $Signature, [string] $Source) {
    $start = $Text.IndexOf($Signature, [StringComparison]::Ordinal)
    if ($start -lt 0) { throw "$Source has no '$Signature'." }
    if ($Text.IndexOf($Signature, $start + 1, [StringComparison]::Ordinal) -ge 0) { throw "$Source has '$Signature' twice." }
    $depth = 0
    for ($i = $Text.IndexOf('{', $start); $i -lt $Text.Length; $i++) {
        if ($Text[$i] -eq '{') { $depth++ }
        elseif ($Text[$i] -eq '}') { $depth--; if ($depth -eq 0) { return $Text.Substring($start, $i - $start + 1) } }
    }
    throw "$Source's '$Signature' is unbalanced."
}
# The hook and foreground code, pinned member for member (Opus and the lead on #741): the callbacks, Classify, the
# watch's start, stop and wait, its openers and read, the foreground and key-probe workers, their stop check, tick wait
# and verdict, the foreground reads, the two inputs, the posted key and the display read, each by the SHA-256 of its
# text. A change to any of them fails here until it has been reviewed and
# the pin updated. With the counts and the gates' bodies above, Opus's mutations are the controls: a callback keeping
# key codes (P1) or writing positions to a file (P2), a callback returning 1, which swallows input system-wide (P3,
# Q7), a second StartWatch in the driver (P5), a StopWatch that posts no WM_QUIT (P6), a hook thread that sleeps
# instead of pumping (P14), either port's RealInputSeen returning $false (P7, P8), and DisplayPower returning 1 (N9).
$framePacingMemberPins = @(
        @{ Signature = 'static void Classify(bool keyboard, uint flags, IntPtr extra)'; Sha256 = 'f91f573b0c0a25af0fda64a08502a82a67c1260ca0fa254b7071d3584427535b' }
        @{ Signature = 'public static IntPtr KeyboardEvent(int code, IntPtr wParam, IntPtr lParam)'; Sha256 = '79b93ded02cf636ed9f4e4c3ef40a7e1d8b96e6f050c005544d92cf29694a10d' }
        @{ Signature = 'public static IntPtr MouseEvent(int code, IntPtr wParam, IntPtr lParam)'; Sha256 = 'cd306b59f0ae8236bbfb734dd50c783c209433e4a8bc8775110c52d35477fba1' }
        @{ Signature = 'public static bool StartWatch(string eventName, int ms, IntPtr marker)'; Sha256 = '9b842cdf095f2ebc9426680364a55387ce1b41b587f0817e1ac866f4d8ed99a0' }
        @{ Signature = 'public static bool StopWatch()'; Sha256 = '6c590b35b80b0f03b2dc5be2b64255a00440fb6c028682b46514c2ec460eaf29' }
        @{ Signature = 'public static int Supervise(IntPtr latch, IntPtr process, IntPtr job, uint ms, out long observed, out long closed)'; Sha256 = '5a20daeca3cebdf16bb7b2a735491cc21fe355499711020b9a3b0b3a2ff68df2' }
        @{ Signature = 'public static int SuperviseDriver(IntPtr process, IntPtr job, uint ms, out long observed, out long closed)'; Sha256 = 'cfefbb2148da9b667465920a7d4881dc06fa69269246807e6ae29b165eb67208' }
        @{ Signature = 'public static IntPtr OpenWatch(string eventName)'; Sha256 = '0373a180689d836df904323b188c9902c36ca0e9ab4707ea0f8804cca959d682' }
        @{ Signature = 'public static IntPtr OpenMouseWatch(string eventName)'; Sha256 = '159b7ce4c47631883241b4759dc41fbe53a4ce168e17e07be1aa13b63e6c34ed' }
        @{ Signature = 'public static IntPtr OpenKeyWatch(string eventName)'; Sha256 = '73d5af8719166d57a9bd0fb47a3045750b85fb82f33d37b69cbbaf5f05c19c15' }
        @{ Signature = 'public static bool RealInputSignalled(IntPtr watch)'; Sha256 = '1921ddf3bf09c7aea7a5b5710f7f16f4006b309ed7b9206a0bb8940c49c065fc' }
        @{ Signature = 'public static string Foreground(IntPtr hwnd, int pid, int boundMs, long expectedTick, IntPtr watch, IntPtr mouseWatch, IntPtr marker, out long unlockTick)'; Sha256 = 'e9553fcd9fd3154255630f4a96bccf94e4bd5bd402edf5e09c86cb175455f162' }
        @{ Signature = 'public static string KeyProbe(IntPtr hwnd, int pid, int boundMs, long expectedTick, IntPtr watch, IntPtr keyWatch, IntPtr marker, out long probeTick)'; Sha256 = 'd54a1c5579311d2b943f36453928d790aca899f364952249faebf760ed515548' }
        @{ Signature = 'static string Halt(ManualResetEvent cancel, IntPtr watch, string why)'; Sha256 = '42855e03813a7961e466546f15dcf67d8d454dd028bff3a74af4ee7aaf6a62b6' }
        @{ Signature = 'static long WaitTickMove(long before, int ms)'; Sha256 = '32ee3d13b32a364382c9b7165f6ce063514f2e25f4ed0074966adcae16476b3c' }
        @{ Signature = 'public static string ProbeSeen(string what, long before, long now, bool hookSaw)'; Sha256 = '3f9f59b1e4ce02d654024eb96be86aabf2ff85ae1df0a9fa462086583da1380c' }
        @{ Signature = 'public static bool IsForeground(IntPtr hwnd)'; Sha256 = '1b0c0e41083dc1ad1ab7b3a6f0f0e6cc7328e4b53b9580b86cb1431fe50d29ec' }
        @{ Signature = 'public static bool AnyForeground()'; Sha256 = '78b4b2029bf02381ef0c9518f62c7f7fc739f903e7f8f8330a407d9fb7680984' }
        @{ Signature = 'static Input[] UnlockInput(IntPtr marker, int nx, int ny)'; Sha256 = '333e7eae95bfba81ad231d91df0f87b305821189d1a9af33a5bb79d8e205ae76' }
        @{ Signature = 'static Input[] UnlockHere(IntPtr marker, out CursorPoint aim)'; Sha256 = 'a534bdaa2b6eb36260638c25af34855a9df72607ad1f414da702960c9c3f4a3d' }
        @{ Signature = 'static string CursorAway(CursorPoint aim, string why)'; Sha256 = '63e229e124aec12dd1e663d8d2660b9f5fb0bb664ad653978090c7dff03e3706' }
        @{ Signature = 'static KeyInput[] KeyProbeInput(IntPtr marker)'; Sha256 = '70a417192acfcb6532d6d12c5f8fbe515e101fee13054cff88f83bfe586eda91' }
        @{ Signature = 'public static void PostKey(IntPtr h, int pid, int vk)'; Sha256 = '9cf7bc2816f4492123db1ed2270c65433a0c337cad627c2f128059d7a190e505' }
        @{ Signature = 'public static int DisplayPower(int ms)'; Sha256 = '2c687c50bea3d35f78d113c2481753582d52c27cddb3cb6a3a760d9f9a18fab7' }
)
function Get-FramePacingHookProblems([string] $Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    foreach ($pin in $framePacingMemberPins) {
        $start = $Text.IndexOf($pin.Signature, [StringComparison]::Ordinal)
        if ($start -lt 0) { "no $($pin.Signature)"; continue }
        $member = Get-FramePacingCsMember $Text $pin.Signature 'bench-frame-pacing.ps1'
        $hash = ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($member.Replace("`r`n", "`n"))) | ForEach-Object { $_.ToString('x2') }) -join ''
        if (-not [string]::Equals($hash, $pin.Sha256, [StringComparison]::Ordinal)) { "$($pin.Signature) changed (SHA-256 $hash)" }
    }
    foreach ($body in @('-Name RealInputSeen -Value { [FramePacingNative]::RealInputSignalled($this.Watch) }', '-Name RealInputSeen -Value { [FramePacingNative]::RealInputs() -gt 0 }')) {
        if (-not $Text.Contains($body)) { "a port's RealInputSeen is not '$body'" }
    }
    @(Get-FramePacingHookReads $Text)
}
$framePacingHookProblems = @(Get-FramePacingHookProblems $framePacingText)
if ($framePacingHookProblems.Count -ne 0) { throw "The hook and foreground code is not the reviewed code: $($framePacingHookProblems -join '; '). Review the change, then update its pin." }
$framePacingHookControls = @(
    @{ Name = 'P1, a callback keeping key codes'; Old = '        if (code >= 0) Classify(true, (uint)Marshal.ReadInt32(lParam, 8), Marshal.ReadIntPtr(lParam, 16));'; New = '        if (code >= 0) { Keys[(uint)Marshal.ReadInt32(lParam, 12)] = (uint)Marshal.ReadInt32(lParam, 0); Classify(true, (uint)Marshal.ReadInt32(lParam, 8), Marshal.ReadIntPtr(lParam, 16)); }' }
    @{ Name = 'P2, a callback writing positions to a file'; Old = '        if (code >= 0) Classify(false, (uint)Marshal.ReadInt32(lParam, 12), Marshal.ReadIntPtr(lParam, 24));'; New = '        if (code >= 0) { System.IO.File.AppendAllText(System.IO.Path.GetTempFileName(), Marshal.ReadInt32(lParam, 0) + "," + Marshal.ReadInt32(lParam, 4)); Classify(false, (uint)Marshal.ReadInt32(lParam, 12), Marshal.ReadIntPtr(lParam, 24)); }' }
    @{ Name = 'P3, the mouse callback returning 1'; Old = "        if (code >= 0) Classify(false, (uint)Marshal.ReadInt32(lParam, 12), Marshal.ReadIntPtr(lParam, 24));`n        return CallNextHookEx(IntPtr.Zero, code, wParam, lParam);"; New = "        if (code >= 0) Classify(false, (uint)Marshal.ReadInt32(lParam, 12), Marshal.ReadIntPtr(lParam, 24));`n        return new IntPtr(1);" }
    @{ Name = 'Q7, the keyboard callback returning 1'; Old = "        if (code >= 0) Classify(true, (uint)Marshal.ReadInt32(lParam, 8), Marshal.ReadIntPtr(lParam, 16));`n        return CallNextHookEx(IntPtr.Zero, code, wParam, lParam);"; New = "        if (code >= 0) Classify(true, (uint)Marshal.ReadInt32(lParam, 8), Marshal.ReadIntPtr(lParam, 16));`n        return new IntPtr(1);" }
    @{ Name = 'P5, a second StartWatch in the driver'; Old = '        $port = New-FramePacingPort $watch $mouseWatch $keyWatch $InputMarker'; New = "        `$port = New-FramePacingPort `$watch `$mouseWatch `$keyWatch `$InputMarker`n        [void][FramePacingNative]::StartWatch('Local\fp', 5000, [IntPtr]1)" }
    @{ Name = 'R1, IsForeground returning false (Opus)'; Old = 'public static bool IsForeground(IntPtr hwnd) { return GetForegroundWindow() == hwnd; }'; New = 'public static bool IsForeground(IntPtr hwnd) { return false; }' }
    @{ Name = 'the marker ignored, so another program''s injected event proves a dead hook alive'; Old = 'if (inputMarker == IntPtr.Zero || extra != inputMarker) return;'; New = '' }
    @{ Name = 'P6, a StopWatch that posts no WM_QUIT'; Old = '            if (tid != 0) PostThreadMessageW(tid, 0x0012, IntPtr.Zero, IntPtr.Zero); // WM_QUIT'; New = '' }
    @{ Name = 'P14, a hook thread that sleeps instead of pumping'; Old = '{ Msg msg; while (GetMessageW(out msg, IntPtr.Zero, 0, 0) > 0) { } }'; New = '{ while (!cancel.WaitOne(0)) Thread.Sleep(100); }' }
    @{ Name = 'P7, the driver port''s RealInputSeen returning $false'; Old = '-Name RealInputSeen -Value { [FramePacingNative]::RealInputSignalled($this.Watch) }'; New = '-Name RealInputSeen -Value { $false }' }
    @{ Name = 'P8, the outer port''s RealInputSeen returning $false'; Old = '-Name RealInputSeen -Value { [FramePacingNative]::RealInputs() -gt 0 }'; New = '-Name RealInputSeen -Value { $false }' }
    @{ Name = 'N9, DisplayPower returning 1'; Old = "t.Join(ms + 1000);`n        return state;"; New = "t.Join(ms + 1000);`n        return 1;" }
)
foreach ($control in $framePacingHookControls) {
    $mutated = $framePacingText.Replace($control.Old, $control.New)
    if ([string]::Equals($mutated, $framePacingText, [StringComparison]::Ordinal)) { throw "The hook-pin control changed nothing: $($control.Name)." }
    if (@(Get-FramePacingHookProblems $mutated).Count -eq 0) { throw "The hook pins accepted $($control.Name)." }
}

# The pure functions, run in a child scope with the harness's constants (evaluated from its `$script:` assignment
# lines; the runner's script scope is restored afterwards, values and existence both).
# The visible run's gates are constants among them (Opus on #741): 300 s with no input, a 5 s foreground bound, a 5 s
# response bound, notifications accepted (5) and the display on (1), and the 1 s drain before the window's one
# snapshot. Opus's mutations are the controls: the idle time cut to 60 s and the bound raised to ten minutes are
# caught, and no parameter may lower the idle time.
$framePacingConstantNames = @('Cols', 'Rows', 'GridRows', 'FontFamily', 'FontSize', 'PayloadWorkload', 'PayloadBytes', 'PayloadSeed', 'IntervalCapacity', 'QuietMs', 'EchoQuietMs', 'QuietBusyPercent', 'MinIdleSeconds', 'ForegroundBoundMs', 'ResponseBoundMs', 'NotificationsAccepted', 'DisplayOn', 'DrainMs', 'DriverDeadlineMs', 'StagingBoundMs', 'RunBoundMs')
function Get-FramePacingConstantLines([string] $Text) {
    foreach ($name in $framePacingConstantNames) {
        $found = @([regex]::Matches($Text, "(?m)^\`$script:$name = (\d+|'[A-Za-z]+')[ \t]*$"))
        if ($found.Count -ne 1) { throw "The frame-pacing harness must assign `$script:$name a constant exactly once." }
        $found[0].Value.Trim()
    }
}
function Get-FramePacingConstantValues([string] $Text) {
    return (@(Get-FramePacingConstantLines $Text) | ForEach-Object { $_ -replace '^\$script:(\w+) = ''?([^'']*)''?$', '$1=$2' }) -join ' '
}
$framePacingConstantLines = @(Get-FramePacingConstantLines $framePacingText)
$framePacingPinned = 'Cols=140 Rows=45 GridRows=43 FontFamily=Consolas FontSize=16 PayloadWorkload=stream PayloadBytes=4194304 PayloadSeed=121 IntervalCapacity=2048 QuietMs=1000 EchoQuietMs=500 QuietBusyPercent=30 MinIdleSeconds=300 ForegroundBoundMs=5000 ResponseBoundMs=5000 NotificationsAccepted=5 DisplayOn=1 DrainMs=1000 DriverDeadlineMs=1800000 StagingBoundMs=300000 RunBoundMs=2100000'
if (-not (Test-FramePacingOrdinal (Get-FramePacingConstantValues $framePacingText) $framePacingPinned)) { throw "The frame-pacing constants changed: $(Get-FramePacingConstantValues $framePacingText)" }
foreach ($control in @(@('$script:MinIdleSeconds = 300', '$script:MinIdleSeconds = 60'), @('$script:ForegroundBoundMs = 5000', '$script:ForegroundBoundMs = 600000'), @('$script:QuietBusyPercent = 30', '$script:QuietBusyPercent = 100'), @('$script:RunBoundMs = 2100000', '$script:RunBoundMs = 60000'))) {
    $mutated = $framePacingText.Replace($control[0], $control[1])
    if ([string]::Equals($mutated, $framePacingText, [StringComparison]::Ordinal)) { throw "The constants control changed nothing: $($control[1])." }
    if (Test-FramePacingOrdinal (Get-FramePacingConstantValues $mutated) $framePacingPinned) { throw "The constants check accepted $($control[1])." }
}
if ($framePacingText -match '(?i)\[int\]\s*\$MinIdleSeconds') { throw 'The idle time must be the pinned constant, never a parameter.' }
# A run's bound is the driver's deadline plus the staging bound, each enforced (Sol on #741).
$framePacingConstant = { param([string] $Name) [long]([regex]::Match($framePacingText, "(?m)^\`$script:$Name = (\d+)").Groups[1].Value) }
if ((& $framePacingConstant 'RunBoundMs') -ne (& $framePacingConstant 'DriverDeadlineMs') + (& $framePacingConstant 'StagingBoundMs')) { throw 'RunBoundMs must be DriverDeadlineMs plus StagingBoundMs.' }
if (($framePacingText.Replace('[ValidateRange(0, 3600)] [int] $QuietWaitSeconds = 900,', "[ValidateRange(0, 3600)] [int] `$QuietWaitSeconds = 900,`n    [ValidateRange(0, 3600)] [int] `$MinIdleSeconds = 0,")) -notmatch '(?i)\[int\]\s*\$MinIdleSeconds') { throw 'The idle-parameter control changed nothing.' }
$framePacingSaved = @{}
foreach ($name in $framePacingConstantNames + @('Utf8', 'MouseHookMissed', 'KeyHookMissed')) {
    $existing = Get-Variable -Scope Script -Name $name -ErrorAction SilentlyContinue
    $framePacingSaved[$name] = [pscustomobject]@{ Existed = $null -ne $existing; Value = $(if ($null -ne $existing) { $existing.Value } else { $null }) }
}
try {
    . ([scriptblock]::Create(($framePacingConstantLines -join "`n")))
    $script:Utf8 = [Text.UTF8Encoding]::new($false)
    # The two hook-miss refusals, by name (Greptile on #741), which the driver throws and the outer half recognizes.
    $framePacingHookLines = @([regex]::Matches($framePacingText, "(?m)^\`$script:(?:MouseHookMissed|KeyHookMissed) = '(?:[^']|'')*'[ \t]*$") | ForEach-Object { $_.Value.Trim() })
    if ($framePacingHookLines.Count -ne 2) { throw 'The frame-pacing harness must name each hook-miss refusal once.' }
    . ([scriptblock]::Create(($framePacingHookLines -join "`n")))
    $framePacingActual = ($framePacingConstantNames | ForEach-Object { "$_=$((Get-Variable -Scope Script -Name $_).Value)" }) -join ' '
    if (-not (Test-FramePacingOrdinal $framePacingActual $framePacingPinned)) { throw "The frame-pacing workload's constants changed ($framePacingActual); runs before and after the change are not comparable." }
    $framePacingCases = & {
        # Every extracted function runs under the harness's own StrictMode and error preference (CodeRabbit on #741:
        # a test without them passes code the harness throws on).
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        foreach ($name in @('New-FramePacingConfigText', 'Test-FramePacingConfigBytes', 'Get-FramePacingExpectedArgv', 'Test-WorkingSetArgv', 'Get-FramePacingVisibleRefusal', 'Get-FramePacingLockNeedMs', 'Get-FramePacingLockShortfall', 'Invoke-FramePacingKeyProbe', 'Test-FramePacingInputGate', 'Assert-FramePacingInputGate', 'Invoke-FramePacingForeground', 'Start-FramePacingInputWatch')) {
            . ([scriptblock]::Create((Get-FramePacingFunctionText $framePacingAst $name 'bench-frame-pacing.ps1')))
        }
        $cases = [Collections.Generic.List[string]]::new()

        # The config: exactly the harness's lines. One command, System32's cmd.exe with /D; no initial-command; the
        # clipboard denied and copy-on-select off; OpenGL; every default binding cleared first; only F5 and F6, each
        # a text action; no PowerShell anywhere. The controls are configs a careless edit would produce.
        $cmd = Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe'
        function Test-FramePacingConfigShape([string] $Text, [string] $Run) {
            $lines = @($Text -split "`n" | Where-Object { $_ -ne '' })
            $commands = @($lines | Where-Object { $_ -match '^\s*command\s*=' })
            if ($commands.Count -ne 1 -or -not (Test-FramePacingOrdinal $commands[0] "command = direct:$cmd /D")) { return $false }
            if (@($lines | Where-Object { $_ -match '^\s*initial-command\s*=' }).Count -ne 0) { return $false }
            foreach ($want in @('auto-update = off', 'clipboard-read = deny', 'clipboard-write = deny', 'copy-on-select = false', 'renderer = opengl', 'cursor-style-blink = false', "working-directory = $(Join-Path $Run 'work')")) {
                if (@($lines | Where-Object { Test-FramePacingOrdinal $_ $want }).Count -ne 1) { return $false }
            }
            if (@($lines | Where-Object { $_ -match '(?i)powershell|pwsh' }).Count -ne 0) { return $false }
            # Every default binding cleared first, then exactly F5's and F6's text under each of the eight modifier
            # chords, in order, each once (CodeRabbit on #741: a swap or a repeat must fail).
            $keybinds = @($lines | Where-Object { $_ -match '^\s*keybind\s*=' })
            $chords = @('', 'shift+', 'ctrl+', 'alt+', 'ctrl+shift+', 'alt+shift+', 'ctrl+alt+', 'ctrl+alt+shift+')
            $want = @('keybind = clear') + @(foreach ($pair in @(@('f5', 'text:type stream.bin & echo.>done.flag'), @('f6', 'text:\r'))) { foreach ($chord in $chords) { "keybind = $chord$($pair[0])=$($pair[1])" } })
            return Test-FramePacingOrdinal ($keybinds -join "`n") ($want -join "`n")
        }
        $run = 'C:\fp contract\run-1'
        $config = New-FramePacingConfigText $run
        if (-not (Test-FramePacingConfigShape $config $run)) { throw "The generated config is not the harness's shape:`n$config" }
        $controls = @(
            @{ Name = 'an initial-command line'; Text = $config + "initial-command = direct:$cmd /D /K echo`n" }
            @{ Name = 'cmd without /D'; Text = $config.Replace("command = direct:$cmd /D", "command = direct:$cmd") }
            @{ Name = 'a PowerShell shell'; Text = $config.Replace("command = direct:$cmd /D", 'command = pwsh.exe -NoProfile') }
            @{ Name = 'the clipboard allowed'; Text = $config.Replace('clipboard-read = deny', 'clipboard-read = allow') }
            @{ Name = 'a copy binding'; Text = $config + "keybind = f7=copy_to_clipboard`n" }
            @{ Name = 'Direct3D 11'; Text = $config.Replace('renderer = opengl', 'renderer = d3d11') }
            @{ Name = 'a binding before the clear'; Text = $config.Replace('keybind = clear', "keybind = f8=new_tab`nkeybind = clear") }
            @{ Name = 'F5''s and F6''s actions swapped'; Text = $config.Replace('f5=text:type stream.bin & echo.>done.flag', 'f5=TMP').Replace('f6=text:\r', 'f6=text:type stream.bin & echo.>done.flag').Replace('f5=TMP', 'f5=text:\r') }
            @{ Name = 'a repeated binding in place of a chord'; Text = $config.Replace('keybind = alt+f6=text:\r', 'keybind = f6=text:\r') }
            @{ Name = 'no producer end file'; Text = $config.Replace(' & echo.>done.flag', '') }
        )
        foreach ($control in $controls) {
            if ([string]::Equals($control.Text, $config, [StringComparison]::Ordinal)) { throw "The config control changed nothing: $($control.Name)." }
            if (Test-FramePacingConfigShape $control.Text $run) { throw "The config check accepted $($control.Name)." }
        }
        $staged = Join-Path ([IO.Path]::GetTempPath()) ('fp-config-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ghostty')
        try {
            [IO.File]::WriteAllText($staged, $config, $script:Utf8)
            if (-not (Test-FramePacingConfigBytes $staged $run)) { throw 'The config bytes check refused the harness''s own config.' }
            if (Test-FramePacingConfigBytes $staged 'C:\fp contract\run-2') { throw 'The config bytes check accepted another run''s config.' }
            [IO.File]::WriteAllText($staged, $config.Replace('clipboard-write = deny', "clipboard-write = deny`ncopy-on-select = true"), $script:Utf8)
            if (Test-FramePacingConfigBytes $staged $run) { throw 'The config bytes check accepted an added line.' }
        } finally { Remove-Item -LiteralPath $staged -ErrorAction SilentlyContinue }
        $cases.Add('config (shape: initial-command, no /D, PowerShell, clipboard allowed, copy binding, D3D11, binding before clear, F5/F6 swapped, a repeated binding, no done.flag; bytes: exact, other run, added line)')

        # The argv: the pinned list, exactly; an added shell, an -e command, a reordered pair and a missing config
        # file are refused.
        $argv = @(Get-FramePacingExpectedArgv 'C:\c\noctty.exe' 'noctty-interactive-x' 'C:\c\config.ghostty')
        $pinned = @('C:\c\noctty.exe', '--linux-cgroup=always', '--linux-cgroup-hard-fail=true', '--windows-job-object-kill-on-close=true', '--single-instance=false', '--class=noctty-interactive-x', '--window-save-state=never', '--clipboard-read=deny', '--clipboard-write=deny', '--config-default-files=false', '--config-file=C:\c\config.ghostty')
        if (-not (Test-FramePacingOrdinal ($argv -join "`n") ($pinned -join "`n"))) { throw "The expected argv changed: $($argv -join ' ')" }
        if (-not (Test-WorkingSetArgv $pinned $argv)) { throw 'The argv check refused the expected list.' }
        foreach ($bad in @(@($pinned + '--command=cmd.exe'), @($pinned + @('-e', 'cmd.exe')), @($pinned[0..5] + $pinned[7] + $pinned[6] + $pinned[8..10]), @($pinned[0..9]))) {
            if (Test-WorkingSetArgv $bad $argv) { throw "The argv check accepted $($bad -join ' ')." }
        }
        $cases.Add('argv (pinned, exact; added --command, -e, reordered, no config file)')

        # The visible part's refusal: only Default, the input desktop, composed, local and idle passes.
        $ok = [pscustomobject]@{ OwnDesktop = 'Default'; InputDesktop = 'Default'; Composition = 1; RemoteSession = $false; NotificationState = 5; DisplayPower = 1; ScreenSaverRunning = 0; ForegroundLockTimeoutMs = 2147483647; ForegroundLockNeededMs = 10800000; IdleMs = 400000; MinIdleMs = 300000; LastInputTick = 77; QuietSinceTick = -1 }
        if ($null -ne (Get-FramePacingVisibleRefusal $ok)) { throw 'The visible check refused an idle, unlocked, composed local Default.' }
        $refusals = @(
            @{ Name = 'a private desktop'; Facts = @{ OwnDesktop = 'noctty-fp-1' } }
            @{ Name = 'a locked session'; Facts = @{ InputDesktop = $null } }
            @{ Name = 'another input desktop'; Facts = @{ InputDesktop = 'Winlogon' } }
            @{ Name = 'no composition'; Facts = @{ Composition = 0 } }
            @{ Name = 'an unreadable composition'; Facts = @{ Composition = -1 } }
            @{ Name = 'a remote session'; Facts = @{ RemoteSession = $true } }
            @{ Name = 'a full-screen app'; Facts = @{ NotificationState = 2 } }
            @{ Name = 'presentation mode'; Facts = @{ NotificationState = 4 } }
            @{ Name = 'an unreadable notification state'; Facts = @{ NotificationState = -1 } }
            @{ Name = 'the display off'; Facts = @{ DisplayPower = 0 } }
            @{ Name = 'the display dimmed'; Facts = @{ DisplayPower = 2 } }
            @{ Name = 'an unreadable display state'; Facts = @{ DisplayPower = -1 } }
            @{ Name = 'a screen saver (Opus on #741)'; Facts = @{ ScreenSaverRunning = 1 } }
            @{ Name = 'an unreadable screen-saver state'; Facts = @{ ScreenSaverRunning = -1 } }
            @{ Name = 'no foreground lock (Sol on #741)'; Facts = @{ ForegroundLockTimeoutMs = 0 } }
            @{ Name = 'the default 200,000 ms lock with the 300 s idle requirement (Greptile on #741)'; Facts = @{ ForegroundLockTimeoutMs = 200000; ForegroundLockNeededMs = (Get-FramePacingLockNeedMs 300000 300000 1) } }
            @{ Name = 'a lock equal to the series'' bound'; Facts = @{ ForegroundLockTimeoutMs = 10800000 } }
            @{ Name = 'no lock bound'; Facts = @{ ForegroundLockNeededMs = -1 } }
            @{ Name = 'an unreadable foreground lock'; Facts = @{ ForegroundLockTimeoutMs = -1 } }
            @{ Name = 'recent input'; Facts = @{ IdleMs = 299999 } }
            @{ Name = 'an unreadable idle time'; Facts = @{ IdleMs = -1 } }
            @{ Name = 'input since the series'' tick'; Facts = @{ QuietSinceTick = 76; IdleMs = 400000 } }
        )
        foreach ($case in $refusals) {
            $facts = $ok.PSObject.Copy()
            foreach ($key in $case.Facts.Keys) { $facts.$key = $case.Facts[$key] }
            if ($null -eq (Get-FramePacingVisibleRefusal $facts)) { throw "The visible check accepted $($case.Name)." }
        }
        # A later run of a visible series: the harness's own unlock made the idle time short, and the tick it saw then
        # is still the session's last input, so the run may go on.
        $later = $ok.PSObject.Copy(); $later.IdleMs = 2000; $later.QuietSinceTick = 77
        if ($null -ne (Get-FramePacingVisibleRefusal $later)) { throw 'The visible check refused a later run whose only input since the series'' tick was its own unlock.' }
        $above = $ok.PSObject.Copy(); $above.ForegroundLockNeededMs = Get-FramePacingLockNeedMs 300000 300000 5; $above.ForegroundLockTimeoutMs = $above.ForegroundLockNeededMs + 1
        if ($null -ne (Get-FramePacingVisibleRefusal $above)) { throw 'The visible check refused a foreground lock above the series'' bound.' }
        # The bound itself (Greptile on #741): the idle time seen, at least the minimum, plus each run's longest. The
        # control: a bound that ignores the number of runs.
        $needCases = @(@(400000, 300000, 5, (400000 + 5 * 2100000)), @(1000, 300000, 1, (300000 + 2100000)), @(-1, 300000, 50, (300000 + 50 * 2100000)))
        function Get-FramePacingNeedMiss { foreach ($case in $needCases) { $got = Get-FramePacingLockNeedMs $case[0] $case[1] $case[2]; if ($got -ne $case[3]) { return "idle $($case[0]), $($case[2]) runs: $got, not $($case[3])" } }; return $null }
        $needMiss = Get-FramePacingNeedMiss
        if ($needMiss) { throw "The lock bound: $needMiss." }
        $needText = Get-FramePacingFunctionText $framePacingAst 'Get-FramePacingLockNeedMs' 'bench-frame-pacing.ps1'
        $needControl = $needText.Replace(' + [long]$Runs * [long]$script:RunBoundMs', ' + [long]$script:RunBoundMs')
        if ([string]::Equals($needControl, $needText, [StringComparison]::Ordinal)) { throw 'The lock-bound control changed nothing.' }
        & { . ([scriptblock]::Create($needControl)); if ($null -eq (Get-FramePacingNeedMiss)) { throw 'The lock-bound cases accepted a bound that ignores the runs.' } }
        $refusalText = Get-FramePacingFunctionText $framePacingAst 'Get-FramePacingVisibleRefusal' 'bench-frame-pacing.ps1'
        $tickControl = $refusalText.Replace('if ($Facts.LastInputTick -ne $Facts.QuietSinceTick)', 'if ($false)')
        if ([string]::Equals($tickControl, $refusalText, [StringComparison]::Ordinal)) { throw 'The tick control changed nothing.' }
        & { . ([scriptblock]::Create($tickControl)); $moved = $ok.PSObject.Copy(); $moved.QuietSinceTick = 76; if ($null -ne (Get-FramePacingVisibleRefusal $moved)) { throw 'The tick control did not accept input since the series'' tick.' } }
        $refusalControl = $refusalText.Replace('if ($Facts.IdleMs -lt 0 -or $Facts.IdleMs -lt $Facts.MinIdleMs)', 'if ($false)')
        if ([string]::Equals($refusalControl, $refusalText, [StringComparison]::Ordinal)) { throw 'The visible-check control changed nothing.' }
        & { . ([scriptblock]::Create($refusalControl)); $recent = $ok.PSObject.Copy(); $recent.IdleMs = 1000; if ($null -ne (Get-FramePacingVisibleRefusal $recent)) { throw 'The visible-check control did not accept recent input.' } }
        $lockControl = $refusalText.Replace('if ($lockShortfall) {', 'if ($false) {')
        if ([string]::Equals($lockControl, $refusalText, [StringComparison]::Ordinal)) { throw 'The foreground-lock control changed nothing.' }
        & { . ([scriptblock]::Create($lockControl)); $unlocked = $ok.PSObject.Copy(); $unlocked.ForegroundLockTimeoutMs = 0; if ($null -ne (Get-FramePacingVisibleRefusal $unlocked)) { throw 'The foreground-lock control did not accept a lock of 0.' } }
        $cases.Add('visible-refusal (idle Default; private, locked, other input desktop, no or unreadable composition, remote, a full-screen app, presentation mode, the display off or dimmed, a screen saver or an unreadable one, a foreground lock of 0 or unreadable, the default 200,000 ms with the 300 s idle requirement, equal to the series'' bound, or with no bound, recent or unreadable input, input since the series'' tick; a later run after its own unlock; a lock above the bound admitted; the bound tabled; idle, tick, foreground-lock and run-blind bound controls)')

        # The foreground lock against what the series still needs (Greptile and Sol on #741): Sol's fixture, a finite
        # lock with the idle time already past the bound, refuses; a lock just under the need, or equal to it, refuses;
        # one above it, and this machine's, admit. The control: a lock equal to the need admitted.
        $shortfallCases = @(
            @{ Want = $true; Args = @(2400001, (Get-FramePacingLockNeedMs 2400002 300000 1)) }
            @{ Want = $true; Args = @(((Get-FramePacingLockNeedMs 300000 300000 5) - 1), (Get-FramePacingLockNeedMs 300000 300000 5)) }
            @{ Want = $true; Args = @((Get-FramePacingLockNeedMs 300000 300000 5), (Get-FramePacingLockNeedMs 300000 300000 5)) }
            @{ Want = $false; Args = @(((Get-FramePacingLockNeedMs 300000 300000 5) + 1), (Get-FramePacingLockNeedMs 300000 300000 5)) }
            @{ Want = $false; Args = @(2147483647, (Get-FramePacingLockNeedMs 400000 300000 5)) }
            @{ Want = $true; Args = @(2147483647, -1) }
        )
        function Get-FramePacingShortfallMiss {
            foreach ($case in $shortfallCases) {
                $got = $null -ne (Get-FramePacingLockShortfall $case.Args[0] $case.Args[1])
                if ($got -ne $case.Want) { return "lock $($case.Args[0]), need $($case.Args[1]): shortfall $got" }
            }
            return $null
        }
        $shortfallMiss = Get-FramePacingShortfallMiss
        if ($shortfallMiss) { throw "The lock shortfall: $shortfallMiss." }
        $shortfallText = Get-FramePacingFunctionText $framePacingAst 'Get-FramePacingLockShortfall' 'bench-frame-pacing.ps1'
        $shortfallControl = $shortfallText.Replace('$LockMs -le $NeedMs', '$LockMs -lt $NeedMs')
        if ([string]::Equals($shortfallControl, $shortfallText, [StringComparison]::Ordinal)) { throw 'The shortfall control changed nothing.' }
        & { . ([scriptblock]::Create($shortfallControl)); if ($null -eq (Get-FramePacingShortfallMiss)) { throw 'The shortfall cases accepted a lock equal to the need.' } }
        $cases.Add("lock shortfall ($($shortfallCases.Count) cases: Sol's fixture, just under, equal, above, this machine's, no need; equal-admitted as the control)")

        # The input gate and the foreground, through a stand-in port (Sol's High and Opus's Medium 2 on #741, with the
        # bots' finding): the port's LastInputTick answers from a queue (its last value repeats) and its Foreground
        # counts calls. Quiet: the gate passes and the foreground is called once, and the unlock's tick is then the
        # one expected. Sol's control: input after admission, before the unlock; the gate throws INCONCLUSIVE and the
        # foreground is never called. Input after the unlock, before the window, breaks the next gate. A series with
        # no tick breaks it too. The control on the code: the foreground function without its gate calls the
        # foreground despite the input.
        function New-FramePacingStandInPort([long[]] $Ticks, [long] $UnlockTick) {
            $port = [pscustomobject]@{ Kind = 'stand-in'; Queue = [Collections.Generic.Queue[long]]::new([long[]]$Ticks); ForegroundCalls = 0; UnlockTick = $UnlockTick; Real = $false }
            Add-Member -InputObject $port -MemberType ScriptMethod -Name RealInputSeen -Value { [bool]$this.Real }
            Add-Member -InputObject $port -MemberType ScriptMethod -Name LastInputTick -Value { if ($this.Queue.Count -gt 1) { $this.Queue.Dequeue() } else { $this.Queue.Peek() } }
            Add-Member -InputObject $port -MemberType ScriptMethod -Name Foreground -Value { param($HostWindow, $OwnerPid, $BoundMs, $ExpectedTick) $this.ForegroundCalls++; [pscustomobject]@{ Outcome = 'ok'; UnlockTick = $this.UnlockTick } }
            return $port
        }
        function New-FramePacingTicks([long] $Series) { return [ordered]@{ Series = $Series; Unlock = $null; Checks = [Collections.Generic.List[object]]::new() } }
        $quiet = New-FramePacingStandInPort @(100, 200) 200
        $ticks = New-FramePacingTicks 100
        $outcome = Invoke-FramePacingForeground $quiet $ticks ([IntPtr]1) 1
        if ($outcome -ne 'ok' -or $quiet.ForegroundCalls -ne 1 -or $ticks.Unlock -ne 200) { throw "A quiet session did not get one foreground call and the unlock's tick (calls $($quiet.ForegroundCalls), unlock $($ticks.Unlock))." }
        if ($null -ne (Test-FramePacingInputGate $quiet $ticks 'the measured window')) { throw 'The gate broke on the unlock''s own tick.' }
        $returned = New-FramePacingStandInPort @(150) 200
        $ticks = New-FramePacingTicks 100
        $thrown = $null
        try { [void](Invoke-FramePacingForeground $returned $ticks ([IntPtr]1) 1) } catch { $thrown = $_.Exception.Message }
        if (-not $thrown -or -not $thrown.StartsWith('INCONCLUSIVE:', [StringComparison]::Ordinal) -or $returned.ForegroundCalls -ne 0) { throw "Input after admission did not stop the run before the foreground (calls $($returned.ForegroundCalls), '$thrown')." }
        $afterUnlock = New-FramePacingStandInPort @(100, 250) 200
        $ticks = New-FramePacingTicks 100
        [void](Invoke-FramePacingForeground $afterUnlock $ticks ([IntPtr]1) 1)
        $thrown = $null
        try { Assert-FramePacingInputGate $afterUnlock $ticks 'the measured window' } catch { $thrown = $_.Exception.Message }
        if (-not $thrown -or -not $thrown.StartsWith('INCONCLUSIVE:', [StringComparison]::Ordinal)) { throw 'Input after the unlock, before the window, did not break the gate.' }
        if ($null -eq (Test-FramePacingInputGate (New-FramePacingStandInPort @(5) 0) (New-FramePacingTicks -1) 'the copy''s launch')) { throw 'The gate passed a series with no tick.' }
        if (@($ticks.Checks).Count -lt 2) { throw 'The gate does not record its checks.' }
        # Real input with the tick unchanged (the lead on #741: the hook, not the tick, sees a returning user): the gate
        # breaks first, and the foreground is never called.
        $hooked = New-FramePacingStandInPort @(100) 200
        $hooked.Real = $true
        $ticks = New-FramePacingTicks 100
        $thrown = $null
        try { [void](Invoke-FramePacingForeground $hooked $ticks ([IntPtr]1) 1) } catch { $thrown = $_.Exception.Message }
        if (-not $thrown -or -not $thrown.Contains('real (non-injected)') -or $hooked.ForegroundCalls -ne 0 -or -not $ticks.Checks[0].real) { throw "Real input with the tick unchanged did not stop the run before the foreground (calls $($hooked.ForegroundCalls), '$thrown')." }
        $foregroundText = Get-FramePacingFunctionText $framePacingAst 'Invoke-FramePacingForeground' 'bench-frame-pacing.ps1'
        $foregroundControl = $foregroundText.Replace("Assert-FramePacingInputGate `$Port `$Ticks 'the harness''s unlock'", '')
        if ([string]::Equals($foregroundControl, $foregroundText, [StringComparison]::Ordinal)) { throw 'The foreground-gate control changed nothing.' }
        & { . ([scriptblock]::Create($foregroundControl)); $port = New-FramePacingStandInPort @(150) 200; [void](Invoke-FramePacingForeground $port (New-FramePacingTicks 100) ([IntPtr]1) 1); if ($port.ForegroundCalls -ne 1) { throw 'The foreground-gate control did not call the foreground despite the input.' } }
        # The tick the run expects is set in two places only, each from a native worker's own observed tick: the
        # unlock's and then the keyboard probe's (Opus's M8 on #741: a tick read after the window must never become the
        # next run's baseline). The control: a third assignment after the window is caught.
        function Test-FramePacingUnlockAssignments([string] $Text) { return [regex]::Matches($Text, '\.Unlock\s*=(?!=)').Count -eq 2 -and [regex]::Matches($Text, 'if \(\[long\]\$result\.UnlockTick -ge 0\) \{ \$Ticks\.Unlock = \[long\]\$result\.UnlockTick \}').Count -eq 1 -and [regex]::Matches($Text, 'if \(\[long\]\$result\.ProbeTick -ge 0\) \{ \$Ticks\.Unlock = \[long\]\$result\.ProbeTick \}').Count -eq 1 -and [regex]::Matches($Text, '\$quietSince = \[long\]\$result\.Record\.InputTicks\.Unlock').Count -eq 1 }
        if (-not (Test-FramePacingUnlockAssignments $framePacingText)) { throw 'The unlock''s tick must be assigned once, in Invoke-FramePacingForeground, and be the only source of the next run''s tick.' }
        if (Test-FramePacingUnlockAssignments ($framePacingText.Replace('$record.DisplayPowerAfter = [FramePacingNative]::DisplayPower(2000)', "`$record.DisplayPowerAfter = [FramePacingNative]::DisplayPower(2000)`n        `$record.InputTicks.Unlock = [FramePacingNative]::LastInputTick()"))) { throw 'The unlock-assignment check accepted a tick read after the window.' }
        $cases.Add('input gate and foreground (quiet; Sol''s input after admission never reaches the foreground; input after the unlock; no series tick; checks recorded; real input with the tick unchanged; a gateless foreground as the control; the unlock''s tick set once, Opus''s M8 as the control)')

        # The input watch end to end (the lead, Opus, Sol and CodeRabbit on #741), compiled from the harness's own
        # source with its two hook installs replaced by stand-in handles, so nothing is hooked and no real input is
        # read: synthetic events go to the hooks' own callbacks (KeyboardEvent, MouseEvent), whose classification sets
        # the series' events, which the driver's port reads. Our marked unlock and key probe (in their lower-IL forms
        # too) leave the real-input event clear and pass the foreground and the probe; another program's injected mouse
        # event, unmarked or wrongly marked, proves nothing and the run is refused outright, and so is our marked key
        # with the mouse unlock missing (CodeRabbit); a real mouse event or key blocks the next foreground with the tick
        # unchanged; a hook of either kind that stops receiving events refuses the run; a failed install is false,
        # leaves no event and refuses -Visible. The controls, compiled the same way: the keyboard bit read as the
        # mouse's, the real-input event never set, the marker ignored, and the probe accepted without its hook.
        $nativeSource = @($framePacingAst.FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'public static class FramePacingNative' }, $true))[0].Value
        $installs = @('kh = SetWindowsHookExW(13, keyboardProc, module, 0);', 'mh = SetWindowsHookExW(14, mouseProc, module, 0);')
        foreach ($install in $installs) { if (-not $nativeSource.Contains($install)) { throw "The harness's input watch no longer installs '$install'." } }
        function New-FramePacingWatchClass([string] $Source, [string] $Prefix) {
            $class = $Prefix + [guid]::NewGuid().ToString('N').Substring(0, 8)
            Add-Type -TypeDefinition ($Source.Replace('public static class FramePacingNative', "public static class $class"))
            return ($class -as [type])
        }
        $standInSource = $nativeSource.Replace($installs[0], 'kh = new IntPtr(1);').Replace($installs[1], 'mh = new IntPtr(1);')
        $standInWatch = New-FramePacingWatchClass $standInSource 'FramePacingWatchStandIn'
        $failingWatch = New-FramePacingWatchClass ($nativeSource.Replace($installs[0], 'kh = IntPtr.Zero;').Replace($installs[1], 'mh = IntPtr.Zero;')) 'FramePacingWatchFailing'
        $watchMarker = [long]0x5EED1234
        function Send-FramePacingHookEvent([type] $Native, [bool] $Keyboard, [uint32] $Flags, [long] $Extra) {
            # KBDLLHOOKSTRUCT (24 bytes, flags at 8, extra info at 16) or MSLLHOOKSTRUCT (32, at 12 and 24), as pinned.
            $size = if ($Keyboard) { 24 } else { 32 }
            $buffer = [Runtime.InteropServices.Marshal]::AllocHGlobal($size)
            try {
                for ($i = 0; $i -lt $size; $i++) { [Runtime.InteropServices.Marshal]::WriteByte($buffer, $i, 0) }
                [Runtime.InteropServices.Marshal]::WriteInt32($buffer, $(if ($Keyboard) { 8 } else { 12 }), [int]$Flags)
                [Runtime.InteropServices.Marshal]::WriteInt64($buffer, $(if ($Keyboard) { 16 } else { 24 }), $Extra)
                if ($Keyboard) { [void]$Native::KeyboardEvent(0, [IntPtr]0x100, $buffer) } else { [void]$Native::MouseEvent(0, [IntPtr]0x200, $buffer) }
            } finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($buffer) }
        }
        # The watched port reads the stand-in's real-input event through RealInputSignalled and models the native
        # workers' decisions after their inputs: the marked event of each kind's wait and ProbeSeen, from the class.
        function New-FramePacingWatchedPort([type] $Native, [IntPtr] $Watch, [IntPtr] $Mouse, [IntPtr] $Key, [long[]] $Ticks) {
            $port = New-FramePacingStandInPort $Ticks 200
            Add-Member -InputObject $port -NotePropertyName Native -NotePropertyValue $Native
            Add-Member -InputObject $port -NotePropertyName Watch -NotePropertyValue $Watch
            Add-Member -InputObject $port -NotePropertyName Mouse -NotePropertyValue $Mouse
            Add-Member -InputObject $port -NotePropertyName Key -NotePropertyValue $Key
            Add-Member -InputObject $port -MemberType ScriptMethod -Name RealInputSeen -Force -Value { $native = $this.Native; [bool]$native::RealInputSignalled($this.Watch) }
            Add-Member -InputObject $port -MemberType ScriptMethod -Name Foreground -Force -Value {
                param($HostWindow, $OwnerPid, $BoundMs, $ExpectedTick)
                $this.ForegroundCalls++
                $native = $this.Native
                $why = $native::ProbeSeen('unlock', 100, 200, ($native::WaitForSingleObject($this.Mouse, 0) -eq 0))
                [pscustomobject]@{ Outcome = $(if ($why) { $why } else { 'ok' }); UnlockTick = 200 }
            }
            Add-Member -InputObject $port -MemberType ScriptMethod -Name KeyProbe -Value {
                param($HostWindow, $OwnerPid, $BoundMs, $ExpectedTick)
                $native = $this.Native
                $why = $native::ProbeSeen('key-probe', 200, 300, ($native::WaitForSingleObject($this.Key, 0) -eq 0))
                [pscustomobject]@{ Outcome = $(if ($why) { $why } else { 'ok' }); ProbeTick = 300 }
            }
            return $port
        }
        # One stand-in watch for a body: started with the marker, its three events opened, all closed and stopped after.
        function Use-FramePacingStandInWatch([type] $StandIn, [scriptblock] $Body) {
            $name = 'Local\fp-contract-watch-' + [guid]::NewGuid().ToString('N')
            $StandIn::ResetWatchCounts()
            if (-not $StandIn::StartWatch($name, 5000, [IntPtr]$watchMarker)) { return 'the stand-in watch did not start' }
            try {
                $handles = [pscustomobject]@{ Watch = $StandIn::OpenWatch($name); Mouse = $StandIn::OpenMouseWatch($name); Key = $StandIn::OpenKeyWatch($name) }
                try {
                    if ($handles.Watch -eq [IntPtr]::Zero -or $handles.Mouse -eq [IntPtr]::Zero -or $handles.Key -eq [IntPtr]::Zero) { return 'a driver could not open the series'' events' }
                    return (& $Body $handles)
                } finally { foreach ($h in @($handles.Watch, $handles.Mouse, $handles.Key)) { if ($h -ne [IntPtr]::Zero) { [void]$StandIn::CloseHandle($h) } } }
            } finally { [void]$StandIn::StopWatch() }
        }
        function Get-FramePacingWatchProblem([type] $StandIn, [type] $Failing) {
            foreach ($real in @(@{ Keyboard = $false; Name = 'a real mouse event' }, @{ Keyboard = $true; Name = 'a real key' })) {
                $problem = Use-FramePacingStandInWatch $StandIn {
                    param($h)
                    foreach ($injected in @(@($false, 0x01), @($false, 0x03), @($true, 0x10), @($true, 0x12))) { Send-FramePacingHookEvent $StandIn $injected[0] $injected[1] $watchMarker }
                    if ($StandIn::RealInputs() -ne 0 -or $StandIn::InjectedInputs() -ne 4 -or $StandIn::MarkedMouseInputs() -ne 2 -or $StandIn::MarkedKeyInputs() -ne 2) { return "our marked input counted wrongly ($($StandIn::RealInputs()) real, $($StandIn::InjectedInputs()) injected, $($StandIn::MarkedMouseInputs()) mouse, $($StandIn::MarkedKeyInputs()) keys)" }
                    $port = New-FramePacingWatchedPort $StandIn $h.Watch $h.Mouse $h.Key @(100, 200, 300)
                    $ticks = New-FramePacingTicks 100
                    if ((Invoke-FramePacingForeground $port $ticks ([IntPtr]1) 1) -ne 'ok' -or $port.ForegroundCalls -ne 1) { return "our marked unlock kept the foreground from being called ($($port.ForegroundCalls) calls)" }
                    if ((Invoke-FramePacingKeyProbe $port $ticks ([IntPtr]1) 1) -ne 'ok' -or $ticks.Unlock -ne 300) { return "our marked key did not pass the key probe (tick $($ticks.Unlock))" }
                    Send-FramePacingHookEvent $StandIn $real.Keyboard 0 0
                    if ($StandIn::RealInputs() -ne 1) { return "$($real.Name) was not counted" }
                    $next = New-FramePacingWatchedPort $StandIn $h.Watch $h.Mouse $h.Key @(100)
                    $thrown = $null
                    try { [void](Invoke-FramePacingForeground $next (New-FramePacingTicks 100) ([IntPtr]1) 1) } catch { $thrown = $_.Exception.Message }
                    if (-not $thrown -or -not $thrown.Contains('real (non-injected)') -or $next.ForegroundCalls -ne 0) { return "$($real.Name) through the callback did not block the next foreground ($($next.ForegroundCalls) calls, '$thrown')" }
                    return $null
                }
                if ($problem) { return $problem }
            }
            # Injected input that is not this unlock proves nothing (Opus, Sol and CodeRabbit on #741).
            foreach ($foreign in @(
                    @{ Keyboard = $false; Flags = 0x01; Extra = 0; Name = 'another program''s unmarked injected mouse event' }
                    @{ Keyboard = $false; Flags = 0x01; Extra = $watchMarker + 1; Name = 'a wrongly marked injected mouse event' }
                    @{ Keyboard = $true; Flags = 0x10; Extra = $watchMarker; Name = 'our marked key with the mouse unlock missing' }
                )) {
                $problem = Use-FramePacingStandInWatch $StandIn {
                    param($h)
                    Send-FramePacingHookEvent $StandIn $foreign.Keyboard $foreign.Flags $foreign.Extra
                    if ($StandIn::RealInputs() -ne 0) { return "$($foreign.Name) counted as real" }
                    $port = New-FramePacingWatchedPort $StandIn $h.Watch $h.Mouse $h.Key @(100, 200)
                    $thrown = $null
                    try { [void](Invoke-FramePacingForeground $port (New-FramePacingTicks 100) ([IntPtr]1) 1) } catch { $thrown = $_.Exception.Message }
                    if (-not $thrown -or $thrown.StartsWith('INCONCLUSIVE:', [StringComparison]::Ordinal) -or -not $thrown.Contains('mouse hook did not see the harness''s own unlock')) { return "$($foreign.Name) proved the mouse hook alive ('$thrown')" }
                    return $null
                }
                if ($problem) { return $problem }
            }
            # A hook of each kind that stops receiving events after install (CodeRabbit and the lead on #741).
            $problem = Use-FramePacingStandInWatch $StandIn {
                param($h)
                Send-FramePacingHookEvent $StandIn $false 0x01 $watchMarker
                $seen = New-FramePacingWatchedPort $StandIn $h.Watch $h.Mouse $h.Key @(100, 200)
                if ((Invoke-FramePacingForeground $seen (New-FramePacingTicks 100) ([IntPtr]1) 1) -ne 'ok') { return 'an unlock the hook saw was not ok' }
                $stale = New-FramePacingWatchedPort $StandIn $h.Watch $h.Mouse $h.Key @(100, 200)
                $thrown = $null
                try { [void](Invoke-FramePacingForeground $stale (New-FramePacingTicks 100) ([IntPtr]1) 1) } catch { $thrown = $_.Exception.Message }
                if (-not $thrown -or $thrown.StartsWith('INCONCLUSIVE:', [StringComparison]::Ordinal) -or -not $thrown.Contains('mouse hook did not see the harness''s own unlock')) { return "a mouse hook that stopped receiving events did not refuse the run ('$thrown')" }
                return $null
            }
            if ($problem) { return $problem }
            $problem = Use-FramePacingStandInWatch $StandIn {
                param($h)
                Send-FramePacingHookEvent $StandIn $false 0x01 $watchMarker
                $port = New-FramePacingWatchedPort $StandIn $h.Watch $h.Mouse $h.Key @(100, 200)
                $ticks = New-FramePacingTicks 100
                if ((Invoke-FramePacingForeground $port $ticks ([IntPtr]1) 1) -ne 'ok') { return 'an unlock the hook saw was not ok' }
                $thrown = $null
                try { [void](Invoke-FramePacingKeyProbe $port $ticks ([IntPtr]1) 1) } catch { $thrown = $_.Exception.Message }
                if (-not $thrown -or $thrown.StartsWith('INCONCLUSIVE:', [StringComparison]::Ordinal) -or -not $thrown.Contains('keyboard hook did not see the harness''s own key probe')) { return "a keyboard hook that never saw the probe did not refuse the run ('$thrown')" }
                return $null
            }
            if ($problem) { return $problem }
            $name = 'Local\fp-contract-watch-' + [guid]::NewGuid().ToString('N')
            if ($Failing::StartWatch($name, 5000, [IntPtr]$watchMarker)) { [void]$Failing::StopWatch(); return 'StartWatch was true with no hook installed' }
            if ($Failing::OpenWatch($name) -ne [IntPtr]::Zero -or $Failing::OpenMouseWatch($name) -ne [IntPtr]::Zero -or $Failing::OpenKeyWatch($name) -ne [IntPtr]::Zero) { return 'a failed watch left an event a driver could open' }
            $thrown = $null
            try { Start-FramePacingInputWatch { param([string] $Name) $Failing::StartWatch($Name, 5000, [IntPtr]$watchMarker) } $name } catch { $thrown = $_.Exception.Message }
            if (-not $thrown -or -not $thrown.StartsWith('-Visible is refused: the low-level input hooks could not be installed', [StringComparison]::Ordinal)) { return "a failed hook install did not refuse -Visible ('$thrown')" }
            return $null
        }
        $watchProblem = Get-FramePacingWatchProblem $standInWatch $failingWatch
        if ($watchProblem) { throw "The input watch: $watchProblem." }
        foreach ($control in @(
                @{ Name = 'the keyboard''s injected bit read as the mouse''s'; Old = 'bool injected = keyboard ? (flags & 0x10) != 0 : (flags & 0x01) != 0;'; New = 'bool injected = keyboard ? (flags & 0x01) != 0 : (flags & 0x01) != 0;' }
                @{ Name = 'the real-input event never set'; Old = 'if (!injected) { Interlocked.Increment(ref realInputs); if (watchEvent != IntPtr.Zero) SetEvent(watchEvent); return; }'; New = 'if (!injected) { Interlocked.Increment(ref realInputs); return; }' }
                @{ Name = 'the marker ignored'; Old = 'if (inputMarker == IntPtr.Zero || extra != inputMarker) return;'; New = '' }
                @{ Name = 'the probe accepted without its hook''s sight of it'; Old = 'if (!hookSaw) return what + "-not-seen-by-hook";'; New = '' }
            )) {
            $controlSource = $standInSource.Replace($control.Old, $control.New)
            if ([string]::Equals($controlSource, $standInSource, [StringComparison]::Ordinal)) { throw "The input-watch control changed nothing: $($control.Name)." }
            if ($null -eq (Get-FramePacingWatchProblem (New-FramePacingWatchClass $controlSource 'FramePacingWatchControl') $failingWatch)) { throw "The input-watch cases accepted $($control.Name)." }
        }
        # ProbeSeen, tabled from the compiled class (CodeRabbit, Sol and the lead on #741): only two valid, different
        # ticks and the hook of its kind's sight of the input pass; a failed read (-1) before or after is never a move.
        $probeCases = @(@('unlock', 100, 200, $true, $null), @('unlock', 100, 100, $true, 'unlock-not-observed'), @('unlock', 100, -1, $true, 'unlock-not-observed'), @('unlock', -1, 200, $true, 'unlock-not-observed'), @('unlock', 100, 200, $false, 'unlock-not-seen-by-hook'), @('key-probe', 200, 300, $false, 'key-probe-not-seen-by-hook'), @('key-probe', 200, 200, $true, 'key-probe-not-observed'), @('key-probe', 200, 300, $true, $null))
        foreach ($case in $probeCases) {
            $got = $standInWatch::ProbeSeen($case[0], $case[1], $case[2], $case[3])
            if ($got -ne $case[4]) { throw "ProbeSeen($($case[0]), $($case[1]), $($case[2]), $($case[3])) is '$got', not '$($case[4])'." }
        }
        $cases.Add("input watch (compiled with stand-in installs: our marked unlock and key, lower-IL forms too, pass; another program's unmarked or wrongly marked injected event, and our key without the unlock, refuse; a real mouse event or key blocks the next foreground; a mouse or keyboard hook that stops receiving events refuses; a failed install refuses -Visible; four compiled controls; ProbeSeen in $($probeCases.Count) cases)")

        $cases.ToArray()
    }
} finally {
    foreach ($name in $framePacingSaved.Keys) {
        if ($framePacingSaved[$name].Existed) { Set-Variable -Scope Script -Name $name -Value $framePacingSaved[$name].Value }
        else { Remove-Variable -Scope Script -Name $name -ErrorAction SilentlyContinue }
    }
}

# The native layer: the harness's Add-Type source, compiled here under another class name, must give the SDK's x64
# layout string the harness checks at run time. The controls: a changed field in INPUT's MOUSEINPUT, LASTINPUTINFO,
# SECURITY_ATTRIBUTES and MSG, compiled the same way, must give another layout.
$framePacingNative = @($framePacingAst.FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'public static class FramePacingNative' }, $true))
if ($framePacingNative.Count -ne 1) { throw 'The frame-pacing harness must hold one FramePacingNative source.' }
$framePacingLayoutWanted = [regex]::Match($framePacingText, "\`$script:SdkLayout = '([^']+)'").Groups[1].Value
if (-not (Test-FramePacingOrdinal $framePacingLayoutWanted 'Startup=104 desktop@16 flags@60 show@64 output@88 error@96 StartupEx=112 attributes@104 JobLimits=144 limitFlags@16 ProcessEntry=568 processId@8 heapId@16 parentProcessId@32 exeFile@44 ScreenBufferInfo=22 cursor@4 wAttributes@8 window@10 maxWindow@18 Coord=4 SmallRect=8 Input=40 mouse@8 MouseInput=32 mouseFlags@12 mouseExtra@24 KeyInput=40 keybd@8 KeybdInput=24 keybdFlags@4 keybdExtra@16 LastInput=8 SecurityAttributes=24 saDescriptor@8 saInherit@16 ProcessInfo=24 piThread@8 piPid@16 piTid@20 Rect=16 rectRight@8 rectBottom@12 WndClassEx=80 wcProc@8 wcClassName@64 Msg=48 msgWParam@16 msgTime@32 KbdHook=24 kbdFlags@8 kbdExtra@16 MouseHook=32 mouseHookFlags@12 mouseHookExtra@24')) {
    throw 'The frame-pacing harness''s SDK layout string changed.'
}
$framePacingClass = 'FramePacingNativeContract' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Add-Type -TypeDefinition ($framePacingNative[0].Value.Replace('public static class FramePacingNative', "public static class $framePacingClass"))
$framePacingProbe = $framePacingClass -as [type]
$framePacingLayout = $framePacingProbe::Layout()
if (-not (Test-FramePacingOrdinal $framePacingLayout $framePacingLayoutWanted)) { throw "The frame-pacing native layer's layout is $framePacingLayout, not the SDK's." }
foreach ($control in @(
        @{ Name = 'MOUSEINPUT with its flags before its mouse data'; Old = 'struct MouseInput { public int dx, dy; public uint data, flags, time; public IntPtr extra; }'; New = 'struct MouseInput { public int dx, dy; public uint flags, data, time; public IntPtr extra; }' }
        @{ Name = 'KEYBDINPUT with its key as a DWORD'; Old = 'struct KeybdInput { public ushort vk, scan; public uint flags, time; public IntPtr extra; }'; New = 'struct KeybdInput { public uint vk; public ushort scan; public uint flags, time; public IntPtr extra; }' }
        @{ Name = 'LASTINPUTINFO widened'; Old = 'struct LastInput { public uint size, time; }'; New = 'struct LastInput { public ulong size, time; }' }
        @{ Name = 'SECURITY_ATTRIBUTES with its descriptor narrowed'; Old = 'struct SecurityAttributes { public int length; public IntPtr descriptor; public int inherit; }'; New = 'struct SecurityAttributes { public int length; public int descriptor; public int inherit; }' }
        @{ Name = 'MSG with its wParam narrowed'; Old = 'public uint message; public IntPtr wParam, lParam;'; New = 'public uint message; public int wParam; public IntPtr lParam;' }
        @{ Name = 'KBDLLHOOKSTRUCT with flags before scanCode'; Old = 'struct KbdHook { public uint vk, scan, flags, time;'; New = 'struct KbdHook { public uint vk, flags, scan, time;' }
        @{ Name = 'MSLLHOOKSTRUCT with flags before mouseData'; Old = 'struct MouseHook { public int x, y; public uint data, flags, time;'; New = 'struct MouseHook { public int x, y; public uint flags, data, time;' }
    )) {
    $controlSource = $framePacingNative[0].Value.Replace($control.Old, $control.New)
    if ([string]::Equals($controlSource, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw "The layout control changed nothing: $($control.Name)." }
    $controlClass = 'FramePacingNativeControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    Add-Type -TypeDefinition ($controlSource.Replace('public static class FramePacingNative', "public static class $controlClass"))
    if (Test-FramePacingOrdinal (($controlClass -as [type])::Layout()) $framePacingLayoutWanted) { throw "The layout check accepted $($control.Name)." }
}

# The outer half's supervision, compiled (the lead, Sol and Opus on #741, round 5): on the real-input latch it closes
# the run's job itself at once, whatever the driver does, and a latch set by the time the driver ends still reads as
# input. Stand-ins: .NET events for the latch and for the driver (unset: Sol's delayed driver, which never ends), and a
# real, empty run job. The controls: the latch after the driver in the wait (Sol's simultaneous signal read as the
# driver's exit), and a 250 ms grace on the driver before the close (the round-4 code's grace).
function Invoke-FramePacingSupervision([type] $Native, $Latched, [bool] $DriverEnded, [uint32] $Ms) {
    $latch = if ($null -ne $Latched) { [Threading.ManualResetEvent]::new([bool]$Latched) } else { $null }
    $driver = [Threading.ManualResetEvent]::new($DriverEnded)
    $job = $Native::CreateRunJob()
    try {
        [long]$observed = 0; [long]$closed = 0
        $latchHandle = if ($null -ne $latch) { $latch.SafeWaitHandle.DangerousGetHandle() } else { [IntPtr]::Zero }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $state = $Native::Supervise($latchHandle, $driver.SafeWaitHandle.DangerousGetHandle(), $job, $Ms, [ref]$observed, [ref]$closed)
        $wall = $clock.Elapsed.TotalMilliseconds
        $closeMs = if ($state -eq 1) { ($closed - $observed) * 1000.0 / $Native::PerformanceFrequency() } else { $null }
        return [pscustomobject]@{ State = $state; CloseMs = $closeMs; WallMs = $wall }
    } finally { [void]$Native::CloseHandle($job); if ($null -ne $latch) { $latch.Dispose() }; $driver.Dispose() }
}
# No latency is asserted (CodeRabbit on #741: a runner descheduled for 100 ms would fail a correct close). The call must
# terminate the job and return, with a driver that never ends, long before its own 30 s timeout (a 10 s watchdog);
# the delay from the observation to the close is reported, not judged. That termination is the next action after the
# latch wins is checked on the source below.
function Get-FramePacingSupervisionNativeMiss([type] $Native) {
    $delayed = Invoke-FramePacingSupervision $Native $true $false 30000
    if ($delayed.State -ne 1 -or $null -eq $delayed.CloseMs -or $delayed.CloseMs -lt 0 -or $delayed.WallMs -ge 10000) { return "the latch with a driver that never ends: state $($delayed.State), returned after $($delayed.WallMs) ms" }
    $script:framePacingSupervisionCloseMs = $delayed.CloseMs
    $both = Invoke-FramePacingSupervision $Native $true $true 5000
    if ($both.State -ne 1) { return "the latch set when the driver ended: state $($both.State)" }
    $ended = Invoke-FramePacingSupervision $Native $false $true 5000
    if ($ended.State -ne 0) { return "a driver that ended with no latch: state $($ended.State)" }
    $running = Invoke-FramePacingSupervision $Native $false $false 20
    if ($running.State -ne 0x102) { return "no latch and a running driver: state $($running.State)" }
    $dryEnded = Invoke-FramePacingSupervision $Native $null $true 5000
    $dryRunning = Invoke-FramePacingSupervision $Native $null $false 20
    if ($dryEnded.State -ne 0 -or $dryRunning.State -ne 0x102) { return "a dry run's wait (no latch): states $($dryEnded.State) and $($dryRunning.State)" }
    return $null
}
$framePacingSupervisionMiss = Get-FramePacingSupervisionNativeMiss $framePacingProbe
if ($framePacingSupervisionMiss) { throw "The outer half's supervision: $framePacingSupervisionMiss." }
# The structure (CodeRabbit on #741): in Supervise's source, the wait's return is followed by the counter read and then,
# when the latch won, TerminateJobObject, with nothing between. The 250 ms grace is its negative control; the latch
# placed after the driver stays a behavioural control, since its simultaneous case returns the driver's exit.
function Test-FramePacingSuperviseStructure([string] $Source) {
    $member = Get-FramePacingCsMember $Source 'public static int Supervise(IntPtr latch, IntPtr process, IntPtr job, uint ms, out long observed, out long closed)' 'bench-frame-pacing.ps1'
    return [regex]::IsMatch($member, 'uint r = WaitForMultipleObjects\(2, new IntPtr\[\] \{ latch, process \}, false, ms\);\s+QueryPerformanceCounter\(out observed\);\s+if \(r == 0\) \{ bool terminated = TerminateJobObject\(job, 1\); QueryPerformanceCounter\(out closed\); return terminated \? 1 : 2; \}')
}
if (-not (Test-FramePacingSuperviseStructure $framePacingNative[0].Value)) { throw 'Supervise does not terminate the job as its next action after the latch wins.' }
$framePacingGraceSource = $framePacingNative[0].Value.Replace('if (r == 0) { bool terminated = TerminateJobObject(job, 1);', 'if (r == 0) { WaitForSingleObject(process, 250); bool terminated = TerminateJobObject(job, 1);')
if ([string]::Equals($framePacingGraceSource, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw 'The supervision-grace control changed nothing.' }
if (Test-FramePacingSuperviseStructure $framePacingGraceSource) { throw 'The supervision structure check accepted a 250 ms grace before the close.' }
$framePacingLateLatch = $framePacingNative[0].Value.Replace('uint r = WaitForMultipleObjects(2, new IntPtr[] { latch, process }, false, ms);', 'uint r = WaitForMultipleObjects(2, new IntPtr[] { process, latch }, false, ms); r = r == 0 ? 1u : r == 1 ? 0u : r;')
if ([string]::Equals($framePacingLateLatch, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw 'The latch-order control changed nothing.' }
$framePacingLateClass = 'FramePacingSuperviseControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Add-Type -TypeDefinition ($framePacingLateLatch.Replace('public static class FramePacingNative', "public static class $framePacingLateClass"))
if ($null -eq (Get-FramePacingSupervisionNativeMiss ($framePacingLateClass -as [type]))) { throw 'The supervision cases accepted the latch after the driver in the wait (Sol on #741).' }

# Every launch names its desktop: the native source assigns the startup desktop exactly twice, each from the caller's
# `desktop` argument, and both launches refuse an empty one (#739's check). The control: a second assignment that
# overwrites the value with null right before CreateProcessW.
$framePacingNativeText = $framePacingNative[0].Value
function Test-FramePacingDesktopAssignments([string] $Source) {
    $assignments = @([regex]::Matches($Source, '(?<![\w])(?:si\.info\.)?desktop\s*=(?!=)\s*[^,;}\r\n]+') | ForEach-Object { $_.Value -replace '\s+', ' ' })
    $guards = [regex]::Matches($Source, 'if \(string\.IsNullOrEmpty\(desktop\)\) throw new Exception\("A launch must name its desktop"\);').Count
    return $assignments.Count -eq 2 -and (Test-FramePacingOrdinal $assignments[0] 'desktop = desktop') -and (Test-FramePacingOrdinal $assignments[1] 'si.info.desktop = desktop') -and $guards -eq 2
}
if (-not (Test-FramePacingDesktopAssignments $framePacingNativeText)) { throw 'Every frame-pacing launch must take its startup desktop from its caller, once, and refuse an empty one.' }
if (Test-FramePacingDesktopAssignments ($framePacingNativeText.Replace('si.attributes = list;', "si.attributes = list;`n            si.info.desktop = null;"))) { throw 'The desktop check accepted an assignment that overwrites the startup desktop with null.' }

# DesktopRefusal, tabled (Opus's M4, M5, M6 and M21 on #741): every combination a launch can meet, from the compiled
# class. The controls are those four mutations, each compiled under another name: a visible driver not from Default,
# a visible launch while Default is not the input desktop (driver and child), and a dry run's driver onto the input
# desktop, each accepted by the mutant and refused here. An unreadable input desktop goes in as [NullString]::Value:
# PowerShell passes a plain $null to a string parameter as an empty string.
$framePacingRefusalCases = @(
    @{ Name = 'a dry driver onto a private desktop'; Args = @('WinSta0\fp-1', 'WinSta0\Default', 'Default', $false, $true); Refused = $false }
    @{ Name = 'a dry driver onto the caller''s own desktop'; Args = @('WinSta0\Default', 'WinSta0\Default', 'Default', $false, $true); Refused = $true }
    @{ Name = 'a dry driver onto Default from a private desktop'; Args = @('WinSta0\Default', 'WinSta0\fp-0', 'Default', $false, $true); Refused = $true }
    @{ Name = 'a dry driver onto another input desktop (M21)'; Args = @('WinSta0\Other', 'WinSta0\Default', 'Other', $false, $true); Refused = $true }
    @{ Name = 'a dry driver with the input desktop unreadable'; Args = @('WinSta0\fp-1', 'WinSta0\Default', [NullString]::Value, $false, $true); Refused = $true }
    @{ Name = 'a dry child onto its own private desktop'; Args = @('WinSta0\fp-1', 'WinSta0\fp-1', 'Default', $false, $false); Refused = $false }
    @{ Name = 'a dry child onto another desktop'; Args = @('WinSta0\fp-2', 'WinSta0\fp-1', 'Default', $false, $false); Refused = $true }
    @{ Name = 'a dry child onto Default, its own'; Args = @('WinSta0\Default', 'WinSta0\Default', 'Default', $false, $false); Refused = $true }
    @{ Name = 'a dry child onto its own desktop while it is the input desktop'; Args = @('WinSta0\fp-1', 'WinSta0\fp-1', 'fp-1', $false, $false); Refused = $true }
    @{ Name = 'a visible driver onto Default from Default, the input desktop'; Args = @('WinSta0\Default', 'WinSta0\Default', 'Default', $true, $true); Refused = $false }
    @{ Name = 'a visible driver onto a private desktop'; Args = @('WinSta0\fp-1', 'WinSta0\Default', 'Default', $true, $true); Refused = $true }
    @{ Name = 'a visible driver from a private desktop (M4)'; Args = @('WinSta0\Default', 'WinSta0\fp-1', 'Default', $true, $true); Refused = $true }
    @{ Name = 'a visible driver while the session is locked (M5)'; Args = @('WinSta0\Default', 'WinSta0\Default', 'Winlogon', $true, $true); Refused = $true }
    @{ Name = 'a visible driver with the input desktop unreadable'; Args = @('WinSta0\Default', 'WinSta0\Default', [NullString]::Value, $true, $true); Refused = $true }
    @{ Name = 'a visible child onto Default, the input desktop'; Args = @('WinSta0\Default', 'WinSta0\Default', 'Default', $true, $false); Refused = $false }
    @{ Name = 'a visible child while the session is locked (M6)'; Args = @('WinSta0\Default', 'WinSta0\Default', 'Winlogon', $true, $false); Refused = $true }
    @{ Name = 'a visible child onto a private desktop'; Args = @('WinSta0\fp-1', 'WinSta0\fp-1', 'Default', $true, $false); Refused = $true }
    @{ Name = 'a launch naming no desktop'; Args = @('', 'WinSta0\Default', 'Default', $false, $false); Refused = $true }
)
function Get-FramePacingRefusalMiss([type] $Native) {
    foreach ($case in $framePacingRefusalCases) {
        $a = $case.Args
        $refused = $null -ne $Native::DesktopRefusal($a[0], $a[1], $a[2], $a[3], $a[4])
        if ($refused -ne $case.Refused) { return $case.Name }
    }
    return $null
}
$framePacingRefusalMiss = Get-FramePacingRefusalMiss $framePacingProbe
if ($framePacingRefusalMiss) { throw "DesktopRefusal got $framePacingRefusalMiss wrong." }
foreach ($control in @(
        @{ Name = 'M4, a visible driver not from Default'; Old = 'if (!Same(target, def) || !Same(own, def) || !Same(inp, def))'; New = 'if (!Same(target, def) || !Same(inp, def))' }
        @{ Name = 'M5 and M6, Default not the input desktop'; Old = 'if (!Same(target, def) || !Same(own, def) || !Same(inp, def))'; New = 'if (!Same(target, def) || !Same(own, def))' }
        @{ Name = 'M21, a dry driver onto the input desktop'; Old = 'Same(target, own) || Same(target, def) || Same(target, inp) ?'; New = 'Same(target, own) || Same(target, def) ?' }
    )) {
    $controlSource = $framePacingNative[0].Value.Replace($control.Old, $control.New)
    if ([string]::Equals($controlSource, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw "The DesktopRefusal control changed nothing: $($control.Name)." }
    $controlClass = 'FramePacingRefusalControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    Add-Type -TypeDefinition ($controlSource.Replace('public static class FramePacingNative', "public static class $controlClass"))
    if ($null -eq (Get-FramePacingRefusalMiss ($controlClass -as [type]))) { throw "The DesktopRefusal table accepted $($control.Name)." }
}

# The native foreground without the series' watch, compiled (the lead on #741): with no window (the null window's owner
# is 0) it returns "no-input-watch" before any hung check, input or foreground call. The control: the same source
# without that check goes on to the hung check, which a null window fails, so it too sends nothing.
$framePacingUnlock = [long]0
$framePacingNoWatch = $framePacingProbe::Foreground([IntPtr]::Zero, 0, 1000, 0, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$framePacingUnlock)
if (-not (Test-FramePacingOrdinal $framePacingNoWatch 'no-input-watch') -or $framePacingUnlock -ne -1) { throw "The native foreground without a watch returned $framePacingNoWatch (unlock tick $framePacingUnlock), not no-input-watch." }
$framePacingNoProbe = $framePacingProbe::KeyProbe([IntPtr]::Zero, 0, 1000, 0, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$framePacingUnlock)
if (-not (Test-FramePacingOrdinal $framePacingNoProbe 'no-input-watch') -or $framePacingUnlock -ne -1) { throw "The native key probe without a watch returned $framePacingNoProbe, not no-input-watch." }
$noWatchControl = $framePacingNative[0].Value.Replace('if (watch == IntPtr.Zero || mouseWatch == IntPtr.Zero || marker == IntPtr.Zero) return "no-input-watch";', '')
if ([string]::Equals($noWatchControl, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw 'The no-watch control changed nothing.' }
$noWatchClass = 'FramePacingNoWatchControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Add-Type -TypeDefinition ($noWatchControl.Replace('public static class FramePacingNative', "public static class $noWatchClass"))
if (Test-FramePacingOrdinal (($noWatchClass -as [type])::Foreground([IntPtr]::Zero, 0, 1000, 0, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [ref]$framePacingUnlock)) 'no-input-watch') { throw 'The no-watch control still returned no-input-watch.' }

# The unlock's and the keyboard probe's payloads, read back from the arrays the workers send (Sol's mutation on #741:
# a motion added to the input), with the series' marker in each. The unlock is one marked absolute move at the
# coordinates it is given (UNLOCK-HOOK-01). The controls: the old zero-delta relative move, and the probe's key changed
# to A, give other payloads.
$framePacingMarker = [IntPtr]0x5EED
$framePacingPayloadWanted = 'count=1 type=0 dx=1234 dy=5678 data=0 flags=49153 time=0 extra=24301'
if (-not (Test-FramePacingOrdinal ($framePacingProbe::UnlockPayload($framePacingMarker, 1234, 5678)) $framePacingPayloadWanted)) { throw "The unlock payload is $($framePacingProbe::UnlockPayload($framePacingMarker, 1234, 5678)), not one marked absolute MOUSEEVENTF_MOVE at its coordinates." }
$framePacingProbeWanted = 'count=2 type=1 vk=252 scan=0 flags=0 time=0 extra=24301; type=1 vk=252 scan=0 flags=2 time=0 extra=24301'
if (-not (Test-FramePacingOrdinal ($framePacingProbe::KeyProbePayload($framePacingMarker)) $framePacingProbeWanted)) { throw "The key probe's payload is $($framePacingProbe::KeyProbePayload($framePacingMarker)), not a marked VK_NONAME down and up." }
$probeControl = $framePacingNative[0].Value.Replace('probe[0].keybd.vk = 0xFC;', 'probe[0].keybd.vk = 0x41;')
if ([string]::Equals($probeControl, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw 'The probe-payload control changed nothing.' }
$probeClass = 'FramePacingProbeControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Add-Type -TypeDefinition ($probeControl.Replace('public static class FramePacingNative', "public static class $probeClass"))
if (Test-FramePacingOrdinal (($probeClass -as [type])::KeyProbePayload($framePacingMarker)) $framePacingProbeWanted) { throw 'The probe-payload check accepted another key.' }
$payloadControl = $framePacingNative[0].Value.Replace("unlock[0].mouse.dx = nx; unlock[0].mouse.dy = ny;`n        unlock[0].mouse.flags = 0xC001;", "unlock[0].mouse.flags = 0x0001;")
if ([string]::Equals($payloadControl, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw 'The unlock-payload control changed nothing.' }
$payloadClass = 'FramePacingPayloadControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
Add-Type -TypeDefinition ($payloadControl.Replace('public static class FramePacingNative', "public static class $payloadClass"))
if (Test-FramePacingOrdinal (($payloadClass -as [type])::UnlockPayload($framePacingMarker, 1234, 5678)) $framePacingPayloadWanted) { throw 'The unlock-payload check accepted the zero-delta relative move.' }
# The owned job, run for real (Sol's mutation on #741: the driver resumed without its job): LaunchDriver starts
# System32's cmd.exe /D /C exit 0, suspended, on a private desktop of this check's own, and it must come back a member
# of the job it was given. The control: the same source without the assignment ends the process before it runs and
# throws. Skipped where no private desktop can be made or the input desktop is unreadable here.
if (-not ('FramePacingContractDesktop' -as [type])) {
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class FramePacingContractDesktop {
    [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] public static extern IntPtr CreateDesktopW(string name, IntPtr device, IntPtr mode, int flags, uint access, IntPtr security);
    [DllImport("user32.dll")] public static extern bool CloseDesktop(IntPtr desktop);
}
'@
}
$framePacingJobCase = 'owned-job skipped (no private desktop or no readable input desktop)'
$jobDesktopName = 'fp-contract-job-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
$jobDesktop = [FramePacingContractDesktop]::CreateDesktopW($jobDesktopName, [IntPtr]::Zero, [IntPtr]::Zero, 0, 0x10000000, [IntPtr]::Zero)
if ($jobDesktop -ne [IntPtr]::Zero -and $null -ne $framePacingProbe::InputDesktopName()) {
    $jobDir = Join-Path ([IO.Path]::GetTempPath()) ('fp-job-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($jobDir)
    $cmdExe = Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe'
    try {
        function Invoke-FramePacingJobCase([type] $Native) {
            $job = $Native::CreateRunJob()
            try {
                $pi = $Native::LaunchDriver($cmdExe, ('"{0}" /D /C exit 0' -f $cmdExe), $jobDir, "WinSta0\$jobDesktopName", $job, $false)
                try {
                    $member = $Native::InJobOf($pi.process, $job)
                    [void]$Native::WaitForSingleObject($pi.process, 10000)
                    return $(if ($member) { 'member' } else { 'not a member' })
                } finally { [void]$Native::CloseHandle($pi.thread); [void]$Native::CloseHandle($pi.process) }
            } catch { return "refused: $($_.Exception.Message)" }
            finally { [void]$Native::CloseHandle($job) }
        }
        $got = Invoke-FramePacingJobCase $framePacingProbe
        if (-not (Test-FramePacingOrdinal $got 'member')) { throw "LaunchDriver's driver was not a member of the run's own job ($got)." }
        $jobControl = $framePacingNative[0].Value.Replace('if (!AssignProcessToJobObject(job, pi.process) || !InJobOf(pi.process, job) ||', 'if (!InJobOf(pi.process, job) ||')
        if ([string]::Equals($jobControl, $framePacingNative[0].Value, [StringComparison]::Ordinal)) { throw 'The owned-job control changed nothing.' }
        $jobClass = 'FramePacingJobControl' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        Add-Type -TypeDefinition ($jobControl.Replace('public static class FramePacingNative', "public static class $jobClass"))
        $got = Invoke-FramePacingJobCase ($jobClass -as [type])
        if (-not $got.Contains("The driver is not in the run's own job")) { throw "LaunchDriver without the assignment was not refused before the driver ran ($got)." }
        # The supervision for real (the lead on #741, round 5): a driver that never ends on its own, a busy
        # cmd.exe /D /C for /L loop in a run job on this check's private desktop, and the latch set. The close comes at
        # once and ends it with exit code 1; the job's kill-on-close ends it in the finally if anything here fails.
        $busyJob = $framePacingProbe::CreateRunJob()
        $busyLatch = [Threading.ManualResetEvent]::new($true)
        try {
            $busy = $framePacingProbe::LaunchDriver($cmdExe, ('"{0}" /D /C "for /L %i in (1,0,2) do rem"' -f $cmdExe), $jobDir, "WinSta0\$jobDesktopName", $busyJob, $false)
            try {
                [long]$observed = 0; [long]$closed = 0
                $busyState = $framePacingProbe::Supervise($busyLatch.SafeWaitHandle.DangerousGetHandle(), $busy.process, $busyJob, 30000, [ref]$observed, [ref]$closed)
                $busyEnded = $framePacingProbe::WaitForSingleObject($busy.process, 10000) -eq 0
                $busyExit = if ($busyEnded) { $framePacingProbe::ExitCode($busy.process) } else { $null }
                $busyCloseMs = ($closed - $observed) * 1000.0 / $framePacingProbe::PerformanceFrequency()
                if ($busyState -ne 1 -or -not $busyEnded -or $busyExit -ne 1) { throw "The supervision did not end a busy driver on the latch (state $busyState, ended within 10 s $busyEnded, exit $busyExit)." }
            } finally { [void]$framePacingProbe::CloseHandle($busy.thread); [void]$framePacingProbe::CloseHandle($busy.process) }
        } finally { [void]$framePacingProbe::CloseHandle($busyJob); $busyLatch.Dispose() }
        $framePacingJobCase = "owned-job (a real suspended cmd.exe /D /C exit 0 on a private desktop is a member of its job; without the assignment it is ended before it runs; a busy cmd driver in a run job is ended within a 10 s watchdog, exit 1, when the latch is set, its close $([Math]::Round($busyCloseMs, 3)) ms after the observation here, reported not judged)"
    } finally {
        [IO.Directory]::Delete($jobDir, $true)
        [void][FramePacingContractDesktop]::CloseDesktop($jobDesktop)
    }
} elseif ($jobDesktop -ne [IntPtr]::Zero) { [void][FramePacingContractDesktop]::CloseDesktop($jobDesktop) }

# The launch desktops at run time, compiled: a dry run's child only on the caller's own desktop and never Default or
# the input desktop, its driver never on the caller's own desktop, Default or the input desktop; a visible run's child
# and driver only on Default while it is the input desktop and the caller's. Every call names an executable that does
# not exist, so a missing refusal fails with CreateProcess and still starts nothing. Where this process has no
# readable desktop (a service session), the cases are skipped.
$framePacingOwn = $null
try { $framePacingOwn = $framePacingProbe::CurrentDesktopName() } catch { $framePacingOwn = $null }
if ($null -ne $framePacingOwn) {
    $framePacingInput = $framePacingProbe::InputDesktopName()
    $framePacingOnDefault = [string]::Equals($framePacingOwn, 'Default', [StringComparison]::OrdinalIgnoreCase) -and $null -ne $framePacingInput -and [string]::Equals($framePacingInput, 'Default', [StringComparison]::OrdinalIgnoreCase)
    $launchDir = Join-Path ([IO.Path]::GetTempPath()) ('fp-launch-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [void][IO.Directory]::CreateDirectory($launchDir)
    try {
        $missingExe = Join-Path $launchDir 'missing.exe'
        $launchLog = Join-Path $launchDir 'launch.log'
        function Get-FramePacingLaunchRefusal([scriptblock] $Call) { try { & $Call; return 'launched' } catch { return $_.Exception.Message } }
        $foreign = 'WinSta0\fp-contract-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $got = Get-FramePacingLaunchRefusal { $framePacingProbe::Spawn($missingExe, '"x"', $launchDir, $foreign, $launchLog, $true, $false) }
        if (-not ($got.Contains("A child must start on the caller's own desktop") -or $got.Contains('The input desktop is unreadable'))) { throw "Spawn did not refuse another desktop (got: $got)." }
        $got = Get-FramePacingLaunchRefusal { $framePacingProbe::Spawn($missingExe, '"x"', $launchDir, $foreign, $launchLog, $true, $true) }
        if (-not ($got.Contains('A visible child starts only on Default') -or $got.Contains('The input desktop is unreadable'))) { throw "A visible Spawn did not refuse another desktop (got: $got)." }
        $got = Get-FramePacingLaunchRefusal { $framePacingProbe::LaunchDriver($missingExe, '"x"', $launchDir, 'WinSta0\Default', [IntPtr]::Zero, $false) }
        if (-not ($got.Contains('The driver must start on a private desktop') -or $got.Contains('The input desktop is unreadable'))) { throw "A dry run's LaunchDriver did not refuse Default (got: $got)." }
        $got = Get-FramePacingLaunchRefusal { $framePacingProbe::LaunchDriver($missingExe, '"x"', $launchDir, "WinSta0\$framePacingOwn", [IntPtr]::Zero, $false) }
        if (-not ($got.Contains('The driver must start on a private desktop') -or $got.Contains('The input desktop is unreadable'))) { throw "A dry run's LaunchDriver did not refuse the caller's own desktop (got: $got)." }
        $got = Get-FramePacingLaunchRefusal { $framePacingProbe::LaunchDriver($missingExe, '"x"', $launchDir, $foreign, [IntPtr]::Zero, $true) }
        if (-not ($got.Contains('A visible driver starts only on Default') -or $got.Contains('The input desktop is unreadable'))) { throw "A visible LaunchDriver did not refuse a private desktop (got: $got)." }
        # The controls: a private desktop's name passes a dry run's driver check, and on an unlocked Default the
        # visible driver's and child's checks pass; each then reaches CreateProcess, which fails on the missing
        # executable. On Default a dry run's child is refused there.
        $got = Get-FramePacingLaunchRefusal { $framePacingProbe::LaunchDriver($missingExe, '"x"', $launchDir, $foreign, [IntPtr]::Zero, $false) }
        $wantControl = if ($null -eq $framePacingInput) { 'The input desktop is unreadable' } else { 'CreateProcess failed' }
        if (-not $got.Contains($wantControl)) { throw "A dry run's LaunchDriver check refused a private desktop, or launched (got: $got)." }
        if ($framePacingOnDefault) {
            $got = Get-FramePacingLaunchRefusal { $framePacingProbe::Spawn($missingExe, '"x"', $launchDir, 'WinSta0\Default', $launchLog, $true, $false) }
            if (-not $got.Contains('A child must not start on Default or the input desktop')) { throw "A dry run's Spawn did not refuse Default (got: $got)." }
            $got = Get-FramePacingLaunchRefusal { $framePacingProbe::Spawn($missingExe, '"x"', $launchDir, 'WinSta0\Default', $launchLog, $true, $true) }
            if (-not $got.Contains('CreateProcess failed')) { throw "A visible Spawn's check refused Default, or launched (got: $got)." }
            $got = Get-FramePacingLaunchRefusal { $framePacingProbe::LaunchDriver($missingExe, '"x"', $launchDir, 'WinSta0\Default', [IntPtr]::Zero, $true) }
            if (-not $got.Contains('CreateProcess failed')) { throw "A visible LaunchDriver's check refused Default, or launched (got: $got)." }
            $framePacingDesktopCase = 'launch-desktop (dry: Spawn foreign and Default, LaunchDriver Default and own; visible: Spawn foreign, LaunchDriver private; controls: dry driver private, visible Spawn and driver on Default)'
        } else {
            $framePacingDesktopCase = 'launch-desktop (dry: Spawn foreign, LaunchDriver Default and own; visible: Spawn foreign, LaunchDriver private; control: dry driver private; the Default cases skipped off an unlocked Default)'
        }
    } finally { [IO.Directory]::Delete($launchDir, $true) }
} else { $framePacingDesktopCase = 'launch-desktop skipped (no readable desktop)' }
Write-Host "Frame-pacing harness contract: $framePacingMutations rules, each with a rejected mutation; $($framePacingCases -join '; '); supervision close $([Math]::Round([double]$script:framePacingSupervisionCloseMs, 3)) ms after the observation (reported, not judged); $framePacingJobCase; $framePacingDesktopCase"
