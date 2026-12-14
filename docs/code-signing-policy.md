# Code signing policy

This page states who signs Noctty releases, where the signing key lives, what
is signed, how you can check it, and what happens if the key is compromised.
It describes the project as it is today. Where a decision has been made but not
yet carried out, it says so.

## Who may sign

Aman Thanvi (GitHub `amanthanvi`), the sole maintainer, is the only person who
may sign a Noctty release. No other person, organisation, or automated system
is authorised to sign anything under the Noctty name.

Signing only happens inside the `Release` GitHub Actions workflow
(`.github/workflows/release.yml`) on a GitHub-hosted `windows-latest` runner,
triggered by a `v*` tag push or a manual dispatch by the maintainer. That job
runs in the repository's `release` environment, which is where the signing
secrets live. One other workflow enters that environment and can read the same
two secrets: `release-readiness.yml`, which passes them to
`scripts/release-preflight.ps1` so it can check the certificate before a
release is attempted. It packages and signs nothing. No other workflow in the
repository can read them. There is no local signing path for published
artifacts: a build signed on a workstation is not a Noctty release.

## Where the key lives

Today the release identity is a **self-signed** certificate,
`CN=winghostty Local Dev Signing` (the subject predates the project's rename
and is kept because the trust anchor is the key, not the name), valid until
2029-04-30. Its private key exists as a password-protected PFX held by the
maintainer offline and as two GitHub Actions secrets in the `release`
environment, `WINDOWS_CODESIGN_PFX_BASE64` and
`WINDOWS_CODESIGN_PFX_PASSWORD`. It is not in the repository, not in any
container image, and not on any always-on machine.

Windows can warn about the publisher of a self-signed installer.
Noctty pins the signing key's SPKI SHA-256 in `pinned_publisher_spki_sha256`
in `src/update/github_releases.zig`. Only this legacy identity can qualify
for the updater's untrusted-root exception.

| Field               | Value                                                              |
| ------------------- | ------------------------------------------------------------------ |
| Certificate subject | `CN=winghostty Local Dev Signing`                                  |
| SPKI SHA-256        | `671ec822c41f39b1d79c31d27169b37486333c008c7a038261b4fae53818ce2a` |

**Transition to Azure Artifact Signing.** The updater can also verify a
Windows-trusted signature from the project's Azure profile. The code-signing
certificate must have the allowed subscriber EKU and its chain must include
a pinned Microsoft policy CA. This allows the leaf key to rotate daily.
The release verifier requires a timestamp and a consistent identity across
the whole release. The release job signs with the PFX until the maintainer
switches the `release` environment after the overlap release.

With Azure enabled, the private key stays in Microsoft's hardware. The release
job authenticates through a GitHub OIDC identity scoped to this repository's
`release` environment. A public signature can establish the publisher's
identity. Windows SmartScreen evaluates reputation separately.

See [ADR 0006](adr/0006-code-signing-certificate-decision.md),
[the Artifact Signing runbook](artifact-signing-runbook.md) and
[the rotation runbook](signing-rotation-runbook.md).

## What is signed

For each release and each architecture (`x64`, `arm64`):

- the installer, `noctty-<version>-windows-<arch>-setup.exe`
- every `.exe`, `.com`, and `.dll` that this project builds, inside the
  portable tree
- the portable payload manifest,
  `noctty-<version>-windows-<arch>-portable.manifest.ps1`

The bundled ConPTY redistributable — `conpty.dll` and `OpenConsole.exe` — is
**not** signed with this key. Those two files keep Microsoft's own Authenticode
signature, and the release verifier checks them against the SHA-256 values
pinned in `dist/windows/conpty-redist.json` rather than against the publisher
pin.
Seeing a Microsoft signer on those two files is expected, not a release-integrity
failure.

The portable ZIP container itself is not Authenticode-signed — a ZIP cannot
carry an Authenticode signature — and is covered instead by its published
SHA-256 and by GitHub build-provenance attestation. Nothing else published
under the Noctty name is signed with this key: not source archives, not the
website, not package-manager manifests.

Signatures use SHA-256 (`signtool /fd SHA256`). RFC 3161 timestamping
(`/tr <url> /td SHA256`) is requested whenever a timestamp URL is in effect and
is mandatory for any non-self-signed certificate; release preflight fails
closed if one is missing. The current self-signed releases are deliberately not
timestamped, because the pin, not certificate validity, is what makes them
acceptable.

## How to verify a signature

[docs/verify-release.md](verify-release.md) has the full procedure: checksum,
GitHub build provenance, and the repository verifier that checks every asset's
signature against the compiled pin. The short version is
`scripts/verify-published-release.ps1 -Version <version>`, run from a tag
checkout of this repository. When the release carries `release-manifest.json`,
the public command verifies payload hashes and GitHub digests and reports
**Manifest is unanchored** unless `-ManifestSha256 <sha256>` supplies the
independent digest from the original Release run summary. Promotion requires
that anchor; a public unanchored consistency check does not authenticate the
manifest against its build summary.

Verifying by eye is not enough while the certificate is self-signed: Windows
will report the signature as untrusted, and `Get-AuthenticodeSignature` may
report `UnknownError`. Compare the signer's SPKI SHA-256 against the value
above, or let the verifier do it.

## Reporting a problem

Report a suspected key compromise, a signed artifact you cannot account for, or
any other signing problem through the process in
[SECURITY.md](../SECURITY.md). Do not open a public issue for a suspected
compromise.

## Revocation

There is nothing to revoke today: a self-signed certificate has no issuer to
revoke it, and no CRL or OCSP responder that Windows would consult. The
project's revocation mechanism is the pin. If the current key were
compromised, the response would be to withdraw the affected releases from the
release page, publish a security advisory naming the affected versions, and
ship a release that simultaneously adds the replacement key's pin and removes
the compromised one. That deliberately strands anyone still on a compromised
build: they must reinstall by hand, which is the intended outcome, because
in-place update from a compromised build cannot be trusted.

Once the certificate is CA-issued, revocation through the CA is added to that
list and becomes the step that protects users who never update, but it does
not replace any of it: a revoked certificate does not remove installers from
the release page, and revocation does not invalidate a signature that carries a
valid RFC 3161 timestamp from before the revocation date unless the CA
back-dates it. Pin removal remains the mechanism that stops the in-app updater.

## Changes to this policy

This page is version-controlled in the Noctty repository. Every change to it
goes through a pull request against `main` and is visible in that file's git
history.
