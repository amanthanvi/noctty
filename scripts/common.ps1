function Get-RepoRoot {
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
}

function Get-FileSha256Lower {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-WindowsSignedRuntimePayloads {
    # Portable-ZIP-relative paths of every PE that noctty builds and signs.
    # This is the single list behind release Authenticode re-verification,
    # published-release verification, and the Defender scan, so a newly
    # shipped binary becomes covered by all three by being added here once.
    # Microsoft's bundled ConPTY pair is deliberately absent: it is not
    # re-signed by us and is verified against its own pinned hashes and
    # Microsoft's signature instead.
    return @(
        'noctty/noctty.com',
        'noctty/noctty.exe',
        'noctty/ghostty-vt.dll',
        'noctty/noctty-terminal-handoff-proxy.dll'
    )
}

# package-windows.ps1 and build-package-windows.ps1 do not support WhatIf:
# under it New-Item, Copy-Item and Set-Content only simulate while other
# steps are real, which would leave a partial build behind. Each calls this
# first, before any side effect. It refuses a caller's $WhatIfPreference, and
# any enabled $PSDefaultParameterValues entry that gives a command's WhatIf or
# Confirm (by name or alias) a truthy value, which cmdlets apply as if passed.
# An explicit -WhatIf is already a binding error: neither script declares
# SupportsShouldProcess.
function Assert-PackagingWithoutWhatIf {
    if ($WhatIfPreference) {
        throw 'Packaging does not support WhatIf; run it without -WhatIf and with $WhatIfPreference off.'
    }
    if ($PSDefaultParameterValues -and -not $PSDefaultParameterValues['Disabled']) {
        foreach ($entry in @($PSDefaultParameterValues.GetEnumerator())) {
            if ([string]$entry.Key -match ':\s*(?:WhatIf|wi|Confirm|cf)\s*\z' -and $entry.Value) {
                throw "Packaging does not support WhatIf or Confirm defaults; remove the `$PSDefaultParameterValues entry '$($entry.Key)'."
            }
        }
    }
}
