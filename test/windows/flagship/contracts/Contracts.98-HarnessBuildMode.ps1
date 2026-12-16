# The build mode four harnesses read from a copy's own `+version` before they launch it:
# test/windows/interactive-win11-soak.ps1, hidden-win11-working-set.ps1, hidden-win11-pkg23-ctrl-click.ps1 and
# bench-frame-pacing.ps1, each through its own Get-VersionBuildMode. Zig 0.15 prints the std.builtin.OptimizeMode name
# (`.ReleaseFast`); Zig 0.17.1 prints the std.lang.Optimize tag (`.fast`), which the 0.15-only pattern refused
# (test-harnesses.md, 2026-12-06 HARNESS-BUILD-MODE-017). Pinned here, with no noctty started, each function run in a
# fresh runspace: each harness reads the mode through that one function; it maps the lines real copies printed to the
# canonical name and refuses every other spelling; the harness's own compare, run on its answer, launches the copy its
# slot expects and refuses another. A function with two map entries swapped, a substring match, a case-blind match or a
# release_* spelling, and a compare that ignores the copy's mode, each fail the check.
$hbmFragment = $script:CurrentContractFragment

function Add-HbmFailure([string] $Description, [string] $Detail) {
    Add-ContractFailure -Description $Description -SourceFragment $hbmFragment -Detail $Detail
}

# The lines are as captured from each copy's `+version` (1B.11), except where Source says they were read from std's
# source. Mode is the canonical name, or $null for a spelling the harness refuses.
$hbmCases = @(
    @{ Line = '  - build mode    : .fast'; Mode = 'ReleaseFast'; Source = 'T-RF, the 0.17.1 ReleaseFast package' }
    @{ Line = '  - build mode    : .safe'; Mode = 'ReleaseSafe'; Source = 'T-RS, the 0.17.1 ReleaseSafe package' }
    @{ Line = '  - build mode    : .debug'; Mode = 'Debug'; Source = 'the 0.17.1 Debug measurement build' }
    @{ Line = '  - build mode    : .ReleaseFast'; Mode = 'ReleaseFast'; Source = 'M-RF, the 0.15.2 ReleaseFast package' }
    @{ Line = '  - build mode    : .small'; Mode = 'ReleaseSmall'; Source = 'read from std''s source (0.17.1 lib/std/lang.zig, Optimize)' }
    @{ Line = '  - build mode    : .Debug'; Mode = 'Debug'; Source = 'read from std''s source (0.15.2 lib/std/builtin.zig, OptimizeMode)' }
    @{ Line = '  - build mode    : .ReleaseSafe'; Mode = 'ReleaseSafe'; Source = 'read from std''s source (0.15.2 lib/std/builtin.zig, OptimizeMode)' }
    @{ Line = '  - build mode    : .ReleaseSmall'; Mode = 'ReleaseSmall'; Source = 'read from std''s source (0.15.2 lib/std/builtin.zig, OptimizeMode)' }
    @{ Line = '  - build mode    : .unsafe'; Mode = $null; Source = 'a token that ends in a mode' }
    @{ Line = '  - build mode    : .faster'; Mode = $null; Source = 'a token that starts with a mode' }
    @{ Line = '  - build mode    : .Fast'; Mode = $null; Source = 'a mode in another case' }
    @{ Line = '  - build mode    : .release_fast'; Mode = $null; Source = 'a release_* spelling' }
    @{ Line = '  - build mode    : .ReleaseFast (fast)'; Mode = $null; Source = 'text after the mode' }
    @{ Line = '  - build mode    : '; Mode = $null; Source = 'no mode' }
    @{ Line = '  - platform      : .windows'; Mode = $null; Source = 'no build mode line' }
)

# Each case is read alone and inside the lines around it in a copy's `+version`, with LF and with CRLF line ends.
function Get-HbmTexts([string] $Line) {
    $lines = @('noctty 1.4.0-dev+windows', '', 'Version', '  - version: 1.4.0-dev+windows', '  - channel: tip', 'Build Config', '  - Zig version   : 0.17.1', $Line, '  - platform      : .windows', '  - architecture  : x64', '')
    return @($Line, ($lines -join "`n"), ($lines -join "`r`n"))
}

# Each slot is a copy's captured line, the mode the harness is asked for, and what its own compare must do. The first
# rows are the builds the harness runs on; the last is the wrong-mode control (a Debug copy where ReleaseFast is
# expected, or for PKG-23, whose compare names Debug itself, a ReleaseFast copy).
$hbmHarnesses = @(
    @{ Name = 'interactive-win11-soak.ps1'; Slots = @(
        @('  - build mode    : .fast', 'ReleaseFast', 'launched'), @('  - build mode    : .safe', 'ReleaseSafe', 'launched'),
        @('  - build mode    : .ReleaseFast', 'ReleaseFast', 'launched'), @('  - build mode    : .fast', 'ReleaseSafe', 'refused'),
        @('  - build mode    : .debug', 'ReleaseFast', 'refused')) }
    @{ Name = 'hidden-win11-working-set.ps1'; Slots = @(
        @('  - build mode    : .fast', 'ReleaseFast', 'launched'), @('  - build mode    : .ReleaseFast', 'ReleaseFast', 'launched'),
        @('  - build mode    : .debug', 'ReleaseFast', 'refused')) }
    @{ Name = 'hidden-win11-pkg23-ctrl-click.ps1'; Slots = @(
        @('  - build mode    : .debug', 'Debug', 'launched'), @('  - build mode    : .fast', 'Debug', 'refused'),
        @('  - build mode    : .ReleaseFast', 'Debug', 'refused')) }
    @{ Name = 'bench-frame-pacing.ps1'; Slots = @(
        @('  - build mode    : .debug', 'Debug', 'launched'), @('  - build mode    : .fast', 'ReleaseFast', 'launched'),
        @('  - build mode    : .debug', 'ReleaseFast', 'refused')) }
)

# The function's answer for each text, '<none>' for $null.
$hbmReadModes = {
    param([string] $Function, [string[]] $Texts)
    . ([scriptblock]::Create($Function))
    foreach ($text in $Texts) {
        $mode = Get-VersionBuildMode $text
        if ($null -eq $mode) { '<none>' } else { [string]$mode }
    }
}

# The harness's own compare on the function's answer: 'refused' when its condition holds. -IgnoreMode hands the compare
# the expected mode instead, as a harness that never read the copy's would.
$hbmRunSlot = {
    param([string] $Function, [string] $Condition, [string] $Line, [string] $Expected, [bool] $IgnoreMode)
    . ([scriptblock]::Create($Function))
    $mode = if ($IgnoreMode) { $Expected } else { Get-VersionBuildMode $Line }
    $harness = @{ BuildMode = $mode }; $record = @{ BuildMode = $mode }; $buildMode = $mode
    $build = @{ Optimize = $Expected }; $ExpectedBuildMode = $Expected
    if (& ([scriptblock]::Create($Condition))) { 'refused' } else { 'launched' }
}

# The cases a function gets wrong, as text; none for a function that reads every case right.
function Get-HbmMisreadings([string] $Function, [string] $Label) {
    $texts = [Collections.Generic.List[string]]::new()
    $expected = [Collections.Generic.List[string]]::new()
    foreach ($case in $hbmCases) {
        foreach ($text in (Get-HbmTexts $case.Line)) {
            $texts.Add($text)
            $expected.Add($(if ($null -eq $case.Mode) { '<none>' } else { $case.Mode }))
        }
    }
    $got = @(Invoke-ContractScriptWithDeadline -Script $hbmReadModes -Arguments @($Function, [string[]]$texts.ToArray()) -HangMessage "Get-VersionBuildMode hung ($Label).")
    if ($got.Count -ne $texts.Count) { return @("$($got.Count) answers for $($texts.Count) texts") }
    $wrong = @()
    for ($i = 0; $i -lt $texts.Count; $i++) {
        if ($got[$i] -cne $expected[$i]) { $wrong += "'$($hbmCases[[Math]::Floor($i / 3)].Line)' read as $($got[$i]), not $($expected[$i])" }
    }
    return $wrong
}

# The slots whose compare does not do what the row says.
function Get-HbmSlotErrors([string] $Function, [string] $Condition, [object[]] $Slots, [bool] $IgnoreMode, [string] $Label) {
    $wrong = @()
    foreach ($slot in $Slots) {
        $got = @(Invoke-ContractScriptWithDeadline -Script $hbmRunSlot -Arguments @($Function, $Condition, $slot[0], $slot[1], $IgnoreMode) -HangMessage "The build mode compare hung ($Label).")
        if ($got.Count -ne 1 -or $got[0] -cne $slot[2]) { $wrong += "'$($slot[0])' where $($slot[1]) is expected: $($got -join ','), not $($slot[2])" }
    }
    return $wrong
}

# The text with each Old replaced once by its New, or $null when an Old is not there.
function Get-HbmMutated([string] $Text, [object[]] $Edits) {
    foreach ($edit in $Edits) {
        $at = $Text.IndexOf($edit[0], [StringComparison]::Ordinal)
        if ($at -lt 0) { return $null }
        $Text = $Text.Substring(0, $at) + $edit[1] + $Text.Substring($at + $edit[0].Length)
    }
    return $Text
}

$hbmMutations = @(
    @{ Name = 'two map entries swapped'; Edits = @(
        @("'safe' { return 'ReleaseSafe' }", "'safe' { return 'ReleaseFast' }"),
        @("'fast' { return 'ReleaseFast' }", "'fast' { return 'ReleaseSafe' }")) }
    @{ Name = 'a mode found inside a longer token'; Edits = @(, @('switch -CaseSensitive (', 'switch -CaseSensitive -Regex (')) }
    @{ Name = 'a case-blind map'; Edits = @(, @('switch -CaseSensitive (', 'switch (')) }
    @{ Name = 'a release_* spelling accepted'; Edits = @(, @("'fast' { return 'ReleaseFast' }", "'fast' { return 'ReleaseFast' }`n        'release_fast' { return 'ReleaseFast' }")) }
)

$hbmDefinitions = @{}
$hbmSlotCount = 0
$hbmControlsRefused = 0
$hbmControlsRun = 0
foreach ($entry in $hbmHarnesses) {
    $label = $entry.Name
    $path = Join-Path $repoRoot "test\windows\$label"
    $raw = Get-Content -LiteralPath $path -Raw
    $ast = [Management.Automation.Language.Parser]::ParseInput($raw, [ref]$null, [ref]$null)

    # One definition, one call, and no other build mode pattern in the code.
    $definitions = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Get-VersionBuildMode' }, $true))
    $calls = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Get-VersionBuildMode' }, $true))
    $patterns = [regex]::Matches((Remove-PowerShellComments $raw), [regex]::Escape('build mode\s*:')).Count
    if ($definitions.Count -ne 1 -or $calls.Count -ne 1 -or $patterns -ne 1) {
        Add-HbmFailure "${label}: reads the build mode through one Get-VersionBuildMode" "$($definitions.Count) definitions, $($calls.Count) calls, $patterns build mode patterns"
        continue
    }
    $function = $definitions[0].Extent.Text
    $hbmDefinitions[$label] = $function

    # The map, then each control: every mutant must misread at least one case.
    try {
        $wrong = @(Get-HbmMisreadings $function $label)
        if ($wrong.Count -gt 0) { Add-HbmFailure "${label}: Get-VersionBuildMode maps each spelling to its canonical name and refuses the rest" ($wrong -join '; ') }
        foreach ($mutation in $hbmMutations) {
            $mutant = Get-HbmMutated $function $mutation.Edits
            if ($null -eq $mutant) { Add-HbmFailure "${label}: the control '$($mutation.Name)'" 'Its target is not in Get-VersionBuildMode.'; continue }
            $hbmControlsRun++
            if (@(Get-HbmMisreadings $mutant "$label, $($mutation.Name)").Count -eq 0) {
                Add-HbmFailure "${label}: the check refuses '$($mutation.Name)'" 'The mutant reads every case right.'
            } else { $hbmControlsRefused++ }
        }
    } catch { Add-HbmFailure "${label}: Get-VersionBuildMode runs" $_.Exception.Message }

    # The harness's compare before its launch: the one if on the build mode that returns.
    $compares = @($ast.FindAll({ param($node)
        $node -is [Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -match 'BuildMode' -and $node.Clauses[0].Item1.Extent.Text -cmatch "ExpectedBuildMode|'Debug'" -and
            $node.Clauses[0].Item2.Extent.Text -match '\breturn\b' }, $true))
    if ($compares.Count -ne 1) { Add-HbmFailure "${label}: one build mode compare stops the launch" "$($compares.Count) found"; continue }
    $condition = $compares[0].Clauses[0].Item1.Extent.Text
    try {
        $wrong = @(Get-HbmSlotErrors $function $condition $entry.Slots $false $label)
        if ($wrong.Count -gt 0) { Add-HbmFailure "${label}: its compare launches the build its slot expects and refuses another" ($wrong -join '; ') }
        $hbmSlotCount += $entry.Slots.Count
        $hbmControlsRun++
        if (@(Get-HbmSlotErrors $function $condition $entry.Slots $true "$label, mode ignored").Count -eq 0) {
            Add-HbmFailure "${label}: the slot check refuses a compare that ignores the copy's mode" 'Every slot passed.'
        } else { $hbmControlsRefused++ }
    } catch { Add-HbmFailure "${label}: the build mode compare runs" $_.Exception.Message }
}

# The four harnesses carry the same function, so a fix to one is a fix to all.
if (@($hbmDefinitions.Values | Sort-Object -Unique -CaseSensitive).Count -gt 1) {
    Add-HbmFailure 'the four harnesses define the same Get-VersionBuildMode' 'They differ.'
}
Write-Host "Harness build mode contract: $($hbmDefinitions.Count) harnesses, $($hbmCases.Count) spellings each read alone and in +version text (LF and CRLF), $hbmSlotCount slot compares, $hbmControlsRefused/$hbmControlsRun controls refused"
