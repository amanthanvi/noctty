Invoke-ContractTable -Contracts @(
    @{
        File = $releaseCopyChecker
        Pattern = '\$global:LASTEXITCODE\s*=\s*0\s*$'
        Kind = 'Workflow'
        Description = 'release-copy success explicitly clears native exit state'
    }
    @{
        File = $releasePreflight
        Pattern = '\$minimumValidityDays -lt 180(?!\d)'
        Kind = 'Workflow'
        Description = 'signer-validity overrides cannot lower the 180-day floor'
    }
    @{
        File = $windowsPackager
        Pattern = '(?ms)& zig build .*?\r?\n\s+if \(\$LASTEXITCODE -ne 0\) \{\s*throw "Zig build failed with exit code \$LASTEXITCODE\."'
        Kind = 'Workflow'
        Description = 'Windows packaging fails closed when its native Zig build fails'
    }
    @{
        File = $windowsPackager
        Pattern = '(?ms)foreach \(\$runtimeFile in \$runtimeFiles\).*?Assert-PeMachine.*?if \(\$Architecture -eq "x64"\).*?check-windows-x64-baseline\.ps1.*?-Path \$runtimePath'
        Kind = 'Workflow'
        Description = 'Windows packaging checks every x64 runtime PE for baseline compatibility'
    }
    @{
        File = $windowsPackager
        Pattern = '(?ms)Assert-WindowsBuildCapabilitiesManifest.*?Packaging arch.*?\$hostArchitecture -eq \$Architecture.*?noctty\.com.*?\+version.*?custom shaders: enabled.*?hash-bound \$Architecture build manifest'
        Kind = 'Workflow'
        Description = 'Windows packaging verifies hash-bound shader capability for every target and executes native packages'
    }
    @{
        File = $windowsBuildCapabilities
        Pattern = '(?ms)Get-FileSha256Lower.*?custom_shaders = \$true.*?custom_shaders -ne \$true.*?Get-FileSha256Lower.*?\$actualHash -cne \[string\] \$hashProperty\.Value'
        Kind = 'Workflow'
        Description = 'build capability manifests bind shader support to every runtime artifact hash'
    }
    @{
        File = (Join-Path $repoRoot 'scripts\check-windows-x64-baseline.ps1')
        Pattern = '(?ms)Get-Command llvm-objdump\.exe.*?\$objdumpTimeoutMs = 120000.*?\$objdumpKillTimeoutMs = 5000.*?\$streamCopyTimeoutMs = 30000.*?WaitForExit\(\$objdumpTimeoutMs\).*?\$objdumpProcess\.Kill\(\).*?WaitForExit\(\$objdumpKillTimeoutMs\).*?llvm-objdump did not exit after termination.*?WaitAll\(.*?\$streamCopyTimeoutMs.*?llvm-objdump stream cleanup timed out'
        Kind = 'Workflow'
        Description = 'Windows x64 baseline disassembly is time-bounded and kills a timed-out tool'
    }
    @{
        File = (Join-Path $repoRoot 'scripts\release-publish-chocolatey.ps1')
        Pattern = '(?ms)Test-ChocolateyVersionPublished.*?nothing to push.*?choco push.*?\$pushExitCode -ne 0\) \{\s*(?:#[^\n]*\n\s*)*if \(-not \$Resubmit -and \(Test-ChocolateyVersionPublished.*?treating the push as complete.*?Set-ReleasePublisherOutcome already-present\s*return\s*\}.*?throw "choco push failed'
        Kind = 'Workflow'
        Description = 'Chocolatey publishing is rerun-safe and tolerates a failed push only when the feed then holds the version and the run is not a deliberate resubmission (409 also means a failed validation)'
    }
    @{
        File = $releaseWorkflow
        Content = { Get-YamlJobText -Content $releaseWorkflowText -Name 'windows-release' -Source $releaseWorkflow }
        Pattern = '(?ms)- name: Submit WinGet manifest update\r?\n.*?- name: Publish Chocolatey package\r?\n.*?- name: "Chocolatey publication outcome:.*?\r?\n(?:(?!- name:).)*\z'
        Kind = 'Text'
        Description = 'Chocolatey publishes last, so a moderation 403 cannot keep WinGet from the release'
    }
    @{
        File = $releaseWorkflow
        Content = { Get-YamlJobText -Content $releaseWorkflowText -Name 'windows-promote' -Source $releaseWorkflow }
        Pattern = '(?ms)- name: Submit promoted WinGet manifest update\r?\n.*?- name: Publish promoted Chocolatey package\r?\n(?:(?!- name:).)*\z'
        Kind = 'Text'
        Description = 'promoted Chocolatey publication also stays last'
    }
    @{
        File = "$releasePreflight :: Assert-WingetArchitectureCoverage"
        Content = {
            (Get-PowerShellBlockText -Content (Get-Content -LiteralPath $releasePreflight -Raw) -HeaderPattern '^function\s+Assert-WingetArchitectureCoverage(?=\s|\{)')
        }
        Pattern = '(?ms)Assert-WingetArchitectureCoverage.*?Architecture:.*?arm64,x64'
        Kind = 'Text'
        Description = 'stable preflight requires public WinGet x64 and arm64 bootstrap'
    }
    @{
        File = "$releasePreflight :: RequirePackageManagers"
        Content = {
            (Get-PowerShellBlockText -Content (Get-Content -LiteralPath $releasePreflight -Raw) -HeaderPattern '^if \(\$RequirePackageManagers\)')
        }
        Pattern = '(?ms)Assert-WingetArchitectureCoverage\s+`\r?\n\s+-ManifestPath'
        Kind = 'Text'
        Description = 'package-manager preflight invokes the WinGet architecture gate'
    }
)

# Both artifacts use the same filtered stage. Pin the public file names and
# ensure removal happens, failing closed, after the last step that stages
# share\ and before either artifact or the manifest sees the stage.
$excludedThemeList = @'
$themesExcludedFromDistribution = @(
    "Monokai Classic",
    "Monokai Pro",
    "Monokai Pro Light",
    "Monokai Pro Light Sun",
    "Monokai Pro Machine",
    "Monokai Pro Octagon",
    "Monokai Pro Ristretto",
    "Monokai Pro Spectrum"
)
'@
$excludedThemeDeletes = @'
Type: files; Name: "{app}\share\ghostty\themes\Monokai Classic"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro Light"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro Light Sun"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro Machine"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro Octagon"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro Ristretto"
Type: files; Name: "{app}\share\ghostty\themes\Monokai Pro Spectrum"
'@
$normalizedThemeList = (ConvertTo-CanonicalText -Text $excludedThemeList).TrimEnd()
$normalizedThemeDeletes = (ConvertTo-CanonicalText -Text $excludedThemeDeletes).TrimEnd()
Invoke-ContractTable -Contracts @(
    @{
        File = $windowsPackager
        Content = { ConvertTo-CanonicalText -Text (Get-Content -LiteralPath $windowsPackager -Raw) }
        Pattern = '(?m)^' + [regex]::Escape($normalizedThemeList) + '$'
        Kind = 'Text'
        Description = 'Windows packages exclude the eight Monokai Pro theme file names'
    }
    @{
        File = $windowsPackager
        Pattern = '(?ms)^    Write-Host "Packaging phase: stage portable tree"(?:(?!^    \[System\.IO\.Compression\.ZipFile\]::CreateFromDirectory\(|^    Write-PortablePayloadManifest\b).)*?^        Copy-Tree -Source \$zigOutShare -Destination \$portableRoot\r?$(?:(?!^    \[System\.IO\.Compression\.ZipFile\]::CreateFromDirectory\(|^    Write-PortablePayloadManifest\b).)*?^    Copy-Item -LiteralPath \$thirdPartyNoticesPath -Destination \$thirdPartyNoticesStaged -Force\r?$(?:(?!^    \[System\.IO\.Compression\.ZipFile\]::CreateFromDirectory\(|^    Write-PortablePayloadManifest\b|^\s*(?:Copy-Item|Copy-Tree|New-Item|Move-Item|Set-Content|Out-File)\b).)*?^    Remove-UndistributableThemes -ThemesDirectory \(Join-Path \$portableRoot "share\\ghostty\\themes"\) -Names \$themesExcludedFromDistribution\r?\n    Write-Host "Packaging phase: create portable zip"\r?$(?:(?!^    Write-PortablePayloadManifest\b).)*?^    \[System\.IO\.Compression\.ZipFile\]::CreateFromDirectory\(\s*\$portableRoot,\s*\$zipPath,.*?^    Write-PortablePayloadManifest -PayloadRoot \$portableRoot -OutputPath \$manifestPath\b.*?"/DStageDir=\$portableRoot"'
        Kind = 'Workflow'
        Description = 'Windows packaging removes the excluded themes, failing closed, after the last step that stages share and immediately before the portable ZIP, manifest and Setup'
    }
    @{
        File = (Join-Path $repoRoot 'dist\windows\noctty.iss')
        Content = { ConvertTo-CanonicalText -Text (Get-Content -LiteralPath (Join-Path $repoRoot 'dist\windows\noctty.iss') -Raw) }
        Pattern = '(?ms)^\[InstallDelete\]\n[^\[]*?^' + [regex]::Escape($normalizedThemeDeletes) + '$'
        Kind = 'Text'
        Description = 'Windows Setup removes the eight previously installed Monokai Pro theme files'
    }
)

# The exclusion runs on disposable fixtures: the packager's own
# Remove-UndistributableThemes, taken from its AST, on a staged themes
# folder, and the built-ZIP check Assert-PortableNoticeArchive.
. (Join-Path $repoRoot 'scripts/windows-package-notices.ps1')
function Assert-ThemeExclusionFailure {
    param([scriptblock] $Check, [string] $ExpectedMessage)

    try {
        & $Check
    }
    catch {
        if ($_.Exception.Message -cnotmatch $ExpectedMessage) { throw }
        return
    }
    throw "Theme exclusion control expected a failure matching: $ExpectedMessage"
}

function New-ThemeExclusionStage {
    param([string] $Root, [string] $Name, [string[]] $Themes)

    $path = Join-Path $Root $Name
    [void][IO.Directory]::CreateDirectory($path)
    foreach ($theme in $Themes) {
        [IO.File]::WriteAllText((Join-Path $path $theme), "palette = 0=#000000`n")
    }
    return $path
}

function Invoke-ThemeExclusionControls {
    param([string] $RepoRoot, [string] $Packager, [string] $ThemeList)

    $parseErrors = $null
    $packagerAst = [System.Management.Automation.Language.Parser]::ParseFile($Packager, [ref]$null, [ref]$parseErrors)
    if ($parseErrors.Count -ne 0) {
        throw "scripts\package-windows.ps1 does not parse: $($parseErrors[0].Message)"
    }
    $definitions = @(Get-NamedFunctionDefinitions -Ast $packagerAst -Name 'Remove-UndistributableThemes')
    $calls = @(Get-NamedCommands -Ast $packagerAst -Name 'Remove-UndistributableThemes')
    if ($definitions.Count -ne 1 -or $calls.Count -ne 1) {
        throw "scripts\package-windows.ps1 must define Remove-UndistributableThemes once and call it once (found $($definitions.Count) and $($calls.Count))."
    }
    . ([scriptblock]::Create($definitions[0].Extent.Text))

    $names = @([regex]::Matches($ThemeList, '"([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
    if ($names.Count -ne 8) {
        throw "Theme exclusion controls expected the eight listed names, found $($names.Count)."
    }
    # Other bundled themes the pattern must leave alone.
    $kept = @('Dracula', 'Monokai Remastered', 'Monokai Soda', 'Monokai Vivid')

    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $fixture = Join-Path $RepoRoot ('.zig-cache\theme-exclusion-contract-' + [Guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($fixture)
    try {
        # All eight staged: each removed, every other theme kept.
        $themes = New-ThemeExclusionStage -Root $fixture -Name 'all' -Themes ($names + $kept)
        Remove-UndistributableThemes -ThemesDirectory $themes -Names $names
        $left = @(Get-ChildItem -LiteralPath $themes -Force | ForEach-Object Name | Sort-Object)
        if (($left -join '|') -cne (@($kept | Sort-Object) -join '|')) {
            throw "Remove-UndistributableThemes left '$($left -join '|')' where '$(@($kept | Sort-Object) -join '|')' was expected."
        }

        # A listed theme the stage lacks (a theme pin renamed or dropped it).
        $themes = New-ThemeExclusionStage -Root $fixture -Name 'missing' -Themes (@($names | Select-Object -Skip 1) + $kept)
        Assert-ThemeExclusionFailure -ExpectedMessage "^Excluded theme '$([regex]::Escape($names[0]))' is not in the staged themes\. If the theme pin dropped it, .*keep its \[InstallDelete\] line" -Check {
            Remove-UndistributableThemes -ThemesDirectory $themes -Names $names
        }

        # No themes folder in the stage: its own error, not the first listed name.
        $themes = Join-Path $fixture 'no-themes'
        Assert-ThemeExclusionFailure -ExpectedMessage '^No themes are staged: .*no-themes is not a folder\.$' -Check {
            Remove-UndistributableThemes -ThemesDirectory $themes -Names $names
        }

        # A Monokai Pro theme the list does not name (a theme pin added it).
        $themes = New-ThemeExclusionStage -Root $fixture -Name 'extra' -Themes ($names + $kept + @('Monokai Pro X'))
        Assert-ThemeExclusionFailure -ExpectedMessage 'remain: Monokai Pro X\. ' -Check {
            Remove-UndistributableThemes -ThemesDirectory $themes -Names $names
        }

        # The built ZIP: one holding a Monokai Pro theme fails, under either
        # separator; a clean one passes.
        $noticePath = Join-Path $fixture 'source-notice.txt'
        [IO.File]::WriteAllText($noticePath, 'notice bytes')
        foreach ($case in @(
            @{ Name = 'clean'; Themes = @('noctty/share/ghostty/themes/Dracula', 'noctty/share/ghostty/themes/Monokai Soda') },
            @{ Name = 'forward-slash'; Themes = @('noctty/share/ghostty/themes/Dracula', 'noctty/share/ghostty/themes/Monokai Pro Spectrum'); Failure = 'forbids redistributing them: noctty/share/ghostty/themes/Monokai Pro Spectrum\.$' },
            @{ Name = 'backslash'; Themes = @('noctty\share\ghostty\themes\monokai classic'); Failure = 'forbids redistributing them: noctty\\share\\ghostty\\themes\\monokai classic\.$' }
        )) {
            $zipPath = Join-Path $fixture "$($case.Name).zip"
            $archive = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
            try {
                foreach ($entry in @(@{ Name = 'noctty/share/doc/noctty/THIRD-PARTY-NOTICES.txt'; Body = 'notice bytes' }) +
                    @($case.Themes | ForEach-Object { @{ Name = $_; Body = "palette = 0=#000000`n" } })) {
                    $bytes = [Text.Encoding]::UTF8.GetBytes($entry.Body)
                    $stream = $archive.CreateEntry($entry.Name).Open()
                    try { $stream.Write($bytes, 0, $bytes.Length) }
                    finally { $stream.Dispose() }
                }
            }
            finally { $archive.Dispose() }

            if ($case.Failure) {
                Assert-ThemeExclusionFailure -ExpectedMessage $case.Failure -Check {
                    Assert-PortableNoticeArchive -ZipPath $zipPath -NoticePath $noticePath
                }
            } else {
                Assert-PortableNoticeArchive -ZipPath $zipPath -NoticePath $noticePath
            }
        }
    }
    finally {
        $resolvedFixture = (Resolve-Path -LiteralPath $fixture).Path
        if (-not $resolvedFixture.StartsWith((Join-Path $RepoRoot '.zig-cache\theme-exclusion-contract-'), [StringComparison]::OrdinalIgnoreCase)) {
            throw 'Theme exclusion controls fixture escaped the intended directory.'
        }
        Remove-Item -LiteralPath $resolvedFixture -Recurse -Force
    }
}

Invoke-ThemeExclusionControls -RepoRoot $repoRoot -Packager $windowsPackager -ThemeList $excludedThemeList
Write-Host 'Theme exclusion controls: PASS (stage removal fails closed, built-ZIP check).'

if (Test-Path -LiteralPath (Join-Path $repoRoot 'src\build\docker\debian')) {
    throw 'The unreferenced GTK application Docker residue must remain deleted from the Windows-only fork.'
}

# The Release workflow's Chocolatey push runs for every stable release unless
# the repository variable CHOCOLATEY_PUBLISH is 'off', the switch for while
# chocolatey.org refuses the push (docs/chocolatey-publishing.md). An unset
# variable still pushes, a prerelease never does, the key stays mapped, and
# nothing else may skip the step or hide its failure.
$releaseChocolateyCondition = 'if: steps.meta.outputs.prerelease != ''true'' && vars.CHOCOLATEY_PUBLISH != ''off'''
function Test-ReleaseChocolateyStep {
    param([Parameter(Mandatory)] [string] $Text)

    $problems = [System.Collections.Generic.List[string]]::new()
    $step = ConvertTo-CanonicalText -Text (Get-YamlStepBlock -Content $Text -Name 'Publish Chocolatey package' -Source $releaseWorkflow)
    $settings = @([regex]::Matches($step, '(?m)^        [''"]?(?:if|continue-on-error)[''"]?[ \t]*:.*$') | ForEach-Object { $_.Value.Trim() })
    if ($settings.Count -ne 1 -or $settings[0] -cne $releaseChocolateyCondition) {
        $problems.Add("its only condition must be: $releaseChocolateyCondition")
    }
    foreach ($required in @(
            '          CHOCO_API_KEY: ${{ secrets.CHOCO_API_KEY }}',
            '        run: ./scripts/release-publish-chocolatey.ps1 -Version $env:RELEASE_VERSION'
        )) {
        if ($step -cnotmatch ('(?m)^' + [regex]::Escape($required) + '$')) {
            $problems.Add("it lost: $($required.Trim())")
        }
    }
    return $problems.ToArray()
}

$releaseChocolateyProblems = @(Test-ReleaseChocolateyStep -Text $releaseWorkflowText)
if ($releaseChocolateyProblems.Count -ne 0) {
    throw "Release workflow Chocolatey step contract failed: $($releaseChocolateyProblems -join '; ')"
}
$releaseChocolateyCanonical = ConvertTo-CanonicalText -Text (Get-YamlJobText -Content $releaseWorkflowText -Name 'windows-release' -Source $releaseWorkflow)
$releaseChocolateyMutants = @(
    @{ Label = 'no publish switch'; Target = $releaseChocolateyCondition; Replacement = 'if: steps.meta.outputs.prerelease != ''true''' },
    @{ Label = 'prerelease gate dropped'; Target = $releaseChocolateyCondition; Replacement = 'if: vars.CHOCOLATEY_PUBLISH != ''off''' },
    @{ Label = 'either gate is enough'; Target = $releaseChocolateyCondition; Replacement = $releaseChocolateyCondition.Replace('&&', '||') },
    @{ Label = 'off unless set'; Target = $releaseChocolateyCondition; Replacement = $releaseChocolateyCondition.Replace('!= ''off''', '== ''on''') },
    @{ Label = 'ignored failure'; Target = $releaseChocolateyCondition; Replacement = "$releaseChocolateyCondition`n        continue-on-error: true" },
    @{ Label = 'quoted ignored failure'; Target = $releaseChocolateyCondition; Replacement = "$releaseChocolateyCondition`n        'continue-on-error': true" },
    @{ Label = 'condition with a trailing decoy'; Target = $releaseChocolateyCondition; Replacement = "if: `${{ false }} # $releaseChocolateyCondition" },
    @{ Label = 'key removed'; Target = "`n          CHOCO_API_KEY: `${{ secrets.CHOCO_API_KEY }}"; Replacement = '' }
)
foreach ($mutant in $releaseChocolateyMutants) {
    if (@([regex]::Matches($releaseChocolateyCanonical, [regex]::Escape($mutant.Target))).Count -ne 1) {
        throw "Release workflow Chocolatey mutation target is not unique: $($mutant.Label)"
    }
    $mutantText = $releaseChocolateyCanonical.Replace($mutant.Target, $mutant.Replacement)
    if (@(Test-ReleaseChocolateyStep -Text $mutantText).Count -eq 0) {
        throw "Release workflow Chocolatey step contract accepted mutant: $($mutant.Label)"
    }
}
