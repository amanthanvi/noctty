. (Join-Path $PSScriptRoot 'common.ps1')

function Write-WindowsBuildCapabilitiesManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [string] $BinPath,

        [Parameter(Mandatory = $true)]
        [string] $Version,

        [Parameter(Mandatory = $true)]
        [ValidateSet("x64", "arm64")]
        [string] $Architecture,

        [Parameter(Mandatory = $true)]
        [string[]] $RuntimeFiles
    )

    $artifactHashes = [ordered] @{}
    foreach ($runtimeFile in $RuntimeFiles) {
        $runtimePath = Join-Path $BinPath $runtimeFile
        if (-not (Test-Path -LiteralPath $runtimePath -PathType Leaf)) {
            throw "Cannot record build capability for missing runtime artifact: $runtimePath"
        }

        $artifactHashes[$runtimeFile] = Get-FileSha256Lower -Path $runtimePath
    }

    [ordered] @{
        schema_version = "noctty.windows-build-capabilities.v1"
        version = $Version
        architecture = $Architecture
        custom_shaders = $true
        artifacts = $artifactHashes
    } |
        ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath $Path -Encoding UTF8
}

function Assert-WindowsBuildCapabilitiesManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string] $Path,

        [Parameter(Mandatory = $true)]
        [string] $BinPath,

        [Parameter(Mandatory = $true)]
        [string] $Version,

        [Parameter(Mandatory = $true)]
        [ValidateSet("x64", "arm64")]
        [string] $Architecture,

        [Parameter(Mandatory = $true)]
        [string[]] $RuntimeFiles
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Missing hash-bound build capability manifest: $Path"
    }

    try {
        $manifest = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    }
    catch {
        throw "Invalid build capability manifest $Path`: $($_.Exception.Message)"
    }

    if ($manifest.schema_version -cne "noctty.windows-build-capabilities.v1" -or
        $manifest.version -cne $Version -or
        $manifest.architecture -cne $Architecture -or
        $manifest.custom_shaders -ne $true) {
        throw "Build capability manifest does not match shader-enabled $Architecture version $Version."
    }

    foreach ($runtimeFile in $RuntimeFiles) {
        $runtimePath = Join-Path $BinPath $runtimeFile
        if (-not (Test-Path -LiteralPath $runtimePath -PathType Leaf)) {
            throw "Build capability manifest references missing runtime artifact: $runtimePath"
        }

        $hashProperty = $manifest.artifacts.PSObject.Properties[$runtimeFile]
        if ($null -eq $hashProperty -or [string]::IsNullOrWhiteSpace([string] $hashProperty.Value)) {
            throw "Build capability manifest has no hash for $runtimeFile."
        }

        $actualHash = Get-FileSha256Lower -Path $runtimePath
        if ($actualHash -cne [string] $hashProperty.Value) {
            throw "Build capability manifest hash mismatch for $runtimeFile."
        }
    }
}

# package-windows.ps1 and build-package-windows.ps1 do not support WhatIf:
# under it New-Item, Copy-Item and Set-Content only simulate while other
# steps are real, which would leave a partial build behind. Each calls this
# first, before any side effect and after setting $ErrorActionPreference to
# Stop. It refuses a caller's $WhatIfPreference, a $ConfirmPreference of Low
# or Medium (High, the default, and None are accepted), and any enabled
# $PSDefaultParameterValues entry whose parameter part (trimmed and
# unquoted as PowerShell reads it, then a wildcard pattern) matches WhatIf
# or Confirm or their aliases and whose value is truthy or $null, either of
# which binds the switch as if passed. A quoted command name or a wildcard
# such as WhatI[f:] can hold a colon, so the part after every ':' is tried;
# trying more only refuses more.
# An entry for any command counts: packaging does not list the commands it
# calls. An explicit -WhatIf is already a binding error: neither script
# declares SupportsShouldProcess.
function Assert-PackagingWithoutWhatIf {
    if ($WhatIfPreference) {
        throw 'Packaging does not support WhatIf; run it without -WhatIf and with $WhatIfPreference off.'
    }
    if ([string]$ConfirmPreference -in @('Low', 'Medium')) {
        throw 'Packaging does not support confirmation prompts; run it with $ConfirmPreference at High or None.'
    }
    if ($PSDefaultParameterValues -and -not $PSDefaultParameterValues['Disabled']) {
        # ASCII and typographic quotes, which PowerShell strips from a key's
        # parameter part.
        $quotes = [char[]]@(0x27, 0x22, 0x2018, 0x2019, 0x201A, 0x201B, 0x201C, 0x201D, 0x201E)
        foreach ($entry in @($PSDefaultParameterValues.GetEnumerator())) {
            $key = [string]$entry.Key
            if (-not ($null -eq $entry.Value -or $entry.Value)) { continue }
            for ($at = $key.IndexOf(':'); $at -ge 0; $at = $key.IndexOf(':', $at + 1)) {
                $parameter = $key.Substring($at + 1).Trim().Trim($quotes).Trim()
                # A part that is not a valid wildcard (cut inside brackets)
                # cannot be the one PowerShell applies.
                $namesSwitch = try { @('WhatIf', 'wi', 'Confirm', 'cf' | Where-Object { $_ -like $parameter }).Count -ne 0 } catch { $false }
                if ($parameter -and $namesSwitch) {
                    throw "Packaging does not support WhatIf or Confirm defaults; the `$PSDefaultParameterValues entry '$key' applies one. Remove it for the packaging run."
                }
            }
        }
    }
}
