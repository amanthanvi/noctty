[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^\d+\.\d+\.\d+$')]
    [string] $Version,

    [string] $ArtifactRoot,

    [string] $ExtractionRoot = $env:RUNNER_TEMP,

    [bool] $TrustSelfSigned = (
        ([string] $env:WINDOWS_CODESIGN_TRUST_SELF_SIGNED).
            Trim().ToLowerInvariant() -in @('true', '1', 'yes', 'on')
    ),

    [switch] $ValidateParameters
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
. (Join-Path $PSScriptRoot 'windows-architecture.ps1')
. (Join-Path $PSScriptRoot 'windows-package-notices.ps1')
. (Join-Path $PSScriptRoot 'signing-trust.ps1')
. (Join-Path $PSScriptRoot 'portable-manifest-verification.ps1')
. (Join-Path $PSScriptRoot 'symbols-verification.ps1')

$repoRoot = Get-RepoRoot
if ([string]::IsNullOrWhiteSpace($ArtifactRoot)) {
    $ArtifactRoot = Join-Path $repoRoot 'dist/artifacts'
}
$ArtifactRoot = [System.IO.Path]::GetFullPath($ArtifactRoot)
if ([string]::IsNullOrWhiteSpace($ExtractionRoot)) {
    $ExtractionRoot = [System.IO.Path]::GetTempPath()
}
$ExtractionRoot = [System.IO.Path]::GetFullPath($ExtractionRoot)

if ($ValidateParameters) {
    Write-Host "Release artifact verification parameters: PASS ($Version)" -ForegroundColor Green
    return
}

if (-not (Get-Command Get-AuthenticodeSignature -ErrorAction SilentlyContinue)) {
    throw 'Get-AuthenticodeSignature is required to verify release artifacts.'
}

$updaterSource = Join-Path $repoRoot 'src/update/github_releases.zig'
$allowedPins = @(Get-UpdaterPublisherSpkiPins -SourcePath $updaterSource)
$artifactSigningPins = Get-UpdaterArtifactSigningPins -SourcePath $updaterSource
$signatureEvidence = [System.Collections.Generic.List[object]]::new()

$conptyPin = Get-Content `
    -LiteralPath (Join-Path $repoRoot 'dist/windows/conpty-redist.json') `
    -Raw | ConvertFrom-Json

foreach ($architecture in (Get-WindowsPackageArchitectures)) {
    $artifactDirectory = Join-Path $ArtifactRoot "noctty-$Version-windows-$architecture"
    $setup = Join-Path $artifactDirectory (
        New-WindowsPackageArtifactName `
            -Version $Version `
            -Architecture $architecture `
            -Kind setup
    )
    $portable = Join-Path $artifactDirectory (
        New-WindowsPackageArtifactName `
            -Version $Version `
            -Architecture $architecture `
            -Kind portable
    )
    $manifest = Join-Path $artifactDirectory (
        New-WindowsPackageArtifactName `
            -Version $Version `
            -Architecture $architecture `
            -Kind manifest
    )
    $symbols = Join-Path $artifactDirectory (
        New-WindowsPackageArtifactName `
            -Version $Version `
            -Architecture $architecture `
            -Kind symbols
    )
    $checksums = Join-Path $artifactDirectory (
        New-WindowsPackageArtifactName `
            -Version $Version `
            -Architecture $architecture `
            -Kind checksums
    )
    foreach ($path in @($setup, $portable, $manifest, $symbols, $checksums)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Missing required release asset: $path"
        }
    }

    $checksumEntries = Get-ChecksumEntries -Path $checksums
    $expectedChecksumNames = @(
        [System.IO.Path]::GetFileName($setup),
        [System.IO.Path]::GetFileName($portable),
        [System.IO.Path]::GetFileName($symbols)
    )
    if ($checksumEntries.Count -ne $expectedChecksumNames.Count -or
        @($expectedChecksumNames | Where-Object {
            -not $checksumEntries.Contains($_)
        }).Count -gt 0) {
        throw "$([System.IO.Path]::GetFileName($checksums)) must contain exactly the setup, portable and symbols assets for $architecture."
    }
    foreach ($path in @($setup, $portable, $symbols)) {
        $name = [System.IO.Path]::GetFileName($path)
        $hash = Get-FileSha256Lower -Path $path
        if (-not $checksumEntries.Contains($name) -or
            $checksumEntries[$name] -cne $hash) {
            throw "$([System.IO.Path]::GetFileName($checksums)) does not contain the expected hash line for $name."
        }
    }

    $signatureEvidence.Add((Assert-ReleaseSignature `
        -Path $setup `
        -Label "Setup $architecture" `
        -AllowedPins $allowedPins `
        -ArtifactSigningPins $artifactSigningPins `
        -TrustSelfSigned $TrustSelfSigned))
    $signatureEvidence.Add((Assert-ReleaseSignature `
        -Path $manifest `
        -Label "Portable manifest $architecture" `
        -AllowedPins $allowedPins `
        -ArtifactSigningPins $artifactSigningPins `
        -TrustSelfSigned $TrustSelfSigned))

    Assert-PortableNoticeArchive `
        -ZipPath $portable `
        -NoticePath (Join-Path $repoRoot 'dist/windows/THIRD-PARTY-NOTICES.txt')

    $extractDirectory = Join-Path $ExtractionRoot "noctty-release-verify-$architecture"
    if (Test-Path -LiteralPath $extractDirectory) {
        Remove-Item -LiteralPath $extractDirectory -Recurse -Force
    }
    Expand-Archive -LiteralPath $portable -DestinationPath $extractDirectory
    Assert-PortableManifestMatchesPayload `
        -ManifestPath $manifest `
        -PayloadRoot (Join-Path $extractDirectory 'noctty') `
        -Label "Portable manifest $architecture"

    # The PDBs must belong to the very PEs in the portable ZIP, signed copies
    # included: the GUID and age live in a debug directory that signing
    # leaves untouched.
    $symbolsExtractDirectory = Join-Path $ExtractionRoot "noctty-release-verify-symbols-$architecture"
    if (Test-Path -LiteralPath $symbolsExtractDirectory) {
        Remove-Item -LiteralPath $symbolsExtractDirectory -Recurse -Force
    }
    [void](Assert-SymbolsArchiveMatchesPortable `
        -SymbolsZip $symbols `
        -PayloadRoot (Join-Path $extractDirectory 'noctty') `
        -ExtractRoot $symbolsExtractDirectory `
        -Label "Symbols $architecture")

    foreach ($relativePath in (Get-WindowsSignedRuntimePayloads)) {
        $signatureEvidence.Add((Assert-ReleaseSignature `
            -Path (Join-Path $extractDirectory $relativePath) `
            -Label "$relativePath $architecture" `
            -AllowedPins $allowedPins `
            -ArtifactSigningPins $artifactSigningPins `
            -TrustSelfSigned $TrustSelfSigned))
    }

    # The bundled ConPTY pair is Microsoft's, not ours: it is never re-signed,
    # so it is verified against the pinned hashes and Microsoft's own signature
    # instead of the updater publisher pins.
    $conptyArchitecture = $conptyPin.architectures.PSObject.Properties[$architecture].Value
    foreach ($payload in @(
        @{ RelativePath = 'noctty/conpty.dll'; Pin = $conptyArchitecture.conptyDll },
        @{ RelativePath = 'noctty/OpenConsole.exe'; Pin = $conptyArchitecture.openConsoleExe }
    )) {
        $payloadPath = Join-Path $extractDirectory $payload.RelativePath
        $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $payloadPath).Hash.ToLowerInvariant()
        if ($actualHash -cne ([string] $payload.Pin.sha256).ToLowerInvariant()) {
            throw "$($payload.RelativePath) $architecture does not match the pinned ConPTY SHA-256."
        }

        $conptySignature = Get-AuthenticodeSignature -LiteralPath $payloadPath
        if ($conptySignature.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
            throw "$($payload.RelativePath) $architecture has no valid Authenticode signature: $($conptySignature.Status)"
        }
        $conptySigner = $conptySignature.SignerCertificate.GetNameInfo(
            [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
            $false
        )
        if ($conptySigner -cne 'Microsoft Corporation') {
            throw "$($payload.RelativePath) $architecture is not signed by Microsoft Corporation: $conptySigner"
        }
    }
}

$expectedSignatureCount = @(Get-WindowsPackageArchitectures).Count * (2 + @(Get-WindowsSignedRuntimePayloads).Count)
if ($signatureEvidence.Count -ne $expectedSignatureCount) {
    throw "Release must contain exactly $expectedSignatureCount verified Authenticode signatures; found $($signatureEvidence.Count)."
}
$signer = Assert-ConsistentReleaseSigner -Evidence $signatureEvidence
Write-Host "Release artifact signature and checksum verification: PASS ($Version, $signer)" -ForegroundColor Green
