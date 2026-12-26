$accessibilityTokens = $null
$accessibilityErrors = $null
$accessibilityAst = [System.Management.Automation.Language.Parser]::ParseInput(
    $accessibilityHarnessText,
    [ref]$accessibilityTokens,
    [ref]$accessibilityErrors
)
$accessibilityHarnessAst = $accessibilityAst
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
function Test-AccessibilitySendOwnership($Send, $Direct = $null) {
    if ($Direct) {
        $expected = $Direct['Focus']
    } else {
        $expected = switch ($Send.Arguments[0].Extent.Text) {
            '$command' { '$ExpectedFocusedHwnd' }
            '$inactiveCommand' { '$inactiveTabHwnd' }
            '$paletteUnavailableQuery' { '$paletteQueryHwnd' }
            '$stressCommand' { '$leftPane.Hwnd' }
            '$Keys' { '$ExpectedFocusedHwnd' }
            default { return $false }
        }
    }
    $statement = $Send
    while ($statement.Parent -isnot [Management.Automation.Language.StatementBlockAst] -and
           $statement.Parent -isnot [Management.Automation.Language.NamedBlockAst]) {
        $statement = $statement.Parent
        if ($null -eq $statement) { return $false }
    }
    $block = $statement.Parent
    $index = $block.Statements.IndexOf($statement)
    if ($index -lt 0 -or $statement -isnot [Management.Automation.Language.IfStatementAst]) { return $false }
    $condition = $statement.Clauses[0].Item1.Extent.Text
    if ($Direct -and $Direct['Confirm']) {
        return ($condition -replace '\s','') -ceq ('-not[InteractiveWin11RealInput]::ForceForeground($ownerProbeHost,$true,$true)-or-not' + ($Send.Extent.Text -replace '\s',''))
    }
    if ($condition -cne ('-not ' + $Send.Extent.Text)) { return $false }
    if ($Direct -and $Direct['Recovery']) {
        return $index -eq 0 -and $block.Parent -is [Management.Automation.Language.IfStatementAst] -and
            $block.Parent.Clauses[0].Item2 -eq $block -and
            ($block.Parent.Clauses[0].Item1.Extent.Text -replace '\s','') -ceq '[NocttyAccessibilityNative]::GetForegroundWindow()-eq$Process.MainWindowHandle-and[NocttyAccessibilityNative]::FocusedWindowFor($Process.MainWindowHandle)-eq$terminalHwnd'
    }
    $distance = if ($Direct) { $Direct.Distance } else { 1 }
    $processName = if ($Direct) { $Direct.Owner } else { '$Process' }
    if ($index -lt $distance) { return $false }
    $prior = $block.Statements[$index - $distance]
    if ($prior -isnot [Management.Automation.Language.PipelineAst] -or $prior.PipelineElements.Count -ne 1) { return $false }
    $owner = $prior.PipelineElements[0]
    return $owner -is [Management.Automation.Language.CommandAst] -and
        $owner.GetCommandName() -eq 'Assert-AccessibilityInputOwner' -and
        (Get-CommandParameterArgument $owner 'Process')?.Extent?.Text -eq $processName -and
        (Get-CommandParameterArgument $owner 'ExpectedFocusedHwnd')?.Extent?.Text -eq $expected
}
$textSends = @(Get-NamedMemberExpressions -Ast $accessibilityHarnessAst -Name SendUnicodeText -InvocationOnly)
$chordHelper = @(Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name Send-AccessibilityChord)
if ($chordHelper.Count -ne 1) { throw 'Missing the chord input ownership helper.' }
$chordSends = @(Get-NamedMemberExpressions -Ast $chordHelper[0].Body -Name SendChord -InvocationOnly)
if ($textSends.Count -ne 5 -or $chordSends.Count -ne 1) { throw 'Unexpected accessibility input ownership sites.' }
foreach ($send in $textSends + $chordSends) {
    if (-not (Test-AccessibilitySendOwnership $send)) { throw "Missing input ownership check at line $($send.Extent.StartLineNumber)." }
    foreach ($guard in '', 'Assert-AccessibilityInputOwner -Process $Process -ExpectedFocusedHwnd 0;', 'Assert-AccessibilityInputOwner -Process $Process;') {
        $unguarded = [scriptblock]::Create('if ($true) { ' + $guard + ' if (-not ' + $send.Extent.Text + ') { throw } }').Ast
        $call = @(Get-NamedMemberExpressions -Ast $unguarded -Name $send.Member.Value -InvocationOnly)
        if (Test-AccessibilitySendOwnership $call[0]) { throw 'A send without its required focus passed the ownership check.' }
    }
}
function Test-OutputMarkerOwnership($Body) {
    $owners = @(Get-NamedCommands -Ast $Body -Name 'Assert-AccessibilityInputOwner')
    $sends = @(Get-NamedMemberExpressions -Ast $Body -Name 'SendUnicodeText' -InvocationOnly)
    $enter = @(Get-NamedCommands -Ast $Body -Name 'Send-AccessibilityChord')
    # Cold first-read also checks ownership later, before triggering output.
    if ($owners.Count -lt 2 -or $sends.Count -ne 1 -or $enter.Count -ne 1) { return $false }
    foreach ($owner in $owners + $enter) {
        if ((Get-CommandParameterArgument $owner 'Process').Extent.Text -cne '$Process' -or
            (Get-CommandParameterArgument $owner 'ExpectedFocusedHwnd').Extent.Text -cne '$ExpectedFocusedHwnd') { return $false }
    }
    # The first assertion must run unconditionally in the same block as
    # the send. A second assertion after sending cannot guard the text.
    $statements = $owners[0].Parent.Parent.Statements
    $at = $statements.IndexOf($owners[0].Parent)
    return $at -ge 0 -and $at + 1 -lt $statements.Count -and
        $statements.IndexOf($owners[1].Parent) -gt $at -and $statements.IndexOf($enter[0].Parent) -gt $at -and
        $statements[$at + 1] -is [Management.Automation.Language.IfStatementAst] -and
        $statements[$at + 1].Clauses[0].Item1.Extent.Text -ceq '-not [NocttyAccessibilityNative]::SendUnicodeText($command)' -and
        $sends[0].Extent.EndOffset -lt $owners[1].Extent.StartOffset -and
        $owners[1].Extent.EndOffset -lt $enter[0].Extent.StartOffset
}
foreach ($helper in 'Send-AccessibilityOutputMarker', 'Invoke-AccessibilityColdFirstReadAttempt') {
    $markers = @(Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name $helper)
    if ($markers.Count -ne 1) { throw "Expected exactly one $helper." }
    $body = $markers[0].Body
    Assert-NoUnreachableStatements -Ast $body -Context $helper
    if (-not (Test-OutputMarkerOwnership $body)) { throw "$helper must check the process and focused pane before text and again before Enter." }
    $markerText = $markers[0].Extent.Text
    $markerGuard = @(Get-NamedCommands -Ast $body -Name 'Assert-AccessibilityInputOwner')[0].Extent.Text
    foreach ($mutation in @(
        $markerText.Replace($markerGuard, '').Replace('$sendInputRequested =', $markerGuard + [Environment]::NewLine + '        $sendInputRequested =')
        $markerText.Replace($markerGuard, $markerGuard.Replace('-Process $Process', '-Process $other'))
        $markerText.Replace($markerGuard, $markerGuard.Replace('-ExpectedFocusedHwnd $ExpectedFocusedHwnd', '-ExpectedFocusedHwnd 0'))
    )) {
        if (Test-OutputMarkerOwnership ([scriptblock]::Create($mutation).Ast)) { throw "$helper accepted a late or misdirected ownership check." }
    }
}

# Both success paths (retry loop and final read) must check both PIDs and
# the requested focus. An early return cannot bypass either comparison.
$inputOwner = @(Get-NamedFunctionDefinitions -Ast $accessibilityHarnessAst -Name 'Assert-AccessibilityInputOwner')
$ownershipCondition = '$foregroundHwnd -eq $Process.MainWindowHandle -and $foregroundOwner -eq [uint32]$Process.Id -and $focusedHwnd -ne [IntPtr]::Zero -and $focusedOwner -eq [uint32]$Process.Id -and ($ExpectedFocusedHwnd -eq [IntPtr]::Zero -or $focusedHwnd -eq $ExpectedFocusedHwnd)'
if ($inputOwner.Count -ne 1) { throw 'Missing the unique input ownership check.' }
$ownerReturns = @($inputOwner[0].Body.FindAll({ param($n) $n -is [Management.Automation.Language.ReturnStatementAst] }, $true))
if ($ownerReturns.Count -ne 2 -or $inputOwner[0].Body.EndBlock.Statements[-1] -isnot [Management.Automation.Language.ThrowStatementAst]) { throw 'Input ownership must fail closed.' }
foreach ($success in $ownerReturns) {
    $condition = $success.Parent.Parent.Clauses[0]
    if ($success.Parent -ne $condition.Item2 -or ($condition.Item1.Extent.Text -replace '\s+', ' ') -cne $ownershipCondition) { throw 'Input ownership must prove foreground and focused PIDs and the focused window.' }
}

Invoke-ContractTable -Contracts @(
    @{
        File = $win32Settings
        Pattern = '(?i)MessageBoxW|MB_YESNOCANCEL|MB_DEFBUTTON3'
        Kind = 'WorkflowAbsent'
        Description = 'settings dirty close never falls back to an inaccessible modal message box'
    }
)
if ($accessibilityHarnessText -notmatch 'failed to remove terminal TextChanged handler') {
    throw 'Accessibility input ownership and UIA cleanup must remain exact and fail closed.'
}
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

$timeoutFunctions = @($resolutionSourceAsts[0].Ast.FindAll({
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
# In source order. Lifecycle and idle-soak check terminal handles between
# the owner assertion and Ctrl+Comma. Recovery and close guard the send inline.
$directOwners = @(
    @{ Recovery=$true }
    @{ Owner='$process'; Distance=1; Focus='$themeDiagnosticTerminalHwnd' }
    @{ Owner='$process'; Distance=4 }
    @{ Owner='$ownerProbeProcess'; Distance=1 }
    @{ Confirm=$true }
    @{ Owner='$process'; Distance=3 }
    @{ Owner='$process'; Distance=1 }
)
if ($hotkeyDirectSends.Count -ne $directOwners.Count) { throw 'Unexpected accessibility direct chord sites.' }
for ($i = 0; $i -lt $directOwners.Count; $i++) {
    if (-not (Test-AccessibilitySendOwnership $hotkeyDirectSends[$i] $directOwners[$i])) {
        throw "Missing direct chord ownership check at line $($hotkeyDirectSends[$i].Extent.StartLineNumber)."
    }
}
foreach ($hotkeyDirect in $hotkeyDirectSends) {
    $hotkeyDirectText = if ($hotkeyDirect.Arguments.Count -eq 1) { $hotkeyDirect.Arguments[0].Extent.Text } else { '' }
    $hotkeyDirectKeys = @([regex]::Matches($hotkeyDirectText, '0x[0-9A-Fa-f]+') | ForEach-Object { [Convert]::ToInt32($_.Value.Substring(2), 16) })
    $hotkeyDirectBare = $hotkeyDirectText -match '^@\(\s*\[uint16\]0x[0-9A-Fa-f]+\s*\)$' -and
        $hotkeyDirectKeys[0] -notin @(0x10, 0xA0, 0xA1, 0x11, 0xA2, 0xA3, 0x12, 0xA4, 0xA5, 0x5B, 0x5C)
    if (-not $hotkeyDirectBare -and $hotkeyDirectText -cne '@([uint16]0x11, [uint16]0xBC)') {
        throw "Accessibility evidence must send a modifier chord through Send-AccessibilityChord, which checks it, not with SendChord directly ($hotkeyDirectText at line $($hotkeyDirect.Extent.StartLineNumber)); only Ctrl+Comma, checked up front, may go direct."
    }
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
$script:hotkeySenderLog = [Collections.Generic.List[string]]::new()
$script:hotkeySenderHeld = $false
$hotkeyHadSettle = $null -ne (Get-Variable -Scope Script -Name ACCESSIBILITY_SETTLE_MS -ErrorAction SilentlyContinue)
try {
    $hotkeyChordE = [uint16[]] @(0x11, 0x10, 0x45)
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
    Remove-Variable -Scope Script -Name hotkeySenderLog, hotkeySenderHeld -ErrorAction SilentlyContinue
}
