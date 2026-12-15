$releaseArtifactVerifier = Join-Path $repoRoot 'scripts\release-verify-artifacts.ps1'
$releaseArtifactVerifierText = Get-Content -LiteralPath $releaseArtifactVerifier -Raw
$releaseArtifactVerifierSha256 =
    '11256b7c5b58e8c4b8b7e2f771561ff71b0d0797b5b7502abc8af39520b6c376'
$canonicalReleaseArtifactVerifier = ConvertTo-CanonicalText `
    -Text $releaseArtifactVerifierText
if ((Get-CanonicalTextSha256 -Text $canonicalReleaseArtifactVerifier) -cne
    $releaseArtifactVerifierSha256) {
    throw "Protected release script changed: $releaseArtifactVerifier"
}
$releaseArtifactVerifierCriticalStatement =
    '    $checksumEntries = Get-ChecksumEntries -Path $checksums'
if (@([regex]::Matches(
    $canonicalReleaseArtifactVerifier,
    [regex]::Escape($releaseArtifactVerifierCriticalStatement)
)).Count -ne 1) {
    throw "Protected release-script mutation target is not unique: $releaseArtifactVerifier"
}
$releaseArtifactVerifierIndent = [regex]::Match(
    $releaseArtifactVerifierCriticalStatement,
    '^\s*'
).Value
$releaseArtifactVerifierStatement =
    $releaseArtifactVerifierCriticalStatement.Substring(
        $releaseArtifactVerifierIndent.Length
    )
$releaseArtifactVerifierSideEffect =
    "${releaseArtifactVerifierIndent}Set-Content -LiteralPath " +
    "([IO.Path]::Combine([IO.Path]::GetTempPath(), " +
    "'noctty-release-pin-mutant')) -Value 'mutated'"
$releaseArtifactVerifierMutants = [ordered] @{
    'injected early return' = $canonicalReleaseArtifactVerifier.Replace(
        $releaseArtifactVerifierCriticalStatement,
        (@(
            "${releaseArtifactVerifierIndent}return",
            $releaseArtifactVerifierCriticalStatement
        ) -join "`n")
    )
    'dead-code wrapping' = $canonicalReleaseArtifactVerifier.Replace(
        $releaseArtifactVerifierCriticalStatement,
        (@(
            "${releaseArtifactVerifierIndent}if (`$false) {",
            "${releaseArtifactVerifierIndent}    $releaseArtifactVerifierStatement",
            "${releaseArtifactVerifierIndent}}"
        ) -join "`n")
    )
    'added side effect' = $canonicalReleaseArtifactVerifier.Replace(
        $releaseArtifactVerifierCriticalStatement,
        (@(
            $releaseArtifactVerifierSideEffect,
            $releaseArtifactVerifierCriticalStatement
        ) -join "`n")
    )
}
foreach ($mutation in $releaseArtifactVerifierMutants.GetEnumerator()) {
    $mutationTokens = $null
    $mutationErrors = $null
    [void] [Management.Automation.Language.Parser]::ParseInput(
        $mutation.Value,
        [ref] $mutationTokens,
        [ref] $mutationErrors
    )
    if ($mutationErrors.Count -ne 0) {
        throw "Protected release-script mutation does not parse: $releaseArtifactVerifier :: $($mutation.Key)"
    }
    if ((Get-CanonicalTextSha256 -Text $mutation.Value) -ceq
        $releaseArtifactVerifierSha256) {
        throw "Protected release script accepted full-file mutation: $releaseArtifactVerifier :: $($mutation.Key)"
    }
}

function Get-ContractPowerShellAst {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Context
    )

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput(
        $Content,
        [ref]$tokens,
        [ref]$errors
    )
    if ($errors.Count -ne 0) {
        throw "Signing contract source does not parse: $Context ($($errors[0].Message))"
    }
    return $ast
}

function Get-TopLevelContractFunctions {
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.Language.ScriptBlockAst] $Ast,
        [Parameter(Mandatory)] [string] $Name
    )

    return @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            ($node.Name -replace '^(?i)(?:global|script|local|private):', '') -ceq $Name -and
            [object]::ReferenceEquals($node.Parent, $Ast.EndBlock)
    }, $true))
}

$signingTrustAst = Get-ContractPowerShellAst `
    -Content $signingTrustText `
    -Context $signingTrust
$trustStatusDefinitions = @(
    Get-TopLevelContractFunctions -Ast $signingTrustAst -Name 'Test-SelfSignedTrustStatus'
)
$releaseSignatureDefinitions = @(
    Get-TopLevelContractFunctions -Ast $signingTrustAst -Name 'Assert-ReleaseSignature'
)
$checksumDefinitions = @(
    Get-TopLevelContractFunctions -Ast $signingTrustAst -Name 'Get-ChecksumEntries'
)
if ($trustStatusDefinitions.Count -ne 1 -or
    $releaseSignatureDefinitions.Count -ne 1 -or
    $checksumDefinitions.Count -ne 1) {
    throw 'scripts/signing-trust.ps1 must own one top-level trust classifier, release-signature assertion, and checksum parser.'
}

$trustStatusBodyText = $trustStatusDefinitions[0].Body.Extent.Text
if ($trustStatusBodyText -match '\bStatusMessage\b' -or
    $trustStatusBodyText -notmatch
        'SignatureStatus\]::UnknownError' -or
    $trustStatusBodyText -notmatch
        'VerifyEmbeddedSignatureAndFileHash' -or
    $trustStatusDefinitions[0].Extent.Text -notmatch
        '(?s)\[string\]\s+\$Path\b') {
    throw 'Self-signed trust must classify UnknownError by cryptographic file verification through a typed Path, never localized StatusMessage text.'
}

$releaseSignatureBody = $releaseSignatureDefinitions[0].Body
$releaseSignatureAuthenticodeCalls = @($releaseSignatureBody.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -ceq 'Get-AuthenticodeSignature'
}, $true))
$releaseSignatureTrustCalls = @($releaseSignatureBody.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -ceq 'Test-SelfSignedTrustStatus'
}, $true))
if ($releaseSignatureAuthenticodeCalls.Count -ne 1 -or
    $releaseSignatureTrustCalls.Count -ne 1) {
    throw 'The shared release-signature assertion must own one Authenticode read and one trust-policy decision.'
}
$releaseSignatureText = $releaseSignatureDefinitions[0].Extent.Text
if ($releaseSignatureText -notmatch '\bGet-CertificateSpkiSha256\b' -or
    $releaseSignatureText -notmatch '\[Array\]::IndexOf\(\$AllowedPins, \$pin\) -ge 0' -or
    $releaseSignatureText -notmatch '(?s)SignatureStatus\]::Valid.*?\$null -eq \$signature\.TimeStamperCertificate\) \{\s*throw .*?Get-ArtifactSigningIdentity -Certificate \$certificate -Pins \$ArtifactSigningPins -Path \$Path' -or
    $releaseSignatureText -notmatch '\bArtifactSigningIdentity\s*=' -or
    $releaseSignatureText -notmatch '\bThumbprint\s*=' -or
    $releaseSignatureText -notmatch '\bSpkiSha256\s*=') {
    throw 'Release signature acceptance must bind the SPKI or verify timestamped Artifact Signing and return the signer evidence.'
}

# Trust path binding, cryptographic verification, updater pins, and signer
# evidence are observed by the real signed/tampered-PE policy test below. Local
# parameter names and implementation ordering add no contract coverage.
$checksumProbeRoot = Join-Path ([IO.Path]::GetTempPath()) (
    'noctty-checksum-contract-' + [Guid]::NewGuid().ToString('N')
)
$checksumValidPath = Join-Path $checksumProbeRoot 'valid.txt'
$checksumDuplicatePath = Join-Path $checksumProbeRoot 'duplicate.txt'
$checksumMalformedPath = Join-Path $checksumProbeRoot 'malformed.txt'
$checksumCalls = 0
try {
    [IO.Directory]::CreateDirectory($checksumProbeRoot) | Out-Null
    . ([scriptblock]::Create($checksumDefinitions[0].Extent.Text))
    $hashA = 'A' * 64
    $hashB = 'b' * 64
    [IO.File]::WriteAllLines($checksumValidPath, @(
        "$hashA *setup.exe",
        "$hashB *portable.zip"
    ))
    $checksumCalls++
    $entries = Get-ChecksumEntries -Path $checksumValidPath
    if ($entries.Count -ne 2 -or
        $entries['setup.exe'] -cne $hashA.ToLowerInvariant() -or
        $entries['portable.zip'] -cne $hashB) {
        throw 'Executed checksum parser must return unique lowercase-normalized entries.'
    }

    [IO.File]::WriteAllLines($checksumDuplicatePath, @(
        "$hashA *setup.exe",
        "$hashB *setup.exe"
    ))
    $checksumCalls++
    $duplicateRejected = $false
    try { Get-ChecksumEntries -Path $checksumDuplicatePath | Out-Null }
    catch { $duplicateRejected = $true }

    [IO.File]::WriteAllText($checksumMalformedPath, 'not-a-checksum *setup.exe')
    $checksumCalls++
    $malformedRejected = $false
    try { Get-ChecksumEntries -Path $checksumMalformedPath | Out-Null }
    catch { $malformedRejected = $true }
    if ($checksumCalls -ne 3 -or -not $duplicateRejected -or -not $malformedRejected) {
        throw 'Executed checksum parser must reject duplicate names and malformed digests.'
    }
}
finally {
    Remove-Item -LiteralPath Function:\Get-ChecksumEntries -ErrorAction SilentlyContinue
    if ([IO.Directory]::Exists($checksumProbeRoot)) {
        [IO.Directory]::Delete($checksumProbeRoot, $true)
    }
}

# A commented call, a default signer label or a call in a nested branch
# must not satisfy the release-wide identity check.
function Test-ReleaseSignerOrder {
    param([System.Management.Automation.Language.ScriptBlockAst] $Ast)

    $calls = @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -ceq 'Assert-ConsistentReleaseSigner'
    }, $true))
    if ($calls.Count -ne 1 -or
        $calls[0].Extent.Text -cnotmatch '^Assert-ConsistentReleaseSigner\s+-Evidence\s+\$signatureEvidence$') {
        return $false
    }
    $assignment = $calls[0].Parent.Parent
    if ($assignment -isnot [System.Management.Automation.Language.AssignmentStatementAst] -or
        $assignment.Left.Extent.Text -cne '$signer' -or $assignment.Right.PipelineElements.Count -ne 1) {
        return $false
    }
    # The artifact verifier runs at script scope. The published verifier
    # wraps verification in a top-level try/finally for download cleanup.
    $block = $assignment.Parent
    if ($block -ne $Ast.EndBlock -and
        ($block.Parent -isnot [System.Management.Automation.Language.TryStatementAst] -or
         $block.Parent.Body -ne $block -or $block.Parent.Parent -ne $Ast.EndBlock)) {
        return $false
    }
    $statements = $block.Statements
    $index = $statements.IndexOf($assignment)
    if ($index -lt 1) { return $false }
    $guard = $statements[$index - 1]
    if ($guard -isnot [System.Management.Automation.Language.IfStatementAst] -or
        $guard.Clauses[0].Item1.Extent.Text -cnotmatch '^\$signatureEvidence\.Count\s+-ne\s+\$expectedSignatureCount$' -or
        $guard.Clauses[0].Item2.Statements[0] -isnot [System.Management.Automation.Language.ThrowStatementAst]) {
        return $false
    }

    $outputs = @($Ast.FindAll({
        param($node)
        ($node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Clauses[0].Item1.Extent.Text -ceq '$PassThru') -or
        ($node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -ceq 'Write-Host' -and
            $node.Extent.Text -match 'verification: PASS')
    }, $true))
    return $outputs.Count -gt 0 -and $outputs[0].Extent.StartOffset -gt $assignment.Extent.EndOffset
}

$signingTrustConsumers = @(
    [pscustomobject]@{
        Context = $publishedReleaseVerifier
        Content = $publishedReleaseVerifierText
        ExpectedReleaseSignatureCalls = 3
        ExpectedChecksumCalls = 1
    },
    [pscustomobject]@{
        Context = $releaseArtifactVerifier
        Content = $releaseArtifactVerifierText
        ExpectedReleaseSignatureCalls = 3
        ExpectedChecksumCalls = 1
    }
)
foreach ($consumer in $signingTrustConsumers) {
    $ast = Get-ContractPowerShellAst `
        -Content $consumer.Content `
        -Context $consumer.Context
    if (-not (Test-ReleaseSignerOrder -Ast $ast)) {
        throw "Check the complete signer evidence before reporting success: $($consumer.Context)"
    }
    $commented = $consumer.Content.Replace(
        '$signer = Assert-ConsistentReleaseSigner -Evidence $signatureEvidence',
        '$signer = "unchecked" # Assert-ConsistentReleaseSigner -Evidence $signatureEvidence'
    )
    $mutant = Get-ContractPowerShellAst -Content $commented -Context 'commented signer check'
    if (Test-ReleaseSignerOrder -Ast $mutant) {
        throw "Commented signer check passed the release contract: $($consumer.Context)"
    }
    foreach ($ownedName in @(
        'Test-SelfSignedTrustStatus',
        'Assert-ReleaseSignature',
        'Assert-ConsistentReleaseSigner',
        'Get-UpdaterArtifactSigningPins',
        'Get-ReleaseSigningPolicy',
        'Get-ChecksumEntries'
    )) {
        if (@(Get-TopLevelContractFunctions -Ast $ast -Name $ownedName).Count -ne 0) {
            throw "Shared signing logic was redefined by $($consumer.Context): $ownedName"
        }
    }
    $imports = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot -and
            $node.Extent.Text.Trim() -match
                '^\.\s+\(\s*Join-Path\s+\$PSScriptRoot\s+[''"]signing-trust\.ps1[''"]\s*\)$'
    }, $true))
    $signatureCalls = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -ceq 'Assert-ReleaseSignature'
    }, $true))
    $checksumCalls = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -ceq 'Get-ChecksumEntries'
    }, $true))
    $directTrustCalls = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -ceq 'Test-SelfSignedTrustStatus'
    }, $true))
    if ($imports.Count -ne 1 -or
        $signatureCalls.Count -ne $consumer.ExpectedReleaseSignatureCalls -or
        @($signatureCalls | Where-Object { $_.Extent.Text -notmatch '@signingPolicy\b' }).Count -ne 0 -or
        $consumer.Content -notmatch '(?s)\$signingPolicy = Get-ReleaseSigningPolicy -Version \$Version -SourcePath \$updaterSource.*?\$signatureEvidence = .*?foreach \(\$architecture in .*?\$signatureEvidence\.Count -ne \$expectedSignatureCount' -or
        $checksumCalls.Count -ne $consumer.ExpectedChecksumCalls -or
        $directTrustCalls.Count -ne 0) {
        throw "Release verification must consume the one shared signing/checksum implementation: $($consumer.Context)"
    }
}

Invoke-ContractTable -Contracts @(
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)^\. \(Join-Path \$PSScriptRoot "signing-trust\.ps1"\).*?Certificate = \$signingCert.*?function Assert-ValidSignature.*?Get-AuthenticodeSignature -LiteralPath \$PathToCheck.*?SignerCertificate\.Thumbprint -ne \$SigningConfig\.CertificateThumbprint.*?Test-SelfSignedTrustStatus -Signature \$signature -Path \$PathToCheck'
        Kind = 'Text'
        Description = 'packaging imports shared self-signed classification while retaining the active signing-certificate thumbprint gate'
    }
    @{
        File = $releaseArtifactVerifier
        Content = { $releaseArtifactVerifierText }
        Pattern = '(?ms)Get-WindowsPackageArchitectures.*?-Kind setup.*?-Kind portable.*?-Kind manifest.*?-Kind checksums.*?Get-ChecksumEntries.*?\$expectedChecksumNames = @\(.*?GetFileName\(\$setup\).*?GetFileName\(\$portable\).*?\$checksumEntries\.Count -ne \$expectedChecksumNames\.Count.*?\$checksumEntries\.Contains\(\$_\).*?Get-FileSha256Lower.*?Assert-ReleaseSignature.*?Setup \$architecture.*?Assert-ReleaseSignature.*?Portable manifest \$architecture.*?Expand-Archive.*?Assert-PortableManifestMatchesPayload.*?Get-WindowsSignedRuntimePayloads.*?Assert-ReleaseSignature'
        Kind = 'Text'
        Description = 'local release verification checks both architecture checksum sets and all installer and portable PE signatures'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = 'Get-ChildItem -LiteralPath \$PayloadRoot -Recurse -File -Force'
        Kind = 'Text'
        Description = 'portable manifest generation includes hidden and system payload files'
    }
)

# Authenticode timestamping: every signtool invocation must request an RFC 3161
# timestamp (/tr + /td SHA256); the legacy Authenticode /t countersignature is
# forbidden because it cannot carry a SHA-256 digest policy.
$signToolInvocationPattern = '(?ms)function Invoke-SignFile.*?"/fd", "SHA256".*?"/tr", \$SigningConfig\.TimestampUrl, "/td", "SHA256".*?& \$SigningConfig\.SignToolPath @signArgs'
Invoke-ContractTable -Contracts @(
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = $signToolInvocationPattern
        Kind = 'Text'
        Description = 'packaging signs with SHA-256 file digests and RFC 3161 SHA-256 timestamps (/tr, /td SHA256)'
    }
    @{
        File = $releasePreflight
        Content = { Get-Content -LiteralPath $releasePreflight -Raw }
        Pattern = '(?ms)function Assert-TimestampUrlConfigured.*?if \(\$TrustSelfSigned\) \{.*?return .*?\}.*?Test-EnvPresent -Name "WINDOWS_CODESIGN_TIMESTAMP_URL".*?throw "WINDOWS_CODESIGN_TIMESTAMP_URL must be set.*?\[Uri\]::TryCreate\(.*?\[UriKind\]::Absolute.*?Scheme -notin @\(''http'', ''https''\).*?throw "WINDOWS_CODESIGN_TIMESTAMP_URL must be an absolute http\(s\) URL.*?if \(\$RequireSigning\) \{\s*\$timestampStatus = Assert-TimestampUrlConfigured -TrustSelfSigned \$trustSelfSigned'
        Kind = 'Text'
        Description = 'release preflight requires an absolute http(s) RFC 3161 timestamp URL whenever signing is not self-signed'
    }
)
$signToolInvocationText = [regex]::Match(
    $windowsPackagerText,
    '(?ms)function Invoke-SignFile.*?& \$SigningConfig\.SignToolPath @signArgs'
).Value
if ([string]::IsNullOrEmpty($signToolInvocationText) -or
    $signToolInvocationText -match '"/t",' -or
    $signToolInvocationText -match '(?m)^\s*/t\s') {
    throw 'Packaging must never pass the legacy Authenticode /t timestamp switch to signtool.'
}

# Sets a variable in this process's environment, or removes it for $null.
# PowerShell passes $null to SetEnvironmentVariable as "", which leaves the
# variable defined and empty (GUI-HIDDEN-ROLE-ENV-01 in test-harnesses.md).
# Every variable a probe sets or clears, with its value before the first
# probe touched it, so the check below covers PATH, TEMP, TMP and the Zig
# caches as well as the signing settings.
$signingProbeOriginalValues = @{}
function Set-ProbeEnvironmentVariable {
    param([Parameter(Mandatory)] [string] $Name, $Value)

    if (-not $signingProbeOriginalValues.ContainsKey($Name)) {
        $signingProbeOriginalValues[$Name] = [Environment]::GetEnvironmentVariable($Name)
    }
    if ($null -eq $Value) {
        Remove-Item -LiteralPath "Env:$Name" -ErrorAction Ignore
    }
    else {
        [Environment]::SetEnvironmentVariable($Name, [string]$Value)
    }
}

# Every variable a signing probe below clears or sets. Their values before
# the probes, and the check that the probes put each back as it was, absent
# ones as absent: the later fragments run in this process.
$signingProbeClearedNames = @(
    'WINDOWS_CODESIGN_TRUST_SELF_SIGNED',
    'WINDOWS_CODESIGN_TIMESTAMP_URL',
    'WINDOWS_CODESIGN_PFX_BASE64',
    'WINDOWS_CODESIGN_PFX_PATH',
    'WINDOWS_CODESIGN_PFX_PASSWORD',
    'WINDOWS_CODESIGN_MIN_VALIDITY_DAYS',
    'WINDOWS_CODESIGN_SIGNTOOL_PATH',
    'ARTIFACT_SIGNING_ENDPOINT',
    'ARTIFACT_SIGNING_ACCOUNT_NAME',
    'ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME',
    'ARTIFACT_SIGNING_TENANT_ID',
    'ARTIFACT_SIGNING_CLIENT_ID',
    'GITHUB_ACTIONS',
    'NOCTTY_SIGNING_PROBE_CANARY',
    'NOCTTY_PROBE_ROOT_REMOVAL',
    'FAKE_CHILD_LOG',
    'FAKE_ZIG_EXIT'
)
function Get-SigningProbeEnvironment {
    $snapshot = @{}
    foreach ($name in $signingProbeClearedNames) {
        $snapshot[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    return $snapshot
}
function Assert-SigningProbeEnvironmentRestored {
    param([Parameter(Mandatory)] [hashtable] $Before, [Parameter(Mandatory)] [string] $Context)

    $expected = @{}
    foreach ($entry in $signingProbeOriginalValues.GetEnumerator()) { $expected[$entry.Key] = $entry.Value }
    foreach ($entry in $Before.GetEnumerator()) { $expected[$entry.Key] = $entry.Value }
    $changed = @($expected.Keys | Sort-Object | Where-Object {
        $now = [Environment]::GetEnvironmentVariable($_)
        -not (($null -eq $now -and $null -eq $expected[$_]) -or
            ($null -ne $now -and $null -ne $expected[$_] -and $now -ceq $expected[$_]))
    })
    if ($changed.Count -ne 0) {
        throw "$Context left these variables other than it found them: $($changed -join ', ')"
    }
}

# The preflight timestamp gate is executed, not just pattern-matched: with the
# signing environment cleared it must fail closed on the timestamp URL before it
# reaches the PFX checks, and the self-signed mode must bypass that gate.
function Invoke-PreflightTimestampProbe {
    param(
        [Parameter(Mandatory)] [hashtable] $Environment
    )

    $signingVariables = @(
        'WINDOWS_CODESIGN_TRUST_SELF_SIGNED',
        'WINDOWS_CODESIGN_TIMESTAMP_URL',
        'WINDOWS_CODESIGN_PFX_BASE64',
        'WINDOWS_CODESIGN_PFX_PATH',
        'WINDOWS_CODESIGN_PFX_PASSWORD',
        'WINDOWS_CODESIGN_MIN_VALIDITY_DAYS',
        'ARTIFACT_SIGNING_ENDPOINT',
        'ARTIFACT_SIGNING_ACCOUNT_NAME',
        'ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME',
        'ARTIFACT_SIGNING_TENANT_ID',
        'ARTIFACT_SIGNING_CLIENT_ID'
    )
    $saved = @{}
    foreach ($name in $signingVariables) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        Set-ProbeEnvironmentVariable -Name $name -Value $null
    }
    foreach ($entry in $Environment.GetEnumerator()) {
        Set-ProbeEnvironmentVariable -Name $entry.Key -Value $entry.Value
    }
    try {
        $output = @(& pwsh -NoProfile -File $releasePreflight -Version 1.4.100 -RequireSigning 2>&1)
        return [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Text = ($output | ForEach-Object { [string]$_ }) -join "`n"
        }
    }
    finally {
        foreach ($name in $signingVariables) {
            Set-ProbeEnvironmentVariable -Name $name -Value $saved[$name]
        }
    }
}

$preflightTimestampProbes = [ordered] @{
    'CA-issued mode without a timestamp URL' = [pscustomobject]@{
        Environment = @{}
        ExpectedExitCode = 1
        MustMatch = 'WINDOWS_CODESIGN_TIMESTAMP_URL must be set'
        MustNotMatch = 'Required code-signing certificate was not configured'
    }
    'CA-issued mode with a non-http timestamp URL' = [pscustomobject]@{
        Environment = @{ WINDOWS_CODESIGN_TIMESTAMP_URL = 'ftp://timestamp.invalid' }
        ExpectedExitCode = 1
        MustMatch = 'must be an absolute http\(s\) URL'
        MustNotMatch = 'Required code-signing certificate was not configured'
    }
    'CA-issued mode with an http timestamp URL' = [pscustomobject]@{
        Environment = @{ WINDOWS_CODESIGN_TIMESTAMP_URL = 'http://timestamp.invalid/rfc3161' }
        ExpectedExitCode = 1
        MustMatch = 'Required code-signing certificate was not configured'
        MustNotMatch = 'WINDOWS_CODESIGN_TIMESTAMP_URL must'
    }
    'self-signed mode without a timestamp URL' = [pscustomobject]@{
        Environment = @{ WINDOWS_CODESIGN_TRUST_SELF_SIGNED = 'true' }
        ExpectedExitCode = 1
        MustMatch = 'Required code-signing certificate was not configured'
        MustNotMatch = 'WINDOWS_CODESIGN_TIMESTAMP_URL must'
    }
    # Only a complete, exclusive configuration with the updater's PCA and
    # subscriber pins can reach the Artifact Signing branch.
    'Artifact Signing partly configured' = [pscustomobject]@{
        Environment = @{
            WINDOWS_CODESIGN_TIMESTAMP_URL = 'http://timestamp.acs.microsoft.com'
            ARTIFACT_SIGNING_ACCOUNT_NAME = 'nocttyprobe'
        }
        ExpectedExitCode = 1
        MustMatch = 'Azure Artifact Signing is partly configured'
        MustNotMatch = 'Required code-signing certificate was not configured'
    }
    'Artifact Signing next to the PFX' = [pscustomobject]@{
        Environment = @{
            WINDOWS_CODESIGN_TIMESTAMP_URL = 'http://timestamp.acs.microsoft.com'
            WINDOWS_CODESIGN_PFX_BASE64 = 'cHJvYmU='
            ARTIFACT_SIGNING_ENDPOINT = 'https://eus.codesigning.azure.net'
            ARTIFACT_SIGNING_ACCOUNT_NAME = 'nocttyprobe'
            ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME = 'nocttyprobeprofile'
            ARTIFACT_SIGNING_TENANT_ID = '00000000-0000-0000-0000-000000000001'
            ARTIFACT_SIGNING_CLIENT_ID = '00000000-0000-0000-0000-000000000002'
        }
        ExpectedExitCode = 1
        MustMatch = 'so WINDOWS_CODESIGN_PFX_BASE64 must be removed'
        MustNotMatch = 'Signer SPKI SHA-256'
    }
    'Artifact Signing with a foreign endpoint' = [pscustomobject]@{
        Environment = @{
            WINDOWS_CODESIGN_TIMESTAMP_URL = 'http://timestamp.acs.microsoft.com'
            ARTIFACT_SIGNING_ENDPOINT = 'https://eus.codesigning.azure.net.example'
            ARTIFACT_SIGNING_ACCOUNT_NAME = 'nocttyprobe'
            ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME = 'nocttyprobeprofile'
            ARTIFACT_SIGNING_TENANT_ID = '00000000-0000-0000-0000-000000000001'
            ARTIFACT_SIGNING_CLIENT_ID = '00000000-0000-0000-0000-000000000002'
        }
        ExpectedExitCode = 1
        MustMatch = 'ARTIFACT_SIGNING_ENDPOINT must be a regional endpoint'
        MustNotMatch = 'Required code-signing certificate was not configured'
    }
    'Artifact Signing with the updater overlap rule' = [pscustomobject]@{
        Environment = @{
            WINDOWS_CODESIGN_TIMESTAMP_URL = 'http://timestamp.acs.microsoft.com'
            ARTIFACT_SIGNING_ENDPOINT = 'https://eus.codesigning.azure.net'
            ARTIFACT_SIGNING_ACCOUNT_NAME = 'nocttyprobe'
            ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME = 'nocttyprobeprofile'
            ARTIFACT_SIGNING_TENANT_ID = '00000000-0000-0000-0000-000000000001'
            ARTIFACT_SIGNING_CLIENT_ID = '00000000-0000-0000-0000-000000000002'
        }
        ExpectedExitCode = 0
        MustMatch = '(?s)Signing source:\s+Azure Artifact Signing.*?Release preflight passed'
        MustNotMatch = 'Required code-signing certificate was not configured|Signer SPKI SHA-256'
    }
}
$signingProbeEnvironmentBefore = Get-SigningProbeEnvironment
foreach ($probe in $preflightTimestampProbes.GetEnumerator()) {
    $result = Invoke-PreflightTimestampProbe -Environment $probe.Value.Environment
    if ($result.ExitCode -ne $probe.Value.ExpectedExitCode -or
        $result.Text -notmatch $probe.Value.MustMatch -or
        $result.Text -match $probe.Value.MustNotMatch) {
        throw "Release preflight timestamp gate misbehaved for $($probe.Key) (exit $($result.ExitCode)): $($result.Text)"
    }
}
Assert-SigningProbeEnvironmentRestored -Before $signingProbeEnvironmentBefore -Context 'The release preflight probes'

# Only the two identifiers are masked. Neither is a credential. The release
# job authenticates with OIDC, and readiness cannot even request a token.
$artifactSigningWorkflowContracts = foreach ($workflowPath in @(
        $releaseWorkflow,
        (Join-Path $repoRoot '.github\workflows\release-readiness.yml')
    )) {
    foreach ($name in @(
            'ARTIFACT_SIGNING_ENDPOINT',
            'ARTIFACT_SIGNING_ACCOUNT_NAME',
            'ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME',
            'ARTIFACT_SIGNING_TENANT_ID',
            'ARTIFACT_SIGNING_CLIENT_ID',
            'WINDOWS_CODESIGN_TIMESTAMP_URL'
        )) {
        $context = if ($name -in 'ARTIFACT_SIGNING_TENANT_ID', 'ARTIFACT_SIGNING_CLIENT_ID') { 'secrets' } else { 'vars' }
        @{
            File = $workflowPath
            Pattern = "(?m)^      ${name}: \`$\{\{ ${context}\.${name} \}\}\s*$"
            Kind = 'Workflow'
            Description = "the release job reads $name from $context in the release environment"
        }
    }
}
Invoke-ContractTable -Contracts @($artifactSigningWorkflowContracts)
# Dot-sourced from inside a function, the packager's $script: is the caller's
# script scope, not the one its main body runs in. Read from the AST, so a
# comment does not count and a line continuation does not hide a use: any
# variable with the script: scope; any variable cmdlet (Set-, New-, Get-,
# Clear- or Remove-Variable, or an alias, module-qualified or not) whose
# -Scope, however abbreviated or written, is Script, a nonzero number (a
# parent scope) or is not a constant,
# whose -Name (named or first positional; each element of an array) starts
# with script: or is not a constant, or whose arguments are splatted; and
# any path argument (-Path, -LiteralPath, or the first positional argument
# of an item, content, path or location command) under Variable:script:,
# Variable:\script: or Variable::script:, provider-qualified or not. A
# switch may be abbreviated. One entry per command.
function Get-ScriptScopeStateUses {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast)

    $uses = [System.Collections.Generic.List[string]]::new()
    foreach ($variable in $Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.IsScript
    }, $true)) {
        $uses.Add("line $($variable.Extent.StartLineNumber): $($variable.Extent.Text)")
    }
    $variableCommands = @('Set-Variable', 'New-Variable', 'Get-Variable', 'Clear-Variable', 'Remove-Variable', 'sv', 'set', 'nv', 'gv', 'clv', 'rv')
    $pathCommandPattern = '\A(?:[A-Za-z]+-(?:Item|ItemProperty|ItemPropertyValue|Content|ChildItem|Path|Location)|gi|si|ni|ri|rm|del|erase|rd|rmdir|cli|cpi|copy|mi|move|rni|ren|ii|gc|cat|type|sc|ac|clc|gci|ls|dir|gp|sp|clp|rp|rvpa|cd|chdir|sl|pushd)\z'
    $scriptScopePathPattern = '\A[''"(\s]*(?:(?:[\w.]+\\)?Variable::[\\/]?|Variable:[\\/]?)script:'
    $switches = @('Force', 'PassThru', 'ValueOnly', 'Recurse', 'WhatIf', 'Confirm', 'Verbose', 'Debug')
    $valueParameters = @('Name', 'Value', 'Scope', 'Include', 'Exclude', 'Option', 'Description', 'Visibility', 'Path', 'LiteralPath', 'Filter', 'ItemType', 'Destination', 'NewName', 'Encoding', 'Stream')
    $isPrefixOf = { param([string[]] $Names, [string] $Prefix) @($Names | Where-Object { $_.StartsWith($Prefix, [StringComparison]::OrdinalIgnoreCase) }).Count -ne 0 }
    $constantText = {
        param($Node)
        if ($Node -is [System.Management.Automation.Language.ConstantExpressionAst]) { [string]$Node.Value }
        elseif ($Node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -and $Node.NestedExpressions.Count -eq 0) { $Node.Value }
        else { $null }
    }
    foreach ($command in $Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $reasons = [System.Collections.Generic.List[string]]::new()
        $commandName = $command.GetCommandName()
        if ($commandName) { $commandName = $commandName.Substring($commandName.LastIndexOf('\') + 1) }
        $isVariableCommand = $commandName -and $variableCommands -contains $commandName
        $isPathCommand = $commandName -and $commandName -match $pathCommandPattern
        $elements = $command.CommandElements
        $position = 0
        for ($index = 1; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            if ($element -is [System.Management.Automation.Language.VariableExpressionAst] -and $element.Splatted) {
                if ($isVariableCommand) { $reasons.Add('splatted arguments') }
                continue
            }
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                $parameter = $element.ParameterName
                $argument = $element.Argument
                $isSwitch = (& $isPrefixOf $switches $parameter) -and -not (& $isPrefixOf $valueParameters $parameter)
                if ($null -eq $argument -and -not $isSwitch -and
                    $index + 1 -lt $elements.Count -and
                    $elements[$index + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                    $index++
                    $argument = $elements[$index]
                }
                $isPathArgument = $parameter.Length -ge 2 -and ((& $isPrefixOf @('Path', 'LiteralPath') $parameter) -or @('PSPath', 'LP') -contains $parameter)
            } else {
                $parameter = if ($position -eq 0) { 'Name' } else { $null }
                $isPathArgument = $position -eq 0 -and $isPathCommand
                $position++
                $argument = $element
            }
            if ([string]::IsNullOrEmpty($parameter)) { continue }
            $argumentText = if ($null -eq $argument) { '(none)' } else { $argument.Extent.Text }
            $parts = if ($argument -is [System.Management.Automation.Language.ArrayLiteralAst]) { @($argument.Elements) } else { @($argument) }
            if ($isPathArgument -and @($parts | Where-Object { $null -ne $_ -and $_.Extent.Text -match $scriptScopePathPattern }).Count -ne 0) {
                $reasons.Add("path $argumentText")
            }
            if (-not $isVariableCommand) { continue }
            if ('Scope'.StartsWith($parameter, [StringComparison]::OrdinalIgnoreCase)) {
                $scope = & $constantText $argument
                if ($null -eq $scope -or $scope -eq 'Script' -or $scope -match '\A\s*0*[1-9][0-9]*\s*\z') { $reasons.Add("-Scope $argumentText") }
            } elseif ('Name'.StartsWith($parameter, [StringComparison]::OrdinalIgnoreCase)) {
                foreach ($part in $parts) {
                    $name = & $constantText $part
                    if ($null -eq $name -or $name -like 'script:*') { $reasons.Add("-Name $argumentText"); break }
                }
            }
        }
        if ($reasons.Count -ne 0) {
            $uses.Add("line $($command.Extent.StartLineNumber): $($command.GetCommandName()) ($($reasons -join ', '))")
        }
    }
    return $uses.ToArray()
}
$scriptScopeForms = @(
    '$script:x = 1',
    '${script:x} = 1',
    'function f { $Script:X }',
    ('Set-Variable -Name x -Value 1 `' + "`n" + '    -Scope Script'),
    "New-Variable x 1 -Scope:'Script'",
    'sv x 1 -Sc script',
    'Set-Variable -Name x -Value 1 -Scope "Script"',
    'Set-Variable -Name x -Value 1 -Scope $where',
    'Set-Variable -Name x -Value 1 -Scope 1',
    'Set-Variable @variableArguments',
    'Microsoft.PowerShell.Utility\Set-Variable -Name x -Value 1 -Scope Script',
    'Microsoft.PowerShell.Utility\New-Variable x 1 -Scope Script',
    'Set-Item -LiteralPath Variable:script:x -Value 1',
    'Set-Item Variable:\script:x 1',
    'New-Item -Path:"variable:script:x" -Value 1',
    "Set-Variable -Name 'script:x' -Value 1",
    'Set-Variable script:x 1',
    'Set-Variable -Name $variableName -Value 1',
    'Get-Variable -Name x -Scope Script',
    'Clear-Variable x -Scope Script',
    'Remove-Variable -Name x -Scope Script',
    'gv x -Scope Script',
    'clv x -Scope Script',
    'rv x -Scope Script',
    'set x 1 -Scope Script',
    'Microsoft.PowerShell.Utility\Get-Variable script:x',
    'Set-Variable -Fo script:x 1',
    "Get-Variable -Name 'a', 'script:b'",
    'Set-Item -Path Variable:script:x -Value 1',
    'Set-Item -LiteralPath Microsoft.PowerShell.Core\Variable::script:x -Value 1',
    'Get-Item Variable::script:x'
)
foreach ($form in $scriptScopeForms) {
    if (@(Get-ScriptScopeStateUses -Ast (Get-ContractPowerShellAst -Content $form -Context 'script-scope control')).Count -ne 1) {
        throw "The script-scope ban misses: $form"
    }
}
$scriptScopeClean = '# $script: in a comment' + "`n" + '$x = 1' + "`n" + 'Set-Variable -Name x -Value 1 `' + "`n" + '    -Scope Local' + "`n" +
    'Set-Item -LiteralPath Variable:x -Value 1' + "`n" + 'Remove-Item -LiteralPath "Env:$name" -ErrorAction Ignore' + "`n" +
    'Get-Variable -Name x -ValueOnly' + "`n" + 'Set-Variable -Force -Name x -Value 1' + "`n" + 'Remove-Variable x' + "`n" +
    "Get-Variable -Name 'a', 'b'" + "`n" + "Write-Host 'Variable:script:x'" + "`n" + 'Set-Variable -Fo x 1' + "`n" +
    'Set-Variable -Name x -Value 1 -Scope 0' + "`n" + 'Set-Variable -Name x -Value 1 -Scope Local'
if (@(Get-ScriptScopeStateUses -Ast (Get-ContractPowerShellAst -Content $scriptScopeClean -Context 'script-scope control')).Count -ne 0) {
    throw 'The script-scope ban flags a comment, a local variable cmdlet, a Variable: path outside the script scope or text that is not a path.'
}
$packagerScriptScopeUses = @(Get-ScriptScopeStateUses -Ast (Get-ContractPowerShellAst -Content $windowsPackagerText -Context $windowsPackager))
if ($packagerScriptScopeUses.Count -ne 0) {
    throw "package-windows.ps1 must keep its state in the scope it runs in, never in the script scope: $($packagerScriptScopeUses -join '; ')"
}
foreach ($workflowPath in @($releaseWorkflow, (Join-Path $repoRoot '.github\workflows\release-readiness.yml'))) {
    if ((Get-Content -LiteralPath $workflowPath -Raw) -match 'secrets\.(?!ARTIFACT_SIGNING_(?:TENANT|CLIENT)_ID\b)(?:ARTIFACT_SIGNING|AZURE)_') {
        throw "Artifact Signing must use GitHub OIDC without a client secret: $workflowPath"
    }
}
Invoke-ContractTable -Contracts @(
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)function Remove-ArtifactSigningTemporaryRoot \{(?:(?!^\}).)*Remove-Item -LiteralPath \$resolved -Recurse -Force -WhatIf:\$false -Confirm:\$false -ErrorAction Stop\r?\n.*?^finally \{.*?Remove-Item -LiteralPath \$signingResources\[''TemporaryPfxPath''\] -Force -WhatIf:\$false -Confirm:\$false -ErrorAction Stop\r?\n'
        Kind = 'Text'
        Description = 'the deletions of the Artifact Signing root and the temporary PFX pass -ErrorAction Stop, so a caller''s ErrorAction default cannot hide a failed delete from the cleanup errors'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)function Get-SigningConfig \{\s*param\(\[Parameter\(Mandatory\)\] \[hashtable\]\$Resources\)\s*\$artifactSigning = Get-ArtifactSigningConfiguration -RemovedSettings \$signingPfxSettingsSet\s*if \(\$artifactSigning\) \{\s*return Get-ArtifactSigningConfig -Configuration \$artifactSigning -Resources \$Resources\s*\}\s*\$hasPath = '
        Kind = 'Text'
        Description = 'packaging takes the Artifact Signing path only when it is configured and otherwise reaches the PFX path unchanged'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)X509KeyStorageFlags\]::Exportable\s*\)\s*(?:#[^\n]*\n\s*)*\$Resources\[''Certificate''\] = \$signingCert\s*\n'
        Kind = 'Text'
        Description = 'packaging records the PFX certificate in the resource record as soon as it is loaded'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)\$temporaryRoot = Join-Path \(\[System\.IO\.Path\]::GetTempPath\(\)\) \("noctty-artifact-signing-"[^\n]*\n\s*(?:#[^\n]*\n\s*)*\$Resources\[''TemporaryRoot''\] = \$temporaryRoot\s*\n\s*New-Item -ItemType Directory -Path \$temporaryRoot (?:(?!\n\}\n|\bcatch\b|\bfinally\b|Remove-ArtifactSigningTemporaryRoot).)*\n\s*return @\{'
        Kind = 'Text'
        Description = 'packaging records the Artifact Signing temporary root in the resource record before it creates it, and only the outermost finally removes it'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)^\$signingResources = @\{\r?\n    Certificate = \$null\r?\n    TemporaryPfxPath = \$null\r?\n    TemporaryRoot = \$null\r?\n\}\r?\n(?:(?!^try \{).)*^try \{.*?\$signingConfig = Get-SigningConfig -Resources \$signingResources\r?\n.*?Set-AuthenticodeSignature @manifestSigningParameters.*?^finally \{.*?try \{\s*if \(\$null -ne \$signingResources\[''Certificate''\]\) \{\s*\$signingResources\[''Certificate''\]\.Dispose\(\)\s*\}\s*\}\s*catch \{ \$cleanupErrors\.Add\(\$_\) \}'
        Kind = 'Text'
        Description = 'packaging creates its resource record in the main body before the try, hands it to Get-SigningConfig, and disposes the PFX certificate from it in a cleanup step of its own in the last finally, after the manifest signature'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)function Invoke-SignFile.*?if \(\$SigningConfig\.DlibPath\) \{\s*\$signArgs \+= @\("/dlib", \$SigningConfig\.DlibPath, "/dmdf", \$SigningConfig\.MetadataPath\)\s*\} else \{\s*\$signArgs \+= @\("/f", \$SigningConfig\.PfxPath, "/p", \$SigningConfig\.PfxPassword\)\s*\}'
        Kind = 'Text'
        Description = 'signtool gets the Artifact Signing dlib or the PFX, never both'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)\$artifactSigningClientVersion = "1\.0\.146"\s*\$artifactSigningClientSha512 = "/G0hG/VDIS6psW23b5t1V/ORIgn0PVAOtGj9w\+hkPmAuI4pempfwlW50E2GtHscnz9\+5Qz3hbC4mcb7ej2Yn1A=="'
        Kind = 'Text'
        Description = 'the Artifact Signing client is pinned by version and nuget.org SHA-512'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)SHA512\]::HashData.*?if \(\$packageSha512 -cne \$artifactSigningClientSha512\) \{\s*throw .*?ExtractToDirectory'
        Kind = 'Text'
        Description = 'the Artifact Signing client is hash-checked before it is extracted'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)ExcludeCredentials = @\(\s*"EnvironmentCredential",\s*"ManagedIdentityCredential",\s*"SharedTokenCacheCredential",\s*"VisualStudioCredential",\s*"VisualStudioCodeCredential",\s*"AzureCliCredential",\s*"AzurePowerShellCredential",\s*"AzureDeveloperCliCredential",\s*"InteractiveBrowserCredential"\s*\)'
        Kind = 'Text'
        Description = 'only the workload-identity credential can sign for the release job'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)audience = \[System\.Uri\]::EscapeDataString\("api://AzureADTokenExchange"\).*?try \{\s*\[System\.IO\.File\]::WriteAllText\(\$SigningConfig\.FederatedTokenPath.*?& \$SigningConfig\.SignToolPath @signArgs\s*\}\s*finally \{.*?Remove-Item -LiteralPath \$SigningConfig\.FederatedTokenPath'
        Kind = 'Text'
        Description = 'each Artifact Signing call gets a fresh OIDC token that is deleted after signtool returns'
    }
    @{
        File = $windowsPackager
        Content = { $windowsPackagerText }
        Pattern = '(?ms)function Get-ArtifactSigningConfig\b.*?Get-UpdaterArtifactSigningPins .*?-Required.*?ArtifactSigningPins = \$pins.*?function Assert-ValidSignature.*?if \(\$SigningConfig -and \$SigningConfig\.DlibPath\) \{.*?Assert-ReleaseSignature .*?-Path \$PathToCheck .*?-AllowedPins @\(\).*?-TrustSelfSigned \$false.*?-ArtifactSigningPins \$SigningConfig\.ArtifactSigningPins\)\s*return'
        Kind = 'Text'
        Description = 'packaging requires the shared, timestamped Artifact Signing identity with no PFX fallback for dlib signatures'
    }
)

$portableManifestVerifier = Join-Path $repoRoot 'scripts\portable-manifest-verification.ps1'
$portableManifestVerifierText = Get-Content -LiteralPath $portableManifestVerifier -Raw
Invoke-ContractTable -Contracts @(
    @{
        File = $portableManifestVerifier
        Content = { $portableManifestVerifierText }
        Pattern = 'Get-ChildItem -LiteralPath \$PayloadRoot -Recurse -File -Force'
        Kind = 'Text'
        Description = 'portable manifest verification includes hidden and system payload files'
    }
)

$signingBehaviorOutputs = @(
    & pwsh -NoProfile -File $signingTrustTest 2>&1
)
$signingBehaviorExitCode = $LASTEXITCODE
foreach ($line in $signingBehaviorOutputs) {
    if ([string]$line -match 'SKIP: WinTrust success test') { Write-Warning ([string]$line) }
}
$signingBehaviorPassOutputs = @(
    $signingBehaviorOutputs |
        Where-Object { [string]$_ -eq 'signing trust policy tests: PASS' }
)
if ($signingBehaviorExitCode -ne 0 -or
    $signingBehaviorPassOutputs.Count -ne 1) {
    throw "Signing policy behavior failed (exit $signingBehaviorExitCode): $($signingBehaviorOutputs -join [Environment]::NewLine)"
}
$requiredSigningPolicyTestPins = @(
    'Test-ArtifactSigningPolicy',
    'Test-TrustedSignerChain -Path $trustedFixture',
    'Assert-ConsistentReleaseSigner',
    'Set-AuthenticodeSignature',
    'Direct Authenticode verifier accepted a PE with a modified signed body.',
    'Direct Authenticode verifier accepted a PE with a modified PKCS#7 signature.'
)
foreach ($requiredPin in $requiredSigningPolicyTestPins) {
    if (-not $signingTrustTestText.Contains(
            $requiredPin,
            [StringComparison]::Ordinal
        )) {
        throw "Signing policy test lost required real-signing/tamper coverage: $requiredPin"
    }
}
# The former initializer offset protected nothing observable: earlier trust
# verification initializes the same type. The self-contained signing test is the
# contract and must reach one PASS sentinel.

# Deleted verifier/test implementation and error-string pins: the executed policy
# test accepts an intact signed PE and rejects both body and PKCS#7 mutations.
# The exact published asset/checksum/signature set below is retained because it
# is release-evidence topology, not incidental implementation cardinality.
foreach ($contract in @(
    @{ Pattern = '(?s)\$firstPortableManifestVersion = \[version\]''1\.3\.124''.*?\$requiresPortableManifests = \(\$releaseVersion -ge \$firstPortableManifestVersion\)'; Description = 'published verifier executes the signed-manifest boundary at v1.3.124' },
    @{ Pattern = '\$expectedAssetCount = if \(\$requiresPortableManifests\) \{ 10 \} else \{ 8 \}\s*if \(\$requiresSymbols\) \{ \$expectedAssetCount \+= 2 \}'; Description = 'published verifier preserves the historical asset set, requires ten assets from v1.3.124 and twelve from the first symbols release' },
    @{ Pattern = '(?s)\$firstSymbolsVersion = \[version\]''1\.3\.133''.*?\$requiresSymbols = \(\$releaseVersion -ge \$firstSymbolsVersion\)'; Description = 'published verifier starts requiring the symbols zips at v1.3.133' },
    @{ Pattern = 'Get-ReleasePayloadPaths -ArtifactRoot ''\.'' -Version \$Version.*?\$expectedNames\.Add'; Description = 'published verifier derives symbols and all other expected names from the shared payload definition' },
    @{ Pattern = '(?s)\$requiresSymbols\) \{\s*\[void\]\(Assert-SymbolsArchiveMatchesPortable.*?-SymbolsZip.*?-PayloadRoot \(Join-Path \$extractDirectory ''noctty''\)'; Description = 'published verifier matches every downloaded PDB to the downloaded portable binaries by GUID and age' },
    @{ Pattern = '(?s)\$missing = .*?\$unexpected = .*?\$missing\.Count -gt 0 -or \$unexpected\.Count -gt 0.*?asset set mismatch'; Description = 'published verifier rejects missing and unexpected assets' },
    @{ Pattern = '(?s)Get-FileSha256Lower.*?\$digest = .*?\$digest -notmatch.*?\$actualHash -ne \$digest\.Substring\(7\)\.ToLowerInvariant\(\).*?digest mismatch'; Description = 'published verifier compares downloaded bytes with GitHub SHA-256 digests' },
    @{ Pattern = 'SequenceEqual'; Description = 'published verifier preserves byte-identical legacy x64 checksum alias' },
    @{ Pattern = '(?s)\$checksums\.Count -ne \$expectedChecksumNames\.Count.*?\$checksums\.Contains\(\$_\).*?\$checksums\[\$name\] -ne \$actualHash'; Description = 'published verifier enforces exact checksum names, count, and hashes' },
    @{ Pattern = '(?s)\$signatureEvidence\.Add\(\(Assert-ReleaseSignature.*?Setup \$architecture.*?Portable manifest \$architecture.*?Assert-PortableManifestMatchesPayload.*?foreach \(\$relativePath.*?\$signatureEvidence\.Add\(\(Assert-ReleaseSignature.*?\$signedAssetsPerArchitecture = if \(\$requiresPortableManifests\) \{ 2 \} else \{ 1 \}.*?\$expectedSignatureCount =.*?@\(Get-WindowsPackageArchitectures\)\.Count \*.*?\(\$signedAssetsPerArchitecture \+ @\(Get-WindowsSignedRuntimePayloads\)\.Count\).*?\$signatureEvidence\.Count -ne \$expectedSignatureCount'; Description = 'published verifier validates two manifests plus a derived count of every signed portable PE while preserving pre-manifest releases' },
    @{ Pattern = '(?s)gh attestation verify \$Path.*?--repo \$Repository.*?--signer-workflow.*?release\.yml'; Description = 'published verifier binds provenance to the canonical release workflow' },
    @{ Pattern = '(?s)function Test-GhAttestationAvailable \{.*?& gh attestation verify --help \*> \$null\s*if \(\$LASTEXITCODE -ne 0\) \{\s*throw ''Cannot verify build provenance attestations: [^'']*''\s*\}\s*return \$true\s*\}'; Description = 'published verifier fails, in every environment, when gh cannot verify provenance' },
    @{ Pattern = '(?s)\$expectedAttestationNames = @\(\$expectedNames \| Where-Object \{ \$_ -ne ''noctty-icon\.svg'' \}\).*?foreach \(\$asset in \$assets\).*?\$expectedAttestationNames -contains \[string\]\$asset\.name.*?\$expectedAttestationNames\.Count -ne \$expectedAttestationCount.*?\$attestationEvidenceCount -ne \$expectedAttestationNames\.Count'; Description = 'published verifier binds the exact non-icon asset names (nine, eleven with symbols) to attestation evidence' },
    @{ Pattern = '\$expectedAttestationCount = \$expectedAssetCount - 1'; Description = 'published verifier checks every payload except the static icon before counting the release manifest' },
    @{ Pattern = '(?s)\$updaterSource = Join-Path \$candidateDataRoot ''src/update/github_releases.zig''.*?Get-ReleaseSigningPolicy -Version \$Version -SourcePath \$updaterSource'; Description = 'published verifier selects candidate pins for the requested release version' },
    @{ Pattern = "Get-WindowsSignedRuntimePayloads"; Description = 'published verifier checks every packaged runtime PE for both architectures' },
    @{ Pattern = '(?s)finally \{.*?\$createdTempDirectory.*?\$DownloadDirectory\.StartsWith\(\$tempRoot.*?for \(\$attempt = 1; \$attempt -le 3; \$attempt\+\+\).*?Remove-Item .*?-ErrorAction Stop.*?Write-Warning'; Description = 'published verifier guards, retries, and reports temporary cleanup' }
)) {
    Invoke-ContractTable -Contracts @(
        @{
            File = $publishedReleaseVerifier
            Content = { $publishedReleaseVerifierText }
            Pattern = $contract.Pattern
            Kind = 'Text'
            Description = $contract.Description
        }
    )
}

if ($publishedReleaseVerifierText -notmatch '\$firstBundledConptyVersion = \[version\]''1\.3\.125''' -or
    $publishedReleaseVerifierText -notmatch '(?s)\$conptyPin = if \(\$requiresBundledConpty\).*?conpty-redist.json' -or
    $publishedReleaseVerifierText -notmatch '\[switch\]\$AllowPrerelease') { throw 'Historical verification must retain an explicit prerelease opt-in and the first bundled ConPTY boundary.' }
# A verdict that depends on the environment could pass a release unchecked.
if ($publishedReleaseVerifierText -match 'GITHUB_ACTIONS|provenance skipped') {
    throw 'The published verifier must check provenance, or fail, whatever environment it runs in.'
}

# Executed signing-environment probes. Each runs the packaging scripts in a
# child pwsh, from a scratch copy, so their repository root is scratch too;
# TEMP and TMP point at a folder of each case's own; the PFX is a throwaway
# made in memory, never in a certificate store.
# Fake children (a zig.cmd first on PATH, a stand-in packager) report only
# whether each setting is in their environment.
# The published verifier runs the same way, against a gh shim.
function Invoke-SigningEnvironmentProbe {
    param(
        [Parameter(Mandatory)] [string[]] $Arguments,
        [Parameter(Mandatory)] [hashtable] $Environment
    )

    $names = @(@($signingProbeClearedNames) + @($Environment.Keys) | Sort-Object -Unique)
    $saved = @{}
    foreach ($name in $names) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    try {
        foreach ($name in $signingProbeClearedNames) {
            Set-ProbeEnvironmentVariable -Name $name -Value $null
        }
        foreach ($entry in $Environment.GetEnumerator()) {
            Set-ProbeEnvironmentVariable -Name $entry.Key -Value $entry.Value
        }
        $output = @(& pwsh -NoProfile -NonInteractive @Arguments 2>&1)
        return [pscustomobject]@{
            ExitCode = $LASTEXITCODE
            Text = ($output | ForEach-Object { [string]$_ }) -join "`n"
        }
    }
    finally {
        foreach ($name in $names) {
            Set-ProbeEnvironmentVariable -Name $name -Value $saved[$name]
        }
    }
}

function Get-SigningProbeLog {
    param([Parameter(Mandatory)] [string] $Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    return (@(Get-Content -LiteralPath $Path) | ForEach-Object { $_.Trim() }) -join "`n"
}

$signingEnvProbeRoot = Join-Path ([IO.Path]::GetTempPath()) (
    'noctty-signing-env-contract-' + [Guid]::NewGuid().ToString('N')
)
$signingEnvSettingNames = @(
    'WINDOWS_CODESIGN_PFX_PATH',
    'WINDOWS_CODESIGN_PFX_BASE64',
    'WINDOWS_CODESIGN_PFX_PASSWORD'
)
try {
    # Every run of the packager or the wrapper gets both Zig caches below the
    # probe root: the packager creates them before it reads any signing
    # setting, even with -SkipBuild, and an unset global cache goes to
    # %LOCALAPPDATA%\zig.
    $signingEnvZigCaches = @{
        ZIG_LOCAL_CACHE_DIR = Join-Path $signingEnvProbeRoot 'zig-local'
        ZIG_GLOBAL_CACHE_DIR = Join-Path $signingEnvProbeRoot 'zig-global'
    }
    $signingEnvBin = Join-Path $signingEnvProbeRoot 'bin'
    $signingEnvRepo = Join-Path $signingEnvProbeRoot 'repo'
    $signingEnvWrapperRepo = Join-Path $signingEnvProbeRoot 'wrapper-repo'
    foreach ($directory in @($signingEnvBin, $signingEnvRepo, $signingEnvWrapperRepo)) {
        [void][IO.Directory]::CreateDirectory($directory)
    }
    Copy-Item -LiteralPath (Join-Path $repoRoot 'scripts') -Destination $signingEnvRepo -Recurse
    Copy-Item -LiteralPath (Join-Path $repoRoot 'scripts') -Destination $signingEnvWrapperRepo -Recurse
    # The dlib cleanup probe must pass the real pin parser before the
    # stand-in download fails. Only the updater source is needed as data.
    $probeUpdater = Join-Path $signingEnvRepo 'src/update'
    [void][IO.Directory]::CreateDirectory($probeUpdater)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'src/update/github_releases.zig') -Destination $probeUpdater
    $signingEnvPackager = Join-Path $signingEnvRepo 'scripts\package-windows.ps1'
    $signingEnvPackagerText = [IO.File]::ReadAllText($signingEnvPackager)

    # Not a PE: a probe that got as far as checking signtool stops there,
    # before any download.
    $signingEnvSignTool = Join-Path $signingEnvBin 'signtool-stand-in.exe'
    [IO.File]::WriteAllText($signingEnvSignTool, 'not a PE')
    [IO.File]::WriteAllText((Join-Path $signingEnvBin 'zig.cmd'), ((@(
        '@echo off',
        ('for %%N in (' + ($signingEnvSettingNames -join ' ') + ' NOCTTY_SIGNING_PROBE_CANARY) do ('),
        '  if defined %%N (>>"%FAKE_CHILD_LOG%" echo zig %%N=present) else (>>"%FAKE_CHILD_LOG%" echo zig %%N=absent)',
        ')',
        'exit /b %FAKE_ZIG_EXIT%'
    ) -join "`r`n") + "`r`n"))

    $probeKey = [Security.Cryptography.RSA]::Create(2048)
    try {
        $probeRequest = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=noctty signing environment probe',
            $probeKey,
            [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1
        )
        $probeCertificate = $probeRequest.CreateSelfSigned(
            [DateTimeOffset]::UtcNow.AddDays(-1),
            [DateTimeOffset]::UtcNow.AddDays(1)
        )
        try {
            $probePfxBase64 = [Convert]::ToBase64String($probeCertificate.Export(
                [Security.Cryptography.X509Certificates.X509ContentType]::Pfx,
                'probe-password-not-a-secret'
            ))
        }
        finally { $probeCertificate.Dispose() }
    }
    finally { $probeKey.Dispose() }

    function Invoke-PackagerSigningProbe {
        param(
            [Parameter(Mandatory)] [hashtable] $Environment,
            [switch] $SkipBuild,
            [switch] $ProbeArtifactSigning
        )

        $temp = Join-Path $signingEnvProbeRoot ('temp-' + [Guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($temp)
        $arguments = @('-File', $signingEnvPackager, '-Version', '9.8.7', '-Architecture', 'x64')
        if ($SkipBuild) { $arguments += '-SkipBuild' }
        if ($ProbeArtifactSigning) { $arguments += '-ProbeArtifactSigning' }
        $result = Invoke-SigningEnvironmentProbe -Arguments $arguments -Environment (@{
            TEMP = $temp
            TMP = $temp
            WINDOWS_CODESIGN_SIGNTOOL_PATH = $signingEnvSignTool
        } + $signingEnvZigCaches + $Environment)
        $leftPfx = @(Get-ChildItem -LiteralPath $temp -Filter 'noctty-signing-*.pfx' -File -Force)
        $result | Add-Member -NotePropertyName LeftPfx -NotePropertyValue $leftPfx.Count
        return $result
    }

    # A probe with the legacy signer available must refuse it before loading
    # the PFX or falling through to the ordinary build.
    $result = Invoke-PackagerSigningProbe -ProbeArtifactSigning -Environment @{
        WINDOWS_CODESIGN_PFX_BASE64 = 'cHJvYmU='
        WINDOWS_CODESIGN_PFX_PASSWORD = 'unused'
    }
    if ($result.ExitCode -eq 0 -or $result.Text -notmatch 'probe requires Azure Artifact Signing' -or
        $result.Text -match 'Signing config: loading' -or $result.LeftPfx -ne 0) {
        throw 'The OIDC signing probe did not reject a PFX-only environment before packaging.'
    }

    # (1) A throw after the PFX is written still deletes it. Both cases throw
    # before a key is imported: no test loads a key into the user profile.
    # (7) covers a throw after the load, with an in-memory certificate
    # standing in for it.
    $temporaryPfxCases = [ordered]@{
        'a wrong PFX password' = [pscustomobject]@{
            Environment = @{ WINDOWS_CODESIGN_PFX_PASSWORD = 'wrong-password-not-a-secret' }
            MustMatch = 'Exception calling "\.ctor"'
        }
        'an invalid WINDOWS_CODESIGN_TRUST_SELF_SIGNED' = [pscustomobject]@{
            Environment = @{
                WINDOWS_CODESIGN_PFX_PASSWORD = 'probe-password-not-a-secret'
                WINDOWS_CODESIGN_TRUST_SELF_SIGNED = 'sometimes'
            }
            MustMatch = 'Expected WINDOWS_CODESIGN_TRUST_SELF_SIGNED to be one of'
        }
    }
    foreach ($case in $temporaryPfxCases.GetEnumerator()) {
        $result = Invoke-PackagerSigningProbe -SkipBuild -Environment (@{
            WINDOWS_CODESIGN_PFX_BASE64 = $probePfxBase64
        } + $case.Value.Environment)
        if ($result.ExitCode -eq 0 -or
            $result.Text -notmatch 'Signing config: loading' -or
            $result.Text -match 'Signing config: loaded' -or
            $result.Text -notmatch $case.Value.MustMatch -or
            $result.LeftPfx -ne 0) {
            throw "Packaging left a temporary PFX, or failed elsewhere, for $($case.Key) (exit $($result.ExitCode), $($result.LeftPfx) left): $($result.Text)"
        }
    }
    # Positive control: without the line that records the path, the same
    # throw leaves the file, so the probe can see a leak.
    $pfxRecordLine = '    $Resources[''TemporaryPfxPath''] = $path'
    $packagerLines = $signingEnvPackagerText -split "`n"
    if (@($packagerLines | Where-Object { $_.TrimEnd("`r") -ceq $pfxRecordLine }).Count -ne 1) {
        throw 'package-windows.ps1 must record the temporary PFX path on one line of its own.'
    }
    try {
        [IO.File]::WriteAllText(
            $signingEnvPackager,
            (@($packagerLines | Where-Object { $_.TrimEnd("`r") -cne $pfxRecordLine }) -join "`n")
        )
        $result = Invoke-PackagerSigningProbe -SkipBuild -Environment @{
            WINDOWS_CODESIGN_PFX_BASE64 = $probePfxBase64
            WINDOWS_CODESIGN_PFX_PASSWORD = 'wrong-password-not-a-secret'
        }
    }
    finally { [IO.File]::WriteAllText($signingEnvPackager, $signingEnvPackagerText) }
    if ($result.ExitCode -eq 0 -or $result.LeftPfx -ne 1) {
        throw "The temporary-PFX control did not leave the file it should (exit $($result.ExitCode), $($result.LeftPfx) left): $($result.Text)"
    }

    # (2) The packager's children never see the PFX settings. Blank PATH and
    # BASE64 keep signing off, so the run reaches zig build.
    $childLog = Join-Path $signingEnvProbeRoot 'packager-children.log'
    $result = Invoke-PackagerSigningProbe -Environment @{
        PATH = $signingEnvBin + [IO.Path]::PathSeparator + $env:PATH
        FAKE_CHILD_LOG = $childLog
        FAKE_ZIG_EXIT = '1'
        NOCTTY_SIGNING_PROBE_CANARY = 'set'
        WINDOWS_CODESIGN_PFX_PATH = ' '
        WINDOWS_CODESIGN_PFX_BASE64 = ' '
        WINDOWS_CODESIGN_PFX_PASSWORD = 'probe-password-not-a-secret'
    }
    $expectedLog = (@($signingEnvSettingNames | ForEach-Object { "zig $_=absent" }) +
        'zig NOCTTY_SIGNING_PROBE_CANARY=present') -join "`n"
    if ($result.ExitCode -eq 0 -or
        $result.Text -notmatch 'Zig build failed with exit code 1' -or
        (Get-SigningProbeLog -Path $childLog) -cne $expectedLog) {
        throw "package-windows.ps1 let a child inherit a PFX setting (exit $($result.ExitCode)): $(Get-SigningProbeLog -Path $childLog)"
    }

    # The removal keeps the mixed-configuration refusal.
    $result = Invoke-PackagerSigningProbe -SkipBuild -Environment @{
        WINDOWS_CODESIGN_PFX_BASE64 = 'cHJvYmU='
        ARTIFACT_SIGNING_ENDPOINT = 'https://eus.codesigning.azure.net'
        ARTIFACT_SIGNING_ACCOUNT_NAME = 'nocttyprobe'
        ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME = 'nocttyprobeprofile'
        ARTIFACT_SIGNING_TENANT_ID = '00000000-0000-0000-0000-000000000001'
        ARTIFACT_SIGNING_CLIENT_ID = '00000000-0000-0000-0000-000000000002'
    }
    if ($result.ExitCode -eq 0 -or
        $result.Text -notmatch 'so WINDOWS_CODESIGN_PFX_BASE64 must be removed') {
        throw "package-windows.ps1 took Artifact Signing next to a PFX (exit $($result.ExitCode)): $($result.Text)"
    }

    # (3) The build wrapper keeps the PFX settings from zig build and hands
    # them to the packager, here a stand-in that reports what it received.
    $wrapperBin = Join-Path $signingEnvWrapperRepo 'zig-out\bin'
    foreach ($runtimeFile in @('noctty.com', 'noctty.exe', 'noctty-terminal-handoff-proxy.dll')) {
        $runtimePath = Join-Path $wrapperBin $runtimeFile
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $runtimePath))
        [IO.File]::WriteAllText($runtimePath, 'stand-in')
    }
    [IO.File]::WriteAllText(
        (Join-Path $signingEnvWrapperRepo 'scripts\package-windows.ps1'),
        ((@(
            'param([string] $Version, [string] $Architecture, [switch] $SkipBuild)',
            ('foreach ($name in @(''' + ($signingEnvSettingNames -join ''', ''') + ''')) {'),
            '    $state = if (Test-Path -LiteralPath "Env:$name") { ''present'' } else { ''absent'' }',
            '    [IO.File]::AppendAllText($env:FAKE_CHILD_LOG, "packager $name=$state`r`n")',
            '}',
            '$global:LASTEXITCODE = 0'
        ) -join "`n") + "`n")
    )
    $wrapperLog = Join-Path $signingEnvProbeRoot 'wrapper-children.log'
    $wrapperTemp = Join-Path $signingEnvProbeRoot 'wrapper-temp'
    [void][IO.Directory]::CreateDirectory($wrapperTemp)
    $wrapperEnvironment = @{
        TEMP = $wrapperTemp
        TMP = $wrapperTemp
        PATH = $signingEnvBin + [IO.Path]::PathSeparator + $env:PATH
        FAKE_CHILD_LOG = $wrapperLog
        FAKE_ZIG_EXIT = '0'
        NOCTTY_SIGNING_PROBE_CANARY = 'set'
    } + $signingEnvZigCaches
    foreach ($name in $signingEnvSettingNames) {
        $wrapperEnvironment[$name] = 'probe-value-not-a-secret'
    }
    $result = Invoke-SigningEnvironmentProbe -Environment $wrapperEnvironment -Arguments @(
        '-File', (Join-Path $signingEnvWrapperRepo 'scripts\build-package-windows.ps1'),
        '-Version', '9.8.7', '-Architecture', 'x64', '-Optimize', 'ReleaseFast'
    )
    $expectedLog = (@($signingEnvSettingNames | ForEach-Object { "zig $_=absent" }) +
        'zig NOCTTY_SIGNING_PROBE_CANARY=present' +
        @($signingEnvSettingNames | ForEach-Object { "packager $_=present" })) -join "`n"
    if ($result.ExitCode -ne 0 -or (Get-SigningProbeLog -Path $wrapperLog) -cne $expectedLog) {
        throw "build-package-windows.ps1 did not keep the PFX settings from zig build and hand them to the packager (exit $($result.ExitCode)): $(Get-SigningProbeLog -Path $wrapperLog) $($result.Text)"
    }

    # (5) In one pwsh, in-process runs give the caller's PFX settings back,
    # absent ones as absent: two wrapper runs that succeed (x64, then arm64),
    # one whose zig build fails, then two packager runs that throw once they
    # have read the settings. The session reports absent, same, changed or
    # lost for each setting, never a value.
    $sessionDriver = Join-Path $signingEnvProbeRoot 'in-process-session.ps1'
    [IO.File]::WriteAllText($sessionDriver, @'
param([string] $Wrapper, [string] $Packager)
$names = @('WINDOWS_CODESIGN_PFX_PATH', 'WINDOWS_CODESIGN_PFX_BASE64', 'WINDOWS_CODESIGN_PFX_PASSWORD')
$before = @{}
foreach ($name in $names) { $before[$name] = [Environment]::GetEnvironmentVariable($name) }
function Write-Session([string] $Label) {
    foreach ($name in $names) {
        $now = [Environment]::GetEnvironmentVariable($name)
        $state = if ($null -eq $now -and $null -eq $before[$name]) { 'absent' } elseif ($null -eq $now) { 'lost' } elseif ($now -ceq $before[$name]) { 'same' } else { 'changed' }
        Add-Content -LiteralPath $env:FAKE_CHILD_LOG -Value "session $Label $name=$state"
    }
}
foreach ($architecture in @('x64', 'arm64')) {
    & $Wrapper -Version 9.8.7 -Architecture $architecture -Optimize ReleaseFast
    Write-Session "wrapper-$architecture"
}
$env:FAKE_ZIG_EXIT = '1'
try {
    & $Wrapper -Version 9.8.7 -Architecture x64 -Optimize ReleaseFast
    $kind = 'none'
}
catch { $kind = if ($_.Exception.Message -match 'zig build failed') { 'zig' } else { 'other' } }
Add-Content -LiteralPath $env:FAKE_CHILD_LOG -Value "wrapper-failed threw=$kind"
Write-Session 'wrapper-failed'
foreach ($run in @(1, 2)) {
    try {
        & $Packager -Version 9.8.7 -Architecture x64 -SkipBuild
        $kind = 'none'
    }
    catch { $kind = if ($_.Exception.Message -match 'WINDOWS_CODESIGN_PFX_BASE64 was not valid base64') { 'base64' } else { 'other' } }
    Add-Content -LiteralPath $env:FAKE_CHILD_LOG -Value "packager-$run threw=$kind"
    Write-Session "packager-$run"
}
'@)
    $sessionLog = Join-Path $signingEnvProbeRoot 'in-process-session.log'
    $sessionTemp = Join-Path $signingEnvProbeRoot 'session-temp'
    [void][IO.Directory]::CreateDirectory($sessionTemp)
    $result = Invoke-SigningEnvironmentProbe -Arguments @(
        '-File', $sessionDriver,
        '-Wrapper', (Join-Path $signingEnvWrapperRepo 'scripts\build-package-windows.ps1'),
        '-Packager', $signingEnvPackager
    ) -Environment (@{
        TEMP = $sessionTemp
        TMP = $sessionTemp
        PATH = $signingEnvBin + [IO.Path]::PathSeparator + $env:PATH
        FAKE_CHILD_LOG = $sessionLog
        FAKE_ZIG_EXIT = '0'
        NOCTTY_SIGNING_PROBE_CANARY = 'set'
        WINDOWS_CODESIGN_SIGNTOOL_PATH = $signingEnvSignTool
        WINDOWS_CODESIGN_PFX_BASE64 = 'probe-value-not-a-secret'
        WINDOWS_CODESIGN_PFX_PASSWORD = 'probe-value-not-a-secret'
    } + $signingEnvZigCaches)
    $zigLines = @($signingEnvSettingNames | ForEach-Object { "zig $_=absent" }) +
        'zig NOCTTY_SIGNING_PROBE_CANARY=present'
    $standInLines = @(
        'packager WINDOWS_CODESIGN_PFX_PATH=absent',
        'packager WINDOWS_CODESIGN_PFX_BASE64=present',
        'packager WINDOWS_CODESIGN_PFX_PASSWORD=present'
    )
    $sessionLines = {
        param([string] $Label)
        "session $Label WINDOWS_CODESIGN_PFX_PATH=absent"
        "session $Label WINDOWS_CODESIGN_PFX_BASE64=same"
        "session $Label WINDOWS_CODESIGN_PFX_PASSWORD=same"
    }
    $expectedLog = @(
        $zigLines; $standInLines; (& $sessionLines 'wrapper-x64')
        $zigLines; $standInLines; (& $sessionLines 'wrapper-arm64')
        $zigLines; 'wrapper-failed threw=zig'; (& $sessionLines 'wrapper-failed')
        'packager-1 threw=base64'; (& $sessionLines 'packager-1')
        'packager-2 threw=base64'; (& $sessionLines 'packager-2')
    ) -join "`n"
    if ($result.ExitCode -ne 0 -or (Get-SigningProbeLog -Path $sessionLog) -cne $expectedLog) {
        throw "In-process packaging runs did not give the caller's PFX settings back (exit $($result.ExitCode)): $(Get-SigningProbeLog -Path $sessionLog)"
    }

    # (6) The packager's outermost finally, taken verbatim from its AST, runs
    # under Set-StrictMode -Version Latest and a caller's
    # $WarningPreference = 'Stop', which must not turn its cleanup warnings
    # into the error, after the packaging work stops. An Artifact Signing
    # config has no Certificate key, so the finally must read only its
    # resource record. Offline stand-in: a real config needs the pinned
    # Artifact Signing client from nuget.org. Each cleanup step must run
    # whichever earlier one fails (the root removal, the last step; the
    # certificate disposal, the second), a cleanup failure must not hide the
    # packaging error, and must fail a run that otherwise succeeded.
    $packagerAst = Get-ContractPowerShellAst -Content $windowsPackagerText -Context $windowsPackager
    $packagerTry = @($packagerAst.EndBlock.Statements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $_.Finally
    })
    $removeRootDefinitions = @(Get-TopLevelContractFunctions -Ast $packagerAst -Name 'Remove-ArtifactSigningTemporaryRoot')
    if ($packagerTry.Count -ne 1 -or $removeRootDefinitions.Count -ne 1) {
        throw 'package-windows.ps1 must have one top-level try/finally and one Remove-ArtifactSigningTemporaryRoot.'
    }
    # Exercise the actual branch offline. No token, network or signing key.
    $probeBranches = @($packagerTry[0].Body.Statements | Where-Object {
        $_ -is [Management.Automation.Language.IfStatementAst] -and
            $_.Clauses[0].Item1.Extent.Text -eq '$ProbeArtifactSigning'
    })
    if ($probeBranches.Count -ne 1) { throw 'Expected a single signing probe before packaging.' }
    & {
        $ProbeArtifactSigning = $true
        $signingPfxSettingsSet = @()
        $signingResources = @{ TemporaryRoot = $signingEnvProbeRoot }
        $target = Join-Path $signingEnvProbeRoot 'probe.ps1'
        $expectedPayload = [Text.Encoding]::UTF8.GetBytes("# noctty GitHub OIDC signing probe`r`n")
        $calls = [Collections.Generic.List[string]]::new()
        function Get-ArtifactSigningConfiguration { return @{ AccountName = 'offline' } }
        function Get-ArtifactSigningConfig { return @{ DlibPath = 'offline' } }
        function Invoke-SignFile($SigningConfig, $PathToSign) {
            if (-not [string]::Equals($PathToSign, $target, [StringComparison]::Ordinal) -or
                $SigningConfig.DlibPath -ne 'offline' -or
                -not [Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes($target), $expectedPayload)) {
                throw 'Unexpected probe payload.'
            }
            $calls.Add('sign')
        }
        function Assert-ValidSignature($PathToCheck, $SigningConfig) {
            if (-not [string]::Equals($PathToCheck, $target, [StringComparison]::Ordinal) -or
                $SigningConfig.DlibPath -ne 'offline') { throw 'Wrong verification target.' }
            $calls.Add('verify')
        }
        function Get-AuthenticodeSignature($LiteralPath) {
            $expectedPayload[2] = $expectedPayload[2] -bxor 1
            if (-not [string]::Equals($LiteralPath, $target, [StringComparison]::Ordinal) -or
                -not [Linq.Enumerable]::SequenceEqual[byte]([IO.File]::ReadAllBytes($target), $expectedPayload)) {
                throw 'Missing tamper control.'
            }
            $calls.Add('tamper')
            return @{ Status = 'HashMismatch' }
        }
        $branch = [scriptblock]::Create($probeBranches[0].Extent.Text + "`nthrow 'Fell through to packaging.'")
        & $branch 6> $null
        if (($calls -join ',') -cne 'sign,verify,tamper') { throw 'Unexpected signing probe sequence.' }
    }
    $packagerFinallyText = $packagerTry[0].Finally.Extent.Text
    if ($packagerFinallyText -match '\$signingConfig\b') {
        throw 'The packager''s outermost finally must not read the signing config, whose keys depend on the signing kind.'
    }
    $cleanupDriver = Join-Path $signingEnvProbeRoot 'outermost-finally.ps1'
    $cleanupDriverTemplate = @'
param([string] $Case)
$ErrorActionPreference = 'Stop'
$WarningPreference = 'Stop'
Set-StrictMode -Version Latest
__REMOVE_ROOT__
$signingPfxSettingNames = @('WINDOWS_CODESIGN_PFX_PATH', 'WINDOWS_CODESIGN_PFX_BASE64', 'WINDOWS_CODESIGN_PFX_PASSWORD')
$callerSigningPfxSettings = @{}
foreach ($name in $signingPfxSettingNames) { $callerSigningPfxSettings[$name] = [Environment]::GetEnvironmentVariable($name) }
$signingConfig = $null
$signingResources = @{ Certificate = $null; TemporaryPfxPath = $null; TemporaryRoot = $null }
$packagingCompleted = $false
$loadedCertificate = $null
$surfaced = 'none'
try {
    try {
        foreach ($name in $signingPfxSettingNames) { Remove-Item -LiteralPath "Env:$name" -ErrorAction Ignore }
        if ($Case -eq 'artifact') {
            # Get-ArtifactSigningConfig's shape: no Certificate key.
            $signingResources['TemporaryRoot'] = Join-Path ([IO.Path]::GetTempPath()) ('noctty-artifact-signing-' + [Guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($signingResources['TemporaryRoot'])
            $signingConfig = @{ DlibPath = 'stand-in.dll'; MetadataPath = 'stand-in.json'; Label = 'Azure Artifact Signing (probe)' }
        } elseif ($Case -like 'dispose-*') {
            # The certificate disposal, the second step, fails; a PFX file and
            # a root the removal accepts are left for the steps after it.
            $failingCertificate = [pscustomobject]@{}
            $failingCertificate | Add-Member -MemberType ScriptMethod -Name Dispose -Value { throw 'probe certificate disposal failed' }
            $signingResources['Certificate'] = $failingCertificate
            $signingConfig = @{ Certificate = $failingCertificate }
            $signingResources['TemporaryPfxPath'] = Join-Path ([IO.Path]::GetTempPath()) ('noctty-signing-' + [Guid]::NewGuid().ToString('N') + '.pfx')
            [IO.File]::WriteAllText($signingResources['TemporaryPfxPath'], 'stand-in')
            $signingResources['TemporaryRoot'] = Join-Path ([IO.Path]::GetTempPath()) ('noctty-artifact-signing-' + [Guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($signingResources['TemporaryRoot'])
        } else {
            # A PFX run whose Artifact Signing root holds a path the removal
            # refuses, so the last cleanup step fails.
            $key = [Security.Cryptography.RSA]::Create(2048)
            $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=noctty cleanup probe', $key, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $signingResources['Certificate'] = $request.CreateSelfSigned([DateTimeOffset]::UtcNow.AddDays(-1), [DateTimeOffset]::UtcNow.AddDays(1))
            $loadedCertificate = $signingResources['Certificate']
            $signingConfig = @{ Certificate = $signingResources['Certificate'] }
            $signingResources['TemporaryPfxPath'] = Join-Path ([IO.Path]::GetTempPath()) ('noctty-signing-' + [Guid]::NewGuid().ToString('N') + '.pfx')
            [IO.File]::WriteAllText($signingResources['TemporaryPfxPath'], 'stand-in')
            $signingResources['TemporaryRoot'] = Join-Path ([IO.Path]::GetTempPath()) 'not-an-artifact-signing-root'
            [void][IO.Directory]::CreateDirectory($signingResources['TemporaryRoot'])
        }
        if ($Case -notlike '*completed') { throw 'original packaging failure' }
        $packagingCompleted = $true
    }
    finally __FINALLY__
}
catch {
    $message = $_.Exception.Message
    $surfaced = if ($message -ceq 'original packaging failure') { 'original' } elseif ($message.StartsWith('Refusing to remove an unexpected Artifact Signing temporary path', [StringComparison]::Ordinal)) { 'cleanup-root' } elseif ($message.Contains('probe certificate disposal failed')) { 'cleanup-certificate' } else { 'other ' + $_.Exception.GetType().Name }
}
"result surfaced=$surfaced"
"result root=$(if (Test-Path -LiteralPath $signingResources['TemporaryRoot']) { 'left' } else { 'deleted' })"
"result pfx=$(if ($null -eq $signingResources['TemporaryPfxPath']) { 'none' } elseif (Test-Path -LiteralPath $signingResources['TemporaryPfxPath']) { 'left' } else { 'deleted' })"
"result certificate=$(if ($null -eq $loadedCertificate) { 'none' } elseif ($loadedCertificate.Handle -eq [IntPtr]::Zero) { 'disposed' } else { 'live' })"
foreach ($name in $signingPfxSettingNames) {
    $now = [Environment]::GetEnvironmentVariable($name)
    $state = if ($null -eq $now -and $null -eq $callerSigningPfxSettings[$name]) { 'absent' } elseif ($null -eq $now) { 'lost' } elseif ($now -ceq $callerSigningPfxSettings[$name]) { 'same' } else { 'changed' }
    "result $name=$state"
}
'@
    [IO.File]::WriteAllText($cleanupDriver, $cleanupDriverTemplate.
        Replace('__REMOVE_ROOT__', $removeRootDefinitions[0].Extent.Text).
        Replace('__FINALLY__', $packagerFinallyText))
    $cleanupCases = [ordered]@{
        artifact = @{ surfaced = 'original'; root = 'deleted'; pfx = 'none'; certificate = 'none'; warning = $null }
        failed = @{ surfaced = 'original'; root = 'left'; pfx = 'deleted'; certificate = 'disposed'; warning = 'Refusing to remove' }
        completed = @{ surfaced = 'cleanup-root'; root = 'left'; pfx = 'deleted'; certificate = 'disposed'; warning = 'Refusing to remove' }
        'dispose-failed' = @{ surfaced = 'original'; root = 'deleted'; pfx = 'deleted'; certificate = 'none'; warning = 'probe certificate disposal failed' }
        'dispose-completed' = @{ surfaced = 'cleanup-certificate'; root = 'deleted'; pfx = 'deleted'; certificate = 'none'; warning = 'probe certificate disposal failed' }
    }
    foreach ($cleanupCase in $cleanupCases.GetEnumerator()) {
        $cleanupTemp = Join-Path $signingEnvProbeRoot ('cleanup-' + $cleanupCase.Key)
        [void][IO.Directory]::CreateDirectory($cleanupTemp)
        $result = Invoke-SigningEnvironmentProbe -Arguments @('-File', $cleanupDriver, '-Case', $cleanupCase.Key) -Environment @{
            TEMP = $cleanupTemp
            TMP = $cleanupTemp
            WINDOWS_CODESIGN_PFX_BASE64 = 'probe-value-not-a-secret'
            WINDOWS_CODESIGN_PFX_PASSWORD = 'probe-value-not-a-secret'
        }
        $reported = @{}
        foreach ($line in @($result.Text -split "`n")) {
            if ($line -match '^result (?<key>[A-Za-z0-9_]+)=(?<value>.*)$') { $reported[$Matches['key']] = $Matches['value'].Trim() }
        }
        $expected = $cleanupCase.Value
        $wrong = @(foreach ($key in @('surfaced', 'root', 'pfx', 'certificate')) {
            if ($reported[$key] -cne $expected[$key]) { "$key=$($reported[$key])" }
        })
        $wrong += @(
            if ($reported['WINDOWS_CODESIGN_PFX_PATH'] -cne 'absent') { 'PATH setting' }
            if ($reported['WINDOWS_CODESIGN_PFX_BASE64'] -cne 'same') { 'BASE64 setting' }
            if ($reported['WINDOWS_CODESIGN_PFX_PASSWORD'] -cne 'same') { 'PASSWORD setting' }
            if ($null -eq $expected.warning) {
                if ($result.Text -match 'Packaging cleanup failed') { 'cleanup warning' }
            }
            elseif ($result.Text -notmatch ('Packaging cleanup failed: [^\n]*' + [regex]::Escape($expected.warning))) { 'cleanup warning' }
        )
        if ($wrong.Count -ne 0) {
            throw "The packager's outermost finally misbehaved under strict mode for the $($cleanupCase.Key) case: $($wrong -join ', ')"
        }
    }

    # (7) The packager runs with &, and dot-sourced from inside a function,
    # where $script: would name the caller's script scope. Either way the
    # outermost finally must dispose the certificate and delete the
    # temporary PFX and Artifact Signing root that signing acquired. Offline
    # stand-ins: an in-memory certificate replaces the PFX load, so no key
    # reaches the user profile, and has another issuer, so
    # WINDOWS_CODESIGN_TRUST_SELF_SIGNED=true throws just after the load;
    # Artifact Signing gets a signtool stand-in (it never runs) and a
    # download that fails. (8) The removal of
    # the root then fails too: the download error must surface, after one
    # removal attempt. The driver's $WarningPreference = 'Stop' reaches the
    # packager's cleanup warning.
    $certificateLoadPattern = '\[System\.Security\.Cryptography\.X509Certificates\.X509Certificate2\]::new\(\s*\$resolvedPfxPath,\s*\$signingPfxPassword,\s*\[System\.Security\.Cryptography\.X509Certificates\.X509KeyStorageFlags\]::Exportable\s*\)'
    if ([regex]::Matches($signingEnvPackagerText, $certificateLoadPattern).Count -ne 1) {
        throw 'package-windows.ps1 must load the PFX certificate in one place, for probe (7) to stand in for it.'
    }
    $scopePackager = Join-Path $signingEnvRepo 'scripts\package-windows-scope-probe.ps1'
    [IO.File]::WriteAllText($scopePackager, [regex]::Replace($signingEnvPackagerText, $certificateLoadPattern, '(New-ProbeSigningCertificate)'))
    $scopeDriver = Join-Path $signingEnvProbeRoot 'invocation-scope.ps1'
    [IO.File]::WriteAllText($scopeDriver, @'
param([string] $Packager, [string] $Invocation)
$ErrorActionPreference = 'Stop'
$WarningPreference = 'Stop'
$global:probeCertificates = [System.Collections.Generic.List[object]]::new()
$global:probeRootRemovals = 0
function global:New-ProbeSigningCertificate {
    $key = [Security.Cryptography.RSA]::Create(2048)
    try {
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=noctty scope probe', $key, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $certificate = $request.Create(
            [Security.Cryptography.X509Certificates.X500DistinguishedName]::new('CN=noctty scope probe issuer'),
            [Security.Cryptography.X509Certificates.X509SignatureGenerator]::CreateForRSA($key, [Security.Cryptography.RSASignaturePadding]::Pkcs1),
            [DateTimeOffset]::UtcNow.AddDays(-1),
            [DateTimeOffset]::UtcNow.AddDays(1),
            [byte[]](1, 2, 3, 4))
    }
    finally { $key.Dispose() }
    $global:probeCertificates.Add($certificate)
    return $certificate
}
function global:Invoke-WebRequest { throw 'probe download stand-in failed' }
function global:Remove-Item {
    [CmdletBinding(SupportsShouldProcess)]
    param([string[]] $Path, [string[]] $LiteralPath, [switch] $Recurse, [switch] $Force)
    if (@(@($LiteralPath) + @($Path) | Where-Object { $_ -and [IO.Path]::GetFileName($_) -like 'noctty-artifact-signing-*' }).Count -ne 0) {
        $global:probeRootRemovals++
        if ($env:NOCTTY_PROBE_ROOT_REMOVAL -eq 'fail') { throw 'probe root removal stand-in failed' }
    }
    Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
}
function Invoke-DotSourcedPackager {
    . $Packager -Version 9.8.7 -Architecture x64 -SkipBuild
}
try {
    if ($Invocation -eq 'dot') { Invoke-DotSourcedPackager } else { & $Packager -Version 9.8.7 -Architecture x64 -SkipBuild }
    $surfaced = 'none'
}
catch {
    $message = $_.Exception.Message
    $surfaced = if ($message.StartsWith('WINDOWS_CODESIGN_TRUST_SELF_SIGNED=true is only supported', [StringComparison]::Ordinal)) { 'mismatch' } elseif ($message -ceq 'probe download stand-in failed') { 'download' } elseif ($message -ceq 'probe root removal stand-in failed') { 'removal' } else { 'other ' + $_.Exception.GetType().Name }
}
"result surfaced=$surfaced"
"result certificates=$($global:probeCertificates.Count)"
"result live=$(@($global:probeCertificates | Where-Object { $_.Handle -ne [IntPtr]::Zero }).Count)"
"result removals=$global:probeRootRemovals"
'@)
    # The signtool stand-in is a copy of where.exe in the probe's scratch
    # folder. The packager accepts a signtool by its PE machine (x64) and file
    # version (at least $artifactSigningMinimumSignToolVersion), not by its
    # name, and where.exe carries its host's machine and build (a Windows 10
    # build is below that minimum), so the copy gets x64 and that minimum
    # version, and passes on every supported Windows build and architecture.
    # It is also marked a DLL (IMAGE_FILE_DLL) and named .dll, so Windows
    # refuses to start it (CreateProcess fails with ERROR_BAD_EXE_FORMAT).
    $minimumSignToolMatch = [regex]::Match($signingEnvPackagerText, '(?m)^\$artifactSigningMinimumSignToolVersion = \[version\]"(?<version>[0-9.]+)"\r?$')
    if (-not $minimumSignToolMatch.Success) {
        throw 'package-windows.ps1 must declare $artifactSigningMinimumSignToolVersion, which probe (7)''s signtool stand-in has to meet.'
    }
    $minimumSignToolVersion = [version]$minimumSignToolMatch.Groups['version'].Value
    $scopeSignToolBytes = [IO.File]::ReadAllBytes((Join-Path ([Environment]::SystemDirectory) 'where.exe'))
    # The COFF header follows the PE signature: Machine at +4,
    # Characteristics at +22.
    $peHeaderAt = [BitConverter]::ToInt32($scopeSignToolBytes, 0x3C)
    [BitConverter]::GetBytes([uint16]0x8664).CopyTo($scopeSignToolBytes, $peHeaderAt + 4)
    [BitConverter]::GetBytes([uint16]([BitConverter]::ToUInt16($scopeSignToolBytes, $peHeaderAt + 22) -bor 0x2000)).CopyTo($scopeSignToolBytes, $peHeaderAt + 22)
    # VS_FIXEDFILEINFO starts with 0xFEEF04BD; dwFileVersionMS and
    # dwFileVersionLS follow dwStrucVersion.
    $scopeSignToolText = [Text.Encoding]::Latin1.GetString($scopeSignToolBytes)
    $fixedFileInfoSignature = [Text.Encoding]::Latin1.GetString([byte[]](0xBD, 0x04, 0xEF, 0xFE))
    $fixedFileInfoAt = $scopeSignToolText.IndexOf($fixedFileInfoSignature, [StringComparison]::Ordinal)
    if ($fixedFileInfoAt -lt 0 -or $fixedFileInfoAt -ne $scopeSignToolText.LastIndexOf($fixedFileInfoSignature, [StringComparison]::Ordinal)) {
        throw 'Probe (7) needs where.exe to carry one VS_FIXEDFILEINFO, to make its signtool stand-in.'
    }
    # Each part is a 16-bit word; an absent one (-1) counts as 0.
    $versionWords = @(foreach ($part in @($minimumSignToolVersion.Major, $minimumSignToolVersion.Minor, $minimumSignToolVersion.Build, $minimumSignToolVersion.Revision)) {
        [uint32][Math]::Max(0, $part)
    })
    if (@($versionWords | Where-Object { $_ -gt 0xFFFF }).Count -ne 0) {
        throw "Probe (7)'s signtool stand-in cannot carry version $($minimumSignToolVersion): each part must fit in 16 bits."
    }
    [BitConverter]::GetBytes([uint32]($versionWords[0] * 0x10000 + $versionWords[1])).CopyTo($scopeSignToolBytes, $fixedFileInfoAt + 8)
    [BitConverter]::GetBytes([uint32]($versionWords[2] * 0x10000 + $versionWords[3])).CopyTo($scopeSignToolBytes, $fixedFileInfoAt + 12)
    $scopeSignTool = Join-Path $signingEnvBin 'signtool-version-stand-in.dll'
    [IO.File]::WriteAllBytes($scopeSignTool, $scopeSignToolBytes)
    $scopeArtifactEnvironment = @{
        ARTIFACT_SIGNING_ENDPOINT = 'https://eus.codesigning.azure.net'
        ARTIFACT_SIGNING_ACCOUNT_NAME = 'nocttyprobe'
        ARTIFACT_SIGNING_CERTIFICATE_PROFILE_NAME = 'nocttyprobeprofile'
        ARTIFACT_SIGNING_TENANT_ID = '00000000-0000-0000-0000-000000000001'
        ARTIFACT_SIGNING_CLIENT_ID = '00000000-0000-0000-0000-000000000002'
        WINDOWS_CODESIGN_SIGNTOOL_PATH = $scopeSignTool
    }
    $scopeCases = [ordered]@{
        pfx = @{
            Environment = @{
                WINDOWS_CODESIGN_PFX_BASE64 = 'cHJvYmU='
                WINDOWS_CODESIGN_PFX_PASSWORD = 'probe-password-not-a-secret'
                WINDOWS_CODESIGN_TRUST_SELF_SIGNED = 'true'
                WINDOWS_CODESIGN_SIGNTOOL_PATH = $signingEnvSignTool
            }
            surfaced = 'mismatch'; certificates = '1'; removals = '0'; roots = 0; warning = $null
        }
        artifact = @{
            Environment = $scopeArtifactEnvironment
            surfaced = 'download'; certificates = '0'; removals = '1'; roots = 0; warning = $null
        }
        'artifact, removal fails' = @{
            Environment = $scopeArtifactEnvironment + @{ NOCTTY_PROBE_ROOT_REMOVAL = 'fail' }
            surfaced = 'download'; certificates = '0'; removals = '1'; roots = 1; warning = 'probe root removal stand-in failed'
        }
    }
    foreach ($invocation in @('call', 'dot')) {
        foreach ($scopeCase in $scopeCases.GetEnumerator()) {
            $scopeTemp = Join-Path $signingEnvProbeRoot ('scope-' + [Guid]::NewGuid().ToString('N'))
            [void][IO.Directory]::CreateDirectory($scopeTemp)
            $result = Invoke-SigningEnvironmentProbe -Arguments @(
                '-File', $scopeDriver, '-Packager', $scopePackager, '-Invocation', $invocation
            ) -Environment (@{ TEMP = $scopeTemp; TMP = $scopeTemp } + $signingEnvZigCaches + $scopeCase.Value.Environment)
            $reported = @{}
            foreach ($line in @($result.Text -split "`n")) {
                if ($line -match '^result (?<key>[A-Za-z0-9_]+)=(?<value>.*)$') { $reported[$Matches['key']] = $Matches['value'].Trim() }
            }
            $expected = $scopeCase.Value
            $wrong = @(foreach ($key in @('surfaced', 'certificates', 'removals')) {
                if ($reported[$key] -cne $expected[$key]) { "$key=$($reported[$key])" }
            })
            $leftPfx = @(Get-ChildItem -LiteralPath $scopeTemp -Filter 'noctty-signing-*.pfx' -File -Force).Count
            $leftRoots = @(Get-ChildItem -LiteralPath $scopeTemp -Filter 'noctty-artifact-signing-*' -Directory -Force).Count
            $wrong += @(
                if ($reported['live'] -cne '0') { "live certificates=$($reported['live'])" }
                if ($leftPfx -ne 0) { "temporary PFX files left=$leftPfx" }
                if ($leftRoots -ne $expected.roots) { "Artifact Signing roots left=$leftRoots" }
                if ($null -eq $expected.warning) {
                    if ($result.Text -match 'Packaging cleanup failed') { 'cleanup warning' }
                }
                elseif ($result.Text -notmatch ('Packaging cleanup failed: [^\n]*' + [regex]::Escape($expected.warning))) { 'cleanup warning' }
            )
            if ($wrong.Count -ne 0) {
                throw "The packager, run with $(if ($invocation -eq 'dot') { 'a dot-source inside a function' } else { '&' }), misbehaved for the $($scopeCase.Key) case: $($wrong -join ', ')"
            }
        }
    }

    # (9) Packaging does not support WhatIf. Both scripts refuse it before
    # any side effect: an inherited $WhatIfPreference (in-process with &) and
    # a $PSDefaultParameterValues entry that gives cmdlets WhatIf or Confirm
    # with their own error, an explicit -WhatIf as a binding error; the
    # refusal also holds under a caller's $ErrorActionPreference =
    # 'SilentlyContinue' with no try/catch around the call, and a
    # $ConfirmPreference of Low or Medium is refused too (the other probes
    # run at High, the default, and pass). Nothing
    # changes: the existing build manifest stays, the Zig caches are not
    # created, no environment variable changes, no file lands in TEMP and no
    # child starts (zig.cmd would log).
    $whatIfDriver = Join-Path $signingEnvProbeRoot 'whatif-refusal.ps1'
    [IO.File]::WriteAllText($whatIfDriver, @'
param([string] $Script, [string] $Mode, [string] $Report)
$names = @('WINDOWS_CODESIGN_PFX_PATH', 'WINDOWS_CODESIGN_PFX_BASE64', 'WINDOWS_CODESIGN_PFX_PASSWORD', 'AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'AZURE_FEDERATED_TOKEN_FILE', 'ZIG_LOCAL_CACHE_DIR', 'ZIG_GLOBAL_CACHE_DIR')
$before = @{}
foreach ($name in $names) { $before[$name] = [Environment]::GetEnvironmentVariable($name) }
$arguments = @{ Version = '9.8.7'; Architecture = 'x64' }
if ($Mode -eq 'inherited-silently') {
    # No try, not even try/finally: any try makes the scripts' throw
    # terminating whatever their preference (measured), so a refusal set
    # before $ErrorActionPreference would pass. The refusal ends this driver
    # too, so the environment report is written when PowerShell exits.
    # A closure: the Exiting action gets no $Event.MessageData (measured).
    $writeReport = {
        $lines = foreach ($name in $names) {
            $now = [Environment]::GetEnvironmentVariable($name)
            "result $name=$(if ($null -eq $now -and $null -eq $before[$name]) { 'absent' } elseif ($null -eq $now) { 'lost' } elseif ($now -ceq $before[$name]) { 'same' } else { 'changed' })"
        }
        [IO.File]::WriteAllLines($Report, [string[]]@($lines))
    }.GetNewClosure()
    $null = Register-EngineEvent -SourceIdentifier PowerShell.Exiting -Action $writeReport
    $ErrorActionPreference = 'SilentlyContinue'
    $WhatIfPreference = $true
    & $Script @arguments
    $ErrorActionPreference = 'Continue'
    $WhatIfPreference = $false
    $kind = 'went on'
}
else { try {
    switch ($Mode) {
        'explicit' { & $Script @arguments -WhatIf }
        'inherited' { $WhatIfPreference = $true; & $Script @arguments }
        'default-whatif' { $PSDefaultParameterValues['*:WhatIf'] = $true; & $Script @arguments }
        'default-wildcard' { $PSDefaultParameterValues['*:WhatI*'] = $true; & $Script @arguments }
        'default-null' { $PSDefaultParameterValues['*:WhatIf'] = $null; & $Script @arguments }
        'default-confirm' { $PSDefaultParameterValues['Remove-Item:Confirm'] = $true; & $Script @arguments }
        'default-quoted' { $PSDefaultParameterValues['Set-Content:"WhatIf"'] = $true; & $Script @arguments }
        'default-spaced' { $PSDefaultParameterValues['Set-Content : WhatIf'] = $true; & $Script @arguments }
        'default-bracket' { $PSDefaultParameterValues['Set-Content:WhatI[f:]'] = $true; & $Script @arguments }
        'confirm-low' { $ConfirmPreference = 'Low'; & $Script @arguments }
        'confirm-medium' { $ConfirmPreference = 'Medium'; & $Script @arguments }
    }
    $kind = 'none'
}
catch {
    $message = $_.Exception.Message
    $kind = if ($message.StartsWith('Packaging does not support WhatIf;', [StringComparison]::Ordinal)) { 'refused-preference' } elseif ($message.StartsWith('Packaging does not support confirmation prompts;', [StringComparison]::Ordinal)) { 'refused-confirm' } elseif ($message.StartsWith('Packaging does not support WhatIf or Confirm defaults;', [StringComparison]::Ordinal)) { 'refused-default' } elseif ($_.Exception -is [System.Management.Automation.ParameterBindingException] -and $message -match "'WhatIf'") { 'binding' } else { 'other ' + $_.Exception.GetType().Name }
} }
$WhatIfPreference = $false
$ConfirmPreference = 'High'
$PSDefaultParameterValues.Clear()
"result threw=$kind"
foreach ($name in $names) {
    $now = [Environment]::GetEnvironmentVariable($name)
    "result $name=$(if ($null -eq $now -and $null -eq $before[$name]) { 'absent' } elseif ($null -eq $now) { 'lost' } elseif ($now -ceq $before[$name]) { 'same' } else { 'changed' })"
}
'@)
    $whatIfScripts = [ordered]@{
        wrapper = Join-Path $signingEnvWrapperRepo 'scripts\build-package-windows.ps1'
        packager = $signingEnvPackager
    }
    $whatIfEnvironmentNames = @('WINDOWS_CODESIGN_PFX_PATH', 'WINDOWS_CODESIGN_PFX_BASE64', 'WINDOWS_CODESIGN_PFX_PASSWORD', 'AZURE_TENANT_ID', 'AZURE_CLIENT_ID', 'AZURE_FEDERATED_TOKEN_FILE', 'ZIG_LOCAL_CACHE_DIR', 'ZIG_GLOBAL_CACHE_DIR')
    foreach ($whatIfScript in $whatIfScripts.GetEnumerator()) {
        $whatIfManifest = Join-Path (Split-Path -Parent (Split-Path -Parent $whatIfScript.Value)) 'zig-out\bin\noctty-build-capabilities.json'
        foreach ($mode in @('inherited', 'inherited-silently', 'default-whatif', 'default-wildcard', 'default-null', 'default-confirm', 'default-quoted', 'default-spaced', 'default-bracket', 'confirm-low', 'confirm-medium', 'explicit')) {
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $whatIfManifest))
            [IO.File]::WriteAllText($whatIfManifest, 'probe manifest')
            $whatIfRoot = Join-Path $signingEnvProbeRoot ('whatif-' + [Guid]::NewGuid().ToString('N'))
            $whatIfTemp = Join-Path $whatIfRoot 'temp'
            [void][IO.Directory]::CreateDirectory($whatIfTemp)
            $whatIfLog = Join-Path $whatIfRoot 'children.log'
            $whatIfReport = Join-Path $whatIfRoot 'environment.txt'
            # Blank PATH and BASE64 keep signing off, so a packager that went
            # on would reach zig build.
            $result = Invoke-SigningEnvironmentProbe -Arguments @(
                '-File', $whatIfDriver, '-Script', $whatIfScript.Value, '-Mode', $mode, '-Report', $whatIfReport
            ) -Environment @{
                TEMP = $whatIfTemp
                TMP = $whatIfTemp
                PATH = $signingEnvBin + [IO.Path]::PathSeparator + $env:PATH
                FAKE_CHILD_LOG = $whatIfLog
                FAKE_ZIG_EXIT = '1'
                NOCTTY_SIGNING_PROBE_CANARY = 'set'
                ZIG_LOCAL_CACHE_DIR = Join-Path $whatIfRoot 'zig-local'
                ZIG_GLOBAL_CACHE_DIR = Join-Path $whatIfRoot 'zig-global'
                WINDOWS_CODESIGN_PFX_PATH = ' '
                WINDOWS_CODESIGN_PFX_BASE64 = ' '
                WINDOWS_CODESIGN_PFX_PASSWORD = 'probe-password-not-a-secret'
                AZURE_TENANT_ID = '00000000-0000-0000-0000-000000000001'
                AZURE_CLIENT_ID = '00000000-0000-0000-0000-000000000002'
                AZURE_FEDERATED_TOKEN_FILE = Join-Path $whatIfRoot 'caller-token.jwt'
            }
            $reported = @{}
            foreach ($line in @($result.Text -split "`n")) {
                if ($line -match '^result (?<key>[A-Za-z0-9_]+)=(?<value>.*)$') { $reported[$Matches['key']] = $Matches['value'].Trim() }
            }
            $expectedThrow = switch -Wildcard ($mode) { 'inherited' { 'refused-preference' } 'explicit' { 'binding' } 'confirm-*' { 'refused-confirm' } default { 'refused-default' } }
            $wrong = @(
                if ($mode -eq 'inherited-silently') {
                    if ($result.Text -notmatch 'Packaging does not support WhatIf;') { 'no refusal' }
                    if ($reported.Count -ne 0) { 'the driver went on' }
                    $exitReport = @{}
                    foreach ($line in @(if (Test-Path -LiteralPath $whatIfReport -PathType Leaf) { [IO.File]::ReadAllLines($whatIfReport) })) {
                        if ($line -match '^result (?<key>[A-Za-z0-9_]+)=(?<value>.*)$') { $exitReport[$Matches['key']] = $Matches['value'].Trim() }
                    }
                    foreach ($name in $whatIfEnvironmentNames) {
                        if ($exitReport[$name] -cne 'same') { "$name=$($exitReport[$name])" }
                    }
                }
                else {
                    if ($reported['threw'] -cne $expectedThrow) { "threw=$($reported['threw'])" }
                    foreach ($name in $whatIfEnvironmentNames) {
                        if ($reported[$name] -cne 'same') { "$name=$($reported[$name])" }
                    }
                }
                if (-not (Test-Path -LiteralPath $whatIfManifest -PathType Leaf) -or [IO.File]::ReadAllText($whatIfManifest) -cne 'probe manifest') { 'build manifest changed' }
                foreach ($cache in @('zig-local', 'zig-global')) {
                    if (Test-Path -LiteralPath (Join-Path $whatIfRoot $cache)) { "$cache created" }
                }
                if (@(Get-ChildItem -LiteralPath $whatIfTemp -Force).Count -ne 0) { 'TEMP written' }
                if ((Get-SigningProbeLog -Path $whatIfLog) -cne '') { 'a child started' }
                if ($result.Text -match 'What if:') { 'a What if: line' }
            )
            if ($wrong.Count -ne 0) {
                throw "$($whatIfScript.Key) did not refuse WhatIf ($mode) before any side effect: $($wrong -join ', ')"
            }
        }
    }

    # (4) A gh without attestation verify fails the published verifier inside
    # and outside GitHub Actions. The shim is a function, which shadows gh.
    $ghShim = Join-Path $signingEnvProbeRoot 'verify-with-gh-shim.ps1'
    [IO.File]::WriteAllText($ghShim, ((@(
        'param([string] $Verifier)',
        'function global:gh {',
        '    switch ($args[0]) {',
        '        ''--version'' { $global:LASTEXITCODE = 0; return ''gh version 2.100.0 (2026-01-01)'' }',
        '        ''release'' { $global:LASTEXITCODE = 0; return ''{"tagName":"v1.3.139","isDraft":false,"isPrerelease":false,"assets":[]}'' }',
        '        default { $global:LASTEXITCODE = 1 }',
        '    }',
        '}',
        '& $Verifier -Version 1.3.139'
    ) -join "`n") + "`n"))
    foreach ($actions in @($null, 'true')) {
        $result = Invoke-SigningEnvironmentProbe `
            -Arguments @('-File', $ghShim, '-Verifier', $publishedReleaseVerifier) `
            -Environment @{ GITHUB_ACTIONS = $actions }
        if ($result.ExitCode -eq 0 -or
            $result.Text -notmatch 'Cannot verify build provenance attestations' -or
            $result.Text -match 'asset set mismatch|Published release verification: PASS') {
            throw "The published verifier went on without gh attestation verify (GITHUB_ACTIONS=$actions, exit $($result.ExitCode)): $($result.Text)"
        }
    }
}
finally {
    $resolvedProbeRoot = [IO.Path]::GetFullPath($signingEnvProbeRoot)
    if ([IO.Directory]::Exists($resolvedProbeRoot) -and
        [IO.Path]::GetDirectoryName($resolvedProbeRoot) -eq
            [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar) -and
        [IO.Path]::GetFileName($resolvedProbeRoot) -like 'noctty-signing-env-contract-*') {
        [IO.Directory]::Delete($resolvedProbeRoot, $true)
    }
}
Assert-SigningProbeEnvironmentRestored -Before $signingProbeEnvironmentBefore -Context 'The signing-environment probes'
