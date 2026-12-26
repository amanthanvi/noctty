# The hidden-desktop harnesses added for PKG-76 (profile matrix, -Embedding idle) start real
# copies of noctty on ephemeral hosted runners, and the skip budget decides what CI may skip
# silently. Both are pinned here: the safety rules by what the files may contain, the budget script
# by running it on synthetic logs.
$hiddenLib = Join-Path $repoRoot 'test\windows\hidden-win11-lib.ps1'
$hiddenScripts = @(
    Join-Path $repoRoot 'test\windows\hidden-win11-profile-matrix.ps1'
    Join-Path $repoRoot 'test\windows\hidden-win11-embedding-idle.ps1'
)

# Remove-PowerShellComments (ContractHelpers.ps1) gives a script's text without its comments, so a comment cannot
# satisfy or trip a pattern.
$hiddenForbidden = '(?s)\A(?!.*(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|Set-Clipboard|Get-Clipboard|SetClipboardData|Start-Process|Invoke-Item|Register-Default|Remove-Item\s+-Recurse))'
$hiddenLibText = Remove-PowerShellComments (Get-Content -LiteralPath $hiddenLib -Raw)
$hiddenContracts = @(
    @{
        File = $hiddenLib
        Content = { $hiddenLibText }
        Pattern = '(?s)function Assert-MeasureAumid.*?io\.github\.amanthanvi\.noctty\.measure.*?throw'
        Kind = 'Text'
        Description = 'a launch is refused unless the binary carries the measurement AUMID, or the caller says it is an ephemeral runner'
    }
    @{
        File = $hiddenLib
        Content = { $hiddenLibText }
        Pattern = '(?s)function Start-HiddenNoctty.*?noctty\.portable.*?throw.*?"WinSta0\\\$DesktopName"'
        Kind = 'Text'
        Description = 'every noctty copy is portable and is started on an explicit desktop'
    }
    @{
        File = $hiddenLib
        Content = { $hiddenLibText }
        Pattern = $hiddenForbidden
        Kind = 'Text'
        Description = 'the shared hidden-desktop library uses no real input, foreground, clipboard, Start-Process or recursive delete'
    }
    @{
        File = $hiddenLib
        Content = { $hiddenLibText }
        Pattern = '(?s)GetClipboardSequenceNumber\(\).*?Clipboard sequence number changed'
        Kind = 'Text'
        Description = 'the clipboard sequence number is compared before and after a run'
    }
    @{
        File = $hiddenLib
        Content = { $hiddenLibText }
        Pattern = '(?s)StartupUnchanged.*?HistoryUnchanged.*?throw.*?real startup-attempts\.json changed.*?PowerShell history file changed'
        Kind = 'Text'
        Description = 'the real recovery ledger and PowerShell history are checked after a run'
    }
)
foreach ($script in $hiddenScripts) {
    $text = Remove-PowerShellComments (Get-Content -LiteralPath $script -Raw)
    $name = Split-Path -Leaf $script
    $hiddenContracts += @{
        File = $script
        Content = $text
        Pattern = '(?s)Assert-MeasureAumid.*?Invoke-HiddenDriver'
        Kind = 'Text'
        Description = "$name checks the AUMID before it starts anything"
    }
    $hiddenContracts += @{
        File = $script
        Content = $text
        Pattern = $hiddenForbidden
        Kind = 'Text'
        Description = "$name uses no real input, foreground, clipboard, Start-Process or recursive delete"
    }
    if ($name -eq 'hidden-win11-profile-matrix.ps1') { $hiddenContracts += @{
        File = $script
        Content = $text
        Pattern = "(?s)'--single-instance=false'.*?--class=noctty-test-pkg76"
        Kind = 'Text'
        Description = "$name starts every noctty with single-instance off and a unique class"
    } }
}
Invoke-ContractTable -Contracts $hiddenContracts

# The developer-machine first-live leaves use the local driver's owned job and
# receipt-bound measurement copy. They are separate from the hosted leaf plan.
foreach ($name in @('hidden-win11-cli-automation.ps1', 'hidden-win11-uia-rows.ps1')) {
    $path = Join-Path $repoRoot "test\windows\$name"
    $text = Remove-PowerShellComments (Get-Content -LiteralPath $path -Raw)
    if ($text -notmatch $hiddenForbidden -or
        $text -notmatch '(?s)Assert-InteractiveWin11MeasureBuild.*?Invoke-LocalHiddenDriver.*?-PassDesktopName -GuardClipboard -OmitIcon.*?Assert-LocalHiddenFixture.*?\[HiddenLocal\]::Spawn') {
        throw "$name must validate the measurement copy and launch via the guarded private-desktop driver."
    }
}

# Exercise extracted functions with managed native-call stand-ins, plus bounded native
# observations of this process and an empty job. No child, window, registry write or real state read.
function Get-HiddenFunction([string] $Text, [string] $Name) {
    $ast = [Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
    $function = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name }, $true)
    if (-not $function) { throw "Missing hidden harness function $Name." }
    return $function.Extent.Text
}
$script:mutationControls = 0
function Assert-HiddenMutation([string] $Name, [string] $Original, [string] $Mutated, [scriptblock] $Validate) {
    if ($Original -ceq $Mutated) { throw "Mutation '$Name' changed no code." }
    & $Validate $Original
    $rejected = $false
    try { & $Validate $Mutated } catch { $rejected = $true }
    if (-not $rejected) { throw "Hidden harness contract accepted mutation '$Name'." }
    $script:mutationControls++
}

$runnerGuard = Get-HiddenFunction $hiddenLibText 'Assert-HiddenRunner'
function Test-HiddenRunnerGuard([string] $Code) {
    . ([scriptblock]::Create($Code))
    $savedActions = $env:GITHUB_ACTIONS; $savedRunner = $env:RUNNER_ENVIRONMENT
    try {
        foreach ($fixture in @(@('true', 'github-hosted', $false), @('true', 'self-hosted', $true), @('', '', $true), @('', 'github-hosted', $true))) {
            $env:GITHUB_ACTIONS = $fixture[0]; $env:RUNNER_ENVIRONMENT = $fixture[1]
            $blocked = $false
            try { Assert-HiddenRunner } catch { $blocked = $true }
            if ($blocked -ne $fixture[2]) { throw 'Runner gate accepted a local/self-hosted launch or refused the hosted fixture.' }
        }
    } finally { $env:GITHUB_ACTIONS = $savedActions; $env:RUNNER_ENVIRONMENT = $savedRunner }
}
Assert-HiddenMutation 'self-hosted runner allowed' $runnerGuard ($runnerGuard.Replace("'github-hosted'", "'self-hosted'")) ${function:Test-HiddenRunnerGuard}
foreach ($script in $hiddenScripts) {
    $text = Remove-PowerShellComments (Get-Content -LiteralPath $script -Raw)
    if ($text -notmatch "(?m)^\. \(Join-Path .+ 'hidden-win11-lib.ps1'\)\r?\nAssert-HiddenRunner\r?\n" -or
        $text -notmatch '(?m)^\s+Assert-HiddenDesktop -Job \$job -DesktopName \$desktopName -ReceiptPath') {
        throw 'Hidden harness lost its entry runner gate or observed-thread desktop checks.'
    }
}

# The weekly desktop control deliberately creates a window on Default.
# Inspect its source only. The helper gates cannot replace the entry gate.
$desktopControl = Remove-PowerShellComments (Get-Content -LiteralPath (Join-Path $repoRoot 'test\windows\hidden-win11-desktop-control.ps1') -Raw)
function Test-DesktopControlStructure([string] $Code) {
    $ast = [Management.Automation.Language.Parser]::ParseInput($Code, [ref]$null, [ref]$null)
    $entry = $ast.EndBlock.Statements
    if ($entry[0].Extent.Text -ne '$ErrorActionPreference = ''Stop''' -or
        $entry[1].Extent.Text -ne '. (Join-Path $PSScriptRoot ''hidden-win11-lib.ps1'')' -or
        $entry[2].Extent.Text -ne 'Assert-HiddenRunner') {
        throw 'The desktop control must check the hosted runner immediately after loading the library.'
    }
    if ($Code -notmatch $hiddenForbidden -or $Code -match '\b(ShowWindow|SetActiveWindow|SwitchDesktop|BringWindowToTop|OpenClipboard)\b') {
        throw 'The desktop control contains a prohibited operation.'
    }
    $window = Get-HiddenFunction $Code 'Invoke-DesktopControlWindow'
    # One declaration and one call. Require WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
    # and WS_POPUP without WS_VISIBLE at the actual creation site.
    if ([regex]::Matches($window, '\bCreateWindowExW\s*\(').Count -ne 2 -or
        $window -cnotmatch '(?m)^\s*var hwnd = CreateWindowExW\(0x08000080, "STATIC", "", 0x80000000,') {
        throw 'The Default desktop control requires a hidden, nonactivating tool window.'
    }
}
Assert-HiddenMutation 'desktop control missing entry gate' $desktopControl ($desktopControl -replace '(?m)^Assert-HiddenRunner\r?\n', '') ${function:Test-DesktopControlStructure}
Assert-HiddenMutation 'desktop control clipboard access' $desktopControl ($desktopControl + "`nGet-Clipboard") ${function:Test-DesktopControlStructure}
Assert-HiddenMutation 'desktop control visible window' $desktopControl ($desktopControl.Replace('0x80000000', '0x90000000')) ${function:Test-DesktopControlStructure}
Assert-HiddenMutation 'desktop control activating window' $desktopControl ($desktopControl.Replace('0x08000080', '0x00000080')) ${function:Test-DesktopControlStructure}

# Run the actual launch sequence with managed stand-ins. No native process
# or file is created, including when the driver requests stderr capture.
$launch = [regex]::Match($hiddenLibText, '(?ms)^    public static ProcessInfo Launch\(.*?^    }').Value
function Test-HiddenLaunch([string] $Method) {
    $typeName = 'HiddenLaunch' + [guid]::NewGuid().ToString('N')
    $support = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class TYPE_NAME {
    public struct Startup { public int cb, flags; public string desktop; public IntPtr error; }
    public struct ProcessInfo { public IntPtr process, thread; }
    public struct SecurityAttributes { public int length; public bool inherit; }
    public static string Calls;
    static IntPtr CreateFileW(string p, uint a, uint s, ref SecurityAttributes sa, uint d, uint f, IntPtr t) { return new IntPtr(3); }
    static bool CloseHandle(IntPtr h) { return true; }
    static bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref Startup si, out ProcessInfo pi) {
        if (si.desktop != @"WinSta0\contract-private" || !inherit || (flags & 0x08000004) != 0x08000004) throw new Exception("Wrong desktop or creation flags");
        Calls += "create ";
        pi = new ProcessInfo { process = new IntPtr(1), thread = new IntPtr(2) };
        return true;
    }
    static bool AssignProcessToJobObject(IntPtr job, IntPtr process) {
        Calls += "assign ";
        return job == new IntPtr(7) && process == new IntPtr(1);
    }
    static uint ResumeThread(IntPtr thread) {
        Calls += "resume";
        return thread == new IntPtr(2) ? 1u : uint.MaxValue;
    }
    static bool TerminateProcess(IntPtr process, uint code) { throw new Exception("Launch failed"); }
METHOD
}
'@
    $type = Add-Type -TypeDefinition ($support.Replace('TYPE_NAME', $typeName).Replace('METHOD', $Method)) -PassThru | Where-Object Name -eq $typeName
    foreach ($stderr in @('', 'unused-stderr')) {
        $type::Calls = ''
        $null = $type::Launch('unused.exe', 'unused', 'unused', 'WinSta0\contract-private', [IntPtr]7, $stderr)
        if ($type::Calls -cne 'create assign resume') { throw 'Hidden driver must join the owned job before resuming.' }
    }
}
Assert-HiddenMutation 'missing private desktop' $launch ($launch.Replace('desktop = desktop', 'desktop = null')) ${function:Test-HiddenLaunch}
Assert-HiddenMutation 'created running' $launch ($launch.Replace('0x08004004', '0x08004000')) ${function:Test-HiddenLaunch}
$assign = '!AssignProcessToJobObject(job, pi.process)'
$resume = 'ResumeThread(pi.thread) == 0xFFFFFFFF'
Assert-HiddenMutation 'resume before assignment' $launch ($launch.Replace("$assign || $resume", "$resume || $assign")) ${function:Test-HiddenLaunch}

# No desktop connection and a failed observation both return NULL. Exercise
# the actual branch with a stale error, an unconnected thread and a denial.
$threadDesktop = [regex]::Match($hiddenLibText, '(?ms)^    public static string ThreadDesktopName\(.*?^    }').Value
function Test-ThreadDesktopResult([string] $Method) {
    $typeName = 'ThreadDesktop' + [guid]::NewGuid().ToString('N')
    $support = @'
using System;
using System.Text;
public static class TYPE_NAME {
    static int lastError = 5;
    static void SetLastError(int value) { lastError = value; }
    static class Marshal { public static int GetLastWin32Error() { return lastError; } }
    static IntPtr GetThreadDesktop(uint id) {
        if (id == 2) lastError = 5;
        return id >= 3 ? new IntPtr(id) : IntPtr.Zero;
    }
    static bool GetUserObjectInformationW(IntPtr d, int i, StringBuilder b, int n, out int needed) {
        if (d == new IntPtr(4)) { needed = 1024; lastError = 122; return false; }
        b.Append("fixture"); needed = 16; return true;
    }
METHOD
}
'@
    $type = Add-Type -TypeDefinition ($support.Replace('TYPE_NAME',$typeName).Replace('METHOD',$Method)) -PassThru | Where-Object Name -eq $typeName
    if ($null -ne $type::ThreadDesktopName(1)) { throw 'An unconnected thread returned a desktop.' }
    if ($type::ThreadDesktopName(3) -cne 'fixture') { throw 'Missing a connected desktop.' }
    foreach ($case in @(@(2, 5, 'GetThreadDesktop'), @(4, 122, 'GetUserObjectInformationW'))) {
        try { $null = $type::ThreadDesktopName($case[0]) }
        catch [ComponentModel.Win32Exception] {
            if ($_.Exception.NativeErrorCode -eq $case[1] -and $_.Exception.Message -ceq $case[2]) { continue }
            throw
        }
        throw "The desktop observation lost a failure in $($case[2])."
    }
}
Assert-HiddenMutation 'stale last error' $threadDesktop ($threadDesktop.Replace('SetLastError(0);','')) ${function:Test-ThreadDesktopResult}
Assert-HiddenMutation 'denied query treated as disconnected' $threadDesktop ($threadDesktop.Replace('if (error == 0)', 'if (error == 0 || error == 5)')) ${function:Test-ThreadDesktopResult}
$nameError = 'throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "GetUserObjectInformationW")'
Assert-HiddenMutation 'unreadable name treated as disconnected' $threadDesktop ($threadDesktop.Replace($nameError, 'return null')) ${function:Test-ThreadDesktopResult}
Assert-HiddenMutation 'wrong desktop error stage' $threadDesktop ($threadDesktop.Replace('"GetUserObjectInformationW"', '"GetThreadDesktop"')) ${function:Test-ThreadDesktopResult}

# Real native observation only: no process/window is created and no existing job is touched.
. $hiddenLib
$closeImport = [HiddenWin].GetMethod('CloseDesktop').GetCustomAttributes([Runtime.InteropServices.DllImportAttribute], $false)
if ($closeImport.Count -ne 1 -or -not $closeImport[0].SetLastError) { throw 'CloseDesktop must preserve the native error consumed by observer cleanup diagnostics.' }
$ownerImport = [HiddenWin].GetMethod('GetWindowThreadProcessId', [Reflection.BindingFlags]'Static,NonPublic').GetCustomAttributes([Runtime.InteropServices.DllImportAttribute], $false)
if ($ownerImport.Count -ne 1 -or -not $ownerImport[0].SetLastError) { throw 'GetWindowThreadProcessId must preserve its native failure code.' }
$nativeRows = @([HiddenWin]::ObserveDesktopThreads([int[]]@($PID)))
if (-not $nativeRows.Count -or @($nativeRows | Where-Object { $_.Error -or (-not $_.Desktop -and -not $_.Unconnected -and -not $_.Exited -and -not $_.ThreadExited) }).Count) {
    throw 'Native observation of this PowerShell process produced query error rows.'
}
if (-not [HiddenWin]::CurrentDesktopName()) { throw 'Native current-desktop connection did not resolve.' }
$callingDesktop = [HiddenWin]::CurrentDesktopName()
if (-not [HiddenWin]::CurrentWindowStationName()) { throw 'Native window station query did not resolve.' }
$emptyJob = [HiddenWin]::CreateOwnedJob()
try {
    if (@([HiddenWin]::JobProcessIds($emptyJob)).Count -or @([HiddenWin]::DefaultJobWindows($emptyJob)).Count -or @([HiddenWin]::PrivateJobWindows($emptyJob, $callingDesktop)).Count) { throw 'A new owned job must have no process or visible job window.' }
} finally { $null = [HiddenWin]::StopOwnedJob($emptyJob) }
Write-Host "Native no-launch desktop checks: $($nativeRows.Count) own-process threads ($(@($nativeRows | Where-Object Desktop).Count) connected, $(@($nativeRows | Where-Object Unconnected).Count) unconnected) without errors; empty job/process/window queries passed"

$embeddingText = Remove-PowerShellComments (Get-Content -LiteralPath $hiddenScripts[1] -Raw)

# Exercise the actual poll with one simulated tick. The ordinary-window
# control must still check confinement, but only -Embedding forbids windows.
$embeddingAst = [Management.Automation.Language.Parser]::ParseInput($embeddingText, [ref]$null, [ref]$null)
$embeddingPoll = $embeddingAst.Find({
    param($n)
    $n -is [Management.Automation.Language.TryStatementAst] -and
        $n.Body.Statements[0] -is [Management.Automation.Language.WhileStatementAst] -and
        $n.Extent.Text.Contains('FatalDesktopObservation')
}, $true).Extent.Text
if (-not $embeddingPoll) { throw 'Missing embedding desktop observation loop.' }
$embeddingPoll = $embeddingPoll.Replace('[HiddenWin]::VisibleTopLevelClasses($started.Pid)', '@()').Replace('[HiddenWin]', '[NoNativeCallsInEmbeddingPoll]')
# Run only the window classification tail with synthetic enumeration rows.
$windowCheck = Get-HiddenFunction $hiddenLibText 'Assert-HiddenDesktop'
$windowCheck = [regex]::Match($windowCheck, '(?ms)^    \$toleratedHidden = .*?(?=^\})').Value
if (-not $windowCheck) { throw 'Missing private-window classification.' }
function Test-EmbeddingPoll([string] $Code, [string] $Classification = $windowCheck) {
    foreach ($case in @('empty', 'window', 'hidden host', 'visible lifecycle', 'query failed', 'ordinary control')) {
        $Run = $repoRoot; $desktopName = 'fixture'; $job = [IntPtr]7
        $NegativeControl = $case -eq 'ordinary control'
        $started = @{ Process = [pscustomobject]@{ Ticks = 0 }; Pid = 42 }
        $started.Process | Add-Member ScriptProperty HasExited { $this.Ticks++ -gt 0 }
        $sw = @{ Elapsed = @{ TotalSeconds = 0 } }; $closed = $false
        $calls = [Collections.Generic.List[string]]::new()
        $checks = @(); $classes = @()
        function Assert-HiddenDesktop($Job, $DesktopName, $ReceiptPath, [switch] $NoWindows) {
            if ($Job -ne [IntPtr]7 -or $DesktopName -cne 'fixture') { throw 'Wrong job or desktop' }
            $calls.Add($(if ($NoWindows) { 'empty' } else { 'confined' }))
            if ($case -eq 'query failed') { throw 'Observation failed' }
            $rows = @(@{ ClassName = 'noctty.win32.lifecycle'; Visible = $false })
            if ($case -eq 'visible lifecycle') { $rows[0].Visible = $true }
            elseif ($case -ne 'empty') { $rows += @{ ClassName = 'noctty.win32.host'; Visible = $case -ne 'hidden host' } }
            . ([scriptblock]::Create($Classification))
        }
        function Check($Name, $Passed) { if (-not $Passed) { $calls.Add('failed') } }
        function Set-Content { param([Parameter(ValueFromPipeline)] $Value, $LiteralPath)
            process { if (($Value | ConvertFrom-Json).FatalDesktopObservation) { $calls.Add('receipt') } }
        }
        function Start-Sleep($Milliseconds) { $calls.Add('wait') }
        try { & ([scriptblock]::Create($Code)) } catch {
            if ($_.Exception.Message -cne 'Observation failed' -and $_.Exception.Message -notlike 'Hidden desktop unexpected private job window*') { throw }
            $calls.Add('rethrow')
        }
        $expected = switch ($case) {
            'empty' { 'confined,empty,wait' }
            { $_ -in 'window', 'hidden host', 'visible lifecycle' } { 'confined,empty,failed,receipt,rethrow' }
            'query failed' { 'confined,failed,receipt,rethrow' }
            'ordinary control' { 'confined,wait' }
        }
        if (($calls -join ',') -cne $expected) { throw "Embedding poll did not enforce confinement for $case." }
    }
}
Assert-HiddenMutation 'embedding window check dropped' $embeddingPoll ($embeddingPoll.Replace(' -NoWindows', '')) ${function:Test-EmbeddingPoll}
Assert-HiddenMutation 'embedding observation failure swallowed' $embeddingPoll ($embeddingPoll -replace '(?m)^    throw\r?$', '') ${function:Test-EmbeddingPoll}
Assert-HiddenMutation 'visible lifecycle window tolerated' $windowCheck ($windowCheck.Replace(' -and $_.Visible -eq $false', '')) { Test-EmbeddingPoll $embeddingPoll $args[0] }
Assert-HiddenMutation 'every hidden class tolerated' $windowCheck ($windowCheck.Replace('$toleratedHidden -ccontains $_.ClassName', '$true')) { Test-EmbeddingPoll $embeddingPoll $args[0] }

# The -Embedding delegation guard has one copy, which both hidden libraries dot-source.
$embeddingGuardText = Remove-PowerShellComments (Get-Content -LiteralPath (Join-Path $repoRoot 'test\windows\hidden-win11-embedding-guard.ps1') -Raw)
$delegationGuard = Get-HiddenFunction $embeddingGuardText 'Assert-EmbeddingDelegationSafe'
function Test-EmbeddingDelegationGuard([string] $Code) {
    . ([scriptblock]::Create($Code))
    foreach ($value in @($null, '', '{11111111-1111-1111-1111-111111111111}', '{33368c6f-d328-410c-b225-26dc9f12c728}', '33368C6F-D328-410C-B225-26DC9F12C728', 'missing-key', 'unreadable')) {
        function Get-ItemProperty {
            param($LiteralPath, $ErrorAction)
            if ($LiteralPath -cne 'HKCU:\Console\%%Startup' -or $ErrorAction -cne 'Stop') { throw 'Wrong delegation registry read.' }
            if ($value -eq 'missing-key') { throw [Management.Automation.ItemNotFoundException]::new('Fixture missing key') }
            if ($value -eq 'unreadable') { throw [UnauthorizedAccessException]::new('Fixture unreadable key') }
            return @{ DelegationTerminal = $value }
        }
        $blocked = $false
        try { Assert-EmbeddingDelegationSafe } catch { $blocked = $true }
        $expected = $value -like '*33368*-d328-410c-b225-26dc9f12c728*' -or $value -eq 'unreadable'
        if ($blocked -ne $expected) { throw 'Delegation guard failed to distinguish absent/unrelated selection from noctty or unreadable state.' }
    }
}
Assert-HiddenMutation 'real COM handoff CLSID unguarded' $delegationGuard ($delegationGuard.Replace('33368C6F-D328-410C-B225-26DC9F12C728', '11111111-1111-1111-1111-111111111111')) ${function:Test-EmbeddingDelegationGuard}
# Check the actual call sites as well as the callable guard; comments are already removed.
function Test-EmbeddingGuardCalls([string] $Code) {
    if ($Code -notmatch '(?m)^Assert-EmbeddingDelegationSafe\r?\n\s*if \(-not \$Driver\)' -or
        $Code -notmatch '(?m)^Assert-EmbeddingDelegationSafe\r?\n\$started = Start-HiddenNoctty') { throw 'Embedding launch lost the entry/prelaunch delegation guard.' }
}
Assert-HiddenMutation 'delegation guard call removed' $embeddingText ($embeddingText -replace '(?m)^Assert-EmbeddingDelegationSafe\r?\n', '') ${function:Test-EmbeddingGuardCalls}
Assert-HiddenMutation 'unreadable delegation key accepted' $delegationGuard ($delegationGuard.Replace('catch [Management.Automation.ItemNotFoundException] { return }', 'catch { return }')) ${function:Test-EmbeddingDelegationGuard}

# Every harness that starts -Embedding gets the guard from that one file: no private copy that
# no fixture above exercises.
$localLibText = Remove-PowerShellComments (Get-Content -LiteralPath (Join-Path $repoRoot 'test\windows\hidden-win11-local-lib.ps1') -Raw)
$restartManagerText = Remove-PowerShellComments (Get-Content -LiteralPath (Join-Path $repoRoot 'test\windows\hidden-win11-restart-manager.ps1') -Raw)
function Test-DelegationGuardSource([string] $Code) {
    if ($Code -notmatch "(?m)^\. \(Join-Path \`$PSScriptRoot 'hidden-win11-embedding-guard\.ps1'\)\r?$" -or
        $Code -match '(?im)^\s*function\s+[\w-]*Delegation') { throw 'A hidden library lost the shared delegation guard or carries a copy of its own.' }
}
foreach ($libText in @($hiddenLibText, $localLibText)) {
    Assert-HiddenMutation 'shared delegation guard not dot-sourced' $libText ($libText -replace "(?m)^\. \(Join-Path \`$PSScriptRoot 'hidden-win11-embedding-guard\.ps1'\)\r?\n", '') ${function:Test-DelegationGuardSource}
}
# The Restart Manager harness's embedding-idle case runs by default: the guard runs before the
# driver starts whenever that case is selected, right before the only -Embedding launch, and the
# harness defines no guard of its own.
function Test-RestartManagerGuardCalls([string] $Code) {
    $entry = [regex]::Match($Code, "(?m)^if\(\`$requestedCases -contains 'embedding-idle'\) \{ Assert-EmbeddingDelegationSafe \}\r?$")
    $driver = $Code.IndexOf('Invoke-LocalHiddenDriver')
    $launches = @([regex]::Matches($Code, '(?m)^.*\bStart-Case\b[^\r\n]*\s-Embedding\b'))
    $guarded = @([regex]::Matches($Code, '(?m)^\s*Assert-EmbeddingDelegationSafe\r?\n.*\bStart-Case\b[^\r\n]*\s-Embedding\b'))
    if (-not $entry.Success -or $driver -lt 0 -or $entry.Index -gt $driver -or
        $Code -notmatch "(?m)^\`$requestedCases=if\(\`$Cases\) \{[^\r\n]*\} else \{ @\('embedding-idle'\) \}\r?$" -or
        $launches.Count -lt 1 -or $guarded.Count -ne $launches.Count -or
        $Code -match '(?im)^\s*function\s+[\w-]*Delegation') { throw 'The Restart Manager harness lost its entry or prelaunch delegation guard, or carries a copy of its own.' }
}
Assert-HiddenMutation 'Restart Manager entry delegation guard removed' $restartManagerText ($restartManagerText -replace "(?m)^if\(\`$requestedCases -contains 'embedding-idle'\) \{ Assert-EmbeddingDelegationSafe \}\r?\n", '') ${function:Test-RestartManagerGuardCalls}
Assert-HiddenMutation 'Restart Manager entry guard skipped by default' $restartManagerText ($restartManagerText.Replace("else { @('embedding-idle') }", 'else { @() }')) ${function:Test-RestartManagerGuardCalls}
Assert-HiddenMutation 'Restart Manager prelaunch delegation guard removed' $restartManagerText ($restartManagerText -replace '(?m)^\s*Assert-EmbeddingDelegationSafe\r?\n(?=.*\bStart-Case\b[^\r\n]*\s-Embedding\b)', '') ${function:Test-RestartManagerGuardCalls}
Assert-HiddenMutation 'Restart Manager private delegation guard' $restartManagerText ($restartManagerText -replace '(?m)^(\$requestedCases=)', "function Assert-RmEmbeddingDelegationSafe { }`n`$1") ${function:Test-RestartManagerGuardCalls}

# The process-tree walk, Get-Descendants (the profile matrix finds the shell under noctty with it),
# follows ParentProcessId, which is a number and not an identity: Windows reuses numbers, so a
# process whose parent exited can name a newer process that took its number. Here noctty (100) took
# the number of an older process whose stale children (500, and 600 under it) still name it, and
# noctty's own real parent is 600, so the links form the cycle 100 -> 500 -> 600 -> 100. Its real
# descendants are cmd.exe (101) and conhost.exe (102); the stale 500 is a pwsh.exe listed first,
# which a walk without the age rule takes for noctty's shell, and the stale 103 names 101 but is
# older than it (not older than noctty), which a rule that compares a child with the root instead of
# its own parent keeps. With one start time for all, only the visited set ends the cycle; a start
# time CIM did not return proves nothing. The fake CIM query drops CreationDate unless it is asked
# for, as CIM does, and records the deadline. The walk runs in a runspace of its own with a deadline,
# because a walk that regresses hangs instead of throwing.
$walkStart = [datetime]'2026-10-25T02:00:00Z'
function New-WalkProcess([int] $Id, [int] $Parent, [string] $Name, $Created) {
    [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; ExecutablePath = "C:\fixture\$Name"; CommandLine = $Name; CreationDate = $Created }
}
$walkTables = @(
    @{ Name = 'a recycled parent number'; Descendants = '101,102'; Table = @(
        New-WalkProcess 500 100 'pwsh.exe' $walkStart.AddHours(-1)
        New-WalkProcess 600 500 'stale.exe' $walkStart.AddHours(-1).AddSeconds(1)
        New-WalkProcess 100 600 'noctty.exe' $walkStart
        New-WalkProcess 103 101 'pwsh.exe' $walkStart.AddMilliseconds(500)
        New-WalkProcess 101 100 'cmd.exe' $walkStart.AddSeconds(1)
        New-WalkProcess 102 101 'conhost.exe' $walkStart.AddSeconds(2)
        New-WalkProcess 700 4 'other.exe' $walkStart.AddHours(-2)) }
    @{ Name = 'a parent cycle with one start time'; Descendants = '500,600'; Table = @(
        New-WalkProcess 100 600 'noctty.exe' $walkStart
        New-WalkProcess 500 100 'cmd.exe' $walkStart
        New-WalkProcess 600 500 'stale.exe' $walkStart) }
    @{ Name = 'a child without a start time'; Descendants = '110'; Table = @(
        New-WalkProcess 100 4 'noctty.exe' $walkStart
        New-WalkProcess 110 100 'cmd.exe' $null) }
)
$walkRunner = {
    param($Tables, $FunctionText)
    $script:walkTable = $null; $script:walkTimeout = $null
    function Get-CimInstance {
        [CmdletBinding()] param([string] $ClassName, [string[]] $Property, [uint32] $OperationTimeoutSec)
        if ($ClassName -cne 'Win32_Process') { throw "Unexpected CIM class $ClassName." }
        $script:walkTimeout = $OperationTimeoutSec
        if ($Property -and $Property -notcontains 'CreationDate') { return @($script:walkTable | Select-Object ProcessId, ParentProcessId, Name, ExecutablePath, CommandLine) }
        return $script:walkTable
    }
    . ([scriptblock]::Create($FunctionText))
    foreach ($case in $Tables) {
        $script:walkTable = $case.Table
        $ids = (@(Get-Descendants 100 | ForEach-Object { [int]$_.ProcessId }) | Sort-Object) -join ','
        [pscustomobject]@{ Name = $case.Name; Ids = $ids; Timeout = $script:walkTimeout }
    }
}
function Test-HiddenDescendants([string] $Code) {
    $results = @(Invoke-ContractScriptWithDeadline -Script $walkRunner -Arguments @($walkTables, $Code) -TimeoutSeconds 10 `
            -HangMessage 'Get-Descendants did not return for a process table with a parent cycle.')
    foreach ($case in $walkTables) {
        $got = $results | Where-Object { $_.Name -ceq $case.Name }
        if ($got.Ids -cne $case.Descendants) { throw "Get-Descendants returned '$($got.Ids)' for $($case.Name); expected '$($case.Descendants)'." }
        if ($got.Timeout -lt 1 -or $got.Timeout -gt 60) { throw 'Get-Descendants queried the process table without a deadline.' }
    }
}
$descendantsWalk = Get-HiddenFunction $hiddenLibText 'Get-Descendants'
Test-HiddenDescendants $descendantsWalk
Assert-HiddenMutation 'descendant walk without a visited set' $descendantsWalk ($descendantsWalk.Replace('if (-not $seen.Add([int]$child.ProcessId)) { continue }', '[void]$seen.Add([int]$child.ProcessId)')) ${function:Test-HiddenDescendants}
Assert-HiddenMutation 'descendant walk without the age rule' $descendantsWalk ($descendantsWalk.Replace('$childStart.ToUniversalTime() -lt $parentStart.ToUniversalTime()', '$false')) ${function:Test-HiddenDescendants}
Assert-HiddenMutation 'descendant walk dating children against the root' $descendantsWalk ($descendantsWalk.Replace('$parentStart = $started[$parent]', '$parentStart = $started[$RootPid]')) ${function:Test-HiddenDescendants}
Assert-HiddenMutation 'descendant walk without start times' $descendantsWalk ($descendantsWalk.Replace(', CreationDate -OperationTimeoutSec', ' -OperationTimeoutSec')) ${function:Test-HiddenDescendants}
Assert-HiddenMutation 'descendant query without a deadline' $descendantsWalk ($descendantsWalk.Replace(' -OperationTimeoutSec 15', '')) ${function:Test-HiddenDescendants}

# Pin the actual executable workflow line, so a comment or reporting-only invocation cannot pass.
$skipWorkflow = Get-Content -LiteralPath (Join-Path $repoRoot '.github\workflows\windows10-branches.yml') -Raw
function Test-HiddenWorkflowCoverage([string] $Code) {
    $profileCommand = [regex]::Match($Code, '(?m)^        run: (\./test/windows/hidden-win11-profile-matrix\.ps1[^\r\n]*)$').Groups[1].Value
    $controlCommand = [regex]::Matches($Code, '(?m)^        run: (\./test/windows/hidden-win11-embedding-idle\.ps1[^\r\n]*)$') |
        ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -match ' -NegativeControl(?: |$)' }
    if ($profileCommand -notmatch ' -RequireAll(?: |$)' -or @($controlCommand).Count -ne 1 -or $controlCommand -notmatch ' -Renderer d3d11-warp(?: |$)') {
        throw 'Hosted workflow must require all profiles and run the embedding window negative control with WARP.'
    }
    foreach ($exclude in @('!hidden-evidence/**/*.exe', '!hidden-evidence/**/*.dll', '!hidden-evidence/**/*.pdb', '!hidden-evidence/**/share/**')) {
        if ($Code -notmatch ('(?m)^            ' + [regex]::Escape($exclude) + '\r?$')) { throw 'Hidden evidence upload must exclude copied binaries and resources.' }
    }
}
Assert-HiddenMutation 'workflow missing-profile coverage optional' $skipWorkflow ($skipWorkflow.Replace(' -RequireAll', '')) ${function:Test-HiddenWorkflowCoverage}
Assert-HiddenMutation 'workflow embedding negative control lost' $skipWorkflow ($skipWorkflow.Replace(' -NegativeControl', '')) ${function:Test-HiddenWorkflowCoverage}
Assert-HiddenMutation 'workflow binaries uploaded' $skipWorkflow ($skipWorkflow.Replace('!hidden-evidence/**/*.exe', 'hidden-evidence/**/*.exe')) ${function:Test-HiddenWorkflowCoverage}
function Test-SkipWorkflow([string] $Code) {
    $command = [regex]::Match($Code, '(?m)^        run: (\./scripts/check-test-skips\.ps1[^\r\n]*)$').Groups[1].Value
    if ($command -cne './scripts/check-test-skips.ps1 -TestLog ghostty-test.log -Runner windows-2022') { throw 'Windows 2022 workflow must enforce its skip budget.' }
}
Assert-HiddenMutation 'workflow reporting only' $skipWorkflow ($skipWorkflow.Replace('-Runner windows-2022', '-Runner windows-2022 -Report')) ${function:Test-SkipWorkflow}
# The windows-2025 budget, which the Test workflow's nightly checks against the
# per-test log its timing run leaves (SKIP-BUDGET-2025 in test-harnesses.md).
# Nothing checked that budget before, and it went stale unseen.
$skipNightlyWorkflow = Get-Content -LiteralPath (Join-Path $repoRoot '.github\workflows\test.yml') -Raw
function Test-SkipNightlyWorkflow([string] $Code) {
    $job = Get-YamlJobText -Content $Code -Name 'tests' -Source 'test.yml'
    if ($job -notmatch '(?m)^    runs-on: windows-2025\r?$') { throw 'The windows-2025 budget must run on the windows-2025 image.' }
    $nightly = "        if: success() && (github.event_name == 'schedule' || github.event_name == 'workflow_dispatch')"
    $timing = Get-YamlStepBlock -Content $job -Name 'Per-test timing (report only)' -Source 'test.yml tests'
    # The log's directory is the timing script's default, which the budget and the upload read.
    # Whole lines: a clause appended to an `if:` keeps the old text as a substring.
    if ($timing -notmatch '(?m)^          \./scripts/ci-test-timing\.ps1 -TestExe \./zig-out/bin/ghostty-test\.exe\r?$' -or
        $timing -notmatch ('(?m)^' + [regex]::Escape($nightly) + '\r?$')) {
        throw 'The nightly timing run must leave its per-test log in test-timing.'
    }
    # The nightly, and a dispatch other than the optional interactive composite's
    # (no release requires that run since 2026-11-22; a budget drift still must not fail it).
    $budgetWhen = "        if: success() && (github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && !inputs.run_interactive_win11))"
    $budget = Get-YamlStepBlock -Content $job -Name 'Skip budget (windows-2025)' -Source 'test.yml tests'
    if ($budget -notmatch '(?m)^        run: \./scripts/check-test-skips\.ps1 -TestLog test-timing/ghostty-test\.log -Runner windows-2025\r?$' -or
        $budget -notmatch ('(?m)^' + [regex]::Escape($budgetWhen) + '\r?$') -or
        $budget -match '(?m)^        continue-on-error:') {
        throw 'The nightly must enforce the windows-2025 skip budget on the timing run''s log.'
    }
    $upload = Get-YamlStepBlock -Content $job -Name 'Upload per-test results' -Source 'test.yml tests'
    if ($upload -notmatch '(?m)^          path: test-timing\r?$') { throw 'The nightly must upload the per-test log the budget read.' }
}
foreach ($mutation in @(
        @{ Name = 'nightly budget reporting only'; Code = $skipNightlyWorkflow.Replace('-Runner windows-2025', '-Runner windows-2025 -Report') }
        @{ Name = 'nightly budget removed'; Code = $skipNightlyWorkflow.Replace('      - name: Skip budget (windows-2025)', '      - name: Skip budget (windows-2025, disabled)') }
        @{ Name = 'nightly budget never runs'; Code = $skipNightlyWorkflow.Replace("        if: success() && (github.event_name == 'schedule' || (github.event_name == 'workflow_dispatch' && !inputs.run_interactive_win11))`n        shell: pwsh`n        run: ./scripts/check-test-skips.ps1", "        if: false`n        shell: pwsh`n        run: ./scripts/check-test-skips.ps1") }
        @{ Name = 'nightly budget blocks the interactive composite dispatch'; Code = $skipNightlyWorkflow.Replace("(github.event_name == 'workflow_dispatch' && !inputs.run_interactive_win11))`n        shell: pwsh`n        run: ./scripts/check-test-skips.ps1", "github.event_name == 'workflow_dispatch')`n        shell: pwsh`n        run: ./scripts/check-test-skips.ps1") }
        @{ Name = 'nightly budget widened by an appended clause'; Code = $skipNightlyWorkflow.Replace("!inputs.run_interactive_win11))`n        shell: pwsh`n        run: ./scripts/check-test-skips.ps1", "!inputs.run_interactive_win11)) || github.event_name == 'workflow_dispatch'`n        shell: pwsh`n        run: ./scripts/check-test-skips.ps1") }
        @{ Name = 'nightly budget ignores failure'; Code = $skipNightlyWorkflow.Replace("      - name: Skip budget (windows-2025)`n", "      - name: Skip budget (windows-2025)`n        continue-on-error: true`n") }
        @{ Name = 'nightly budget reads another log'; Code = $skipNightlyWorkflow.Replace('-TestLog test-timing/ghostty-test.log', '-TestLog ghostty-test.log') }
        @{ Name = 'nightly timing log moved'; Code = $skipNightlyWorkflow.Replace('./scripts/ci-test-timing.ps1 -TestExe ./zig-out/bin/ghostty-test.exe', './scripts/ci-test-timing.ps1 -TestExe ./zig-out/bin/ghostty-test.exe -OutputDirectory elsewhere') }
    )) {
    Assert-HiddenMutation $mutation.Name $skipNightlyWorkflow $mutation.Code ${function:Test-SkipNightlyWorkflow}
}

# The skip budget, run on synthetic output of the test executable.
$skipScript = Join-Path $repoRoot 'scripts\check-test-skips.ps1'
$skipBudget = Join-Path $repoRoot 'test\windows\test-skip-budget.json'
$budget = Get-Content -LiteralPath $skipBudget -Raw | ConvertFrom-Json
if ($budget.schema_version -ne 1 -or -not $budget.familyPrefix) { throw 'test-skip-budget.json lost its schema version or family prefix.' }
if (-not $budget.runners.'windows-2022') { throw 'The enforcing Windows 2022 workflow needs a measured runner budget.' }
if (-not $budget.runners.'windows-2025') { throw 'The enforcing Windows 2025 nightly needs a measured runner budget.' }
foreach ($runner in $budget.runners.PSObject.Properties) {
    $limits = $runner.Value
    if ([int]$limits.maxTotalSkipped -lt @($limits.allowedSkips).Count) {
        throw "Budget for $($runner.Name) has a bad maxTotalSkipped."
    }
    $names = @($limits.allowedSkips)
    if (@($names | Select-Object -Unique).Count -ne $names.Count) { throw "Budget for $($runner.Name) lists a test twice." }
    foreach ($n in $names) {
        if (-not $n.StartsWith($budget.familyPrefix, [StringComparison]::Ordinal)) { throw "Budget for $($runner.Name) lists '$n', outside '$($budget.familyPrefix)'." }
    }
}
$skipTemp = Join-Path ([IO.Path]::GetTempPath()) ('noctty-skip-budget-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $skipTemp | Out-Null
try {
    $fixtureBudget = Join-Path $skipTemp 'budget.json'
    @{
        schema_version = 1; familyPrefix = 'font.'
        runners = @{ r = @{ maxTotalSkipped = 3; allowedSkips = @('font.a.test.allowed skip') } }
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $fixtureBudget
    function Invoke-SkipFixture([string] $Name, [string[]] $Lines, [string] $Runner = 'r', [switch] $Report) {
        $log = Join-Path $skipTemp "$Name.log"
        Set-Content -LiteralPath $log -Value $Lines
        $reportArguments = @(); if ($Report) { $reportArguments += '-Report' }
        $output = & pwsh -NoProfile -File $skipScript -TestLog $log -Runner $Runner -BudgetFile $fixtureBudget @reportArguments 2>&1 | Out-String
        return @{ Exit = $LASTEXITCODE; Output = $output }
    }
    $okRun = @('1/4 font.a.test.allowed skip...SKIP', '2/4 font.b.test.runs...OK', '3/4 other.test.skips...SKIP', '4/4 font.c.test.runs...OK', '2 passed; 2 skipped; 0 failed.')
    $skipCases = @(
        @{ Name = 'an allowed skip within budget'; Lines = $okRun; Exit = 0; Match = 'PASS' }
        @{ Name = 'a result printed after log output'; Exit = 0; Match = 'PASS'
           Lines = @('1/3 font.a.test.allowed skip...[font] (warn): some log', '[font] (warn): another', 'SKIP', '2/3 font.b.test.runs...OK', '3/3 other.test...OK', '2 passed; 1 skipped; 0 failed.') }
        @{ Name = 'a font test that starts skipping'; Exit = 1; Match = 'not on the .r. allowlist: font\.b\.test\.runs'
           Lines = @('1/3 font.a.test.allowed skip...SKIP', '2/3 font.b.test.runs...SKIP', '3/3 other.test...OK', '1 passed; 2 skipped; 0 failed.') }
        @{ Name = 'a total above the budget'; Exit = 1; Match = '4 tests skipped; the .r. budget is 3'
           Lines = @('1/5 font.a.test.allowed skip...SKIP', '2/5 x.one...SKIP', '3/5 x.two...SKIP', '4/5 x.three...SKIP', '5/5 x.four...OK', '1 passed; 4 skipped; 0 failed.') }
        @{ Name = 'a run that died before its closing line'; Exit = 1; Match = 'did not finish'
           Lines = @('1/4 font.a.test.allowed skip...SKIP', '2/4 font.b.test.runs...OK') }
        @{ Name = 'counts that disagree'; Exit = 1; Match = 'inconsistent'
           Lines = @('1/2 font.b.test.runs...OK', '2/2 font.c.test.runs...OK', '5 passed; 0 skipped; 0 failed.') }
        @{ Name = 'no per-test lines at all'; Exit = 1; Match = 'no per-test lines'
           Lines = @('some other output') }
        @{ Name = 'all tests passed summary'; Exit = 0; Match = 'PASS'; Lines = @('1/1 font.b.test.runs...OK', 'All 1 tests passed.') }
        @{ Name = 'reporting an unknown runner'; Exit = 0; Match = 'font.a.test.allowed skip'; Runner = 'nowhere'; Report = $true; Lines = $okRun }
        @{ Name = 'reporting an incomplete log'; Exit = 1; Match = 'did not finish'; Report = $true; Lines = @('1/2 x...OK') }
        @{ Name = 'reporting malformed counts'; Exit = 1; Match = 'inconsistent'; Report = $true; Lines = @('1/1 x...OK', '2 passed; 0 skipped; 0 failed.') }
        @{ Name = 'reporting without tests'; Exit = 1; Match = 'no per-test lines'; Report = $true; Lines = @('some other output') }
        @{ Name = 'changing announced totals'; Exit = 1; Match = 'announced totals changed'; Lines = @('1/3 x...OK', '2/2 y...OK', 'All 2 tests passed.') }
        @{ Name = 'duplicate test index'; Exit = 1; Match = 'not sequential'; Lines = @('1/2 x...OK', '1/2 y...OK', 'All 2 tests passed.') }
        @{ Name = 'missing test result before header'; Exit = 1; Match = 'no result before'; Lines = @('1/2 x...some log', '2/2 y...OK', 'All 2 tests passed.') }
        @{ Name = 'missing result before summary'; Exit = 1; Match = 'no result before'; Lines = @('1/1 x...some log', 'All 1 tests passed.', 'OK') }
        @{ Name = 'test after summary'; Exit = 1; Match = 'follows the closing'; Lines = @('1/2 x...OK', 'All 2 tests passed.', '2/2 y...OK') }
        @{ Name = 'duplicate summary'; Exit = 1; Match = 'more than one closing'; Lines = @('1/1 x...OK', 'All 1 tests passed.', 'All 1 tests passed.') }
        @{ Name = 'failed test disguised by summary'; Exit = 1; Match = 'Parsed 0 Passed|Parsed 1 Failed'; Lines = @('1/1 x...FAIL (TestUnexpectedResult)', 'All 1 tests passed.') }
        @{ Name = 'complete failed run in report mode'; Exit = 1; Match = 'contains failed tests'; Report = $true; Lines = @('1/1 x...FAIL (TestUnexpectedResult)', '0 passed; 0 skipped; 1 failed.') }
        @{ Name = 'result without pending test'; Exit = 1; Match = 'result without a pending'; Lines = @('1/1 x...OK', 'SKIP', 'All 1 tests passed.') }
        @{ Name = 'malformed extra header'; Exit = 1; Match = 'Malformed per-test header'; Lines = @('1/1 x...OK', '2/1 missing result marker', 'All 1 tests passed.') }
    )
    foreach ($case in $skipCases) {
        $runner = if ($case.Runner) { $case.Runner } else { 'r' }
        $result = Invoke-SkipFixture ($case.Name -replace '\W', '-') $case.Lines -Runner $runner -Report:([bool]$case.Report)
        if ($result.Exit -ne $case.Exit -or $result.Output -notmatch $case.Match) {
            throw "Skip budget fixture '$($case.Name)': expected exit $($case.Exit) matching /$($case.Match)/, got exit $($result.Exit): $($result.Output)"
        }
    }
    $unknown = Invoke-SkipFixture 'unknown-runner' $okRun 'nowhere'
    if ($unknown.Exit -eq 0 -or $unknown.Output -notmatch 'No budget for runner') { throw 'The skip budget accepted a runner it has no entry for.' }
}
finally {
    # The root was made above from the temp directory and a GUID: assert that before a recursive delete.
    if ($skipTemp.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $skipTemp) -match '^noctty-skip-budget-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $skipTemp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Write-Host "Hidden harness and skip budget contracts: $($hiddenContracts.Count) static checks, $script:mutationControls mutation controls, $($skipCases.Count + 1) skip budget fixtures"
