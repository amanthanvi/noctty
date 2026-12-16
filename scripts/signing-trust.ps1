function Get-UpdaterPublisherSpkiPins {
    param(
        [Parameter(Mandatory)]
        [string] $SourcePath
    )

    $source = [System.IO.File]::ReadAllText($SourcePath)
    $allowlists = [regex]::Matches(
        $source,
        '(?ms)^const\s+pinned_publisher_spki_sha256\s*=\s*\[_\]\[Sha256\.digest_length\]u8\s*\{(?<body>.*?)^\};[ \t]*\r?$'
    )
    if ($allowlists.Count -ne 1) {
        throw 'Expected exactly one literal pinned_publisher_spki_sha256 declaration in the updater.'
    }

    # A commented-out retiring key or a nonliteral entry must never become
    # another way around the timestamped Artifact Signing policy.
    $body = $allowlists[0].Groups['body'].Value -creplace '(?m)//.*$', ''
    $entryPattern = '\.\s*\{(?<bytes>[^}]*)\}\s*,'
    if (-not [string]::IsNullOrWhiteSpace(($body -creplace $entryPattern, ''))) {
        throw 'Malformed updater publisher pin allowlist.'
    }
    $pins = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in [regex]::Matches($body, $entryPattern)) {
        $bytes = $entry.Groups['bytes'].Value
        $bytePattern = '0x(?<byte>[0-9a-fA-F]{2})\s*,'
        $hexBytes = [regex]::Matches($bytes, $bytePattern)
        if (-not [string]::IsNullOrWhiteSpace(($bytes -creplace $bytePattern, ''))) {
            throw 'Malformed updater publisher pin byte.'
        }
        if ($hexBytes.Count -ne 32) {
            throw "Updater publisher pin entry must contain exactly 32 bytes; found $($hexBytes.Count)."
        }
        $pin = (($hexBytes | ForEach-Object { $_.Groups['byte'].Value }) -join '').ToLowerInvariant()
        if ($pin -ceq ('0' * 64) -or $pins.Contains($pin)) { throw 'Empty or duplicate updater publisher pin.' }
        $pins.Add($pin)
    }
    if ($pins.Count -eq 0) {
        throw 'Updater publisher pin allowlist must not be empty.'
    }
    return @($pins)
}

function Test-ArtifactSigningSubscriberEku {
    param([string] $Value)

    # Four canonical decimal arcs distinguish a subscriber from the generic
    # 1.3.6.1.4.1.311.97.1.0 EKU shared by every profile.
    if ($Value -cnotmatch '\A1\.3\.6\.1\.4\.1\.311\.97(?:\.(?:0|[1-9][0-9]{0,9})){4}\z' -or
        $Value -ceq '1.3.6.1.4.1.311.97.0.0.0.0') { return $false }
    foreach ($arc in ($Value.Split('.') | Select-Object -Last 4)) {
        if ([long]$arc -gt [uint32]::MaxValue) { return $false }
    }
    return $true
}

# The two literal arrays are data from the candidate checkout. Never execute
# candidate code or infer a pin from a comment, a reference or a partial list.
function Get-UpdaterArtifactSigningPins {
    param(
        [Parameter(Mandatory)] [string] $SourcePath,
        [switch] $Required
    )

    $source = [IO.File]::ReadAllText($SourcePath)
    $declarations = @{
        Ekus = 'pinned_publisher_artifact_signing_ekus'
        PcaTbsSha256 = 'pinned_publisher_artifact_signing_pca_tbs_sha256'
    }
    if ($source -cnotmatch '\bpinned_publisher_artifact_signing_(?:ekus|pca_tbs_sha256)\b') {
        if ($Required) {
            throw 'The updater does not accept Azure Artifact Signing. Check the PCA and subscriber EKU pins in the candidate source.'
        }
        return $null # Historical release, SPKI pins only.
    }

    $pins = @{}
    foreach ($key in $declarations.Keys) {
        $name = $declarations[$key]
        # Only a closing line ends the array. A rotation comment can contain
        # braces, and the literal parser below still checks every entry.
        $matchesFound = [regex]::Matches($source,
            "(?ms)^const[ \t]+$name[ \t]*=[ \t]*\[_\]\[\]const[ \t]+u8[ \t]*\{[ \t]*\r?\n(?<body>.*?)^\};[ \t]*\r?$")
        if ($matchesFound.Count -ne 1) {
            throw "Expected exactly one literal $name declaration in the updater."
        }
        $values = [System.Collections.Generic.List[string]]::new()
        foreach ($line in $matchesFound[0].Groups['body'].Value -split '\r?\n') {
            if ($line -cmatch '^[ \t]*(?://.*)?$') { continue }
            $literal = [regex]::Match($line, '^[ \t]*"(?<pin>[^"\\]+)",[ \t]*(?://.*)?$')
            if (-not $literal.Success) {
                throw "Expected one quoted pin per line in $name."
            }
            $value = $literal.Groups['pin'].Value
            if ($key -eq 'Ekus') {
                if (-not (Test-ArtifactSigningSubscriberEku -Value $value)) {
                    throw "Invalid Artifact Signing subscriber EKU in $name."
                }
            }
            elseif ($value -cnotmatch '\A[0-9a-f]{64}\z' -or $value -ceq ('0' * 64)) {
                throw "Invalid Artifact Signing PCA TBS SHA-256 in $name."
            }
            if ($values.Contains($value)) { throw "Duplicate pin in $name." }
            $values.Add($value)
        }
        if ($values.Count -eq 0) { throw "Updater $name must not be empty." }
        $pins[$key] = $values.ToArray()
    }
    return [pscustomobject]$pins
}

function Get-CertificateSpkiSha256 {
    param(
        [Parameter(Mandatory)]
        [System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate
    )

    $key = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPublicKey($Certificate)
    if ($null -eq $key) {
        $key = [System.Security.Cryptography.X509Certificates.ECDsaCertificateExtensions]::GetECDsaPublicKey($Certificate)
    }
    if ($null -eq $key) {
        throw "Unsupported signing public-key algorithm: $($Certificate.PublicKey.Oid.Value)"
    }

    try {
        $spki = $key.ExportSubjectPublicKeyInfo()
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            return ([Convert]::ToHexString($sha256.ComputeHash($spki))).ToLowerInvariant()
        }
        finally {
            $sha256.Dispose()
        }
    }
    finally {
        $key.Dispose()
    }
}

function Initialize-NocttyAuthenticodeVerifier {
    if ('NocttyAuthenticodeVerifier' -as [type]) {
        return
    }

    try {
        Add-Type -AssemblyName System.Security.Cryptography.Pkcs -ErrorAction Stop
    }
    catch {
        # Windows PowerShell 5.1 exposes SignedCms from System.Security.
        Add-Type -AssemblyName System.Security -ErrorAction Stop
    }
    $pkcsAssembly = [System.Security.Cryptography.Pkcs.SignedCms].Assembly.Location

    Add-Type -ReferencedAssemblies $pkcsAssembly -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Security.Cryptography.Pkcs;

public static class NocttyAuthenticodeVerifier
{
    private const uint CertQueryObjectFile = 1;
    private const uint CertQueryContentFlagPkcs7SignedEmbed = 0x00000400;
    private const uint CertQueryFormatFlagBinary = 0x00000002;
    private const uint CmsgEncodedMessage = 29;
    private const uint WtdUiNone = 2;
    private const uint WtdChoiceFile = 1;
    private const uint WtdRevocationCheckNone = 0x00000010;
    private const uint WtdHashOnlyFlag = 0x00000200;
    private const uint WtdCacheOnlyUrlRetrieval = 0x00001000;
    private const uint WtdDisableMd2Md4 = 0x00002000;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WintrustFileInfo
    {
        internal uint cbStruct;
        [MarshalAs(UnmanagedType.LPWStr)] internal string pcwszFilePath;
        internal IntPtr hFile;
        internal IntPtr pgKnownSubject;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WintrustData
    {
        internal uint cbStruct;
        internal IntPtr pPolicyCallbackData;
        internal IntPtr pSIPClientData;
        internal uint dwUIChoice;
        internal uint fdwRevocationChecks;
        internal uint dwUnionChoice;
        internal IntPtr pFile;
        internal uint dwStateAction;
        internal IntPtr hWVTStateData;
        internal IntPtr pwszURLReference;
        internal uint dwProvFlags;
        internal uint dwUIContext;
        internal IntPtr pSignatureSettings;
    }

    [DllImport("crypt32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptQueryObject(
        uint dwObjectType,
        [MarshalAs(UnmanagedType.LPWStr)] string pvObject,
        uint dwExpectedContentTypeFlags,
        uint dwExpectedFormatTypeFlags,
        uint dwFlags,
        out uint pdwMsgAndCertEncodingType,
        out uint pdwContentType,
        out uint pdwFormatType,
        out IntPtr phCertStore,
        out IntPtr phMsg,
        IntPtr ppvContext);

    [DllImport("crypt32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptMsgGetParam(
        IntPtr hCryptMsg,
        uint dwParamType,
        uint dwIndex,
        IntPtr pvData,
        ref uint pcbData);

    [DllImport("crypt32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CryptMsgClose(IntPtr hCryptMsg);

    [DllImport("crypt32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CertCloseStore(IntPtr hCertStore, uint dwFlags);

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern int WinVerifyTrust(
        IntPtr hwnd,
        [In] ref Guid pgActionID,
        ref WintrustData pWVTData);

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern IntPtr WTHelperProvDataFromStateData(IntPtr state);

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern IntPtr WTHelperGetProvSignerFromChain(
        IntPtr provider, uint index, int counterSigner, uint counterIndex);

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern IntPtr WTHelperGetProvCertFromChain(IntPtr signer, uint index);

    // WinTrust.h prefixes only. Use the helper for indexing rather than
    // depending on the full CRYPT_PROVIDER_CERT stride.
    [StructLayout(LayoutKind.Sequential)]
    private struct SignerPrefix
    {
        internal uint cbStruct, timeLow, timeHigh, csCertChain;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProviderCertPrefix
    {
        internal uint cbStruct;
        internal IntPtr pCert;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CertContextPrefix
    {
        internal uint dwCertEncodingType;
        internal IntPtr pbCertEncoded;
        internal uint cbCertEncoded;
    }

    // Use the same trust flags and primary signer as the updater. A second
    // X509Chain.Build can take another path when a CA is cross-signed.
    public static byte[][] VerifiedSignerChain(string path)
    {
        var file = new WintrustFileInfo {
            cbStruct = (uint)Marshal.SizeOf<WintrustFileInfo>(),
            pcwszFilePath = path
        };
        var data = new WintrustData {
            cbStruct = (uint)Marshal.SizeOf<WintrustData>(),
            dwUIChoice = WtdUiNone,
            fdwRevocationChecks = 1, // WTD_REVOKE_WHOLECHAIN
            dwUnionChoice = WtdChoiceFile,
            dwStateAction = 1 // WTD_STATEACTION_VERIFY
        };
        Guid action = new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");
        data.pFile = Marshal.AllocCoTaskMem(Marshal.SizeOf<WintrustFileInfo>());
        bool marshalled = false;
        try
        {
            Marshal.StructureToPtr(file, data.pFile, false);
            marshalled = true;
            int status = WinVerifyTrust(IntPtr.Zero, ref action, ref data);
            if (status != 0 || data.hWVTStateData == IntPtr.Zero)
                throw new InvalidOperationException("WinVerifyTrust failed: " + status.ToString("X8"));
            IntPtr provider = WTHelperProvDataFromStateData(data.hWVTStateData);
            IntPtr signer = provider == IntPtr.Zero ? IntPtr.Zero :
                WTHelperGetProvSignerFromChain(provider, 0, 0, 0);
            if (signer == IntPtr.Zero) throw new InvalidOperationException("Missing Authenticode signer.");
            var info = Marshal.PtrToStructure<SignerPrefix>(signer);
            if (info.cbStruct < Marshal.SizeOf<SignerPrefix>() || info.csCertChain < 3)
                throw new InvalidOperationException("Missing signer intermediates.");
            var result = new byte[info.csCertChain][];
            for (uint i = 0; i < info.csCertChain; i++)
            {
                IntPtr entry = WTHelperGetProvCertFromChain(signer, i);
                if (entry == IntPtr.Zero) throw new InvalidOperationException("Missing provider entry.");
                var cert = Marshal.PtrToStructure<ProviderCertPrefix>(entry);
                if (cert.cbStruct < Marshal.SizeOf<ProviderCertPrefix>() || cert.pCert == IntPtr.Zero)
                    throw new InvalidOperationException("Missing signer certificate.");
                var context = Marshal.PtrToStructure<CertContextPrefix>(cert.pCert);
                if (context.pbCertEncoded == IntPtr.Zero || context.cbCertEncoded == 0)
                    throw new InvalidOperationException("Empty signer certificate.");
                result[i] = new byte[context.cbCertEncoded];
                Marshal.Copy(context.pbCertEncoded, result[i], 0, result[i].Length);
            }
            return result;
        }
        finally
        {
            if (data.hWVTStateData != IntPtr.Zero)
            {
                data.dwStateAction = 2; // WTD_STATEACTION_CLOSE
                WinVerifyTrust(IntPtr.Zero, ref action, ref data);
            }
            if (marshalled) Marshal.DestroyStructure<WintrustFileInfo>(data.pFile);
            Marshal.FreeCoTaskMem(data.pFile);
        }
    }

    public static bool VerifyEmbeddedSignatureAndFileHash(string path)
    {
        IntPtr certificateStore = IntPtr.Zero;
        IntPtr message = IntPtr.Zero;
        try
        {
            uint encoding;
            uint contentType;
            uint formatType;
            if (!CryptQueryObject(
                    CertQueryObjectFile,
                    path,
                    CertQueryContentFlagPkcs7SignedEmbed,
                    CertQueryFormatFlagBinary,
                    0,
                    out encoding,
                    out contentType,
                    out formatType,
                    out certificateStore,
                    out message,
                    IntPtr.Zero))
            {
                return false;
            }

            uint encodedSize = 0;
            if (!CryptMsgGetParam(message, CmsgEncodedMessage, 0, IntPtr.Zero, ref encodedSize) ||
                encodedSize == 0)
            {
                return false;
            }

            IntPtr encoded = Marshal.AllocCoTaskMem((int)encodedSize);
            try
            {
                if (!CryptMsgGetParam(message, CmsgEncodedMessage, 0, encoded, ref encodedSize))
                {
                    return false;
                }
                byte[] bytes = new byte[encodedSize];
                Marshal.Copy(encoded, bytes, 0, (int)encodedSize);
                SignedCms signedCms = new SignedCms();
                signedCms.Decode(bytes);
                // Verify the PKCS#7 signer without imposing machine trust roots.
                signedCms.CheckSignature(true);
            }
            finally
            {
                Marshal.FreeCoTaskMem(encoded);
            }

            WintrustFileInfo fileInfo = new WintrustFileInfo
            {
                cbStruct = (uint)Marshal.SizeOf(typeof(WintrustFileInfo)),
                pcwszFilePath = path,
                hFile = IntPtr.Zero,
                pgKnownSubject = IntPtr.Zero,
            };
            IntPtr fileInfoPointer = Marshal.AllocCoTaskMem(Marshal.SizeOf(typeof(WintrustFileInfo)));
            bool fileInfoMarshalled = false;
            try
            {
                Marshal.StructureToPtr(fileInfo, fileInfoPointer, false);
                fileInfoMarshalled = true;
                WintrustData trustData = new WintrustData
                {
                    cbStruct = (uint)Marshal.SizeOf(typeof(WintrustData)),
                    dwUIChoice = WtdUiNone,
                    fdwRevocationChecks = 0,
                    dwUnionChoice = WtdChoiceFile,
                    pFile = fileInfoPointer,
                    dwProvFlags = WtdRevocationCheckNone |
                        WtdHashOnlyFlag |
                        WtdCacheOnlyUrlRetrieval |
                        WtdDisableMd2Md4,
                };
                Guid action = new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");
                return WinVerifyTrust(new IntPtr(-1), ref action, ref trustData) == 0;
            }
            finally
            {
                if (fileInfoMarshalled)
                {
                    Marshal.DestroyStructure(fileInfoPointer, typeof(WintrustFileInfo));
                }
                Marshal.FreeCoTaskMem(fileInfoPointer);
            }
        }
        catch
        {
            return false;
        }
        finally
        {
            if (message != IntPtr.Zero) CryptMsgClose(message);
            if (certificateStore != IntPtr.Zero) CertCloseStore(certificateStore, 0);
        }
    }
}
'@
}

function Test-SelfSignedTrustStatus {
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Signature] $Signature,
        [Parameter(Mandatory)]
        [string] $Path
    )

    if ($Signature.Status -eq [System.Management.Automation.SignatureStatus]::Valid) {
        return $true
    }
    if ($Signature.Status -eq [System.Management.Automation.SignatureStatus]::NotTrusted) {
        return $true
    }
    if ($Signature.Status -ne [System.Management.Automation.SignatureStatus]::UnknownError -or
        -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $false
    }
    Initialize-NocttyAuthenticodeVerifier
    return [NocttyAuthenticodeVerifier]::VerifyEmbeddedSignatureAndFileHash(
        [System.IO.Path]::GetFullPath($Path)
    )
}

function Get-CertificateTbsSha256 {
    param([Parameter(Mandatory)] [byte[]] $Der)

    # ReadEncodedValue includes the TBSCertificate SEQUENCE tag and length.
    $reader = [System.Formats.Asn1.AsnReader]::new(
        $Der,
        [System.Formats.Asn1.AsnEncodingRules]::DER
    )
    $tbs = $reader.ReadSequence().ReadEncodedValue().ToArray()
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($tbs)).ToLowerInvariant()
}

function Get-VerifiedSignerChain {
    param([Parameter(Mandatory)] [string] $Path)

    Initialize-NocttyAuthenticodeVerifier
    return ,([NocttyAuthenticodeVerifier]::VerifiedSignerChain([IO.Path]::GetFullPath($Path)))
}

function Get-ArtifactSigningIdentity {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,
        [Parameter(Mandatory)] $Pins
    )

    $extensions = @($Certificate.Extensions | Where-Object { $_.Oid.Value -ceq '2.5.29.37' })
    if ($extensions.Count -ne 1) { throw 'Artifact Signing leaf must have one EKU extension.' }
    $usages = @($extensions[0].EnhancedKeyUsages | ForEach-Object { $_.Value })
    $subscriber = @($usages | Where-Object {
        $_ -cmatch '\A1\.3\.6\.1\.4\.1\.311\.97(?:\.|\z)' -and
        $_ -cne '1.3.6.1.4.1.311.97.1.0'
    })
    if ($usages -cnotcontains '1.3.6.1.5.5.7.3.3' -or $subscriber.Count -ne 1 -or
        -not (Test-ArtifactSigningSubscriberEku -Value $subscriber[0]) -or
        [Array]::IndexOf($Pins.Ekus, $subscriber[0]) -lt 0) {
        throw 'Artifact Signing leaf must have code signing and one pinned subscriber EKU.'
    }

    $chain = Get-VerifiedSignerChain -Path $Path
    if ($chain.Length -lt 3 -or
        [Convert]::ToBase64String($chain[0]) -cne [Convert]::ToBase64String($Certificate.RawData)) {
        throw 'WinVerifyTrust did not verify the same Authenticode signer.'
    }
    # The EOC CA can sit between the leaf and the PCA. Neither the leaf
    # nor the trust anchor is an eligible PCA, even if listed by mistake.
    $pca = $null
    for ($i = 1; $i -lt $chain.Length - 1; $i++) {
        $hash = Get-CertificateTbsSha256 -Der $chain[$i]
        if ([Array]::IndexOf($Pins.PcaTbsSha256, $hash) -lt 0) { continue }
        if ($pca) { throw 'Ambiguous Artifact Signing PCA in signer chain.' }
        $pca = $hash
    }
    if (-not $pca) { throw 'Artifact Signing signer chain has no pinned PCA.' }
    return [pscustomobject]@{ PcaTbsSha256 = $pca; SubscriberEku = $subscriber[0] }
}

# Installed updaters keep both identities for migration. Release verification
# can be stricter because we know which signer issued each release. The last
# PFX release shipped the Azure pins but was itself signed with the old key.
function Get-ReleaseSigningPolicy {
    param(
        [Parameter(Mandatory)] [version] $Version,
        [Parameter(Mandatory)] [string] $SourcePath,
        [bool] $TrustSelfSigned = $false
    )

    if ($Version -le [version]'1.4.102') {
        return @{
            AllowedPins = @(Get-UpdaterPublisherSpkiPins -SourcePath $SourcePath)
            TrustSelfSigned = $TrustSelfSigned
        }
    }

    return @{
        AllowedPins = @()
        ArtifactSigningPins = Get-UpdaterArtifactSigningPins -SourcePath $SourcePath -Required
        TrustSelfSigned = $false
    }
}

function Assert-ReleaseSignature {
    param(
        [Parameter(Mandatory)]
        [string] $Path,

        [Parameter(Mandatory)]
        [string] $Label,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]] $AllowedPins,

        [Parameter(Mandatory)]
        [bool] $TrustSelfSigned,

        $ArtifactSigningPins
    )

    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $certificate = $signature.SignerCertificate
    if ($null -eq $certificate) {
        throw "$Label has no Authenticode signer certificate: $Path"
    }

    $pin = Get-CertificateSpkiSha256 -Certificate $certificate
    $valid = $signature.Status -eq [System.Management.Automation.SignatureStatus]::Valid
    $identity = $null
    if ([Array]::IndexOf($AllowedPins, $pin) -ge 0) {
        if (-not $valid -and -not ($TrustSelfSigned -and
            $certificate.Subject -eq $certificate.Issuer -and
            (Test-SelfSignedTrustStatus -Signature $signature -Path $Path))) {
            throw "$Label Authenticode signature is not valid: $($signature.Status)"
        }
    }
    else {
        if ($null -eq $ArtifactSigningPins) { throw "$Label signer SPKI SHA-256 is not allowed: $pin" }
        if (-not $valid -or $signature.SignatureType -ne [System.Management.Automation.SignatureType]::Authenticode) {
            throw "$Label requires a valid embedded Authenticode signature for Artifact Signing."
        }
        if ($null -eq $signature.TimeStamperCertificate) {
            throw "$Label requires an Authenticode timestamp for Artifact Signing."
        }
        $identity = Get-ArtifactSigningIdentity -Certificate $certificate -Pins $ArtifactSigningPins -Path $Path
    }

    return [pscustomobject]@{
        Label = $Label
        Thumbprint = $certificate.Thumbprint
        SpkiSha256 = $pin
        Status = [string]$signature.Status
        ArtifactSigningIdentity = $identity
    }
}

# Compare every file from every architecture, even during an allowlist
# overlap. Only Artifact Signing may rotate its leaf within one release.
function Assert-ConsistentReleaseSigner {
    param([Parameter(Mandatory)] [object[]] $Evidence)

    $first = $Evidence[0]
    $identity = $first.ArtifactSigningIdentity
    foreach ($item in $Evidence) {
        $other = $item.ArtifactSigningIdentity
        if (($null -eq $identity) -ne ($null -eq $other)) {
            throw 'Release files mix PFX and Artifact Signing identities.'
        }
        if ($null -ne $identity) {
            if (-not $identity.PcaTbsSha256 -or -not $identity.SubscriberEku -or
                $other.PcaTbsSha256 -cne $identity.PcaTbsSha256 -or
                $other.SubscriberEku -cne $identity.SubscriberEku) {
                throw 'Release files must share one Artifact Signing PCA and subscriber EKU.'
            }
        }
        elseif (-not $first.Thumbprint -or -not $first.SpkiSha256 -or
            $item.Thumbprint -cne $first.Thumbprint -or $item.SpkiSha256 -cne $first.SpkiSha256) {
            throw 'Release files must use one consistent PFX certificate and SPKI.'
        }
    }
    if ($null -ne $identity) { return "Artifact Signing PCA TBS SHA-256 $($identity.PcaTbsSha256), EKU $($identity.SubscriberEku)" }
    return "SPKI $($first.SpkiSha256)"
}

function Get-ChecksumEntries {
    param(
        [Parameter(Mandatory)]
        [string] $Path
    )

    $entries = [ordered]@{}
    foreach ($line in @(Get-Content -LiteralPath $Path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $match = [regex]::Match($line, '^(?<hash>[0-9a-fA-F]{64}) \*(?<name>[^\\/]+)$')
        if (-not $match.Success) {
            throw "Malformed checksum line in $Path`: $line"
        }
        $name = $match.Groups['name'].Value
        if ($entries.Contains($name)) {
            throw "Duplicate checksum entry '$name' in $Path."
        }
        $entries[$name] = $match.Groups['hash'].Value.ToLowerInvariant()
    }
    return $entries
}

function Import-CodeSigningCertificate {
    param(
        [string] $PfxBase64,
        [string] $PfxPath,
        [Parameter(Mandatory)]
        [string] $Password
    )

    if (-not [string]::IsNullOrWhiteSpace($PfxBase64) -and -not [string]::IsNullOrWhiteSpace($PfxPath)) {
        throw 'Set only one PFX source.'
    }
    $bytes = if (-not [string]::IsNullOrWhiteSpace($PfxBase64)) {
        try { [Convert]::FromBase64String($PfxBase64) }
        catch { throw "WINDOWS_CODESIGN_PFX_BASE64 is not valid base64: $($_.Exception.Message)" }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($PfxPath)) {
        [System.IO.File]::ReadAllBytes($PfxPath)
    }
    else {
        throw 'A PFX source is required.'
    }

    $flags = [System.Security.Cryptography.X509Certificates.X509KeyStorageFlags]::EphemeralKeySet
    try {
        $loaderType = [type]::GetType(
            'System.Security.Cryptography.X509Certificates.X509CertificateLoader, System.Security.Cryptography'
        )
        if ($null -eq $loaderType) {
            throw 'X509CertificateLoader is required; run release preflight with PowerShell 7.5 / .NET 9 or newer.'
        }
        return [System.Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadPkcs12(
            $bytes,
            $Password,
            $flags,
            [System.Security.Cryptography.X509Certificates.Pkcs12LoaderLimits]::Defaults
        )
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function Assert-CodeSigningCertificatePolicy {
    param(
        [Parameter(Mandatory)]
        [System.Security.Cryptography.X509Certificates.X509Certificate2] $Certificate,
        [Parameter(Mandatory)]
        [string] $UpdaterSourcePath,
        [ValidateRange(1, 3650)]
        [int] $MinimumValidityDays = 180,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )

    if (-not $Certificate.HasPrivateKey) {
        throw 'Code-signing PFX does not contain a private key.'
    }
    $notBefore = [DateTimeOffset]::new($Certificate.NotBefore.ToUniversalTime())
    $notAfter = [DateTimeOffset]::new($Certificate.NotAfter.ToUniversalTime())
    if ($Now -lt $notBefore -or $Now -ge $notAfter) {
        throw "Code-signing certificate is not currently valid ($notBefore .. $notAfter)."
    }
    $remainingDays = [Math]::Floor(($notAfter - $Now).TotalDays)
    if ($remainingDays -lt $MinimumValidityDays) {
        throw "Code-signing certificate has only $remainingDays validity days remaining; at least $MinimumValidityDays are required."
    }

    $actualPin = Get-CertificateSpkiSha256 -Certificate $Certificate
    $allowedPins = @(Get-UpdaterPublisherSpkiPins -SourcePath $UpdaterSourcePath)
    if ($actualPin -notin $allowedPins) {
        throw "Signing certificate SPKI SHA-256 $actualPin is absent from the updater publisher-pin allowlist. Ship an overlap pin before rotating the signing certificate."
    }

    return [pscustomobject]@{
        Subject = $Certificate.Subject
        Thumbprint = $Certificate.Thumbprint.ToLowerInvariant()
        SpkiSha256 = $actualPin
        NotAfter = $notAfter
        RemainingValidityDays = [int]$remainingDays
        SelfSigned = $Certificate.Subject -eq $Certificate.Issuer
    }
}

# Hosted releases use all five settings with GitHub OIDC (ADR 0006).
# Local PFX fixtures must remain separate. Reject mixed configurations.
$script:ArtifactSigningVariableNames = @(
    'ARTIFACT_SIGNING_ENDPOINT',
    'ARTIFACT_SIGNING_ACCOUNT_NAME',
    'ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME',
    'ARTIFACT_SIGNING_TENANT_ID',
    'ARTIFACT_SIGNING_CLIENT_ID'
)

function Get-ArtifactSigningConfiguration {
    param(
        # Signing settings the caller has already taken out of its own
        # environment, each of which still counts as set below:
        # package-windows.ps1 removes the PFX settings before it starts any
        # child process.
        [string[]] $RemovedSettings = @()
    )

    $values = [ordered]@{}
    foreach ($name in $script:ArtifactSigningVariableNames) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            $values[$name] = $value.Trim()
        }
    }
    if ($values.Count -eq 0) {
        return $null
    }

    $missing = @($script:ArtifactSigningVariableNames | Where-Object { -not $values.Contains($_) })
    if ($missing.Count -ne 0) {
        throw "Azure Artifact Signing is partly configured; also set: $($missing -join ', ')."
    }
    foreach ($name in @('WINDOWS_CODESIGN_PFX_BASE64', 'WINDOWS_CODESIGN_PFX_PATH', 'WINDOWS_CODESIGN_PFX_PASSWORD', 'WINDOWS_CODESIGN_TRUST_SELF_SIGNED')) {
        if ($RemovedSettings -ccontains $name -or
            -not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Azure Artifact Signing is configured, so $name must be removed from the release environment."
        }
    }
    # The dlib sends a bearer token to this host; accept only the regional
    # Artifact Signing endpoints Microsoft documents.
    if ($values['ARTIFACT_SIGNING_ENDPOINT'] -notmatch '\Ahttps://[a-z0-9]+\.codesigning\.azure\.net/?\z') {
        throw "ARTIFACT_SIGNING_ENDPOINT must be a regional endpoint such as https://eus.codesigning.azure.net, got '$($values['ARTIFACT_SIGNING_ENDPOINT'])'."
    }
    foreach ($name in @('ARTIFACT_SIGNING_TENANT_ID', 'ARTIFACT_SIGNING_CLIENT_ID')) {
        $guid = [guid]::Empty
        if (-not [guid]::TryParse($values[$name], [ref]$guid)) {
            throw "$name must be a GUID."
        }
    }

    return [pscustomobject]@{
        Endpoint = $values['ARTIFACT_SIGNING_ENDPOINT']
        AccountName = $values['ARTIFACT_SIGNING_ACCOUNT_NAME']
        CertificateProfileName = $values['ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME']
        TenantId = $values['ARTIFACT_SIGNING_TENANT_ID']
        ClientId = $values['ARTIFACT_SIGNING_CLIENT_ID']
    }
}

# Preflight has no leaf to inspect. Require both complete allowlists, then
# verify the actual identity on every signed file before publishing.
function Assert-UpdaterAcceptsArtifactSigning {
    param(
        [Parameter(Mandatory)]
        [string] $UpdaterSourcePath
    )

    [void](Get-UpdaterArtifactSigningPins -SourcePath $UpdaterSourcePath -Required)
}
