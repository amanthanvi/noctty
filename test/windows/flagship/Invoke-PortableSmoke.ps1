[CmdletBinding()]
param(
    [string] $OutputDirectory = (Join-Path $PSScriptRoot 'artifacts\portable-x64'),
    [string] $Version = '0.0.1',
    [switch] $SkipPackage
)

. (Join-Path $PSScriptRoot '..\..\..\scripts\windows-harness-history.ps1')
$windowsHarnessHistoryGuard = Start-WindowsHarnessHistoryGuard -Harness 'Invoke-PortableSmoke.ps1'
try {


$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $repoRoot 'scripts\windows-architecture.ps1')
$stageRelativePath = "dist/artifacts/noctty-$Version-windows-x64"
$outputPath = [System.IO.Path]::GetFullPath($OutputDirectory)
$transcriptPath = Join-Path $outputPath 'transcript.log'
$resultPath = Join-Path $outputPath 'result.json'
$started = [DateTimeOffset]::UtcNow
$status = 'error'
$failure = $null
$commit = $null
$cliPassed = $false
$noticesStatus = 'skip'

try {
    $dirty = @(& git -C $repoRoot status --porcelain --untracked-files=all)
    if ($LASTEXITCODE -ne 0) { throw 'Unable to establish verification provenance.' }
    if ($dirty.Count -ne 0) { throw 'Refusing provenance-bearing verification for a dirty worktree.' }
    $commit = (& git -C $repoRoot rev-parse HEAD).Trim()
    New-Item -ItemType Directory -Force -Path $outputPath | Out-Null
    $arguments = @(
        '-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', (Join-Path $repoRoot 'test\windows\package-portable-cli.ps1'),
        '-Version', $Version,
        '-Architecture', 'x64'
    )
    if ($SkipPackage) { $arguments += '-SkipPackage' }

    & powershell.exe @arguments *> $transcriptPath
    if ($LASTEXITCODE -ne 0) {
        throw "Portable package CLI smoke exited with code $LASTEXITCODE."
    }

    $cliPassed = $true

    if (-not $SkipPackage) {
        $noticesStatus = 'fail'
        # The archive must carry the exact notice at the updater-managed share path.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zipPath = Join-Path (Join-Path $repoRoot $stageRelativePath) (New-WindowsPackageArtifactName -Version $Version -Architecture 'x64' -Kind portable)
        $noticesEntryPath = 'noctty/share/doc/noctty/THIRD-PARTY-NOTICES.txt'
        $noticesSourcePath = Join-Path $repoRoot 'dist\windows\THIRD-PARTY-NOTICES.txt'
        $archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            # Windows PowerShell's .NET ZIP writer can store backslashes.
            $noticesEntries = @($archive.Entries | Where-Object {
                [string]::Equals($_.FullName.Replace('\', '/'), $noticesEntryPath, [StringComparison]::Ordinal)
            })
            if ($noticesEntries.Count -ne 1) {
                throw "Expected one portable ZIP entry at $noticesEntryPath, found $($noticesEntries.Count)."
            }
            $noticesEntry = $noticesEntries[0]
            $noticesStream = $noticesEntry.Open()
            try {
                $noticesHash = (Get-FileHash -Algorithm SHA256 -InputStream $noticesStream).Hash
                if ($noticesHash -cne (Get-FileHash -Algorithm SHA256 -LiteralPath $noticesSourcePath).Hash) {
                    throw "Portable ZIP entry differs from the source: $noticesEntryPath"
                }
            }
            finally {
                $noticesStream.Dispose()
            }
        }
        finally {
            $archive.Dispose()
        }
        $noticesStatus = 'pass'
    }
    $status = 'pass'
}
catch {
    $failure = [ordered]@{ message = $_.Exception.Message; type = $_.Exception.GetType().FullName }
}
finally {
    New-Item -ItemType Directory -Force -Path $outputPath | Out-Null
    $finished = [DateTimeOffset]::UtcNow
    $logHash = if ($commit -and (Test-Path -LiteralPath $transcriptPath)) {
        (Get-FileHash -LiteralPath $transcriptPath -Algorithm SHA256).Hash.ToLowerInvariant()
    } else { $null }

    $packageRelativePath = "$stageRelativePath/noctty/noctty.exe"
    $packagePath = Join-Path $repoRoot $packageRelativePath
    $packageHash = if ($commit -and (Test-Path -LiteralPath $packagePath -PathType Leaf)) {
        (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash.ToLowerInvariant()
    } else { $null }
    if ($status -eq 'pass' -and -not $packageHash) {
        $status = 'error'
        $failure = [ordered]@{
            message = "Packaged executable evidence is missing: $packageRelativePath"
            type = 'PackageEvidenceMissing'
        }
    }
    $artifacts = @(
        [ordered]@{ kind = 'log'; path = 'transcript.log'; sha256 = $logHash }
        [ordered]@{ kind = 'package'; path = $packageRelativePath.Replace('\', '/'); sha256 = $packageHash }
    )

    $result = [ordered]@{
        schema_version = 'noctty.verification.result.v1'
        scenario_id = 'windows.portable-cli.x64'
        status = $status
        started_at = $started.ToString('o')
        finished_at = $finished.ToString('o')
        duration_ms = [Math]::Max(0, [long]($finished - $started).TotalMilliseconds)
        baseline_commit = $null
        implementation_commit = $commit
        environment = [ordered]@{
            os = [System.Environment]::OSVersion.VersionString
            architecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
            ci = [bool]$env:CI
        }
        measurements = [ordered]@{}
        assertions = @(
            [ordered]@{
                id = 'package-layout'
                status = $(if ($cliPassed -and $packageHash) { 'pass' } else { 'fail' })
                message = $(if (-not $packageHash) { 'Packaged executable evidence is missing.' } else { $null })
            }
            [ordered]@{
                id = 'cli-contract'
                status = $(if ($cliPassed) { 'pass' } else { 'fail' })
                message = $(if (-not $cliPassed -and $failure) { $failure.message } else { $null })
            }
            [ordered]@{
                id = 'portable-notices'
                status = $noticesStatus
                message = $(if ($noticesStatus -eq 'fail') { $failure.message } else { $null })
            }
        )
        artifacts = $artifacts
        failure = $failure
    }
    $result | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $resultPath -Encoding utf8
    $resultJson = Get-Content -LiteralPath $resultPath -Raw
    if (-not ($resultJson | Test-Json -SchemaFile (Join-Path $PSScriptRoot 'result.schema.json'))) {
        throw 'Portable smoke emitted an invalid result contract.'
    }
    $scenario = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'scenarios\portable-x64.json') -Raw | ConvertFrom-Json
    $declaredAssertions = @($scenario.assertions | ForEach-Object id | Sort-Object)
    $emittedAssertions = @($result.assertions | ForEach-Object id | Sort-Object)
    if (($declaredAssertions -join "`n") -ne ($emittedAssertions -join "`n")) {
        throw 'Portable result assertion set differs from the scenario contract.'
    }
    $declaredArtifacts = @($scenario.artifacts | Where-Object kind -ne 'result' | ForEach-Object { "$($_.kind)|$($_.path)" } | Sort-Object)
    $emittedArtifacts = @($result.artifacts | ForEach-Object { "$($_.kind)|$($_.path)" } | Sort-Object)
    if (($declaredArtifacts -join "`n") -ne ($emittedArtifacts -join "`n")) {
        throw 'Portable result artifact set differs from the scenario contract.'
    }
}

if ($status -ne 'pass') {
    if ($commit) {
        Get-Content -LiteralPath $transcriptPath -ErrorAction SilentlyContinue | Write-Host
    }
    throw $failure.message
}

Get-Content -LiteralPath $transcriptPath | Write-Host
Write-Host "flagship portable smoke: PASS (artifacts=$outputPath)"

} finally {
    Assert-WindowsHarnessHistoryGuard -Guard $windowsHarnessHistoryGuard
}
