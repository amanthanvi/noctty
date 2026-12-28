$accessibilityTokens = $null
$accessibilityErrors = $null
$accessibilityAst = [System.Management.Automation.Language.Parser]::ParseInput(
    $accessibilityHarnessText,
    [ref]$accessibilityTokens,
    [ref]$accessibilityErrors
)
$accessibilityHarnessAst = $accessibilityAst
$accessibilityUIntPtrConversions = @($accessibilityAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.ConvertExpressionAst] -and
        $node.Type.TypeName.FullName -eq 'UIntPtr'
}, $true))
if ($accessibilityErrors.Count -ne 0 -or $accessibilityUIntPtrConversions.Count -ne 0) {
    throw 'Accessibility harness must parse and construct nonzero WPARAM values through UIntPtr::new([uint64] ...).'
}
$textRangeEndpointReferences = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.MemberExpressionAst] -and
        $node.Static -and
        (Get-MemberExpressionName -Node $node) -in @('Start', 'End') -and
        $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
        $node.Expression.TypeName.FullName -eq
            'System.Windows.Automation.Text.TextPatternRangeEndpoint'
}, $true))
$wrongTextRangeEndpointReferences = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.MemberExpressionAst] -and
        $node.Static -and
        (Get-MemberExpressionName -Node $node) -in @('Start', 'End') -and
        $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
        $node.Expression.TypeName.Name -eq 'TextPatternRangeEndpoint' -and
        $node.Expression.TypeName.FullName -ne
            'System.Windows.Automation.Text.TextPatternRangeEndpoint'
}, $true))
if ($textRangeEndpointReferences.Count -lt 1 -or
    $wrongTextRangeEndpointReferences.Count -ne 0) {
    throw 'Accessibility caret assertions must use the installed UIAutomation Text.TextPatternRangeEndpoint type.'
}
$unicodeKeyDownAdds = [regex]::Matches(
    $accessibilityHarnessText,
    'inputs\.Add\(Key\(0, value, KEYEVENTF_UNICODE\)\);'
)
$accessibilityHarnessAst = $accessibilityAst
$unicodeKeyUpAdds = [regex]::Matches(
    $accessibilityHarnessText,
    'inputs\.Add\(Key\(0, value, KEYEVENTF_UNICODE \| KEYEVENTF_KEYUP\)\);'
)
if ($accessibilityHarnessText -match 'VkKeyScanW|SendAsciiText' -or
    $accessibilityHarnessText -notmatch 'private const uint KEYEVENTF_UNICODE = 0x0004;' -or
    $unicodeKeyDownAdds.Count -lt 1 -or
    $unicodeKeyUpAdds.Count -lt 1) {
    throw 'Accessibility text injection must use layout-independent KEYEVENTF_UNICODE key down/up pairs.'
}
# Exact helper/call ownership is the invariant: both targeted and full paths must
# exercise one shared High Contrast proof implementation.

$highContrastFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityHighContrastProof'
)
$highContrastCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityHighContrastProof'
)
if ($highContrastFunctions.Count -ne 1 -or $highContrastCalls.Count -ne 2) {
    throw 'Targeted and full accessibility evidence must share one High Contrast proof helper.'
}
# The internal restoration-budget local and diagnostic field are deliberately not
# pinned. The harness's bounded deadline and executed reset diagnostic enforce the
# observable convergence/fail-closed contract without freezing local names.

Assert-NoUnreachableStatements `
    -Ast $highContrastFunctions[0].Body `
    -Context 'Invoke-AccessibilityHighContrastProof'
$highContrastRecoveryTries = @($highContrastFunctions[0].Body.FindAll({
    param($node)
    if ($node -isnot [System.Management.Automation.Language.TryStatementAst] -or
        $null -eq $node.Finally) {
        return $false
    }
    $commands = @($node.Finally.FindAll({
        param($child)
        $child -is [System.Management.Automation.Language.CommandAst]
    }, $true) | ForEach-Object { $_.GetCommandName() })
    return $commands -contains 'Set-HighContrastState' -and
        $commands -contains 'Get-HighContrastState' -and
        $commands -contains 'Write-HighContrastRestoreDiagnostic' -and
        $commands -contains 'Wait-AccessibilityCondition'
}, $true))
if ($highContrastRecoveryTries.Count -ne 1) {
    throw 'High Contrast proof must have one fail-closed finally block that restores exact SPI state, verifies recovery boundedly, and writes diagnostics.'
}
$dwmHighContrastDiagnosticFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $highContrastFunctions[0].Body `
        -Name 'Get-DwmHighContrastResetDiagnostic'
)
if ($dwmHighContrastDiagnosticFunctions.Count -ne 1) {
    throw 'High Contrast proof must define one pure DWM reset diagnostic.'
}
Assert-NoUnreachableStatements `
    -Ast $dwmHighContrastDiagnosticFunctions[0].Body `
    -Context 'Get-DwmHighContrastResetDiagnostic'
. ([scriptblock]::Create($dwmHighContrastDiagnosticFunctions[0].Extent.Text))
$dwmNames = @(
    'immersive_dark_20',
    'immersive_dark_19',
    'caption_color',
    'text_color',
    'backdrop_type'
)
$dwmBeforeFixture = [ordered]@{}
$dwmDuringSuccessFixture = [ordered]@{}
$dwmDuringFailureFixture = [ordered]@{}
for ($dwmIndex = 0; $dwmIndex -lt $dwmNames.Count; $dwmIndex++) {
    $dwmName = $dwmNames[$dwmIndex]
    $dwmExpected = [uint32]($dwmIndex + 10)
    $dwmBeforeFixture[$dwmName] = [pscustomobject]@{
        attribute = $dwmIndex + 19
        supported = $true
        hresult = '0x00000000'
        value = [uint32]0
        expected_high_contrast = $dwmExpected
    }
    $dwmDuringSuccessFixture[$dwmName] = [pscustomobject]@{
        attribute = $dwmIndex + 19
        supported = $true
        hresult = '0x00000000'
        value = $dwmExpected
        expected_high_contrast = $dwmExpected
    }
    $dwmDuringFailureFixture[$dwmName] = [pscustomobject]@{
        attribute = $dwmIndex + 19
        supported = $true
        hresult = '0x00000000'
        value = if ($dwmName -eq 'caption_color') {
            [uint32]($dwmExpected + 1)
        } else {
            $dwmExpected
        }
        expected_high_contrast = $dwmExpected
    }
}
$dwmSuccessOutputs = @(
    Get-DwmHighContrastResetDiagnostic `
        -Before $dwmBeforeFixture `
        -During $dwmDuringSuccessFixture
)
$dwmFailureOutputs = @(
    Get-DwmHighContrastResetDiagnostic `
        -Before $dwmBeforeFixture `
        -During $dwmDuringFailureFixture
)
if ($dwmSuccessOutputs.Count -ne 1 -or
    $dwmSuccessOutputs[0].exact -ne $true -or
    @($dwmSuccessOutputs[0].failures).Count -ne 0 -or
    $dwmFailureOutputs.Count -ne 1 -or
    $dwmFailureOutputs[0].exact -ne $false -or
    @($dwmFailureOutputs[0].failures).Count -ne 1 -or
    [string]::IsNullOrWhiteSpace([string]$dwmFailureOutputs[0].failures[0])) {
    throw 'High Contrast DWM diagnostic must emit one exact success or one shaped failure without stray output.'
}
$openSettingsLoops = @($accessibilityHarnessAst.FindAll({
    param($node)
    if ($node -isnot [System.Management.Automation.Language.DoWhileStatementAst]) {
        return $false
    }
    $settingsClassReferences = @($node.Body.FindAll({
        param($child)
        $child -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $child.Value -eq 'noctty.win32.settings'
    }, $true))
    return $settingsClassReferences.Count -gt 0 -and
        (Get-NamedMemberExpressions `
            -Ast $node.Body `
            -Name 'TopLevelWindowsForProcess' `
            -InvocationOnly).Count -ge 2 -and
        (Get-NamedMemberExpressions `
            -Ast $node.Body `
            -Name 'VisibleTerminalChildren' `
            -InvocationOnly).Count -ge 1 -and
        (Get-NamedMemberExpressions `
            -Ast $node.Body `
            -Name 'SendChord' `
            -InvocationOnly).Count -ge 1
}, $true))
if ($openSettingsLoops.Count -ne 1) {
    throw 'Settings open recovery must have one owned bounded discovery/recovery loop.'
}
$openSettingsLoop = $openSettingsLoops[0]
$openSettingsFunction = $openSettingsLoop
while ($null -ne $openSettingsFunction -and
    $openSettingsFunction -isnot
        [System.Management.Automation.Language.FunctionDefinitionAst]) {
    $openSettingsFunction = $openSettingsFunction.Parent
}
if ($null -eq $openSettingsFunction) {
    throw 'Settings open recovery loop must be owned by a function.'
}
Assert-NoUnreachableStatements `
    -Ast $openSettingsFunction.Body `
    -Context 'Settings open recovery'
$openSettingsTopLevelQueries = @(
    Get-NamedMemberExpressions -Ast $openSettingsLoop.Body -Name 'TopLevelWindowsForProcess' -InvocationOnly
)
$openSettingsIsWindowCalls = @(
    Get-NamedMemberExpressions -Ast $openSettingsLoop.Body -Name 'IsWindow' -InvocationOnly
)
$openSettingsSendChordCalls = @(
    Get-NamedMemberExpressions -Ast $openSettingsLoop.Body -Name 'SendChord' -InvocationOnly
)
$openSettingsSetFocusCalls = @(
    Get-NamedMemberExpressions -Ast $openSettingsLoop.Body -Name 'SetFocus' -InvocationOnly
)
$openSettingsReturns = @($openSettingsLoop.Body.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.ReturnStatementAst]
}, $true))
$openSettingsRecoveryBranches = @($openSettingsLoop.Body.FindAll({
    param($node)
    if ($node -isnot [System.Management.Automation.Language.IfStatementAst]) {
        return $false
    }
    return (Get-NamedMemberExpressions -Ast $node -Name 'VisibleTerminalChildren' -InvocationOnly).Count -ge 1 -and
        (Get-NamedMemberExpressions -Ast $node -Name 'SendChord' -InvocationOnly).Count -ge 1
}, $true))
if ($openSettingsTopLevelQueries.Count -lt 2 -or
    $openSettingsIsWindowCalls.Count -lt 2 -or
    (Get-NamedMemberExpressions -Ast $openSettingsLoop.Body -Name 'FindAll' -InvocationOnly).Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $openSettingsLoop.Body -Name 'FocusedWindowFor' -InvocationOnly).Count -lt 2 -or
    $openSettingsSetFocusCalls.Count -lt 1 -or
    $openSettingsSendChordCalls.Count -lt 1 -or
    $openSettingsReturns.Count -lt 1 -or
    $openSettingsRecoveryBranches.Count -lt 1 -or
    (Get-NamedCommands -Ast $openSettingsLoop.Body -Name 'Start-Sleep').Count -lt 1) {
    throw 'Settings open recovery must use bounded discovery, stable HWND/UIA/section validation, terminal focus recovery, and a retry delay.'
}
# Statement order is not pinned: the real settings-open scenario only succeeds
# after stable discovery and terminal-focus recovery, so its returned evidence is
# the observable sequencing contract.

$forbiddenThemeApiPattern = '\b(?:DwmSetWindowAttribute|SetWindowTheme)\s*\('
$themeApiLeaks = @(
    Get-ChildItem -LiteralPath (Join-Path $repoRoot 'src\apprt') -Filter '*.zig' -File -Recurse |
        Where-Object { $_.FullName -ne $win32Theme } |
        ForEach-Object {
            if ((Get-Content -LiteralPath $_.FullName -Raw) -match $forbiddenThemeApiPattern) {
                $_.FullName
            }
        }
)
if ($themeApiLeaks.Count -ne 0) {
    throw "DWM and native-control theme APIs must remain private to win32_theme.zig: $($themeApiLeaks -join ', ')"
}
if ($win32RuntimeText -notmatch '\bwin32_theme\.WindowThemeAdapter\.applyHost\s*\(' -or
    $win32SettingsText -notmatch '\bwin32_theme\.WindowThemeAdapter\.applySettings\s*\(' -or
    $win32SettingsText -notmatch '\bwin32_theme\.WindowThemeAdapter\.applyNativeControl\s*\(') {
    throw 'Win32 host and Settings callers must use the shared WindowThemeAdapter interface.'
}
$queryOnlyMarkerCommands = @(
    Get-NamedCommands -Ast $accessibilityHarnessAst -Name 'Send-AccessibilityOutputMarker' |
        Where-Object {
            Test-CommandHasStringArgument -Command $_ -Value 'query-only TextPattern marker'
        }
)
if ($queryOnlyMarkerCommands.Count -ne 1) {
    throw 'Accessibility query-only contract must have one marker scenario.'
}
$queryOnlyOwner = Get-ContainingStatementBlock -Node $queryOnlyMarkerCommands[0]
$queryOnlyColdCalls = @(
    Get-NamedCommands -Ast $queryOnlyOwner -Name 'Invoke-AccessibilityColdFirstReadProof' |
        Where-Object {
            [object]::ReferenceEquals((Get-ContainingStatementBlock -Node $_), $queryOnlyOwner) -and
                (Test-CommandHasStringArgument -Command $_ -Value 'cold first-read TextPattern marker')
        }
)
$queryOnlyInactiveCalls = @(
    Get-NamedCommands -Ast $queryOnlyOwner -Name 'Invoke-AccessibilityInactiveTabFirstReadProof' |
        Where-Object {
            [object]::ReferenceEquals((Get-ContainingStatementBlock -Node $_), $queryOnlyOwner)
        }
)
$queryOnlyRemoveHandlers = @($queryOnlyOwner.FindAll({
    param($node)
    Test-TextChangedHandlerOperation -Node $node -Operation 'Remove'
}, $true))
$queryOnlyAddHandlers = @($queryOnlyOwner.FindAll({
    param($node)
    Test-TextChangedHandlerOperation -Node $node -Operation 'Add'
}, $true))
$queryOnlyDocumentRanges = @(
    Get-NamedMemberExpressions -Ast $queryOnlyOwner -Name 'DocumentRange'
)
$queryOnlyTextReads = @(
    Get-NamedMemberExpressions -Ast $queryOnlyOwner -Name 'GetText' -InvocationOnly
)
if ($null -ne $queryOnlyOwner) {
    Assert-NoUnreachableStatements -Ast $queryOnlyOwner -Context 'query-only TextChanged handler ownership'
}
if ($null -eq $queryOnlyOwner -or
    $queryOnlyColdCalls.Count -ne 1 -or
    $queryOnlyInactiveCalls.Count -ne 1 -or
    $queryOnlyRemoveHandlers.Count -lt 1 -or
    $queryOnlyAddHandlers.Count -lt 1 -or
    $queryOnlyDocumentRanges.Count -lt 2 -or
    $queryOnlyTextReads.Count -lt 2) {
    throw 'Accessibility query-only evidence must own cold/inactive first-read scenarios, detach and restore TextChanged capture, and compare retained/current TextPattern ranges.'
}
# The previous offset ladder protected no independent invariant: the executed
# query-only scenario already asserts zero TextChanged events, a stale retained
# range, a refreshed current range, and successful cold/inactive first reads.

$outputMarkerFunctions = @(
    Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name 'Send-AccessibilityOutputMarker'
)
if ($outputMarkerFunctions.Count -ne 1) {
    throw 'Accessibility evidence must define exactly one output-marker input helper.'
}
$outputMarkerFunction = $outputMarkerFunctions[0]
Assert-NoUnreachableStatements -Ast $outputMarkerFunction.Body -Context 'Send-AccessibilityOutputMarker'
$outputMarkerRequirements = @(
    @{ Kind = 'Command'; Name = 'New-AccessibilityTempCmdLauncher'; Minimum = 1 },
    @{ Kind = 'Command'; Name = 'Assert-AccessibilityInputOwner'; Minimum = 1 },
    @{ Kind = 'Member'; Name = 'SendUnicodeText'; Minimum = 1 },
    @{ Kind = 'Command'; Name = 'Wait-AccessibilityTerminalCommandEcho'; Minimum = 1 },
    @{ Kind = 'Member'; Name = 'GetText'; Minimum = 1 },
    @{ Kind = 'Command'; Name = 'Send-AccessibilityChord'; Minimum = 1 },
    @{ Kind = 'Command'; Name = 'Wait-AccessibilityCondition'; Minimum = 1 },
    @{ Kind = 'Member'; Name = 'Delete'; Minimum = 1 }
)
foreach ($requirement in $outputMarkerRequirements) {
    $operationMatches = if ($requirement.Kind -eq 'Command') {
        @(Get-NamedCommands -Ast $outputMarkerFunction.Body -Name $requirement.Name)
    } else {
        @(Get-NamedMemberExpressions -Ast $outputMarkerFunction.Body -Name $requirement.Name -InvocationOnly)
    }
    if ($operationMatches.Count -lt $requirement.Minimum) {
        throw "Accessibility output-marker helper must retain observable operation '$($requirement.Name)'."
    }
}
$outputMarkerOwnerAssertions = @(
    Get-NamedCommands `
        -Ast $outputMarkerFunction.Body `
        -Name 'Assert-AccessibilityInputOwner'
)
if ($outputMarkerOwnerAssertions.Count -ne 2) {
    throw 'Accessibility output-marker input ownership must be checked exactly twice around command entry and Enter dispatch.'
}

if (-not ('FlagshipAccessibilityNativeProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
public static class FlagshipAccessibilityNativeProbe {
    public static Action<string> Recorder;
    public static bool SendShouldSucceed = true;
    public static IntPtr ForegroundHwnd = IntPtr.Zero;
    public static IntPtr FocusedHwnd = IntPtr.Zero;
    public static int LastSendInputRequested = 17;
    public static int LastSendInputReturned = 17;
    public static int NotificationCount = 1;
    public static object[] NotificationHistorySnapshot = Array.Empty<object>();
    private static void Record(string value) { Recorder?.Invoke(value); }
    public static bool SendUnicodeText(string text) {
        Record("native-send:" + text);
        return SendShouldSucceed;
    }
    public static IntPtr GetForegroundWindow() {
        Record("native-foreground");
        return ForegroundHwnd;
    }
    public static IntPtr FocusedWindowFor(IntPtr hwnd) {
        Record("native-focus:" + hwnd.ToInt64());
        return FocusedHwnd;
    }
    public static void ResetNotificationCount() { Record("native-reset-capture"); }
    public static void StartNotificationCapture(IntPtr hwnd) { Record("native-start-capture:" + hwnd.ToInt64()); }
    public static void StopNotificationCapture() { Record("native-stop-capture"); }
    // The owning process of each stand-in window; 0 for any other window.
    public static System.Collections.Generic.Dictionary<long, uint> WindowOwners =
        new System.Collections.Generic.Dictionary<long, uint>();
    public static uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId) {
        uint owner;
        processId = WindowOwners.TryGetValue(hwnd.ToInt64(), out owner) ? owner : 0u;
        return processId == 0u ? 0u : 1u;
    }
}
'@
}
$outputMarkerProbeSource = $outputMarkerFunction.Extent.Text.Replace(
    '[NocttyAccessibilityNative]',
    '[FlagshipAccessibilityNativeProbe]'
)
. ([scriptblock]::Create($outputMarkerProbeSource))
$script:outputMarkerOperationLog = [Collections.Generic.List[string]]::new()
$script:outputMarkerOwnerCalls = [Collections.Generic.List[object]]::new()
$script:outputMarkerLauncherPaths = [Collections.Generic.List[string]]::new()
$script:outputMarkerVisible = $false
[FlagshipAccessibilityNativeProbe]::Recorder = [Action[string]] {
    param([string] $entry)
    $script:outputMarkerOperationLog.Add($entry)
}
function New-AccessibilityTempCmdLauncher {
    param([string[]] $Lines, [string] $Description)
    $path = Join-Path ([IO.Path]::GetTempPath()) (
        'noctty-output-marker-' + [Guid]::NewGuid().ToString('N') + '.cmd'
    )
    [IO.File]::WriteAllText($path, '@echo contract launcher')
    $script:outputMarkerLauncherPaths.Add($path)
    $script:outputMarkerOperationLog.Add("launcher:$Description")
    [pscustomobject]@{
        path = $path
        command = 'call contract-output-launcher.cmd'
        command_length = 33
    }
}
function Assert-AccessibilityInputOwner {
    param($Process, [string] $Description, [IntPtr] $ExpectedFocusedHwnd)
    $script:outputMarkerOperationLog.Add("owner:$Description")
    $script:outputMarkerOwnerCalls.Add([pscustomobject]@{
        Process = $Process
        Description = $Description
        ExpectedFocusedHwnd = $ExpectedFocusedHwnd
    })
}
function Wait-AccessibilityTerminalCommandEcho {
    param(
        $Process,
        $TextPattern,
        [string] $Command,
        [string] $Description,
        [IntPtr] $ExpectedFocusedHwnd,
        $SendInputRequested,
        $SendInputReturned
    )
    $script:outputMarkerOperationLog.Add("echo:$Description")
    [pscustomobject]@{ observed = $true; command = $Command }
}
function Send-AccessibilityChord {
    param([uint16[]] $Keys, [string] $Description, $Process, [IntPtr] $ExpectedFocusedHwnd)
    $script:outputMarkerOperationLog.Add("chord:${Description}:$($Keys -join ',')")
    $script:outputMarkerVisible = $true
}
function Wait-AccessibilityCondition {
    param([DateTime] $Deadline, [string] $Description, [scriptblock] $Condition)
    $script:outputMarkerOperationLog.Add("wait:$Description")
    if (-not (& $Condition)) {
        throw "Controlled accessibility condition failed: $Description"
    }
}
$outputMarkerRange = [pscustomobject]@{}
$outputMarkerRange | Add-Member -MemberType ScriptMethod -Name GetText -Value {
    param($MaximumLength)
    $script:outputMarkerOperationLog.Add("gettext:$MaximumLength")
    if ($script:outputMarkerVisible) {
        return "prompt VALIDMARKER_01"
    }
    return 'prompt'
}
$outputMarkerTextPattern = [pscustomobject]@{
    DocumentRange = $outputMarkerRange
}
$outputMarkerProcess = [System.Diagnostics.Process]::GetCurrentProcess()
$outputMarkerExpectedFocus = [IntPtr]77
[FlagshipAccessibilityNativeProbe]::ForegroundHwnd =
    $outputMarkerProcess.MainWindowHandle
[FlagshipAccessibilityNativeProbe]::FocusedHwnd = $outputMarkerExpectedFocus
try {
    $outputMarkerResult = Send-AccessibilityOutputMarker `
        -Process $outputMarkerProcess `
        -TextPattern $outputMarkerTextPattern `
        -Marker 'VALIDMARKER_01' `
        -Description 'contract marker' `
        -ExpectedFocusedHwnd $outputMarkerExpectedFocus
    $expectedOutputMarkerOperations = @(
        'launcher:contract marker',
        'owner:contract marker text',
        'native-send:call contract-output-launcher.cmd',
        'echo:contract marker',
        'gettext:-1',
        'native-foreground',
        "native-focus:$($outputMarkerProcess.MainWindowHandle.ToInt64())",
        'owner:contract marker pre-Enter',
        'native-foreground',
        "native-focus:$($outputMarkerProcess.MainWindowHandle.ToInt64())",
        'chord:contract marker Enter:13',
        'wait:contract marker launcher output',
        'gettext:-1'
    )
    if (($script:outputMarkerOperationLog -join '|') -cne
            ($expectedOutputMarkerOperations -join '|') -or
        $script:outputMarkerOwnerCalls.Count -ne 2 -or
        @($script:outputMarkerOwnerCalls | Where-Object {
            -not [object]::ReferenceEquals($_.Process, $outputMarkerProcess) -or
                $_.ExpectedFocusedHwnd -ne $outputMarkerExpectedFocus
        }).Count -ne 0 -or
        $outputMarkerResult.short_command -cne
            'call contract-output-launcher.cmd' -or
        -not $outputMarkerResult.marker_visible_before_launcher_cleanup -or
        [IO.File]::Exists($script:outputMarkerLauncherPaths[0])) {
        throw 'Valid output-marker behavior must preserve operation order, process/focus identity, command identity, final read, and cleanup.'
    }

    $script:outputMarkerOperationLog.Clear()
    $script:outputMarkerOwnerCalls.Clear()
    $script:outputMarkerVisible = $false
    [FlagshipAccessibilityNativeProbe]::SendShouldSucceed = $false
    $outputMarkerFailure = ''
    try {
        Send-AccessibilityOutputMarker `
            -Process $outputMarkerProcess `
            -TextPattern $outputMarkerTextPattern `
            -Marker 'VALIDMARKER_02' `
            -Description 'contract marker failure' `
            -ExpectedFocusedHwnd $outputMarkerExpectedFocus | Out-Null
    }
    catch { $outputMarkerFailure = $_.Exception.Message }
    $failureLauncherPath = $script:outputMarkerLauncherPaths[-1]
    if ($outputMarkerFailure -notlike
            'SendInput failed for contract marker failure:*' -or
        [IO.File]::Exists($failureLauncherPath) -or
        ($script:outputMarkerOperationLog -join '|') -cne
            'launcher:contract marker failure|owner:contract marker failure text|native-send:call contract-output-launcher.cmd') {
        throw 'Output-marker failure must propagate the send defect and delete its launcher in finally.'
    }
}
finally {
    [FlagshipAccessibilityNativeProbe]::SendShouldSucceed = $true
    [FlagshipAccessibilityNativeProbe]::Recorder = $null
    foreach ($name in @(
        'Send-AccessibilityOutputMarker',
        'New-AccessibilityTempCmdLauncher',
        'Assert-AccessibilityInputOwner',
        'Wait-AccessibilityTerminalCommandEcho',
        'Send-AccessibilityChord',
        'Wait-AccessibilityCondition'
    )) {
        Remove-Item -LiteralPath "Function:\$name" -ErrorAction SilentlyContinue
    }
    foreach ($path in @($script:outputMarkerLauncherPaths)) {
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    Remove-Variable -Scope Script -Name outputMarkerOperationLog, outputMarkerOwnerCalls, outputMarkerLauncherPaths, outputMarkerVisible -ErrorAction SilentlyContinue
}

$notificationDiagnosticFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'Get-AccessibilityOutputNotificationDiagnostic'
)
if ($notificationDiagnosticFunctions.Count -ne 1) {
    throw 'Accessibility output notification evidence must define one pure diagnostic.'
}
Assert-NoUnreachableStatements `
    -Ast $notificationDiagnosticFunctions[0].Body `
    -Context 'Get-AccessibilityOutputNotificationDiagnostic'
. ([scriptblock]::Create($notificationDiagnosticFunctions[0].Extent.Text))
$notificationRawSuccessFixture = @()
$notificationRawSuccessFixture += ,([object[]]@(
    'Other',
    'ignored',
    0,
    'OtherActivity'
))
$notificationRawSuccessFixture += ,([object[]]@(
    'ActionCompleted',
    'prefix-',
    2,
    'TerminalTextOutput'
))
$notificationRawSuccessFixture += ,([object[]]@(
    'ActionCompleted',
    'MARKER',
    2,
    'TerminalTextOutput'
))
$notificationSuccessOutputs = @(
    Get-AccessibilityOutputNotificationDiagnostic `
        -RawNotificationHistory $notificationRawSuccessFixture `
        -Marker 'MARKER' `
        -FocusMismatchPolls 2 `
        -FocusRecoveryCount 1 `
        -StolenForegroundHwnds @(41, 42) `
        -LastForegroundHwnd 43 `
        -LastFocusedHwnd 44 `
        -FocusMismatchElapsedMilliseconds @(120, 340) `
        -WaitStartedUtc ([DateTime]::new(2026, 11, 12, 1, 2, 3, [DateTimeKind]::Utc)) `
        -StolenForegroundProcessIds @(51, 52) `
        -FocusMismatchUtc @(
            [DateTime]::new(2026, 11, 12, 1, 2, 3, 120, [DateTimeKind]::Utc),
            [DateTime]::new(2026, 11, 12, 1, 2, 3, 340, [DateTimeKind]::Utc)
        )
)
$notificationRawFailureFixture = @()
$notificationRawFailureFixture += ,([object[]]@(
    'ActionCompleted',
    'different',
    2,
    'TerminalTextOutput'
))
$notificationRawFailureFixture += ,([object[]]@(
    'Other',
    'MARKER',
    0,
    'OtherActivity'
))
$notificationFailureOutputs = @(
    Get-AccessibilityOutputNotificationDiagnostic `
        -RawNotificationHistory $notificationRawFailureFixture `
        -Marker 'MARKER'
)
$notificationRequiredProperties = @(
    'raw_notification_history',
    'notification_history',
    'notification_text',
    'matched',
    'history',
    'text',
    'count',
    'focus_mismatch_polls',
    'focus_recovery_count',
    'stolen_foreground_hwnds',
    'last_foreground_hwnd',
    'last_focused_hwnd',
    'focus_mismatch_elapsed_ms',
    'wait_started_utc',
    'stolen_foreground_process_ids',
    'focus_mismatch_utc'
)
if ($notificationSuccessOutputs.Count -ne 1 -or
    @($notificationRequiredProperties | Where-Object {
        $notificationSuccessOutputs[0].PSObject.Properties.Name -notcontains $_
    }).Count -ne 0 -or
    @($notificationSuccessOutputs[0].raw_notification_history).Count -ne 3 -or
    @($notificationSuccessOutputs[0].notification_history).Count -ne 2 -or
    $notificationSuccessOutputs[0].notification_text -cne 'prefix-MARKER' -or
    $notificationSuccessOutputs[0].matched -ne $true -or
    @($notificationSuccessOutputs[0].history).Count -ne 2 -or
    $notificationSuccessOutputs[0].text -cne 'prefix-MARKER' -or
    $notificationSuccessOutputs[0].count -ne 2 -or
    $notificationSuccessOutputs[0].focus_mismatch_polls -ne 2 -or
    $notificationSuccessOutputs[0].focus_recovery_count -ne 1 -or
    @($notificationSuccessOutputs[0].stolen_foreground_hwnds).Count -ne 2 -or
    $notificationSuccessOutputs[0].last_foreground_hwnd -ne 43 -or
    $notificationSuccessOutputs[0].last_focused_hwnd -ne 44 -or
    (@($notificationSuccessOutputs[0].focus_mismatch_elapsed_ms) -join ',') -cne '120,340' -or
    $notificationSuccessOutputs[0].wait_started_utc -isnot [DateTime] -or
    $notificationSuccessOutputs[0].wait_started_utc -ne
        [DateTime]::new(2026, 11, 12, 1, 2, 3, [DateTimeKind]::Utc) -or
    (@($notificationSuccessOutputs[0].stolen_foreground_process_ids) -join ',') -cne '51,52' -or
    @($notificationSuccessOutputs[0].focus_mismatch_utc).Count -ne 2 -or
    @($notificationSuccessOutputs[0].focus_mismatch_utc)[1] -ne
        [DateTime]::new(2026, 11, 12, 1, 2, 3, 340, [DateTimeKind]::Utc) -or
    $notificationFailureOutputs.Count -ne 1 -or
    @($notificationFailureOutputs[0].focus_mismatch_elapsed_ms).Count -ne 0 -or
    $null -ne $notificationFailureOutputs[0].wait_started_utc -or
    @($notificationFailureOutputs[0].stolen_foreground_process_ids).Count -ne 0 -or
    @($notificationFailureOutputs[0].focus_mismatch_utc).Count -ne 0 -or
    @($notificationFailureOutputs[0].raw_notification_history).Count -ne 2 -or
    @($notificationFailureOutputs[0].notification_history).Count -ne 1 -or
    $notificationFailureOutputs[0].notification_text -cne 'different' -or
    $notificationFailureOutputs[0].matched -ne $false) {
    throw 'Accessibility output notification diagnostic must atomically shape raw, matching, text, focus, focus timing, success, and failure evidence without stray output.'
}
$ownedWarmNotificationFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'Wait-AccessibilityOwnedOutputNotification'
)
$ownedWarmNotificationCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Wait-AccessibilityOwnedOutputNotification'
)
$coldFirstReadFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityColdFirstReadProof'
)
$coldFirstReadCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityColdFirstReadProof'
)
# The proof (retry policy) runs the attempt (one marker, one final read).
$coldAttemptFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityColdFirstReadAttempt'
)
$coldAttemptCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityColdFirstReadAttempt'
)
$coldAttemptCallsInProof = if ($coldFirstReadFunctions.Count -eq 1) {
    @(Get-NamedCommands `
        -Ast $coldFirstReadFunctions[0].Body `
        -Name 'Invoke-AccessibilityColdFirstReadAttempt')
} else {
    @()
}
$coldOwnedNotificationCalls = if ($coldAttemptFunctions.Count -eq 1) {
    @($coldAttemptFunctions[0].Body.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Wait-AccessibilityOwnedOutputNotification'
    }, $true))
} else {
    @()
}
$coldProofDirectOperations = if ($coldFirstReadFunctions.Count -eq 1) {
    @(Get-NamedCommands -Ast $coldFirstReadFunctions[0].Body -Name 'Wait-AccessibilityOwnedOutputNotification') +
    @(Get-NamedMemberExpressions -Ast $coldFirstReadFunctions[0].Body -Name 'GetText' -InvocationOnly) +
    @(Get-NamedMemberExpressions -Ast $coldFirstReadFunctions[0].Body -Name 'WriteAllText' -InvocationOnly)
} else {
    @()
}
$coldCleanupTries = if ($coldAttemptFunctions.Count -eq 1) {
    @($coldAttemptFunctions[0].Body.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.TryStatementAst] -and
            $null -ne $node.Finally
    }, $true))
} else {
    @()
}
if ($ownedWarmNotificationFunctions.Count -ne 1 -or
    $ownedWarmNotificationCalls.Count -ne 3 -or
    $coldFirstReadFunctions.Count -ne 1 -or
    $coldFirstReadCalls.Count -ne 2 -or
    $coldAttemptFunctions.Count -ne 1 -or
    $coldAttemptCalls.Count -ne 2 -or
    $coldAttemptCallsInProof.Count -ne 2 -or
    $coldProofDirectOperations.Count -ne 0 -or
    $coldOwnedNotificationCalls.Count -ne 1 -or
    $coldCleanupTries.Count -lt 1) {
    throw 'Warm and cold accessibility evidence must share one owner-aware notification wait, one cold proof that runs at most two cold attempts, and fail-closed cleanup.'
}
. ([scriptblock]::Create($ownedWarmNotificationFunctions[0].Extent.Text))
function Wait-AccessibilityCondition {
    param(
        $Deadline,
        [string] $Description,
        [scriptblock] $Condition
    )
}
try {
    $notificationWaitFixtureProcess =
        [System.Diagnostics.Process]::GetCurrentProcess()
    $notificationWaitWithoutDiagnostic = @(
        Wait-AccessibilityOwnedOutputNotification `
            -Process $notificationWaitFixtureProcess `
            -ExpectedFocusedHwnd ([IntPtr]::Zero) `
            -Marker 'MARKER' `
            -Description 'optional diagnostic omitted fixture'
    )
    $notificationWaitDiagnosticValue = $null
    $notificationWaitWithDiagnostic = @(
        Wait-AccessibilityOwnedOutputNotification `
            -Process $notificationWaitFixtureProcess `
            -ExpectedFocusedHwnd ([IntPtr]::Zero) `
            -Marker 'MARKER' `
            -Description 'optional diagnostic reference fixture' `
            -Diagnostic ([ref] $notificationWaitDiagnosticValue)
    )
    $notificationWaitRejectedScalar = $false
    try {
        $null = Wait-AccessibilityOwnedOutputNotification `
            -Process $notificationWaitFixtureProcess `
            -ExpectedFocusedHwnd ([IntPtr]::Zero) `
            -Marker 'MARKER' `
            -Description 'invalid diagnostic scalar fixture' `
            -Diagnostic 'not-a-reference'
    }
    catch {
        if ($_.Exception.Message -cne
            'Diagnostic must be a [ref] value when supplied.') {
            throw
        }
        $notificationWaitRejectedScalar = $true
    }
    if ($notificationWaitWithoutDiagnostic.Count -ne 1 -or
        $notificationWaitWithoutDiagnostic[0].matched -ne $false -or
        $notificationWaitWithDiagnostic.Count -ne 1 -or
        $notificationWaitWithDiagnostic[0].matched -ne $false -or
        $null -eq $notificationWaitDiagnosticValue -or
        $notificationWaitDiagnosticValue.matched -ne $false -or
        -not $notificationWaitRejectedScalar) {
        throw 'Owner-aware notification wait must support omitted and [ref] diagnostics while rejecting scalar diagnostics.'
    }
}
finally {
    Remove-Item `
        -LiteralPath Function:\Wait-AccessibilityOwnedOutputNotification `
        -ErrorAction SilentlyContinue
    Remove-Item `
        -LiteralPath Function:\Wait-AccessibilityCondition `
        -ErrorAction SilentlyContinue
}

# Run the real wait's poll. The cold retry gate reads the mismatch count, the
# stolen windows' owners and the steal times this poll produces, so they are
# checked from a run, not from the text. A stand-in Wait-AccessibilityCondition
# calls the condition once per schedule entry, 40 ms apart: 'own' (this
# process's window in the foreground with the expected focus), 'outside' (window
# 4242 of another process), 'noctty' (window 4343 of this same process) or
# 'focus' (own foreground, another focused window). It records when it called
# each poll, the stand-in recovery records when it started and then takes 30 ms,
# and the stand-in times out unless the condition matched.
$ownedPollProbeSource = $ownedWarmNotificationFunctions[0].Extent.Text.Replace(
    '[NocttyAccessibilityNative]',
    '[FlagshipAccessibilityNativeProbe]'
)
. ([scriptblock]::Create($ownedPollProbeSource))
$ownedPollProcess = [System.Diagnostics.Process]::GetCurrentProcess()
$ownedPollFocus = [IntPtr] 88
$ownedPollMarkerHistory = [object[]] @(
    ,([object[]] @('ActionCompleted', 'MARKER', 2, 'TerminalTextOutput'))
)
$ownedPollOtherFocus = [IntPtr] 99
# Terminal output that is not the marker: it must not end the wait.
$ownedPollOtherHistory = [object[]] @(
    ,([object[]] @('ActionCompleted', 'other output', 2, 'TerminalTextOutput'))
)
$script:ownedPollSchedule = @()
$script:ownedPollMatchFrom = -1
$script:ownedPollOtherFrom = -1
$script:ownedPollBadRecoveries = 0
$script:ownedPollCalledUtc = [System.Collections.Generic.List[DateTime]]::new()
$script:ownedPollRecoveryUtc = [System.Collections.Generic.List[DateTime]]::new()
function Wait-AccessibilityCondition {
    param($Deadline, [string] $Description, [scriptblock] $Condition)
    for ($poll = 0; $poll -lt $script:ownedPollSchedule.Count; $poll++) {
        Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 40
        switch ($script:ownedPollSchedule[$poll]) {
            'own' {
                [FlagshipAccessibilityNativeProbe]::ForegroundHwnd = $ownedPollProcess.MainWindowHandle
                [FlagshipAccessibilityNativeProbe]::FocusedHwnd = $ownedPollFocus
            }
            'outside' {
                [FlagshipAccessibilityNativeProbe]::ForegroundHwnd = [IntPtr] 4242
                [FlagshipAccessibilityNativeProbe]::FocusedHwnd = $ownedPollFocus
            }
            'noctty' {
                [FlagshipAccessibilityNativeProbe]::ForegroundHwnd = [IntPtr] 4343
                [FlagshipAccessibilityNativeProbe]::FocusedHwnd = $ownedPollFocus
            }
            'focus' {
                [FlagshipAccessibilityNativeProbe]::ForegroundHwnd = $ownedPollProcess.MainWindowHandle
                [FlagshipAccessibilityNativeProbe]::FocusedHwnd = $ownedPollOtherFocus
            }
            default { throw "Unknown poll schedule entry: $_" }
        }
        if ($script:ownedPollMatchFrom -ge 0 -and $poll -ge $script:ownedPollMatchFrom) {
            [FlagshipAccessibilityNativeProbe]::NotificationHistorySnapshot = $ownedPollMarkerHistory
        } elseif ($script:ownedPollOtherFrom -ge 0 -and $poll -ge $script:ownedPollOtherFrom) {
            [FlagshipAccessibilityNativeProbe]::NotificationHistorySnapshot = $ownedPollOtherHistory
        } else {
            [FlagshipAccessibilityNativeProbe]::NotificationHistorySnapshot = [object[]] @()
        }
        $script:ownedPollCalledUtc.Add([DateTime]::UtcNow)
        if (& $Condition) { return }
    }
    throw "Timed out waiting for $Description."
}
function Assert-AccessibilityInputOwner {
    param($Process, [string] $Description, [IntPtr] $ExpectedFocusedHwnd)
    $script:ownedPollRecoveryUtc.Add([DateTime]::UtcNow)
    if (-not [object]::ReferenceEquals($Process, $ownedPollProcess) -or
        $ExpectedFocusedHwnd -ne $ownedPollFocus) {
        $script:ownedPollBadRecoveries++
    }
    Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 30
}
# Whether every steal time lies between the stand-in's call into the poll that
# saw it and that poll's recovery, and the elapsed times count from the start.
function Test-OwnedPollTimes($Diagnostic, [int[]] $MismatchPolls) {
    $stealUtc = @($Diagnostic.focus_mismatch_utc)
    $elapsed = @($Diagnostic.focus_mismatch_elapsed_ms)
    if ($stealUtc.Count -ne $MismatchPolls.Count -or
        $elapsed.Count -ne $MismatchPolls.Count -or
        $script:ownedPollRecoveryUtc.Count -ne $MismatchPolls.Count) {
        return $false
    }
    for ($steal = 0; $steal -lt $MismatchPolls.Count; $steal++) {
        $seen = [DateTime] $stealUtc[$steal]
        if ($seen -lt $script:ownedPollCalledUtc[$MismatchPolls[$steal]] -or
            $seen -gt $script:ownedPollRecoveryUtc[$steal] -or
            $elapsed[$steal] -ne [long]($seen - [DateTime] $Diagnostic.wait_started_utc).TotalMilliseconds) {
            return $false
        }
    }
    return $true
}
try {
    [FlagshipAccessibilityNativeProbe]::WindowOwners.Clear()
    [FlagshipAccessibilityNativeProbe]::WindowOwners[4242] = [uint32] 999001
    [FlagshipAccessibilityNativeProbe]::WindowOwners[4343] = [uint32] $ownedPollProcess.Id

    # Steals by another program (twice by the same window), a focus move
    # inside the window, and one of this process's own windows, then a timeout:
    # every mismatching poll counts, each stolen window once, with its owner.
    $script:ownedPollSchedule = @('own', 'outside', 'own', 'outside', 'focus', 'noctty', 'own')
    $script:ownedPollMatchFrom = -1
    $script:ownedPollOtherFrom = -1
    $script:ownedPollBadRecoveries = 0
    $script:ownedPollCalledUtc.Clear()
    $script:ownedPollRecoveryUtc.Clear()
    $ownedPollDiagnostic = $null
    $ownedPollError = ''
    $ownedPollBefore = [DateTime]::UtcNow
    try {
        $null = Wait-AccessibilityOwnedOutputNotification `
            -Process $ownedPollProcess `
            -ExpectedFocusedHwnd $ownedPollFocus `
            -Marker 'MARKER' `
            -Description 'contract poll steals' `
            -Diagnostic ([ref] $ownedPollDiagnostic)
    }
    catch { $ownedPollError = $_.Exception.Message }
    $ownedPollAfter = [DateTime]::UtcNow
    if ($ownedPollError -notlike 'Timed out waiting for contract poll steals. Diagnostic=*' -or
        $null -eq $ownedPollDiagnostic -or
        $ownedPollDiagnostic.matched -ne $false -or
        $ownedPollDiagnostic.focus_mismatch_polls -ne 4 -or
        $ownedPollDiagnostic.focus_recovery_count -ne 4 -or
        (@($ownedPollDiagnostic.stolen_foreground_hwnds) -join ',') -cne '4242,4343' -or
        (@($ownedPollDiagnostic.stolen_foreground_process_ids) -join ',') -cne "999001,$($ownedPollProcess.Id)" -or
        -not (Test-OwnedPollTimes $ownedPollDiagnostic @(1, 3, 4, 5)) -or
        $script:ownedPollBadRecoveries -ne 0 -or
        $ownedPollDiagnostic.wait_started_utc -isnot [DateTime] -or
        $ownedPollDiagnostic.wait_started_utc -lt $ownedPollBefore -or
        $ownedPollDiagnostic.wait_started_utc -gt $ownedPollAfter) {
        throw 'The owner-aware wait must count every mismatching poll, keep each stolen window once with its owning process, read each steal''s time in the poll that saw it, recover with its own process and focus, and report all of it when it times out.'
    }

    # Terminal output that is not the marker does not end the wait.
    $script:ownedPollSchedule = @('own', 'own', 'own')
    $script:ownedPollMatchFrom = -1
    $script:ownedPollOtherFrom = 0
    $script:ownedPollCalledUtc.Clear()
    $script:ownedPollRecoveryUtc.Clear()
    $ownedPollDiagnostic = $null
    $ownedPollError = ''
    try {
        $null = Wait-AccessibilityOwnedOutputNotification `
            -Process $ownedPollProcess `
            -ExpectedFocusedHwnd $ownedPollFocus `
            -Marker 'MARKER' `
            -Description 'contract poll other output' `
            -Diagnostic ([ref] $ownedPollDiagnostic)
    }
    catch { $ownedPollError = $_.Exception.Message }
    if ($ownedPollError -notlike 'Timed out waiting for contract poll other output. Diagnostic=*' -or
        $null -eq $ownedPollDiagnostic -or
        $ownedPollDiagnostic.matched -ne $false -or
        $ownedPollDiagnostic.count -ne 1 -or
        $ownedPollDiagnostic.text -cne 'other output' -or
        $ownedPollDiagnostic.focus_mismatch_polls -ne 0) {
        throw 'The owner-aware wait must keep waiting through terminal output that is not its marker.'
    }

    # A steal, then the notification: the wait returns its evidence with the steal.
    $script:ownedPollSchedule = @('outside', 'own')
    $script:ownedPollMatchFrom = 1
    $script:ownedPollOtherFrom = -1
    $script:ownedPollBadRecoveries = 0
    $script:ownedPollCalledUtc.Clear()
    $script:ownedPollRecoveryUtc.Clear()
    $ownedPollDiagnostic = $null
    $ownedPollResult = @(
        Wait-AccessibilityOwnedOutputNotification `
            -Process $ownedPollProcess `
            -ExpectedFocusedHwnd $ownedPollFocus `
            -Marker 'MARKER' `
            -Description 'contract poll match' `
            -Diagnostic ([ref] $ownedPollDiagnostic)
    )
    if ($ownedPollResult.Count -ne 1 -or
        $ownedPollResult[0].matched -ne $true -or
        $ownedPollResult[0].count -ne 1 -or
        $ownedPollResult[0].focus_mismatch_polls -ne 1 -or
        (@($ownedPollResult[0].stolen_foreground_hwnds) -join ',') -cne '4242' -or
        (@($ownedPollResult[0].stolen_foreground_process_ids) -join ',') -cne '999001' -or
        -not (Test-OwnedPollTimes $ownedPollResult[0] @(0)) -or
        $script:ownedPollBadRecoveries -ne 0 -or
        $null -eq $ownedPollDiagnostic -or
        $ownedPollDiagnostic.matched -ne $true) {
        throw 'The owner-aware wait must return its matched evidence with the steal it polled before the notification.'
    }
}
finally {
    [FlagshipAccessibilityNativeProbe]::ForegroundHwnd = [IntPtr]::Zero
    [FlagshipAccessibilityNativeProbe]::FocusedHwnd = [IntPtr]::Zero
    [FlagshipAccessibilityNativeProbe]::NotificationHistorySnapshot = [object[]] @()
    [FlagshipAccessibilityNativeProbe]::WindowOwners.Clear()
    foreach ($name in @(
        'Wait-AccessibilityOwnedOutputNotification',
        'Wait-AccessibilityCondition',
        'Assert-AccessibilityInputOwner',
        'Test-OwnedPollTimes'
    )) {
        Remove-Item -LiteralPath "Function:\$name" -ErrorAction SilentlyContinue
    }
    Remove-Variable -Scope Script -Name ownedPollSchedule, ownedPollMatchFrom, ownedPollOtherFrom, ownedPollBadRecoveries, ownedPollCalledUtc, ownedPollRecoveryUtc -ErrorAction SilentlyContinue
}
Assert-NoUnreachableStatements `
    -Ast $ownedWarmNotificationFunctions[0].Body `
    -Context 'Wait-AccessibilityOwnedOutputNotification'
Assert-NoUnreachableStatements `
    -Ast $coldFirstReadFunctions[0].Body `
    -Context 'Invoke-AccessibilityColdFirstReadProof'
Assert-NoUnreachableStatements `
    -Ast $coldAttemptFunctions[0].Body `
    -Context 'Invoke-AccessibilityColdFirstReadAttempt'
$coldRequirements = @(
    @{ Kind = 'Command'; Name = 'Wait-AccessibilityCondition' },
    @{ Kind = 'Command'; Name = 'Start-Sleep' },
    @{ Kind = 'Member'; Name = 'StartNotificationCapture' },
    @{ Kind = 'Member'; Name = 'StopNotificationCapture' },
    @{ Kind = 'Member'; Name = 'WriteAllText' },
    @{ Kind = 'Command'; Name = 'Wait-AccessibilityOwnedOutputNotification' },
    @{ Kind = 'Member'; Name = 'GetText' },
    @{ Kind = 'Member'; Name = 'Delete' }
)
foreach ($requirement in $coldRequirements) {
    $operationMatches = if ($requirement.Kind -eq 'Command') {
        @(Get-NamedCommands -Ast $coldAttemptFunctions[0].Body -Name $requirement.Name)
    } else {
        @(Get-NamedMemberExpressions -Ast $coldAttemptFunctions[0].Body -Name $requirement.Name -InvocationOnly)
    }
    if ($operationMatches.Count -lt 1) {
        throw "Cold first-read attempt must retain observable operation '$($requirement.Name)'."
    }
}
$coldFinalReads = @(
    Get-NamedMemberExpressions `
        -Ast $coldAttemptFunctions[0].Body `
        -Name 'GetText' `
        -InvocationOnly
)
if ($coldFinalReads.Count -ne 1 -or
    (Get-ExpressionRootVariableName -Node $coldFinalReads[0].Expression) -ne
        'TextPattern') {
    throw 'Cold output proof must perform exactly one final TextPattern GetText call.'
}
# The attempt's clock is the trigger file's own timestamp, read right after the
# trigger is written (the helper's ack is stamped by the same clock).
$coldTriggerClockAssignments = @($coldAttemptFunctions[0].Body.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -ceq '$triggerWrittenUtc'
}, $true))
$coldTriggerClockFollowsWrite = $false
if ($coldTriggerClockAssignments.Count -eq 1 -and
    $coldTriggerClockAssignments[0].Right.Extent.Text -ceq
        '[System.IO.File]::GetLastWriteTimeUtc($triggerPath)') {
    # The trigger is written under another name and renamed into place, so the
    # helper never sees it before its write has finished.
    $coldTriggerSiblings = @($coldTriggerClockAssignments[0].Parent.Statements)
    for ($coldSiblingIndex = 2; $coldSiblingIndex -lt $coldTriggerSiblings.Count; $coldSiblingIndex++) {
        if ([object]::ReferenceEquals($coldTriggerSiblings[$coldSiblingIndex], $coldTriggerClockAssignments[0]) -and
            $coldTriggerSiblings[$coldSiblingIndex - 1].Extent.Text -ceq
                '[System.IO.File]::Move($triggerTempPath, $triggerPath)' -and
            $coldTriggerSiblings[$coldSiblingIndex - 2].Extent.Text -ceq
                "[System.IO.File]::WriteAllText(`$triggerTempPath, 'trigger')") {
            $coldTriggerClockFollowsWrite = $true
        }
    }
}
if (-not $coldTriggerClockFollowsWrite) {
    throw 'Cold first-read attempt must write the trigger under another name, rename it into place, then read its clock from the trigger file''s timestamp.'
}
# The generated helper writes ready, waits for the trigger, prints and flushes
# its marker, then writes its ack: the retry reads an ack as "the marker was written".
$coldHelperLines = @(
    "`"[System.IO.File]::WriteAllText('`$readyLiteral', 'ready')`"",
    "`"while (-not [System.IO.File]::Exists('`$triggerLiteral')) {`"",
    "`"[Console]::Out.WriteLine('`$markerLiteral')`"",
    "'[Console]::Out.Flush()'",
    "`"[System.IO.File]::WriteAllText('`$ackLiteral', 'ack')`""
)
$coldAttemptText = $coldAttemptFunctions[0].Extent.Text
$coldHelperOffsets = @($coldHelperLines | ForEach-Object {
    if (([regex]::Matches($coldAttemptText, [regex]::Escape($_))).Count -eq 1) {
        $coldAttemptText.IndexOf($_)
    } else {
        -1
    }
})
$coldHelperInOrder = @($coldHelperOffsets | Where-Object { $_ -lt 0 }).Count -eq 0
for ($coldHelperIndex = 1; $coldHelperIndex -lt $coldHelperOffsets.Count; $coldHelperIndex++) {
    if ($coldHelperOffsets[$coldHelperIndex] -le $coldHelperOffsets[$coldHelperIndex - 1]) {
        $coldHelperInOrder = $false
    }
}
if (-not $coldHelperInOrder) {
    throw 'Cold-output helper must write ready, wait for the trigger, print and flush its marker, then write its ack, each once and in that order.'
}

$coldProbeSource = $coldAttemptFunctions[0].Extent.Text.Replace(
    '[NocttyAccessibilityNative]',
    '[FlagshipAccessibilityNativeProbe]'
)
. ([scriptblock]::Create($coldProbeSource))
$coldProofProbeSource = $coldFirstReadFunctions[0].Extent.Text.Replace(
    '[NocttyAccessibilityNative]',
    '[FlagshipAccessibilityNativeProbe]'
)
. ([scriptblock]::Create($coldProofProbeSource))
$coldProbeRoot = Join-Path ([IO.Path]::GetTempPath()) (
    'noctty-cold-proof-' + [Guid]::NewGuid().ToString('N')
)
[IO.Directory]::CreateDirectory($coldProbeRoot) | Out-Null
$script:coldProbeLog = [Collections.Generic.List[string]]::new()
$script:coldProbeOwnerCalls = [Collections.Generic.List[object]]::new()
$script:coldProbeMarker = 'COLDMARKER_001'
# What the stand-in notification wait does on each call, in order (then
# 'pass'): 'pass'; 'steal-pass' (passes, with one recorded focus steal);
# 'quiet' (no notification, no focus change, helper ack); 'steal' (no
# notification, a window of another process took the foreground, helper ack);
# 'steal-no-ack' (the same, but the helper never acknowledged its marker);
# 'steal-own' (the same, but the window is this process's own); 'focus-only'
# (a mismatch with no stolen window); 'steal-omitted' (a steal, helper ack, and
# the transport's omission notice among the notifications instead of the marker).
$script:coldProbeOutcomes = [Collections.Generic.Queue[string]]::new()
# The text the final TextPattern read returns after 'prompt '.
$script:coldProbeText = 'COLDMARKER_001'
# When set, the stand-ins run the launcher file the attempt's lines produce
# (written by the stand-in launcher writer above, not by the real one) and the
# generated helper, hidden with output redirected, instead of writing its ready
# and ack files. The ready-file wait starts the launcher before the trigger
# exists and checks that the helper writes no ack and keeps running, and the
# notification wait collects what it printed.
$script:coldProbeRunHelper = $false
$script:coldProbeLauncherPath = $null
$script:coldProbeHelper = $null
$script:coldProbeHelperRun = $null
function Stop-ColdProofContractHelper($Helper) {
    if (-not $Helper.process.HasExited) {
        try { $Helper.process.Kill($true) } catch { $Helper.process.Kill() }
    }
}
function Start-ColdProofContractHelper([string] $LauncherPath) {
    # The launcher file the attempt wrote, run as the terminal's cmd would,
    # with echo off so only the helper's own output is read.
    $start = [System.Diagnostics.ProcessStartInfo]::new('cmd.exe')
    $start.Arguments = '/d /q /c "' + $LauncherPath + '"'
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $helperProcess = [System.Diagnostics.Process]::Start($start)
    [pscustomobject]@{
        process = $helperProcess
        stdout = $helperProcess.StandardOutput.ReadToEndAsync()
        stderr = $helperProcess.StandardError.ReadToEndAsync()
        early = $null
    }
}
function Complete-ColdProofContractHelper($Helper) {
    try {
        if (-not $Helper.process.WaitForExit(30000)) {
            Stop-ColdProofContractHelper $Helper
            throw 'The generated cold-output helper did not exit within 30 s.'
        }
        [pscustomobject]@{
            exit_code = $Helper.process.ExitCode
            stdout_lines = @($Helper.stdout.Result -split "`r?`n" | Where-Object { $_ -ne '' })
            stderr = $Helper.stderr.Result
            early = $Helper.early
        }
    }
    finally {
        $Helper.process.Dispose()
    }
}
[FlagshipAccessibilityNativeProbe]::Recorder = [Action[string]] {
    param([string] $entry)
    $script:coldProbeLog.Add($entry)
}
function New-AccessibilityTempCmdLauncher {
    param([string[]] $Lines, [string] $Description)
    $launcherPath = Join-Path $coldProbeRoot (
        'launcher-' + [Guid]::NewGuid().ToString('N') + '.cmd'
    )
    [IO.File]::WriteAllText($launcherPath, ($Lines -join "`r`n"))
    $script:coldProbeLog.Add("launcher:$Description")
    $script:coldProbeLauncherPath = $launcherPath
    [pscustomobject]@{
        path = $launcherPath
        command = 'call contract-cold-launcher.cmd'
        command_length = 31
    }
}
function Assert-AccessibilityInputOwner {
    param($Process, [string] $Description, [IntPtr] $ExpectedFocusedHwnd)
    $script:coldProbeLog.Add("owner:$Description")
    $script:coldProbeOwnerCalls.Add([pscustomobject]@{
        Process = $Process
        Description = $Description
        ExpectedFocusedHwnd = $ExpectedFocusedHwnd
    })
}
function Wait-AccessibilityTerminalCommandEcho {
    param(
        $Process,
        $TextPattern,
        [string] $Command,
        [string] $Description,
        [IntPtr] $ExpectedFocusedHwnd,
        $SendInputRequested,
        $SendInputReturned
    )
    $script:coldProbeLog.Add("echo:$Description")
    [pscustomobject]@{ observed = $true; command = $Command }
}
function Send-AccessibilityChord {
    param([uint16[]] $Keys, [string] $Description, $Process, [IntPtr] $ExpectedFocusedHwnd)
    $script:coldProbeLog.Add("chord:${Description}:$($Keys -join ',')")
}
function Wait-AccessibilityCondition {
    param([DateTime] $Deadline, [string] $Description, [scriptblock] $Condition)
    $script:coldProbeLog.Add("condition:$Description")
    $helperPath = @(Get-ChildItem -LiteralPath $coldProbeRoot -Filter 'cold-output-*.ps1')[0].FullName
    $readyPath = [IO.Path]::ChangeExtension($helperPath, '.ready')
    if ($script:coldProbeRunHelper) {
        # No trigger exists yet: the helper must write its ready file, then
        # neither print nor ack until the attempt writes the trigger.
        $script:coldProbeHelper = Start-ColdProofContractHelper $script:coldProbeLauncherPath
        $readyDeadline = [DateTime]::UtcNow.AddSeconds(20)
        while (-not [IO.File]::Exists($readyPath)) {
            if ([DateTime]::UtcNow -gt $readyDeadline -or $script:coldProbeHelper.process.HasExited) {
                Stop-ColdProofContractHelper $script:coldProbeHelper
                throw 'The generated cold-output helper never wrote its ready file.'
            }
            Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 25
        }
        Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 300
        $script:coldProbeHelper.early =
            [IO.File]::Exists([IO.Path]::ChangeExtension($helperPath, '.ack')) -or
            $script:coldProbeHelper.process.HasExited
    } else {
        [IO.File]::WriteAllText($readyPath, 'ready')
    }
    if (-not (& $Condition)) {
        throw "Cold proof condition did not observe its controlled ready file: $Description"
    }
}
function Start-Sleep {
    param([int] $Milliseconds)
    $script:coldProbeLog.Add("sleep:$Milliseconds")
}
function Wait-AccessibilityOwnedOutputNotification {
    param(
        $Process,
        [IntPtr] $ExpectedFocusedHwnd,
        [string] $Marker,
        [string] $Description,
        [System.Management.Automation.PSReference] $Diagnostic
    )
    $script:coldProbeLog.Add("notification:${Description}:$Marker")
    if (-not [object]::ReferenceEquals($Process, $coldProbeProcess) -or
        $ExpectedFocusedHwnd -ne $coldProbeExpectedFocus) {
        throw "Cold proof notification wait got the wrong process or expected focus: $Description"
    }
    $outcome = if ($script:coldProbeOutcomes.Count -gt 0) {
        $script:coldProbeOutcomes.Dequeue()
    } else {
        'pass'
    }
    $helperPaths = @(Get-ChildItem -LiteralPath $coldProbeRoot -Filter 'cold-output-*.ps1')
    if ($helperPaths.Count -ne 1) {
        throw "Cold proof attempt left $($helperPaths.Count) helpers behind for: $Description"
    }
    $triggerStamp = [IO.File]::GetLastWriteTimeUtc(
        [IO.Path]::ChangeExtension($helperPaths[0].FullName, '.trigger')
    )
    if ($script:coldProbeRunHelper) {
        # The trigger now exists, so the helper writes its marker and ack and exits.
        $script:coldProbeHelperRun = Complete-ColdProofContractHelper $script:coldProbeHelper
    } elseif ($outcome -ne 'steal-no-ack') {
        $ackPath = [IO.Path]::ChangeExtension($helperPaths[0].FullName, '.ack')
        [IO.File]::WriteAllText($ackPath, 'ack')
        # Stamped 1234 ms after the trigger, so the attempt's ack time is exact.
        [IO.File]::SetLastWriteTimeUtc($ackPath, $triggerStamp.AddMilliseconds(1234))
    }
    # The stand-in says its clock started 5 s after the trigger's timestamp and
    # that it saw a mismatch 300 ms in, 5300 ms after the trigger, whatever the
    # host's speed. A steal is by window 77 of another process ('steal-own': of
    # this process); 'focus-only' is a mismatch with no stolen window.
    $stolen = $outcome -like 'steal*'
    $mismatched = $stolen -or $outcome -eq 'focus-only'
    $stolenOwner = if ($outcome -eq 'steal-own') {
        [long] $coldProbeProcess.Id
    } elseif ($outcome -eq 'steal-alt') {
        [long] 999002
    } else {
        [long] 999001
    }
    # 'steal-alt' differs from 'steal' in every value, so a case can tell
    # which attempt's evidence was kept.
    $stolenHwnd = if ($outcome -eq 'steal-alt') { 78 } else { 77 }
    $mismatchMs = if ($outcome -eq 'steal-alt') { 600 } else { 300 }
    $passes = $outcome -in @('pass', 'steal-pass')
    $omitted = $outcome -eq 'steal-omitted'
    # The omission notice sits between two other notifications, as in a real history.
    $omittedHistory = [System.Collections.Generic.List[object]]::new()
    foreach ($omittedText in @('x', 'terminal output omitted', 'y')) {
        $omittedHistory.Add([object[]] @('ActionCompleted', $omittedText, 2, 'TerminalTextOutput'))
    }
    $value = [pscustomobject]@{
        raw_notification_history = @(
            if ($omitted) { $omittedHistory.ToArray() } elseif ($passes) { 'raw' }
        )
        notification_history = @(
            if ($omitted) { $omittedHistory.ToArray() } elseif ($passes) { 'matched' }
        )
        notification_text = if ($passes) { $Marker } elseif ($omitted) { 'xterminal output omittedy' } else { '' }
        text = if ($passes) { $Marker } elseif ($omitted) { 'xterminal output omittedy' } else { '' }
        count = if ($omitted) { 3 } elseif ($passes) { 1 } else { 0 }
        matched = $passes
        focus_mismatch_polls = if ($mismatched) { 1 } else { 0 }
        focus_recovery_count = if ($mismatched) { 1 } else { 0 }
        stolen_foreground_hwnds = @(if ($stolen) { $stolenHwnd })
        stolen_foreground_process_ids = @(if ($stolen) { $stolenOwner })
        focus_mismatch_elapsed_ms = @(if ($mismatched) { $mismatchMs })
        focus_mismatch_utc = @(if ($mismatched) { $triggerStamp.AddMilliseconds(5000 + $mismatchMs) })
        wait_started_utc = $triggerStamp.AddMilliseconds(5000)
    }
    $Diagnostic.Value = $value
    if (-not $passes) {
        throw "injected cold notification failure ($outcome)"
    }
    $value
}
$coldProbeRange = [pscustomobject]@{}
$coldProbeRange | Add-Member -MemberType ScriptMethod -Name GetText -Value {
    param($MaximumLength)
    $script:coldProbeLog.Add("gettext:$MaximumLength")
    "prompt $($script:coldProbeText)"
}
$coldProbeTextPattern = [pscustomobject]@{ DocumentRange = $coldProbeRange }
$coldProbeProcess = [System.Diagnostics.Process]::GetCurrentProcess()
$coldProbeExpectedFocus = [IntPtr]88
[FlagshipAccessibilityNativeProbe]::ForegroundHwnd =
    $coldProbeProcess.MainWindowHandle
[FlagshipAccessibilityNativeProbe]::FocusedHwnd = $coldProbeExpectedFocus
$coldProbeMainHwnd = $coldProbeProcess.MainWindowHandle.ToInt64()
# The operations of one stand-in attempt that ends in the final read ('read')
# or in a failed notification wait ('fail'). With -CaptureActive (as both real
# callers run it) the attempt reuses the caller's capture: no start, no stop.
$coldAttemptOperations = {
    param([string] $Description, [string] $Marker, [string] $Ending, [switch] $CaptureActive)
    $operations = @("launcher:$Description", 'native-reset-capture')
    if (-not $CaptureActive) { $operations += 'native-start-capture:88' }
    $operations += @(
        "owner:$Description text",
        'native-send:call contract-cold-launcher.cmd',
        "echo:$Description",
        "owner:$Description pre-Enter",
        "chord:$Description Enter:13",
        "condition:$Description helper ready file",
        'sleep:1200',
        'native-foreground',
        "native-focus:$coldProbeMainHwnd",
        "owner:$Description pre-trigger owner",
        'native-foreground',
        "native-focus:$coldProbeMainHwnd",
        'native-reset-capture',
        "notification:$Description direct output notification:$Marker"
    )
    if ($Ending -eq 'read') {
        $operations += 'gettext:-1'
    } else {
        $operations += @('native-foreground', "native-focus:$coldProbeMainHwnd")
    }
    if (-not $CaptureActive) { $operations += 'native-stop-capture' }
    $operations
}
function Invoke-ColdProofContractCase {
    param([string] $Marker, [string] $Description, [string[]] $Outcomes, [string] $Text, [switch] $CaptureActive)
    $script:coldProbeLog.Clear()
    $script:coldProbeOwnerCalls.Clear()
    $script:coldProbeOutcomes.Clear()
    foreach ($outcome in $Outcomes) { $script:coldProbeOutcomes.Enqueue($outcome) }
    $script:coldProbeText = $Text
    $case = [ordered]@{ result = $null; output_count = 0; information = @(); error = '' }
    try {
        $output = @(Invoke-AccessibilityColdFirstReadProof `
            -Process $coldProbeProcess `
            -TextPattern $coldProbeTextPattern `
            -Marker $Marker `
            -Description $Description `
            -ExpectedFocusedHwnd $coldProbeExpectedFocus `
            -HelperDirectory $coldProbeRoot `
            -NotificationCaptureActive:$CaptureActive 6>&1)
        $case.information = @($output |
            Where-Object { $_ -is [System.Management.Automation.InformationRecord] } |
            ForEach-Object { [string] $_.MessageData })
        $results = @($output |
            Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
        $case.output_count = $results.Count
        if ($results.Count -eq 1) { $case.result = $results[0] }
    }
    catch { $case.error = $_.Exception.Message }
    [pscustomobject] $case
}
function Test-ColdProofContractLog([string[]] $Expected) {
    return ($script:coldProbeLog -join '|') -ceq ($Expected -join '|') -and
        @($script:coldProbeOwnerCalls | Where-Object {
            -not [object]::ReferenceEquals($_.Process, $coldProbeProcess) -or
                $_.ExpectedFocusedHwnd -ne $coldProbeExpectedFocus
        }).Count -eq 0 -and
        @(Get-ChildItem -LiteralPath $coldProbeRoot -Force).Count -eq 0
}
try {
    # This case runs the launcher file and generated helper: the helper must
    # wait for the trigger, then print exactly its marker and write its ack.
    $script:coldProbeRunHelper = $true
    try {
        $coldProbeCase = Invoke-ColdProofContractCase `
            -Marker $script:coldProbeMarker `
            -Description 'contract cold marker' `
            -Outcomes @() `
            -Text 'COLDMARKER_001'
    }
    finally {
        $script:coldProbeRunHelper = $false
    }
    $coldProbeHelperRun = $script:coldProbeHelperRun
    if ($null -eq $coldProbeHelperRun -or
        $coldProbeHelperRun.early -ne $false -or
        $coldProbeHelperRun.exit_code -ne 0 -or
        ($coldProbeHelperRun.stdout_lines -join '|') -cne 'COLDMARKER_001' -or
        -not [string]::IsNullOrWhiteSpace($coldProbeHelperRun.stderr)) {
        throw 'The generated cold-output helper, run from its launcher file, must write no ack and keep running until the trigger, then print exactly its marker, write its ack and exit 0.'
    }
    $coldProbeResult = $coldProbeCase.result
    $expectedColdOperations = @(
        'launcher:contract cold marker',
        'native-reset-capture',
        'native-start-capture:88',
        'owner:contract cold marker text',
        'native-send:call contract-cold-launcher.cmd',
        'echo:contract cold marker',
        'owner:contract cold marker pre-Enter',
        'chord:contract cold marker Enter:13',
        'condition:contract cold marker helper ready file',
        'sleep:1200',
        'native-foreground',
        "native-focus:$($coldProbeProcess.MainWindowHandle.ToInt64())",
        'owner:contract cold marker pre-trigger owner',
        'native-foreground',
        "native-focus:$($coldProbeProcess.MainWindowHandle.ToInt64())",
        'native-reset-capture',
        'notification:contract cold marker direct output notification:COLDMARKER_001',
        'gettext:-1',
        'native-stop-capture'
    )
    if (($script:coldProbeLog -join '|') -cne
            ($expectedColdOperations -join '|') -or
        $script:coldProbeOwnerCalls.Count -ne 3 -or
        @($script:coldProbeOwnerCalls | Where-Object {
            -not [object]::ReferenceEquals($_.Process, $coldProbeProcess) -or
                $_.ExpectedFocusedHwnd -ne $coldProbeExpectedFocus
        }).Count -ne 0 -or
        $coldProbeCase.error -cne '' -or
        $coldProbeCase.output_count -ne 1 -or
        $coldProbeCase.information.Count -ne 0 -or
        $coldProbeResult.final_text_pattern_reads -ne 1 -or
        -not $coldProbeResult.marker_visible -or
        -not $coldProbeResult.output_ack_observed -or
        $coldProbeResult.ack_after_trigger_ms -lt 0 -or
        @($coldProbeResult.notification_focus_mismatch_after_trigger_ms).Count -ne 0 -or
        $coldProbeResult.marker -cne 'COLDMARKER_001' -or
        $coldProbeResult.attempts -ne 1 -or
        $null -ne $coldProbeResult.interrupted_attempt -or
        @(Get-ChildItem -LiteralPath $coldProbeRoot -Force).Count -ne 0) {
        throw 'Valid cold first-read behavior must preserve operation/argument identity, one attempt, one final read, owned notification evidence, and cleanup.'
    }

    # A failed wait with no recorded focus steal fails at once, with its diagnostic.
    $coldProbeCase = Invoke-ColdProofContractCase `
        -Marker 'COLDMARKER_002' `
        -Description 'contract cold failure' `
        -Outcomes @('quiet') `
        -Text 'COLDMARKER_002'
    if ($coldProbeCase.error -notlike
            'injected cold notification failure (quiet) Diagnostic=*' -or
        $coldProbeCase.error -like '*InterruptedAttempt=*' -or
        -not (Test-ColdProofContractLog (& $coldAttemptOperations 'contract cold failure' 'COLDMARKER_002' 'fail'))) {
        throw 'Cold first-read injected failure must propagate diagnostic context, stop capture/delete files in finally, and not retry without a recorded focus steal.'
    }

    # A failed wait that recorded a focus steal, with the helper's ack present,
    # earns one fresh attempt with a new marker, whose own final read must see
    # that marker. Both real callers reuse their notification capture
    # (-CaptureActive), so the case runs that way too, and then the attempts
    # must neither start nor stop a capture. The stand-in sees its steal 300 ms
    # into a wait whose clock it says started 5 s after the trigger, so the
    # steal is exactly 5300 ms after the trigger, and the retry line is
    # compared with the values the attempt returned.
    foreach ($captureActive in @($false, $true)) {
        $coldProbeCase = Invoke-ColdProofContractCase `
            -Marker 'COLDMARKER_003' `
            -Description 'contract cold retry' `
            -Outcomes @('steal', 'pass') `
            -Text 'COLDMARKER_003 COLDMARKER_003_retry' `
            -CaptureActive:$captureActive
        $coldProbeResult = $coldProbeCase.result
        $coldProbeInterrupted = if ($null -ne $coldProbeResult) {
            $coldProbeResult.interrupted_attempt
        } else {
            $null
        }
        if ($coldProbeCase.error -cne '' -or
            $coldProbeCase.output_count -ne 1 -or
            -not (Test-ColdProofContractLog (
                @(& $coldAttemptOperations 'contract cold retry' 'COLDMARKER_003' 'fail' -CaptureActive:$captureActive) +
                @(& $coldAttemptOperations 'contract cold retry retry' 'COLDMARKER_003_retry' 'read' -CaptureActive:$captureActive))) -or
            $script:coldProbeOwnerCalls.Count -ne 6 -or
            $coldProbeResult.attempts -ne 2 -or
            $coldProbeResult.marker -cne 'COLDMARKER_003_retry' -or
            $coldProbeResult.final_text_pattern_reads -ne 1 -or
            $coldProbeResult.notification_capture_reused -ne $captureActive -or
            $null -eq $coldProbeInterrupted -or
            $coldProbeInterrupted.marker -cne 'COLDMARKER_003' -or
            $coldProbeInterrupted.error -cne 'injected cold notification failure (steal)' -or
            $coldProbeInterrupted.diagnostic.ack_exists -ne $true -or
            $coldProbeInterrupted.diagnostic.ack_after_trigger_ms -ne 1234 -or
            $coldProbeInterrupted.diagnostic.notification_focus_mismatch_count -ne 1 -or
            (@($coldProbeInterrupted.diagnostic.notification_stolen_foreground_hwnds) -join ',') -cne '77' -or
            (@($coldProbeInterrupted.diagnostic.notification_stolen_foreground_process_ids) -join ',') -cne '999001' -or
            @($coldProbeInterrupted.diagnostic.notification_focus_mismatch_after_trigger_ms).Count -ne 1 -or
            @($coldProbeInterrupted.diagnostic.notification_focus_mismatch_after_trigger_ms)[0] -ne 5300 -or
            $coldProbeCase.information.Count -ne 1 -or
            $coldProbeCase.information[0] -cne (
                'interactive Win11 accessibility: contract cold retry lost focus during its direct notification wait (seen {0} ms after the trigger, foreground 77 (process 999001); ack {1} ms after the trigger; {2} notifications); one fresh attempt with a new marker.' -f
                    @($coldProbeInterrupted.diagnostic.notification_focus_mismatch_after_trigger_ms)[0],
                    $coldProbeInterrupted.diagnostic.ack_after_trigger_ms,
                    $coldProbeInterrupted.diagnostic.notification_count)) {
            throw "A cold first-read attempt whose failed wait recorded a focus steal, with the helper's ack present, must get exactly one fresh attempt with a new marker, report it, and keep the interrupted attempt's evidence (capture reused: $captureActive)."
        }
    }

    # A steal recorded by a wait that still succeeded needs no retry, and the
    # proof keeps its time.
    $coldProbeCase = Invoke-ColdProofContractCase `
        -Marker 'COLDMARKER_009' `
        -Description 'contract cold kept' `
        -Outcomes @('steal-pass') `
        -Text 'COLDMARKER_009' `
        -CaptureActive
    $coldProbeResult = $coldProbeCase.result
    if ($coldProbeCase.error -cne '' -or
        $coldProbeCase.output_count -ne 1 -or
        $coldProbeCase.information.Count -ne 0 -or
        -not (Test-ColdProofContractLog (& $coldAttemptOperations 'contract cold kept' 'COLDMARKER_009' 'read' -CaptureActive)) -or
        $coldProbeResult.attempts -ne 1 -or
        $null -ne $coldProbeResult.interrupted_attempt -or
        $coldProbeResult.notification_focus_mismatch_count -ne 1 -or
        $coldProbeResult.ack_after_trigger_ms -ne 1234 -or
        (@($coldProbeResult.notification_stolen_foreground_process_ids) -join ',') -cne '999001' -or
        @($coldProbeResult.notification_focus_mismatch_after_trigger_ms).Count -ne 1 -or
        @($coldProbeResult.notification_focus_mismatch_after_trigger_ms)[0] -ne 5300) {
        throw 'A cold first-read attempt whose wait succeeded after a recorded steal must pass on its first attempt and keep the steal and ack times.'
    }

    # A second interrupted attempt, a steal before any helper ack, a final read
    # without the marker (also after a steal the wait survived), the
    # transport's omission notice, and a retry whose read sees only the first
    # marker all fail, and nothing runs a third attempt.
    $coldProbeFailureCases = @(
        @{
            Marker = 'COLDMARKER_004'; Description = 'contract cold twice'
            Outcomes = @('steal', 'steal-alt'); Text = 'COLDMARKER_004'; Retried = $true
            Error = 'injected cold notification failure (steal-alt) Diagnostic=*InterruptedAttempt=*"marker":"COLDMARKER_004"*'
            Log = @(& $coldAttemptOperations 'contract cold twice' 'COLDMARKER_004' 'fail') +
                @(& $coldAttemptOperations 'contract cold twice retry' 'COLDMARKER_004_retry' 'fail')
        },
        @{
            Marker = 'COLDMARKER_005'; Description = 'contract cold no ack'
            Outcomes = @('steal-no-ack'); Text = 'COLDMARKER_005'; Retried = $false
            Error = 'injected cold notification failure (steal-no-ack) Diagnostic=*'
            Log = @(& $coldAttemptOperations 'contract cold no ack' 'COLDMARKER_005' 'fail')
        },
        @{
            Marker = 'COLDMARKER_006'; Description = 'contract cold unread'
            Outcomes = @('pass'); Text = 'no marker here'; Retried = $false
            Error = 'Cold first TextPattern read did not contain contract cold unread marker*'
            Log = @(& $coldAttemptOperations 'contract cold unread' 'COLDMARKER_006' 'read')
        },
        @{
            Marker = 'COLDMARKER_007'; Description = 'contract cold stale'
            Outcomes = @('steal', 'pass'); Text = 'COLDMARKER_007'; Retried = $true
            Error = 'Cold first TextPattern read did not contain contract cold stale retry marker*InterruptedAttempt=*'
            Log = @(& $coldAttemptOperations 'contract cold stale' 'COLDMARKER_007' 'fail') +
                @(& $coldAttemptOperations 'contract cold stale retry' 'COLDMARKER_007_retry' 'read')
        },
        @{
            Marker = 'COLDMARKER_010'; Description = 'contract cold unread steal'
            Outcomes = @('steal-pass'); Text = 'no marker here'; Retried = $false
            Error = 'Cold first TextPattern read did not contain contract cold unread steal marker*'
            Log = @(& $coldAttemptOperations 'contract cold unread steal' 'COLDMARKER_010' 'read')
        },
        @{
            Marker = 'COLDMARKER_011'; Description = 'contract cold omitted'
            Outcomes = @('steal-omitted'); Text = 'COLDMARKER_011'; Retried = $false
            Error = 'injected cold notification failure (steal-omitted) Diagnostic=*'
            Log = @(& $coldAttemptOperations 'contract cold omitted' 'COLDMARKER_011' 'fail')
        },
        @{
            Marker = 'COLDMARKER_012'; Description = 'contract cold focus only'
            Outcomes = @('focus-only'); Text = 'COLDMARKER_012'; Retried = $false
            Error = 'injected cold notification failure (focus-only) Diagnostic=*'
            Log = @(& $coldAttemptOperations 'contract cold focus only' 'COLDMARKER_012' 'fail')
        },
        @{
            Marker = 'COLDMARKER_013'; Description = 'contract cold own window'
            Outcomes = @('steal-own'); Text = 'COLDMARKER_013'; Retried = $false
            Error = 'injected cold notification failure (steal-own) Diagnostic=*'
            Log = @(& $coldAttemptOperations 'contract cold own window' 'COLDMARKER_013' 'fail')
        }
    )
    foreach ($failureCase in $coldProbeFailureCases) {
        $coldProbeCase = Invoke-ColdProofContractCase `
            -Marker $failureCase.Marker `
            -Description $failureCase.Description `
            -Outcomes $failureCase.Outcomes `
            -Text $failureCase.Text
        if ($coldProbeCase.error -notlike $failureCase.Error -or
            ((-not $failureCase.Retried) -and $coldProbeCase.error -like '*InterruptedAttempt=*') -or
            -not (Test-ColdProofContractLog $failureCase.Log)) {
            throw "Cold first-read case '$($failureCase.Description)' must fail without a further attempt, stop capture and delete its files."
        }
        if ($failureCase.Retried) {
            # The error of a failed retry carries the whole interrupted attempt.
            $coldInterrupted = $null
            try {
                $coldInterrupted = ($coldProbeCase.error -split ' InterruptedAttempt=', 2)[1] |
                    ConvertFrom-Json
            }
            catch {}
            if ($null -eq $coldInterrupted -or
                $coldInterrupted.marker -cne $failureCase.Marker -or
                $coldInterrupted.error -cne 'injected cold notification failure (steal)' -or
                $coldInterrupted.diagnostic.ack_exists -ne $true -or
                $coldInterrupted.diagnostic.ack_after_trigger_ms -ne 1234 -or
                $coldInterrupted.diagnostic.notification_focus_mismatch_count -ne 1 -or
                $coldInterrupted.diagnostic.notification_stolen_foreground_process_ids -isnot [array] -or
                (@($coldInterrupted.diagnostic.notification_stolen_foreground_process_ids) -join ',') -cne '999001' -or
                $coldInterrupted.diagnostic.notification_focus_mismatch_after_trigger_ms -isnot [array] -or
                (@($coldInterrupted.diagnostic.notification_focus_mismatch_after_trigger_ms) -join ',') -cne '5300' -or
                $coldInterrupted.diagnostic.command_echo.observed -ne $true) {
                throw "Cold first-read case '$($failureCase.Description)' must keep the interrupted attempt's whole diagnostic in its error."
            }
        }
    }

    # The attempt takes its diagnostic only as a [ref].
    $script:coldProbeLog.Clear()
    $coldProbeScalarMessage = ''
    try {
        $null = Invoke-AccessibilityColdFirstReadAttempt `
            -Process $coldProbeProcess `
            -TextPattern $coldProbeTextPattern `
            -Marker 'COLDMARKER_008' `
            -Description 'contract cold scalar' `
            -ExpectedFocusedHwnd $coldProbeExpectedFocus `
            -HelperDirectory $coldProbeRoot `
            -Diagnostic 'not-a-reference'
    }
    catch { $coldProbeScalarMessage = $_.Exception.Message }
    if ($coldProbeScalarMessage -cne 'Diagnostic must be a [ref] value when supplied.' -or
        $script:coldProbeLog.Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $coldProbeRoot -Force).Count -ne 0) {
        throw 'Cold first-read attempt must reject a scalar diagnostic before it starts.'
    }

    # The gate's process rules, against a fake attempt that fails once as an
    # interrupted wait would, its stolen windows owned by $script:coldGateOwners.
    # A noctty that has exited is not retried (its windows going away reads as
    # a focus change). Nor is a steal by a window of noctty's own process, in
    # either order with another program's, checked with a live process other
    # than this one, so noctty's id cannot be confused with the harness's own
    # ($PID). A window whose owner could not be read (0) does not count as a
    # steal: alone it earns no retry, and beside another program's window it
    # does not block one. A steal by another program against a live noctty is
    # retried, and the retry is logged before the second attempt starts, even
    # when that attempt fails: a stand-in Write-Host records the line, and the
    # fake second attempt notes whether it was already there.
    $script:coldGateAttempts = 0
    $script:coldGateOwners = @(999001)
    $script:coldGateSecondFails = $false
    $script:coldGateHostLines = [System.Collections.Generic.List[string]]::new()
    $script:coldGateLoggedBeforeRetry = $false
    function Write-Host {
        param([Parameter(Position = 0)] $Object)
        $script:coldGateHostLines.Add([string] $Object)
    }
    function Invoke-AccessibilityColdFirstReadAttempt {
        param(
            $Process, $TextPattern, [string] $Marker, [string] $Description,
            [IntPtr] $ExpectedFocusedHwnd, [string] $HelperDirectory,
            [switch] $NotificationCaptureActive, $Diagnostic = $null
        )
        $script:coldGateAttempts++
        if ($script:coldGateAttempts -gt 1) {
            $script:coldGateLoggedBeforeRetry = $script:coldGateHostLines.Count -eq 1
            if ($script:coldGateSecondFails) { throw 'fake retry failure' }
            return [pscustomobject]@{ marker = $Marker }
        }
        $Diagnostic.Value = [pscustomobject]@{
            ack_exists = $true
            ack_after_trigger_ms = 0
            notification_count = 0
            raw_notification_history = @()
            notification_focus_mismatch_count = 1
            notification_stolen_foreground_hwnds = @(77, 78)[0..($script:coldGateOwners.Count - 1)]
            notification_stolen_foreground_process_ids = @($script:coldGateOwners | ForEach-Object { [long] $_ })
            notification_focus_mismatch_after_trigger_ms = @(300)
        }
        throw 'fake interrupted attempt Diagnostic={}'
    }
    $coldGateStart = [System.Diagnostics.ProcessStartInfo]::new('cmd.exe', '/d /c exit 0')
    $coldGateStart.UseShellExecute = $false
    $coldGateStart.CreateNoWindow = $true
    $coldGateExited = [System.Diagnostics.Process]::Start($coldGateStart)
    # A hidden cmd that waits on its redirected input until the case ends.
    $coldGateLiveStart = [System.Diagnostics.ProcessStartInfo]::new('cmd.exe', '/d /q /k')
    $coldGateLiveStart.UseShellExecute = $false
    $coldGateLiveStart.CreateNoWindow = $true
    $coldGateLiveStart.RedirectStandardInput = $true
    $coldGateLiveStart.RedirectStandardOutput = $true
    $coldGateLive = [System.Diagnostics.Process]::Start($coldGateLiveStart)
    try {
        if (-not $coldGateExited.WaitForExit(10000)) {
            throw 'The exited-process fixture did not exit.'
        }
        if ($coldGateLive.HasExited -or $coldGateLive.Id -eq $PID) {
            throw 'The live-process fixture is not a running process other than this one.'
        }
        foreach ($gateCase in @(
            @{ Name = 'exited'; Process = $coldGateExited; Owners = @(999001); Attempts = 1; Error = 'fake interrupted attempt*' },
            @{ Name = 'own window'; Process = $coldGateLive; Owners = @($coldGateLive.Id); Attempts = 1; Error = 'fake interrupted attempt*' },
            @{ Name = 'own window, then another program'; Process = $coldGateLive; Owners = @($coldGateLive.Id, 999001); Attempts = 1; Error = 'fake interrupted attempt*' },
            @{ Name = 'another program, then own window'; Process = $coldGateLive; Owners = @(999001, $coldGateLive.Id); Attempts = 1; Error = 'fake interrupted attempt*' },
            @{ Name = 'unknown owner'; Process = $coldProbeProcess; Owners = @(0); Attempts = 1; Error = 'fake interrupted attempt*' },
            @{ Name = 'unknown owner, then another program'; Process = $coldGateLive; Owners = @(0, 999001); Attempts = 2; Error = '' },
            @{ Name = 'another program, then unknown owner'; Process = $coldGateLive; Owners = @(999001, 0); Attempts = 2; Error = '' },
            @{ Name = 'another program, live noctty'; Process = $coldGateLive; Owners = @(999001); Attempts = 2; Error = '' },
            @{ Name = 'another program, retry fails'; Process = $coldGateLive; Owners = @(999001); Attempts = 2; SecondFails = $true; Error = 'fake retry failure InterruptedAttempt=*' }
        )) {
            $script:coldGateAttempts = 0
            $script:coldGateOwners = @($gateCase.Owners)
            $script:coldGateSecondFails = [bool] $gateCase.SecondFails
            $script:coldGateHostLines.Clear()
            $script:coldGateLoggedBeforeRetry = $false
            $coldGateError = ''
            $coldGateResult = $null
            try {
                $coldGateResult = Invoke-AccessibilityColdFirstReadProof `
                    -Process $gateCase.Process `
                    -TextPattern $coldProbeTextPattern `
                    -Marker 'COLDGATE_0001' `
                    -Description 'contract cold gate' `
                    -ExpectedFocusedHwnd $coldProbeExpectedFocus `
                    -HelperDirectory $coldProbeRoot
            }
            catch { $coldGateError = $_.Exception.Message }
            $retried = $gateCase.Attempts -eq 2
            if ($script:coldGateAttempts -ne $gateCase.Attempts -or
                ($gateCase.Error -ne '' -and $coldGateError -notlike $gateCase.Error) -or
                ($gateCase.Error -eq '' -and ($coldGateError -cne '' -or $coldGateResult.attempts -ne 2)) -or
                $script:coldGateHostLines.Count -ne $(if ($retried) { 1 } else { 0 }) -or
                ($retried -and -not $script:coldGateLoggedBeforeRetry)) {
                throw "Cold first-read proof must retry only a steal by another program against a live noctty, logging the retry before the second attempt starts (case: $($gateCase.Name))."
            }
        }
    }
    finally {
        $coldGateExited.Dispose()
        try { $coldGateLive.StandardInput.Close() } catch {}
        if (-not $coldGateLive.WaitForExit(10000)) {
            try { $coldGateLive.Kill() } catch {}
        }
        $coldGateLive.Dispose()
    }
}
finally {
    [FlagshipAccessibilityNativeProbe]::Recorder = $null
    if ($null -ne $script:coldProbeHelper -and $null -ne $script:coldProbeHelper.process) {
        try { Stop-ColdProofContractHelper $script:coldProbeHelper } catch {}
    }
    foreach ($name in @(
        'Invoke-AccessibilityColdFirstReadProof',
        'Invoke-AccessibilityColdFirstReadAttempt',
        'Invoke-ColdProofContractCase',
        'Start-ColdProofContractHelper',
        'Complete-ColdProofContractHelper',
        'Stop-ColdProofContractHelper',
        'Test-ColdProofContractLog',
        'New-AccessibilityTempCmdLauncher',
        'Assert-AccessibilityInputOwner',
        'Wait-AccessibilityTerminalCommandEcho',
        'Send-AccessibilityChord',
        'Wait-AccessibilityCondition',
        'Start-Sleep',
        'Write-Host',
        'Wait-AccessibilityOwnedOutputNotification'
    )) {
        Remove-Item -LiteralPath "Function:\$name" -ErrorAction SilentlyContinue
    }
    if ([IO.Directory]::Exists($coldProbeRoot)) {
        [IO.Directory]::Delete($coldProbeRoot, $true)
    }
    Remove-Variable -Scope Script -Name coldProbeLog, coldProbeOwnerCalls, coldProbeMarker, coldProbeOutcomes, coldProbeText, coldProbeRunHelper, coldProbeHelperRun, coldProbeLauncherPath, coldProbeHelper, coldGateAttempts, coldGateOwners, coldGateSecondFails, coldGateHostLines, coldGateLoggedBeforeRetry -ErrorAction SilentlyContinue
}

$ownedDiagnosticCalls = @(
    Get-NamedCommands `
        -Ast $ownedWarmNotificationFunctions[0].Body `
        -Name 'Get-AccessibilityOutputNotificationDiagnostic'
)
$ownedRawHistorySnapshots = @(
    Get-NamedMemberExpressions `
        -Ast $ownedWarmNotificationFunctions[0].Body `
        -Name 'NotificationHistorySnapshot'
)
$ownedDiagnosticValueAssignments = @(
    Get-NamedMemberExpressions `
        -Ast $ownedWarmNotificationFunctions[0].Body `
        -Name 'Value' |
        Where-Object {
            (Get-ExpressionRootVariableName -Node $_) -eq 'diagnosticState' -and
            $_.Parent -is
                [System.Management.Automation.Language.AssignmentStatementAst] -and
            [object]::ReferenceEquals($_.Parent.Left, $_)
        }
)
# The poll and failure diagnostics carry the steal times, the stolen windows'
# owners and their UTC times.
$ownedTimedDiagnosticCalls = @(
    $ownedDiagnosticCalls | Where-Object {
        $parameterNames = @($_.CommandElements |
            Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
            ForEach-Object { $_.ParameterName })
        @('FocusMismatchElapsedMilliseconds', 'StolenForegroundProcessIds', 'FocusMismatchUtc' |
            Where-Object { $parameterNames -notcontains $_ }).Count -eq 0
    }
)
$ownedElapsedRecords = @(
    Get-NamedMemberExpressions `
        -Ast $ownedWarmNotificationFunctions[0].Body `
        -Name 'Add' `
        -InvocationOnly |
        Where-Object {
            ($_.Expression.Extent.Text -ceq '$state.focus_mismatch_elapsed_ms' -and
                $_.Arguments.Count -eq 1 -and
                $_.Arguments[0].Extent.Text -ceq '[long]($pollUtc - $waitStartedUtc).TotalMilliseconds') -or
            ($_.Expression.Extent.Text -ceq '$state.focus_mismatch_utc' -and
                $_.Arguments.Count -eq 1 -and
                $_.Arguments[0].Extent.Text -ceq '$pollUtc')
        }
)
$ownedStartedDiagnosticCalls = @(
    $ownedDiagnosticCalls | Where-Object {
        $elements = @($_.CommandElements)
        $passesStart = $false
        for ($elementIndex = 0; $elementIndex + 1 -lt $elements.Count; $elementIndex++) {
            if ($elements[$elementIndex] -is [System.Management.Automation.Language.CommandParameterAst] -and
                $elements[$elementIndex].ParameterName -eq 'WaitStartedUtc' -and
                $elements[$elementIndex + 1].Extent.Text -ceq '$waitStartedUtc') {
                $passesStart = $true
            }
        }
        $passesStart
    }
)
# Each poll reads its UTC time first, right before it looks at the foreground,
# so a steal's time is never later than the look that saw it; the wait's start
# is read once, on the same clock.
$ownedWaitStatements = @($ownedWarmNotificationFunctions[0].Body.EndBlock.Statements)
$ownedStartReads = @($ownedWaitStatements | Where-Object {
    $_.Extent.Text -ceq '$waitStartedUtc = [DateTime]::UtcNow'
})
$ownedPollConditions = @(
    Get-NamedCommands -Ast $ownedWarmNotificationFunctions[0].Body -Name 'Wait-AccessibilityCondition' |
        ForEach-Object {
            $_.CommandElements | Where-Object {
                $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst]
            }
        }
)
$ownedPollReadsClockFirst = $false
if ($ownedPollConditions.Count -eq 1) {
    $ownedPollStatements = @($ownedPollConditions[0].ScriptBlock.EndBlock.Statements)
    $ownedPollReadsClockFirst = $ownedPollStatements.Count -ge 2 -and
        $ownedPollStatements[0].Extent.Text -ceq '$pollUtc = [DateTime]::UtcNow' -and
        $ownedPollStatements[1].Extent.Text -ceq
            '$foregroundHwnd = [NocttyAccessibilityNative]::GetForegroundWindow()'
}
if ($ownedDiagnosticCalls.Count -ne 3 -or
    $ownedTimedDiagnosticCalls.Count -ne 2 -or
    $ownedStartedDiagnosticCalls.Count -ne 3 -or
    $ownedStartReads.Count -ne 1 -or
    -not $ownedPollReadsClockFirst -or
    $ownedElapsedRecords.Count -ne 2 -or
    $ownedRawHistorySnapshots.Count -ne 2 -or
    $ownedDiagnosticValueAssignments.Count -ne 2 -or
    (Get-NamedCommands -Ast $ownedWarmNotificationFunctions[0].Body -Name 'Wait-AccessibilityCondition').Count -ne 1 -or
    (Get-NamedCommands -Ast $ownedWarmNotificationFunctions[0].Body -Name 'Where-Object').Count -ne 0) {
    throw 'Owner-aware output notification wait must recompute one atomic diagnostic from raw capture history on every poll and failure.'
}
$inactiveTabFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityInactiveTabFirstReadProof'
)
$inactiveTabCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Invoke-AccessibilityInactiveTabFirstReadProof'
)
$inactiveCleanupTries = if ($inactiveTabFunctions.Count -eq 1) {
    @($inactiveTabFunctions[0].Body.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.TryStatementAst] -and
            $null -ne $node.Finally
    }, $true))
} else {
    @()
}
if ($inactiveTabFunctions.Count -ne 1 -or
    $inactiveTabCalls.Count -ne 2 -or
    $inactiveCleanupTries.Count -lt 1) {
    throw 'Targeted and full evidence must share one inactive-tab proof with fail-closed cleanup.'
}
Assert-NoUnreachableStatements `
    -Ast $inactiveTabFunctions[0].Body `
    -Context 'Invoke-AccessibilityInactiveTabFirstReadProof'
$inactiveAckWaits = @(
    Get-NamedCommands -Ast $inactiveTabFunctions[0].Body -Name 'Wait-AccessibilityCondition' |
        Where-Object {
            Test-CommandHasStringArgument -Command $_ -Value 'inactive-output external ack'
        }
)
$inactiveQuietLoops = @($inactiveTabFunctions[0].Body.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.DoWhileStatementAst] -and
        (Get-NamedMemberExpressions -Ast $node.Body -Name 'IsWindowResponsive' -InvocationOnly).Count -ge 1 -and
        (Get-NamedCommands -Ast $node.Body -Name 'Get-AccessibilityOutputNotificationDiagnostic').Count -ge 1
}, $true))
$inactiveQuietBody = if ($inactiveQuietLoops.Count -eq 1) {
    $inactiveQuietLoops[0].Body
} else {
    $null
}
$inactiveTextReads = @(
    Get-NamedMemberExpressions `
        -Ast $inactiveTabFunctions[0].Body `
        -Name 'GetText' `
        -InvocationOnly
)
$inactiveCaptureStops = @(
    Get-NamedMemberExpressions `
        -Ast $inactiveTabFunctions[0].Body `
        -Name 'StopNotificationCapture' `
        -InvocationOnly
)
$inactiveProcessRefreshes = if ($null -ne $inactiveQuietBody) {
    @(
        Get-NamedMemberExpressions `
            -Ast $inactiveQuietBody `
            -Name 'Refresh' `
            -InvocationOnly |
            Where-Object {
                (Get-ExpressionRootVariableName -Node $_.Expression) -eq 'Process'
            }
    )
} else {
    @()
}
$inactiveRequirements = @(
    @{ Kind = 'Member'; Name = 'StartNotificationCapture' },
    @{ Kind = 'Member'; Name = 'StopNotificationCapture' },
    @{ Kind = 'Member'; Name = 'NotificationHistorySnapshot' },
    @{ Kind = 'Member'; Name = 'FocusedWindowFor' },
    @{ Kind = 'Command'; Name = 'Get-AccessibilityOutputNotificationDiagnostic' },
    @{ Kind = 'Member'; Name = 'GetText' }
)
foreach ($requirement in $inactiveRequirements) {
    $operationMatches = if ($requirement.Kind -eq 'Command') {
        @(Get-NamedCommands -Ast $inactiveTabFunctions[0].Body -Name $requirement.Name)
    } elseif ($requirement.Name -eq 'NotificationHistorySnapshot') {
        @(Get-NamedMemberExpressions -Ast $inactiveTabFunctions[0].Body -Name $requirement.Name)
    } else {
        @(Get-NamedMemberExpressions -Ast $inactiveTabFunctions[0].Body -Name $requirement.Name -InvocationOnly)
    }
    if ($operationMatches.Count -lt 1) {
        throw "Inactive-tab proof must retain observable operation '$($requirement.Name)'."
    }
}
if ($inactiveAckWaits.Count -ne 1 -or
    $inactiveQuietLoops.Count -ne 1 -or
    $inactiveProcessRefreshes.Count -ne 1 -or
    (Get-NamedMemberExpressions -Ast $inactiveQuietBody -Name 'GetText' -InvocationOnly).Count -ne 0 -or
    (Get-NamedMemberExpressions -Ast $inactiveQuietBody -Name 'DocumentRange').Count -ne 0 -or
    (Get-NamedCommands -Ast $inactiveQuietBody -Name 'Start-Sleep').Count -lt 1 -or
    $inactiveTextReads.Count -ne 1 -or
    (Get-ExpressionRootVariableName -Node $inactiveTextReads[0].Expression) -ne
        'inactiveTabTextPattern' -or
    $inactiveCaptureStops.Count -ne 2) {
    throw 'Inactive-tab proof must own one external-ACK scenario, refresh the process in its bounded quiet loop, make exactly one first TextPattern read, and stop capture exactly twice across success/finally cleanup.'
}
$inactiveOuterTry = $inactiveCleanupTries[0]
$inactiveTryStatements = @($inactiveOuterTry.Body.Statements)
$inactiveFinalSnapshotAssignments = @(
    $inactiveTryStatements | Where-Object {
        $_ -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            (Get-VariableExpressionName -Node $_.Left) -eq
                'inactiveFinalNotificationDiagnostic' -and
            (Get-NamedCommands `
                -Ast $_.Right `
                -Name 'Get-AccessibilityOutputNotificationDiagnostic').Count -eq 1 -and
            (Get-NamedMemberExpressions `
                -Ast $_.Right `
                -Name 'NotificationHistorySnapshot').Count -eq 1
    }
)
$inactiveFinalSnapshotGuards = @(
    $inactiveTryStatements | Where-Object {
        $matchedMembers = @(Get-NamedMemberExpressions -Ast $_ -Name 'matched')
        $_ -is [System.Management.Automation.Language.IfStatementAst] -and
            $matchedMembers.Count -eq 1 -and
            (Get-ExpressionRootVariableName -Node $matchedMembers[0].Expression) -eq
                'inactiveFinalNotificationDiagnostic' -and
            @($_.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.ThrowStatementAst]
            }, $true)).Count -eq 1
    }
)
$inactiveSuccessStops = @(
    $inactiveCaptureStops | Where-Object {
        [object]::ReferenceEquals(
            (Get-ContainingStatementBlock -Node $_),
            $inactiveOuterTry.Body
        )
    }
)
$inactiveSuccessStopStatement = if ($inactiveSuccessStops.Count -eq 1) {
    $node = $inactiveSuccessStops[0]
    while ($null -ne $node.Parent -and
        -not [object]::ReferenceEquals($node.Parent, $inactiveOuterTry.Body)) {
        $node = $node.Parent
    }
    $node
} else {
    $null
}
$inactiveSnapshotIndex = if ($inactiveFinalSnapshotAssignments.Count -eq 1) {
    [array]::IndexOf($inactiveTryStatements, $inactiveFinalSnapshotAssignments[0])
} else { -1 }
$inactiveGuardIndex = if ($inactiveFinalSnapshotGuards.Count -eq 1) {
    [array]::IndexOf($inactiveTryStatements, $inactiveFinalSnapshotGuards[0])
} else { -1 }
$inactiveStopIndex = if ($null -ne $inactiveSuccessStopStatement) {
    [array]::IndexOf($inactiveTryStatements, $inactiveSuccessStopStatement)
} else { -1 }
if ($inactiveSnapshotIndex -lt 0 -or
    $inactiveGuardIndex -ne ($inactiveSnapshotIndex + 1) -or
    $inactiveStopIndex -ne ($inactiveGuardIndex + 1)) {
    throw 'Inactive-tab proof must reject one final fresh notification snapshot immediately before stopping capture.'
}

$tempLauncherFunctions = @(
    Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name 'New-AccessibilityTempCmdLauncher'
)
$tempLauncherCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'New-AccessibilityTempCmdLauncher'
)
if ($tempLauncherFunctions.Count -ne 1 -or $tempLauncherCalls.Count -ne 3) {
    throw 'Warm, cold, and inactive evidence must share one temporary CMD launcher factory.'
}
$commandEchoFunctions = @(
    Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name 'Wait-AccessibilityTerminalCommandEcho'
)
if ($commandEchoFunctions.Count -ne 1) {
    throw 'Terminal command echo gating must define one helper.'
}
$commandEchoFunction = $commandEchoFunctions[0]
Assert-NoUnreachableStatements -Ast $commandEchoFunction.Body -Context 'Wait-AccessibilityTerminalCommandEcho'
$commandEchoLoops = @($commandEchoFunction.Body.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.DoWhileStatementAst]
}, $true))
$commandEchoLoopTextReads = if ($commandEchoLoops.Count -eq 1) {
    @(Get-NamedMemberExpressions -Ast $commandEchoLoops[0].Body -Name 'GetText' -InvocationOnly)
} else {
    @()
}
$commandEchoForbiddenInputCalls = @(
    @(Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'SendUnicodeText' -InvocationOnly) +
    @(Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'SendChord' -InvocationOnly) +
    @(Get-NamedCommands -Ast $commandEchoFunction.Body -Name 'Send-AccessibilityChord')
)
if ($commandEchoLoops.Count -ne 1 -or
    $commandEchoLoopTextReads.Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'GetForegroundWindow' -InvocationOnly).Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'FocusedWindowFor' -InvocationOnly).Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'ForceForeground' -InvocationOnly).Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'SetFocus' -InvocationOnly).Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'TryGetCurrentPattern' -InvocationOnly).Count -lt 1 -or
    (Get-NamedMemberExpressions -Ast $commandEchoFunction.Body -Name 'Contains' -InvocationOnly).Count -lt 1 -or
    (Get-NamedCommands -Ast $commandEchoFunction.Body -Name 'Get-AccessibilityExceptionHResults').Count -lt 1 -or
    (Get-NamedCommands -Ast $commandEchoFunction.Body -Name 'Test-AccessibilityTransientHResult').Count -lt 1 -or
    $commandEchoForbiddenInputCalls.Count -ne 0) {
    throw 'Terminal command echo gating must poll TextPattern for command visibility, recover exact focus, handle transient providers, and never resend input.'
}
# The read's AST offset and private variable name are intentionally unpinned.
# Membership in the polling loop plus the executed echo scenario enforce the
# observable full-command gate.

$stressBoundaryContract = [regex]::Match(
    $accessibilityHarnessText,
    '(?s)\$stressLineCount = 150.*?\$stressFirstMarker = "\$\{stressPrefix\}_1".*?\$stressFinalMarker = "\$\{stressPrefix\}_150".*?for /L %i in \(1,1,\$stressLineCount\) do @echo \$\{stressPrefix\}_%i.*?\$stressCommand\.Contains\(\$stressFirstMarker\).*?\$stressCommand\.Contains\(\$stressFinalMarker\)'
)
if (-not $stressBoundaryContract.Success -or
    $accessibilityHarnessText -match 'echo\s+\$stressFirstMarker') {
    throw 'Sustained-output evidence must generate 150 indexed lines and must not type or echo the first observed boundary marker directly.'
}
$antiForgeryScenarioBans = @(
    @{
        Pattern = "(?s)'settings conservative dirty-close focus'.{0,1400}?(ForceForeground|SetFocus)\("
        Description = 'settings conservative dirty-close focus'
    },
    @{
        Pattern = "(?s)'command palette unavailable no-match notification'.{0,2200}?\$paletteFocused\.SetFocus\("
        Description = 'palette unavailable focus recovery'
    },
    @{
        Pattern = "(?s)'command palette query global UIA focus'.{0,1800}?\$paletteFocused\.SetFocus\("
        Description = 'palette query focus recovery'
    },
    @{
        Pattern = "(?s)'command palette native List recovery after zero matches'.{0,2200}?\$paletteFocused\.SetFocus\("
        Description = 'palette list recovery'
    },
    @{
        Pattern = "(?s)'docked search query UIA focus'.{0,1600}?\$searchQueryEdit\.SetFocus\("
        Description = 'search query focus recovery'
    },
    @{
        Pattern = "(?s)'settings destruction and terminal focus restoration after idle soak'.{0,1400}?ForceForeground\("
        Description = 'settings idle-soak focus restoration'
    }
)
foreach ($ban in $antiForgeryScenarioBans) {
    if ($accessibilityHarnessText -match $ban.Pattern) {
        throw "Accessibility anti-forgery invariant failed: $($ban.Description) must be restored by the product, not forced by the harness."
    }
}
$settingsFocusWaits = @(
    Get-NamedCommands -Ast $accessibilityHarnessAst -Name 'Wait-AccessibilityCondition' |
        Where-Object {
            Test-CommandHasStringArgument -Command $_ -Value 'settings section focus and selection ownership'
        }
)
$settingsFocusContract = $false
if ($settingsFocusWaits.Count -eq 1) {
    $settingsFocusCondition = Get-CommandParameterArgument -Command $settingsFocusWaits[0] -Name 'Condition'
    if ($settingsFocusCondition -is [System.Management.Automation.Language.ScriptBlockExpressionAst]) {
        $settingsFocusBody = $settingsFocusCondition.ScriptBlock.EndBlock
        $settingsFocusContract =
            (Get-NamedMemberExpressions -Ast $settingsFocusBody -Name 'GetForegroundWindow' -InvocationOnly).Count -ge 1 -and
            (Get-NamedMemberExpressions -Ast $settingsFocusBody -Name 'ForceForeground' -InvocationOnly).Count -ge 1 -and
            (Get-NamedMemberExpressions -Ast $settingsFocusBody -Name 'SetFocus' -InvocationOnly).Count -ge 1 -and
            (Get-NamedMemberExpressions -Ast $settingsFocusBody -Name 'Select' -InvocationOnly).Count -ge 1 -and
            (Get-NamedMemberExpressions -Ast $settingsFocusBody -Name 'FocusedWindowFor' -InvocationOnly).Count -ge 1 -and
            @($settingsFocusBody.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.ReturnStatementAst]
            }, $true)).Count -ge 1
    }
}
$matchesAssignments = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        (Get-VariableExpressionName -Node $node.Left) -eq 'matches'
}, $true))
if (-not $settingsFocusContract -or
    $matchesAssignments.Count -ne 0 -or
    $accessibilityHarnessText -notmatch 'settings conservative dirty-close focus' -or
    $accessibilityHarnessText -notmatch 'settings destruction and terminal focus restoration after idle soak') {
    throw 'Accessibility settings focus evidence must retry foreground/focus/selection, observe conservative close restoration, and preserve the automatic $matches variable.'
}
# UIA focus calls are retry mechanics, not an order API. The real wait condition
# returns success only after foreground, section focus/selection, and native focus
# postconditions all hold; the close scenario observes product-restored focus.

# Deleted the viewport helper-name pin: native settings geometry/content-extent
# tests and the executed clipping evidence own the observable viewport contract.
Invoke-ContractTable -Contracts @(
    @{
        File = $win32Settings
        Pattern = '(?i)MessageBoxW|MB_YESNOCANCEL|MB_DEFBUTTON3'
        Kind = 'WorkflowAbsent'
        Description = 'settings dirty close never falls back to an inaccessible modal message box'
    }
)
# Deleted implementation-order regexes, one rationale per covered invariant:
# - Section focus/click/event order: native click-focus tests plus Settings focus evidence.
# - Inline dirty-close dispatch: native dirty-close, reopen, save-dispatch, and prompt-text tests.
# - Prompt geometry/save focus: native geometry/content-extent tests plus interactive clipping/focus evidence.
# - Overlay edit bounds/confirm visibility: interactive overlay layout and focus evidence.
# - Destructive palette color precedence: reviewed native source digest plus palette screenshot evidence.
# - Keep-editing/discard/focus events: executed Settings close-action evidence.
# - Save-and-close persistence/restoration: executed same-sandbox relaunch and byte-restore evidence.
$themePersistenceFunctionNames = @(
    'Get-AccessibilityThemeProbe',
    'Set-AccessibilityThemeIndex',
    'Get-AccessibilityDwmUInt'
)
foreach ($functionName in $themePersistenceFunctionNames) {
    if (@(Get-NamedFunctionDefinitions `
        -Ast $accessibilityHarnessAst `
        -Name $functionName).Count -ne 1) {
        throw "Theme persistence evidence must define exactly one $functionName helper."
    }
}
$themePersistenceVerifierCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Get-AccessibilityThemeProbe' |
        Where-Object {
            Test-CommandHasStringArgument `
                -Command $_ `
                -Value 'settings persistence verifier'
        }
)
$themePersistenceSelectionCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Set-AccessibilityThemeIndex' |
        Where-Object {
            Test-CommandHasStringArgument `
                -Command $_ `
                -Value 'settings save probe Dark selection'
        }
)
$themePersistenceDwmCalls = @(
    Get-NamedCommands `
        -Ast $accessibilityHarnessAst `
        -Name 'Get-AccessibilityDwmUInt' |
        Where-Object {
            $description = Get-CommandParameterArgument `
                -Command $_ `
                -Name 'Description'
            $description -is
                    [System.Management.Automation.Language.StringConstantExpressionAst] -and
                $description.Value -in @('fresh Dark host', 'fresh Dark Settings')
        }
)
$themePersistenceDwmAttributes = @(
    $themePersistenceDwmCalls |
        ForEach-Object {
            $argument = Get-CommandParameterArgument -Command $_ -Name 'Attribute'
            if ($argument -isnot
                [System.Management.Automation.Language.ConstantExpressionAst]) {
                throw 'Fresh Dark DWM persistence attributes must be static integers.'
            }
            [int]$argument.Value
        } |
        Sort-Object
)
$themePersistenceStringValues = @(
    $accessibilityHarnessAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
    }, $true) |
        ForEach-Object { $_.Value }
)
$themePersistenceEvidenceKeys = @(
    'persistence_theme_config_dark',
    'persistence_theme_fresh_process_index',
    'persistence_theme_dark_settings_pixel',
    'persistence_theme_dark_host_pixel',
    'persistence_theme_host_dwm_dark',
    'persistence_theme_settings_dwm_dark',
    'persistence_theme_host_backdrop',
    'persistence_theme_settings_backdrop',
    'persistence_theme_restored'
)
$themeSelectionIndex = if ($themePersistenceSelectionCalls.Count -eq 1) {
    Get-CommandParameterArgument `
        -Command $themePersistenceSelectionCalls[0] `
        -Name 'Index'
}
if ($themePersistenceVerifierCalls.Count -ne 1 -or
    $themePersistenceSelectionCalls.Count -ne 1 -or
    $themeSelectionIndex -isnot
        [System.Management.Automation.Language.ConstantExpressionAst] -or
    [int]$themeSelectionIndex.Value -ne 3 -or
    $themePersistenceDwmCalls.Count -ne 4 -or
    (Compare-Object `
        -ReferenceObject @(20, 20, 38, 38) `
        -DifferenceObject $themePersistenceDwmAttributes `
        -SyncWindow 0).Count -ne 0 -or
    $themePersistenceStringValues -notcontains
        '(?m)^window-theme\s*=\s*dark\s*$' -or
    @($themePersistenceEvidenceKeys | Where-Object {
        $themePersistenceStringValues -notcontains $_
    }).Count -ne 0) {
    throw 'Theme persistence evidence must save Dark, relaunch, verify exact visual/DWM state, and restore its baseline.'
}
$startWithEnvironmentFunctions = @(
    Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name 'Start-AccessibilityProcessWithEnvironment'
)
if ($startWithEnvironmentFunctions.Count -ne 1) {
    throw 'Accessibility evidence must define one process-environment isolation helper.'
}
# The helper calls Start-Process by its module, so a function or alias named
# Start-Process cannot stand in for it; a function whose name itself carries
# that module qualifier still runs for the call, the residual
# test/windows/README.md states (Contracts.90-Workflows.ps1,
# EVIDENCE-TOAST-FOREGROUND). This probe swaps that one call for the stand-in
# below.
$startWithEnvironmentText = $startWithEnvironmentFunctions[0].Extent.Text
if ([regex]::Matches($startWithEnvironmentText, [regex]::Escape('Microsoft.PowerShell.Management\Start-Process')).Count -ne 1) {
    throw 'Accessibility process-environment helper must call Microsoft.PowerShell.Management\Start-Process once.'
}
. ([scriptblock]::Create($startWithEnvironmentText.Replace('Microsoft.PowerShell.Management\Start-Process', 'Start-Process')))
$environmentProbeName = 'NOCTTY_FLAGSHIP_ENV_' + [Guid]::NewGuid().ToString('N')
$environmentProbeOriginal = 'original'
[System.Environment]::SetEnvironmentVariable($environmentProbeName, $environmentProbeOriginal, 'Process')
$script:environmentStartCalls = 0
$script:environmentObservedValues = @()
$script:environmentStartShouldThrow = $false
function Start-Process {
    param(
        [string] $FilePath,
        [object[]] $ArgumentList,
        [string] $WorkingDirectory,
        [string] $RedirectStandardOutput,
        [string] $RedirectStandardError,
        [switch] $PassThru
    )
    $script:environmentStartCalls++
    $script:environmentObservedValues += [System.Environment]::GetEnvironmentVariable($environmentProbeName, 'Process')
    if ($script:environmentStartShouldThrow) { throw 'simulated start failure' }
    return [pscustomobject]@{
        FilePath = $FilePath
        ArgumentList = @($ArgumentList)
        WorkingDirectory = $WorkingDirectory
        RedirectStandardOutput = $RedirectStandardOutput
        RedirectStandardError = $RedirectStandardError
        PassThru = $PassThru.IsPresent
    }
}
try {
    $environmentProbeResult = Start-AccessibilityProcessWithEnvironment -FilePath 'probe.exe' -ArgumentList @('one', 'two') -WorkingDirectory $repoRoot -EnvironmentVariables @{ $environmentProbeName = 'scoped' } -RedirectStandardOutput 'out.log' -RedirectStandardError 'err.log'
    $environmentRestoredAfterSuccess = [System.Environment]::GetEnvironmentVariable($environmentProbeName, 'Process')
    $script:environmentStartShouldThrow = $true
    $environmentFailureMessage = $null
    try {
        Start-AccessibilityProcessWithEnvironment -FilePath 'probe.exe' -ArgumentList @('failure') -WorkingDirectory $repoRoot -EnvironmentVariables @{ $environmentProbeName = 'scoped-failure' } -RedirectStandardOutput 'out.log' -RedirectStandardError 'err.log'
    }
    catch {
        $environmentFailureMessage = $_.Exception.Message
    }
    $environmentRestoredAfterFailure = [System.Environment]::GetEnvironmentVariable($environmentProbeName, 'Process')
    if ($script:environmentStartCalls -ne 2 -or
        @($script:environmentObservedValues).Count -ne 2 -or
        $script:environmentObservedValues[0] -ne 'scoped' -or
        $script:environmentObservedValues[1] -ne 'scoped-failure' -or
        $environmentProbeResult.FilePath -ne 'probe.exe' -or
        @($environmentProbeResult.ArgumentList).Count -ne 2 -or
        -not $environmentProbeResult.PassThru -or
        $environmentRestoredAfterSuccess -ne $environmentProbeOriginal -or
        $environmentFailureMessage -ne 'simulated start failure' -or
        $environmentRestoredAfterFailure -ne $environmentProbeOriginal) {
        throw 'Accessibility process-environment helper must expose scoped values only during Start-Process and restore them after success or failure.'
    }
}
finally {
    Remove-Item -LiteralPath Function:\Start-Process -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\Start-AccessibilityProcessWithEnvironment -ErrorAction SilentlyContinue
    [System.Environment]::SetEnvironmentVariable($environmentProbeName, $null, 'Process')
    Remove-Variable -Scope Script -Name environmentStartCalls, environmentObservedValues, environmentStartShouldThrow -ErrorAction SilentlyContinue
}
# Dedicated-sandbox value derivation and success/failure config restoration are
# observed by the persistence scenario. Private local names and source order are
# intentionally not frozen; the byte-exact restoration helper is executed below.

$restoreBaselineFunctions = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Restore-AccessibilityConfigBaseline'
}, $true))
if ($restoreBaselineFunctions.Count -ne 1) {
    throw "Expected exactly one Restore-AccessibilityConfigBaseline definition; found $($restoreBaselineFunctions.Count)."
}
. ([scriptblock]::Create($restoreBaselineFunctions[0].Extent.Text))
$restoreProbeDirectory = Join-Path ([System.IO.Path]::GetTempPath()) ('noctty-config-restore-' + [Guid]::NewGuid().ToString('N'))
$restoreProbePath = Join-Path $restoreProbeDirectory 'config.ghostty'
[System.IO.Directory]::CreateDirectory($restoreProbeDirectory) | Out-Null
try {
    [System.IO.File]::WriteAllBytes($restoreProbePath, [byte[]](1, 2, 3))
    Restore-AccessibilityConfigBaseline -Path $restoreProbePath -Existed $false -Bytes ([byte[]]@())
    if ([System.IO.File]::Exists($restoreProbePath)) {
        throw 'Accessibility baseline helper did not restore an absent file.'
    }

    [System.IO.File]::WriteAllBytes($restoreProbePath, [byte[]](1, 2, 3))
    [byte[]]$restoreProbeEmptyBytes = @()
    Restore-AccessibilityConfigBaseline -Path $restoreProbePath -Existed $true -Bytes $restoreProbeEmptyBytes
    if (-not [System.IO.File]::Exists($restoreProbePath) -or [System.IO.File]::ReadAllBytes($restoreProbePath).Length -ne 0) {
        throw 'Accessibility baseline helper did not restore a zero-byte file.'
    }

    $restoreProbeBytes = [byte[]](0, 1, 127, 128, 255)
    [System.IO.File]::WriteAllBytes($restoreProbePath, [byte[]](9, 9, 9))
    Restore-AccessibilityConfigBaseline -Path $restoreProbePath -Existed $true -Bytes $restoreProbeBytes
    if ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($restoreProbePath)) -cne
        [Convert]::ToBase64String($restoreProbeBytes)) {
        throw 'Accessibility baseline helper did not restore nonempty bytes exactly.'
    }
}
finally {
    if ([System.IO.File]::Exists($restoreProbePath)) { [System.IO.File]::Delete($restoreProbePath) }
    if ([System.IO.Directory]::Exists($restoreProbeDirectory)) { [System.IO.Directory]::Delete($restoreProbeDirectory) }
}
# Deleted palette relayout source-order pin: the zero-match UIA scenario observes
# the structure notification, visible-List/edit fallback, and post-relayout focus.
# Deleted palette-paint helper-order pin: executed narrow/high-DPI palette evidence
# observes row bounds, visibility, title/subtitle layout, border, and edit-frame fit.
# Palette-provider reacquisition is exercised by the interactive zero-match
# scenario. Its internal temporary names and retry-branch source order are not
# pinned; the pure exception-chain and HRESULT classifier are executed below.

$accessibilityHresultFunctions = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in @('Get-AccessibilityExceptionHResults', 'Test-AccessibilityTransientHResult')
}, $true))
if ($accessibilityHresultFunctions.Count -ne 2) {
    throw 'Accessibility harness must define exactly one exception-chain helper and one transient-HRESULT classifier.'
}
foreach ($function in $accessibilityHresultFunctions) {
    . ([scriptblock]::Create($function.Extent.Text))
}
foreach ($knownHresult in @([int]0x80010001, [int]0x8001010A, [int]0x80040201)) {
    $knownException = [Runtime.InteropServices.COMException]::new('known transient', $knownHresult)
    $directChain = @(Get-AccessibilityExceptionHResults -Exception $knownException)
    $wrappedChain = @(Get-AccessibilityExceptionHResults -Exception ([Exception]::new('wrapper', $knownException)))
    if ($directChain.Count -ne 1 -or $directChain[0] -ne $knownHresult -or
        $wrappedChain.Count -ne 2 -or $wrappedChain[-1] -ne $knownHresult -or
        -not (Test-AccessibilityTransientHResult -HResult $directChain[0]) -or
        -not (Test-AccessibilityTransientHResult -HResult $wrappedChain[-1])) {
        throw ('Accessibility transient HRESULT semantics failed for 0x{0:X8}.' -f [BitConverter]::ToUInt32([BitConverter]::GetBytes($knownHresult), 0))
    }
}
if (Test-AccessibilityTransientHResult -HResult ([int]0x80131501)) {
    throw 'Accessibility transient HRESULT classifier must reject the generic .NET wrapper result 0x80131501.'
}
if ($accessibilityHarnessText -notmatch 'ExpectedFocusedHwnd' -or
    $accessibilityHarnessText -notmatch 'sustained output command'' -ExpectedFocusedHwnd \$leftPane\.Hwnd' -or
    $accessibilityHarnessText -notmatch 'failed to remove terminal TextChanged handler') {
    throw 'Accessibility input ownership and UIA cleanup must remain exact and fail closed.'
}
$idleSoakStartCommands = @(
    Get-NamedCommands -Ast $accessibilityHarnessAst -Name 'Assert-AccessibilityInputOwner' |
        Where-Object {
            Test-CommandHasStringArgument -Command $_ -Value 'settings-open idle soak'
        }
)
$idleSoakHighContrastCalls = @(
    Get-NamedCommands -Ast $accessibilityHarnessAst -Name 'Invoke-AccessibilityHighContrastProof'
)
if ($idleSoakStartCommands.Count -ne 1 -or
    $idleSoakHighContrastCalls.Count -ne 2 -or
    $accessibilityHarnessText -notmatch 'settings destruction and terminal focus restoration after idle soak') {
    throw 'Accessibility idle-soak evidence must own its input check, shared High Contrast proof, and observable terminal-focus restoration scenario.'
}
# The former offset window and cached-HWND local-name pins duplicated the scenario:
# its final evidence reports the restored foreground/focused HWNDs and fails if a
# refreshed Process object redirects recovery to the independent Settings window.

$settingsSourcePins = @(
    @{
        Pattern = 'const settings_header_control_count = settings_action_controls\.len;'
        Description = 'settings clipped-control header cardinality derives from action descriptors'
    },
    @{
        Pattern = '(?s)const settings_control_specs = specs: \{.*?var result: \[field_model\.form_fields\.len \+ settings_form_actions\.len \+ settings_action_controls\.len\]FormControl.*?for \(field_model\.form_fields, 0\.\.\).*?@memcpy\(result\[field_model\.form_fields\.len\.\.\]\[0\.\.settings_form_actions\.len\], &settings_form_actions\);\s*@memcpy\(result\[field_model\.form_fields\.len \+ settings_form_actions\.len \.\.\], &settings_action_controls\);.*?const settings_control_count = settings_control_specs\.len;'
        Description = 'generated editable and display rows precede the unclipped action descriptors'
    },
    @{
        Pattern = 'const settings_clipped_control_count = settings_control_count - settings_header_control_count;'
        Description = 'settings clipped-control count derivation'
    },
    @{
        Pattern = 'for \(0\.\.settings_clipped_control_count\) \|index\|'
        Description = 'settings clipped-control traversal uses the named count'
    },
    @{
        Pattern = '(?s)fn promptText\(self: \*const SettingsWindow.*?closePromptText\(self\.quit_after_close\).*?fn syncClosePromptText\(self: \*SettingsWindow.*?setWindowTextUtf8\(text, self\.promptText\(&buffer\)\).*?fn closePromptMeasuredHeight\(self: \*SettingsWindow.*?utf8ToW\(&text_w, self\.promptText\(&text_buf\)\)'
        Description = 'close and discard prompt display and measurement share promptText'
    },
    @{
        Pattern = '(?s)fn saveIfAllowed\(self: \*SettingsWindow\).*?IsWindowEnabled\(button\).*?IsWindowVisible\(button\).*?saveCommandCanDispatch\(\s*self\.close_prompt_visible,\s*self\.close_posted,\s*button_enabled,\s*button_visible,\s*\).*?self\.save\(\).*?clickedButton\(id, notify, BTN_SAVE\).*?o\.saveIfAllowed\(\)'
        Description = 'save dispatch revalidates the live prompt and button state'
    },
    @{
        Pattern = '(?s)fn validatedSectionClickFocusTarget\(source: \?HWND, expected: \?HWND\).*?source_hwnd == expected_hwnd.*?if \(clickedSection\(id, notify\)\) \|section\|.*?validatedSectionClickFocusTarget\(.*?o\.sectionButton\(section\).*?_ = SetFocus\(button\);.*?o\.setActiveSection\(section\);'
        Description = 'section clicks validate their focus target before selection'
    }
)
foreach ($pin in $settingsSourcePins) {
    if ($win32SettingsText -notmatch $pin.Pattern) {
        throw "Settings source invariant missing: $($pin.Description)."
    }
}
# The derivation above replaces a literal count; retain the independent header
# set (the search field, then the action bar's five buttons, two of which, Save
# and Discard changes, also serve the close prompt) so accidentally dropping one
# cannot silently shrink the header.
$settingsActionSpec = [regex]::Match($win32SettingsText, '(?ms)^const settings_action_controls = \[_\]FormControl\{(?<Rows>.*?)^\};')
$settingsActionIds = @([regex]::Matches($settingsActionSpec.Groups['Rows'].Value, '\.id = ((?:BTN|EDIT)_\w+)') | ForEach-Object { $_.Groups[1].Value })
$expectedSettingsActionIds = @('EDIT_SEARCH', 'BTN_SAVE', 'BTN_CONFLICT_KEEP', 'BTN_CONFLICT_USE_DISK', 'BTN_CLOSE_KEEP_EDITING', 'BTN_DISCARD_CHANGES')
if (-not $settingsActionSpec.Success -or
    ($settingsActionIds -join ',') -cne ($expectedSettingsActionIds -join ',') -or
    [regex]::Matches($settingsActionSpec.Groups['Rows'].Value, '\.role\s*=').Count -ne $expectedSettingsActionIds.Count -or
    [regex]::Matches($settingsActionSpec.Groups['Rows'].Value, '\.role = \.button').Count -ne $expectedSettingsActionIds.Count - 1 -or
    [regex]::Matches($settingsActionSpec.Groups['Rows'].Value, '\.role = \.edit').Count -ne 1) {
    throw 'Settings unclipped header descriptors must retain the search field and all five independently expected button IDs.'
}
if ($win32SettingsText -match 'for\s*\(0\.\.27\)') {
    throw 'Settings clipped-control traversal must use settings_header_control_count, never the stale 0..27 magic number.'
}
if ($win32UiaWidgetsText -match 'UiaRaiseAutomationEvent\(') {
    throw 'Settings selection/focus events must route through the typed UIA event helpers, not raw UiaRaiseAutomationEvent.'
}
$selectionItemRoutes = [regex]::Matches(
    $win32UiaWidgetsText,
    'events\.raiseSelectionItemSelected\('
)
if ($selectionItemRoutes.Count -ne 3 -or
    $win32UiaWidgetsText -notmatch 'events\.raiseSelectionItemSelected\(&row\.base\);' -or
    $win32UiaWidgetsText -notmatch 'events\.raiseSelectionItemSelected\(&self\.base\);' -or
    $win32UiaWidgetsText -notmatch 'if \(new\) events\.raiseSelectionItemSelected\(&self\.base\);') {
    throw 'UIA selection-item-selected routing must have exactly the palette-row, settings-section, and chrome tab-item helper calls.'
}
$boundedSelectionDispatch = '(?s)fn sendButtonClicked\(hwnd: com\.HWND\).*?SendMessageTimeoutW\(\s*parent,\s*WM_COMMAND,\s*@intCast\(control_id\),\s*@bitCast\(@intFromPtr\(hwnd\)\),\s*SMTO_BLOCK \| SMTO_ABORTIFHUNG,\s*settings_selection_timeout_ms,\s*&ignored'
if ($win32UiaWidgetsText -notmatch $boundedSelectionDispatch) {
    throw 'Settings UIA selection dispatch must synchronously use bounded SendMessageTimeoutW with SMTO_BLOCK, SMTO_ABORTIFHUNG, the selection timeout, and the child HWND payload.'
}
$focusProviderPins = @(
    @{
        Pattern = '(?s)pub fn raiseFocusChanged\(self: \*SettingsControlProvider\) void.*?events\.raiseFocusChanged\(&self\.base\);'
        Description = 'SettingsControlProvider focus-event publishing'
    },
    @{
        Pattern = '(?s)pub fn raiseFocusChanged\(self: \*SettingsSectionProvider\) void.*?events\.raiseFocusChanged\(&self\.base\);'
        Description = 'SettingsSectionProvider focus-event publishing'
    },
    @{
        Pattern = '(?s)const SettingsControlProvider = struct.*?constants\.UIA_HasKeyboardFocusPropertyId => out\.\* = com\.VARIANT\.fromBool\(\s*!self\.isText\(\) and self\.role != \.layout_pane and hwndHasKeyboardFocus\(self\.hwnd\)'
        Description = 'SettingsControlProvider HasKeyboardFocus property reporting'
    },
    @{
        Pattern = '(?s)const SettingsSectionProvider = struct.*?constants\.UIA_HasKeyboardFocusPropertyId => out\.\* = com\.VARIANT\.fromBool\(hwndHasKeyboardFocus\(self\.hwnd\)\)'
        Description = 'SettingsSectionProvider HasKeyboardFocus property reporting'
    }
)
foreach ($pin in $focusProviderPins) {
    if ($win32UiaWidgetsText -notmatch $pin.Pattern) {
        throw "Settings UIA focus invariant missing: $($pin.Description)."
    }
}

$timeoutLibAst = [System.Management.Automation.Language.Parser]::ParseInput($interactiveWin11LibText, [ref]$null, [ref]$null)
$timeoutFunctions = @($timeoutLibAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Get-InteractiveWin11MessageTimeoutMs'
}, $true))
if ($timeoutFunctions.Count -ne 1) {
    throw 'Interactive message support must define one timeout helper.'
}
. ([scriptblock]::Create($timeoutFunctions[0].Extent.Text))
$timeoutProbeInvocations = 0
$timeoutFutureOutputs = @(
    $timeoutProbeInvocations++
    Get-InteractiveWin11MessageTimeoutMs -Deadline ([DateTime]::UtcNow.AddMilliseconds(750)) -Description 'contract future'
)
$timeoutExpiredMessage = $null
try {
    $timeoutProbeInvocations++
    Get-InteractiveWin11MessageTimeoutMs -Deadline ([DateTime]::UtcNow.AddMilliseconds(-1)) -Description 'contract timeout'
}
catch {
    $timeoutExpiredMessage = $_.Exception.Message
}
if ($timeoutProbeInvocations -ne 2 -or
    $timeoutFutureOutputs.Count -ne 1 -or
    [uint64]$timeoutFutureOutputs[0] -lt 1 -or
    [uint64]$timeoutFutureOutputs[0] -gt 1000 -or
    $timeoutExpiredMessage -ne 'Deadline elapsed before sending contract timeout.') {
    throw 'Message timeout behavior must return one bounded remaining duration and reject elapsed deadlines with the runner-visible diagnostic.'
}

$postMessageWrapperText = Get-PowerShellBlockText -Content $interactiveWin11LibText -HeaderPattern '^function Invoke-InteractiveWin11PostMessage'
$postWrapperTokens = $null
$postWrapperErrors = $null
$postWrapperAst = [System.Management.Automation.Language.Parser]::ParseInput($postMessageWrapperText, [ref]$postWrapperTokens, [ref]$postWrapperErrors)
$postWrapperFunctions = @($postWrapperAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $true))
if ($postWrapperErrors.Count -ne 0 -or
    $postWrapperFunctions.Count -ne 1 -or
    $postWrapperFunctions[0].Name -ne 'Invoke-InteractiveWin11PostMessage') {
    throw 'Posted-message support must define one parseable wrapper.'
}
if (-not ('FlagshipPostMessageProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
public static class FlagshipPostMessageProbe {
    public static bool Succeed = true;
    public static int ErrorToReturn = 0;
    public static int CallCount = 0;
    public static IntPtr LastHwnd = IntPtr.Zero;
    public static uint LastMessage = 0;
    public static UIntPtr LastWParam = UIntPtr.Zero;
    public static IntPtr LastLParam = IntPtr.Zero;
    public static bool PostMessageWithError(
        IntPtr hwnd,
        uint message,
        UIntPtr wParam,
        IntPtr lParam,
        ref int lastError
    ) {
        CallCount++;
        LastHwnd = hwnd;
        LastMessage = message;
        LastWParam = wParam;
        LastLParam = lParam;
        lastError = ErrorToReturn;
        return Succeed;
    }
}
'@
}
$postWrapperProbeSource = $postWrapperFunctions[0].Extent.Text.Replace(
    '[InteractiveWin11MessageNativeV2]',
    '[FlagshipPostMessageProbe]'
)
. ([scriptblock]::Create($postWrapperProbeSource))
$script:postOwnerProbeCalls = [Collections.Generic.List[object]]::new()
function Assert-InteractiveWin11WindowOwner {
    param(
        [IntPtr] $Hwnd,
        [System.Diagnostics.Process] $Process,
        [string] $Description,
        [string] $Verb
    )
    $script:postOwnerProbeCalls.Add([pscustomobject]@{
        Hwnd = $Hwnd
        Process = $Process
        Description = $Description
        Verb = $Verb
    })
    return $true
}
$postWrapperInvocations = 0
$postLiveFailureMessage = $null
$postExitedMessage = $null
$postDeadlineMessage = $null
$exitedProbeProcess = Start-Process -FilePath (Get-Command pwsh).Source -ArgumentList @('-NoProfile', '-Command', 'exit 19') -WindowStyle Hidden -PassThru -Wait
try {
    $liveProbeProcess = [System.Diagnostics.Process]::GetCurrentProcess()
    $liveDeadline = [DateTime]::UtcNow.AddSeconds(5)
    $postWrapperInvocations++
    Invoke-InteractiveWin11PostMessage `
        -Hwnd ([IntPtr]41) `
        -Message 0x0111 `
        -WParam ([UIntPtr]73) `
        -LParam ([IntPtr]99) `
        -Deadline $liveDeadline `
        -Description 'contract live post' `
        -Process $liveProbeProcess
    if ([FlagshipPostMessageProbe]::CallCount -ne 1 -or
        [FlagshipPostMessageProbe]::LastHwnd -ne [IntPtr]41 -or
        [FlagshipPostMessageProbe]::LastMessage -ne [uint32]0x0111 -or
        [FlagshipPostMessageProbe]::LastWParam.ToUInt64() -ne [uint64]73 -or
        [FlagshipPostMessageProbe]::LastLParam -ne [IntPtr]99) {
        throw 'Live posted-message behavior must pass the exact HWND, message, WParam, and LParam to PostMessageWithError.'
    }

    [FlagshipPostMessageProbe]::Succeed = $false
    [FlagshipPostMessageProbe]::ErrorToReturn = 87
    try {
        $postWrapperInvocations++
        Invoke-InteractiveWin11PostMessage `
            -Hwnd ([IntPtr]42) `
            -Message 0x0401 `
            -WParam ([UIntPtr]74) `
            -LParam ([IntPtr]100) `
            -Deadline $liveDeadline `
            -Description 'contract native failure' `
            -Process $liveProbeProcess
    }
    catch {
        $postLiveFailureMessage = $_.Exception.Message
    }
    try {
        $postWrapperInvocations++
        Invoke-InteractiveWin11PostMessage -Hwnd ([IntPtr]1) -Message 0x0111 -Deadline ([DateTime]::UtcNow.AddSeconds(1)) -Description 'contract exited' -Process $exitedProbeProcess
    }
    catch {
        $postExitedMessage = $_.Exception.Message
    }
    try {
        $postWrapperInvocations++
        Invoke-InteractiveWin11PostMessage -Hwnd ([IntPtr]1) -Message 0x0111 -Deadline ([DateTime]::UtcNow.AddMilliseconds(-1)) -Description 'contract deadline' -Process ([System.Diagnostics.Process]::GetCurrentProcess())
    }
    catch {
        $postDeadlineMessage = $_.Exception.Message
    }
    if ($postWrapperInvocations -ne 4 -or
        $script:postOwnerProbeCalls.Count -ne 3 -or
        -not [object]::ReferenceEquals(
            $script:postOwnerProbeCalls[0].Process,
            $liveProbeProcess
        ) -or
        -not [object]::ReferenceEquals(
            $script:postOwnerProbeCalls[1].Process,
            $liveProbeProcess
        ) -or
        $script:postOwnerProbeCalls[2].Process.Id -ne $liveProbeProcess.Id -or
        @($script:postOwnerProbeCalls | Where-Object { $_.Verb -cne 'post' }).Count -ne 0 -or
        $script:postOwnerProbeCalls[0].Hwnd -ne [IntPtr]41 -or
        $script:postOwnerProbeCalls[0].Description -cne 'contract live post' -or
        $script:postOwnerProbeCalls[1].Hwnd -ne [IntPtr]42 -or
        $script:postOwnerProbeCalls[1].Description -cne 'contract native failure' -or
        $script:postOwnerProbeCalls[2].Hwnd -ne [IntPtr]1 -or
        $script:postOwnerProbeCalls[2].Description -cne 'contract deadline' -or
        $postLiveFailureMessage -cne
            'PostMessageW failed for contract native failure hwnd=42 with Win32 error 87.' -or
        [FlagshipPostMessageProbe]::CallCount -ne 2 -or
        [FlagshipPostMessageProbe]::LastHwnd -ne [IntPtr]42 -or
        [FlagshipPostMessageProbe]::LastMessage -ne [uint32]0x0401 -or
        [FlagshipPostMessageProbe]::LastWParam.ToUInt64() -ne [uint64]74 -or
        [FlagshipPostMessageProbe]::LastLParam -ne [IntPtr]100 -or
        $postExitedMessage -notlike 'Refusing to post contract exited because noctty already exited*' -or
        $postDeadlineMessage -ne 'Timed out waiting for contract deadline.') {
        $postDiagnostic = [ordered]@{
            invocations = $postWrapperInvocations
            owner_calls = $script:postOwnerProbeCalls.Count
            native_calls = [FlagshipPostMessageProbe]::CallCount
            hwnd = [FlagshipPostMessageProbe]::LastHwnd.ToInt64()
            message = [FlagshipPostMessageProbe]::LastMessage
            wparam = [FlagshipPostMessageProbe]::LastWParam.ToUInt64()
            lparam = [FlagshipPostMessageProbe]::LastLParam.ToInt64()
            native_failure = $postLiveFailureMessage
            exited = $postExitedMessage
            deadline = $postDeadlineMessage
        } | ConvertTo-Json -Compress
        throw "Posted-message behavior must preserve exact native arguments/ref last-error binding, fail closed on native failure, refuse exited processes, and reject elapsed deadlines before the native post. Diagnostic=$postDiagnostic"
    }
}
finally {
    [FlagshipPostMessageProbe]::Succeed = $true
    [FlagshipPostMessageProbe]::ErrorToReturn = 0
    [FlagshipPostMessageProbe]::CallCount = 0
    if ($null -ne $exitedProbeProcess) { $exitedProbeProcess.Dispose() }
    Remove-Item -LiteralPath Function:\Assert-InteractiveWin11WindowOwner -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\Invoke-InteractiveWin11PostMessage -ErrorAction SilentlyContinue
    Remove-Variable -Scope Script -Name postOwnerProbeCalls -ErrorAction SilentlyContinue
}

$statefulPostedCommandText = Get-PowerShellBlockText -Content $statefulWin11LibText -HeaderPattern '^function Invoke-StatefulPostedCommand'
$statefulPostTokens = $null
$statefulPostErrors = $null
$statefulPostAst = [System.Management.Automation.Language.Parser]::ParseInput($statefulPostedCommandText, [ref]$statefulPostTokens, [ref]$statefulPostErrors)
$statefulPostFunctions = @($statefulPostAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $true))
if ($statefulPostErrors.Count -ne 0 -or
    $statefulPostFunctions.Count -ne 1 -or
    $statefulPostFunctions[0].Name -ne 'Invoke-StatefulPostedCommand') {
    throw 'Stateful posted-command support must define one parseable wrapper.'
}
. ([scriptblock]::Create($statefulPostFunctions[0].Extent.Text))
$script:statefulPostProbeCalls = 0
$script:statefulPostProbe = $null
function Invoke-InteractiveWin11PostMessage {
    param(
        [IntPtr] $Hwnd,
        [uint32] $Message,
        [UIntPtr] $WParam = [UIntPtr]::Zero,
        [IntPtr] $LParam = [IntPtr]::Zero,
        [DateTime] $Deadline,
        [string] $Description,
        [System.Diagnostics.Process] $Process
    )
    $script:statefulPostProbeCalls++
    $script:statefulPostProbe = [pscustomobject]@{
        Hwnd = $Hwnd
        Message = $Message
        WParam = $WParam
        LParam = $LParam
        Deadline = $Deadline
        Description = $Description
        Process = $Process
    }
}
$statefulDeadline = [DateTime]::UtcNow.AddSeconds(5)
$statefulProcess = [System.Diagnostics.Process]::GetCurrentProcess()
try {
    Invoke-StatefulPostedCommand -Hwnd ([IntPtr]41) -Id 73 -Deadline $statefulDeadline -Process $statefulProcess
    if ($script:statefulPostProbeCalls -ne 1 -or
        $script:statefulPostProbe.Hwnd -ne [IntPtr]41 -or
        $script:statefulPostProbe.Message -ne [uint32]0x0111 -or
        $script:statefulPostProbe.WParam.ToUInt64() -ne [uint64]73 -or
        $script:statefulPostProbe.LParam -ne [IntPtr]::Zero -or
        $script:statefulPostProbe.Deadline -ne $statefulDeadline -or
        $script:statefulPostProbe.Description -ne 'WM_COMMAND id=73' -or
        $script:statefulPostProbe.Process.Id -ne $statefulProcess.Id) {
        throw 'Stateful posted-command behavior must forward the exact WM_COMMAND payload, deadline, description, and process once.'
    }
}
finally {
    Remove-Item -LiteralPath Function:\Invoke-StatefulPostedCommand -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\Invoke-InteractiveWin11PostMessage -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\Get-InteractiveWin11MessageTimeoutMs -ErrorAction SilentlyContinue
    Remove-Variable -Scope Script -Name statefulPostProbeCalls, statefulPostProbe -ErrorAction SilentlyContinue
}

# A chord another program holds as a global hotkey never reaches noctty
# (A11Y-GLOBAL-HOTKEY-01 in test-harnesses.md): the leaf names the conflict
# before it sends the chord, instead of timing out on what the chord should do.
$hotkeyConflictFunctions = @(
    Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name 'Get-AccessibilityGlobalHotkeyConflict'
)
$hotkeyChordFunctions = @(
    Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name 'Send-AccessibilityChord'
)
if ($hotkeyConflictFunctions.Count -ne 1 -or $hotkeyChordFunctions.Count -ne 1) {
    throw 'Accessibility evidence must define one global-hotkey conflict check and one chord sender.'
}
# Without SetLastError=true, GetLastWin32Error no longer reports why RegisterHotKey
# failed, and a held chord reads as free.
if ($accessibilityHarnessText -notmatch 'public static int ProbeGlobalHotkey\(uint modifiers, uint virtualKey\)' -or
    $accessibilityHarnessText -notmatch '\[DllImport\("user32\.dll", SetLastError=true\)\]\s+static extern bool RegisterHotKey\(IntPtr hwnd, int id, uint modifiers, uint virtualKey\);' -or
    # The whole method, so no statement can slip in that changes what it probes.
    $accessibilityHarnessText -notmatch 'public static int ProbeGlobalHotkey\(uint modifiers, uint virtualKey\) \{\s+const int id = 0x6E11;\s+if \(!RegisterHotKey\(IntPtr\.Zero, id, modifiers, virtualKey\)\) \{\s+return Marshal\.GetLastWin32Error\(\);\s+\}\s+return UnregisterHotKey\(IntPtr\.Zero, id\) \? 0 : -1;\s+\}') {
    throw 'Accessibility global-hotkey probe must register the chord it is given, return RegisterHotKey''s error, or release the chord at once and return 0 (-1 when it cannot).'
}
# Ctrl+Comma opens Settings through direct SendChord calls, which skip the check
# in Send-AccessibilityChord, so the leaf checks it once, in the statement list
# that then sets up the sandbox and starts noctty, and before that setup. The cold
# diagnostic never opens Settings, so it skips the check.
$hotkeySandboxSetups = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left.Extent.Text -eq '$harness' -and
        $node.Right.Extent.Text -like 'Initialize-InteractiveWin11Sandbox *'
}, $true))
$hotkeySettingsChecks = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.IfStatementAst] -and
        $node.Clauses.Count -eq 1 -and
        $node.Clauses[0].Item1.Extent.Text -eq '-not $ColdDiagnosticOnly' -and
        $node.Clauses[0].Item2.Extent.Text -match 'Get-AccessibilityGlobalHotkeyConflict'
}, $true))
# Both must be statements of the leaf's outer body: the `try` the whole leaf
# runs in, at the top of the script, so neither can sit in a branch that never runs.
$hotkeyOuterBody = if ($hotkeySandboxSetups.Count -eq 1) { $hotkeySandboxSetups[0].Parent } else { $null }
$hotkeyOuterTry = if ($null -ne $hotkeyOuterBody) { $hotkeyOuterBody.Parent } else { $null }
if ($hotkeySandboxSetups.Count -ne 1 -or $hotkeySettingsChecks.Count -ne 1 -or
    $hotkeyOuterBody -isnot [System.Management.Automation.Language.StatementBlockAst] -or
    $hotkeyOuterTry -isnot [System.Management.Automation.Language.TryStatementAst] -or
    -not [object]::ReferenceEquals($hotkeyOuterTry.Body, $hotkeyOuterBody) -or
    $hotkeyOuterTry.Parent -isnot [System.Management.Automation.Language.NamedBlockAst] -or
    -not [object]::ReferenceEquals($hotkeyOuterTry.Parent.Parent, $accessibilityHarnessAst) -or
    -not [object]::ReferenceEquals($hotkeySettingsChecks[0].Parent, $hotkeyOuterBody) -or
    $hotkeySettingsChecks[0].Extent.StartOffset -gt $hotkeySandboxSetups[0].Extent.StartOffset) {
    throw 'Accessibility evidence must check Ctrl+Comma for a global-hotkey conflict in its outer body, beside the sandbox setup and before it.'
}
# Every direct SendChord, which skips the check in Send-AccessibilityChord, sends
# a literal bare key or Ctrl+Comma, the one chord checked up front.
$hotkeyDirectSends = @($accessibilityHarnessAst.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Static -and
        $node.Expression.Extent.Text -eq '[NocttyAccessibilityNative]' -and
        $node.Member.Extent.Text -eq 'SendChord'
}, $true) | Where-Object {
    $owner = $_.Parent
    while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $owner.Parent }
    $null -eq $owner -or $owner.Name -ne 'Send-AccessibilityChord'
})
if ($hotkeyDirectSends.Count -lt 1) { throw 'Accessibility direct-send check must find the leaf''s direct SendChord calls.' }
foreach ($hotkeyDirect in $hotkeyDirectSends) {
    $hotkeyDirectText = if ($hotkeyDirect.Arguments.Count -eq 1) { $hotkeyDirect.Arguments[0].Extent.Text } else { '' }
    $hotkeyDirectKeys = @([regex]::Matches($hotkeyDirectText, '0x[0-9A-Fa-f]+') | ForEach-Object { [Convert]::ToInt32($_.Value.Substring(2), 16) })
    $hotkeyDirectBare = $hotkeyDirectText -match '^@\(\s*\[uint16\]0x[0-9A-Fa-f]+\s*\)$' -and
        $hotkeyDirectKeys[0] -notin @(0x10, 0xA0, 0xA1, 0x11, 0xA2, 0xA3, 0x12, 0xA4, 0xA5, 0x5B, 0x5C)
    if (-not $hotkeyDirectBare -and $hotkeyDirectText -cne '@([uint16]0x11, [uint16]0xBC)') {
        throw "Accessibility evidence must send a modifier chord through Send-AccessibilityChord, which checks it, not with SendChord directly ($hotkeyDirectText at line $($hotkeyDirect.Extent.StartLineNumber)); only Ctrl+Comma, checked up front, may go direct."
    }
}
# Its throw must end the run: no `trap` anywhere in the leaf, and no `catch` on
# the outer `try` it runs in (that `try` has only its `finally`).
$hotkeyTraps = @($accessibilityHarnessAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.TrapStatementAst] }, $true))
if ($hotkeyTraps.Count -ne 0 -or $hotkeyOuterTry.CatchClauses.Count -ne 0 -or $null -eq $hotkeyOuterTry.Finally) {
    throw 'Accessibility evidence must let the Ctrl+Comma check''s throw end the run: no trap in the leaf, and no catch on its outer try.'
}
$hotkeySettingsCheckText = $hotkeySettingsChecks[0].Extent.Text
$script:hotkeySettingsCalls = [Collections.Generic.List[string]]::new()
$script:hotkeySettingsHeld = $true
try {
    # An advanced function, so an extra argument (a `-Probe { 0 }`) fails the call.
    function Get-AccessibilityGlobalHotkeyConflict {
        [CmdletBinding()]
        param([uint16[]] $Keys, [string] $Description)
        $script:hotkeySettingsCalls.Add("${Description}:$($Keys -join ',')")
        if ($script:hotkeySettingsHeld) { return "held:$Description" }
        return $null
    }
    # The theme diagnostic opens Settings with Ctrl+Comma too, so it must stop on a held one.
    foreach ($hotkeySettingsCase in @(
        @{ Cold = $true; Theme = $false; Held = $true; Error = $null; Calls = '' },
        @{ Cold = $false; Theme = $false; Held = $true; Error = 'held:Ctrl+Comma Settings open'; Calls = 'Ctrl+Comma Settings open:17,188' },
        @{ Cold = $false; Theme = $true; Held = $true; Error = 'held:Ctrl+Comma Settings open'; Calls = 'Ctrl+Comma Settings open:17,188' },
        @{ Cold = $false; Theme = $false; Held = $false; Error = $null; Calls = 'Ctrl+Comma Settings open:17,188' }
    )) {
        $script:hotkeySettingsCalls.Clear()
        $script:hotkeySettingsHeld = $hotkeySettingsCase.Held
        $ColdDiagnosticOnly = $hotkeySettingsCase.Cold
        $ThemeDiagnosticOnly = $hotkeySettingsCase.Theme
        $hotkeySettingsError = $null
        try { . ([scriptblock]::Create($hotkeySettingsCheckText)) }
        catch { $hotkeySettingsError = $_.Exception.Message }
        if ($hotkeySettingsError -ne $hotkeySettingsCase.Error -or ($script:hotkeySettingsCalls -join '|') -ne $hotkeySettingsCase.Calls) {
            throw "Accessibility Ctrl+Comma check must run outside the cold diagnostic and stop on a held chord (cold=$($hotkeySettingsCase.Cold) theme=$($hotkeySettingsCase.Theme) held=$($hotkeySettingsCase.Held): error '$hotkeySettingsError', calls '$($script:hotkeySettingsCalls -join '|')')."
        }
    }
}
finally {
    Remove-Item -LiteralPath Function:\Get-AccessibilityGlobalHotkeyConflict -ErrorAction SilentlyContinue
    Remove-Variable -Name ColdDiagnosticOnly, ThemeDiagnosticOnly, settingsChordConflict -ErrorAction SilentlyContinue
    Remove-Variable -Scope Script -Name hotkeySettingsCalls, hotkeySettingsHeld -ErrorAction SilentlyContinue
}
if (-not ('FlagshipAccessibilityHotkeyChordProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
public static class FlagshipAccessibilityHotkeyChordProbe {
    public static Action<string> Recorder;
    public static bool SendChord(ushort[] keys) {
        if (Recorder != null) Recorder("send:" + string.Join(",", keys));
        return true;
    }
}
'@
}
$script:hotkeyProbeCalls = [Collections.Generic.List[string]]::new()
$script:hotkeyProbeResult = 1409
$script:hotkeySenderLog = [Collections.Generic.List[string]]::new()
$script:hotkeySenderHeld = $false
$hotkeyHadSettle = $null -ne (Get-Variable -Scope Script -Name ACCESSIBILITY_SETTLE_MS -ErrorAction SilentlyContinue)
$hotkeyProbe = {
    param([uint32] $Modifiers, [uint32] $VirtualKey)
    $script:hotkeyProbeCalls.Add(('{0:X}:{1:X}' -f $Modifiers, $VirtualKey))
    return $script:hotkeyProbeResult
}
try {
    . ([scriptblock]::Create($hotkeyConflictFunctions[0].Extent.Text))
    $hotkeyChordE = [uint16[]] @(0x11, 0x10, 0x45)

    # Held by another program: the message names the step and the chord's keys
    # (a step's description need not say them), and the probe asked for
    # MOD_CONTROL | MOD_SHIFT | MOD_NOREPEAT with 'E'.
    $hotkeyHeld = Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyChordE -Description 'inactive-output new tab B' -Probe $hotkeyProbe
    if ($hotkeyHeld -cne ('inactive-output new tab B cannot reach noctty: another program in this Windows session has registered Ctrl+Shift+E as a global hotkey ' +
            '(RegisterHotKey: ERROR_HOTKEY_ALREADY_REGISTERED), so Windows gives that program the key press. Free Ctrl+Shift+E in that program, or close it, and run again.') -or
        ($script:hotkeyProbeCalls -join ',') -ne '4006:45') {
        throw "Accessibility global-hotkey check must name the step and the held chord's keys after probing MOD_CONTROL|MOD_SHIFT|MOD_NOREPEAT (got '$hotkeyHeld', probes '$($script:hotkeyProbeCalls -join ',')')."
    }
    # Keys are named in the order Ctrl, Shift, Alt, Win, then the key: a letter
    # or digit as itself, a named key by name, anything else by its code.
    foreach ($hotkeyNamed in @(
        @{ Keys = [uint16[]] @(0x12, 0x25); Chord = 'Alt+Left' },
        @{ Keys = [uint16[]] @(0x5B, 0xA4, 0xA1, 0xA2, 0x37); Chord = 'Ctrl+Shift+Alt+Win+7' },
        @{ Keys = [uint16[]] @(0x11, 0x10, 0xDC); Chord = 'Ctrl+Shift+Backslash' },
        @{ Keys = [uint16[]] @(0x11, 0xBC); Chord = 'Ctrl+Comma' },
        @{ Keys = [uint16[]] @(0x12, 0x27); Chord = 'Alt+Right' },
        @{ Keys = [uint16[]] @(0x12, 0x26); Chord = 'Alt+Up' },
        @{ Keys = [uint16[]] @(0x12, 0x28); Chord = 'Alt+Down' },
        @{ Keys = [uint16[]] @(0x11, 0x10, 0x0D); Chord = 'Ctrl+Shift+Enter' },
        @{ Keys = [uint16[]] @(0x11, 0x21); Chord = 'Ctrl+PageUp' },
        @{ Keys = [uint16[]] @(0x11, 0x22); Chord = 'Ctrl+PageDown' },
        @{ Keys = [uint16[]] @(0x11, 0x10, 0x75); Chord = 'Ctrl+Shift+F6' },
        @{ Keys = [uint16[]] @(0x12, 0x87); Chord = 'Alt+F24' },
        @{ Keys = [uint16[]] @(0x11, 0xDE); Chord = 'Ctrl+VK 0xDE' }
    )) {
        $hotkeyNamedMessage = Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyNamed.Keys -Description 'step' -Probe $hotkeyProbe
        if ($hotkeyNamedMessage -notlike "step cannot reach noctty: * has registered $($hotkeyNamed.Chord) as a global hotkey *Free $($hotkeyNamed.Chord) in that program*") {
            throw "Accessibility global-hotkey check must name the chord $($hotkeyNamed.Chord) (got '$hotkeyNamedMessage')."
        }
    }
    # Every literal chord with a modifier that the leaf hands Send-AccessibilityChord
    # gets a name for each key, so a failure always says which shortcut to free.
    $hotkeyLiteralChords = @($accessibilityHarnessAst.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq 'Send-AccessibilityChord'
    }, $true) | ForEach-Object {
        $elements = @($_.CommandElements)
        for ($i = 0; $i -lt $elements.Count - 1; $i++) {
            if ($elements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and
                $elements[$i].ParameterName -eq 'Keys' -and
                $elements[$i + 1].Extent.Text -match '^@\((\s*\[uint16\]0x[0-9A-Fa-f]+\s*,?)+\)$') {
                , [uint16[]] @([regex]::Matches($elements[$i + 1].Extent.Text, '0x[0-9A-Fa-f]+') | ForEach-Object { [Convert]::ToUInt16($_.Value.Substring(2), 16) })
            }
        }
    })
    if ($hotkeyLiteralChords.Count -lt 15) {
        throw "Accessibility global-hotkey naming must find the leaf's literal chords (found $($hotkeyLiteralChords.Count))."
    }
    # An oracle written apart from the leaf's tables: each literal chord's exact
    # probe (flags | MOD_NOREPEAT, then the key) and the exact name it must give.
    # A key the leaf starts sending with a modifier must be added here.
    $hotkeyOracleFlags = @{ 0x10 = 4; 0xA0 = 4; 0xA1 = 4; 0x11 = 2; 0xA2 = 2; 0xA3 = 2; 0x12 = 1; 0xA4 = 1; 0xA5 = 1; 0x5B = 8; 0x5C = 8 }
    $hotkeyOracleNames = @{
        0x0D = 'Enter'; 0x21 = 'PageUp'; 0x22 = 'PageDown'; 0x25 = 'Left'; 0x26 = 'Up'; 0x27 = 'Right'; 0x28 = 'Down'
        0x75 = 'F6'; 0xBC = 'Comma'; 0xDC = 'Backslash'
    }
    $script:hotkeyProbeResult = 1409
    foreach ($hotkeyLiteral in $hotkeyLiteralChords) {
        $script:hotkeyProbeCalls.Clear()
        $hotkeyLiteralMessage = Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyLiteral -Description 'step' -Probe $hotkeyProbe
        [int] $hotkeyOracleBits = 0
        $hotkeyOracleMain = @()
        foreach ($hotkeyKey in $hotkeyLiteral) {
            if ($hotkeyOracleFlags.ContainsKey([int] $hotkeyKey)) { $hotkeyOracleBits = $hotkeyOracleBits -bor $hotkeyOracleFlags[[int] $hotkeyKey] }
            else { $hotkeyOracleMain += [int] $hotkeyKey }
        }
        if ($hotkeyOracleBits -eq 0) {
            if ($script:hotkeyProbeCalls.Count -ne 0 -or $null -ne $hotkeyLiteralMessage) {
                throw "Accessibility global-hotkey check must leave the leaf's bare key $($hotkeyLiteral -join ',') alone."
            }
            continue
        }
        if ($hotkeyOracleMain.Count -ne 1) {
            throw "Accessibility global-hotkey oracle expects one key after the modifiers in the leaf's chord $($hotkeyLiteral -join ',')."
        }
        $hotkeyOracleKey = $hotkeyOracleMain[0]
        $hotkeyOracleKeyName = if (($hotkeyOracleKey -ge 0x30 -and $hotkeyOracleKey -le 0x39) -or ($hotkeyOracleKey -ge 0x41 -and $hotkeyOracleKey -le 0x5A)) {
            [string][char] $hotkeyOracleKey
        } elseif ($hotkeyOracleNames.ContainsKey($hotkeyOracleKey)) {
            $hotkeyOracleNames[$hotkeyOracleKey]
        } else {
            throw ("Accessibility global-hotkey oracle has no name for key 0x{0:X2}, which the leaf sends with a modifier; add it." -f $hotkeyOracleKey)
        }
        $hotkeyOracleChord = (@(@(@(2, 'Ctrl'), @(4, 'Shift'), @(1, 'Alt'), @(8, 'Win')) | Where-Object { $hotkeyOracleBits -band $_[0] } | ForEach-Object { $_[1] }) + $hotkeyOracleKeyName) -join '+'
        $hotkeyOracleProbe = '{0:X}:{1:X}' -f (0x4000 -bor $hotkeyOracleBits), $hotkeyOracleKey
        if (($script:hotkeyProbeCalls -join ',') -ne $hotkeyOracleProbe -or
            $hotkeyLiteralMessage -notlike "step cannot reach noctty: * has registered $hotkeyOracleChord as a global hotkey *Free $hotkeyOracleChord in that program*") {
            throw "Accessibility global-hotkey check must probe $hotkeyOracleProbe and name $hotkeyOracleChord for the leaf's chord $($hotkeyLiteral -join ',') (probes '$($script:hotkeyProbeCalls -join ',')', got '$hotkeyLiteralMessage')."
        }
    }
    $script:hotkeyProbeCalls.Clear()

    # Free (0), or a probe that failed for another reason (5): no conflict
    # reported, and only the other failure leaves a line naming the chord.
    foreach ($hotkeyCode in @(0, 5)) {
        $script:hotkeyProbeResult = $hotkeyCode
        $script:hotkeyProbeCalls.Clear()
        $hotkeyOutput = @(Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyChordE -Description 'split down' -Probe $hotkeyProbe 6>&1)
        # Write-Host's records carry the PSHOST tag; Write-Information's would be
        # silent in a run, where $InformationPreference is SilentlyContinue.
        $hotkeyInfo = @($hotkeyOutput | Where-Object { $_ -is [System.Management.Automation.InformationRecord] -and $_.Tags -contains 'PSHOST' } | ForEach-Object { [string] $_.MessageData })
        # `return $null` writes one $null to the pipeline; only something else counts.
        $hotkeyReturned = @($hotkeyOutput | Where-Object { $null -ne $_ -and $_ -isnot [System.Management.Automation.InformationRecord] })
        $hotkeyInfoExpected = if ($hotkeyCode -eq 0) { @() } else {
            @('interactive Win11 accessibility: the global-hotkey probe for Ctrl+Shift+E (split down) failed with error 5; going on as if no other program holds it.')
        }
        if ($hotkeyReturned.Count -ne 0 -or $script:hotkeyProbeCalls.Count -ne 1 -or
            ($hotkeyInfo -join '|') -cne ($hotkeyInfoExpected -join '|')) {
            throw "Accessibility global-hotkey check must report no conflict when the probe returns $hotkeyCode (returned '$($hotkeyReturned -join '|')', lines '$($hotkeyInfo -join '|')')."
        }
    }

    # A probe that registered the chord but could not release it (-1) stops the
    # run: the harness itself would hold the chord, and later probes would blame
    # another program.
    $script:hotkeyProbeResult = -1
    $hotkeyUnreleased = $null
    try { [void] (Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyChordE -Description 'split down' -Probe $hotkeyProbe) }
    catch { $hotkeyUnreleased = $_.Exception.Message }
    if ($hotkeyUnreleased -cne 'The global-hotkey probe for Ctrl+Shift+E (split down) registered it and could not release it, so this harness now holds it; end this run.') {
        throw "Accessibility global-hotkey check must stop when its probe cannot release the chord (got '$hotkeyUnreleased')."
    }

    # Every modifier key, generic, left and right, maps to its RegisterHotKey flag
    # on its own, and several combine.
    $script:hotkeyProbeResult = 0
    $script:hotkeyProbeCalls.Clear()
    # Pairs of a virtual key and its RegisterHotKey flag: Shift, Ctrl and Alt as
    # the generic, left and right keys, then left and right Win.
    $hotkeyModifierTable = @(
        @(0x10, 0x4), @(0xA0, 0x4), @(0xA1, 0x4),
        @(0x11, 0x2), @(0xA2, 0x2), @(0xA3, 0x2),
        @(0x12, 0x1), @(0xA4, 0x1), @(0xA5, 0x1),
        @(0x5B, 0x8), @(0x5C, 0x8)
    )
    foreach ($hotkeyModifier in $hotkeyModifierTable) {
        $script:hotkeyProbeCalls.Clear()
        [void] (Get-AccessibilityGlobalHotkeyConflict -Keys ([uint16[]] @($hotkeyModifier[0], 0x45)) -Description 'modifier map' -Probe $hotkeyProbe)
        $hotkeyExpected = '{0:X}:45' -f (0x4000 -bor $hotkeyModifier[1])
        if (($script:hotkeyProbeCalls -join ',') -ne $hotkeyExpected) {
            throw ("Accessibility global-hotkey check must map modifier key 0x{0:X2} to its flag (expected '{1}', probes '{2}')." -f $hotkeyModifier[0], $hotkeyExpected, ($script:hotkeyProbeCalls -join ','))
        }
    }
    $script:hotkeyProbeCalls.Clear()
    [void] (Get-AccessibilityGlobalHotkeyConflict -Keys ([uint16[]] @(0xA1, 0xA4, 0x5B, 0xA2, 0x50)) -Description 'modifier map' -Probe $hotkeyProbe)
    if (($script:hotkeyProbeCalls -join ',') -ne '400F:50') {
        throw "Accessibility global-hotkey check must combine every modifier flag (probes '$($script:hotkeyProbeCalls -join ',')')."
    }

    # A key without a modifier (Enter, Escape, Down) is not probed.
    $script:hotkeyProbeResult = 1409
    $script:hotkeyProbeCalls.Clear()
    foreach ($hotkeyBare in @(0x0D, 0x1B, 0x28)) {
        if ($null -ne (Get-AccessibilityGlobalHotkeyConflict -Keys ([uint16[]] @($hotkeyBare)) -Description 'bare key' -Probe $hotkeyProbe)) {
            throw 'Accessibility global-hotkey check must not report a bare key.'
        }
    }
    if ($script:hotkeyProbeCalls.Count -ne 0) {
        throw 'Accessibility global-hotkey check must not probe a key without a modifier.'
    }

    # Without -Probe, the check asks the native probe, modifiers first, and reads
    # its result: the bridge the leaf uses.
    $hotkeyBridgeCall = '[NocttyAccessibilityNative]::ProbeGlobalHotkey($Modifiers, $VirtualKey)'
    $hotkeyBridgeText = $hotkeyConflictFunctions[0].Extent.Text
    if (([regex]::Matches($hotkeyBridgeText, [regex]::Escape('[NocttyAccessibilityNative]'))).Count -ne 1 -or
        -not $hotkeyBridgeText.Contains($hotkeyBridgeCall)) {
        throw 'Accessibility global-hotkey check must reach the native probe once, through its default probe.'
    }
    if (-not ('FlagshipAccessibilityHotkeyNativeProbe' -as [type])) {
        Add-Type -TypeDefinition @'
public static class FlagshipAccessibilityHotkeyNativeProbe {
    public static System.Collections.Generic.List<string> Calls = new System.Collections.Generic.List<string>();
    public static int Result = 1409;
    public static int ProbeGlobalHotkey(uint modifiers, uint virtualKey) {
        Calls.Add(modifiers.ToString("X") + ":" + virtualKey.ToString("X"));
        return Result;
    }
}
'@
    }
    . ([scriptblock]::Create($hotkeyBridgeText.Replace('[NocttyAccessibilityNative]', '[FlagshipAccessibilityHotkeyNativeProbe]')))
    [FlagshipAccessibilityHotkeyNativeProbe]::Calls.Clear()
    [FlagshipAccessibilityHotkeyNativeProbe]::Result = 1409
    $hotkeyBridgeHeld = Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyChordE -Description 'bridge'
    [FlagshipAccessibilityHotkeyNativeProbe]::Result = 0
    $hotkeyBridgeFree = Get-AccessibilityGlobalHotkeyConflict -Keys $hotkeyChordE -Description 'bridge'
    if ($hotkeyBridgeHeld -notlike 'bridge cannot reach noctty: * has registered Ctrl+Shift+E as a global hotkey *' -or
        $null -ne $hotkeyBridgeFree -or
        ([FlagshipAccessibilityHotkeyNativeProbe]::Calls -join ',') -ne '4006:45,4006:45') {
        throw "Accessibility global-hotkey check must forward (modifiers, key) to the native probe and read 1409 as held, 0 as free (calls '$([FlagshipAccessibilityHotkeyNativeProbe]::Calls -join ',')', held '$hotkeyBridgeHeld')."
    }

    # The sender checks the very keys it sends, first, and a held chord is never sent.
    $hotkeySenderSource = $hotkeyChordFunctions[0].Extent.Text.Replace(
        '[NocttyAccessibilityNative]',
        '[FlagshipAccessibilityHotkeyChordProbe]'
    )
    . ([scriptblock]::Create($hotkeySenderSource))
    # An advanced function, so any parameter beyond these two (a `-Probe { 0 }`
    # that would read every chord as free) fails the call.
    function Get-AccessibilityGlobalHotkeyConflict {
        [CmdletBinding()]
        param([uint16[]] $Keys, [string] $Description)
        $script:hotkeySenderLog.Add("check:${Description}:$($Keys -join ',')")
        if ($script:hotkeySenderHeld) { return "held:$Description" }
        return $null
    }
    function Assert-AccessibilityInputOwner {
        param($Process, [string] $Description, [IntPtr] $ExpectedFocusedHwnd)
        $script:hotkeySenderLog.Add("owner:$Description")
    }
    if (-not $hotkeyHadSettle) { $script:ACCESSIBILITY_SETTLE_MS = 0 }
    [FlagshipAccessibilityHotkeyChordProbe]::Recorder = [Action[string]] {
        param([string] $entry)
        $script:hotkeySenderLog.Add($entry)
    }
    $hotkeyProcess = [System.Diagnostics.Process]::GetCurrentProcess()

    $script:hotkeySenderHeld = $true
    $hotkeySenderError = $null
    try { Send-AccessibilityChord -Keys $hotkeyChordE -Description 'chord under test' -Process $hotkeyProcess }
    catch { $hotkeySenderError = $_.Exception.Message }
    if ($hotkeySenderError -ne 'held:chord under test' -or ($script:hotkeySenderLog -join '|') -ne 'check:chord under test:17,16,69') {
        throw "Accessibility chord sender must stop on a held chord before checking focus or sending it (error '$hotkeySenderError', log '$($script:hotkeySenderLog -join '|')')."
    }

    $script:hotkeySenderHeld = $false
    $script:hotkeySenderLog.Clear()
    Send-AccessibilityChord -Keys $hotkeyChordE -Description 'chord under test' -Process $hotkeyProcess
    if (($script:hotkeySenderLog -join '|') -ne 'check:chord under test:17,16,69|owner:chord under test|send:17,16,69|owner:post-chord under test') {
        throw "Accessibility chord sender must check the chord, then focus, send it once, and check focus again (log '$($script:hotkeySenderLog -join '|')')."
    }
}
finally {
    [FlagshipAccessibilityHotkeyChordProbe]::Recorder = $null
    Remove-Item -LiteralPath Function:\Get-AccessibilityGlobalHotkeyConflict -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\Send-AccessibilityChord -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Function:\Assert-AccessibilityInputOwner -ErrorAction SilentlyContinue
    if (-not $hotkeyHadSettle) { Remove-Variable -Scope Script -Name ACCESSIBILITY_SETTLE_MS -ErrorAction SilentlyContinue }
    Remove-Variable -Scope Script -Name hotkeyProbeCalls, hotkeyProbeResult, hotkeySenderLog, hotkeySenderHeld -ErrorAction SilentlyContinue
}
