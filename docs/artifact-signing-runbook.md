# Move release signing to Azure Artifact Signing

[ADR 0006](adr/0006-code-signing-certificate-decision.md) chose Azure Artifact
Signing so that Windows shows the maintainer's verified name instead of an
untrusted self-signed publisher. The release workflow already contains the
signing path, but it is dormant: it does nothing until the `release`
environment defines the variables in step 9, and until then every release is
signed exactly as before, with the self-signed PFX.

Steps 1 to 7 establish the signing identity. Step 8 ships support for it
under the existing key. Complete that rollout before changing the `release`
environment in step 9. The new backend uses GitHub OIDC and needs no
long-lived Azure secret.

What it costs: the Basic plan is $9.99 a month for 5,000 signatures. A release
signs about 20 files, so the plan covers far more releases than this project
makes. Billing starts when the signing account is created (step 3) and is not
pro-rated. Identity validation takes from minutes to several business days.

What it does not do: it does not remove the SmartScreen warning on day one.
Reputation builds per signing identity over weeks of clean installs, and EV
certificates no longer skip that
([Microsoft](https://learn.microsoft.com/en-us/windows/apps/package-and-deploy/smartscreen-reputation)).

## 1. Prepare the Azure subscription and billing account

Microsoft's requirements for an individual, as of 2026-10-16
([quickstart](https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart)):

- you live in the United States or Canada;
- the subscription is paid (pay-as-you-go); free, trial and sponsored
  subscriptions are refused
  ([FAQ](https://learn.microsoft.com/en-us/azure/artifact-signing/faq));
- the billing account behind it has Account Type **Individual**, and its legal
  name and sold-to address match the government photo ID you will show in
  step 4. The city, state and country from that address appear in the
  certificate; the street address and email do not.

Check and correct the billing account under **Cost Management + Billing**
before you start: the validation form copies it and cannot be edited.

## 2. Register the resource provider

Azure portal, **Subscriptions**, your subscription, **Resource providers**:
register **Microsoft.CodeSigning**.

## 3. Create the signing account

Search for **Artifact Signing Accounts**, then **Create**:

- a new resource group, for example `noctty-signing`;
- an account name, 3 to 24 letters and digits, globally unique, for example
  `nocttysigning`;
- a region; note its endpoint, for example East US is
  `https://eus.codesigning.azure.net` (the full table is in the quickstart);
- pricing tier **Basic**.

## 4. Validate your identity

On the new account, **Access control (IAM)**, give yourself the **Artifact
Signing Identity Verifier** role. Then **Identity validations**, choose
**Individual**, **New identity**, **Public**, select the billing account, check
the certificate subject preview, and **Create**.

When the status turns to **Action Required**, open the request, follow the
link, and complete the Verified ID flow on your phone: the verifier scans your
photo ID, then you add the credential to Microsoft Authenticator and share it
with Artifact Signing. The status turns to **Completed** a few minutes after
that. If it asks for more documents, you get three upload attempts.

## 5. Create the certificate profile

On the account, **Certificate profiles**, **Create**, **Public Trust**. Give it
a name (5 to 100 letters and digits, for example `noctty`) and select your
completed identity validation.

Keep this profile. Its custom EKU (`1.3.6.1.4.1.311.97.` followed by numbers
unique to the profile) is what installed copies of noctty will trust, and
deleting and recreating the profile gives a new EKU that they will not.

## 6. Let the release job sign

Microsoft Entra ID, **App registrations**, **New registration**: name it
`noctty-release-signing`, single tenant, no redirect URI. From its overview,
note the **Application (client) ID** and the **Directory (tenant) ID**.

In the app, **Certificates & secrets**, **Federated credentials**, **Add
credential**:

- scenario **GitHub Actions deploying Azure resources**;
- organization `amanthanvi`, repository `noctty`;
- entity type **Environment**, environment name `release`;
- name `noctty-release`.

Use the exact subject GitHub issues for this repository and its `release`
environment. A repository with immutable subjects includes the numeric owner
and repository IDs, for example
`repo:amanthanvi@<owner-id>/noctty@<repo-id>:environment:release`.
Older repositories can use `repo:amanthanvi/noctty:environment:release`.
Check the repository's OIDC subject policy before configuring Entra. Require
the issuer `https://token.actions.githubusercontent.com` and the audience
`api://AzureADTokenExchange`. Do not add a wildcard or a client secret.

On the certificate profile from step 5, **Access control (IAM)**, **Add role
assignment**, role **Artifact Signing Certificate Profile Signer**, member the
`noctty-release-signing` app.

## 7. Read the profile's EKU

Installed copies of noctty have to learn the EKU before any release is signed
with it (step 8), so read it once from a signature. On your own machine, give
yourself the **Artifact Signing Certificate Profile Signer** role on the
profile as well. Run the following commands in PowerShell 7.5 or newer.

This needs the Azure CLI (`az`), the Windows SDK's `signtool.exe`
(10.0.22621.755 or newer) and the .NET 8 runtime or newer. It uses the same
pinned client as the release job:

```powershell
az login
$work = New-Item -ItemType Directory -Path (Join-Path $env:TEMP "noctty-eku-$(Get-Random)")
$package = Join-Path $work "client.nupkg"
Invoke-WebRequest "https://api.nuget.org/v3-flatcontainer/microsoft.artifactsigning.client/1.0.146/microsoft.artifactsigning.client.1.0.146.nupkg" -OutFile $package
if ([Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData([IO.File]::ReadAllBytes($package))) -cne "/G0hG/VDIS6psW23b5t1V/ORIgn0PVAOtGj9w+hkPmAuI4pempfwlW50E2GtHscnz9+5Qz3hbC4mcb7ej2Yn1A==") { throw "client hash mismatch" }
[IO.Compression.ZipFile]::ExtractToDirectory($package, (Join-Path $work "client"))
@{
    Endpoint = "https://eus.codesigning.azure.net"
    CodeSigningAccountName = "nocttysigning"
    CertificateProfileName = "noctty"
} | ConvertTo-Json | Set-Content (Join-Path $work "metadata.json")
Set-Content (Join-Path $work "probe.ps1") "'noctty EKU probe'"
$signtool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" | Sort-Object FullName -Descending | Select-Object -First 1
& $signtool.FullName sign /fd SHA256 /tr http://timestamp.acs.microsoft.com /td SHA256 /dlib (Join-Path $work "client\bin\x64\Azure.CodeSigning.Dlib.dll") /dmdf (Join-Path $work "metadata.json") (Join-Path $work "probe.ps1")
(Get-AuthenticodeSignature (Join-Path $work "probe.ps1")).SignerCertificate.EnhancedKeyUsageList
```

Use your own endpoint, account and profile names. The list shows the code
signing EKU (`1.3.6.1.5.5.7.3.3`), `1.3.6.1.4.1.311.97.1.0`, and one longer
`1.3.6.1.4.1.311.97.` value: that longer one is the profile's EKU. Remove the
signer role from yourself afterwards; the release job does not need it. The
EKU is not a secret.

## 8. Ship the trust rule in a release signed by the current key

The updater and release scripts read two allowlists from
`src/update/github_releases.zig`. They check the same signature for both
properties.

- `pinned_publisher_artifact_signing_ekus` identifies the Noctty profile
  through the subscriber EKU on the code-signing leaf. The general Microsoft
  EKU alone does not identify the publisher.
- `pinned_publisher_artifact_signing_pca_tbs_sha256` identifies the policy
  CA by SHA-256 of its complete DER-encoded TBSCertificate, including its
  tag and length. Use the PCA in the verified chain. The immediate issuer
  can be an end-entity issuing CA below it.

A Windows-trusted signature is mandatory for this path. Packaging also
requires a timestamp. The verifier accepts different leaf certificates
within a release only when they all match one PCA and one subscriber EKU.
The legacy PFX path still requires the same pinned key and certificate
throughout the release.

Before the first switch or a profile rotation, validate a timestamped probe
from step 7 with PowerShell 7.5 or newer from the repository root.

```powershell
. ./scripts/signing-trust.ps1
$pins = Get-UpdaterArtifactSigningPins -SourcePath ./src/update/github_releases.zig -Required
Assert-ReleaseSignature -Path (Join-Path $work 'probe.ps1') -Label 'Profile probe' -AllowedPins @() -ArtifactSigningPins $pins -TrustSelfSigned $false
```

If the check fails, verify the intended profile and certificate chain
independently before adding any pins. For a new profile or PCA, keep the
current pins and add the incoming pins through review. **Rerun the entire
block above against the updated source.** Confirm that the returned
`ArtifactSigningIdentity` matches the incoming subscriber EKU and PCA
digest. Stop before publishing if the probe fails or identifies a different
signer.

Sign the overlap release with the identity installed copies already trust.

- For the first transition to Azure, use the existing PFX. Keep it available
  offline for rollback.
- For a later Azure profile rotation, use the current Azure profile and
  retain its pins throughout the overlap. Keep that profile available for
  rollback.

Confirm both installer and portable updates. Allow installed copies time
to update. Noctty checks at most once per day.
Copies that skip the overlap release may need a manual reinstall once the
new identity starts signing releases. A successful preflight checks the
source pins, but cannot tell which release users have installed.

### Test GitHub OIDC without publishing

Use **Actions → Azure signing probe** to check the release job's identity.
The probe uses the East US `nocttysigning` account and `noctty` profile.
Review those targets before testing a rotation.

1. In the `release` environment, temporarily set `SIGNING_PROBE_TENANT_ID`
   and `SIGNING_PROBE_CLIENT_ID` as masked secrets. These are the two IDs
   from step 6. No password, client secret or PFX is needed.
2. Dispatch the workflow once on `main`. Each dispatch requests one real
   signature on a fixed PowerShell comment. The packager checks Windows
   trust, the timestamp and both updater pins, changes one byte and requires
   a digest mismatch. It deletes the temporary files without running the
   script, uploading artifacts or publishing a release.
3. Check that the signing step passed. A skipped job provides no evidence.
   Remove both probe secrets after the run, including on failure. A fresh
   dispatch is required to test again.

## 9. Switch the `release` environment

Wait for the update window in step 8 to close. The commands below are for
the first transition from the PFX. For a later Azure rotation, update only
the Azure variables that changed, then continue with step 10. Keep the
timestamp setting and leave the retired PFX credentials out of the workflow.

```powershell
$repo = "amanthanvi/noctty"
gh variable set ARTIFACT_SIGNING_ENDPOINT --repo $repo --env release --body "https://eus.codesigning.azure.net"
gh variable set ARTIFACT_SIGNING_ACCOUNT_NAME --repo $repo --env release --body "nocttysigning"
gh variable set ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME --repo $repo --env release --body "noctty"
gh variable set ARTIFACT_SIGNING_TENANT_ID --repo $repo --env release --body "<directory (tenant) ID from step 6>"
gh variable set ARTIFACT_SIGNING_CLIENT_ID --repo $repo --env release --body "<application (client) ID from step 6>"
gh variable set WINDOWS_CODESIGN_TIMESTAMP_URL --repo $repo --env release --body "http://timestamp.acs.microsoft.com"
gh variable delete WINDOWS_CODESIGN_TRUST_SELF_SIGNED --repo $repo --env release
gh secret delete WINDOWS_CODESIGN_PFX_BASE64 --repo $repo --env release
gh secret delete WINDOWS_CODESIGN_PFX_PASSWORD --repo $repo --env release
```

Keep the PFX itself, offline, until the old pin is retired (step 7 of the
rotation runbook): it is how you would roll back.

Preflight fails closed on any half state. With only some of the five variables
set it names the missing ones; with a PFX secret or the self-signed switch
still present it names the one to delete; with an endpoint that is not a
regional `*.codesigning.azure.net` address it refuses it; and without step 8
it says the updater does not accept Artifact Signing yet.

## 10. Check before releasing

Run **Release readiness** (Actions, `release-readiness.yml`, **Run workflow**)
for the next version. Its preflight must print:

```
Signing source:          Azure Artifact Signing (GitHub OIDC)
Signing account:         nocttysigning / noctty
Timestamp URL:           http://timestamp.acs.microsoft.com
```

## 11. Release

Tag as usual. Each packaging step downloads Microsoft.ArtifactSigning.Client
1.0.146 from nuget.org and refuses it unless its SHA-512 matches the pinned
value. It signs every file through `signtool /dlib` with a fresh OIDC token per
file, deletes the token after each call, and fails if a signature is not valid
or carries no RFC 3161 timestamp.

Afterwards, `scripts\verify-published-release.ps1 -Version <version>` and the
Windows file properties (**Digital Signatures**) should both show your name as
the signer.

## Rolling back

For an Azure profile rotation, restore the previous profile's settings
while its pins are still trusted. Run release readiness again before
publishing.

For the first transition, rollback works only while the updater still
accepts the self-signed pin. Restore `WINDOWS_CODESIGN_PFX_BASE64`,
`WINDOWS_CODESIGN_PFX_PASSWORD` and `WINDOWS_CODESIGN_TRUST_SELF_SIGNED`,
remove the five `ARTIFACT_SIGNING_*` variables and run release readiness
before publishing.
