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
    param(
        [Parameter(Mandatory)] [string] $LocalAppData,
        [switch] $RequireInstaller,
        [switch] $RequirePinnedInnoSetup,
        # The machine-wide install roots; a parameter only so the contracts can use fixture folders.
        [string[]] $ProgramFilesRoots = @('C:\Program Files (x86)', 'C:\Program Files')
    )

    $pathCompilers = @(Get-Command ISCC.exe -All -CommandType Application -ErrorAction SilentlyContinue |
        ForEach-Object Source)
    $installRoots = @((Join-Path $LocalAppData 'Programs')) + $ProgramFilesRoots
    $candidates = @(
        $pathCompilers
        foreach ($registryRoot in @('HKCU:\SOFTWARE', 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node')) {
            $registration = Get-Item -LiteralPath "$registryRoot\Microsoft\Windows\CurrentVersion\App Paths\ISCC.exe" -ErrorAction SilentlyContinue
            if ($registration) { ([string]$registration.GetValue('')).Trim().Trim('"') }
        }
        foreach ($root in $installRoots) { Join-Path $root 'Inno Setup 6\ISCC.exe' }
        # Then real major-version folders from 6 up, across all roots, newest first: Inno Setup 5 can install
        # beside them and can't compile noctty.iss, and a renamed copy such as 'Inno Setup 6.old' is not an
        # install. ASCII digits only, so the [int] conversion can't throw.
        $installRoots |
            ForEach-Object { Get-ChildItem -LiteralPath $_ -Directory -Filter 'Inno Setup *' -ErrorAction SilentlyContinue } |
            Where-Object { $_.Name -match '^Inno Setup ([0-9]{1,3})$' -and [int]$Matches[1] -ge 6 } |
            Sort-Object { [int]$_.Name.Substring('Inno Setup '.Length) } -Descending |
            ForEach-Object { Join-Path $_.FullName 'ISCC.exe' }
    )

    foreach ($candidate in $candidates) {
        if (-not $candidate -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $engine = Join-Path (Split-Path -Parent $candidate) 'ISCmplr.dll'
        if (Test-Path -LiteralPath $engine -PathType Leaf) { return $candidate }
    }
    if ($pathCompilers.Count -gt 0 -and -not $RequirePinnedInnoSetup) { return $pathCompilers[0] }

    $problem = if ($pathCompilers.Count -gt 0) {
        "ISCC.exe at '$($pathCompilers[0])' has no colocated ISCmplr.dll and no usable compiler was found."
    } else {
        'Inno Setup compiler (ISCC.exe) was not found.'
    }
    if ($RequireInstaller -or $RequirePinnedInnoSetup) { throw $problem }
    Write-Warning "$problem Skipping installer build."
}

function Assert-InnoSetupCompilerVersion {
    param(
        [Parameter(Mandatory)] [string] $IsccPath,
        [Parameter(Mandatory)] [string] $ExpectedVersion,
        [switch] $RequirePinnedInnoSetup
    )

    # The official ISCC.exe and ISCmplr.dll ship with zero VERSIONINFO.
    # ISCC loads the DLL beside it and reports the version from ISDllGetVersion.
    # Read the engine's adjacent Title and Version literals without loading it.
    $enginePath = Join-Path (Split-Path -Parent $IsccPath) 'ISCmplr.dll'
    $actualVersion = 'unreadable'
    try {
        $engine = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($enginePath))
        $versions = [regex]::Matches($engine, 'Inno Setup\x00{1,4}(?<version>[0-9]+\.[0-9]+\.[0-9]+)\x00')
        if ($versions.Count -eq 1) {
            $actualVersion = $versions[0].Groups['version'].Value
        }
    }
    catch [IO.IOException], [UnauthorizedAccessException] {
        # A missing or unreadable engine is handled by the same version policy.
    }
    if ($actualVersion -cne $ExpectedVersion) {
        $message = "Selected Inno Setup compiler '$IsccPath' has version $actualVersion. The audited release pin is $ExpectedVersion."
        if ($RequirePinnedInnoSetup) { throw $message }
        Write-Warning "$message The bundled third-party notice may not match this installer."
    }
}

function Write-InnoSetupLicense {
    param(
        [Parameter(Mandatory)] [string] $LicensePath,
        [Parameter(Mandatory)] [string] $AddendumPath,
        [Parameter(Mandatory)] [string] $OutputPath
    )

    $license = [IO.File]::ReadAllText($LicensePath).TrimEnd([char[]]"`r`n")
    $addendum = [IO.File]::ReadAllText($AddendumPath)
    $agreement = "$license`n`n$addendum" -replace '\r\n|\r|\n', "`r`n"
    [IO.File]::WriteAllText($OutputPath, $agreement)
}

# Whether a bundled theme's name is one of the Monokai Pro themes, whose
# license forbids redistribution (https://monokai.pro/license). The packager's
# Remove-UndistributableThemes and Assert-PortableNoticeArchive both use it.
function Test-UndistributableThemeName {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Name)

    return $Name -match '(?i)^Monokai (Pro|Classic)\b'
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
        # Nor any theme whose license forbids redistributing it.
        $undistributableThemes = @($archive.Entries | ForEach-Object {
            if ($_.FullName.Replace('\', '/') -match '(?:^|/)share/ghostty/themes/(?<theme>[^/]+)$' -and
                (Test-UndistributableThemeName -Name $Matches['theme'])) {
                $_.FullName
            }
        })
        if ($undistributableThemes.Count -ne 0) {
            throw "Portable ZIP carries themes whose license forbids redistributing them: $($undistributableThemes -join ', ')."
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
