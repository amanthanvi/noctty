#requires -Version 7.0
<#
On a private desktop, verify that font changes resize the grid while
reset_window_size still uses the configured columns at the new font.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Bin,
    [Parameter(Mandatory)] [string] $Run,
    [string] $DesktopName,
    [switch] $Driver
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'hidden-win11-local-lib.ps1')
$prefix = 'noctty-zoom-'
if (-not $Driver) {
    Invoke-LocalHiddenDriver -Script $PSCommandPath -Bin $Bin -Run $Run -DesktopPrefix $prefix `
        -TimeoutSeconds 90 -Label 'Font zoom' -PassDesktopName -GuardClipboard -OmitIcon
    exit
}

Assert-LocalHiddenFixture $Bin $Run $DesktopName $prefix
$env:NOCTTY_INTERACTIVE_MEASURE_AUMID = '1'
$env:XDG_CONFIG_HOME = $env:XDG_STATE_HOME = $env:XDG_CACHE_HOME = $env:LOCALAPPDATA
$env:HOME = $env:USERPROFILE = $Run
$cmd = Join-Path ([Environment]::SystemDirectory) 'cmd.exe'
$exe = Join-Path $Bin 'noctty.exe'
@(
    "command = direct:$cmd /D", "working-directory = $Run", 'shell-integration = none',
    'clipboard-read = deny', 'clipboard-write = deny', 'copy-on-select = false',
    'auto-update = off', 'desktop-notifications = false', 'confirm-close-surface = false',
    'window-width = 60', 'window-height = 18', 'font-size = 12', 'keybind = clear',
    'keybind = f8=reset_window_size', 'keybind = f9=decrease_font_size:3', 'keybind = f10=reset_font_size'
) | Set-Content -LiteralPath (Join-Path $Bin 'config.ghostty')

# Wait for ConPTY to observe each grid change before measuring the frame.
$probe = Join-Path $Run 'columns.ps1'
@'
$last = 0
while ($true) {
    $cols = [Console]::WindowWidth
    if ($last -ne $cols) {
        [IO.File]::WriteAllText((Join-Path $PSScriptRoot 'columns'), "$cols")
        $last = $cols
    }
    Start-Sleep -Milliseconds 40
}
'@ | Set-Content -LiteralPath $probe
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class ZoomFrame {
    [StructLayout(LayoutKind.Sequential)] struct Rect { public int left, top, right, bottom; }
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr hwnd, out Rect rect);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int w, int h, uint flags);
    public static int[] Size(IntPtr hwnd) {
        if (!GetClientRect(hwnd, out Rect r)) throw new Exception("GetClientRect failed");
        return new int[] {r.right - r.left, r.bottom - r.top};
    }
    public static void Resize(IntPtr hwnd, int width) {
        if (!SetWindowPos(hwnd, IntPtr.Zero, 0, 0, width, 550, 0x16)) throw new Exception("SetWindowPos failed");
    }
}
'@

$samples = [ordered]@{}
function Wait-Grid([string] $Step, [scriptblock] $Ready) {
    $script:stage = $Step
    if (-not (Wait-Until {
        $cols = [int](Get-Content -LiteralPath (Join-Path $Run 'columns') -Raw -ErrorAction SilentlyContinue)
        if ($cols -gt 0 -and (& $Ready $cols)) {
            $width, $height = [ZoomFrame]::Size($hwnd)
            $samples[$Step] = @{ Columns = $cols; Width = $width; Height = $height }
            return $true
        }
    } 10)) { throw 'Grid did not reach the expected width.' }
}
$stage = 'launch'
$pi = $null
try {
    $line = '"{0}" --single-instance=false --window-save-state=never -e "{1}" -NoProfile -NonInteractive -File "{2}"' -f `
        $exe, (Join-Path $PSHOME 'pwsh.exe'), $probe
    $pi = [HiddenLocal]::Spawn($exe, $line, $Run, "WinSta0\$DesktopName")
    if (-not (Wait-Until { [HiddenLocal]::Hosts($pi.pid).Count -eq 1 } 20)) { throw 'No host.' }
    $hwnd = [HiddenLocal]::Hosts($pi.pid)[0]
    if ([HiddenLocal]::WindowDesktop($hwnd) -cne $DesktopName) { throw 'Wrong desktop.' }
    if (-not (Wait-Until { [HiddenLocal]::Surfaces($hwnd).Count -eq 1 })) { throw 'No pane.' }
    $pane = [HiddenLocal]::Surfaces($hwnd)[0]
    Wait-Grid 'Initial' { param($n) $n -gt 40 }
    $delta = if ($samples.Initial.Width -gt 800) { -[int]($samples.Initial.Width * 0.4) } else { 240 }
    [ZoomFrame]::Resize($hwnd, $samples.Initial.Width + $delta)
    Wait-Grid 'Resized' { param($n) [Math]::Abs($n - $samples.Initial.Columns) -gt 3 }
    [HiddenLocal]::PostSurfaceKey($pane, $pi.pid, $DesktopName, 0x78)
    Wait-Grid 'Zoom' { param($n) $n -ne $samples.Resized.Columns }
    if ($samples.Zoom.Width -ne $samples.Resized.Width -or $samples.Zoom.Height -ne $samples.Resized.Height -or
        $samples.Zoom.Columns -le $samples.Resized.Columns) { throw 'Zoom did not grow the grid in place.' }

    [HiddenLocal]::PostSurfaceKey($pane, $pi.pid, $DesktopName, 0x77)
    Wait-Grid 'WindowReset' {
        param($n)
        [Math]::Abs($n - $samples.Initial.Columns) -le 1 -and [ZoomFrame]::Size($hwnd)[0] -ne $samples.Zoom.Width
    }
    if ($samples.WindowReset.Width -ge $samples.Initial.Width) { throw 'Reset used the old font.' }

    [HiddenLocal]::PostSurfaceKey($pane, $pi.pid, $DesktopName, 0x79)
    Wait-Grid 'FontReset' { param($n) $n -lt $samples.WindowReset.Columns }
    if ($samples.FontReset.Width -ne $samples.WindowReset.Width -or
        $samples.FontReset.Height -ne $samples.WindowReset.Height) { throw 'Font reset resized the window.' }
    $stage = 'pass'
} catch {
    $samples.Failure = @{ Line = $_.InvocationInfo.ScriptLineNumber; Type = $_.Exception.GetType().Name }
} finally {
    if ($pi) {
        [void][HiddenLocal]::CloseHandle($pi.thread)
        [void][HiddenLocal]::CloseHandle($pi.process)
    }
    $samples.Stage = $stage
    $samples | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $Run 'zoom.json')
}
if ($stage -ne 'pass') { exit 1 }
