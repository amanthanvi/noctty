# Pin updater publisher public keys

This decision introduced the public key pin for the legacy self-signed
publisher. [ADR 0006](0006-code-signing-certificate-decision.md) extends
the updater to Azure Artifact Signing. The self-signed v1.4.102 overlap
release shipped both trust rules. New releases use Azure.

## Legacy trust rule

For the self-signed releases from v1.3.117 through v1.4.102, the updater
pins the SHA-256 of the signer's DER SubjectPublicKeyInfo (SPKI) in
`pinned_publisher_spki_sha256` in `src/update/github_releases.zig`.
The subject `CN=winghostty Local Dev Signing` predates the Noctty rename.
The public key pin is
`671ec822c41f39b1d79c31d27169b37486333c008c7a038261b4fae53818ce2a`.

The updater takes the primary signer from the WinVerifyTrust result.
Only the pinned legacy public key can qualify for the exact
`CERT_E_UNTRUSTEDROOT` exception. Other WinTrust failures, including a
digest mismatch, fail verification. Checksums beside an installer cover
integrity and provide no independent publisher identity.

The legacy release job checked the PFX's public key and remaining
certificate lifetime before packaging. It omitted public timestamping
after a timestamp service stalled packaging on 2026-04-30. To verify
these published files, follow the [legacy instructions](../verify-release.md).
The current [release verification policy](../code-signing-policy.md#what-is-signed)
limits the legacy path to versions through v1.4.102. The installed updater
keeps both trust rules.

## Rotation and timestamping

A new stable key needs an overlap release under the current key so
installed copies can learn the new pin. Azure's short-lived leaf
certificates require a different approach. The updater requires Windows
trust and pins the subscriber EKU and policy CA. Azure release signing
requires RFC 3161 SHA-256 timestamping (`signtool /tr <url> /td SHA256`).
The [rotation runbook](../signing-rotation-runbook.md) explains how to
change profiles or policy CAs while preserving the existing trust path.

## Staging and launch

The staged installer and its containing stage directory must remain open
without delete sharing from hash and Authenticode verification until the
elevated launch handoff returns. The verifier rejects reparse points and
compares the installer's final handle path to the staged state path before
launch. This binds verification and execution to the same file object and keeps
the parent stage path from being renamed out from under `ShellExecuteW`.
