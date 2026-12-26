# PKG-23's Ctrl+click harness: test/windows/hidden-win11-pkg23-ctrl-click.ps1 starts a portable copy of the Debug
# measurement build on a private desktop, Ctrl+clicks row 0 while cmd streams numbered URLs, and counts the opens the
# Debug open-URL trace seam records. Checked here, with no noctty started: what the harness may do (patterns over its
# code with the comments removed, each with a mutation that must fail it).
$pkg23Script = Join-Path $repoRoot 'test\windows\hidden-win11-pkg23-ctrl-click.ps1'
$pkg23Raw = Get-Content -LiteralPath $pkg23Script -Raw
$pkg23Text = (Remove-PowerShellComments $pkg23Raw).Replace("`r`n", "`n")
$pkg23Fragment = $script:CurrentContractFragment

function Add-Pkg23Failure([string] $Description, [string] $Detail) {
    Add-ContractFailure -Description $Description -SourceFragment $pkg23Fragment -Detail $Detail
}

# The text with the first occurrence of `$Old` replaced, or $null when `$Old` is not there.
function Get-Pkg23Mutated([string] $Text, [string] $Old, [string] $New) {
    $at = $Text.IndexOf($Old, [StringComparison]::Ordinal)
    if ($at -lt 0) { return $null }
    return $Text.Substring(0, $at) + $New + $Text.Substring($at + $Old.Length)
}

# A rule holds when its pattern matches the text and does not match the text with its mutation.
function Assert-Pkg23Rules([string] $Text, [object[]] $Rules, [string] $Label) {
    foreach ($rule in $Rules) {
        if ($Text -notmatch $rule.Pattern) { Add-Pkg23Failure "${Label}: $($rule.Description)" 'The pattern does not match.'; continue }
        $mutated = Get-Pkg23Mutated $Text $rule.Mutation[0] $rule.Mutation[1]
        if ($null -eq $mutated -or $mutated -ceq $Text) { Add-Pkg23Failure "${Label}: $($rule.Description)" 'The mutation changes nothing.'; continue }
        if ($mutated -match $rule.Pattern) { Add-Pkg23Failure "${Label}: $($rule.Description)" 'The rule accepts its mutation.' }
    }
}

# Only Debug intercepts URL opens. Check the receipt before the first driver
# invocation, independently of the driver's check of the copy's own +version.
$pkg23BeforeDriver = ($pkg23Text -split '\bInvoke-LocalHiddenDriver\b', 2)[0]
Assert-Pkg23Rules $pkg23BeforeDriver @(
    @{
        Description = 'the outer half validates the measurement build and refuses a non-Debug receipt before launch'
        Pattern = '\$exe = Get-InteractiveWin11MeasureExePath -RepoRoot \$MeasureRepo\s+' +
            'Assert-InteractiveWin11MeasureBuild -RepoRoot \$MeasureRepo -ExePath \$exe\s+' +
            '\$layout = Get-InteractiveWin11MeasureLayout -RepoRoot \$MeasureRepo\s+' +
            '\$receipt = Get-Content -LiteralPath \$layout\.Receipt -Raw \| ConvertFrom-Json\s+' +
            'if \(-not \[string\]::Equals\(\[string\]\$receipt\.Optimize, ''Debug'', \[StringComparison\]::Ordinal\)\) \{\s+' +
            'Write-Host ''[^'']*''\s+exit 4\s*\}'
        Mutation = @('$receipt.Optimize', '''Debug''')
    }
) 'hidden-win11-pkg23-ctrl-click.ps1'

# What the harness may do.
$pkg23Rules = @(
    @{
        Description = 'it uses no real input, foreground or desktop switch, clipboard, shell open, process start of its own, or recursive delete'
        Pattern = '(?s)\A(?!.*(?:SendInput|keybd_event|mouse_event|SetForegroundWindow|SetActiveWindow|BringWindowToTop|SwitchDesktop|Set-Clipboard|Get-Clipboard|SetClipboardData|OpenClipboard|shell32|Start-Process|Diagnostics\.Process\]::Start|Invoke-Item|Register-Default|Remove-Item\s+-Recurse))'
        Mutation = @('[Pkg23Native]::CtrlClick($Pane, $script:parkX, $script:parkY, $X, $Y)', '[Pkg23Native]::CtrlClick($Pane, $script:parkX, $script:parkY, $X, $Y); Start-Process notepad')
    }
    @{
        Description = 'before the driver, the outer half checks the seam in the source the measurement build was made from, and a problem exits 4'
        Pattern = '(?s)\$layout = Get-InteractiveWin11MeasureLayout -RepoRoot \$MeasureRepo.*?\$seamProblems = Get-Pkg23SeamProblems \(\[IO\.File\]::ReadAllText\(\(Join-Path \$layout\.Source ''src\\apprt\\win32\\app\.zig''\)\)\) `\s+\(\[IO\.File\]::ReadAllText\(\(Join-Path \$layout\.Source ''src\\apprt\\win32\.zig''\)\)\)\s+if \(\$seamProblems\.Count -ne 0\) \{[^}]*?exit 4\s*\}.*?Invoke-LocalHiddenDriver -Script'
        Mutation = @('if ($seamProblems.Count -ne 0) {', 'if ($false) {')
    }
    @{
        Description = 'the driver refuses a non-Debug copy before running any click set'
        Pattern = 'function Invoke-Pkg23Driver \{\s+\$results\.Stage = ''build-mode''\s+' +
            '\$buildMode = Get-Pkg23BuildMode\s+\$results\.BuildMode = \$buildMode\s+' +
            'if \(-not \[string\]::Equals\(\$buildMode, ''Debug'', \[StringComparison\]::Ordinal\)\) ' +
            '\{ \$results\.Stage = ''dry-failed''; return \}\s+foreach \(\$name in \$setNames\)'
        Mutation = @('$buildMode = Get-Pkg23BuildMode', '$buildMode = ''Debug''')
    }
    @{
        Description = 'the copy is the measurement AUMID''s: the variable is set before the launch'
        Pattern = '(?s)\$env:NOCTTY_INTERACTIVE_MEASURE_AUMID = ''1''.*?\[HiddenLocal\]::Spawn\(\$exe, \$line'
        Mutation = @("`$env:NOCTTY_INTERACTIVE_MEASURE_AUMID = '1'", "`$env:NOCTTY_INTERACTIVE_MEASURE_AUMID = '0'")
    }
    @{
        Description = 'the driver runs on its own private desktop with the clipboard guarded and a copy without noctty.ico'
        Pattern = 'Invoke-LocalHiddenDriver -Script \$PSCommandPath -Bin \(Split-Path -Parent \$exe\) -Run \$Run -DesktopPrefix \$desktopPrefix `\s+-TimeoutSeconds \$DriverTimeoutSeconds -Label ''PKG-23 driver'' -PassDesktopName -GuardClipboard -OmitIcon'
        Mutation = @('-PassDesktopName -GuardClipboard -OmitIcon', '-PassDesktopName -OmitIcon')
    }
    @{
        Description = 'the outer half exits 3 when a new jump-list file or a reparse point appears'
        Pattern = '(?s)\$newJump = @\(Get-Pkg23NewJumpListFiles \$jumpBefore \$since\)\.Count\s+\$reparse = Get-Pkg23ReparsePointCount \$Run.*?-or \$newJump -ne 0 -or \$reparse -ne 0\) \{[^}]*?exit 3'
        Mutation = @(' -or $reparse -ne 0) {', ') {')
    }
    @{
        Description = 'the driver admits only the fresh portable copy on its named desktop before anything else'
        Pattern = '(?s)\A(?:(?!\[HiddenLocal\]::Spawn).)*?\nAssert-LocalHiddenFixture \$Bin \$Run \$DesktopName \$desktopPrefix\n'
        Mutation = @("`nAssert-LocalHiddenFixture `$Bin `$Run `$DesktopName `$desktopPrefix`n", "`n")
    }
    @{
        Description = 'the copy runs System32''s cmd.exe directly with /D (no AutoRun), no shell integration, its own class, single-instance off'
        Pattern = '(?s)\$classToken = \[guid\]::NewGuid\(\)\.ToString\(''N''\).*?"command = direct:\$cmd /D /C pkg23-stream-\$Name\.cmd", "working-directory = \$Bin", ''shell-integration = none'',\s+''single-instance = false'', "class = noctty-test-pkg23-\$classToken"'
        Mutation = @('"command = direct:$cmd /D /C pkg23-stream-$Name.cmd"', '"command = cmd.exe /C pkg23-stream-$Name.cmd"')
    }
    @{
        Description = 'the copy denies the clipboard, copies nothing on select, checks no update, and keeps no scrollback'
        Pattern = '''copy-on-select = false'', ''clipboard-read = deny'', ''clipboard-write = deny'',\s+''auto-update = off'', ''desktop-notifications = false'', ''keybind = clear'', ''scrollback-limit = 0'','
        Mutation = @("'scrollback-limit = 0'", "'scrollback-limit = 10000000'")
    }
    @{
        Description = 'every URL in the harness names the reserved pkg23.invalid host'
        Pattern = '(?s)\A(?!.*https?://(?!pkg23\\?\.inv))'
        Mutation = @('do echo https://pkg23.invalid/%%i', 'do echo https://example.com/%%i')
    }
    @{
        Description = 'the trace variable names a file inside the run and is set before the only launch, which carries no command, config file or -e'
        Pattern = '(?s)\$work = Join-Path \$Run ''pkg23''.*?\$tracePath = Join-Path \$traceDir ''open-url\.txt''.*?\$env:NOCTTY_WIN32_OPEN_URL_TRACE_FILE = \$tracePath\s+\$line = ''"\{0\}" --single-instance=false --window-save-state=never'' -f \$exe\s+\$launchBefore = \[Pkg23Native\]::JobTotalProcesses\(\)\s+\$script:noctty = \[HiddenLocal\]::Spawn\(\$exe, \$line'
        Mutation = @("--single-instance=false --window-save-state=never' -f `$exe", "--single-instance=false' -f `$exe")
    }
    @{
        Description = 'one dry click is checked before the stream starts, and a failed one returns before the stream''s key'
        Pattern = '(?s)Send-Pkg23Click \$pane \$x \$y\s+\$dry = Wait-Pkg23Record 5000.*?\$R\.DryClick = Get-Pkg23DryVerdict \$dry\.Bytes \$BuildMode \$before \$after \$newNames \$launchProcesses.*?if \(-not \$R\.DryClick\.Passed\) \{ \$R\.Stage = ''dry-failed''; return \}.*?PostSurfaceKey\(\$pane'
        Mutation = @("if (-not `$R.DryClick.Passed) { `$R.Stage = 'dry-failed'; return }", "if (-not `$R.DryClick.Passed) { `$R.Stage = 'dry-failed' }")
    }
    @{
        Description = 'a click goes only to the owned pane of the copy on the private desktop'
        Pattern = 'if \(\[Pkg23Native\]::Owner\(\$Pane\) -ne \$script:noctty\.pid -or \[Pkg23Native\]::ClassOf\(\$Pane\) -cne ''noctty\.win32'' -or\s+\[HiddenLocal\]::WindowDesktop\(\$Pane\) -cne \$DesktopName\) \{ throw'
        Mutation = @("[Pkg23Native]::ClassOf(`$Pane) -cne 'noctty.win32' -or", '')
    }
)
Assert-Pkg23Rules $pkg23Text $pkg23Rules 'hidden-win11-pkg23-ctrl-click.ps1'
