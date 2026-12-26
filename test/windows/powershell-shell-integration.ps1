param(
    [string]$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path,
    [string]$UncPath = ''
)

. (Join-Path $PSScriptRoot '..\..\scripts\windows-harness-history.ps1')
$windowsHarnessHistoryGuard = Start-WindowsHarnessHistoryGuard -Harness 'powershell-shell-integration.ps1'
try {


$ErrorActionPreference = 'Stop'
$script:AssertionCount = 0

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )
    if (-not $Condition) {
        throw $Message
    }
    $script:AssertionCount++
}

function ConvertTo-PowerShellLiteralContent {
    param([string]$Value)
    $escaped = $Value.Replace("'", "''")
    foreach ($point in 0x2018..0x201B) {
        $quote = [string][char]$point
        $escaped = $escaped.Replace($quote, $quote + $quote)
    }
    return $escaped
}

$script:OriginalPrompt = $function:global:prompt
$script:OriginalOut = [Console]::Out
$script:OriginalFeatures = $env:GHOSTTY_SHELL_FEATURES
# PSReadLine is not auto-loaded in a non-interactive host, so this is $null
# until the history-handler section below imports the module itself.
$script:PSReadLineImported = $false
$script:OriginalAddToHistoryHandler = $null
$script:OriginalHistoryOptions = $null
$script:IntegrationPath = Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1'
$script:TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("noctty-ps-si-" + [guid]::NewGuid().ToString('n'))

# APPDATA does not redirect PSReadLine history: point this host's history at the scratch folder
# and stop it saving. The options it had first are kept, so cleanup can put them back.
function Disable-ParentPSReadLineHistory {
    if ($null -eq $script:OriginalHistoryOptions) {
        $options = Get-PSReadLineOption
        $script:OriginalHistoryOptions = @{
            HistorySavePath = $options.HistorySavePath
            HistorySaveStyle = $options.HistorySaveStyle
        }
    }
    Set-PSReadLineOption -HistorySaveStyle SaveNothing
    Set-PSReadLineOption -HistorySavePath (Join-Path $script:TempDir 'parent-history.txt')
}

try {
    New-Item -ItemType Directory -Force -Path $script:TempDir | Out-Null
    # Isolate an already loaded module too, so invoking this harness from an
    # interactive host is safe.
    if (Get-Module PSReadLine) { Disable-ParentPSReadLineHistory }
    $specialDir = Join-Path $script:TempDir 'a b#c%d&e+f'
    New-Item -ItemType Directory -Force -Path $specialDir | Out-Null
    Push-Location $specialDir

    # Deliberately NOT 'PS> ': that is the string PowerShell's built-in prompt
    # produces when our wrapper throws, so a fixture spelled that way cannot
    # tell "the user's prompt was preserved" apart from "the user's prompt was
    # lost and PowerShell fell back" (issue #231).
    function global:prompt { 'NOCTTYPROBE> ' }

    # The UTF-8 console decision must never travel in the child environment.
    # A PowerShell profile runs before noctty's injected -Command, so an
    # environment variable would already have leaked to anything the profile
    # spawned by the time this script could clear it.
    $integrationSource = Get-Content -LiteralPath $script:IntegrationPath -Raw
    Assert-True (-not ($integrationSource -match 'env:GHOSTTY_UTF8_CONSOLE')) "UTF-8 console decision must not travel through a child environment variable"
    Assert-True ($integrationSource -match '__ghostty_utf8_console') "UTF-8 console decision must be read from the injected launch variable"

    # Dot-sourcing without the launch variable set is the manual-integration
    # path: Get-Variable must resolve to nothing instead of erroring.
    . $script:IntegrationPath
    Assert-True ($null -eq (Get-Variable -Name '__ghostty_utf8_console' -ValueOnly -ErrorAction SilentlyContinue)) "Manual dot-sourcing must not define the launch variable"

    $cwdUri = __ghostty_encode_cwd_uri
    Assert-True ($cwdUri.StartsWith('file://')) "OSC 7 cwd URI must include file:// scheme"
    foreach ($encoded in @('%20', '%23', '%25', '%26', '%2B')) {
        Assert-True ($cwdUri.Contains($encoded)) "OSC 7 cwd URI missing encoded segment token $encoded in $cwdUri"
    }

    $encodedCommand = __ghostty_encode_osc133_value "Get-ChildItem 'a;b'"
    Assert-True ($encodedCommand -eq 'Get-ChildItem%20%27a%3Bb%27') "OSC 133 command metadata was not URL encoded: $encodedCommand"

    $env:GHOSTTY_SHELL_FEATURES = 'ssh-env, ssh-terminfo'
    Assert-True (__ghostty_has_feature 'ssh-env') "ssh-env feature was not detected"
    Assert-True (__ghostty_has_feature 'ssh-terminfo') "ssh-terminfo feature with whitespace was not detected"
    Assert-True (__ghostty_has_feature_prefix 'ssh-') "ssh-* feature prefix was not detected"

    $cachedProbe = { param([string]$Target) return ($Target -eq 'alice@example.com') }
    $cachedInvocation = __ghostty_build_ssh_invocation `
        -Arguments @('example-alias') `
        -ConfigLines @('user alice', 'hostname example.com') `
        -CacheProbe $cachedProbe
    Assert-True ($cachedInvocation.Term -eq 'xterm-ghostty') "Cached SSH terminfo target should use xterm-ghostty"
    Assert-True (($cachedInvocation.Options -join '|') -eq '-o|SendEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION') "ssh-env did not add SendEnv options"
    Assert-True (($cachedInvocation.Arguments -join '|') -eq 'example-alias') "SSH positional arguments changed"

    $uncachedInvocation = __ghostty_build_ssh_invocation `
        -Arguments @('uncached') `
        -ConfigLines @('user bob', 'hostname example.net') `
        -CacheProbe $cachedProbe
    Assert-True ($uncachedInvocation.Term -eq 'xterm-256color') "Uncached SSH terminfo target should fall back to xterm-256color"

    # A port other than 22 can be another machine, so it is part of the target.
    foreach ($case in @(
        @('example.com', '22', 'alice@example.com'),
        @('example.com', '2222', 'alice@example.com:2222'),
        @('2001:db8::1', '2222', 'alice@[2001:db8::1]:2222')
    )) {
        $sshTarget = (__ghostty_ssh_target_from_config @('user alice', "hostname $($case[0])", "port $($case[1])")).Target
        Assert-True ($sshTarget -eq $case[2]) "SSH cache target for $($case[0]) port $($case[1]) was $sshTarget"
    }
    foreach ($case in @(
        @('example.com', '', 'example.com:22'),
        @('example.com', '22', 'example.com:22'),
        @('example.com', '2222', 'example.com:2222'),
        @('2001:db8::1', '', '[2001:db8::1]:22'),
        @('2001:db8::1', '2222', '[2001:db8::1]:2222')
    )) {
        $lines = @("hostname $($case[0])")
        if ($case[1]) { $lines += "port $($case[1])" }
        $sshTarget = (__ghostty_ssh_target_from_config $lines).Target
        Assert-True ($sshTarget -eq $case[2]) "Userless SSH cache target for $($case[0]) was $sshTarget"
    }

    $env:GHOSTTY_SHELL_FEATURES = ''
    $plainInvocation = __ghostty_build_ssh_invocation `
        -Arguments @('plain') `
        -ConfigLines @('hostname example.org') `
        -CacheProbe $cachedProbe
    Assert-True ($plainInvocation.Term -eq 'xterm-256color') "Plain SSH invocation should use xterm-256color"
    Assert-True ($plainInvocation.Options.Count -eq 0) "Plain SSH invocation should not add options"

    $fakeSsh = Join-Path $script:TempDir 'fake-ssh.cmd'
    $fakeCapture = Join-Path $script:TempDir 'fake-ssh.txt'
    Set-Content -LiteralPath $fakeSsh -Encoding ASCII -Value @(
        '@echo off',
        '(',
        'echo TERM=%TERM%',
        'echo COLORTERM=%COLORTERM%',
        'echo ARGS=%*',
        ') > "%FAKE_SSH_CAPTURE%"',
        'exit /b 0'
    )

    $script:FakeSsh = $fakeSsh
    $env:FAKE_SSH_CAPTURE = $fakeCapture
    $env:GHOSTTY_SHELL_FEATURES = 'ssh-env'
    . (Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1')
    $installedSsh = Get-Command ssh -CommandType Function -ErrorAction SilentlyContinue
    Assert-True ($null -ne $installedSsh) "ssh wrapper was not installed"
    # The marker is what lets a re-source tell our wrapper apart from a
    # user-defined `ssh`; without it the removal below is a no-op and the
    # wrapper would stack.
    Assert-True (([string]$installedSsh.ScriptBlock).Contains('__ghostty_ssh_wrapper_marker')) "ssh wrapper is missing the ownership marker"
    Assert-True ([bool]$Global:__ghostty_ssh_wrapper_installed) "ssh wrapper install flag was not set"
    Assert-True (__ghostty_ssh_wrapper_is_ours) "__ghostty_ssh_wrapper_is_ours did not recognise our own wrapper"

    # Re-sourcing with the feature still on must REPLACE our wrapper, not
    # stack a second one on top of it.
    $errorsBeforeResource = $Error.Count
    . (Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1')
    Assert-True ($Error.Count -eq $errorsBeforeResource) "Re-sourcing the integration script pushed records into `$Error"
    Assert-True (@(Get-Command ssh -CommandType Function -ErrorAction SilentlyContinue).Count -eq 1) "Re-sourcing stacked more than one ssh wrapper"
    Assert-True (__ghostty_ssh_wrapper_is_ours) "Re-sourced ssh wrapper lost the ownership marker"

    function __ghostty_find_command_application {
        param([string[]]$Names)
        return $script:FakeSsh
    }

    $env:TERM = 'original-term'
    $env:COLORTERM = 'original-color'
    ssh 'example.com' '-p' '22'
    Assert-True ($env:TERM -eq 'original-term') "ssh wrapper did not restore TERM"
    Assert-True ($env:COLORTERM -eq 'original-color') "ssh wrapper did not restore COLORTERM"
    $fakeOutput = Get-Content -LiteralPath $fakeCapture -Raw
    Assert-True ($fakeOutput.Contains('TERM=xterm-256color')) "ssh wrapper did not set TERM for child process"
    Assert-True ($fakeOutput.Contains('COLORTERM=truecolor')) "ssh-env wrapper did not set COLORTERM for child process"
    Assert-True ($fakeOutput.Contains('ARGS=-o "SendEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION" example.com -p 22')) "ssh wrapper argv was not forwarded correctly: $fakeOutput"

    # Unquoted flags go through PowerShell's binder; quoted flags above do not.
    ssh -i k -p 22 -o A=b -E log -v -A host
    $fakeOutput = Get-Content -LiteralPath $fakeCapture -Raw
    Assert-True ($fakeOutput.Contains('ARGS=-o "SendEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION" -i k -p 22 -o A=b -E log -v -A host')) "ssh swallowed or rebound native flags: $fakeOutput"
    ssh -V
    $fakeOutput = Get-Content -LiteralPath $fakeCapture -Raw
    Assert-True ($fakeOutput.Contains('ARGS=-V')) "ssh -V did not forward the version flag unchanged: $fakeOutput"
    ssh host -V
    $fakeOutput = Get-Content -LiteralPath $fakeCapture -Raw
    Assert-True ($fakeOutput.Contains('ARGS=-o "SendEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION" host -V')) "A remote command's -V incorrectly bypassed SSH integration: $fakeOutput"
    ssh
    $fakeOutput = Get-Content -LiteralPath $fakeCapture -Raw
    Assert-True ($fakeOutput.Contains("ARGS=`r`n") -or $fakeOutput.Contains("ARGS=`n")) "Bare ssh added arguments: $fakeOutput"

    Remove-Item Env:TERM -ErrorAction SilentlyContinue
    Remove-Item Env:COLORTERM -ErrorAction SilentlyContinue
    ssh 'example.org'
    Assert-True (-not (Test-Path Env:TERM)) "ssh wrapper did not remove TERM after child process"
    Assert-True (-not (Test-Path Env:COLORTERM)) "ssh wrapper did not remove COLORTERM after child process"

    $env:GHOSTTY_SHELL_FEATURES = ''
    . (Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1')
    Assert-True ($null -eq (Get-Command ssh -CommandType Function -ErrorAction SilentlyContinue)) "ssh wrapper was not removed when ssh features were disabled"

    # ── The prompt: D / OSC 7 / A written directly, B in the returned text ─
    #
    # The host draws the string `prompt` returns only AFTER it returns, so a
    # B written directly lands ahead of the whole visible prompt and the
    # terminal records the prompt's cells as input. B rides at the end of the
    # returned string instead.
    function Invoke-TestPrompt {
        # Returns what the host would draw, and what went straight to the
        # console while it ran.
        $capture = [System.IO.StringWriter]::new()
        [Console]::SetOut($capture)
        try {
            $text = prompt
        } finally {
            [Console]::Out.Flush()
            [Console]::SetOut($script:OriginalOut)
        }
        return [pscustomobject]@{ Text = $text; Osc = $capture.ToString() }
    }
    $B = "$([char]27)]133;B$([char]7)"
    $A = "]133;A;cl=line;aid=$PID;redraw=0"
    $modeReset = "$([char]27)[<99u$([char]27)[>4;0m$([char]27)[?5522l"

    $drawn = Invoke-TestPrompt
    # A generated function, not an alias: `Get-Command prompt` stays a
    # Function as about_Prompts documents, and PSReadLine sees a prompt that
    # calls a command, so it derives no PromptText to repaint after B.
    Assert-True ((Get-Command prompt).CommandType -eq 'Function') "prompt is not a function: $((Get-Command prompt).CommandType)"
    Assert-True (__ghostty_prompt_is_ours $function:global:prompt) "The integration did not wrap the prompt"
    Assert-True ($drawn.Osc.Contains("]133;D;0;aid=$PID")) "Prompt output missing OSC 133 D aid metadata"
    Assert-True ($drawn.Osc.Contains(']7;file://')) "Prompt output missing OSC 7 cwd"
    Assert-True ($drawn.Osc.Contains($A)) "Prompt output missing OSC 133 A prompt metadata (redraw=0)"
    Assert-True ($drawn.Osc.Contains("$modeReset$([char]27)$A")) "Prompt did not reset Kitty keys, modifyOtherKeys and Kitty paste events before A"
    Assert-True (-not $drawn.Osc.Contains(']133;B')) "OSC 133 B was written directly, ahead of the prompt text: $($drawn.Osc -replace [char]27, '<ESC>')"
    Assert-True ($drawn.Text -ceq "NOCTTYPROBE> $B") "The returned prompt is not the user's text followed by B: $($drawn.Text -replace [char]27, '<ESC>')"

    $unsupportedLocations = @('HKCU:\Software', 'Env:\')
    if ($UncPath) { $unsupportedLocations += $UncPath }
    New-PSDrive -Name NocttyProbe -PSProvider FileSystem -Root $specialDir | Out-Null
    try {
        Push-Location 'NocttyProbe:\'
        Assert-True ((__ghostty_encode_cwd_uri).TrimEnd('/') -ceq $cwdUri.TrimEnd('/')) "A filesystem PSDrive emitted its logical drive name rather than the native cwd"
        Pop-Location
        foreach ($providerLocation in $unsupportedLocations) {
            Push-Location $providerLocation
            $nonFilePrompt = Invoke-TestPrompt
            Assert-True ($null -eq (__ghostty_encode_cwd_uri)) "An unsupported cwd emitted a URI: $providerLocation"
            Assert-True (-not $nonFilePrompt.Osc.Contains(']7;')) "An unsupported cwd prompt emitted OSC 7: $providerLocation"
            Assert-True ($nonFilePrompt.Osc.Contains(']133;D;') -and $nonFilePrompt.Osc.Contains($A)) "Skipping OSC 7 dropped the command or prompt marks"
            Pop-Location
        }
    } finally {
        Remove-PSDrive NocttyProbe -Force -Confirm:$false -WhatIf:$false
    }

    $savedPrompt = $function:global:prompt
    try {
        # What the host draws for the odd returns, measured on both hosts:
        # only the first object, and `PS>` for an empty string or no output
        # at all. B has to follow exactly that text. `__ghostty_wrap_prompt`
        # is what the line reader runs before each line, so a prompt defined
        # here is wrapped the way a prompt defined at the command line would
        # be.
        #
        # A prompt that returns several objects passes through untouched and
        # gets B written directly instead: PSReadLine's InvokePrompt (Ctrl+L,
        # transient prompts) draws `PS>` for it, so a B appended to the first
        # object would never reach the screen after a repaint.
        function global:prompt { 'first> '; 'second> ' }
        __ghostty_wrap_prompt
        $multiDrawn = Invoke-TestPrompt
        $multi = @($multiDrawn.Text)
        Assert-True ($multi.Count -eq 2 -and $multi[0] -ceq 'first> ' -and $multi[1] -ceq 'second> ') "A multi-object prompt was reshaped: $($multi -join '|')"
        Assert-True ($multiDrawn.Osc.Contains(']133;B')) "A multi-object prompt got no B written directly: $($multiDrawn.Osc -replace [char]27, '<ESC>')"

        function global:prompt { '' }
        __ghostty_wrap_prompt
        Assert-True ((Invoke-TestPrompt).Text -ceq "PS>$B") "An empty prompt did not become the host's PS> followed by B"

        function global:prompt { }
        __ghostty_wrap_prompt
        Assert-True ((Invoke-TestPrompt).Text -ceq "PS>$B") "A prompt with no output did not become the host's PS> followed by B"

        # A non-string is drawn with its own ToString(); leave it alone and
        # write B directly, as before.
        function global:prompt { 42 }
        __ghostty_wrap_prompt
        $numeric = Invoke-TestPrompt
        Assert-True ($numeric.Text -is [int] -and $numeric.Text -eq 42) "A non-string prompt was reshaped: $($numeric.Text)"
        Assert-True ($numeric.Osc.EndsWith($B)) "A non-string prompt got no B"

        # A ReadOnly prompt cannot be wrapped. The line reader tries before
        # every line, and it must neither put an error in $Error each time
        # nor use up a wrapper id per attempt.
        Microsoft.PowerShell.Management\Set-Item -Path 'function:global:prompt' -Value { 'LOCKED> ' } -Options ReadOnly -Force
        try {
            # CI invokes this harness from another script. Target global scope
            # explicitly so that caller's script scope cannot shadow the fixture.
            Assert-True ((& ${function:global:prompt}) -ceq 'LOCKED> ') "The ReadOnly test prompt is not the global prompt"
            $countBefore = $Global:__ghostty_prompt_count
            $errorsBefore = $Error.Count
            __ghostty_wrap_prompt
            __ghostty_wrap_prompt
            $lockedErrors = $Error.Count - $errorsBefore
            $lockedIds = $Global:__ghostty_prompt_count - $countBefore
            $lockedText = (Invoke-TestPrompt).Text
        } finally {
            Microsoft.PowerShell.Management\Set-Item -Path 'function:global:prompt' -Value $savedPrompt -Options None -Force
        }
        Assert-True ($lockedErrors -eq 0) "Wrapping a ReadOnly prompt added $lockedErrors record(s) to `$Error"
        Assert-True ($lockedIds -eq 0) "Wrapping a ReadOnly prompt used up $lockedIds wrapper id(s)"
        Assert-True ($lockedText -ceq 'LOCKED> ') "A ReadOnly prompt was not left as it is: $lockedText"

        # A prompt replaced after load (`. $PROFILE`, a theme re-init) is
        # drawn once as it is, then wrapped again before the next line.
        function global:prompt { 'REPLACED> ' }
        $unwrapped = Invoke-TestPrompt
        Assert-True ($unwrapped.Text -ceq 'REPLACED> ' -and $unwrapped.Osc.Length -eq 0) "A replaced prompt was not drawn as-is"
        __ghostty_wrap_prompt
        $rewrapped = Invoke-TestPrompt
        Assert-True ($rewrapped.Text -ceq "REPLACED> $B") "A replaced prompt was not wrapped again: $($rewrapped.Text -replace [char]27, '<ESC>')"
        Assert-True ($rewrapped.Osc.Contains($A)) "A re-wrapped prompt lost the A mark"
        $sameWrapper = $function:global:prompt
        __ghostty_wrap_prompt
        Assert-True ([object]::ReferenceEquals($sameWrapper, $function:global:prompt)) "Wrapping an already wrapped prompt replaced it again"

        # Chaining to the prompt by value, the way about_Prompts shows how to
        # get it, and the way a venv's Activate.ps1 saves and restores it:
        # the copy of our wrapper runs nested inside the new wrapper and
        # passes straight through, so exactly one D / A pair is written.
        function global:prompt { 'BASE> ' }
        __ghostty_wrap_prompt
        $Global:__noctty_test_chained = (Get-Command prompt).ScriptBlock
        function global:prompt { 'W:' + (& $Global:__noctty_test_chained) }
        __ghostty_wrap_prompt
        $chained = Invoke-TestPrompt
        Assert-True ($chained.Text -ceq "W:BASE> $B") "A prompt chained through Get-Command was drawn wrong: $($chained.Text -replace [char]27, '<ESC>')"
        Assert-True ([regex]::Matches($chained.Osc, [regex]::Escape($A)).Count -eq 1) "A chained prompt wrote the A mark more than once"

        function global:_OLD_VIRTUAL_PROMPT { '' }
        Copy-Item -Path function:prompt -Destination function:_OLD_VIRTUAL_PROMPT
        function global:prompt { '(venv) ' + (_OLD_VIRTUAL_PROMPT) }
        __ghostty_wrap_prompt
        $venv = Invoke-TestPrompt
        Assert-True ($venv.Text -ceq "(venv) W:BASE> $B") "An activated venv prompt was drawn wrong: $($venv.Text -replace [char]27, '<ESC>')"
        Assert-True ([regex]::Matches($venv.Osc, [regex]::Escape($A)).Count -eq 1) "An activated venv prompt wrote the A mark more than once"
        Copy-Item -Path function:_OLD_VIRTUAL_PROMPT -Destination function:prompt
        __ghostty_wrap_prompt
        Assert-True ((Invoke-TestPrompt).Text -ceq "W:BASE> $B") "Deactivating the venv did not restore the prompt"
        Remove-Item -LiteralPath 'Function:\_OLD_VIRTUAL_PROMPT' -Force

        # The user's prompt sees the $? their command left, not ours:
        # Starship and oh-my-posh read it first thing for their status.
        function global:prompt { "Q=$?> " }
        __ghostty_wrap_prompt
        [Console]::SetOut([System.IO.StringWriter]::new())
        Get-Item -LiteralPath (Join-Path $script:TempDir 'nope-not-here') -ErrorAction SilentlyContinue
        $afterFailure = prompt
        Get-Date | Out-Null
        $afterSuccess = prompt
        [Console]::SetOut($script:OriginalOut)
        Assert-True ($afterFailure -ceq "Q=False> $B") "The user's prompt did not see `$? false after a failure: $afterFailure"
        Assert-True ($afterSuccess -ceq "Q=True> $B") "The user's prompt did not see `$? true after a success: $afterSuccess"
    } finally {
        [Console]::SetOut($script:OriginalOut)
        Remove-Variable -Name '__noctty_test_chained' -Scope Global -ErrorAction Ignore
        $function:global:prompt = $savedPrompt
    }

    # ── B and C come from the line reader ────────────────────────────────
    #
    # The console host reads each line by running the command
    # `PSConsoleHostReadLine`, which PSReadLine defines. The integration's
    # alias of that name calls whatever function is there. Before it does, the
    # host has drawn the prompt, so it writes B there, where input really
    # begins; once the line is accepted it writes C. That covers a line equal
    # to the previous history entry, which PSReadLine keeps away from
    # AddToHistoryHandler (the hook C used to ride on), and never fires for
    # history replay.
    #
    # A non-interactive host cannot run PSReadLine's real ReadLine, so a
    # stand-in function of that name returns the line. What PSReadLine does
    # with a live console is covered by the pseudo-console recordings.
    Assert-True ((Get-Command PSConsoleHostReadLine -ErrorAction SilentlyContinue).CommandType -eq 'Alias') "PSConsoleHostReadLine is not hooked through an alias"
    $Global:__noctty_test_status = New-Object System.Collections.ArrayList
    $Global:__noctty_test_repaint = $null
    function global:PSConsoleHostReadLine {
        [void]$Global:__noctty_test_status.Add($?)
        # Stands in for PSReadLine's InvokePrompt (Ctrl+L, a transient
        # prompt), which runs `prompt` while the line is being read.
        if ($Global:__noctty_test_repaint) { $Global:__noctty_test_repaint = prompt }
        return $Global:__noctty_test_next_line
    }
    function Invoke-TestReadLine {
        # -AsHost: the host runs the reader with nothing else on the call
        # stack (one frame per nested prompt level on top), which is how the
        # reader tells the host's read from a script calling it. This call
        # sits under this script and this function, so raise the level to
        # match; without the switch it is a script calling the reader.
        param([string]$Line, [switch]$AfterFailure, [switch]$Repaint, [switch]$AsHost)
        $Global:__noctty_test_next_line = $Line
        $Global:__noctty_test_repaint = [bool]$Repaint
        $savedLevel = $global:NestedPromptLevel
        $capture = [System.IO.StringWriter]::new()
        [Console]::SetOut($capture)
        try {
            if ($AsHost) { $global:NestedPromptLevel = @(Get-PSCallStack).Count }
            if ($AfterFailure) {
                Get-Item -LiteralPath (Join-Path $script:TempDir 'nope-not-here') -ErrorAction SilentlyContinue
            }
            $returned = PSConsoleHostReadLine
        } finally {
            $global:NestedPromptLevel = $savedLevel
            [Console]::Out.Flush()
            [Console]::SetOut($script:OriginalOut)
        }
        return [pscustomobject]@{ Returned = $returned; Osc = $capture.ToString() }
    }
    $C = "$([char]27)]133;C;aid=$PID"

    # With a line reader to hook, the prompt returns exactly the user's
    # text: a transcript records that string, so B stays out of it. The
    # reader then writes B after the drawn prompt, and nothing else when the
    # prompt was ours.
    $drawn = Invoke-TestPrompt
    Assert-True ($drawn.Text -ceq 'NOCTTYPROBE> ') "The prompt returned more than the user's text: $($drawn.Text -replace [char]27, '<ESC>')"
    Assert-True ($drawn.Osc.Contains($A) -and -not $drawn.Osc.Contains(']133;B')) "The prompt wrote B itself: $($drawn.Osc -replace [char]27, '<ESC>')"
    $read = Invoke-TestReadLine "Get-ChildItem 'a;b'" -AsHost
    Assert-True ($read.Returned -ceq "Get-ChildItem 'a;b'") "The line reader changed the line: $($read.Returned)"
    Assert-True ($read.Osc -ceq "$B${C};cmdline_url=Get-ChildItem%20%27a%3Bb%27$([char]7)") "The line reader did not write exactly B, then one C: $($read.Osc -replace [char]27, '<ESC>')"

    # A prompt that is not ours was drawn without D, cwd or A. The reader
    # wraps it for the next prompt and gives it the D for the command that
    # just ran, OSC 7 and a P mark with redraw=0 before its B (P does not
    # fresh-line, so the cursor stays where the prompt ended).
    function global:prompt { 'REPLACED> ' }
    [void](Invoke-TestPrompt)
    # A script that calls the reader itself gets no reader marks for an
    # unmarked prompt: written into its running command, a D or B would end
    # it and make the answer typed at the script the terminal's last command.
    $direct = Invoke-TestReadLine 'answer'
    # Each reset on its own: none of them belongs in a script's read.
    foreach ($reset in "$([char]27)[<99u", "$([char]27)[>4;0m", "$([char]27)[?5522l") {
        Assert-True (-not $direct.Osc.Contains($reset)) "A script calling the reader reset keyboard modes or paste events: $($reset -replace [char]27, '<ESC>')"
    }
    Assert-True (-not ($direct.Osc -match '\]133;[DPB]|\]7;')) "A script's own call to the reader got prompt marks: $($direct.Osc -replace [char]27, '<ESC>')"
    Assert-True ($direct.Osc.Contains(']133;C;')) "A script's own call to the reader lost its C"
    # The prompt is ours again now (that read wrapped it); replace it anew.
    function global:prompt { 'REPLACED> ' }
    [void](Invoke-TestPrompt)
    $unmarked = Invoke-TestReadLine 'Get-Date' -AsHost
    Assert-True ($unmarked.Osc -match "^$([char]27)\]133;D;0;aid=$PID$([char]7)$([char]27)\]7;file://[^$([char]7)]+$([char]7)$([regex]::Escape($modeReset))$([char]27)\]133;P;k=i;redraw=0$([char]7)$([regex]::Escape($B))$([regex]::Escape($C))") "An unmarked prompt did not get D, OSC 7, mode reset, P and B: $($unmarked.Osc -replace [char]27, '<ESC>')"
    Assert-True (__ghostty_prompt_is_ours $function:global:prompt) "The line reader did not wrap a replaced prompt"
    [void](Invoke-TestPrompt)
    $marked = Invoke-TestReadLine 'Get-Date' -AsHost
    Assert-True ($marked.Osc.StartsWith("$B$C")) "A re-wrapped prompt still got a P mark: $($marked.Osc -replace [char]27, '<ESC>')"

    # A prompt drawn while the line is read is PSReadLine repainting it, and
    # nothing writes B after that repaint but the prompt itself. Afterwards
    # the next prompt is back to plain text.
    [void](Invoke-TestPrompt)
    $repainted = Invoke-TestReadLine 'Get-Date' -Repaint -AsHost
    Assert-True ($Global:__noctty_test_repaint -ceq "REPLACED> $B") "A repaint did not carry its own B: $($Global:__noctty_test_repaint -replace [char]27, '<ESC>')"
    Assert-True ([regex]::Matches($repainted.Osc, '\]133;P').Count -eq 0) "A repaint turned the next line into an unmarked one"
    Assert-True ((Invoke-TestPrompt).Text -ceq 'REPLACED> ') "After a repaint the prompt still carries B"

    # A prompt that calls the reader itself is a script calling it: no
    # marks inside the prompt, and the host's read that follows still finds
    # the prompt ours.
    function global:prompt { $null = PSConsoleHostReadLine; 'ASKS> ' }
    __ghostty_wrap_prompt
    $Global:__noctty_test_next_line = 'answer'
    $Global:__noctty_test_repaint = $false
    $asking = Invoke-TestPrompt
    Assert-True (-not ($asking.Osc -match '\]133;[PB]|\]133;A.*\]7;')) "A prompt's own call to the reader got prompt marks: $($asking.Osc -replace [char]27, '<ESC>')"
    $afterAsking = Invoke-TestReadLine 'Get-Date' -AsHost
    Assert-True ($afterAsking.Osc.StartsWith("$B$C")) "The host's read after a prompt's own reader call did not get exactly B, then C: $($afterAsking.Osc -replace [char]27, '<ESC>')"
    function global:prompt { 'NOCTTYPROBE> ' }
    __ghostty_wrap_prompt
    [void](Invoke-TestPrompt)

    $again = Invoke-TestReadLine "Get-ChildItem 'a;b'"
    Assert-True ($again.Osc.Contains(']133;C;')) "A repeated line got no OSC 133 C"
    foreach ($blank in @('', '   ', "`t")) {
        $none = Invoke-TestReadLine $blank
        Assert-True ($none.Returned -ceq $blank) "The line reader changed a blank line"
        Assert-True (-not $none.Osc.Contains(']133;C')) "A blank line emitted OSC 133 C: $($none.Osc -replace [char]27, '<ESC>')"
    }
    $multiLine = Invoke-TestReadLine "if (`$true) {`n  'x'`n}"
    Assert-True ($multiLine.Osc.Contains('cmdline_url=if%20%28%24true%29%20%7B%0A%20%20%27x%27%0A%7D') -or
        $multiLine.Osc.Contains('cmdline_url=if%20(%24true)%20%7B%0A%20%20%27x%27%0A%7D')) "A multi-line command did not produce one C with the whole line: $($multiLine.Osc -replace [char]27, '<ESC>')"
    # The terminal drops an OSC 133 mark longer than its 2048-byte buffer
    # whole, so a label that would not fit is left off and C still goes out.
    $quoted = Invoke-TestReadLine ('"' * 800)
    Assert-True ($quoted.Osc.EndsWith("$C$([char]7)")) "A line whose label would not fit did not get a bare C: $($quoted.Osc.Substring(0, [Math]::Min(80, $quoted.Osc.Length)))"
    $huge = Invoke-TestReadLine ('x' * 40000)
    Assert-True ($huge.Osc.EndsWith("$C$([char]7)")) "An oversized line did not get a C without its label: $($huge.Osc.Substring(0, [Math]::Min(80, $huge.Osc.Length)))"

    # PSReadLine's own PSConsoleHostReadLine reads $? first and hands it to
    # predictors as the previous command's status; ours must pass it on.
    $Global:__noctty_test_status.Clear()
    [void](Invoke-TestReadLine 'Get-Date')
    [void](Invoke-TestReadLine 'Get-Date' -AfterFailure)
    Assert-True (($Global:__noctty_test_status -join ',') -eq 'True,False') "The line reader did not pass `$? through: $($Global:__noctty_test_status -join ',')"

    # With no function of that name the host reads the line itself; called
    # by hand, the alias must produce nothing rather than an error. The
    # prompt then carries B itself, as in the checks further up.
    Remove-Item -LiteralPath 'Function:\PSConsoleHostReadLine' -Force
    $errorsBefore = $Error.Count
    $orphan = @(PSConsoleHostReadLine)
    Assert-True ($orphan.Count -eq 0 -and $Error.Count -eq $errorsBefore) "The line reader without PSConsoleHostReadLine produced output or an error"
    Assert-True ((Invoke-TestPrompt).Text -ceq "NOCTTYPROBE> $B") "Without a line reader the prompt did not carry B"

    # ── The user's history handler is not ours to touch ─────────────────
    #
    # PSReadLine is not auto-loaded in a non-interactive host, so import it.
    # Both 2.4.x and 2.0.x ship a default AddToHistoryHandler that keeps
    # credential-shaped lines out of the history file; loading the
    # integration must leave it, or any handler a profile set, as it was.
    if ($null -ne (Get-Module PSReadLine -ListAvailable | Select-Object -First 1)) {
        Import-Module PSReadLine -ErrorAction Stop
        Disable-ParentPSReadLineHistory
        Assert-True ((Get-PSReadLineOption).HistorySaveStyle -eq 'SaveNothing') "Parent PSReadLine history writes are not disabled"
        Assert-True ((Get-PSReadLineOption).HistorySavePath -eq (Join-Path $script:TempDir 'parent-history.txt')) "Parent PSReadLine history is not isolated"
        $script:PSReadLineImported = $true
        $script:OriginalAddToHistoryHandler = (Get-PSReadLineOption).AddToHistoryHandler

        . (Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1')
        Assert-True ([object]::ReferenceEquals((Get-PSReadLineOption).AddToHistoryHandler, $script:OriginalAddToHistoryHandler)) "Loading the integration replaced PSReadLine's default AddToHistoryHandler"

        Set-PSReadLineOption -AddToHistoryHandler {
            param([string]$Line)
            return [Microsoft.PowerShell.AddToHistoryOption]::MemoryOnly
        }
        $userHandler = (Get-PSReadLineOption).AddToHistoryHandler
        . (Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1')
        Assert-True ([object]::ReferenceEquals((Get-PSReadLineOption).AddToHistoryHandler, $userHandler)) "Loading the integration replaced the profile's AddToHistoryHandler"

        # ── A session that already ran the previous version ─────────────
        #
        # That version replaced `function prompt` with a wrapper holding the
        # user's prompt in `$__ghostty_original_prompt`, and installed an
        # AddToHistoryHandler of its own. Loading this version over it must
        # put both back, or every mark would be doubled.
        $Global:__ghostty_original_prompt = { 'LEGACY-USER> ' }
        function global:prompt { & $Global:__ghostty_original_prompt }
        Set-PSReadLineOption -AddToHistoryHandler {
            param([string]$Line)
            return $true
        }
        $Global:__ghostty_addtohistory_handler = (Get-PSReadLineOption).AddToHistoryHandler
        $Global:__ghostty_addtohistory_original = $userHandler
        $errorsBefore = $Error.Count
        . (Join-Path $RepoRoot 'src\shell-integration\powershell\integration.ps1')
        Assert-True ($Error.Count -eq $errorsBefore) "Retiring the previous version's hooks pushed records into `$Error"
        Assert-True ([object]::ReferenceEquals((Get-PSReadLineOption).AddToHistoryHandler, $userHandler)) "The previous version's AddToHistoryHandler was not replaced by the one it had chained to"
        Assert-True (-not ([string]$function:global:prompt).Contains('__ghostty_original_prompt')) "The previous version's prompt wrapper was left in place"
        Assert-True (__ghostty_prompt_is_ours $function:global:prompt) "The user's prompt was not wrapped after retiring the previous version"
        foreach ($name in @('__ghostty_original_prompt', '__ghostty_addtohistory_handler', '__ghostty_addtohistory_original')) {
            Assert-True ($null -eq (Get-Variable -Name $name -Scope Global -ErrorAction Ignore)) "The previous version's `$$name was left behind"
        }
        [Console]::SetOut([System.IO.StringWriter]::new())
        $legacyPrompt = prompt
        [Console]::SetOut($script:OriginalOut)
        # PSReadLine is loaded here, so its PSConsoleHostReadLine is what
        # writes B; the prompt returns the user's text alone.
        Assert-True ($legacyPrompt -ceq 'LEGACY-USER> ') "The prompt after retiring the previous version is wrong: $($legacyPrompt -replace [char]27, '<ESC>')"
        $function:global:prompt = { 'NOCTTYPROBE> ' }
        __ghostty_wrap_prompt
    }

    # ── Injected-block scope contract (issue #231) ───────────────────────
    #
    # Everything above dot-sources integration.ps1 at THIS script's scope,
    # where unqualified top-level definitions survive. noctty does not: it
    # runs `-NoExit -Command "& { $__ghostty_utf8_console = $false; . <path> }"`,
    # and that block's child scope is torn down when the dot-source returns.
    # The helpers therefore have to be `global:`-qualified or every prompt
    # draw throws CommandNotFoundException, PowerShell silently substitutes
    # its built-in prompt, and no OSC is emitted at all.
    #
    # The block is intentional and stays: a child scope shadows a
    # profile-defined `$__ghostty_utf8_console` even when the profile marked
    # it ReadOnly/Constant, which a global assignment cannot do. So this must
    # be verified against a real child process running the real argv.
    $psHost = (Get-Process -Id $PID).Path
    Assert-True (-not [string]::IsNullOrEmpty($psHost)) "Could not resolve the current PowerShell host path"

    # The child echoes each stdin line back, so the success token must be
    # assembled at runtime; a literal would match its own echo and the
    # assertion would pass even when the helper is gone.
    $childInput = @(
        'if (Get-Command __ghostty_write_osc -ErrorAction SilentlyContinue) { "HELPER" + "-RESOLVED" }',
        'exit'
    )

    # ReadToEndAsync exposes no partial output while a child is stuck. Drain
    # off the PowerShell runspace and keep a synchronized snapshot, including
    # text without a trailing newline. This works on .NET Framework / PS 5.1.
    if (-not ('NocttyInjectedChildOutput' -as [type])) {
        Add-Type -TypeDefinition @'
using System.IO;
using System.Text;
using System.Threading.Tasks;
public sealed class NocttyInjectedChildOutput {
    private readonly StringBuilder text = new StringBuilder();
    public async Task DrainAsync(TextReader reader) {
        var buffer = new char[4096];
        int count;
        while ((count = await reader.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) != 0) {
            lock (text) { text.Append(buffer, 0, count); }
        }
    }
    public override string ToString() { lock (text) { return text.ToString(); } }
}
'@
    }

    function Invoke-NocttyInjectedChild {
        param(
            [Parameter(Mandatory)][string]$CaseName,
            [string]$Preamble,
            [string]$Postamble,
            [string[]]$Lines = $null,
            [switch]$WithoutPSReadLine,
            [switch]$StandInReader,
            [string]$ExecutionPolicy = 'Bypass',
            [switch]$ScrubExecutionPolicy,
            [string]$IntegrationPath = $script:IntegrationPath,
            [ValidateRange(1, 30000)][int]$TimeoutMs = 30000,
            [string]$TimeoutReadyToken = ''
        )

        if ($null -eq $Lines) { $Lines = $script:ChildInput }
        # PSReadLine's ReadLine is unsupported when stdin is a pipe rather
        # than a console, and PowerShell records that failure in $Error once
        # per prompt. Children that read $Error have to drop it; see the
        # OSC 133 D cases below. `Ignore` rather than `SilentlyContinue` so
        # a child without PSReadLine does not start with a record of its own
        # in $Error.
        #
        # -StandInReader also drops PSReadLine, and defines a
        # PSConsoleHostReadLine that reads stdin in its place. The host calls
        # that for every line, so our reader hook runs on the host's own
        # call stack; with no such function the hook has nothing to wrap and
        # returns before writing a mark.
        $prefix = if ($StandInReader) {
            'Remove-Module PSReadLine -Force -ErrorAction Ignore; ' +
            'function global:PSConsoleHostReadLine { [Console]::In.ReadLine() }; '
        } elseif ($WithoutPSReadLine) {
            'Remove-Module PSReadLine -Force -ErrorAction Ignore; '
        } else { '' }
        $childQuotedPath = ConvertTo-PowerShellLiteralContent $IntegrationPath
        # Do this before any prompt or stdin line, including in children that
        # subsequently unload PSReadLine. The scratch path is a second barrier.
        $historyPath = ConvertTo-PowerShellLiteralContent (Join-Path $script:TempDir 'child-history.txt')
        # Under Restricted PSReadLine cannot load, so do not import it just for
        # this guard. If the host loaded it, isolate it before it reads a line.
        $historyPrefix = "if (Get-Module PSReadLine) { Set-PSReadLineOption -HistorySaveStyle SaveNothing; Set-PSReadLineOption -HistorySavePath '$historyPath'; if ((Get-PSReadLineOption).HistorySaveStyle -ne 'SaveNothing' -or (Get-PSReadLineOption).HistorySavePath -ne '$historyPath') { throw 'Child history isolation failed' } }; [Console]::WriteLine('HISTORY' + '-ISOLATED'); "
        $payload = '[Console]::InputEncoding = [Text.UTF8Encoding]::new($false); ' + $historyPrefix + $prefix + $Preamble +
            "function global:prompt { 'NOCTTYPROBE> ' }; " +
            "& { `$__ghostty_utf8_console = `$false; `$__ghostty_integration_path = '$childQuotedPath" +
            '''; try { if ($ExecutionContext.SessionState.LanguageMode -ne ''FullLanguage'') { Microsoft.PowerShell.Utility\Write-Warning ''noctty PowerShell integration skipped: unsupported language mode.'' -WarningAction Continue } else { $__ghostty_load_error_head = $null; if ($Error.Count) { $__ghostty_load_error_head = $Error[0] }; Microsoft.PowerShell.Core\Import-Module ([Reflection.Assembly]::Load(''Microsoft.PowerShell.Security'').Location) -ErrorAction Stop; if ((Microsoft.PowerShell.Security\Get-ExecutionPolicy -ErrorAction Stop) -eq ''AllSigned'') { . $__ghostty_integration_path } else { . ([scriptblock]::Create([IO.File]::ReadAllText($__ghostty_integration_path))) } } } catch { while ($Error.Count -gt 0 -and -not [object]::ReferenceEquals($Error[0], $__ghostty_load_error_head)) { $Error.RemoveAt(0) }; Microsoft.PowerShell.Utility\Write-Warning ''noctty PowerShell integration could not load (execution policy or script error).'' -WarningAction Continue } }' +
            $Postamble
        $payloadErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseInput($payload, [ref]$null, [ref]$payloadErrors)
        if ($payloadErrors.Count) {
            throw "Injected fixture did not parse: $($payloadErrors[0].ErrorId)"
        }
        # Use CreateProcess argument quoting rather than this host's native
        # binder: 5.1 strips embedded double quotes, including test assertions
        # in the payload. Capture stderr as text rather than 5.1 ErrorRecords.
        $quotedPayload = [regex]::Replace($payload, '(\\*)"', '${1}${1}\"')
        $quotedPayload = [regex]::Replace($quotedPayload, '(\\+)$', '${1}${1}')
        $info = [System.Diagnostics.ProcessStartInfo]::new()
        $info.FileName = $script:PsHost
        $info.Arguments = '-NoProfile -ExecutionPolicy ' + $ExecutionPolicy + ' -NoExit -Command "' + $quotedPayload + '"'
        if ($ExecutionPolicy -eq 'AllSigned') {
            # As in the native policy fixture, forbid host startup/trust
            # prompts before the injected payload can confirm isolation.
            $info.Arguments = '-NonInteractive ' + $info.Arguments
        }
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.WorkingDirectory = $PWD.ProviderPath
        if ($ScrubExecutionPolicy) {
            # Only this policy-focused child loses the parent's Bypass. Other
            # harness children still need it for their unsigned script payloads.
            $info.EnvironmentVariables.Remove('PSExecutionPolicyPreference')
        }
        # .NET Framework has no StandardInputEncoding setting and its default
        # writer can emit a BOM during Start. Scope its encoding to this launch.
        $parentInputEncoding = [Console]::InputEncoding
        try {
            [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
            $process = [System.Diagnostics.Process]::Start($info)
        } finally {
            [Console]::InputEncoding = $parentInputEncoding
        }
        try {
            $stderr = [NocttyInjectedChildOutput]::new()
            $stderrTask = $stderr.DrainAsync($process.StandardError)
            # Never queue a test line until the child confirms isolation. A
            # malformed startup payload with -NoExit otherwise reads stdin
            # after its parse error, using the real PSReadLine history path.
            $startupOutput = [Text.StringBuilder]::new()
            $startupDeadline = [DateTime]::UtcNow.AddSeconds(30)
            while ($true) {
                $ready = $process.StandardOutput.ReadLineAsync()
                $remainingMs = [Math]::Max(0, [int]($startupDeadline - [DateTime]::UtcNow).TotalMilliseconds)
                if (-not $ready.Wait($remainingMs) -or $null -eq $ready.Result) {
                    if (-not $process.HasExited) { $process.Kill() }
                    throw "Child did not confirm history isolation before input (case=$CaseName, policy=$ExecutionPolicy, startupChars=$($startupOutput.Length))"
                }
                [void]$startupOutput.AppendLine($ready.Result)
                # pwsh may prefix redirected output with terminal-mode CSI
                # sequences; they do not change the acknowledgement text.
                $readyText = $ready.Result -replace '\x1B\[[0-?]*[ -/]*[@-~]', ''
                if ($readyText -eq 'HISTORY-ISOLATED') { break }
            }
            $stdout = [NocttyInjectedChildOutput]::new()
            $stdoutTask = $stdout.DrainAsync($process.StandardOutput)
            foreach ($line in $Lines) { $process.StandardInput.WriteLine($line) }
            $process.StandardInput.Close()
            if ($TimeoutReadyToken) {
                # The forced-timeout regression waits for its first command,
                # not just history isolation, before starting the short timer.
                # Bootstrap/scheduling delay must not make that test flaky.
                $readyDeadline = [DateTime]::UtcNow.AddSeconds(30)
                while (-not ($stdout.ToString().Contains($TimeoutReadyToken) -and $stderr.ToString().Contains($TimeoutReadyToken))) {
                    if ($process.HasExited -or [DateTime]::UtcNow -ge $readyDeadline) {
                        if (-not $process.HasExited) { $process.Kill() }
                        throw "Timeout diagnostic fixture did not become ready (case=$CaseName)"
                    }
                    Start-Sleep -Milliseconds 10
                }
            }
            if (-not $process.WaitForExit($TimeoutMs)) {
                # Only fixture-controlled inputs/output belong in this
                # diagnostic, never the bootstrap argv or environment. JSON
                # escapes terminal controls before anything is printed.
                $diagnostic = [ordered]@{
                    Case = $CaseName
                    Lines = @($Lines)
                    Stdout = $startupOutput.ToString() + $stdout.ToString()
                    Stderr = $stderr.ToString()
                } | ConvertTo-Json -Depth 3 -Compress
                # This exact process object is the child just started here.
                if (-not $process.HasExited) { $process.Kill() }
                [void]$process.WaitForExit(5000)
                throw "Injected PowerShell child timed out: $diagnostic"
            }
            # Re-throw a stream read failure rather than returning truncated
            # output as though it were a successful fixture run.
            [void]$stdoutTask.GetAwaiter().GetResult()
            [void]$stderrTask.GetAwaiter().GetResult()
            $output = $startupOutput.ToString() + $stdout.ToString() + $stderr.ToString()
            Assert-True ($output.Contains('HISTORY-ISOLATED')) "Child did not confirm history isolation"
            return $output
        } finally {
            $process.Dispose()
        }
    }

    $script:PsHost = $psHost
    $script:ChildInput = $childInput

    # Force a stuck fixture to prove the timeout captures both live streams,
    # even without newline/EOF. Tokens are assembled to avoid matching echo.
    $timeoutLines = @(
        '[Console]::Out.Write("PARTIAL" + "-OUT" + [char]27 + ("TIMEOUT" + "-READY")); [Console]::Error.Write("PARTIAL" + "-ERR" + ("TIMEOUT" + "-READY")); Start-Sleep -Seconds 60',
        'exit'
    )
    $timeoutMessage = ''
    try {
        $null = Invoke-NocttyInjectedChild -CaseName 'timeout diagnostic fixture' -WithoutPSReadLine -Lines $timeoutLines -TimeoutReadyToken 'TIMEOUT-READY' -TimeoutMs 2000
    } catch {
        $timeoutMessage = $_.Exception.Message
    }
    $timeoutPrefix = 'Injected PowerShell child timed out: '
    Assert-True ($timeoutMessage.StartsWith($timeoutPrefix)) "Timeout diagnostic fixture did not time out: $timeoutMessage"
    $timeoutDiagnostic = $timeoutMessage.Substring($timeoutPrefix.Length) | ConvertFrom-Json
    Assert-True ($timeoutDiagnostic.Case -eq 'timeout diagnostic fixture') 'Timeout diagnostic lost its case name'
    Assert-True (($timeoutDiagnostic.Lines -join "`n") -ceq ($timeoutLines -join "`n")) 'Timeout diagnostic lost its input lines'
    Assert-True ($timeoutDiagnostic.Stdout.Contains('HISTORY-ISOLATED') -and $timeoutDiagnostic.Stdout.Contains('PARTIAL-OUT')) 'Timeout diagnostic lost partial stdout'
    Assert-True ($timeoutDiagnostic.Stderr.Contains('PARTIAL-ERR')) 'Timeout diagnostic lost partial stderr'
    Assert-True (-not $timeoutMessage.Contains([string][char]27)) 'Timeout diagnostic must escape terminal controls'

    # File-based policies must not block the normal bootstrap. AllSigned
    # deliberately keeps file signature checks, and degrades to one warning.
    $motwPath = Join-Path $script:TempDir 'motw.ps1'
    Copy-Item -LiteralPath $script:IntegrationPath -Destination $motwPath
    Set-Content -LiteralPath $motwPath -Stream Zone.Identifier -Value "[ZoneTransfer]`r`nZoneId=3"
    $parentPolicyPreference = $env:PSExecutionPolicyPreference
    foreach ($policyCase in @(
        @{ Policy = 'Restricted'; Path = $script:IntegrationPath },
        @{ Policy = 'RemoteSigned'; Path = $motwPath }
    )) {
        $policyOut = Invoke-NocttyInjectedChild -CaseName ('policy ' + $policyCase.Policy) -ExecutionPolicy $policyCase.Policy -IntegrationPath $policyCase.Path -WithoutPSReadLine -ScrubExecutionPolicy `
            -Postamble '; ("POLICY" + "CHECK=") + (Microsoft.PowerShell.Security\Get-ExecutionPolicy); '
        Assert-True ($policyOut.Contains("POLICYCHECK=$($policyCase.Policy)")) "Policy-focused child did not use $($policyCase.Policy): $policyOut"
        Assert-True ($policyOut.Contains('HELPER-RESOLVED') -and $policyOut.Contains(']133;A;')) "Integration failed under $($policyCase.Policy): $policyOut"
        Assert-True ($policyOut.Contains(']7;file://') -and $policyOut.Contains('NOCTTYPROBE> ')) "Policy-focused child lost its cwd or user prompt: $policyOut"
        Assert-True (-not ($policyOut -match 'PSSecurityException|UnauthorizedAccess|cannot be loaded')) "Policy load left an error wall: $policyOut"
    }
    Assert-True ($env:PSExecutionPolicyPreference -ceq $parentPolicyPreference) "Policy-focused cases changed the parent's execution policy preference"
    $signedOut = Invoke-NocttyInjectedChild -CaseName 'unsigned AllSigned' -ExecutionPolicy AllSigned -WithoutPSReadLine -Preamble '$Error.Clear(); ' `
        -Postamble '; "ERR" + "COUNT=" + $Error.Count'
    Assert-True (-not $signedOut.Contains('HELPER-RESOLVED')) "AllSigned loaded an unsigned integration script"
    Assert-True ($signedOut.Contains('WARNING: noctty PowerShell integration')) "AllSigned gave no concise integration warning: $signedOut"
    Assert-True ($signedOut.Contains('ERRCOUNT=0') -and -not ($signedOut -match 'PSSecurityException|UnauthorizedAccess')) "AllSigned left a load error behind: $signedOut"

    foreach ($loadCase in @(
        @{ Policy = 'AllSigned'; Path = $script:IntegrationPath },
        @{ Policy = 'Bypass'; Path = (Join-Path $script:TempDir 'missing.ps1') }
    )) {
        $failedOut = Invoke-NocttyInjectedChild -CaseName ('failed load ' + $loadCase.Policy) -ExecutionPolicy $loadCase.Policy -IntegrationPath $loadCase.Path -WithoutPSReadLine `
            -Preamble '$Error.Clear(); Write-Error ''existing error'' -ErrorAction SilentlyContinue; $Global:__noctty_seed_error = $Error[0]; ' `
            -Postamble '; if ($Error.Count -eq 1 -and [object]::ReferenceEquals($Error[0], $Global:__noctty_seed_error)) { ''ERROR'' + ''-PRESERVED'' }'
        Assert-True ($failedOut.Contains('ERROR-PRESERVED')) "A failed bootstrap erased or polluted the existing error history: $failedOut"
    }

    $constrainedOut = Invoke-NocttyInjectedChild -CaseName 'constrained language' -WithoutPSReadLine `
        -Preamble '$ExecutionContext.SessionState.LanguageMode = ''ConstrainedLanguage''; '
    Assert-True ($constrainedOut.Contains('unsupported language mode.') -and -not $constrainedOut.Contains('HELPER-RESOLVED')) "ConstrainedLanguage installed partial hooks or missed its warning: $constrainedOut"

    $driveRootQuoted = ConvertTo-PowerShellLiteralContent $specialDir
    $driveOut = Invoke-NocttyInjectedChild -CaseName 'filesystem PSDrive' -WithoutPSReadLine `
        -Preamble "New-PSDrive NocttyProbe FileSystem '$driveRootQuoted' | Out-Null; Set-Location 'NocttyProbe:\'; " `
        -Postamble '; "CWD" + "URI=" + (__ghostty_encode_cwd_uri)'
    Assert-True ($driveOut.Contains("CWDURI=$cwdUri")) "A real child reported the PSDrive name rather than the filesystem cwd: $driveOut"

    foreach ($point in @(0x27) + @(0x2018..0x201B)) {
        $quotedDir = Join-Path $script:TempDir ("O" + [char]$point + 'Brien')
        New-Item -ItemType Directory -Path $quotedDir | Out-Null
        $quotedPath = Join-Path $quotedDir 'integration.ps1'
        Copy-Item -LiteralPath $script:IntegrationPath -Destination $quotedPath
        $quoteOut = Invoke-NocttyInjectedChild -CaseName ('quoted path U+' + ('{0:X4}' -f $point)) -IntegrationPath $quotedPath -WithoutPSReadLine
        Assert-True ($quoteOut.Contains('HELPER-RESOLVED') -and $quoteOut.Contains('NOCTTYPROBE> ')) "Quoted integration path did not load (U+$('{0:X4}' -f $point)): $quoteOut"
    }

    # Opt-in local share fixture: do not open an arbitrary network server on
    # machines without a share. A local authority would make the URI's share
    # name look like a POSIX cwd, so omit UNC reports and keep the previous cwd.
    if ($UncPath) {
        $uncQuoted = ConvertTo-PowerShellLiteralContent $UncPath
        $uncOut = Invoke-NocttyInjectedChild -CaseName 'UNC cwd' -WithoutPSReadLine `
            -Preamble "Set-Location -LiteralPath '$uncQuoted'; " `
            -Postamble '; if ($null -eq (__ghostty_encode_cwd_uri)) { "UNC" + "-CWD-SKIPPED" }'
        Assert-True ($uncOut.Contains('UNC-CWD-SKIPPED') -and -not $uncOut.Contains(']7;')) "A UNC child emitted a misleading OSC 7 cwd: $uncOut"
        Assert-True ($uncOut.Contains(']133;A;') -and $uncOut.Contains(']133;B')) "UNC suppression dropped prompt marks: $uncOut"
    }

    # A replaced prompt takes the reader's fallback OSC 7 path. Use the
    # stand-in reader so this is a real host read without PSReadLine pipe errors.
    foreach ($providerLocation in $unsupportedLocations) {
        $providerQuoted = ConvertTo-PowerShellLiteralContent $providerLocation
        $providerOut = Invoke-NocttyInjectedChild -CaseName ('provider ' + $providerLocation) -StandInReader `
            -Lines @(
                "Set-Location -LiteralPath '$providerQuoted'; function global:prompt { 'PROVIDER> ' }",
                '"PROVIDER" + "-READ"',
                'exit'
            )
        $afterProvider = $providerOut.Substring($providerOut.IndexOf('PROVIDER> '))
        Assert-True (-not $afterProvider.Contains(']7;')) "The fallback reader emitted OSC 7 for an unsupported cwd: $afterProvider"
        Assert-True ($afterProvider.Contains(']133;P;k=i;redraw=0') -and $afterProvider.Contains(']133;B')) "The provider skip dropped the fallback prompt marks: $afterProvider"
    }

    # Case 1: the plain injected launch.
    # Case 2: the same launch under a profile that enabled Set-StrictMode.
    # StrictMode turns a read of an unset variable into a TERMINATING error,
    # and both our own state globals and the built-in $LASTEXITCODE are
    # legitimately unset on the first draw — which killed `prompt` outright
    # and reproduced the #231 symptom from a second, independent cause.
    foreach ($case in @(
        @{ Name = 'plain'; Preamble = '' }
        @{ Name = 'Set-StrictMode -Version Latest'; Preamble = 'Set-StrictMode -Version Latest; ' }
    )) {
        $childOut = Invoke-NocttyInjectedChild -CaseName $case.Name -Preamble $case.Preamble
        $shown = $childOut -replace [char]27, '<ESC>'
        $where = "[$($case.Name)]"

        Assert-True ($childOut.Contains('HELPER-RESOLVED')) "$where Helper functions did not survive the injected & { } block: $shown"
        Assert-True ($childOut.Contains('NOCTTYPROBE> ')) "$where Injected block replaced the user's prompt: $shown"
        # PowerShell swallows a throw from `prompt` without writing anything,
        # so these error patterns only catch load-time and StrictMode
        # failures; the marker and OSC assertions cover a prompt-draw
        # failure. pwsh 7 says "as a name of a cmdlet", 5.1 says "as the
        # name of a cmdlet"; match the common prefix.
        Assert-True (-not ($childOut -match 'is not recognized as')) "$where Injected block raised CommandNotFoundException: $shown"
        Assert-True (-not ($childOut -match 'cannot be retrieved because it has not been set')) "$where Injected block read an unset variable: $shown"
        foreach ($marker in @(']133;A;cl=line;aid=', ']133;B', ']133;D;', ']7;file://')) {
            Assert-True ($childOut.Contains($marker)) "$where Injected block emitted no $marker : $shown"
        }
        # The host drew the returned prompt, so B follows its text.
        Assert-True ($childOut -match "\]133;A;cl=line;aid=\d+;redraw=0$([char]7)NOCTTYPROBE> $([char]27)\]133;B$([char]7)") "$where The prompt was not drawn as A, prompt text, B: $shown"
    }

    # A prompt replaced after startup, the way `. $PROFILE` or a theme's
    # re-init does it, is drawn once as it is and wrapped again when the
    # next line is read. The host still calls the line reader with stdin
    # piped (PSReadLine then fails inside it and the host reads the pipe).
    $replacedOut = Invoke-NocttyInjectedChild -CaseName 'replaced prompt' -Lines @(
        "function global:prompt { 'RE' + 'PLACED> ' }",
        "'fil' + 'ler'",
        'exit'
    )
    $replacedShown = $replacedOut -replace [char]27, '<ESC>'
    $wrappedReplaced = [regex]::Matches($replacedOut, "\]133;A;cl=line;aid=\d+;redraw=0$([char]7)REPLACED> $([char]27)\]133;B$([char]7)").Count
    $allReplaced = [regex]::Matches($replacedOut, 'REPLACED> ').Count
    Assert-True ($allReplaced -eq 2 -and $wrappedReplaced -eq 1) "A prompt replaced after startup was not wrapped again from the next prompt (wrapped $wrappedReplaced of $allReplaced): $replacedShown"

    # The exit-status logic must survive the StrictMode rewrite: a fresh
    # native exit code still has to reach OSC 133;D, and a clean draw must
    # still report 0. Reading $LASTEXITCODE through Get-Variable is the part
    # that could silently have broken this.
    $nativeOut = Invoke-NocttyInjectedChild -CaseName 'StrictMode native exit' `
        -Preamble 'Set-StrictMode -Version Latest; ' `
        -Lines @('cmd /c exit 7', 'exit')
    $nativeShown = $nativeOut -replace [char]27, '<ESC>'
    Assert-True ($nativeOut.Contains(']133;D;0;')) "First prompt draw did not report exit 0 under StrictMode: $nativeShown"
    Assert-True ($nativeOut.Contains(']133;D;7;')) "Native exit code did not reach OSC 133 D under StrictMode: $nativeShown"

    # ── A user's own `ssh` must survive a launch that installs no wrapper ──
    #
    # The profile runs BEFORE noctty's injected -Command, so a
    # `function ssh { ... }` the user defined there is already in the global
    # scope when we load. The old unconditional
    # `Remove-Item -Path Function:\ssh,Function:\global:ssh` deleted it on
    # every launch, feature or not, and `Function:\global:ssh` is not a valid
    # provider path so the same line pushed two ItemNotFoundException records
    # into `$Error` (measured: `$Error.Count` 0 -> 2 on both hosts).
    #
    # Run in a real child so the preamble's `ssh` is a genuine pre-existing
    # global rather than a leftover of this harness's own state.
    # `$Error.Count` is sampled in the postamble, immediately after the
    # dot-source returns. Sampling it from a stdin line instead would also
    # count the host's own `PSConsoleReadLine::ReadLine ... Specified method is
    # not supported` record, which this harness provokes by piping stdin into
    # an interactive host and which has nothing to do with the script.
    $userSshOut = Invoke-NocttyInjectedChild -CaseName 'user ssh preserved' `
        -Preamble 'function global:ssh { ''USER-SSH-PRESERVED'' }; $Error.Clear(); ' `
        -Postamble '; $Global:__noctty_load_errors = $Error.Count' `
        -Lines @(
            '"ERR" + "COUNT=" + $Global:__noctty_load_errors',
            'if ((ssh) -eq "USER-SSH-PRESERVED") { "USER" + "-SSH-SURVIVED" }',
            'exit'
        )
    $userSshShown = $userSshOut -replace [char]27, '<ESC>'
    Assert-True ($userSshOut.Contains('USER-SSH-SURVIVED')) "Loading with no ssh-* feature destroyed the user's own ssh function: $userSshShown"
    Assert-True ($userSshOut.Contains('ERRCOUNT=0')) "Loading polluted `$Error: $userSshShown"

    $fakeQuoted = ConvertTo-PowerShellLiteralContent $fakeSsh
    $captureQuoted = ConvertTo-PowerShellLiteralContent $fakeCapture
    foreach ($existingSsh in @(
        "function global:ssh { 'mine' }; ",
        "function global:NocttyUserSsh { 'mine' }; Set-Alias ssh NocttyUserSsh -Scope Global; "
    )) {
        $ownedOut = Invoke-NocttyInjectedChild -CaseName ('existing ssh ' + $existingSsh) -WithoutPSReadLine `
            -Preamble ($existingSsh + "`$env:GHOSTTY_SHELL_FEATURES = 'ssh-env'; `$Error.Clear(); ") `
            -Postamble ("; function global:__ghostty_find_command_application { '$fakeQuoted' }; " + '; if ((ssh) -ceq "mine") { "USER" + "-SSH-SURVIVED" }; "ERR" + "COUNT=" + $Error.Count')
        Assert-True ($ownedOut.Contains('USER-SSH-SURVIVED') -and $ownedOut.Contains('ERRCOUNT=0')) "ssh-env replaced a profile function or alias: $ownedOut"
    }

    # Exercise the binder and cleanup after the bootstrap scope has died.
    $sshChild = Invoke-NocttyInjectedChild -CaseName 'ssh wrapper argv' -WithoutPSReadLine `
        -Preamble "`$env:GHOSTTY_SHELL_FEATURES = 'ssh-env'; " `
        -Postamble ("; function global:__ghostty_find_command_application { '$fakeQuoted' }; " +
            "`$env:FAKE_SSH_CAPTURE = '$captureQuoted'; " +
            "Remove-Item Env:TERM,Env:COLORTERM -ErrorAction Ignore -Confirm:`$false; " +
            "`$ConfirmPreference = 'Low'; `$WhatIfPreference = `$true; `$Error.Clear(); " +
            "ssh -i k -p 22 -o A=b -E log -v -A host; " +
            "Get-Content -LiteralPath '$captureQuoted'; " +
            '$Error.Clear(); ssh host; ' +
            '"ERR" + "COUNT=" + $Error.Count; "ENV" + "CLEAN=" + ((-not (Test-Path Env:TERM)) -and (-not (Test-Path Env:COLORTERM)))')
    Assert-True ($sshChild.Contains('ARGS=-o "SendEnv COLORTERM TERM_PROGRAM TERM_PROGRAM_VERSION" -i k -p 22 -o A=b -E log -v -A host')) "Child ssh lost unquoted flags: $sshChild"
    Assert-True ($sshChild.Contains('ERRCOUNT=0') -and $sshChild.Contains('ENVCLEAN=True')) "SSH cleanup prompted, was skipped, or polluted errors: $sshChild"

    # With the feature on we DO install a wrapper, and it must be ours rather
    # than the user's function left in place.
    $wrapperOut = Invoke-NocttyInjectedChild -CaseName 'wrapper error history' `
        -Preamble "`$env:GHOSTTY_SHELL_FEATURES = 'ssh-env'; `$Error.Clear(); " `
        -Postamble '; $Global:__noctty_load_errors = $Error.Count' `
        -Lines @(
            '"ERR" + "COUNT=" + $Global:__noctty_load_errors',
            'if (([string](Get-Command ssh -CommandType Function).ScriptBlock).Contains("__ghostty_ssh_wrapper_marker")) { "WRAPPER" + "-INSTALLED" }',
            'exit'
        )
    $wrapperShown = $wrapperOut -replace [char]27, '<ESC>'
    Assert-True ($wrapperOut.Contains('WRAPPER-INSTALLED')) "ssh-env did not install the noctty ssh wrapper in a real child: $wrapperShown"
    Assert-True ($wrapperOut.Contains('ERRCOUNT=0')) "Installing the ssh wrapper polluted `$Error: $wrapperShown"

    # ── OSC 133 D disambiguation (CodeRabbit on #237) ────────────────────
    #
    # Comparing $LASTEXITCODE against the previous prompt's snapshot cannot
    # tell a repeated native failure from a cmdlet failure that followed a
    # native one: both leave $? false and $LASTEXITCODE untouched. `cmd /c
    # exit 5` run twice used to mark D;5 and then D;1. `prompt` now also
    # consults the head of $Error, and each case below pins one arm of that
    # decision on the real injected argv.
    #
    # PSReadLine must be unloaded in these children, and only in these. Its
    # ReadLine throws NotSupportedException when stdin is a pipe instead of
    # a console, and PowerShell records that MethodInvocationException in
    # $Error once PER PROMPT — landing between our end-of-prompt snapshot
    # and the user's next command, which is exactly the window the signal
    # reads. A real noctty session is a ConPTY, where PSReadLine reads fine
    # and records nothing; measured through a live pseudo console on both
    # hosts, every sequence below holds with PSReadLine loaded. Asserting
    # the piped-stdin behaviour instead would pin an artifact of the rig.
    $dCases = @(
        # The regression: the second failure must still report 5, not 1.
        @{ Name = 'repeated native failure'
           Pre = ''
           Lines = @('cmd /c exit 5', 'cmd /c exit 5')
           Expect = @(0, 5, 5) }
        # The behaviour that forced the old stale-code rule: a cmdlet
        # failure must not inherit the native code lying around.
        @{ Name = 'cmdlet failure after native failure'
           Pre = ''
           Lines = @('cmd /c exit 5', 'Get-Item C:\nope')
           Expect = @(0, 5, 1) }
        @{ Name = 'native success after native failure'
           Pre = ''
           Lines = @('cmd /c exit 5', 'cmd /c exit 0')
           Expect = @(0, 5, 0) }
        @{ Name = 'throw after native failure'
           Pre = ''
           Lines = @('cmd /c exit 5', "throw 'x'")
           Expect = @(0, 5, 1) }
        @{ Name = 'successful cmdlet after native failure'
           Pre = ''
           Lines = @('cmd /c exit 5', 'Get-Date | Out-Null')
           Expect = @(0, 5, 0) }
        # Reading $Error and indexing it must stay StrictMode-safe.
        @{ Name = 'native failure under StrictMode'
           Pre = 'Set-StrictMode -Version Latest; '
           Lines = @('cmd /c exit 7')
           Expect = @(0, 7) }
        # `$Error.Clear()` empties the ArrayList, so the head goes null
        # rather than changing. That is "nothing new failed", not "a
        # PowerShell error happened", and `$Error[0]` must not be indexed.
        @{ Name = 'repeated native failure across $Error.Clear()'
           Pre = ''
           Lines = @('cmd /c exit 5', '$Error.Clear()', 'cmd /c exit 5')
           Expect = @(0, 5, 0, 5) }
        # A failure deserialized out of a job carries a RemoteException,
        # which is also the exception on the `NativeCommandError` record
        # Windows PowerShell 5.1 makes from a native command's redirected
        # stderr. Classifying by exception type alone therefore called this
        # native and re-reported 5; the FullyQualifiedErrorId here is the
        # job's own (`x`), so it must stay a PowerShell-level failure.
        @{ Name = 'job failure after native failure'
           Pre = ''
           Lines = @('cmd /c exit 5', "Start-Job { throw 'x' } | Wait-Job | Receive-Job")
           Expect = @(0, 5, 1) }
        # `$ErrorActionPreference = 'Stop'` makes PowerShell push an
        # ActionPreferenceStopException AHEAD of the record it stopped on,
        # and it is not an ErrorRecord. With
        # $PSNativeCommandUseErrorActionPreference also on, that wrapper is
        # what hides the ProgramExitedWithNonZeroCode underneath it, so the
        # classifier has to unwrap `.ErrorRecord` or a repeated native
        # failure reports 1 again. (5.1 has no such preference; the
        # assignment is inert there and the case still exercises `Stop`.)
        @{ Name = 'repeated native failure under ErrorActionPreference Stop'
           Pre = '$PSNativeCommandUseErrorActionPreference = $true; $ErrorActionPreference = ''Stop''; '
           Lines = @('cmd /c exit 5', 'cmd /c exit 5')
           Expect = @(0, 5, 5) }
        # StrictMode AND an empty $Error at the same time: `$Error[0]` is an
        # out-of-range ArrayList index there, which StrictMode 3.0+ turns
        # into a terminating error. `__ghostty_error_head` catches it, so
        # the marks alone cannot see the missing `.Count` guard — but the
        # caught exception is itself recorded, so the count can. The last
        # line reports what the user would see; the token is assembled at
        # runtime so it cannot match the child's echo of the line itself.
        @{ Name = 'prompt leaves $Error alone under StrictMode'
           Pre = 'Set-StrictMode -Version Latest; '
           Lines = @('cmd /c exit 5', '$Error.Clear()', 'cmd /c exit 5',
                     '("ERR" + "COUNT=") + $Error.Count')
           Expect = @(0, 5, 0, 5, 0)
           ErrorCount = 0 }
    )

    # ── OSC 133 D for a prompt our wrapper did not draw ──────────────────
    #
    # A command that replaces `function prompt` (`. $PROFILE`, a theme
    # re-init) has its next prompt drawn by the user's function, so the
    # wrapper that writes D never runs. The line reader wraps the new
    # prompt, so every later line is back on the wrapper, and writes that
    # one prompt's D, after its text. These children read through a
    # stand-in reader: the hook needs a PSConsoleHostReadLine to call.
    $dCases += @(
        # The failure that did the replacing keeps its own code, and the
        # D lands after the replaced prompt, ahead of its cwd, P and B.
        @{ Name = 'native failure that replaced the prompt'
           Pre = ''
           Reader = $true
           Lines = @("function global:prompt { 'RE' + 'PLACED> ' }; cmd /c exit 5",
                     'cmd /c exit 5', 'Get-Date | Out-Null')
           Expect = @(0, 5, 5, 0)
           Pattern = "REPLACED> $([char]27)\]133;D;5;aid=\d+$([char]7)$([char]27)\]7;file://[^$([char]7)]+$([char]7)$([regex]::Escape($modeReset))$([char]27)\]133;P;k=i;redraw=0$([char]7)$([regex]::Escape($B))" }
        # The replacing prompt ran a native of its own, which moved
        # $LASTEXITCODE; the failure can then only report 1.
        @{ Name = 'native failure under a prompt that runs a native'
           Pre = ''
           Reader = $true
           Lines = @("function global:prompt { `$null = cmd /c exit 0; 'NAT' + 'IVE> ' }; cmd /c exit 5",
                     'Get-Date | Out-Null')
           Expect = @(0, 1, 0) }
        # A success stays 0 even though the prompt's native left 3 in
        # $LASTEXITCODE.
        @{ Name = 'success under a prompt whose native fails'
           Pre = ''
           Reader = $true
           Lines = @("function global:prompt { `$null = cmd /c exit 3; 'NAT' + 'IVE> ' }; Get-Date | Out-Null",
                     'Get-Date | Out-Null')
           Expect = @(0, 0, 0) }
        # A ReadOnly prompt cannot be wrapped, so every prompt after it is
        # the user's. The reader gives each one OSC 7, P and B but no D, which
        # would make every command copy the prompt's text as its output, and
        # leaves nothing in $Error but the user's own throw.
        @{ Name = 'ReadOnly prompt'
           Pre = ''
           Reader = $true
           Lines = @("Set-Item function:prompt -Value { 'LOCKED> ' } -Options ReadOnly -Force",
                     '$Error.Clear()', 'cmd /c exit 5', 'cmd /c exit 5',
                     'Get-Date | Out-Null', "throw 'x'",
                     '("ERR" + "COUNT=") + $Error.Count')
           Expect = @(0)
           Pattern = "LOCKED> $([char]27)\]7;file://[^$([char]7)]+$([char]7)$([regex]::Escape($modeReset))$([char]27)\]133;P;k=i;redraw=0$([char]7)$([regex]::Escape($B))"
           ErrorCount = 1 }
        # Likewise a deleted prompt, which the wrapper leaves deleted: the
        # host draws its own default prompt on every line.
        @{ Name = 'deleted prompt'
           Pre = ''
           Reader = $true
           Lines = @('Remove-Item function:prompt; cmd /c exit 5',
                     'cmd /c exit 5', 'Get-Date | Out-Null')
           Expect = @(0)
           Pattern = "$([char]27)\]7;file://[^$([char]7)]+$([char]7)$([regex]::Escape($modeReset))$([char]27)\]133;P;k=i;redraw=0$([char]7)$([regex]::Escape($B))" }
        # A script that calls the reader itself (here for `answer`) is not
        # the host's read and gets no D; a D there would end the command
        # that is still running.
        @{ Name = "script's own reader call"
           Pre = ''
           Reader = $true
           Lines = @("function global:prompt { 'RE' + 'PLACED> ' }; cmd /c exit 5",
                     '$null = PSConsoleHostReadLine', 'answer',
                     'Get-Date | Out-Null')
           Expect = @(0, 5, 0, 0) }
    )

    foreach ($case in $dCases) {
        $childOut = Invoke-NocttyInjectedChild -CaseName $case.Name `
            -Preamble $case.Pre `
            -Lines (@($case.Lines) + @('exit')) `
            -WithoutPSReadLine `
            -StandInReader:([bool]$case.Reader)
        $shown = $childOut -replace [char]27, '<ESC>'
        $marks = @([regex]::Matches($childOut, ']133;D;(\d+);') |
            ForEach-Object { [int]$_.Groups[1].Value })
        $where = "[$($case.Name)]"
        Assert-True ((($marks) -join ',') -eq (($case.Expect) -join ',')) `
            "$where OSC 133 D sequence was $($marks -join ','), expected $($case.Expect -join ','): $shown"
        Assert-True ($childOut.Contains('NOCTTYPROBE> ')) "$where Injected block replaced the user's prompt: $shown"
        if ($case.ContainsKey('Pattern')) {
            Assert-True ($childOut -match $case.Pattern) "$where Marks after the replaced prompt were out of order: $shown"
        }
        if ($case.ContainsKey('ErrorCount')) {
            $counted = [regex]::Match($childOut, 'ERRCOUNT=(\d+)')
            Assert-True ($counted.Success) "$where Child never reported the error count: $shown"
            Assert-True ([int]$counted.Groups[1].Value -eq $case.ErrorCount) `
                "$where Prompt left $($counted.Groups[1].Value) record(s) in the child's error list, expected $($case.ErrorCount): $shown"
        }
    }

    Write-Output "PASS powershell shell integration: $script:AssertionCount assertions passed"
} finally {
    [Console]::SetOut($script:OriginalOut)
    Pop-Location -ErrorAction SilentlyContinue
    $function:global:prompt = $script:OriginalPrompt
    # The integration's hooks are global aliases; do not leave them behind in
    # a session that ran this harness, nor the stand-in line reader.
    foreach ($alias in @('prompt', 'PSConsoleHostReadLine')) {
        $installed = Get-Alias -Name $alias -Scope Global -ErrorAction Ignore
        if ($null -ne $installed -and $installed.Definition -like '__ghostty_*') {
            Remove-Item -LiteralPath "Alias:\$alias" -Force -ErrorAction SilentlyContinue
        }
    }
    Remove-Variable -Name '__noctty_test_status', '__noctty_test_next_line' -Scope Global -ErrorAction Ignore
    if ($script:PSReadLineImported) {
        Set-PSReadLineOption -AddToHistoryHandler $script:OriginalAddToHistoryHandler
    }
    if ($null -ne $script:OriginalHistoryOptions) {
        Set-PSReadLineOption @script:OriginalHistoryOptions
    }
    if ($null -eq $script:OriginalFeatures) {
        Remove-Item Env:GHOSTTY_SHELL_FEATURES -ErrorAction SilentlyContinue
    } else {
        $env:GHOSTTY_SHELL_FEATURES = $script:OriginalFeatures
    }
    Remove-Item -LiteralPath $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue
}

} finally {
    Assert-WindowsHarnessHistoryGuard -Guard $windowsHarnessHistoryGuard
}
