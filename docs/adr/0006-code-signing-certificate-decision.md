# Code signing certificate decision

**Accepted and implemented.** Azure Artifact Signing is the official
Windows release signer. The [signing policy](../code-signing-policy.md)
describes the active trust rules and legacy verification. The
[runbook](../artifact-signing-runbook.md) covers operations and recovery.

When this decision was made, Noctty used a self-signed certificate.
[ADR 0005](0005-pin-updater-publisher-public-keys.md) gave the in-app
updater a trust anchor for it. Windows lacked an independently verified
publisher identity. The following comparison records the options and
prices researched on 2026-09-03, with a subsequent recheck below.

## SmartScreen reputation

No option removes the SmartScreen warning on day one. Microsoft states that
Azure Artifact Signing "does **not** provide instant SmartScreen trust" and
that reputation "can take several weeks and hundreds of clean installs from a
wide audience", and that "EV certificates no longer bypass SmartScreen ... this
behavior no longer exists", a change its comparison table dates to 2024
(<https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation>,
<https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/code-signing-options>,
both checked 2026-09-03). Microsoft's own table rates SmartScreen behaviour
identically for Azure Artifact Signing and a purchased OV certificate.
The selection criteria were publisher identity, cost and compatibility
with the release workflow.

## The options

**Azure Artifact Signing** was renamed from Azure Trusted Signing (and before
that Azure Code Signing) during 2026; the docs are at `/azure/artifact-signing/`,
the client package is `Microsoft.ArtifactSigning.Client`, and the action is
`azure/artifact-signing-action`. An individual developer is eligible, but only
with an Azure billing account whose Account Type is "Individual", only in the
US and Canada, and only on a paid subscription — "Artifact Signing doesn't
support free, trial, or sponsored Azure subscriptions"
(<https://learn.microsoft.com/en-us/azure/artifact-signing/faq>, checked
2026-09-03). Identity validation runs through Microsoft Entra Verified ID with
a third-party verifier and takes 1 to 20 business days, cannot be expedited,
allows three document-upload attempts, and must be renewed on a 60-day window
before it expires
(<https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart>,
<https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-renew-identity-validation>,
checked 2026-09-03). The often-quoted "three years of verifiable history" rule
was an organization-path rule from the 2025 preview and does not appear in the
current docs; it never applied to the individual path, and no Microsoft
statement formally rescinding it was found. The Basic SKU is **$9.99 per month**
for 5,000 signatures per month, $0.005 per signature over that, not pro-rated
and billed from account creation
(<https://github.com/MicrosoftDocs/azure-docs/blob/main/articles/artifact-signing/how-to-change-sku.md>,
corroborated by the code-signing-options page; the rendered pricing page shows
`$-` placeholders, checked 2026-09-03). The certificate subject is the
subscriber's validated legal name plus city, state, and country; custom CN or O
values are not possible and EV is never issued. Signing is `signtool` with the
Artifact Signing dlib rather than a key file:

```
signtool sign /v /debug /fd SHA256 /tr "http://timestamp.acs.microsoft.com" /td SHA256 ^
  /dlib "<dlib bin>\x64\Azure.CodeSigning.Dlib.dll" /dmdf "<path>\metadata.json" <file>
```

verbatim from
<https://learn.microsoft.com/en-us/azure/artifact-signing/how-to-signing-integrations>
(checked 2026-09-03), where `metadata.json` names the regional `Endpoint`, the
`CodeSigningAccountName`, and the `CertificateProfileName`. There is an official
`azure/artifact-signing-action` (v2) that runs on Windows runners only and
authenticates through OIDC workload identity federation via `azure/login`, so no
long-lived secret is stored (<https://github.com/azure/artifact-signing-action>,
checked 2026-09-03). Timestamping is not optional: certificates "are renewed
daily and are valid for only 72 hours".

**SignPath Foundation** costs nothing and is the obvious first thought for an
OSS project, and it is the one this decision rejects most firmly. Three of its
published rules are fatal here, all quoted from
<https://signpath.org/terms.html> (checked 2026-09-03). First, "the code signing
certificate is issued to SignPath Foundation ... SignPath Foundation is the
publisher of the OSS project" — Windows would show a publisher that is not the
maintainer, which is most of what this exercise is trying to obtain. Second,
"every release needs manual approval for signing", so a tag-triggered release
can never complete unattended; the maintainer must click Approve in SignPath's
web UI mid-workflow. Third, signing a modified upstream is allowed only if "the
upstream project publishes signed builds" and the project performs "code reviews
for all changes of the upstream code base" — a solo-maintainer fork does not do
upstream code review, and whether upstream Ghostty publishes signed builds in
the sense SignPath means is not confirmed. On top of that, acceptance is openly
discretionary ("we require a certain verifiable reputation", "there is no
independent arbitration mechanism"), and the certificate's issuing CA, its type,
its term, and whether its key survives renewal are all unstated by SignPath;
Microsoft describes it as OV-level. The public "Code signing policy" page it
requires is worth having regardless, so this branch wrote one anyway:
[docs/code-signing-policy.md](../code-signing-policy.md).

**A purchased OV certificate** would have preserved the original SPKI
pinning design. Among the options considered, it was the most expensive to
automate. Since 2023-06-01, CA/Browser Forum Code Signing Baseline Requirements
ballots CSC-13 and CSC-17 require private keys to live in FIPS 140-2 Level 2 or
Common Criteria EAL4+ hardware
(<https://cabforum.org/2022/04/06/ballot-csc-13-update-to-subscriber-key-protection-requirements/>,
<https://cabforum.org/2022/09/27/ballot-csc-17-subscriber-private-key-extension/>,
<https://cabforum.org/working-groups/code-signing/requirements/>, with DigiCert
and SSL.com confirming in their own documentation, checked 2026-09-03). A new
OV certificate therefore cannot be exported as a PFX at all, which retires
`WINDOWS_CODESIGN_PFX_BASE64` as a mechanism no matter which vendor is chosen. The cheapest CI-viable path found is SSL.com OV at $129/year
plus eSigner Tier 1 at $180/year ($309 year one, 240 signatures) with a
first-party GitHub Action; DigiCert OV with KeyLocker is $996/year; Sectigo's
own list price is $715/year. Certum's Open Source certificate is cheapest at
EUR 49-69 but has no official unattended-signing path and names the publisher
"Open Source Developer". Among the OV services compared, only Azure Key
Vault could avoid storing a long-lived credential in GitHub Actions secrets.
eSigner also needed a TOTP seed.

| Option                        | Year-1 cost | Unattended release | Publisher shown         | Leaf SPKI pin survives |
| ----------------------------- | ----------- | ------------------ | ----------------------- | ---------------------- |
| Azure Artifact Signing, Basic | ~$120       | yes, via OIDC      | maintainer's legal name | no — rotates daily     |
| SignPath Foundation           | $0          | no, manual approve | "SignPath Foundation"   | unconfirmed            |
| SSL.com OV + eSigner Tier 1   | $309        | yes, secret + TOTP | maintainer's legal name | unconfirmed            |
| DigiCert OV + KeyLocker       | $996        | yes, API           | maintainer's legal name | unconfirmed            |

## Decision

We chose **Azure Artifact Signing on the Basic SKU**. It offered the
maintainer's validated publisher identity, unattended signing with GitHub
OIDC, and the lowest recurring cost among the qualifying options. The
release job can sign without storing a long-lived Azure credential.

Microsoft renews the leaf certificate daily and
[warns against pinning its attributes](https://learn.microsoft.com/en-us/azure/artifact-signing/concept-certificate-management).
We therefore require Windows trust and two durable properties of the
same signature. The leaf must carry the certificate profile's subscriber
EKU and the verified signer chain must include the pinned Microsoft policy
CA. Its pin is the SHA-256 of the complete DER TBSCertificate. Both
allowlists support [rotation](../signing-rotation-runbook.md). The legacy
SPKI pin remains available for historical signatures.

## Re-checked on 2026-10-16

The decision stands. Every fact below was read on 2026-10-16 from the page
cited next to it.

- Individuals are still eligible, still only in the US and Canada, and still
  only through a billing account whose Account Type is Individual: "Individual
  developers must be located in the United States or Canada" and "The billing
  account must have an Account Type of Individual. The legal name and sold-to
  address on the billing account must match the information on the
  government-issued ID"
  (<https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart>,
  updated 2026-10-08). Free, trial and sponsored subscriptions are still
  excluded (<https://learn.microsoft.com/en-us/azure/artifact-signing/faq>).
  Individual validation is now a Microsoft Entra Verified ID flow through a
  third-party verifier (the quickstart's example is AU10TIX) that ends in
  Microsoft Authenticator; the 1 to 20 business days figure is stated for
  organizations, and no separate figure is given for individuals.
- Basic is $9.99 a month for 5,000 signatures and Premium $99.99 for 100,000,
  $0.005 per extra signature (Azure retail prices API,
  <https://prices.azure.com/api/retail/prices>, where the meters are still named
  "Trusted Signing"; the product page,
  <https://azure.microsoft.com/en-us/products/artifact-signing>, gives the
  same Basic price).
- Leaf certificates are still "renewed daily and are valid for only 72 hours",
  and pinning "an individual certificate's public key, thumbprint, or other
  certificate attributes isn't durable"
  (<https://learn.microsoft.com/en-us/azure/artifact-signing/concept-certificate-management>).
  Microsoft's 2026-10-01 update clarified that the EKU belongs to the
  certificate profile. It stays the same for the life of the profile.
  Deleting and recreating the profile assigns a new one.
  The same page notes that Artifact Signing's CAs are scheduled for removal
  from the Common CA Database but stay on the Windows platform trust list, so
  Windows keeps trusting them; nothing in this project validates them any
  other way.
- SignPath Foundation's terms are unchanged on the three points that rule it
  out (<https://signpath.org/terms.html>).
- A purchased OV certificate now lasts at most 460 days: CA/Browser Forum
  ballot CSC-31 set "For Code Signing Certificates issued on or after March
  1st, 2026, the validity period MUST NOT exceed 460 days"
  (<https://cabforum.org/working-groups/code-signing/requirements/>, CSBR
  3.11.0). The fallback therefore rotates its leaf pin at least every 15
  months.
- EV still buys nothing for SmartScreen: "EV certificates no longer bypass
  SmartScreen"
  (<https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation>,
  updated 2026-08-17).

## Implementation, 2026-12-14

The self-signed v1.4.102 overlap release shipped the new updater trust
rule. Its published signatures remain unchanged. The
[GitHub OIDC probe](https://github.com/amanthanvi/noctty/actions/runs/49456233339)
at `54f625bd8` signed a fixed PowerShell comment through Azure, verified
Windows trust, timestamp and publisher pins, and detected a one-byte
change. It published no release.

The Release workflow uses GitHub OIDC directly. Before each SignTool
call, `scripts/package-windows.ps1` requests a fresh token for the
Artifact Signing client's workload identity credential. This also covers
the signed portable PowerShell manifest. Release Readiness checks the
five `ARTIFACT_SIGNING_*` variables, timestamp configuration and updater
pins. The actual signatures must pass Windows verification with a
timestamp and the same pinned PCA and subscriber EKU across the release.

The legacy PFX and password remain isolated for recovery. The workflows
leave them unused. Both release verifiers require Azure for versions
after v1.4.102. Restoring the legacy signer would require a reviewed
workflow and verification policy change.
