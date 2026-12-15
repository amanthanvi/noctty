# Azure Artifact Signing for Windows releases

Azure Artifact Signing is the official release signer. The **Release** build
authenticates with GitHub OIDC in the `release` environment. Microsoft's
service holds the private key. The [signing policy](code-signing-policy.md)
covers who can authorize a release and what gets signed.

The self-signed [v1.4.102](https://github.com/amanthanvi/noctty/releases/tag/v1.4.102)
overlap release taught the updater to recognize the Azure profile. Its
published files retain their original signatures. Older installations that
missed v1.4.102 may need a [verified manual install](verify-release.md).

## Release environment

Set these four GitHub Actions variables on `release`.

| Variable                                    | Value                                                                    |
| ------------------------------------------- | ------------------------------------------------------------------------ |
| `ARTIFACT_SIGNING_ENDPOINT`                 | The account's regional `https://<region>.codesigning.azure.net` endpoint |
| `ARTIFACT_SIGNING_ACCOUNT_NAME`             | Artifact Signing account                                                 |
| `ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME` | Public Trust certificate profile                                         |
| `WINDOWS_CODESIGN_TIMESTAMP_URL`            | `http://timestamp.acs.microsoft.com`                                     |

Store the Entra directory ID in `ARTIFACT_SIGNING_TENANT_ID` and application
ID in `ARTIFACT_SIGNING_CLIENT_ID` as **environment secrets** on `release`.
This masks both identifiers in public logs. Neither grants access. The
release job authenticates through OIDC and needs no Azure client secret.

Keep the legacy PFX and password isolated as recovery secrets. Release
and Release Readiness leave them unused. Supplying a PFX or the self-signed
trust switch alongside Azure settings makes the signing scripts reject the
configuration. Daily leaf renewal makes a PFX lifetime check inapplicable.

## Before a release

1. Run **Release Readiness** on `main`. Set `version` to the exact version
   in the committed release copy, omitting `v`. For example, use `1.4.102`
   while the copy points to v1.4.102. A configuration check requires no
   version bump, tag or release.
2. Confirm preflight reports `Azure Artifact Signing (GitHub OIDC)`, the
   intended account, profile and regional endpoint, and the Microsoft
   timestamp URL. It checks the configuration and the updater's two Azure
   allowlists. It signs nothing. To exercise live federation, use the
   separate probe below.
3. For an authorized new release, follow the
   [release runbook](../PACKAGING.md#release-runbook). During packaging,
   `scripts/package-windows.ps1` checks the pinned SHA-512 of
   `Microsoft.ArtifactSigning.Client`, requests a fresh OIDC token for each
   `signtool /dlib` call, and removes the token file afterwards. The client
   uses workload identity exclusively. Each signature needs an RFC 3161
   SHA-256 timestamp, Windows trust and both publisher pins.
4. After publication, follow [Verify a release](verify-release.md) from the
   release tag. Supply `-ManifestSha256` with the digest from the original
   Release run summary. Check that the verifier reports the expected PCA
   digest and subscriber EKU across x64 and ARM64. Different leaf
   certificates can represent the same profile. SmartScreen reputation is
   independent of Authenticode trust.

## Test GitHub OIDC without publishing

[Run 49456233339](https://github.com/amanthanvi/noctty/actions/runs/49456233339)
at `54f625bd8` signed a fixed PowerShell comment, verified Windows trust,
the timestamp and both publisher pins, then required `HashMismatch` after
changing a byte. The probe never executes the script, uploads it or builds
a release. Verify published assets separately.

For a fresh test, use **Actions → Azure signing probe**.

1. Review the fixed endpoint, account and profile in
   [signing-probe.yml](../.github/workflows/signing-probe.yml). This workflow
   has its own targets. Changing the production variables alone leaves the
   probe pointed at its existing profile.
2. Temporarily supply the corresponding Entra identifiers as masked
   `SIGNING_PROBE_TENANT_ID` and `SIGNING_PROBE_CLIENT_ID` secrets on
   `release`. GitHub OIDC provides authentication.
3. Dispatch once on `main`. Each dispatch requests one real signature.
   Confirm the signing step ran and passed. A skipped job provides no
   evidence. Only a fresh dispatch can run the job again.
4. Remove **only the two temporary probe secrets** after the test, including
   on failure. Leave production settings and recovery secrets intact.

## Maintaining the signing identity

Routine releases reuse the existing account, certificate profile and
federation. Follow these steps when provisioning or replacing them. For
a change to a live profile, plan the
[overlap release](signing-rotation-runbook.md) before changing any target.

### 1. Check eligibility and billing

Follow the [Azure quickstart](https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart)
and [FAQ](https://learn.microsoft.com/en-us/azure/artifact-signing/faq).
For individual validation, confirm eligibility, the paid subscription and
the billing account's legal name and address before starting. Check the
public certificate subject preview.

### 2. Register the resource provider

Register `Microsoft.CodeSigning` under the subscription's **Resource
providers**.

### 3. Create the signing account

Create an Artifact Signing account on the Basic tier. Record the account's
region and matching signing endpoint. See
[ADR 0006](adr/0006-code-signing-certificate-decision.md) for the selection.

### 4. Validate and renew the identity

Use the **Artifact Signing Identity Verifier** role and complete a public
individual identity validation. Track its expiry and
[renew it](https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-renew-identity-validation)
within Microsoft's renewal window.

### 5. Keep the Public Trust certificate profile

Associate the profile with the validated identity. Preserve the profile
through renewals. Deleting and recreating it changes the custom subscriber
EKU, even under the same name.

### 6. Bind the release job to the profile

Use a single-tenant Entra application with a federated credential. Restrict
the issuer to `https://token.actions.githubusercontent.com` and the
audience to `api://AzureADTokenExchange`. This repository uses immutable
subjects. Match GitHub's exact subject, including the numeric owner and
repository IDs, in the form
`repo:amanthanvi@<owner-id>/noctty@<repo-id>:environment:release`.
Do not use a wildcard or add a client secret.

Grant the app **Artifact Signing Certificate Profile Signer** on the
intended profile. The signing job needs `id-token: write`. Protect access
to the `release` environment and review workflow changes that can request
this identity.

### 7. Establish the profile's pins

Obtain an inert, timestamped test signature from the intended profile using
Microsoft's [signing integration](https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations).
Keep the signed file for verification without executing it. Confirm the
subscriber EKU and the Microsoft policy CA independently before updating
the allowlists. The [rotation runbook](signing-rotation-runbook.md)
describes the checks for an incoming profile or CA.

### 8. Ship any new trust rule under the existing identity

Ship the incoming pins alongside the current pins in an overlap release
signed by the current identity. Allow time for installer and portable
updates before switching profiles. This step was completed for the
self-signed to Azure transition in v1.4.102. For subsequent rotations,
follow the [rotation runbook](signing-rotation-runbook.md).

## Recovery

Stop a release on any signing, timestamp or identity failure. Check
federation, role scope, endpoint, identity validity and timestamp service.
During an Azure profile rotation, restore the previous Azure settings only
while that profile remains trustworthy and its pins are still accepted.
Repeat readiness and verify the actual signing identity before publishing.

Keep both legacy recovery secrets intact until the maintainer explicitly
approves retirement. There is no automatic fallback. A return to the
legacy signer would require a reviewed change to the version policy in
`Get-ReleaseSigningPolicy` and the workflows. Both release verifiers
require Azure for versions after v1.4.102, even with legacy trust enabled.
Restore PFX wiring and compatible preflight, timestamp and self-signed
trust settings together. Keep the two signing modes separate. Recheck
the certificate, updater pin and readiness before attempting a new release.

Keep existing releases and tags intact. Use the original publishing run
and manifest digest for [publication recovery](../PACKAGING.md#release-runbook).
For suspected compromise, follow the [signing policy](code-signing-policy.md).
