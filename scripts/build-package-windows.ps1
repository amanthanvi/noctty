[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Version,

    [string]$Architecture = $null,

    [ValidateSet("Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall")]
    [string]$Optimize,

    [switch]$RequireInstaller,

    [switch]$RequirePinnedInnoSetup,

    [switch]$SkipInstaller,

    [switch]$RequireSigning,

    [switch]$RequireConPty,

    [switch]$RequireSymbols
)

# Packaging does not support WhatIf: under it New-Item, Copy-Item and
# Set-Content only simulate while other steps are real, which would leave a
# partial build behind. An explicit -WhatIf is already a binding error (no
# SupportsShouldProcess); this refuses an inherited $WhatIfPreference before
# any side effect.
if ($WhatIfPreference) {
    throw 'Packaging does not support WhatIf; run it without -WhatIf and with $WhatIfPreference off.'
}

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "common.ps1")
. (Join-Path $PSScriptRoot "windows-architecture.ps1")
. (Join-Path $PSScriptRoot "windows-build-capabilities.ps1")

$archInfo = Get-WindowsPackageArchitecture -Architecture $(if ($Architecture) { $Architecture } else { Get-DefaultWindowsPackageArchitecture })
$repoRoot = Get-RepoRoot
$zigOutBin = Join-Path $repoRoot "zig-out/bin"
$buildCapabilitiesPath = Join-Path $zigOutBin "noctty-build-capabilities.json"
# Paths under zig-out\bin, as in scripts/package-windows.ps1.
$runtimeFiles = @(
    "noctty.com",
    "noctty.exe",
    # The ghostty-vt.dll placeholder (src/build/GhosttyVtStub.zig), not
    # libghostty-vt: it exports nothing and fails to load. The portable
    # updater of 1.3.125 to 1.3.136 refuses a ZIP without a ghostty-vt.dll.
    # Never stage zig-out\bin\ghostty-vt.dll, the -Demit-lib-vt=true library:
    # portable_zip_carries_legacy_entries in src/update/portable_apply.zig
    # says when the placeholder goes.
    "ghostty-vt-stub\ghostty-vt.dll",
    "noctty-terminal-handoff-proxy.dll"
)

# The PFX settings are for package-windows.ps1's signtool calls alone. The
# try below takes them out of this process's environment while zig build
# runs, so the build and its children (the ConPTY staging step) do not
# inherit them. The caller's values come back for the packager, which takes
# them out again around its own children, and again in the finally, so an
# in-process caller keeps them whatever happens. On Windows PowerShell 5.1
# and PowerShell 7.0 to 7.4 an explicitly empty setting comes back absent:
# their .NET cannot set an empty variable. PowerShell 7.5 and later give it
# back empty. Either way an empty setting counts as unset.
$signingPfxSettingNames = @("WINDOWS_CODESIGN_PFX_PATH", "WINDOWS_CODESIGN_PFX_BASE64", "WINDOWS_CODESIGN_PFX_PASSWORD")
$callerSigningPfxSettings = @{}
foreach ($name in $signingPfxSettingNames) {
    $callerSigningPfxSettings[$name] = [Environment]::GetEnvironmentVariable($name)
}

function Restore-CallerSigningPfxSettings {
    # An absent setting is removed, never set from $null, which leaves it
    # defined and empty (GUI-HIDDEN-ROLE-ENV-01).
    foreach ($name in $signingPfxSettingNames) {
        if ($null -eq $callerSigningPfxSettings[$name]) {
            Remove-Item -LiteralPath "Env:$name" -ErrorAction Ignore -WhatIf:$false -Confirm:$false
        } else {
            [Environment]::SetEnvironmentVariable($name, $callerSigningPfxSettings[$name])
        }
    }
}

Push-Location $repoRoot
try {
    # -WhatIf:$false and -Confirm:$false: no caller preference may make the
    # removal conditional, and zig build does not start while a setting
    # remains.
    foreach ($name in $signingPfxSettingNames) {
        Remove-Item -LiteralPath "Env:$name" -ErrorAction Ignore -WhatIf:$false -Confirm:$false
        if (Test-Path -LiteralPath "Env:$name") {
            throw "$name is still in the environment; refusing to start zig build with it."
        }
    }
    if ([string]::IsNullOrWhiteSpace($Optimize)) {
        Write-Warning "-Optimize was omitted; packaging a Debug build. Pass -Optimize ReleaseFast for release parity."
    }
    $buildArgs = @(
        "build",
        "-Demit-exe=true",
        "-Dtarget=$($archInfo.ZigTarget)",
        "-Dcpu=baseline",
        "-Dstrip=false",
        "-Dcustom-shaders=true",
        "-Dversion-string=$Version"
    )
    if (-not [string]::IsNullOrWhiteSpace($Optimize)) {
        $buildArgs += "-Doptimize=$Optimize"
    }

    Write-Host "Build phase: $($archInfo.Name) ($($archInfo.ZigTarget))"
    Remove-Item -LiteralPath $buildCapabilitiesPath -Force -ErrorAction SilentlyContinue
    & zig @buildArgs
    if ($LASTEXITCODE -ne 0) {
        throw "zig build failed for $($archInfo.Name) with exit code $LASTEXITCODE."
    }
    Write-WindowsBuildCapabilitiesManifest `
        -Path $buildCapabilitiesPath `
        -BinPath $zigOutBin `
        -Version $Version `
        -Architecture $archInfo.Name `
        -RuntimeFiles $runtimeFiles

    $packageArgs = @{
        Version = $Version
        Architecture = $archInfo.Name
        SkipBuild = $true
    }
    if ($RequireInstaller) {
        $packageArgs.RequireInstaller = $true
    }
    if ($RequirePinnedInnoSetup) {
        $packageArgs.RequirePinnedInnoSetup = $true
    }
    if ($SkipInstaller) {
        $packageArgs.SkipInstaller = $true
    }
    if ($RequireSigning) {
        $packageArgs.RequireSigning = $true
    }
    if ($RequireConPty) {
        $packageArgs.RequireConPty = $true
    }
    if ($RequireSymbols) {
        $packageArgs.RequireSymbols = $true
    }

    Write-Host "Package phase: $($archInfo.Name)"
    Restore-CallerSigningPfxSettings
    & (Join-Path $repoRoot "scripts/package-windows.ps1") @packageArgs
    if ($LASTEXITCODE -ne 0) {
        throw "package-windows.ps1 failed for $($archInfo.Name) with exit code $LASTEXITCODE."
    }
}
finally {
    Restore-CallerSigningPfxSettings
    Pop-Location
}
