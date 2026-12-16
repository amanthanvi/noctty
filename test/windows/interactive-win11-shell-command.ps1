param(
    [switch] $Rebuild,
    [switch] $ResetState,
    [int] $TimeoutSeconds = 15
)

. (Join-Path $PSScriptRoot '..\..\scripts\windows-harness-history.ps1')
$windowsHarnessHistoryGuard = Start-WindowsHarnessHistoryGuard -Harness 'interactive-win11-shell-command.ps1'
try {


$ErrorActionPreference = 'Stop'

if ($TimeoutSeconds -le 0) {
    throw 'TimeoutSeconds must be greater than 0.'
}

$launcherPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$libPath = Join-Path $repoRoot 'scripts\interactive-win11-lib.ps1'
. $libPath

$forwardedArgs = @('-TimeoutSeconds', $TimeoutSeconds.ToString())
if ($Rebuild) { $forwardedArgs += '-Rebuild' }
if ($ResetState) { $forwardedArgs += '-ResetState' }
Invoke-InteractiveWin11HarnessMain `
    -RepoRoot $repoRoot `
    -LauncherPath $launcherPath `
    -EnvironmentVariable 'NOCTTY_INTERACTIVE_WIN11_SHELL_COMMAND_BOOTSTRAPPED' `
    -ArgumentList $forwardedArgs

function Get-RequiredTextFile {
    param(
        [Parameter(Mandatory)] [string] $Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Missing expected output file: $Path"
    }

    return Get-Content -LiteralPath $Path -Raw
}

function Assert-Contains {
    param(
        [Parameter(Mandatory)] [string] $Text,
        [Parameter(Mandatory)] [string] $Expected,
        [Parameter(Mandatory)] [string] $Label
    )

    if ($Text.IndexOf($Expected, [System.StringComparison]::Ordinal) -lt 0) {
        throw "$Label missing expected text: $Expected"
    }
}

function Get-EscapedPowerShellLiteralPath {
    param(
        [Parameter(Mandatory)] [string] $Path
    )

    return $Path.Replace("'", "''")
}

function Invoke-AppShellRun {
    param(
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string[]] $ShellArgs,
        [Parameter(Mandatory)] [string] $StdoutPath,
        [Parameter(Mandatory)] [string] $StderrPath
    )

    Remove-Item -LiteralPath $StdoutPath, $StderrPath -ErrorAction SilentlyContinue

    $launchArgs = @(
        Get-InteractiveWin11ContainmentArguments
        '--single-instance=false'
        "--class=noctty-shell-command-$Name-$($layout.SandboxId)"
        '-e'
    ) + $ShellArgs

    # Hosted mode starts the copy through the hosted launcher (scripts/interactive-win11-lib.ps1), never Start-Process.
    $process = if ($env:NOCTTY_GUI_HIDDEN_DESKTOP) {
        Start-InteractiveWin11HostedProcess -FilePath $exePath -ArgumentList $launchArgs -WorkingDirectory $repoRoot `
            -RedirectStandardOutput $StdoutPath -RedirectStandardError $StderrPath
    }
    else {
        Start-Process `
            -FilePath $exePath `
            -ArgumentList $launchArgs `
            -WorkingDirectory $repoRoot `
            -RedirectStandardOutput $StdoutPath `
            -RedirectStandardError $StderrPath `
            -PassThru
    }
    $processHandle = $process.Handle

    try {
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            throw "noctty $Name run timed out after $TimeoutSeconds seconds"
        }

        $exitCode = Get-InteractiveWin11ProcessExitCode -Process $process -ProcessHandle $processHandle
        if ($exitCode -ne 0) {
            throw "noctty $Name run exited with code $exitCode"
        }

        $stderr = Get-InteractiveWin11TextFile -Path $StderrPath
        if ($stderr -match 'error starting IO thread:|panic: reached unreachable code') {
            throw "noctty $Name run reported a runtime failure"
        }

        return $stderr
    }
    finally {
        Stop-InteractiveWin11Process -Process $process -Contained
    }
}

$harness = Initialize-InteractiveWin11Sandbox -RepoRoot $repoRoot -SandboxName 'shell-command' -ResetState:$ResetState -IncludeResourcesDir
$repoRoot = $harness.RepoRoot
$layout = $harness.Layout

$exePath = Get-InteractiveWin11ExePath -RepoRoot $repoRoot
$buildInputs = Get-InteractiveWin11DefaultBuildInputs -RepoRoot $repoRoot
$launchAction = Get-InteractiveWin11LaunchAction -ExePath $exePath -Rebuild:$Rebuild -BuildInputs $buildInputs

if ($launchAction -eq 'build') {
    Invoke-InteractiveWin11Build -RepoRoot $repoRoot
}

Assert-InteractiveWin11ExeExists -ExePath $exePath

$exeDir = Split-Path -Parent $exePath
# Canonical (Test-InteractiveWin11SamePath): an 8.3 spelling of the copy's directory must not change the verdict.
$expectedCommandPath = Get-InteractiveWin11CanonicalPath (Join-Path $exeDir 'noctty.com')

$cmdResolvedPath = Join-Path $layout.Temp 'cmd-resolved.txt'
$cmdHelpPath = Join-Path $layout.Temp 'cmd-help.txt'
$cmdVersionPath = Join-Path $layout.Temp 'cmd-version.txt'
$cmdKeybindsPath = Join-Path $layout.Temp 'cmd-list-keybinds.txt'
$cmdColorsPath = Join-Path $layout.Temp 'cmd-list-colors.txt'
$cmdThemesPath = Join-Path $layout.Temp 'cmd-list-themes.txt'
$cmdPayloadPath = Join-Path $layout.Temp 'interactive-win11-shell-command.cmd'
$cmdStdoutPath = Join-Path $layout.Logs 'interactive-win11-shell-command-cmd-stdout.log'
$cmdStderrPath = Join-Path $layout.Logs 'interactive-win11-shell-command-cmd-stderr.log'

Remove-Item -LiteralPath $cmdResolvedPath, $cmdHelpPath, $cmdVersionPath, $cmdKeybindsPath, $cmdColorsPath, $cmdThemesPath, $cmdPayloadPath, $cmdStdoutPath, $cmdStderrPath -ErrorAction SilentlyContinue

# Hosted mode: the payload first waits (at most 30 s) until the runner has read this cmd's command line (its
# `shell-read-1.flag`), so a one-shot shell cannot exit unread (design §4.1, barriers).
$cmdBarrier = @()
if ($env:NOCTTY_GUI_HIDDEN_DESKTOP) {
    $cmdBarrierFlag = Join-Path $env:NOCTTY_GUI_HIDDEN_RUN 'shell-read-1.flag'
    $cmdBarrier = @(
        'set /a gui_hidden_wait=0'
        ':gui_hidden_barrier'
        "if exist `"$cmdBarrierFlag`" goto gui_hidden_go"
        'set /a gui_hidden_wait+=1'
        'if %gui_hidden_wait% geq 30 goto gui_hidden_go'
        'ping -n 2 127.0.0.1 >nul'
        'goto gui_hidden_barrier'
        ':gui_hidden_go'
    )
}
# Hosted mode: the payload refuses to run `noctty` unless its first PATH match is the staged copy's CLI, so a wrong
# resolution stops before anything runs (H2 on #740), not after the driver reads the resolution file.
$cmdResolutionGuard = @()
if ($env:NOCTTY_GUI_HIDDEN_DESKTOP) {
    if ($expectedCommandPath -match '[%^&|<>"!]') { throw 'The staged CLI''s path holds a character cmd would interpret.' }
    # cmd compares text only: `where` prints the PATH entry noctty put first (the copy's directory, as the launcher
    # started noctty from its canonical path), so a different spelling there refuses; it never admits.
    $cmdResolutionGuard = @(
        "set /p gui_hidden_first=<`"$cmdResolvedPath`""
        "if /i not `"%gui_hidden_first%`"==`"$expectedCommandPath`" exit /b 3"
    )
}
@(
    '@echo off'
    $cmdBarrier
    "where noctty > `"$cmdResolvedPath`" || exit /b 1"
    $cmdResolutionGuard
    "noctty +help > `"$cmdHelpPath`" || exit /b 1"
    "noctty +version > `"$cmdVersionPath`" || exit /b 1"
    "noctty +list-keybinds > `"$cmdKeybindsPath`" || exit /b 1"
    "noctty +list-colors > `"$cmdColorsPath`" || exit /b 1"
    "noctty +list-themes > `"$cmdThemesPath`" || exit /b 1"
) | Set-Content -LiteralPath $cmdPayloadPath -Encoding ASCII

# Hosted mode names System32's cmd.exe absolutely, so the runner can check the shell it observes.
$cmdShell = if ($env:NOCTTY_GUI_HIDDEN_DESKTOP) { Join-Path ([Environment]::GetFolderPath('System')) 'cmd.exe' } else { 'cmd.exe' }
$null = Invoke-AppShellRun `
    -Name 'cmd' `
    -ShellArgs @($cmdShell, '/d', '/c', $cmdPayloadPath) `
    -StdoutPath $cmdStdoutPath `
    -StderrPath $cmdStderrPath

$cmdResolved = @(Get-Content -LiteralPath $cmdResolvedPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
if ($cmdResolved.Count -lt 1) {
    throw "cmd run produced no command resolution output ($cmdResolvedPath)"
}
if (-not (Test-InteractiveWin11SamePath $cmdResolved[0] $expectedCommandPath)) {
    throw "cmd resolved unexpected first noctty command: $($cmdResolved[0])"
}
Assert-Contains -Text (Get-RequiredTextFile -Path $cmdHelpPath) -Expected 'Usage: noctty [+action] [options]' -Label 'cmd +help'
Assert-Contains -Text (Get-RequiredTextFile -Path $cmdVersionPath) -Expected 'Build Config' -Label 'cmd +version'
Assert-Contains -Text (Get-RequiredTextFile -Path $cmdKeybindsPath) -Expected 'keybind = ctrl+shift+,=reload_config' -Label 'cmd +list-keybinds'
Assert-Contains -Text (Get-RequiredTextFile -Path $cmdColorsPath) -Expected 'alice blue = #f0f8ff' -Label 'cmd +list-colors'
# The last line too: a plain list that is never flushed is cut short, and its first line alone still matches.
Assert-Contains -Text (Get-RequiredTextFile -Path $cmdColorsPath) -Expected 'YellowGreen = #9acd32' -Label 'cmd +list-colors (last line)'
Assert-Contains -Text (Get-RequiredTextFile -Path $cmdThemesPath) -Expected '0x96f (resources)' -Label 'cmd +list-themes'

$psResolvedPath = Join-Path $layout.Temp 'powershell-resolved.txt'
$psHelpPath = Join-Path $layout.Temp 'powershell-help.txt'
$psVersionPath = Join-Path $layout.Temp 'powershell-version.txt'
$psKeybindsPath = Join-Path $layout.Temp 'powershell-list-keybinds.txt'
$psColorsPath = Join-Path $layout.Temp 'powershell-list-colors.txt'
$psThemesPath = Join-Path $layout.Temp 'powershell-list-themes.txt'
$psPayloadPath = Join-Path $layout.Temp 'interactive-win11-shell-command.ps1'
$psStdoutPath = Join-Path $layout.Logs 'interactive-win11-shell-command-powershell-stdout.log'
$psStderrPath = Join-Path $layout.Logs 'interactive-win11-shell-command-powershell-stderr.log'
$psResolvedLiteral = Get-EscapedPowerShellLiteralPath -Path $psResolvedPath
$psHelpLiteral = Get-EscapedPowerShellLiteralPath -Path $psHelpPath
$psVersionLiteral = Get-EscapedPowerShellLiteralPath -Path $psVersionPath
$psKeybindsLiteral = Get-EscapedPowerShellLiteralPath -Path $psKeybindsPath
$psColorsLiteral = Get-EscapedPowerShellLiteralPath -Path $psColorsPath
$psThemesLiteral = Get-EscapedPowerShellLiteralPath -Path $psThemesPath

Remove-Item -LiteralPath $psResolvedPath, $psHelpPath, $psVersionPath, $psKeybindsPath, $psColorsPath, $psThemesPath, $psPayloadPath, $psStdoutPath, $psStderrPath -ErrorAction SilentlyContinue

$psResolutionGuard = @()
if ($env:NOCTTY_GUI_HIDDEN_DESKTOP) {
    $psExpectedLiteral = Get-EscapedPowerShellLiteralPath -Path $expectedCommandPath
    $psResolutionGuard = @("if (-not `$resolved -or -not [string]::Equals([IO.Path]::GetFullPath([string]`$resolved), '$psExpectedLiteral', [StringComparison]::OrdinalIgnoreCase)) { exit 3 }")
}
@(
    '$resolved = (Get-Command noctty).Source'
    "Set-Content -LiteralPath '$psResolvedLiteral' -Value `$resolved -Encoding UTF8"
    $psResolutionGuard
    '$help = noctty +help | Out-String'
    'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
    "Set-Content -LiteralPath '$psHelpLiteral' -Value `$help -Encoding UTF8"
    '$version = noctty +version | Out-String'
    'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
    "Set-Content -LiteralPath '$psVersionLiteral' -Value `$version -Encoding UTF8"
    '$keybinds = noctty +list-keybinds | Out-String'
    'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
    "Set-Content -LiteralPath '$psKeybindsLiteral' -Value `$keybinds -Encoding UTF8"
    '$colors = noctty +list-colors | Out-String'
    'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
    "Set-Content -LiteralPath '$psColorsLiteral' -Value `$colors -Encoding UTF8"
    '$themes = noctty +list-themes | Out-String'
    'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
    "Set-Content -LiteralPath '$psThemesLiteral' -Value `$themes -Encoding UTF8"
) | ForEach-Object -Begin { $psPayloadLines = [System.Collections.Generic.List[string]]::new() } -Process { $psPayloadLines.Add($_) } -End {
    # UTF-8 with a BOM: the payload runs under Windows PowerShell, which reads a BOM-less file in the ANSI code page,
    # so a non-ASCII path in it would change (CodeRabbit on #740). The resolution it writes is UTF-8 for the same reason.
    [IO.File]::WriteAllText($psPayloadPath, (($psPayloadLines -join "`r`n") + "`r`n"), [Text.UTF8Encoding]::new($true))
}

$null = Invoke-AppShellRun `
    -Name 'powershell' `
    -ShellArgs @('powershell.exe', '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $psPayloadPath) `
    -StdoutPath $psStdoutPath `
    -StderrPath $psStderrPath

$psResolved = (Get-RequiredTextFile -Path $psResolvedPath).Trim()
if (-not (Test-InteractiveWin11SamePath $psResolved $expectedCommandPath)) {
    throw "PowerShell resolved unexpected noctty command: $psResolved"
}
Assert-Contains -Text (Get-RequiredTextFile -Path $psHelpPath) -Expected 'Usage: noctty [+action] [options]' -Label 'PowerShell +help'
Assert-Contains -Text (Get-RequiredTextFile -Path $psVersionPath) -Expected 'Build Config' -Label 'PowerShell +version'
Assert-Contains -Text (Get-RequiredTextFile -Path $psKeybindsPath) -Expected 'keybind = ctrl+shift+,=reload_config' -Label 'PowerShell +list-keybinds'
Assert-Contains -Text (Get-RequiredTextFile -Path $psColorsPath) -Expected 'alice blue = #f0f8ff' -Label 'PowerShell +list-colors'
# The last line too: a plain list that is never flushed is cut short, and its first line alone still matches.
Assert-Contains -Text (Get-RequiredTextFile -Path $psColorsPath) -Expected 'YellowGreen = #9acd32' -Label 'PowerShell +list-colors (last line)'
Assert-Contains -Text (Get-RequiredTextFile -Path $psThemesPath) -Expected '0x96f (resources)' -Label 'PowerShell +list-themes'

Write-Host "interactive-win11 shell command validation: PASS (cmd=$cmdStdoutPath, powershell=$psStdoutPath)"

} finally {
    Assert-WindowsHarnessHistoryGuard -Guard $windowsHarnessHistoryGuard
}
