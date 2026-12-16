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

# First, so the refusal below stops the run whatever the caller's
# $ErrorActionPreference: under SilentlyContinue or Ignore a throw outside a
# try would be passed over.
$ErrorActionPreference = "Stop"
# Packaging does not support WhatIf; Assert-PackagingWithoutWhatIf refuses it
# before any side effect. windows-build-capabilities.ps1 and the common.ps1 it
# dot-sources only define functions.
. (Join-Path $PSScriptRoot "windows-build-capabilities.ps1")
Assert-PackagingWithoutWhatIf
. (Join-Path $PSScriptRoot "common.ps1")
. (Join-Path $PSScriptRoot "windows-architecture.ps1")

$archInfo = Get-WindowsPackageArchitecture -Architecture $(if ($Architecture) { $Architecture } else { Get-DefaultWindowsPackageArchitecture })
$repoRoot = Get-RepoRoot
$zigOutBin = Join-Path $repoRoot "zig-out/bin"
$buildCapabilitiesPath = Join-Path $zigOutBin "noctty-build-capabilities.json"
# Paths under zig-out\bin, as in scripts/package-windows.ps1.
$runtimeFiles = @(
    "noctty.com",
    "noctty.exe",
    # Nothing under the retired name ghostty-vt.dll: v1.4.100 dropped the
    # placeholder the portable ZIP carried there, and zig-out\bin\ghostty-vt.dll,
    # the -Demit-lib-vt=true library, never ships
    # (portable_zip_carries_legacy_entries in src/update/portable_apply.zig).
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
    # -Dstrip=false keeps the debug info the symbols zip is made from, and
    # lld-link keeps every unreferenced function once it writes a PDB, so a
    # release link needs /OPT:REF. On Zig 0.17 build.zig cannot put it into
    # the links' environment (it runs in its own configure process), so it is
    # set here, for this build only, as in package-windows.ps1; build.zig
    # refuses a release build with -Dstrip=false without it.
    $previousLinkEnv = $env:_LINK_
    if ($Optimize -in @('ReleaseFast', 'ReleaseSmall')) {
        $env:_LINK_ = (@($previousLinkEnv, '-OPT:REF') | Where-Object { $_ }) -join ' '
    }
    try {
        & zig @buildArgs
    } finally {
        $env:_LINK_ = $previousLinkEnv
    }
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
