$releasePreflightInvocationStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Release preflight' `
    -Source $releaseWorkflow
$readinessPreflightInvocationStep = Get-YamlStepBlock `
    -Content $readinessWorkflowText `
    -Name 'Validate release configuration' `
    -Source $readinessWorkflow
$releaseCheckoutStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Checkout code' `
    -Source $releaseWorkflow
$releaseX64PackageStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Build and package x64 release artifacts' `
    -Source $releaseWorkflow
$releaseArm64PackageStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Build and package ARM64 release artifacts' `
    -Source $releaseWorkflow
$releaseSubmitWingetStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Submit WinGet manifest update' `
    -Source $releaseWorkflow
$releasePublishScoopStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Publish Scoop manifest' `
    -Source $releaseWorkflow
$releasePreflightAction = Join-Path $repoRoot '.github\actions\release-preflight\action.yml'
$releasePreflightActionText = Get-Content -LiteralPath $releasePreflightAction -Raw
$normalizedReleasePreflightActionText = @(
    $releasePreflightActionText.TrimEnd() -split '\r?\n' |
        ForEach-Object { "  $_" }
) -join "`n"
$releasePreflightStep = Get-YamlStepBlock `
    -Content $normalizedReleasePreflightActionText `
    -Name 'Validate release configuration' `
    -Source $releasePreflightAction
$releaseTestRunGateStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Require successful Test workflow for release SHA' `
    -Source $releaseWorkflow
$releasePreflightActionSha256 =
    'df0d1ff83a0279bdea87435a84a07c5971d66e1cb4240a28081a97af8ae30c3b'
$releaseWorkflowSha256 =
    '7a8baca1e8f6056678afe2f855fb1aa461251ebf24cd36f69f37af4d6937fe98'
$readinessWorkflowSha256 =
    'bf1577cdad936c2b73ca7e20e20c07b4e184367dc6ec48afea87b78ee08019ba'
# Full-file pins deliberately make every workflow edit a semantic-review event,
# including triggers, permissions, inherited job metadata, and unprotected steps.
foreach ($workflow in @(
    [pscustomobject] @{
        Context = $releaseWorkflow
        Content = $releaseWorkflowText
    }
    [pscustomobject] @{
        Context = $readinessWorkflow
        Content = $readinessWorkflowText
    }
)) {
    $jobEnvironment = [regex]::Match(
        $workflow.Content,
        '(?ms)^    env:\s*\r?\n(?<body>.*?)^    steps:\s*$'
    )
    if (-not $jobEnvironment.Success -or
        $jobEnvironment.Groups['body'].Value -match
            '(?m)^      (?:SCOOP_BUCKET_TOKEN|WINGETCREATE_TOKEN|WINGET_CREATE_GITHUB_TOKEN|WINDOWS_CODESIGN_PFX_BASE64|WINDOWS_CODESIGN_PFX_PASSWORD):') {
        throw "Sensitive release credentials escaped into job-level env: $($workflow.Context)"
    }
}
$releaseCheckoutCredentialSetting =
    '          persist-credentials: false'
$releaseCheckoutWithBlock = [regex]::Match(
    (ConvertTo-CanonicalText -Text $releaseCheckoutStep),
    '(?ms)^        with:\s*\n(?<body>(?:^          .*?(?:\n|$))+)'
)
if (-not $releaseCheckoutWithBlock.Success -or
    @([regex]::Matches(
        $releaseCheckoutWithBlock.Groups['body'].Value,
        '(?m)^' + [regex]::Escape($releaseCheckoutCredentialSetting) + '$'
    )).Count -ne 1) {
    throw "Release checkout must disable persisted GitHub credentials: $releaseWorkflow"
}
# Recovery copies may exist in GitHub, but no ordinary workflow should
# receive them or be able to turn on the old trust exception.
foreach ($workflowFile in Get-ChildItem -LiteralPath (Join-Path $repoRoot '.github/workflows') -File -Filter '*.y*ml') {
    if ([IO.File]::ReadAllText($workflowFile.FullName) -match 'WINDOWS_CODESIGN_(?:PFX_|TRUST_SELF_SIGNED|MIN_VALIDITY_DAYS)') {
        throw "Legacy signing settings in a hosted workflow: $($workflowFile.Name)"
    }
}
foreach ($step in $releaseX64PackageStep, $releaseArm64PackageStep) {
    if ($step -notmatch '(?m)^          -RequireSigning\s*$') {
        throw 'Both release architectures must require signing.'
    }
}
$signingProbeWorkflow = Join-Path $repoRoot '.github/workflows/signing-probe.yml'
$protectedWorkflowSpecs = @(
    [pscustomobject]@{
        Context = $signingProbeWorkflow
        Content = Get-Content -LiteralPath $signingProbeWorkflow -Raw
        ExpectedSha256 = '143d39fbebe489c17e4b8a9c35566660854a4e100d2532e9ad57b8cbc80a8ec0'
    },
    [pscustomobject]@{
        Context = $releaseWorkflow
        Content = $releaseWorkflowText
        ExpectedSha256 = $releaseWorkflowSha256
    },
    [pscustomobject]@{
        Context = $readinessWorkflow
        Content = $readinessWorkflowText
        ExpectedSha256 = $readinessWorkflowSha256
    }
)
foreach ($spec in $protectedWorkflowSpecs) {
    if ((Get-CanonicalTextSha256 -Text $spec.Content) -cne
        $spec.ExpectedSha256) {
        throw "Protected workflow changed: $($spec.Context)"
    }
}
if ((Get-CanonicalTextSha256 -Text $releasePreflightActionText) -cne
    $releasePreflightActionSha256) {
    throw "Protected release preflight action changed: $releasePreflightAction"
}
Invoke-ContractTable -Contracts @(
    @{
        File = "$releaseWorkflow :: Require successful Test workflow for release SHA"
        Content = {
            $releaseTestRunGateStep
        }
        Pattern = '(?ms)gh run list.*?--workflow Test.*?--commit \$sha.*?--status success.*?--json databaseId,headSha,conclusion,status,event.*?\$_\.headSha -eq \$sha -and \$_\.status -eq "completed" -and \$_\.conclusion -eq "success" -and\s+\$_\.event -in @\("push", "schedule", "workflow_dispatch"\).*?has no completed successful full-matrix Test workflow run.*?foreach \(\$run in \$matching\).*?"flagship-portable-x64-\$\(\$run\.databaseId\)" -and -not \$_\.expired.*?\$testRun = \$run.*?if \(-not \$testRun\).*?Recovery: dispatch Test.*?"test_run_id=\$\(\$testRun\.databaseId\)"'
        Kind = 'Text'
        Description = 'release is gated on a completed successful full-matrix Test run of the exact SHA with an unexpired portable smoke artifact, and requires no interactive run'
    }
    @{
        File = "$releaseWorkflow :: Release preflight"
        Content = {
            $releasePreflightInvocationStep
        }
        Pattern = '(?ms)uses: \./\.github/actions/release-preflight.*?version: \$\{\{ steps\.meta\.outputs\.version \}\}.*?prerelease: \$\{\{ steps\.meta\.outputs\.prerelease \}\}.*?require-package-managers: "true".*?github-token: \$\{\{ github\.token \}\}.*?scoop-bucket-token: \$\{\{ secrets\.SCOOP_BUCKET_TOKEN \}\}.*?wingetcreate-token: \$\{\{ secrets\.WINGETCREATE_TOKEN \}\}'
        Kind = 'Text'
        Description = 'release workflow pins the shared preflight action and exact release inputs'
    }
    @{
        File = "$readinessWorkflow :: Validate release configuration"
        Content = {
            $readinessPreflightInvocationStep
        }
        Pattern = '(?ms)uses: \./\.github/actions/release-preflight.*?version: \$\{\{ inputs\.version \}\}.*?prerelease: "false".*?require-package-managers: \$\{\{ inputs\.require_package_managers \}\}.*?github-token: \$\{\{ github\.token \}\}.*?scoop-bucket-token: \$\{\{ secrets\.SCOOP_BUCKET_TOKEN \}\}.*?wingetcreate-token: \$\{\{ secrets\.WINGETCREATE_TOKEN \}\}'
        Kind = 'Text'
        Description = 'readiness workflow pins the shared preflight action and exact dispatch inputs'
    }
    @{
        File = "$releasePreflightAction :: Validate release configuration"
        Content = {
            $releasePreflightStep
        }
        Pattern = '(?ms)GH_TOKEN: \$\{\{ inputs\.github-token \}\}.*?SCOOP_BUCKET_TOKEN: \$\{\{ inputs\.scoop-bucket-token \}\}.*?WINGETCREATE_TOKEN: \$\{\{ inputs\.wingetcreate-token \}\}.*?^\s+RequireSigning = \$true\r?$.*?check-release-copy\.ps1 -ExpectedVersion.*?\r?\n\s+if \(\$LASTEXITCODE -ne 0\) \{ exit \$LASTEXITCODE \}.*?release-preflight\.ps1 @preflightArgs'
        Kind = 'Text'
        Description = 'shared preflight requires signing and propagates release-copy failures before exact release validation'
    }
    @{
        File = "$releaseWorkflow :: Verify published release copy and assets"
        Content = {
            (Get-YamlStepBlock -Content $releaseWorkflowText -Name 'Verify published release copy and assets' -Source $releaseWorkflow)
        }
        Pattern = '(?ms)env:\s+GH_TOKEN: \$\{\{ github\.token \}\}.*?CheckRemoteLatest -PassThru.*?\$copy\.Verified -ne \$true.*?verify-published-release\.ps1 -Version \$env:RELEASE_VERSION.*?-PassThru.*?\$verification\.Verified -ne \$true'
        Kind = 'Text'
        Description = 'post-publish remote verification authenticates gh and fails closed on copy and byte/signature checks'
    }
    @{
        File = "$releaseWorkflow :: Publish GitHub Release"
        Content = {
            (Get-YamlStepBlock -Content $releaseWorkflowText -Name 'Publish GitHub Release' -Source $releaseWorkflow)
        }
        Pattern = '(?ms)GH_REPO: \$\{\{ github\.repository \}\}.*?RELEASE_TAG: \$\{\{ steps\.meta\.outputs\.tag \}\}.*?RELEASE_PRERELEASE: \$\{\{ steps\.meta\.outputs\.prerelease \}\}.*?release-publish-github\.ps1.*?-Tag \$env:RELEASE_TAG.*?-Version \$env:RELEASE_VERSION.*?-Prerelease \$env:RELEASE_PRERELEASE'
        Kind = 'Text'
        Description = 'GitHub release publication passes exact metadata through environment-bound script parameters'
    }
)

$releaseAttestationStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Attest published release artifacts' `
    -Source $releaseWorkflow
$expectedAttestationSubjects = @(
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-x64/noctty-${{ steps.meta.outputs.version }}-windows-x64-setup.exe',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-x64/noctty-${{ steps.meta.outputs.version }}-windows-x64-portable.zip',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-x64/noctty-${{ steps.meta.outputs.version }}-windows-x64-portable.manifest.ps1',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-x64/noctty-${{ steps.meta.outputs.version }}-windows-x64-symbols.zip',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-x64/SHA256SUMS-windows-x64.txt',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-arm64/noctty-${{ steps.meta.outputs.version }}-windows-arm64-setup.exe',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-arm64/noctty-${{ steps.meta.outputs.version }}-windows-arm64-portable.zip',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-arm64/noctty-${{ steps.meta.outputs.version }}-windows-arm64-portable.manifest.ps1',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-arm64/noctty-${{ steps.meta.outputs.version }}-windows-arm64-symbols.zip',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-arm64/SHA256SUMS-windows-arm64.txt',
    'dist/artifacts/noctty-${{ steps.meta.outputs.version }}-windows-x64/SHA256SUMS.txt'
)
$attestationSubjectBlock = [regex]::Match(
    $releaseAttestationStep,
    '(?ms)^        with:\s*\r?\n          subject-path: \|\s*\r?\n(?<body>(?:^            .+\r?\n)+)'
)
if (-not $attestationSubjectBlock.Success) {
    throw 'Release attestation step must declare with.subject-path.'
}
$actualAttestationSubjects = @(
    $attestationSubjectBlock.Groups['body'].Value -split '\r?\n' |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
)
if ($actualAttestationSubjects.Count -ne 11 -or
    @($expectedAttestationSubjects | Where-Object { $_ -notin $actualAttestationSubjects }).Count -gt 0 -or
    @($actualAttestationSubjects | Where-Object { $_ -notin $expectedAttestationSubjects }).Count -gt 0 -or
    $releaseAttestationStep.Contains('noctty-icon.svg', [StringComparison]::Ordinal)) {
    throw 'Release attestation subjects must be exactly the eleven non-icon published assets.'
}
$releaseGithubPublisher = Join-Path $repoRoot 'scripts\release-publish-github.ps1'
$releaseGithubPublisherText = Get-Content -LiteralPath $releaseGithubPublisher -Raw
$releaseScoopPublisher = Join-Path $repoRoot 'scripts\release-publish-scoop.ps1'
$releaseScoopPublisherText = Get-Content -LiteralPath $releaseScoopPublisher -Raw
$releaseWingetSubmitter = Join-Path $repoRoot 'scripts\release-submit-winget.ps1'
$releaseWingetSubmitterText = Get-Content -LiteralPath $releaseWingetSubmitter -Raw
$releaseArtifactVerifier = Join-Path $repoRoot 'scripts\release-verify-artifacts.ps1'
$releaseArtifactVerifierText = Get-Content -LiteralPath $releaseArtifactVerifier -Raw
$releaseDefenderScanner = Join-Path $repoRoot 'scripts\release-scan-defender.ps1'
$releaseDefenderScannerText = Get-Content -LiteralPath $releaseDefenderScanner -Raw
$releaseCommon = Join-Path $repoRoot 'scripts\common.ps1'
$releaseCommonText = Get-Content -LiteralPath $releaseCommon -Raw
$protectedReleaseScriptSpecs = @(
    [pscustomobject] @{
        Context = $releaseCommon
        Content = $releaseCommonText
        ExpectedSha256 =
            'ba5a8fd8e7229b004777a280778a63e28d1b3c0867f87366eb6427cc51380973'
    }
    [pscustomobject] @{
        Context = $releaseDefenderScanner
        Content = $releaseDefenderScannerText
        ExpectedSha256 =
            'e6fc67dc4affd48c4d90e7f0a31fce6dd9512b79ec9aab102c2ece1605af883d'
    }
    [pscustomobject] @{
        Context = $releaseGithubPublisher
        Content = $releaseGithubPublisherText
        ExpectedSha256 =
            '164920dfc7f5bd657c20a8f9c2d6973ec8e496f540b133d917054c3dd465a4a9'
    }
    [pscustomobject] @{
        Context = $releaseScoopPublisher
        Content = $releaseScoopPublisherText
        ExpectedSha256 =
            '8864180c506a0736cc0da4ec80752a727dc35bb8b89f974db1269c8e3cb46d5c'
    }
    [pscustomobject] @{
        Context = $releaseWingetSubmitter
        Content = $releaseWingetSubmitterText
        ExpectedSha256 =
            '3986606c7db89b03c935a15d5791564a0777d2afd4854345a82ba291c5b7f9cb'
    }
)
foreach ($spec in $protectedReleaseScriptSpecs) {
    $canonicalScript = ConvertTo-CanonicalText -Text $spec.Content
    if ((Get-CanonicalTextSha256 -Text $canonicalScript) -cne
        $spec.ExpectedSha256) {
        throw "Protected release script changed: $($spec.Context)"
    }
}
$scoopCredentialHelperPush =
    "        & git @gitNetworkBoundArgs -c 'credential.helper=' -c 'credential.helper=!gh auth git-credential' push origin HEAD"
if ($releaseScoopPublisherText -match '(?i)x-access-token|git\s+remote\s+set-url' -or
    @([regex]::Matches(
        (ConvertTo-CanonicalText -Text $releaseScoopPublisherText),
        [regex]::Escape($scoopCredentialHelperPush)
    )).Count -ne 1 -or
    $releaseScoopPublisherText -notmatch
        '(?ms)GetRelativePath\(\s*\$RunnerTemp,\s*\$bucketDirectory\s*\).*?finally\s*\{\s*Remove-ValidatedScoopClone\s*\}') {
    throw 'Scoop publisher must use an ephemeral gh credential helper and finally-clean only its validated temp clone.'
}
if ($releaseScoopPublisherText -notmatch
        '(?ms)\$gitNetworkBoundArgs = @\(.*?''http\.lowSpeedLimit=1''.*?''http\.lowSpeedTime=60''.*?& git @gitNetworkBoundArgs @credentialHelperArgs @cloneArgs.*?& git @gitNetworkBoundArgs -c ''credential\.helper=''.*?push origin HEAD') {
    throw 'Scoop clone and push must both retain narrow Git low-speed transport bounds.'
}
if ($releaseScoopPublisherText -notmatch
        '(?ms)\$manifestRelativePath = if \(\[string\]::IsNullOrWhiteSpace\(\$ManifestPath\)\) \{\s*''bucket/noctty\.json''') {
    throw 'Scoop publisher must map absent, empty, and whitespace manifest configuration to the safe default.'
}
$scoopTokens = $null
$scoopParseErrors = $null
$scoopAst = [Management.Automation.Language.Parser]::ParseInput(
    $releaseScoopPublisherText,
    [ref] $scoopTokens,
    [ref] $scoopParseErrors
)
if ($scoopParseErrors.Count -ne 0) {
    throw "Scoop publisher does not parse: $releaseScoopPublisher"
}
$scoopCleanupFunctions = @($scoopAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -ceq 'Remove-ValidatedScoopClone'
}, $true))
if ($scoopCleanupFunctions.Count -ne 1 -or
    $scoopCleanupFunctions[0].Extent.Text -notmatch
        '(?ms)Get-Item -LiteralPath \$bucketDirectory -Force -ErrorAction Stop.*?-not \$cloneItem\.PSIsContainer.*?FileAttributes\]::ReparsePoint.*?Remove-Item -LiteralPath \$bucketDirectory -Recurse -Force' -or
    @([regex]::Matches(
        $releaseScoopPublisherText,
        '(?m)^\s*Remove-ValidatedScoopClone\s*$'
    )).Count -ne 2 -or
    @([regex]::Matches(
        $releaseScoopPublisherText,
        'Remove-Item -LiteralPath \$bucketDirectory -Recurse -Force'
    )).Count -ne 1) {
    throw 'Scoop clone cleanup must be factored through one directory/reparse-refusing function at both cleanup sites.'
}
$scoopCleanupProbeRoot = Join-Path `
    ([IO.Path]::GetTempPath()) `
    ('noctty-scoop-cleanup-contract-' + [guid]::NewGuid().ToString('N'))
$scoopCleanupArtifactRoot = Join-Path $scoopCleanupProbeRoot 'artifacts'
$scoopCleanupMetadataDirectory = Join-Path `
    $scoopCleanupArtifactRoot `
    'noctty-1.3.999-windows-x64\package-managers'
$scoopCleanupManifestSource = Join-Path `
    $scoopCleanupProbeRoot `
    'noctty.json'
$scoopCleanupClonePath = Join-Path `
    $scoopCleanupProbeRoot `
    'noctty-scoop-bucket'
$previousScoopCleanupToken = $env:GH_TOKEN
try {
    [void] (New-Item `
        -ItemType Directory `
        -Path $scoopCleanupMetadataDirectory `
        -Force)
    Set-Content -LiteralPath $scoopCleanupManifestSource -Value '{}'
    @{
        scoop = @{
            manifestPath = $scoopCleanupManifestSource
        }
    } |
        ConvertTo-Json -Depth 3 |
        Set-Content -LiteralPath (
            Join-Path $scoopCleanupMetadataDirectory 'metadata.json'
        )
    Set-Content -LiteralPath $scoopCleanupClonePath -Value 'must survive'
    $env:GH_TOKEN = 'noctty-cleanup-contract-token'
    function git {
        throw 'Scoop cleanup contract unexpectedly reached git.'
    }
    $cleanupRejected = $false
    try {
        & $releaseScoopPublisher `
            -Version 1.3.999 `
            -BucketRepository 'owner/repository' `
            -ArtifactRoot $scoopCleanupArtifactRoot `
            -RunnerTemp $scoopCleanupProbeRoot `
            -ManifestPath 'bucket/noctty.json' 6> $null
    }
    catch {
        if ($_.Exception.Message -notmatch
            'Scoop clone path is not a directory') {
            throw "Scoop cleanup refusal probe returned the wrong failure: $($_.Exception.Message)"
        }
        $cleanupRejected = $true
    }
    if (-not $cleanupRejected -or
        -not (Test-Path -LiteralPath $scoopCleanupClonePath -PathType Leaf)) {
        throw 'Scoop cleanup refusal probe deleted or accepted a non-directory clone path.'
    }
}
finally {
    $env:GH_TOKEN = $previousScoopCleanupToken
    Remove-Item Function:\git -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $scoopCleanupClonePath -PathType Leaf) {
        Remove-Item -LiteralPath $scoopCleanupClonePath -Force
    }
    if (Test-Path -LiteralPath $scoopCleanupProbeRoot) {
        $cleanupProbeItem = Get-Item `
            -LiteralPath $scoopCleanupProbeRoot `
            -Force
        if (-not $cleanupProbeItem.PSIsContainer -or
            ($cleanupProbeItem.Attributes -band
                [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw 'Scoop cleanup contract temp root became unsafe to remove.'
        }
        Remove-Item `
            -LiteralPath $scoopCleanupProbeRoot `
            -Recurse `
            -Force
    }
}
$scoopManifestValidationIndex = $releaseScoopPublisherText.IndexOf(
    '[System.IO.Path]::IsPathRooted($manifestRelativePath)',
    [StringComparison]::Ordinal
)
$scoopManifestNormalizationIndex = $releaseScoopPublisherText.IndexOf(
    '$destinationManifestPath = [System.IO.Path]::GetFullPath(',
    [StringComparison]::Ordinal
)
$scoopManifestContainmentIndex = $releaseScoopPublisherText.IndexOf(
    '$destinationManifestPath.StartsWith(',
    [StringComparison]::Ordinal
)
$scoopManifestReparseIndex = $releaseScoopPublisherText.IndexOf(
    '[System.IO.FileAttributes]::ReparsePoint',
    [StringComparison]::Ordinal
)
$scoopManifestCreateIndex = $releaseScoopPublisherText.IndexOf(
    'New-Item -ItemType Directory -Path $destinationManifestDirectory',
    [StringComparison]::Ordinal
)
$scoopManifestCopyIndex = $releaseScoopPublisherText.IndexOf(
    'Copy-Item -LiteralPath $sourceManifest',
    [StringComparison]::Ordinal
)
$scoopManifestAddIndex = $releaseScoopPublisherText.IndexOf(
    '& git add -- $manifestRelativePath',
    [StringComparison]::Ordinal
)
if ($releaseScoopPublisherText -notmatch
        '(?ms)\$manifestPathSegments.*?-ceq ''\.\.''.*?Scoop manifest path must not contain parent traversal' -or
    $scoopManifestValidationIndex -lt 0 -or
    $scoopManifestNormalizationIndex -le $scoopManifestValidationIndex -or
    $scoopManifestContainmentIndex -le $scoopManifestNormalizationIndex -or
    $scoopManifestReparseIndex -le $scoopManifestContainmentIndex -or
    $scoopManifestCreateIndex -le $scoopManifestReparseIndex -or
    $scoopManifestCopyIndex -le $scoopManifestCreateIndex -or
    $scoopManifestAddIndex -le $scoopManifestCopyIndex) {
    throw 'Scoop manifest destination must be normalized, clone-confined, and reparse-checked before write or git add.'
}
$scoopManifestPathProbeRoot = Join-Path `
    ([IO.Path]::GetTempPath()) `
    'noctty-scoop-manifest-path-contract'
$invalidScoopManifestPaths = @(
    [pscustomobject] @{
        Label = 'rooted path'
        Value = Join-Path $scoopManifestPathProbeRoot 'outside.json'
    }
    [pscustomobject] @{
        Label = 'parent traversal'
        Value = '..\outside.json'
    }
    [pscustomobject] @{
        Label = 'nested parent traversal'
        Value = 'bucket\..\outside.json'
    }
    [pscustomobject] @{
        Label = 'forward-slash parent traversal'
        Value = 'bucket/../../outside.json'
    }
    [pscustomobject] @{
        Label = 'directory-like path'
        Value = 'bucket\'
    }
)
$previousScoopProbeToken = $env:GH_TOKEN
try {
    $env:GH_TOKEN = 'noctty-contract-probe-token'
    foreach ($case in $invalidScoopManifestPaths) {
        $rejected = $false
        try {
            & $releaseScoopPublisher `
                -Version 1.3.999 `
                -BucketRepository 'owner/repository' `
                -ManifestPath $case.Value `
                -RunnerTemp $scoopManifestPathProbeRoot `
                -WhatIf 6> $null
        }
        catch {
            if ($_.Exception.Message -notmatch 'Scoop manifest path') {
                throw "Scoop manifest path probe returned the wrong failure: $($case.Label) :: $($_.Exception.Message)"
            }
            $rejected = $true
        }
        if (-not $rejected) {
            throw "Scoop manifest path probe accepted $($case.Label)."
        }
    }
    foreach ($defaultPath in @('', '   ')) {
        & $releaseScoopPublisher `
            -Version 1.3.999 `
            -BucketRepository 'owner/repository' `
            -ManifestPath $defaultPath `
            -RunnerTemp $scoopManifestPathProbeRoot `
            -WhatIf 6> $null
    }
    & $releaseScoopPublisher `
        -Version 1.3.999 `
        -BucketRepository 'owner/repository' `
        -RunnerTemp $scoopManifestPathProbeRoot `
        -WhatIf 6> $null
    & $releaseScoopPublisher `
        -Version 1.3.999 `
        -BucketRepository 'owner/repository' `
        -ManifestPath 'bucket\.\noctty.json' `
        -RunnerTemp $scoopManifestPathProbeRoot `
        -WhatIf 6> $null
}
finally {
    $env:GH_TOKEN = $previousScoopProbeToken
}
$checksumMembershipGuard =
    '$checksumEntries.Count -ne $expectedChecksumNames.Count'
$checksumMembershipIndex = $releaseArtifactVerifierText.IndexOf(
    $checksumMembershipGuard,
    [StringComparison]::Ordinal
)
$checksumHashLoopIndex = $releaseArtifactVerifierText.IndexOf(
    'foreach ($path in @($setup, $portable, $symbols))',
    [StringComparison]::Ordinal
)
if ($releaseArtifactVerifierText -notmatch
        '(?ms)\$expectedChecksumNames = @\(.*?GetFileName\(\$setup\).*?GetFileName\(\$portable\).*?GetFileName\(\$symbols\).*?\$checksumEntries\.Count -ne \$expectedChecksumNames\.Count.*?Where-Object\s*\{\s*-not \$checksumEntries\.Contains\(\$_\)' -or
    $checksumMembershipIndex -lt 0 -or
    $checksumHashLoopIndex -le $checksumMembershipIndex) {
    throw 'Local artifact verification must require exactly the setup, portable and symbols checksum entries before comparing hashes.'
}
if ($releaseGithubPublisherText -match '--clobber' -or
    $releaseGithubPublisherText -notmatch 'Use mode promote with its recorded manifest' -or
    $releaseGithubPublisherText -notmatch '(?m)^\s*& gh release create .*?--target \$CandidateSha ') {
    throw 'Build publication must target the candidate and refuse to replace existing release assets.'
}
$wingetTokens = $null
$wingetParseErrors = $null
$wingetAst = [Management.Automation.Language.Parser]::ParseInput(
    $releaseWingetSubmitterText,
    [ref] $wingetTokens,
    [ref] $wingetParseErrors
)
if ($wingetParseErrors.Count -ne 0) {
    throw "WinGet submitter does not parse: $releaseWingetSubmitter"
}
$wingetWebRequests = @($wingetAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -ceq 'Invoke-WebRequest'
}, $true))
if ($wingetWebRequests.Count -ne 3 -or
    @($wingetWebRequests | Where-Object {
        @($_.CommandElements | Where-Object {
            $_ -is [Management.Automation.Language.CommandParameterAst] -and
                $_.ParameterName -ceq 'TimeoutSec'
        }).Count -ne 1
    }).Count -ne 0) {
    throw 'Every WinGet network request must have exactly one bounded TimeoutSec parameter.'
}
if ($releaseWingetSubmitterText -notmatch
        '(?ms)ProcessStartInfo.*?\.ArgumentList\.Add\(.*?ReadToEndAsync\(\).*?WaitForExit\(\$WinGetCreateTimeoutSeconds \* 1000\).*?\.Kill\(\$true\).*?WaitForExit\(\$ProcessTerminationTimeoutSeconds \* 1000\).*?\.Dispose\(\)' -or
    $releaseWingetSubmitterText -match
        '(?m)^\s*&\s+wingetcreate\b|\bStart-Process\b|\.Arguments\s*=|WINGETCREATE_TOKEN|''--token''' -or
    $releaseWingetSubmitterText -notmatch
        '(?m)^if \(-not \$env:WINGET_CREATE_GITHUB_TOKEN\) \{' -or
    $releaseWingetSubmitterText -notmatch
        '(?ms)\$output = \$output\.Replace\(\$env:WINGET_CREATE_GITHUB_TOKEN, ''\[REDACTED\]''\).*?Write-Host \$_') {
    throw 'WinGet submit must use a recorded, asynchronously drained, bounded process without joined command strings.'
}
foreach ($stablePublisher in @(
    [pscustomobject]@{ Name = 'Scoop'; Step = $releasePublishScoopStep },
    [pscustomobject]@{ Name = 'WinGet'; Step = $releaseSubmitWingetStep }
)) {
    $expectedCondition = "        if: steps.meta.outputs.prerelease != 'true' && vars.$($stablePublisher.Name.ToUpperInvariant())_PUBLISH != 'off'"
    if ($stablePublisher.Step -notmatch ('(?m)^' + [regex]::Escape($expectedCondition) + '\r?$')) {
        throw "$($stablePublisher.Name) publication must honor stable release and channel-off gates."
    }
}
if ($releaseSubmitWingetStep -notmatch
        '(?m)^          WINGET_CREATE_GITHUB_TOKEN: \$\{\{ secrets\.WINGETCREATE_TOKEN \}\}\s*$' -or
    $releaseSubmitWingetStep -match
        '(?m)^          WINGETCREATE_TOKEN:') {
    throw 'The WinGet secret must reach wingetcreate only through its recognized environment variable.'
}
if ($releaseSubmitWingetStep -notmatch '(?m)^        timeout-minutes: 15\s*$') {
    throw 'The WinGet workflow step must retain a 15-minute second timeout guard.'
}
if ($releasePublishScoopStep -notmatch '(?m)^        timeout-minutes: 10\s*$') {
    throw 'The Scoop workflow step must retain a 10-minute second timeout guard.'
}
Invoke-ContractTable -Contracts @(
    @{
        File = $releaseGithubPublisher
        Content = { $releaseGithubPublisherText }
        Pattern = '(?ms)SupportsShouldProcess.*?Get-ReleasePayloadPaths.*?Get-ReleaseByTag -Repository \$Repository -Tag \$Tag -AllowMissing.*?Use mode promote with its recorded manifest.*?gh release create \$Tag --repo \$Repository --target \$CandidateSha --draft.*?\$attempt -le 3.*?gh release upload.*?AssetDigestMismatch.*?Assert-ReleaseManifest.*?gh release edit.*?--draft=false.*?Confirm-ReleasePublication'
        Kind = 'Text'
        Description = 'GitHub publisher preserves both-architecture assets, legacy alias, fork pinning, prerelease support, and fail-closed mutation paths'
    }
    @{
        File = $releaseScoopPublisher
        Content = { $releaseScoopPublisherText }
        Pattern = '(?ms)SupportsShouldProcess.*?Skipping Scoop publish: SCOOP_BUCKET_TOKEN.*?Skipping Scoop publish: SCOOP_BUCKET_REPO.*?GetRelativePath\(\s*\$RunnerTemp,\s*\$bucketDirectory\s*\).*?IsPathRooted\(\$manifestRelativePath\).*?\$destinationManifestPath\.StartsWith.*?Remove-ValidatedScoopClone.*?package-managers/metadata\.json.*?gitNetworkBoundArgs.*?http\.lowSpeedLimit=1.*?http\.lowSpeedTime=60.*?credentialHelperArgs.*?clone.*?--depth.*?--branch.*?git diff --cached --quiet --exit-code.*?manifest is unchanged.*?git commit.*?credential\.helper=!gh auth git-credential.*?git push failed.*?Pop-Location.*?finally.*?Remove-ValidatedScoopClone'
        Kind = 'Text'
        Description = 'Scoop publisher confines the manifest and keeps bounded authenticated clone/push, unchanged no-op, and fail-closed git operations'
    }
    @{
        File = $releaseWingetSubmitter
        Content = { $releaseWingetSubmitterText }
        Pattern = '(?ms)SupportsShouldProcess.*?Skipping WinGet submit: WINGET_CREATE_GITHUB_TOKEN.*?Initial WinGet bootstrap is still manual.*?api\.github\.com/repos/microsoft/winget-pkgs.*?TimeoutSec \$NetworkTimeoutSeconds.*?\$statusCode -eq 404.*?is not bootstrapped.*?Microsoft\.VCLibs\.x64\.14\.00\.Desktop\.appx.*?0x80073D06.*?higher version of this package is already installed.*?aka\.ms/Microsoft\.VCLibs\.x64\.14\.00\.Desktop\.appx.*?TimeoutSec \$NetworkTimeoutSeconds.*?wingetcreate/latest/msixbundle.*?TimeoutSec \$NetworkTimeoutSeconds.*?arm64.*?x64.*?installerUrlArgs\.Count -ne 2.*?ProcessStartInfo.*?''update''.*?''--submit''.*?''--no-open''.*?ArgumentList.*?ReadToEndAsync.*?WaitForExit.*?Kill\(\$true\).*?Dispose.*?ExitCode -ne 0'
        Kind = 'Text'
        Description = 'WinGet submitter preserves bootstrap skip, VCLibs newer-version tolerance, exact dual architecture URLs, authenticated noninteractive submit, and fail-closed exit handling'
    }
)
$defenderScanStep = Get-YamlStepBlock `
    -Content $releaseWorkflowText `
    -Name 'Scan Windows release artifacts with Microsoft Defender' `
    -Source $releaseWorkflow
Invoke-ContractTable -Contracts @(
    @{
        File = "$releaseWorkflow :: Scan Windows release artifacts with Microsoft Defender"
        Content = {
            $defenderScanStep
        }
        Pattern = '(?ms)RELEASE_VERSION: \$\{\{ steps\.meta\.outputs\.version \}\}.*?release-scan-defender\.ps1 -Version \$env:RELEASE_VERSION'
        Kind = 'Text'
        Description = 'Defender workflow step passes the exact release version to the extracted scanner'
    }
    @{
        File = $releaseDefenderScanner
        Content = { $releaseDefenderScannerText }
        Pattern = '(?ms)Get-MpComputerStatus -ErrorAction Stop.*?AMServiceEnabled.*?AntivirusEnabled.*?AMRunningMode -ne ''Normal''.*?-replace ''-\\d\+\$'', ''''.*?-as \[version\].*?Sort-Object Version -Descending.*?MpCmdRun\.exe.*?-SignatureUpdate.*?if \(\$LASTEXITCODE -ne 0\).*?Get-WindowsSignedRuntimePayloads.*?noctty/conpty\.dll.*?noctty/OpenConsole\.exe.*?\$architectures = @\(Get-WindowsPackageArchitectures\).*?\$expectedScanCount = \$architectures\.Count \* \(1 \+ \$portablePayloads\.Count\).*?-Kind setup.*?noctty-release-verify-\$architecture.*?scanPaths\.Count -ne \$expectedScanCount.*?-Scan -ScanType 3 -File \$scanPath -DisableRemediation -ReturnHR.*?if \(\$LASTEXITCODE -ne 0\)'
        Kind = 'Text'
        Description = 'release scans installers and portable PE payloads with active current Microsoft Defender and fails closed'
    }
)
$signedArtifactStepIndex = $releaseWorkflowText.IndexOf('      - name: Verify signed release artifacts')
$defenderScanStepIndex = $releaseWorkflowText.IndexOf('      - name: Scan Windows release artifacts with Microsoft Defender')
$attestationGuardStepIndex = $releaseWorkflowText.IndexOf('      - name: Prepare build provenance attestation')
$attestationStepIndex = $releaseWorkflowText.IndexOf('      - name: Attest published release artifacts')
$publishReleaseStepIndex = $releaseWorkflowText.IndexOf('      - name: Publish GitHub Release')
if ($signedArtifactStepIndex -lt 0 -or
    $defenderScanStepIndex -le $signedArtifactStepIndex -or
    $attestationGuardStepIndex -le $defenderScanStepIndex -or
    $attestationStepIndex -le $attestationGuardStepIndex -or
    $publishReleaseStepIndex -le $attestationStepIndex) {
    throw 'Artifact verification, Defender scanning, provenance attestation, and publication are ordered incorrectly.'
}

Invoke-ContractTable -Contracts @(
    @{
        File = $releaseWorkflow
        Content = { $releaseWorkflowText }
        Pattern = '(?ms)^    permissions:.*?contents: write.*?actions: read.*?id-token: write.*?attestations: write.*?Prepare build provenance attestation.*?ATTEST_REPOSITORY.*?amanthanvi/noctty.*?ACTIONS_ID_TOKEN_REQUEST_URL.*?ACTIONS_ID_TOKEN_REQUEST_TOKEN.*?Attest published release artifacts.*?actions/attest-build-provenance@4d101475d8b20a2381f78447822ac1eab6504dd8.*?portable\.manifest\.ps1.*?SHA256SUMS\.txt'
        Kind = 'Text'
        Description = 'release provenance is job-scoped, canonical-repository guarded, pinned, and covers the eleven non-icon assets'
    }
)

. (Join-Path $PSScriptRoot 'ReleasePromotionContracts.ps1')
