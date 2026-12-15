# Rotate the release signing identity

Azure Artifact Signing renews leaf certificates daily. Routine renewal
requires no change to the updater or the GitHub `release` environment.
Use this procedure when replacing the certificate profile or preparing
for a Microsoft policy CA (PCA) change. If the current signer may be
compromised, follow the [revocation policy](code-signing-policy.md#revocation)
instead of using it for an overlap release.

[v1.4.102](https://github.com/amanthanvi/noctty/releases/tag/v1.4.102)
was the self-signed overlap release for the first switch to Azure. Keep
its files, tag and legacy verification path intact.

## 1. Identify the new signer

Keep the existing profile active. A new profile gets a new subscriber
extended key usage (EKU), even when its name matches the old one. For
a planned PCA change, check with Microsoft when the new chain will
appear and whether the old chain remains available to sign an overlap
release. If the current identity is unavailable, stop and assess the
need for a verified manual installation.

Use the [Artifact Signing runbook](artifact-signing-runbook.md#maintaining-the-signing-identity)
to obtain a timestamped signature on an inert test file with the intended
profile. Verify the file's Windows signature without executing the file.
Establish the following two pins independently of the proposed code change.

- The leaf must carry the code-signing EKU and the subscriber EKU for
  this profile. The generic Microsoft EKU `1.3.6.1.4.1.311.97.1.0` is
  shared across profiles.
- Identify the policy CA among the intermediates of the primary signer's
  verified WinVerifyTrust chain. An issuing CA can sit between the PCA and
  the leaf. Use `Get-VerifiedSignerChain` from `scripts/signing-trust.ps1`
  to inspect the chain and `Get-CertificateTbsSha256` on the PCA's DER
  bytes to hash its entire TBSCertificate, including its tag and length.
  Exclude the leaf, root and timestamp chain. Cross-check the PCA against
  Microsoft's published certificate information.

## 2. Add the incoming pins alongside the existing ones

In `src/update/github_releases.zig`, add each new value as a quoted
literal on its own line in `pinned_publisher_artifact_signing_ekus` or
`pinned_publisher_artifact_signing_pca_tbs_sha256`. Keep existing entries
in both lists and preserve `pinned_publisher_spki_sha256` for legacy
verification. The two Azure allowlists are independent. Review every
combination they admit during the overlap.

In PowerShell 7.5 or newer, run this check from the proposed checkout.
Set `$probe` to the path of the signed test file from step 1.

```powershell
. ./scripts/signing-trust.ps1
$pins = Get-UpdaterArtifactSigningPins -SourcePath ./src/update/github_releases.zig -Required
$result = Assert-ReleaseSignature -Path $probe -Label 'Profile probe' `
    -AllowedPins @() -ArtifactSigningPins $pins -TrustSelfSigned $false
$result.ArtifactSigningIdentity
```

Compare the returned `SubscriberEku` and `PcaTbsSha256` with the incoming
values. Repeat with a file from the current profile and confirm its
identity is still accepted. Check that a tampered copy fails. Review and
test the change through the normal pull request gates before releasing.

## 3. Distribute the new pins

With the production signing settings unchanged, publish the reviewed build
under the existing identity using the [release runbook](../PACKAGING.md#release-runbook).
Follow [Verify a release](verify-release.md) and confirm the reported PCA
and subscriber EKU are the **existing** ones. A passing verifier alone can
accept either identity during overlap.

Allow time for both installer and portable users to update. Automatic
checks are throttled to once per 24 hours and can be disabled. Anyone
who misses the overlap may need a verified manual install. Preflight
cannot tell which version users have installed.

## 4. Switch and verify

Update only the [release settings](artifact-signing-runbook.md#release-environment)
that changed. Keep the Microsoft timestamp service configured. Run
**Release Readiness** and check the selected profile. Before using the
[OIDC probe](artifact-signing-runbook.md#test-github-oidc-without-publishing),
confirm its fixed targets match the intended profile. A successful probe
against the old profile gives no evidence for the new one.

Verify the next authorized release against the **incoming** PCA and
subscriber EKU. All Noctty signatures across both architectures must
match one identity. If a problem occurs, stop publication and follow
[recovery](artifact-signing-runbook.md#recovery).

## 5. Retire a superseded Azure identity

After allowing time for updates and deciding that rollback is no longer
needed, retire the old profile and remove obsolete Azure pins in a
reviewed change. Retain every pin the active signer uses. Check that
the active signature still passes and the retired identity fails.

The legacy public key pin and the PFX recovery secrets have a separate
lifecycle. Keep both secrets until the maintainer explicitly approves
retirement. The current verifier
expects a nonempty legacy pin list. Any future retirement of that trust
rule must preserve [historical verification](verify-release.md).
