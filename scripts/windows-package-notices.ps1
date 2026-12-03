function Get-ReleaseInnoSetupVersion {
    param([Parameter(Mandatory)] [string] $WorkflowText)

    $pins = [regex]::Matches(
        $WorkflowText,
        '(?m)^[ \t]*run: choco install innosetup --version=(?<version>[0-9]+\.[0-9]+\.[0-9]+) --no-progress -y[ \t]*\r?$'
    )
    if ($pins.Count -ne 1) {
        throw 'The release workflow must pin exactly one Inno Setup version.'
    }
    return $pins[0].Groups['version'].Value
}

function Find-InnoSetupCompiler {
    param([Parameter(Mandatory)] [string] $LocalAppData)

    $candidates = @(
        (Get-Command ISCC.exe -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1).Source
        foreach ($registryRoot in @('HKCU:\SOFTWARE', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node')) {
            $registration = Get-Item -LiteralPath "$registryRoot\Microsoft\Windows\CurrentVersion\App Paths\ISCC.exe" -ErrorAction SilentlyContinue
            if ($registration) { $registration.GetValue('') }
        }
        (Join-Path $LocalAppData 'Programs\Inno Setup 6\ISCC.exe')
        'C:\Program Files (x86)\Inno Setup 6\ISCC.exe'
        'C:\Program Files\Inno Setup 6\ISCC.exe'
    )

    $firstExecutable = $null
    foreach ($candidate in $candidates) {
        if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        if (-not $firstExecutable) { $firstExecutable = $candidate }

        # Chocolatey's PATH shim has no compiler engine beside it.
        if (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $candidate) 'ISCmplr.dll') -PathType Leaf) {
            return $candidate
        }
    }
    return $firstExecutable
}

function Assert-InnoSetupCompilerVersion {
    param(
        [Parameter(Mandatory)] [string] $IsccPath,
        [Parameter(Mandatory)] [string] $ExpectedVersion,
        [switch] $AllowUnpinnedInnoSetup
    )

    # The official ISCC.exe and ISCmplr.dll ship with zero VERSIONINFO.
    # ISCC loads the DLL beside it and reports the version from ISDllGetVersion.
    # Read the engine's adjacent Title and Version literals without loading it.
    $enginePath = Join-Path (Split-Path -Parent $IsccPath) 'ISCmplr.dll'
    $actualVersion = 'unreadable'
    if (Test-Path -LiteralPath $enginePath -PathType Leaf) {
        $engine = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($enginePath))
        $versions = [regex]::Matches($engine, 'Inno Setup\x00{1,4}(?<version>[0-9]+\.[0-9]+\.[0-9]+)\x00')
        if ($versions.Count -eq 1) {
            $actualVersion = $versions[0].Groups['version'].Value
        }
    }
    if ($actualVersion -cne $ExpectedVersion) {
        $message = "Selected Inno Setup compiler version is $actualVersion. The audited release pin is $ExpectedVersion."
        if (-not $AllowUnpinnedInnoSetup) {
            throw "$message Use -AllowUnpinnedInnoSetup for a local override."
        }
        Write-Warning "$message The bundled third-party notice may not match this installer."
    }
}

function Assert-PortableNoticeArchive {
    param(
        [Parameter(Mandatory)] [string] $ZipPath,
        [Parameter(Mandatory)] [string] $NoticePath
    )

    # The archive must carry the exact notice at the updater-managed share path.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $noticesEntryPath = 'noctty/share/doc/noctty/THIRD-PARTY-NOTICES.txt'
    $archive = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        # Windows PowerShell's .NET ZIP writer can store backslashes.
        $noticesEntries = @($archive.Entries | Where-Object {
            [string]::Equals($_.FullName.Replace('\', '/'), $noticesEntryPath, [StringComparison]::Ordinal)
        })
        if ($noticesEntries.Count -ne 1) {
            throw "Expected one portable ZIP entry at $noticesEntryPath, found $($noticesEntries.Count)."
        }
        $noticesEntry = $noticesEntries[0]
        $noticesStream = $noticesEntry.Open()
        try {
            $noticesHash = (Get-FileHash -Algorithm SHA256 -InputStream $noticesStream).Hash
            if ($noticesHash -cne (Get-FileHash -Algorithm SHA256 -LiteralPath $NoticePath).Hash) {
                throw "Portable ZIP entry differs from the source: $noticesEntryPath"
            }
        }
        finally {
            $noticesStream.Dispose()
        }
    }
    finally {
        $archive.Dispose()
    }
}
