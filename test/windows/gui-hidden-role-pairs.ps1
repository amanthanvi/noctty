param(
    [ValidateRange(5, 90)] [int] $TimeoutSeconds = 30,
    [switch] $NoKey
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $repoRoot 'scripts\interactive-win11-lib.ps1')

if (-not $env:NOCTTY_GUI_HIDDEN_DESKTOP -or -not $env:NOCTTY_THREAD_ROLE_DUMP) {
    throw 'The role-pairs leaf requires the hidden runner and its dump directory.'
}

$harness = Initialize-InteractiveWin11Sandbox -RepoRoot $repoRoot -SandboxName 'role-pairs'
$layout = $harness.Layout
$exePath = Get-InteractiveWin11ExePath -RepoRoot $repoRoot
$launchArgs = @(Get-InteractiveWin11LaunchArguments -Layout $layout) + @('--confirm-close-surface=false')

# cmd expands $E to ESC and $G to >. Its prompt changes the host title through the PTY,
# so seeing the private marker proves shell output reached noctty before the key is posted.
$promptTitle = 'noctty-role-prompt-' + $layout.SandboxId
$env:PROMPT = '$E[2J$E[Hhttps://preview.invalid/link $E]2;' + $promptTitle + '$E\$G'
$process = Start-InteractiveWin11HostedProcess -FilePath $exePath -ArgumentList $launchArgs -WorkingDirectory $repoRoot `
    -RedirectStandardError (Join-Path $layout.Logs 'role-pairs-stderr.log')
$processHandle = $process.Handle
try {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    Wait-InteractiveWin11Until -Deadline $deadline -Description 'role-pairs cmd prompt' -Process $process -Condition {
        $hosts = @([InteractiveWin11HostedLaunch]::HostWindows($process.Id))
        $hosts.Count -eq 1 -and [InteractiveWin11HostedLaunch]::HostTitleContains($hosts[0], $process.Id, $promptTitle) -and
            @([InteractiveWin11HostedLaunch]::SurfaceWindows($hosts[0], $process.Id)).Count -eq 1
    }

    $hosts = @([InteractiveWin11HostedLaunch]::HostWindows($process.Id))
    if ($hosts.Count -ne 1) { throw 'The role-pairs host disappeared or is ambiguous.' }
    $surfaces = @([InteractiveWin11HostedLaunch]::SurfaceWindows($hosts[0], $process.Id))
    if ($surfaces.Count -ne 1) { throw 'The role-pairs terminal surface disappeared or is ambiguous.' }

    # A posted move doesn't move the physical pointer. TrackMouseEvent can
    # send WM_MOUSELEAVE before a poll sees the child. Observe SHOW and HIDE
    # in order for this process and just this host's preview (control 1916).
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LinkPreviewProbe {
    delegate void Event(IntPtr hook, uint kind, IntPtr hwnd, int obj, int child, uint thread, uint time);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint first, uint last, IntPtr module, Event callback, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] public static extern bool UnhookWinEvent(IntPtr hook);
    [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr parent, int id);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hwnd);
    static readonly Event callback = Observe;
    static IntPtr host;
    public static IntPtr Preview;
    public static bool Hidden;
    public static IntPtr Watch(IntPtr parent, uint pid) {
        host = parent;
        return SetWinEventHook(0x8002, 0x8003, IntPtr.Zero, callback, pid, 0, 0);
    }
    static void Observe(IntPtr hook, uint kind, IntPtr hwnd, int obj, int child, uint thread, uint time) {
        if (obj != 0 || child != 0 || hwnd == IntPtr.Zero || hwnd != GetDlgItem(host, 1916)) return;
        if (kind == 0x8002) { Preview = hwnd; Hidden = false; }
        if (kind == 0x8003 && hwnd == Preview) Hidden = true;
    }
}
'@
    $hook = [LinkPreviewProbe]::Watch($hosts[0], $process.Id)
    if ($hook -eq [IntPtr]::Zero) { throw 'Cannot observe link preview window events.' }
    try {
        # No preview can satisfy the positive oracle over a blank row.
        Invoke-InteractiveWin11PostMessage -Hwnd $surfaces[0] -Message 0x200 -WParam ([UIntPtr]8) `
            -LParam ([IntPtr]((120 -shl 16) + 65)) -Deadline $deadline -Description 'Ctrl over blank row' -Process $process
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.Application]::DoEvents()
        if ([LinkPreviewProbe]::Preview -ne [IntPtr]::Zero) { throw 'Blank space showed a link preview.' }
        Invoke-InteractiveWin11PostMessage -Hwnd $surfaces[0] -Message 0x200 -WParam ([UIntPtr]8) `
            -LParam ([IntPtr]((8 -shl 16) + 65)) -Deadline $deadline -Description 'Ctrl over URL' -Process $process
        Wait-InteractiveWin11Until -Deadline $deadline -Description 'link preview show' -Process $process -Condition {
            [System.Windows.Forms.Application]::DoEvents()
            [LinkPreviewProbe]::Preview -ne [IntPtr]::Zero
        }
        Invoke-InteractiveWin11PostMessage -Hwnd $surfaces[0] -Message 0x2A3 -Deadline $deadline -Description 'leave pane' -Process $process
        Wait-InteractiveWin11Until -Deadline $deadline -Description 'link preview hide' -Process $process -Condition {
            [System.Windows.Forms.Application]::DoEvents()
            [LinkPreviewProbe]::Hidden -and -not [LinkPreviewProbe]::IsWindowVisible([LinkPreviewProbe]::Preview)
        }
    } finally {
        [void][LinkPreviewProbe]::UnhookWinEvent($hook)
    }

    if (-not $NoKey) {
        Invoke-InteractiveWin11PostLetter -Hwnd $surfaces[0] -VirtualKey 0x41 -Deadline $deadline -Process $process
    }
    Start-Sleep -Seconds 2

    $closeDeadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    Invoke-InteractiveWin11PostMessage -Hwnd $hosts[0] -Message 0x0010 -Deadline $closeDeadline -Description 'role-pairs WM_CLOSE' -Process $process
    Wait-InteractiveWin11Until -Deadline $closeDeadline -Description 'role-pairs graceful exit' -Condition { $process.HasExited }
    $code = Get-InteractiveWin11ProcessExitCode -Process $process -ProcessHandle $processHandle
    if ($code -ne 0) { throw "The role-pairs copy exited with code $code." }
}
finally {
    # The runner owns the job, including cleanup on a timeout.
    $process.Dispose()
}
