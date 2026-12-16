# Code signing policy

Aman Thanvi (GitHub `amanthanvi`), the sole maintainer, authorizes Noctty
releases. The official Windows signing service is **Azure Artifact Signing**.
Only the [Release workflow](../.github/workflows/release.yml) produces
signed release artifacts. The [signing runbook](artifact-signing-runbook.md)
also describes a limited test that signs a fixed comment without publishing.

## Where the key lives

Microsoft manages the private key in hardware. The Release build uses GitHub
OIDC to authenticate from this repository's `release` environment. Its Entra
application has signing rights on the certificate profile. The runner needs
no long-lived Azure credential. **Release Readiness** checks configuration
and updater pins without signing anything.

Azure issues short-lived certificates. To identify the publisher through
daily renewals, the updater requires a Windows-trusted signature with both
of the following properties.

- The code-signing certificate carries the pinned subscriber extended key
  usage (EKU) of Noctty's certificate profile.
- An intermediate in the verified signer chain matches the pinned Microsoft
  policy certificate authority (PCA) by SHA-256 of its DER TBSCertificate.

The [decision record](adr/0006-code-signing-certificate-decision.md) explains
the choice. Windows SmartScreen evaluates reputation separately and can
still warn on a trusted signature.

## Legacy releases

The self-signed releases through **v1.4.102** retain their original
signatures. The v1.4.102 overlap release added the Azure trust rule to the
updater while retaining the existing public key pin. Earlier copies may
need a [verified manual install](verify-release.md) to move to a release
signed by Azure.

| Field               | Value                                                              |
| ------------------- | ------------------------------------------------------------------ |
| Certificate subject | `CN=winghostty Local Dev Signing`                                  |
| SPKI SHA-256        | `671ec822c41f39b1d79c31d27169b37486333c008c7a038261b4fae53818ce2a` |

The subject predates the project rename. Windows can report this
certificate as untrusted. Only the matching legacy public key qualifies
for the updater's [untrusted-root exception](adr/0005-pin-updater-publisher-public-keys.md).
The former signing PFX and password remain in the `release` environment as
recovery secrets. No current workflow consumes them. Restoring that signer
requires a reviewed change. Retirement requires explicit approval.

## What is signed

For each architecture (`x64` and `arm64`), the release build signs

- the installer, `noctty-<version>-windows-<arch>-setup.exe`
- each Noctty-built `.exe`, `.com` and `.dll` in the portable tree
- the portable payload manifest,
  `noctty-<version>-windows-<arch>-portable.manifest.ps1`

The bundled `conpty.dll` and `OpenConsole.exe` retain Microsoft's signatures.
The release verifier checks those signatures and the SHA-256 hashes in
`dist/windows/conpty-redist.json`. Checksums and GitHub build provenance
cover the ZIP containers. Source archives, the website and package-manager
manifests fall outside this signing policy.

The repository's build and published-release verifiers select the signer
by version. The installed updater keeps both trust rules for migration.

- **Through v1.4.102**, verification requires one legacy certificate and
  pinned public key throughout. Accepting an untrusted self-signed
  certificate requires explicit opt-in.
- **After v1.4.102**, only Azure signatures pass, even when a caller has
  enabled legacy trust. Signing uses SHA-256 and requires an RFC 3161
  SHA-256 timestamp. All Noctty files across both architectures must share
  one PCA and subscriber EKU, allowing the leaf to renew mid-build.

## How to verify a signature

[Verify a release](verify-release.md) covers checksums, GitHub build
provenance, the publisher pins and the separate instructions for legacy
self-signed versions. For versions with `release-manifest.json`, supply
`-ManifestSha256` with the independent digest from the original Release run
summary. Without it, **Manifest is unanchored** means the downloaded files
were checked for consistency without authenticating the manifest against
that summary. Promotion requires the independent digest.

## Reporting a problem

Report suspected compromise, an unexplained signed artifact or any other
signing problem privately through [SECURITY.md](../SECURITY.md).

## Revocation

On suspected compromise, stop publishing, disable affected signing access
and investigate which files and versions are affected. For Azure, revoke
affected certificates through Microsoft and review the federated credential
and profile role assignments. The legacy self-signed key has no issuing CA
to revoke it. A valid timestamp can preserve a signature made before a
revocation's effective date.

Withdraw affected downloads, publish a security advisory naming the affected
versions and distribute a trusted build that removes the compromised pin
and adds its replacement. Users on a compromised build must reinstall from
a verified source. The normal [rotation procedure](signing-rotation-runbook.md)
requires a trustworthy existing signer.

## Changes to this policy

Changes go through a pull request against `main` and remain in this file's
Git history.
