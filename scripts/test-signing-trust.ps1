[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'signing-trust.ps1')

function Assert-ThrowsLike {
    param(
        [Parameter(Mandatory)] [scriptblock] $Script,
        [Parameter(Mandatory)] [string] $Pattern
    )
    try {
        & $Script
    }
    catch {
        if ($_.Exception.Message -notlike $Pattern) {
            throw "Expected error like '$Pattern', got '$($_.Exception.Message)'."
        }
        return
    }
    throw "Expected error like '$Pattern', but the command succeeded."
}

function Test-ArtifactSigningPins {
    param([string] $SourcePath, [string] $Profile, [string] $OtherProfile, [string] $Pca, [string] $OtherPca)

    $ekus = @"
const pinned_publisher_artifact_signing_ekus = [_][]const u8{
    // The old declaration ended with }; keep both pins during rotation.
    "$Profile",
    "$OtherProfile",
};
"@
    $pcas = @"
const pinned_publisher_artifact_signing_pca_tbs_sha256 = [_][]const u8{
    "$Pca",
    "$OtherPca", // closing brace } inside a comment
};
"@
    $source = "$ekus`n$pcas"
    foreach ($bad in @(
        $ekus, $pcas, "// pinned_publisher_artifact_signing_ekus",
        "$source`n$ekus",
        $source.Replace($ekus, "const pinned_publisher_artifact_signing_ekus = [_][]const u8{`n};"),
        $source.Replace($Profile, '1.3.6.1.4.1.311.97.1.0'),
        $source.Replace($Profile, '1.3.6.1.5.5.7.3.3'),
        $source.Replace($Profile, '1.3.6.1.4.1.311.97.01.2.3.4'),
        $source.Replace($Profile, '1.3.6.1.4.1.311.97.4294967296.2.3.4'),
        $source.Replace($Profile, "$Profile.5"),
        $source.Replace($Profile, "$Profile$([char]0x200d)"),
        $source.Replace($Profile, $OtherProfile),
        $source.Replace($Pca, ('0' * 64)),
        $source.Replace($Pca, ('A' * 64)),
        $source.Replace($Pca, ('a' * 63)),
        $source.Replace($Pca, ('g' * 64)),
        $source.Replace('"'+$Pca+'",', 'someVariable,')
    )) {
        [IO.File]::WriteAllText($SourcePath, $bad)
        Assert-ThrowsLike -Pattern '*pin*' -Script { Assert-UpdaterAcceptsArtifactSigning -UpdaterSourcePath $SourcePath }
        Assert-ThrowsLike -Pattern '*pin*' -Script { Get-UpdaterArtifactSigningPins -SourcePath $SourcePath }
    }
    [IO.File]::WriteAllText($SourcePath, $source)
    Assert-UpdaterAcceptsArtifactSigning -UpdaterSourcePath $SourcePath
    return Get-UpdaterArtifactSigningPins -SourcePath $SourcePath
}

function Test-ArtifactSigningPolicy {
    param([string] $Directory, [string] $LegacySource, $LegacyCertificate)

    if ($null -ne (Get-UpdaterArtifactSigningPins -SourcePath $LegacySource)) {
        throw 'A historical SPKI-only updater acquired an Artifact Signing identity.'
    }
    Assert-ThrowsLike -Pattern '*does not accept Azure Artifact Signing*' -Script {
        Assert-UpdaterAcceptsArtifactSigning -UpdaterSourcePath $LegacySource
    }
    $bridge = Get-ReleaseSigningPolicy -Version 1.4.102 -SourcePath $LegacySource -TrustSelfSigned $true
    if (-not $bridge.TrustSelfSigned -or !$bridge.AllowedPins.Count -or $bridge.ContainsKey('ArtifactSigningPins')) {
        throw 'The bridge must verify against the original SPKI pins.'
    }
    if ((Get-ReleaseSigningPolicy -Version 1.4.101 -SourcePath $LegacySource).TrustSelfSigned) {
        throw 'Historical self-signed verification requires explicit opt-in.'
    }
    Assert-ThrowsLike -Pattern '*does not accept Azure Artifact Signing*' -Script {
        Get-ReleaseSigningPolicy -Version 1.4.103 -SourcePath $LegacySource -TrustSelfSigned $true
    }

    # Generate a private chain in memory. No store imports, real credentials
    # or signing service. Keep the EOC CA between the leaf and the pinned PCA.
    $certificates = [System.Collections.Generic.List[IDisposable]]::new()
    function New-TestSigningCertificate {
        param([string] $Name, $Issuer, [string[]] $Usages, [switch] $CA, [switch] $Expired)

        $key = [Security.Cryptography.ECDsa]::Create()
        try {
            $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
                "CN=$Name", $key, [Security.Cryptography.HashAlgorithmName]::SHA256)
            if ($CA) {
                $request.CertificateExtensions.Add(
                    [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
            }
            if ($Usages) {
                $oids = [Security.Cryptography.OidCollection]::new()
                foreach ($oid in $Usages) { [void]$oids.Add([Security.Cryptography.Oid]::new($oid)) }
                $request.CertificateExtensions.Add(
                    [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids, $false))
            }
            $until = if ($Expired) { $now.AddDays(-1) } else { $now.AddDays(1) }
            if ($null -eq $Issuer) {
                $cert = $request.CreateSelfSigned($now.AddDays(-2), $until)
            }
            else {
                $cert = $request.Create($Issuer, $now.AddDays(-2), $until, [Guid]::NewGuid().ToByteArray())
                $certificates.Add($cert)
                if (-not $CA) { return $cert }
                $cert = [Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::CopyWithPrivateKey($cert, $key)
            }
            $certificates.Add($cert)
            return $cert
        }
        finally { $key.Dispose() }
    }

    $now = [DateTimeOffset]::UtcNow
    try {
        $root = New-TestSigningCertificate 'Fixture root' -CA
        $pca = New-TestSigningCertificate 'PCA' $root -CA
        $otherPca = New-TestSigningCertificate 'Next PCA' $root -CA
        $issuer = New-TestSigningCertificate 'EOC' $pca -CA
        $profile = '1.3.6.1.4.1.311.97.123456789.234567890.345678901.456789012'
        $otherProfile = '1.3.6.1.4.1.311.97.123456789.234567890.345678901.456789013'
        $common = @('1.3.6.1.5.5.7.3.3', '1.3.6.1.4.1.311.97.1.0')
        $leaf = New-TestSigningCertificate 'Signer' $issuer ($common + $profile) -Expired
        $renewed = New-TestSigningCertificate 'Signer' $issuer ($common + $profile)
        $foreign = New-TestSigningCertificate 'Signer' $issuer ($common + $otherProfile)
        $moved = New-TestSigningCertificate 'Signer' $otherPca ($common + $profile)
        $pcaHash = Get-CertificateTbsSha256 $pca.RawData
        $pins = Test-ArtifactSigningPins (Join-Path $Directory 'azure.zig') $profile $otherProfile $pcaHash (Get-CertificateTbsSha256 $otherPca.RawData)
        $overlapSource = Join-Path $Directory 'overlap.zig'
        [IO.File]::WriteAllText($overlapSource, [IO.File]::ReadAllText($LegacySource) + "`n" + [IO.File]::ReadAllText((Join-Path $Directory 'azure.zig')))
        foreach ($version in '1.4.103', '1.5.0') {
            $policy = Get-ReleaseSigningPolicy -Version $version -SourcePath $overlapSource -TrustSelfSigned $true
            if ($policy.TrustSelfSigned -or $policy.AllowedPins.Count -or $policy.ArtifactSigningPins.Ekus -notcontains $profile) {
                throw 'An old opt-in or overlapping updater pins must never enable PFX verification for new releases.'
            }
        }
        $single = [pscustomobject]@{ Ekus = @($profile); PcaTbsSha256 = @($pcaHash) }

        # Substitute the file verdicts with an isolated fixture chain.
        # Only the fixture may ignore expiry and skip online revocation.
        $trustedRoot = $root
        $alternateSigner = $null
        function Get-VerifiedSignerChain {
            param($Path)
            $chain = [Security.Cryptography.X509Certificates.X509Chain]::new()
            try {
                $chain.ChainPolicy.VerificationFlags = 'IgnoreNotTimeValid'
                $chain.ChainPolicy.RevocationMode = 'NoCheck'
                $chain.ChainPolicy.DisableCertificateDownloads = $true
                $chain.ChainPolicy.TrustMode = 'CustomRootTrust'
                [void]$chain.ChainPolicy.CustomTrustStore.Add($trustedRoot)
                $chain.ChainPolicy.ExtraStore.AddRange([Security.Cryptography.X509Certificates.X509Certificate2[]]@($issuer, $pca, $otherPca))
                if (-not $chain.Build(($alternateSigner ?? $verdict.SignerCertificate))) { throw 'Cannot build a trusted chain.' }
                return ,([byte[][]]@($chain.ChainElements | ForEach-Object { ,$_.Certificate.RawData }))
            }
            finally { $chain.Dispose() }
        }
        $verdict = [pscustomobject]@{
            Status = [System.Management.Automation.SignatureStatus]::Valid
            SignatureType = [System.Management.Automation.SignatureType]::Authenticode
            SignerCertificate = $leaf
            TimeStamperCertificate = $root
        }
        function Get-AuthenticodeSignature { param($LiteralPath) return $verdict }
        $check = @{
            Path = 'fixture.exe'; Label = 'Fixture'; ArtifactSigningPins = $pins
            AllowedPins = @(Get-UpdaterPublisherSpkiPins -SourcePath $LegacySource)
            TrustSelfSigned = $true
        }
        $first = Assert-ReleaseSignature @check
        $verdict.SignerCertificate = $renewed
        $second = Assert-ReleaseSignature @check
        $alternateSigner = $leaf
        Assert-ThrowsLike -Pattern '*same Authenticode signer*' -Script { Assert-ReleaseSignature @check }
        $alternateSigner = $null
        if ($first.Thumbprint -ceq $second.Thumbprint -or $first.SpkiSha256 -ceq $second.SpkiSha256 -or
            (Assert-ConsistentReleaseSigner -Evidence @($first, $second)) -notlike 'Artifact Signing*') {
            throw 'Daily renewal must accept distinct leaves for the same PCA and profile.'
        }
        foreach ($different in @($foreign, $moved)) {
            $verdict.SignerCertificate = $different
            $other = Assert-ReleaseSignature @check
            Assert-ThrowsLike -Pattern '*one Artifact Signing PCA and subscriber EKU*' -Script {
                Assert-ConsistentReleaseSigner -Evidence @($first, $second, $other)
            }
        }
        $check.ArtifactSigningPins = $single
        $verdict.SignerCertificate = $moved
        Assert-ThrowsLike -Pattern '*no pinned PCA*' -Script { Assert-ReleaseSignature @check }
        foreach ($badLeaf in @(
            $foreign,
            (New-TestSigningCertificate 'Generic' $issuer $common),
            (New-TestSigningCertificate 'Ambiguous' $issuer ($common + $profile + $otherProfile)),
            (New-TestSigningCertificate 'No code signing' $issuer @($profile)),
            (New-TestSigningCertificate 'No EKU' $issuer)
        )) {
            $verdict.SignerCertificate = $badLeaf
            Assert-ThrowsLike -Pattern '*EKU*' -Script { Assert-ReleaseSignature @check }
        }
        $verdict.SignerCertificate = $renewed
        foreach ($badPca in @($root, $renewed, $otherPca)) {
            $single.PcaTbsSha256 = @(Get-CertificateTbsSha256 $badPca.RawData)
            Assert-ThrowsLike -Pattern '*no pinned PCA*' -Script { Assert-ReleaseSignature @check }
        }
        $single.PcaTbsSha256 = @($pcaHash, (Get-CertificateTbsSha256 $issuer.RawData))
        Assert-ThrowsLike -Pattern '*Ambiguous Artifact Signing PCA*' -Script { Assert-ReleaseSignature @check }
        $check.ArtifactSigningPins = $pins
        $trustedRoot = New-TestSigningCertificate 'Unrelated root' -CA
        Assert-ThrowsLike -Pattern '*Cannot build a trusted chain*' -Script { Assert-ReleaseSignature @check }
        $trustedRoot = $root
        $verdict.SignatureType = [System.Management.Automation.SignatureType]::Catalog
        Assert-ThrowsLike -Pattern '*valid embedded Authenticode*' -Script { Assert-ReleaseSignature @check }
        $verdict.SignatureType = [System.Management.Automation.SignatureType]::Authenticode
        $verdict.Status = [System.Management.Automation.SignatureStatus]::NotTrusted
        Assert-ThrowsLike -Pattern '*valid embedded Authenticode*' -Script { Assert-ReleaseSignature @check }
        $verdict.Status = [System.Management.Automation.SignatureStatus]::Valid
        $verdict.TimeStamperCertificate = $null
        Assert-ThrowsLike -Pattern '*timestamp*' -Script { Assert-ReleaseSignature @check }
        $verdict.SignerCertificate = $null
        Assert-ThrowsLike -Pattern '*no Authenticode signer*' -Script { Assert-ReleaseSignature @check }
        $verdict.SignerCertificate = $LegacyCertificate
        $verdict.TimeStamperCertificate = $root
        $check.AllowedPins = @()
        Assert-ThrowsLike -Pattern '*pinned subscriber EKU*' -Script { Assert-ReleaseSignature @check }
        $check.AllowedPins = @(Get-UpdaterPublisherSpkiPins -SourcePath $LegacySource)
        $verdict.TimeStamperCertificate = $null
        $legacy = Assert-ReleaseSignature @check
        if ((Assert-ConsistentReleaseSigner -Evidence @($legacy, $legacy)) -notlike 'SPKI *') {
            throw 'A PFX release must retain one leaf and SPKI.'
        }
        Assert-ThrowsLike -Pattern '*mix PFX*' -Script { Assert-ConsistentReleaseSigner -Evidence @($legacy, $first) }
        foreach ($field in @('Thumbprint', 'SpkiSha256')) {
            $changed = $legacy.PSObject.Copy()
            $changed.$field = $second.$field
            Assert-ThrowsLike -Pattern '*one consistent PFX*' -Script {
                Assert-ConsistentReleaseSigner -Evidence @($legacy, $changed)
            }
        }
    }
    finally { foreach ($cert in $certificates) { $cert.Dispose() } }
}

function Test-TrustedSignerChain {
    param([Parameter(Mandatory)] [string] $Path)

    # Exercise the real WinTrust success path without adding a fixture CA
    # to any Windows trust store.
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or $signature.SignatureType -ne 'Authenticode') {
        throw 'The WinTrust fixture needs a trusted embedded signature.'
    }
    $chain = Get-VerifiedSignerChain -Path $Path
    $leaf = $signature.SignerCertificate
    if ($chain.Length -lt 3 -or
        [Convert]::ToBase64String($chain[0]) -cne [Convert]::ToBase64String($leaf.RawData)) {
        throw 'WinTrust must return the embedded signer followed by intermediates and a root.'
    }

    # Check every returned entry in order without asking Windows to select
    # another path or pinning a specific PowerShell release or issuing CA.
    $issuer = $leaf.IssuerName
    for ($i = 1; $i -lt $chain.Length; $i++) {
        $ca = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate($chain[$i])
        try {
            if ($ca.SubjectName.Name -cne $issuer.Name -or -not $ca.Extensions['2.5.29.19'].CertificateAuthority) {
                throw "WinTrust returned an unexpected issuer at chain position $i."
            }
            $issuer = $ca.IssuerName
        }
        finally { $ca.Dispose() }
    }
}

function Set-TestFileByte {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [long] $Offset
    )

    $stream = [System.IO.File]::Open(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::ReadWrite,
        [System.IO.FileShare]::None
    )
    try {
        if ($Offset -lt 0 -or $Offset -ge $stream.Length) {
            throw "Test mutation offset $Offset is outside $Path."
        }
        $stream.Position = $Offset
        $value = $stream.ReadByte()
        $stream.Position = $Offset
        $stream.WriteByte($value -bxor 1)
    }
    finally {
        $stream.Dispose()
    }
}

function Get-PeCertificateTableOffset {
    param([Parameter(Mandatory)] [string] $Path)

    $stream = [System.IO.File]::OpenRead($Path)
    $reader = [System.IO.BinaryReader]::new($stream)
    try {
        $stream.Position = 0x3c
        $peOffset = $reader.ReadUInt32()
        $optionalHeaderOffset = $peOffset + 24
        $stream.Position = $optionalHeaderOffset
        $magic = $reader.ReadUInt16()
        $dataDirectoryOffset = switch ($magic) {
            0x10b { $optionalHeaderOffset + 96 }
            0x20b { $optionalHeaderOffset + 112 }
            default { throw "Unsupported PE optional-header magic 0x$($magic.ToString('x'))." }
        }
        # IMAGE_DIRECTORY_ENTRY_SECURITY is directory index 4. Its address is
        # a file offset rather than an RVA.
        $stream.Position = $dataDirectoryOffset + (4 * 8)
        $certificateTableOffset = $reader.ReadUInt32()
        if ($certificateTableOffset -eq 0) {
            throw "Signed test PE has no certificate table: $Path"
        }
        return [long]$certificateTableOffset
    }
    finally {
        $reader.Dispose()
        $stream.Dispose()
    }
}

$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "noctty-signing-trust-$([Guid]::NewGuid().ToString('N'))"
[System.IO.Directory]::CreateDirectory($tempRoot) | Out-Null
$rsa = [System.Security.Cryptography.RSA]::Create(2048)
$certificate = $null
try {
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new(
        'CN=noctty signing policy test',
        $rsa,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
    )
    $codeSigningOids = [System.Security.Cryptography.OidCollection]::new()
    [void]$codeSigningOids.Add([System.Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.3'))
    $request.CertificateExtensions.Add(
        [System.Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new(
            $codeSigningOids,
            $false
        )
    )
    $created = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(365))
    try {
        $pfxBytes = $created.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx, 'test-password')
    }
    finally {
        $created.Dispose()
    }
    $certificate = Import-CodeSigningCertificate -PfxBase64 ([Convert]::ToBase64String($pfxBytes)) -Password 'test-password'
    $pin = Get-CertificateSpkiSha256 -Certificate $certificate
    $pinBytes = for ($offset = 0; $offset -lt $pin.Length; $offset += 2) { "0x$($pin.Substring($offset, 2))" }
    $updaterSource = Join-Path $tempRoot 'github_releases.zig'
    @"
const pinned_publisher_spki_sha256 = [_][Sha256.digest_length]u8{
    .{
        $($pinBytes -join ', '),
    },
};
"@ | Set-Content -LiteralPath $updaterSource -Encoding utf8NoBOM

    $policy = Assert-CodeSigningCertificatePolicy `
        -Certificate $certificate `
        -UpdaterSourcePath $updaterSource `
        -MinimumValidityDays 180
    if ($policy.SpkiSha256 -ne $pin -or -not $policy.SelfSigned) {
        throw 'Matching signer policy returned inconsistent metadata.'
    }

    $mismatchSource = Join-Path $tempRoot 'mismatch.zig'
    (Get-Content -LiteralPath $updaterSource -Raw).Replace($pinBytes[0], $(if ($pinBytes[0] -eq '0x00') { '0x01' } else { '0x00' })) |
        Set-Content -LiteralPath $mismatchSource -Encoding utf8NoBOM
    Assert-ThrowsLike -Pattern '*absent from the updater publisher-pin allowlist*' -Script {
        Assert-CodeSigningCertificatePolicy -Certificate $certificate -UpdaterSourcePath $mismatchSource -MinimumValidityDays 180
    }
    Assert-ThrowsLike -Pattern '*validity days remaining*' -Script {
        Assert-CodeSigningCertificatePolicy -Certificate $certificate -UpdaterSourcePath $updaterSource -MinimumValidityDays 366
    }

    # ADR-0005 overlap: a rotation release compiles the retiring key and the
    # incoming key at the same time, so the parser must return both, in order.
    $rotationPin = 'b3' * 32
    $rotationPinBytes = for ($offset = 0; $offset -lt $rotationPin.Length; $offset += 2) { "0x$($rotationPin.Substring($offset, 2))" }
    $rotationSource = Join-Path $tempRoot 'rotation.zig'
    @"
const pinned_publisher_spki_sha256 = [_][Sha256.digest_length]u8{
    // Retiring key.
    .{
        $($pinBytes -join ', '),
    },
    // Incoming key.
    .{
        $($rotationPinBytes -join ', '),
    },
};
"@ | Set-Content -LiteralPath $rotationSource -Encoding utf8NoBOM

    $rotationPins = @(Get-UpdaterPublisherSpkiPins -SourcePath $rotationSource)
    if ($rotationPins.Count -ne 2) {
        throw "Expected a two-element overlap allowlist, got $($rotationPins.Count) pin(s)."
    }
    if ($rotationPins[0] -ne $pin -or $rotationPins[1] -ne $rotationPin) {
        throw "Two-element pin allowlist parsed incorrectly: $($rotationPins -join ', ')."
    }
    $rotationPolicy = Assert-CodeSigningCertificatePolicy `
        -Certificate $certificate `
        -UpdaterSourcePath $rotationSource `
        -MinimumValidityDays 180
    if ($rotationPolicy.SpkiSha256 -ne $pin) {
        throw 'Overlap allowlist rejected the still-configured signing key.'
    }
    $rotationText = [IO.File]::ReadAllText($rotationSource)
    $nonliteral = $rotationText.Replace(($rotationPinBytes -join ', '), '0xb3 + 0x00, ' + ($rotationPinBytes[1..31] -join ', '))
    [IO.File]::WriteAllText($rotationSource, $nonliteral)
    Assert-ThrowsLike -Pattern '*Malformed updater publisher pin byte*' -Script { Get-UpdaterPublisherSpkiPins -SourcePath $rotationSource }
    [IO.File]::WriteAllText($rotationSource, $rotationText.Replace("    // Incoming key.", "    // .{ $($rotationPinBytes -join ', '), },"))
    if (@(Get-UpdaterPublisherSpkiPins -SourcePath $rotationSource).Count -ne 2) {
        throw 'Commented-out SPKI pins must be ignored.'
    }

    $shortEntrySource = Join-Path $tempRoot 'short-entry.zig'
    @"
const pinned_publisher_spki_sha256 = [_][Sha256.digest_length]u8{
    .{
        $(($rotationPinBytes | Select-Object -First 31) -join ', '),
    },
};
"@ | Set-Content -LiteralPath $shortEntrySource -Encoding utf8NoBOM
    Assert-ThrowsLike -Pattern '*exactly 32 bytes*' -Script {
        Get-UpdaterPublisherSpkiPins -SourcePath $shortEntrySource
    }

    $emptyAllowlistSource = Join-Path $tempRoot 'empty-allowlist.zig'
    @"
const pinned_publisher_spki_sha256 = [_][Sha256.digest_length]u8{
};
"@ | Set-Content -LiteralPath $emptyAllowlistSource -Encoding utf8NoBOM
    Assert-ThrowsLike -Pattern '*must not be empty*' -Script {
        Get-UpdaterPublisherSpkiPins -SourcePath $emptyAllowlistSource
    }

    Test-ArtifactSigningPolicy -Directory $tempRoot -LegacySource $updaterSource -LegacyCertificate $certificate

    # Local builds of pwsh may be unsigned. Select an independently signed
    # fixture before calling the native helper. Never skip a helper failure.
    $trustedFixture = foreach ($name in 'System.Management.Automation.dll', 'Microsoft.PowerShell.ConsoleHost.dll', 'pwsh.exe') {
        $candidate = Join-Path $PSHOME $name
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        $candidateSignature = Get-AuthenticodeSignature -LiteralPath $candidate
        if ($candidateSignature.Status -eq 'Valid' -and $candidateSignature.SignatureType -eq 'Authenticode') {
            $candidate
            break
        }
    }
    if ($trustedFixture) {
        Test-TrustedSignerChain -Path $trustedFixture
    }
    elseif ($env:GITHUB_ACTIONS -eq 'true' -or $env:CI -eq 'true') {
        throw 'CI requires a trusted embedded signature for the WinTrust success test.'
    }
    else {
        Write-Warning 'SKIP: WinTrust success test found no trusted signed PowerShell fixture.'
    }

    $signedPath = Join-Path $tempRoot 'signed-host.exe'
    Copy-Item -LiteralPath (Get-Process -Id $PID).Path -Destination $signedPath
    $signedResult = Set-AuthenticodeSignature `
        -LiteralPath $signedPath `
        -Certificate $certificate `
        -HashAlgorithm SHA256 `
        -IncludeChain NotRoot
    $signature = Get-AuthenticodeSignature -LiteralPath $signedPath
    $pfxEvidence = Assert-ReleaseSignature -Path $signedPath -Label 'Signed fixture' -AllowedPins @($pin) -TrustSelfSigned $true
    if ($pfxEvidence.Thumbprint -cne $certificate.Thumbprint -or $pfxEvidence.SpkiSha256 -cne $pin) {
        throw 'PFX signature evidence differs from the pinned test certificate.'
    }
    Assert-ThrowsLike -Pattern '*signer SPKI SHA-256 is not allowed*' -Script {
        Assert-ReleaseSignature -Path $signedPath -Label 'Signed fixture' -AllowedPins @($rotationPin) -TrustSelfSigned $true
    }
    if ($null -eq $signature.SignerCertificate -or
        $signature.SignerCertificate.Thumbprint -ne $certificate.Thumbprint -or
        -not (Test-SelfSignedTrustStatus -Signature $signature -Path $signedPath)) {
        throw "Cryptographic self-signed verification rejected an intact signed PE: $($signedResult.Status) $($signedResult.StatusMessage)"
    }
    Initialize-NocttyAuthenticodeVerifier
    # WinTrust.h and wincrypt.h, x64 and ARM64. Only the provider
    # prefixes read by VerifiedSignerChain are marshalled.
    $layouts = @{
        SignerPrefix = @{ Size = 16; csCertChain = 12 }
        ProviderCertPrefix = @{ Size = 16; pCert = 8 }
        CertContextPrefix = @{ Size = 24; pbCertEncoded = 8; cbCertEncoded = 16 }
        WintrustData = @{ Size = 88; fdwRevocationChecks = 28; dwStateAction = 48; hWVTStateData = 56 }
    }
    foreach ($name in $layouts.Keys) {
        $type = [NocttyAuthenticodeVerifier].GetNestedType($name, 'NonPublic')
        foreach ($field in $layouts[$name].Keys) {
            $actual = if ($field -eq 'Size') { [Runtime.InteropServices.Marshal]::SizeOf([type]$type) }
                      else { [Runtime.InteropServices.Marshal]::OffsetOf($type, $field).ToInt32() }
            if ($actual -ne $layouts[$name][$field]) { throw "Wrong WinTrust layout for $name.$field" }
        }
    }
    if (-not [NocttyAuthenticodeVerifier]::VerifyEmbeddedSignatureAndFileHash($signedPath)) {
        throw 'Direct Authenticode verifier rejected an intact signed PE.'
    }

    # A valid file hash alone cannot supply a Windows-trusted signer chain.
    Assert-ThrowsLike -Pattern '*WinVerifyTrust failed*' -Script { Get-VerifiedSignerChain -Path $signedPath }

    $bodyTamperedPath = Join-Path $tempRoot 'body-tampered-host.exe'
    Copy-Item -LiteralPath $signedPath -Destination $bodyTamperedPath
    Set-TestFileByte -Path $bodyTamperedPath -Offset 4096
    $bodyTamperedSignature = Get-AuthenticodeSignature -LiteralPath $bodyTamperedPath
    if (Test-SelfSignedTrustStatus -Signature $bodyTamperedSignature -Path $bodyTamperedPath) {
        throw 'Self-signed verification accepted a PE with a modified signed body.'
    }
    if ([NocttyAuthenticodeVerifier]::VerifyEmbeddedSignatureAndFileHash($bodyTamperedPath)) {
        throw 'Direct Authenticode verifier accepted a PE with a modified signed body.'
    }

    $signatureTamperedPath = Join-Path $tempRoot 'signature-tampered-host.exe'
    Copy-Item -LiteralPath $signedPath -Destination $signatureTamperedPath
    $certificateTableOffset = Get-PeCertificateTableOffset -Path $signatureTamperedPath
    Set-TestFileByte -Path $signatureTamperedPath -Offset ($certificateTableOffset + 16)
    $signatureTamperedSignature = Get-AuthenticodeSignature -LiteralPath $signatureTamperedPath
    if (Test-SelfSignedTrustStatus -Signature $signatureTamperedSignature -Path $signatureTamperedPath) {
        throw 'Self-signed verification accepted a PE with a modified PKCS#7 signature.'
    }
    if ([NocttyAuthenticodeVerifier]::VerifyEmbeddedSignatureAndFileHash($signatureTamperedPath)) {
        throw 'Direct Authenticode verifier accepted a PE with a modified PKCS#7 signature.'
    }
}
finally {
    if ($null -ne $certificate) { $certificate.Dispose() }
    $rsa.Dispose()
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'signing trust policy tests: PASS' -ForegroundColor Green
