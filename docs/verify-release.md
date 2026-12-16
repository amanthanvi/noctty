# Verify a release

Every release publishes, for `<arch>` = `x64` and `arm64`:

- `noctty-<version>-windows-<arch>-setup.exe`, the installer
- `noctty-<version>-windows-<arch>-portable.zip`, the portable build
- `noctty-<version>-windows-<arch>-portable.manifest.ps1`, signed hashes of
  every file inside the portable ZIP
- `noctty-<version>-windows-<arch>-symbols.zip` (v1.3.133 and later), the
  debug symbols for the binaries in the portable ZIP
- `SHA256SUMS-windows-<arch>.txt`, checksums for the assets above

The installer, the manifest and the binaries inside the portable ZIP carry
Authenticode signatures. Checksums and GitHub build provenance cover the
ZIP containers. The verifier below checks that each PDB in the symbols ZIP
carries the GUID and age of the matching signed binary in the portable ZIP.

Three checks answer three different questions. None replaces another.

## 1. Did the bytes arrive intact?

Download the installer or the portable ZIP and the checksum file from the
same release page, then hash the file you downloaded:

```powershell
Get-FileHash .\noctty-<version>-windows-<arch>-setup.exe -Algorithm SHA256
Get-FileHash .\noctty-<version>-windows-<arch>-portable.zip -Algorithm SHA256
```

Compare the result with the matching line in `SHA256SUMS-windows-<arch>.txt`.
On any mismatch, stop: delete the file and download it again.

A checksum proves the file matches the release page. It does not prove who
published it, because whoever could replace the binary could replace the
checksum file next to it.

## 2. Was it built by this repository's release workflow?

For v1.3.124 and later, GitHub attaches build provenance to each payload
except the static icon. The Release run summary supplies a separate digest
for `release-manifest.json` when present. Bind the provenance check to this
repository and its release workflow.

```powershell
gh attestation verify .\noctty-<version>-windows-<arch>-portable.zip `
  --repo amanthanvi/noctty `
  --signer-workflow amanthanvi/noctty/.github/workflows/release.yml
```

## 3. Did Noctty sign it?

The repository verifier downloads the whole release. It compares GitHub
digests and checksum entries, verifies the provenance attestations, validates
the signed portable manifest and its payload hashes, and checks the symbols
against the binaries (v1.3.133 and later). All Noctty signatures must match
one pinned publisher identity.

For v1.3.124 and later, use PowerShell 7 on Windows with Git and GitHub CLI
2.93.0 or later. Replace `<version>` with the version number without the
`v`, for example `1.4.102`. This runs the verifier from the release's own
tag. The child process enables the self-signed exception only for versions
through 1.4.102. It leaves your environment and the Windows trust store
unchanged.

```powershell
$version = "<version>"
git clone --branch "v$version" --depth 1 https://github.com/amanthanvi/noctty.git &&
Set-Location .\noctty &&
pwsh -NoProfile -Command {
  param($version)
  $env:WINDOWS_CODESIGN_TRUST_SELF_SIGNED = ([version]$version -le [version]"1.4.102").ToString()
  .\scripts\verify-published-release.ps1 -Version $version
} -Args $version
```

Stop if any check fails. Older verifiers can print PASS with
`provenance skipped` when `gh attestation verify` is missing. Treat that
summary as a failure, upgrade GitHub CLI and rerun the verifier.

For releases that carry `release-manifest.json`, this public command also
checks every payload file against the manifest and GitHub's SHA-256 digests.
Without an independent digest it prints **Manifest is unanchored**.
Signature and provenance verification still run. To check agreement with
the original build, copy `release-manifest.json SHA-256` from the original
Release run summary and add `-ManifestSha256 <sha256>` after
`-Version $version` inside the command block. Promotion always requires
this digest. Omit it for older releases without a manifest to avoid
`ManifestMissing`.

## Azure Artifact Signing

The release workflow uses Azure Artifact Signing for new releases. The
verifier requires a timestamped Authenticode signature that Windows trusts.
It also checks two values from the [updater](../src/update/github_releases.zig).
The signer's certificate must carry Noctty's subscriber extended key usage
(EKU), and the verified chain must contain the pinned Microsoft policy
certificate authority (PCA). This lets the signing certificate rotate while
the publisher identity stays the same.

Windows can verify the publisher of these files. SmartScreen also considers
the download's reputation and can still warn. See the
[code signing policy](code-signing-policy.md) for who can sign and how
Noctty handles key compromise.

## Self-signed releases

Downloads through **v1.4.102** still use the original self-signed certificate.
For each such release, all Noctty files must share one certificate whose
public key matches the updater's pin.

| Field               | Value                                                              |
| ------------------- | ------------------------------------------------------------------ |
| Certificate subject | `CN=winghostty Local Dev Signing`                                  |
| SPKI SHA-256        | `671ec822c41f39b1d79c31d27169b37486333c008c7a038261b4fae53818ce2a` |

The subject predates the Noctty rename. Windows does not trust this root
by default, so PowerShell can report `UnknownError`. The verifier's legacy
exception requires a cryptographically valid signature and a matching
public key. You do not need to install the certificate.

The v1.4.102 updater recognizes both the legacy key and the Azure identity.
If an older updater rejects a newer release, verify and install the new
release manually. See the [rotation runbook](signing-rotation-runbook.md)
and the [Artifact Signing runbook](artifact-signing-runbook.md).

## Legacy release v1.3.123

v1.3.123 was the last release under the `winghostty-*` asset layout, and the
verifier above does not accept it. Check its checksum with step 1, then verify
the embedded signatures manually. The block below accepts the installer, the
portable ZIP, or both; for the ZIP it requires exactly the three expected PE
files and rejects any other. It stops before doing anything on Windows
PowerShell 5.1, so run it in PowerShell 7 (`pwsh`).

```powershell
if ($PSVersionTable.PSVersion.Major -lt 7) { throw "Run this block in PowerShell 7 (pwsh)." }
$workRoot = Join-Path ([IO.Path]::GetTempPath()) ("noctty-release-verification-" + [Guid]::NewGuid().ToString("N"))
[IO.Directory]::CreateDirectory($workRoot) | Out-Null
try {
  $setup = ".\winghostty-1.3.123-windows-<arch>-setup.exe"
  $portable = ".\winghostty-1.3.123-windows-<arch>-portable.zip"
  $targets = [Collections.Generic.List[string]]::new()
  if (Test-Path -LiteralPath $setup) { $targets.Add((Resolve-Path -LiteralPath $setup).Path) }
  if (Test-Path -LiteralPath $portable) {
    $portableRoot = Join-Path $workRoot "portable"
    Expand-Archive -LiteralPath $portable -DestinationPath $portableRoot
    $expectedPortablePe = @("winghostty\winghostty.com", "winghostty\winghostty.exe", "winghostty\ghostty-vt.dll")
    $portablePe = @(
      Get-ChildItem -LiteralPath $portableRoot -File -Recurse -Force | Where-Object {
        $stream = [IO.File]::OpenRead($_.FullName)
        try { $stream.Length -ge 2 -and $stream.ReadByte() -eq 0x4D -and $stream.ReadByte() -eq 0x5A }
        finally { $stream.Dispose() }
      } | ForEach-Object { [IO.Path]::GetRelativePath($portableRoot, $_.FullName) }
    )
    $missingPe = @($expectedPortablePe | Where-Object { $_ -notin $portablePe })
    $unexpectedPe = @($portablePe | Where-Object { $_ -notin $expectedPortablePe })
    if ($missingPe.Count -gt 0 -or $unexpectedPe.Count -gt 0) {
      throw "Portable PE inventory mismatch. Missing: $($missingPe -join ', '); unexpected: $($unexpectedPe -join ', ')."
    }
    foreach ($relativePath in $expectedPortablePe) {
      $targets.Add((Resolve-Path -LiteralPath (Join-Path $portableRoot $relativePath)).Path)
    }
  }
  if ($targets.Count -eq 0) { throw "Download an installer or portable ZIP first." }
  $verifierRoot = Join-Path $workRoot "repository"
  git clone --no-checkout https://github.com/amanthanvi/noctty.git $verifierRoot
  git -C $verifierRoot checkout --detach 5220df49e39c96182cf13150c53c4fd71fbc5b10
  . (Join-Path $verifierRoot "scripts\signing-trust.ps1")
  $expectedSpki = "671ec822c41f39b1d79c31d27169b37486333c008c7a038261b4fae53818ce2a"
  foreach ($target in $targets) {
    Assert-ReleaseSignature `
      -Path $target `
      -Label (Split-Path $target -Leaf) `
      -AllowedPins @($expectedSpki) `
      -TrustSelfSigned $true | Format-List
  }
} finally {
  if ([IO.Directory]::Exists($workRoot)) { [IO.Directory]::Delete($workRoot, $true) }
}
```

The commit it checks out is pinned so the helper it dot-sources cannot change
underneath you.
