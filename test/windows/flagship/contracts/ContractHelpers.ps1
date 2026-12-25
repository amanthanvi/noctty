function Assert-JsonDocument {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $SchemaPath
    )

    $json = Get-Content -LiteralPath $Path -Raw
    if (Get-Command Test-Json -ErrorAction SilentlyContinue) {
        if (-not ($json | Test-Json -SchemaFile $SchemaPath -ErrorAction Stop)) {
            throw "JSON contract validation failed: $Path"
        }
        return
    }

    try {
        Add-Type -AssemblyName System.Web.Extensions
        $parser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $parser.MaxJsonLength = [int]::MaxValue
        [void]$parser.DeserializeObject($json)
        [void]$parser.DeserializeObject((Get-Content -LiteralPath $SchemaPath -Raw))
    } catch {
        throw "JSON syntax validation failed: $Path ($($_.Exception.Message))"
    }
}

function Assert-PassArtifactsBound {
    param([Parameter(Mandatory)] [string] $Path)

    $result = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if ($result.status -eq 'pass' -and @($result.artifacts | Where-Object { -not $_.sha256 }).Count -ne 0) {
        throw "Passing verification result has an unbound artifact hash: $Path"
    }
}

function Assert-WorkflowContract {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Pattern,
        [Parameter(Mandatory)] [string] $Description
    )

    $content = Get-Content -LiteralPath $Path -Raw
    if ($content -notmatch $Pattern) {
        throw "Workflow contract missing: $Description ($Path)"
    }
}

function Assert-WorkflowContractAbsent {
    param(
        [Parameter(Mandatory)] [string] $Path,
        [Parameter(Mandatory)] [string] $Pattern,
        [Parameter(Mandatory)] [string] $Description
    )

    $content = Get-Content -LiteralPath $Path -Raw
    if ($content -match $Pattern) {
        throw "Workflow contract forbidden: $Description ($Path)"
    }
}

function Assert-TextContract {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Pattern,
        [Parameter(Mandatory)] [string] $Description,
        [Parameter(Mandatory)] [string] $Context
    )

    if ($Content -notmatch $Pattern) { throw "Contract missing: $Description ($Context)" }
}

function Register-ZigTestsDiscoveredAndRun {
    param(
        [Parameter(Mandatory)] [hashtable] $Sources,
        [Parameter(Mandatory)] [string[]] $ExpectedNames,
        [Parameter(Mandatory)] [string] $Filter
    )

    $declarations = [Collections.Generic.List[object]]::new()
    foreach ($entry in $Sources.GetEnumerator()) {
        foreach ($match in [regex]::Matches(
            $entry.Value,
            '(?m)^test "(?<name>[^"\r\n]+)" \{$'
        )) {
            [void]$declarations.Add([pscustomobject]@{
                Path = $entry.Key
                Name = $match.Groups['name'].Value
            })
        }
    }
    foreach ($expectedName in $ExpectedNames) {
        $declMatches = @($declarations | Where-Object { $_.Name -ceq $expectedName })
        if ($declMatches.Count -ne 1) {
            throw "Expected exactly one Zig test declaration '$expectedName'; found $($declMatches.Count)."
        }
    }

    Register-ZigFixture -Filter $Filter -ExpectedNames $ExpectedNames
}

function Get-YamlJobText {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Source
    )

    $pattern = '(?ms)^  ' + [regex]::Escape($Name) + ':\s*(?:#.*)?\r?\n.*?(?=^  \S[^\r\n]*:\s*(?:#.*)?$|\z)'
    $match = [regex]::Match($Content, $pattern)
    if (-not $match.Success) { throw "Workflow job not found: $Name ($Source)" }
    $match.Value
}

function Get-YamlStepBlock {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Source
    )

    $pattern = '(?ms)^      - name:[ \t]+' + [regex]::Escape($Name) + '[ \t]*\r?\n.*?(?=^      -[ \t]+|^    \S[^\r\n]*:\s*(?:#.*)?$|^  \S[^\r\n]*:\s*(?:#.*)?$|\z)'
    $stepMatches = [regex]::Matches($Content, $pattern)
    if ($stepMatches.Count -ne 1) {
        throw "Expected exactly one workflow step '$Name'; found $($stepMatches.Count): $Source"
    }
    $stepMatches[0].Value
}

# A job's `steps:` sequence: the lines after its one job-level `steps:` key, up
# to the next job-level key or the job's end. Get-YamlStepBlock alone scans
# whatever text it is given, so over a whole job it also finds a `- name:` line
# that sits in a block scalar of job metadata (`env:`, `concurrency:`), where
# no step runs.
function Get-YamlJobStepsText {
    param(
        [Parameter(Mandatory)] [string] $JobText,
        [Parameter(Mandatory)] [string] $Source
    )

    $sequences = [regex]::Matches($JobText, '(?ms)^    steps:[ \t]*(?:#[^\r\n]*)?\r?\n(?<items>.*?)(?=^ {0,4}[^\s#]|\z)')
    if ($sequences.Count -ne 1) {
        throw "Expected exactly one job-level steps sequence; found $($sequences.Count): $Source"
    }
    $sequences[0].Groups['items'].Value
}

# Get-YamlStepBlock within the job's steps sequence only.
function Get-YamlJobStepBlock {
    param(
        [Parameter(Mandatory)] [string] $JobText,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [string] $Source
    )

    Get-YamlStepBlock -Content (Get-YamlJobStepsText -JobText $JobText -Source $Source) -Name $Name -Source $Source
}

function Assert-DeferredZigFixtureExecution {
    param(
        [Parameter(Mandatory)] [string] $WorkflowText,
        [Parameter(Mandatory)] [string] $Source
    )

    # The flagship contracts run in the always-on checks job, where no Zig
    # exists, and leave the registered Zig fixtures to the full suite in the
    # tests job, which the gate requires whenever Zig sources can have changed.
    $checksJob = Get-YamlJobText `
        -Content $WorkflowText `
        -Name 'checks' `
        -Source $Source
    $testsJob = Get-YamlJobText `
        -Content $WorkflowText `
        -Name 'tests' `
        -Source $Source
    $flagshipStep = Get-YamlStepBlock `
        -Content $checksJob `
        -Name 'Flagship verification contract checks' `
        -Source "$Source :: checks"
    $setupStep = Get-YamlStepBlock `
        -Content $testsJob `
        -Name 'Setup Zig' `
        -Source "$Source :: tests"
    $fullSuiteStep = Get-YamlStepBlock `
        -Content $testsJob `
        -Name 'Full Zig test suite' `
        -Source "$Source :: tests"
    $conditionalStepPattern = '(?m)^        (?:if|continue-on-error):'
    $setupIndex = $testsJob.IndexOf($setupStep, [StringComparison]::Ordinal)
    $fullSuiteIndex = $testsJob.IndexOf($fullSuiteStep, [StringComparison]::Ordinal)

    if ($flagshipStep -notmatch
            '(?m)^        run: \./test/windows/flagship/Test-VerificationContracts\.ps1\s*$' -or
        $flagshipStep -match $conditionalStepPattern -or
        $checksJob -match '(?m)^    (?:if|needs|continue-on-error):' -or
        $testsJob -notmatch "(?m)^    if: needs\.changes\.outputs\.tests == 'true'\s*$" -or
        $testsJob -match '(?m)^    continue-on-error:' -or
        $setupStep -notmatch
            '(?m)^        uses: mlugg/setup-zig@[^\s]+(?:\s+#.*)?\s*$' -or
        $setupStep -match $conditionalStepPattern -or
        $fullSuiteStep -notmatch
            '(?m)^        run: zig build test -Demit-test-exe=true -Dcustom-shaders=true -Dtest-shards=4 --summary all --test-timeout 240s\s*$' -or
        $fullSuiteStep -match $conditionalStepPattern -or
        $setupIndex -lt 0 -or
        $fullSuiteIndex -le $setupIndex) {
        throw 'The early flagship contract must run unconditionally in the checks job and defer unavailable fixture execution to the tests job''s mandatory Setup Zig and full Zig test suite.'
    }
    $gateJob = Get-YamlJobText `
        -Content $WorkflowText `
        -Name 'windows' `
        -Source $Source
    if ($gateJob -notmatch '(?m)^    needs:\s*\[[^\]]*\bchecks\b[^\]]*\btests\b[^\]]*\]\s*$' -or
        $gateJob -notmatch '-Expect [^\r\n]*\bchecks:always\b[^\r\n]*\btests:tests\b') {
        throw 'The gate job must require both the checks job and the tests job.'
    }
}

function Test-FlagshipZigFixtureExecutionEnabled {
    return $env:GITHUB_ACTIONS -ne 'true'
}

function Register-ZigFixture {
    param(
        [Parameter(Mandatory)] [string] $Filter,
        [string[]] $ExpectedNames = @()
    )

    if ($null -eq $script:ZigFixtures) {
        $script:ZigFixtures = [Collections.Generic.List[object]]::new()
    }
    $script:ZigFixtures.Add([pscustomobject]@{
        Filter = $Filter
        ExpectedNames = @($ExpectedNames)
    })
}

# Judges one batched run of the test executable. A filtered build compiles the
# whole tree (about a minute), so every registered fixture shares one build,
# and repeated -Dtest-filter flags are an OR: the pass count cannot say which
# filter matched. The executable run by hand prints, per test, a header
# `N/M <qualified name>...`, whatever the test logs, and then `OK`, `SKIP` or
# `FAIL (<error>)` (on its own line after a log or an assertion message), so
# each filter is attributed from the names and outcomes themselves.
# Returns the problems found; an empty array means every fixture ran.
function Get-ZigFixtureProblems {
    param(
        [Parameter(Mandatory)] [object[]] $Fixtures,
        [Parameter(Mandatory)] [AllowEmptyString()] [string] $Output,
        [Parameter(Mandatory)] [int] $ExitCode
    )

    $problems = [Collections.Generic.List[string]]::new()
    # The runner numbers its headers 1/M, 2/M, ...; a line a test prints that
    # looks like a header (`3/5 items done...`) is not one unless it is next.
    $headers = [Collections.Generic.List[object]]::new()
    $nextIndex = 1
    $runTotal = $null
    foreach ($candidate in [regex]::Matches(
            $Output,
            '(?m)^(?<index>\d+)/(?<total>\d+) (?<name>[^\r\n]+?)\.\.\.')) {
        $total = [int]$candidate.Groups['total'].Value
        if ([int]$candidate.Groups['index'].Value -ne $nextIndex -or
            ($null -ne $runTotal -and $total -ne $runTotal)) {
            continue
        }
        $headers.Add($candidate)
        $nextIndex++
        $runTotal = $total
    }
    $tests = @(
        for ($i = 0; $i -lt $headers.Count; $i++) {
            $header = $headers[$i]
            $bodyStart = $header.Index + $header.Length
            $bodyEnd = if ($i + 1 -lt $headers.Count) { $headers[$i + 1].Index } else { $Output.Length }
            $rest = $Output.Substring($bodyStart, $bodyEnd - $bodyStart)
            # The runner writes the outcome last, after anything the test logged.
            $outcome = [regex]::Match(
                $rest,
                '(?m)^(?<outcome>OK|SKIP|FAIL)\b',
                [Text.RegularExpressions.RegexOptions]::RightToLeft)
            [pscustomobject]@{
                Name = $header.Groups['name'].Value
                Outcome = if ($outcome.Success) { $outcome.Groups['outcome'].Value } else { 'UNFINISHED' }
                Detail = ($rest -split '\r?\n' | Select-Object -First 25) -join "`n"
            }
        }
    )
    # Zig exempts unnamed tests (`<path>.test_<n>`) from -Dtest-filter; the
    # named ones are `<path>.test.<name>`.
    $namedTests = @($tests | Where-Object { $_.Name -notmatch '\.test_\d+$' })
    $filters = @($Fixtures | ForEach-Object { $_.Filter })
    $matchesAnyFilter = { param([string] $Name) @($filters | Where-Object { $Name.Contains($_, [StringComparison]::Ordinal) }).Count -gt 0 }

    if ($tests.Count -eq 0) {
        $problems.Add('The Zig test executable listed no tests; it ran nothing or its output was not captured.')
    }
    elseif ($runTotal -ne $tests.Count -and $ExitCode -eq 0) {
        $problems.Add("The Zig test executable announced $runTotal tests but listed $($tests.Count).")
    }
    foreach ($test in $namedTests) {
        if (-not (& $matchesAnyFilter $test.Name)) {
            $problems.Add(
                "Test '$($test.Name)' ran although it matches none of the fixture filters; the batch did not run the filtered build."
            )
            break
        }
    }
    foreach ($fixture in $Fixtures) {
        $filter = $fixture.Filter
        $matched = @($namedTests | Where-Object { $_.Name.Contains($filter, [StringComparison]::Ordinal) })
        if ($matched.Count -eq 0) {
            $problems.Add("Zig fixture filter '$filter' matched no test; Zig accepts a zero-match filter, so nothing was verified.")
        }
        elseif (@($matched | Where-Object { $_.Outcome -ceq 'OK' }).Count -eq 0 -and
            @($matched | Where-Object { $_.Outcome -ceq 'FAIL' }).Count -eq 0) {
            $problems.Add("Zig fixture filter '$filter' matched $($matched.Count) tests but none passed (all skipped or unfinished), so nothing was verified.")
        }
        foreach ($expectedName in $fixture.ExpectedNames) {
            $ran = @($tests | Where-Object {
                $_.Name.EndsWith(".test.$expectedName", [StringComparison]::Ordinal)
            })
            if ($ran.Count -ne 1) {
                $problems.Add("Zig fixture '$filter' expected exactly one run of test '$expectedName'; found $($ran.Count).")
            }
            elseif ($ran[0].Outcome -cne 'OK' -and $ran[0].Outcome -cne 'FAIL') {
                $problems.Add("Zig fixture '$filter' expected test '$expectedName' to pass, but it ended as $($ran[0].Outcome).")
            }
        }
        foreach ($failed in @($matched | Where-Object { $_.Outcome -ceq 'FAIL' })) {
            $problems.Add("Zig fixture '$filter' failed: $($failed.Name)`n$($failed.Detail)")
        }
    }
    # Any failing test fails the run, including the unnamed ones no filter
    # claims and a leak, which the runner reports only through its exit code.
    if ($ExitCode -ne 0) {
        $unattributed = @($tests | Where-Object { $_.Outcome -ceq 'FAIL' -and -not (& $matchesAnyFilter $_.Name) })
        $unfinished = @($tests | Where-Object { $_.Outcome -ceq 'UNFINISHED' })
        $reason = if ($unattributed.Count -gt 0) {
            "failed: $($unattributed.Name -join ', ')`n$($unattributed[0].Detail)"
        }
        elseif ($unfinished.Count -gt 0) {
            "did not finish test $($unfinished[0].Name)`n$($unfinished[0].Detail)"
        }
        elseif (@($tests | Where-Object { $_.Outcome -ceq 'FAIL' }).Count -gt 0) {
            'see the failed fixtures above'
        }
        else {
            'without reporting a failed test (a leak or an error-level log is reported only through the exit code)'
        }
        $problems.Add("The Zig test executable exited with code ${ExitCode}: $reason")
    }
    $problems
}

function Invoke-ZigFixtureBatch {
    param([Parameter(Mandatory)] [string] $RepoRoot)

    $fixtures = @($script:ZigFixtures)
    $script:ZigFixtures = $null
    if ($fixtures.Count -eq 0) { return }
    if (-not (Test-FlagshipZigFixtureExecutionEnabled)) {
        foreach ($fixture in $fixtures) {
            Write-Host "ZIG-FIXTURE-EXECUTION-SKIPPED [$($fixture.Filter)]: deferred to the mandatory full Zig suite in the tests job."
        }
        return
    }

    $filterArguments = @($fixtures | ForEach-Object { "-Dtest-filter=$($_.Filter)" })
    # Install into a prefix of its own: the filtered executable must not replace
    # a full-suite one in zig-out\bin.
    $installPrefix = Join-Path $RepoRoot '.zig-cache\flagship-fixtures'
    $testExecutable = Join-Path $installPrefix 'bin\ghostty-test.exe'
    $problems = [Collections.Generic.List[string]]::new()
    $buildExitCode = 1
    $runExitCode = 1
    $runOutput = ''
    Remove-Item -LiteralPath $testExecutable -Force -ErrorAction Ignore
    Push-Location $RepoRoot
    try {
        & (Join-Path $RepoRoot 'scripts\dev-windows.cmd') `
            zig build -Demit-test-exe=true -Demit-exe=false --prefix $installPrefix @filterArguments | Out-Host
        $buildExitCode = $LASTEXITCODE
        if ($buildExitCode -eq 0) {
            # The runner writes UTF-8 and test names are not all ASCII.
            $previousEncoding = [Console]::OutputEncoding
            try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
            try {
                $runOutput = (& $testExecutable 2>&1 | ForEach-Object { "$_" }) -join "`n"
                $runExitCode = $LASTEXITCODE
            }
            finally {
                try { [Console]::OutputEncoding = $previousEncoding } catch { }
            }
        }
    }
    finally {
        Pop-Location
    }
    if ($buildExitCode -ne 0) {
        $problems.Add("The batched Zig fixture build failed with exit code $buildExitCode (filters: $($fixtures.Filter -join ', ')).")
    }
    else {
        foreach ($problem in (Get-ZigFixtureProblems -Fixtures $fixtures -Output $runOutput -ExitCode $runExitCode)) {
            $problems.Add($problem)
        }
    }
    foreach ($problem in $problems) {
        Add-ContractFailure `
            -Description $problem `
            -SourceFragment $script:CurrentContractFragment
    }
}

function Get-YamlLiteralRunScript {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $Source
    )

    $match = [regex]::Match($Content, '(?ms)^        run:[ \t]*\|[ \t]*\r?\n(?<body>.*)\z')
    if (-not $match.Success) { throw "Literal workflow run block not found: $Source" }
    $scriptLines = @(
        foreach ($line in ($match.Groups['body'].Value -split '\r?\n')) {
            if ($line.Length -eq 0) { ''; continue }
            if (-not $line.StartsWith('          ', [StringComparison]::Ordinal)) {
                throw "Literal workflow run block has unexpected indentation: $Source"
            }
            $line.Substring(10)
        }
    )
    ($scriptLines -join "`n").TrimEnd([char[]]"`n")
}

function ConvertTo-CanonicalText {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    (($Text -replace "`r`n", "`n") -replace "`r", "`n").
        TrimEnd([char[]]"`n")
}

function Get-CanonicalTextSha256 {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $Text)

    $normalized = ConvertTo-CanonicalText -Text $Text
    $sha256 = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($normalized)
        return (([BitConverter]::ToString($sha256.ComputeHash($bytes))) -replace
            '-', '').ToLowerInvariant()
    }
    finally {
        $sha256.Dispose()
    }
}

function Get-PowerShellBlockText {
    param(
        [Parameter(Mandatory)] [string] $Content,
        [Parameter(Mandatory)] [string] $HeaderPattern
    )

    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput(
        $Content,
        [ref]$tokens,
        [ref]$errors
    )
    if ($errors.Count -ne 0) { throw "PowerShell contract source does not parse: $($errors[0].Message)" }
    $blocks = @($ast.FindAll({
        param($node)
        ($node -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
            $node -is [System.Management.Automation.Language.IfStatementAst] -or
            $node -is [System.Management.Automation.Language.ForEachStatementAst]) -and
            $node.Extent.Text -match $HeaderPattern
    }, $true))
    if ($blocks.Count -ne 1) { throw "Expected exactly one PowerShell block for '$HeaderPattern'; found $($blocks.Count)." }
    $blocks[0].Extent.Text
}

function Get-HistoryGuardedScriptBody {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst] $Ast,
        [Parameter(Mandatory)] [string] $Harness
    )

    # Unwrap only the metadata guard's root envelope. All original ownership
    # checks must still compare direct children of this one effective body.
    $rootStatements = @($Ast.EndBlock.Statements)
    $rootTries = @($rootStatements | Where-Object {
        $_ -is [System.Management.Automation.Language.TryStatementAst]
    })
    if ($null -ne $Ast.BeginBlock -or $null -ne $Ast.ProcessBlock -or
        $null -ne $Ast.CleanBlock -or $null -ne $Ast.DynamicParamBlock -or
        $Ast.EndBlock.Unnamed -ne $true -or
        ($null -ne $Ast.EndBlock.Traps -and $Ast.EndBlock.Traps.Count -ne 0) -or
        $rootStatements.Count -ne 3 -or $rootTries.Count -ne 1 -or
        -not [object]::ReferenceEquals($rootTries[0], $rootStatements[2])) {
        throw "$Harness must own exactly one outer root history-guard try after its import and start guard."
    }

    $import = $rootStatements[0]
    if ($import -isnot [System.Management.Automation.Language.PipelineAst] -or
        $import.Background -or $import.PipelineElements.Count -ne 1 -or
        $import.PipelineElements[0] -isnot [System.Management.Automation.Language.CommandAst]) {
        throw "$Harness must import the history guard directly at the root."
    }
    $importCommand = $import.PipelineElements[0]
    if ($importCommand.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Dot -or
        $importCommand.Redirections.Count -ne 0 -or $importCommand.CommandElements.Count -ne 1 -or
        $importCommand.CommandElements[0] -isnot [System.Management.Automation.Language.ParenExpressionAst]) {
        throw "$Harness must dot-source the history guard directly at the root."
    }
    $importPath = $importCommand.CommandElements[0].Pipeline
    if ($importPath -isnot [System.Management.Automation.Language.PipelineAst] -or
        $importPath.Background -or $importPath.PipelineElements.Count -ne 1 -or
        $importPath.PipelineElements[0] -isnot [System.Management.Automation.Language.CommandAst]) {
        throw "$Harness must resolve the history guard import with Join-Path."
    }
    $joinPath = $importPath.PipelineElements[0]
    if ($joinPath.GetCommandName() -cne 'Join-Path' -or
        $joinPath.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Unknown -or
        $joinPath.Redirections.Count -ne 0 -or $joinPath.CommandElements.Count -ne 3 -or
        $joinPath.CommandElements[1] -isnot [System.Management.Automation.Language.VariableExpressionAst] -or
        $joinPath.CommandElements[1].VariablePath.UserPath -cne 'PSScriptRoot' -or
        $joinPath.CommandElements[2] -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or
        $joinPath.CommandElements[2].Value -cne '..\..\scripts\windows-harness-history.ps1') {
        throw "$Harness must import the shared history guard from its repository path."
    }

    $start = $rootStatements[1]
    if ($start -isnot [System.Management.Automation.Language.AssignmentStatementAst] -or
        $start.Operator -ne [System.Management.Automation.Language.TokenKind]::Equals -or
        $start.Left -isnot [System.Management.Automation.Language.VariableExpressionAst] -or
        $start.Left.VariablePath.UserPath -cne 'windowsHarnessHistoryGuard' -or
        $start.Right -isnot [System.Management.Automation.Language.PipelineAst] -or
        $start.Right.Background -or $start.Right.PipelineElements.Count -ne 1 -or
        $start.Right.PipelineElements[0] -isnot [System.Management.Automation.Language.CommandAst]) {
        throw "$Harness must assign its start guard directly at the root before the outer try."
    }
    $startCommand = $start.Right.PipelineElements[0]
    $startElements = @($startCommand.CommandElements)
    if (@(Get-NamedCommands -Ast $Ast -Name 'Start-WindowsHarnessHistoryGuard').Count -ne 1 -or
        $startCommand.GetCommandName() -cne 'Start-WindowsHarnessHistoryGuard' -or
        $startCommand.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Unknown -or
        $startCommand.Redirections.Count -ne 0 -or $startElements.Count -ne 3 -or
        $startElements[1] -isnot [System.Management.Automation.Language.CommandParameterAst] -or
        $startElements[1].ParameterName -cne 'Harness' -or $null -ne $startElements[1].Argument -or
        $startElements[2] -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or
        $startElements[2].Value -cne $Harness) {
        throw "$Harness must start exactly one history guard for its own harness name."
    }

    $outerTry = $rootTries[0]
    if ($outerTry.CatchClauses.Count -ne 0 -or $null -eq $outerTry.Finally -or
        ($null -ne $outerTry.Finally.Traps -and $outerTry.Finally.Traps.Count -ne 0) -or
        $outerTry.Finally.Statements.Count -ne 1) {
        throw "$Harness must have no outer catch and only the history assertion in its outer finally."
    }
    $assertion = $outerTry.Finally.Statements[0]
    if ($assertion -isnot [System.Management.Automation.Language.PipelineAst] -or
        $assertion.Background -or $assertion.PipelineElements.Count -ne 1 -or
        $assertion.PipelineElements[0] -isnot [System.Management.Automation.Language.CommandAst]) {
        throw "$Harness must assert its history guard directly in the outer finally."
    }
    $assertCommand = $assertion.PipelineElements[0]
    $assertElements = @($assertCommand.CommandElements)
    if (@(Get-NamedCommands -Ast $Ast -Name 'Assert-WindowsHarnessHistoryGuard').Count -ne 1 -or
        $assertCommand.GetCommandName() -cne 'Assert-WindowsHarnessHistoryGuard' -or
        $assertCommand.InvocationOperator -ne [System.Management.Automation.Language.TokenKind]::Unknown -or
        $assertCommand.Redirections.Count -ne 0 -or $assertElements.Count -ne 3 -or
        $assertElements[1] -isnot [System.Management.Automation.Language.CommandParameterAst] -or
        $assertElements[1].ParameterName -cne 'Guard' -or $null -ne $assertElements[1].Argument -or
        $assertElements[2] -isnot [System.Management.Automation.Language.VariableExpressionAst] -or
        $assertElements[2].VariablePath.UserPath -cne 'windowsHarnessHistoryGuard') {
        throw "$Harness must finally assert exactly Assert-WindowsHarnessHistoryGuard -Guard `$windowsHarnessHistoryGuard."
    }
    return $outerTry.Body
}

function Test-DirectStatementBlockChild {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node,
        [Parameter(Mandatory)] [System.Management.Automation.Language.StatementBlockAst] $StatementBlock
    )

    $ancestor = $Node.Parent
    while ($null -ne $ancestor -and $ancestor -isnot [System.Management.Automation.Language.StatementBlockAst]) {
        if ($ancestor -isnot [System.Management.Automation.Language.PipelineAst] -and
            $ancestor -isnot [System.Management.Automation.Language.AssignmentStatementAst] -and
            $ancestor -isnot [System.Management.Automation.Language.CommandExpressionAst]) {
            return $false
        }
        $ancestor = $ancestor.Parent
    }
    [object]::ReferenceEquals($ancestor, $StatementBlock)
}

function Get-DirectStatementBlockChild {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node,
        [Parameter(Mandatory)] [System.Management.Automation.Language.StatementBlockAst] $StatementBlock
    )

    if (-not (Test-DirectStatementBlockChild -Node $Node -StatementBlock $StatementBlock)) {
        return $null
    }

    $statement = $Node
    $ancestor = $Node.Parent
    while ($null -ne $ancestor -and $ancestor -isnot [System.Management.Automation.Language.StatementBlockAst]) {
        $statement = $ancestor
        $ancestor = $ancestor.Parent
    }
    if (-not [object]::ReferenceEquals($ancestor, $StatementBlock)) { return $null }
    return $statement
}

function Get-MemberExpressionName {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.MemberExpressionAst] $Node)

    return ([string] $Node.Member.Value).Trim()
}

function Get-NamedFunctionDefinitions {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast,
        [Parameter(Mandatory)] [string] $Name
    )

    return @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq $Name
    }, $true))
}

function Get-NamedCommands {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast,
        [Parameter(Mandatory)] [string] $Name
    )

    return @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.GetCommandName() -eq $Name
    }, $true))
}

function Get-NamedMemberExpressions {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast,
        [Parameter(Mandatory)] [string] $Name,
        [switch] $InvocationOnly
    )

    return @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.MemberExpressionAst] -and
            (-not $InvocationOnly -or
                $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst]) -and
            (Get-MemberExpressionName -Node $node) -eq $Name
    }, $true))
}

function Get-ExpressionRootVariableName {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node)

    while ($Node -is [System.Management.Automation.Language.MemberExpressionAst] -or
        $Node -is [System.Management.Automation.Language.ParenExpressionAst]) {
        if ($Node -is [System.Management.Automation.Language.MemberExpressionAst]) {
            $Node = $Node.Expression
        } else {
            $pipelineElements = @($Node.Pipeline.PipelineElements)
            if ($pipelineElements.Count -ne 1 -or
                $pipelineElements[0] -isnot
                    [System.Management.Automation.Language.CommandExpressionAst]) {
                return ''
            }
            $Node = $pipelineElements[0].Expression
        }
    }
    if ($Node -isnot [System.Management.Automation.Language.VariableExpressionAst]) {
        return ''
    }
    return ($Node.VariablePath.UserPath -split ':')[-1]
}

function Test-CommandHasStringArgument {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.CommandAst] $Command,
        [Parameter(Mandatory)] [string] $Value
    )

    return @($Command.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
            $node.Value -eq $Value
    }, $true)).Count -gt 0
}

function Get-CommandParameterArgument {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.CommandAst] $Command,
        [Parameter(Mandatory)] [string] $Name
    )

    $elements = @($Command.CommandElements)
    for ($index = 0; $index -lt $elements.Count; $index++) {
        $element = $elements[$index]
        if ($element -isnot [System.Management.Automation.Language.CommandParameterAst] -or
            $element.ParameterName -ne $Name) {
            continue
        }
        if ($null -ne $element.Argument) { return $element.Argument }
        if (($index + 1) -lt $elements.Count -and
            $elements[$index + 1] -isnot
                [System.Management.Automation.Language.CommandParameterAst]) {
            return $elements[$index + 1]
        }
        return $null
    }
    return $null
}

function Get-ContainingStatementBlock {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node)

    while ($null -ne $Node -and
        $Node -isnot [System.Management.Automation.Language.StatementBlockAst]) {
        $Node = $Node.Parent
    }
    return $Node
}

function Get-VariableExpressionName {
    param([System.Management.Automation.Language.Ast] $Node)

    if ($Node -isnot [System.Management.Automation.Language.VariableExpressionAst]) {
        return ''
    }
    return ($Node.VariablePath.UserPath -split ':')[-1]
}

function Assert-NoUnreachableStatements {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast,
        [Parameter(Mandatory)] [string] $Context
    )

    $terminatorTypes = @(
        [System.Management.Automation.Language.ReturnStatementAst],
        [System.Management.Automation.Language.ThrowStatementAst],
        [System.Management.Automation.Language.ExitStatementAst],
        [System.Management.Automation.Language.BreakStatementAst],
        [System.Management.Automation.Language.ContinueStatementAst]
    )
    foreach ($block in @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.StatementBlockAst]
    }, $true))) {
        $statements = @($block.Statements)
        for ($index = 0; $index -lt ($statements.Count - 1); $index++) {
            $statementType = $statements[$index].GetType()
            if ($terminatorTypes -contains $statementType) {
                throw "Unreachable statement after $($statementType.Name): $Context"
            }
        }
    }
}

function Test-DynamicScriptTypeName {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $TypeName)

    $typeName = ((($TypeName -split ',', 2)[0] -replace '\s', '')).ToLowerInvariant()
    return $typeName -in @(
        'scriptblock',
        'system.management.automation.scriptblock',
        'powershell',
        'system.management.automation.powershell',
        'runspace',
        'runspacefactory',
        'system.management.automation.runspaces.runspace',
        'system.management.automation.runspaces.runspacefactory'
    )
}

function Test-DynamicScriptTypeExpression {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node)

    return $Node -is [System.Management.Automation.Language.TypeExpressionAst] -and
        (Test-DynamicScriptTypeName -TypeName $Node.TypeName.FullName)
}

function Test-StrictReleaseForbiddenTypeName {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $TypeName)

    $typeName = ((($TypeName -split ',', 2)[0] -replace '\s', '')).ToLowerInvariant()
    return $typeName -in @(
        'powershell',
        'system.management.automation.powershell',
        'runspace',
        'runspacefactory',
        'initialsessionstate',
        'system.management.automation.runspaces.runspace',
        'system.management.automation.runspaces.runspacefactory',
        'system.management.automation.runspaces.initialsessionstate',
        'microsoft.csharp.csharpcodeprovider',
        'system.codedom.compiler.codedomprovider',
        'system.codedom.compiler.compilerparameters',
        'microsoft.codeanalysis.compilation',
        'microsoft.codeanalysis.csharp.csharpcompilation',
        'assembly',
        'reflection.assembly',
        'system.reflection.assembly',
        'system.reflection.emit.assemblybuilder',
        'system.reflection.emit.modulebuilder',
        'system.reflection.emit.typebuilder',
        'system.reflection.emit.methodbuilder',
        'system.reflection.emit.dynamicmethod'
    )
}

function Test-StrictReleaseForbiddenParameterName {
    param([Parameter(Mandatory)] [AllowEmptyString()] [string] $ParameterName)

    if ($ParameterName.Length -eq 0) { return $false }
    if ($ParameterName -in @('ov', 'pv', 'ev', 'wv', 'iv')) {
        return $true
    }
    foreach ($canonicalName in @(
        'OutVariable',
        'PipelineVariable',
        'ErrorVariable',
        'WarningVariable',
        'InformationVariable',
        'MemberName'
    )) {
        if ($canonicalName.StartsWith(
            $ParameterName,
            [StringComparison]::OrdinalIgnoreCase
        )) {
            return $true
        }
    }
    return $false
}

function Test-ExecutionContextRoot {
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node)

    while ($Node -is [System.Management.Automation.Language.ParenExpressionAst] -or
        $Node -is [System.Management.Automation.Language.SubExpressionAst]) {
        $pipeline = if ($Node -is [System.Management.Automation.Language.ParenExpressionAst]) {
            $Node.Pipeline
        } else {
            $statements = @($Node.SubExpression.Statements)
            if ($Node.SubExpression.Traps.Count -ne 0 -or $statements.Count -ne 1 -or
                $statements[0] -isnot [System.Management.Automation.Language.PipelineAst]) {
                return $false
            }
            $statements[0]
        }
        $elements = @($pipeline.PipelineElements)
        if ($elements.Count -ne 1 -or $elements[0] -isnot [System.Management.Automation.Language.CommandExpressionAst]) {
            return $false
        }
        $Node = $elements[0].Expression
    }
    if ($Node -isnot [System.Management.Automation.Language.VariableExpressionAst]) { return $false }
    return (($Node.VariablePath.UserPath -split ':')[-1] -eq 'ExecutionContext')
}

function Test-ExecutionContextMemberChain {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node,
        [Parameter(Mandatory)] [string[]] $Members
    )

    if ($Node -isnot [System.Management.Automation.Language.MemberExpressionAst] -or
        (Get-MemberExpressionName -Node $Node) -ne $Members[-1]) {
        return $false
    }
    if ($Members.Count -eq 1) { return Test-ExecutionContextRoot -Node $Node.Expression }
    return Test-ExecutionContextMemberChain -Node $Node.Expression -Members @($Members[0..($Members.Count - 2)])
}

function Test-ForbiddenScriptMutationNode {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Node,
        [switch] $StrictReleaseContract
    )

    if ($StrictReleaseContract -and
        $Node -is [System.Management.Automation.Language.CommandParameterAst] -and
        (Test-StrictReleaseForbiddenParameterName `
            -ParameterName $Node.ParameterName)) {
        return $true
    }
    if ($StrictReleaseContract -and
        $Node -is [System.Management.Automation.Language.TypeExpressionAst] -and
        (Test-StrictReleaseForbiddenTypeName -TypeName $Node.TypeName.FullName)) {
        return $true
    }
    if ($StrictReleaseContract -and
        $Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        (Test-StrictReleaseForbiddenTypeName -TypeName $Node.Value)) {
        return $true
    }
    if ($Node -is [System.Management.Automation.Language.ConvertExpressionAst] -and
        (($Node.Type.TypeName.FullName -replace '\s', '').ToLowerInvariant() -in @('type', 'system.type'))) {
        return $Node.Child -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or
            (Test-DynamicScriptTypeName -TypeName $Node.Child.Value)
    }
    if ($Node -is [System.Management.Automation.Language.BinaryExpressionAst] -and
        $Node.Operator -eq [System.Management.Automation.Language.TokenKind]::As -and
        $Node.Right -is [System.Management.Automation.Language.TypeExpressionAst] -and
        (($Node.Right.TypeName.FullName -replace '\s', '').ToLowerInvariant() -in @('type', 'system.type'))) {
        return $Node.Left -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or
            (Test-DynamicScriptTypeName -TypeName $Node.Left.Value)
    }
    if ($StrictReleaseContract -and
        $Node -is [System.Management.Automation.Language.VariableExpressionAst] -and
        (($Node.VariablePath.UserPath -split ':')[-1]) -in @(
            'ExecutionContext', 'PSCmdlet', 'Host', 'MyInvocation'
        )) {
        return $true
    }
    if ($Node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        (Test-DynamicScriptTypeName -TypeName $Node.Value)) {
        $isTypeConversion = $Node.Parent -is [System.Management.Automation.Language.ConvertExpressionAst] -and
            (($Node.Parent.Type.TypeName.FullName -replace '\s', '') -in @('type', 'System.Type'))
        $isGetTypeArgument = $Node.Parent -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
            (Get-MemberExpressionName -Node $Node.Parent) -eq 'GetType' -and
            @($Node.Parent.Arguments | Where-Object { [object]::ReferenceEquals($_, $Node) }).Count -eq 1
        $isAsTypeArgument = $Node.Parent -is [System.Management.Automation.Language.BinaryExpressionAst] -and
            $Node.Parent.Operator -eq [System.Management.Automation.Language.TokenKind]::As
        if ($isTypeConversion -or $isGetTypeArgument -or $isAsTypeArgument) { return $true }
    }
    if ($Node -is [System.Management.Automation.Language.VariableExpressionAst] -and
        (($Node.VariablePath.UserPath -split ':')[-1] -eq 'ExecutionContext')) {
        $ancestor = $Node.Parent
        while ($null -ne $ancestor -and $ancestor -isnot [System.Management.Automation.Language.AssignmentStatementAst]) {
            $ancestor = $ancestor.Parent
        }
        if ($ancestor -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $ancestor.Right -is [System.Management.Automation.Language.CommandExpressionAst] -and
            (Test-ExecutionContextRoot -Node $ancestor.Right.Expression)) {
            return $true
        }
    }
    if ($Node -is [System.Management.Automation.Language.TypeExpressionAst] -and
        (Test-DynamicScriptTypeExpression -Node $Node) -and
        $Node.Parent -isnot [System.Management.Automation.Language.MemberExpressionAst]) {
        return $true
    }
    if ($Node -is [System.Management.Automation.Language.MemberExpressionAst]) {
        if ($Node.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) {
            return $true
        }
        $memberName = Get-MemberExpressionName -Node $Node
        if ($Node.Extent.Text -match '(?is)TypeAccelerators.*(?:Add|Remove)\b') { return $true }
        if ($StrictReleaseContract -and
            $memberName -in @(
                'DefaultRunspace', 'SessionStateProxy',
                'SetVariable', 'GetVariable', 'RemoveVariable',
                'SessionState', 'PSVariable',
                'PSObject', 'PSBase', 'PSAdapted',
                'Members', 'Methods', 'Properties',
                'CompileAssemblyFromSource',
                'CompileAssemblyFromFile',
                'CompileAssemblyFromDom',
                'CreateCompiler', 'CreateProvider',
                'DefineDynamicAssembly', 'DefineDynamicModule',
                'DefineType', 'DefineMethod',
                'CreateType', 'CreateTypeInfo',
                'BakeByteArray', 'Emit',
                'Load', 'LoadFile', 'LoadFrom', 'UnsafeLoadFrom', 'LoadModule'
            )) {
            return $true
        }
        if ($StrictReleaseContract -and
            $Node -is
                [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
            $memberName -in @(
                'GetType',
                'GetMethod', 'GetMethods',
                'GetConstructor', 'GetConstructors',
                'GetField', 'GetFields',
                'GetProperty', 'GetProperties',
                'GetMember', 'GetMembers',
                'Invoke', 'InvokeMember', 'DynamicInvoke',
                'CreateDelegate', 'CreateInstance',
                'MakeGenericMethod', 'MakeGenericType'
            )) {
            return $true
        }
        if ($Node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
            $memberName -eq 'GetType' -and $Node.Arguments.Count -ne 0) {
            return $true
        }
        if ((Test-DynamicScriptTypeExpression -Node $Node.Expression) -and
            $memberName -in @('Create', 'CreateRunspace', 'CreatePipeline', 'CreateNestedPipeline', 'GetMethod', 'GetMethods')) {
            return $true
        }
        if ($memberName -eq 'SessionState' -and
            (Test-ExecutionContextRoot -Node $Node.Expression)) {
            return $true
        }
        # Reject access to the InvokeCommand object itself so assigning it to
        # an alias cannot bypass the direct member-chain checks.
        if ($memberName -eq 'InvokeCommand' -and
            ((Test-ExecutionContextRoot -Node $Node.Expression) -or
                (Test-ExecutionContextMemberChain -Node $Node.Expression -Members @('SessionState')))) {
            return $true
        }
        if ($memberName -eq 'InvokeProvider' -and
            ((Test-ExecutionContextRoot -Node $Node.Expression) -or
                (Test-ExecutionContextMemberChain -Node $Node.Expression -Members @('SessionState')))) {
            return $true
        }
    }
    if ($Node -is [System.Management.Automation.Language.CommandAst]) {
        $name = $Node.GetCommandName()
        if ($StrictReleaseContract -and
            $Node.InvocationOperator -in @(
                [System.Management.Automation.Language.TokenKind]::Ampersand,
                [System.Management.Automation.Language.TokenKind]::Dot
            )) {
            return $true
        }
        $leafName = if ($null -eq $name) { '' } else { ($name -split '\\')[-1] }
        return $leafName -in @('Set-Alias', 'sal', 'New-Alias', 'nal', 'Remove-Alias', 'ral', 'Import-Alias', 'ipal', 'Import-Module', 'ipmo', 'Import-PSSession', 'Add-PSSnapin', 'asnp', 'Remove-PSSnapin', 'rsnp', 'Invoke-Expression', 'iex') -or
            ($StrictReleaseContract -and
                $leafName -in @(
                    'Get-Command', 'gcm',
                    'Add-Type',
                    'Tee-Object', 'tee',
                    'Get-Member', 'gm',
                    'Get-Variable', 'gv',
                    'Set-Variable', 'sv', 'set',
                    'New-Variable', 'nv',
                    'Remove-Variable', 'rv',
                    'Clear-Variable', 'clv',
                    'Set-Item', 'si', 'Clear-Item', 'cli',
                    'Remove-Item', 'del', 'erase', 'rd', 'ri', 'rm', 'rmdir',
                    'Copy-Item', 'copy', 'cp', 'cpi',
                    'Move-Item', 'mi', 'move', 'mv',
                    'Rename-Item', 'ren', 'rni', 'Get-Item', 'gi',
                    'Set-ItemProperty', 'sp',
                    'New-ItemProperty',
                    'Clear-ItemProperty', 'clp',
                    'Remove-ItemProperty', 'rp',
                    'Copy-ItemProperty', 'cpp',
                    'Move-ItemProperty', 'mp',
                    'Rename-ItemProperty', 'rnp',
                    'Get-ItemProperty', 'gp',
                    'Get-ItemPropertyValue', 'gpv',
                    'Set-Content', 'sc', 'Add-Content', 'ac',
                    'Clear-Content', 'clc'
                )) -or
            $Node.Extent.Text -match '(?i)(?:alias|function|variable):'
    }
    if ($Node -is [System.Management.Automation.Language.AssignmentStatementAst]) {
        # Any alias:, function: or variable: target, not only one at the start
        # of the left-hand side: a type constraint ([scriptblock]${function:...})
        # or a destructuring list puts it further in.
        $providerTargets = @($Node.Left.FindAll({
            param($target)
            $target -is [System.Management.Automation.Language.VariableExpressionAst] -and
                $target.Extent.Text -match '(?i)^\$(?:\{)?(?:global:|script:|local:|private:)?(?:alias|function|variable):'
        }, $true))
        return $providerTargets.Count -ne 0 -or
            $Node.Left.Extent.Text -match '(?i)^\$(?:\{)?(?:global:|script:|local:|private:)?(?:alias|function|variable):'
    }
    return $false
}

function Assert-CommandResolutionContract {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast,
        [Parameter(Mandatory)] [System.Management.Automation.Language.Token[]] $Tokens,
        [Parameter(Mandatory)] [string] $Context,
        [string[]] $ExpectedDotSources = @(),
        [string[]] $ExpectedAmpersandCommands = @()
    )

    $mutators = @($Ast.FindAll({ param($node) Test-ForbiddenScriptMutationNode -Node $node }, $true))
    if ($mutators.Count -ne 0) { throw "Command resolution mutation is forbidden: $Context" }
    if (Test-CommandLoadingRequirement -Ast $Ast -Tokens $Tokens) {
        throw "Command-loading #requires directive or using statement is forbidden: $Context"
    }
    $dotSources = @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot
    }, $true))
    if ($dotSources.Count -ne $ExpectedDotSources.Count) { throw "Unexpected dot-source count: $Context" }
    for ($i = 0; $i -lt $ExpectedDotSources.Count; $i++) {
        if ($dotSources[$i].Extent.Text.Trim() -ne $ExpectedDotSources[$i]) {
            throw "Unexpected dot-source command: $Context"
        }
    }
    $ampersandCommands = @($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
            $node.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand
    }, $true))
    if ($ampersandCommands.Count -ne $ExpectedAmpersandCommands.Count) { throw "Unexpected call-operator count: $Context" }
    for ($i = 0; $i -lt $ExpectedAmpersandCommands.Count; $i++) {
        if ($ampersandCommands[$i].Extent.Text.Trim() -ne $ExpectedAmpersandCommands[$i]) {
            throw "Unexpected call-operator command: $Context"
        }
    }
}

function Test-CommandLoadingRequirement {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast] $Ast,
        [Parameter(Mandatory)] [System.Management.Automation.Language.Token[]] $Tokens
    )

    if ($null -ne $Ast.ScriptRequirements -and
        @($Ast.ScriptRequirements.RequiredModules).Count -ne 0) {
        return $true
    }
    # `using module` and `using assembly` load commands and types when the
    # script is parsed, like #requires -Modules; `using namespace` loads nothing.
    $loadingUsingKinds = @(
        [System.Management.Automation.Language.UsingStatementKind]::Module,
        [System.Management.Automation.Language.UsingStatementKind]::Assembly
    )
    if (@($Ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.UsingStatementAst] -and $node.UsingStatementKind -in $loadingUsingKinds
    }, $true)).Count -ne 0) {
        return $true
    }

    return @($Tokens | Where-Object {
        $_.Kind -eq [System.Management.Automation.Language.TokenKind]::Comment -and
            $_.Text -match '(?i)^#requires\b[^\r\n]*[ \t]-(?:M(?:o(?:d(?:u(?:l(?:e(?:s)?)?)?)?)?)?|P(?:S(?:S(?:n(?:a(?:p(?:i(?:n)?)?)?)?)?)?)?)(?::|[ \t]|$)'
    }).Count -ne 0
}

function Initialize-ContractFailureCollection {
    $script:ContractFailures = [Collections.Generic.List[object]]::new()
}

function Add-ContractFailure {
    param(
        [Parameter(Mandatory)] [string] $Description,
        [Parameter(Mandatory)] [string] $SourceFragment,
        [string] $Detail
    )

    $script:ContractFailures.Add([pscustomobject]@{
        Description = $Description
        SourceFragment = $SourceFragment
        Detail = $Detail
    })
}

function Invoke-ContractTable {
    param([Parameter(Mandatory)] [object[]] $Contracts)

    foreach ($contract in $Contracts) {
        try {
            switch ($contract.Kind) {
                'Text' {
                    $content = if ($contract.Content -is [scriptblock]) {
                        [string](& $contract.Content)
                    }
                    else {
                        [string]$contract.Content
                    }
                    Assert-TextContract `
                        -Content $content `
                        -Pattern $contract.Pattern `
                        -Description $contract.Description `
                        -Context $contract.File
                }
                'Workflow' {
                    Assert-WorkflowContract `
                        -Path $contract.File `
                        -Pattern $contract.Pattern `
                        -Description $contract.Description
                }
                'WorkflowAbsent' {
                    Assert-WorkflowContractAbsent `
                        -Path $contract.File `
                        -Pattern $contract.Pattern `
                        -Description $contract.Description
                }
                default {
                    throw "Unknown contract kind: $($contract.Kind)"
                }
            }
        }
        catch {
            Add-ContractFailure `
                -Description ([string]$contract.Description) `
                -SourceFragment $script:CurrentContractFragment `
                -Detail $_.Exception.Message
        }
    }
}

# Runs a script block in a fresh runspace and returns its output, or throws if it
# has not finished by the deadline (the runspace is stopped first). For harness
# code whose regression is a hang, such as a process walk that cycles.
function Invoke-ContractScriptWithDeadline {
    param(
        [Parameter(Mandatory)] [scriptblock] $Script,
        [Parameter(Mandatory)] [object[]] $Arguments,
        [Parameter(Mandatory)] [string] $HangMessage,
        [int] $TimeoutSeconds = 20
    )

    $shell = [powershell]::Create()
    try {
        [void]$shell.AddScript($Script.ToString())
        foreach ($argument in $Arguments) { [void]$shell.AddArgument($argument) }
        $pending = $shell.BeginInvoke()
        if (-not $pending.AsyncWaitHandle.WaitOne($TimeoutSeconds * 1000)) {
            $shell.Stop()
            throw $HangMessage
        }
        $output = $shell.EndInvoke($pending)
        # HadErrors is also set by an exception the script caught on purpose.
        if ($shell.Streams.Error.Count -gt 0) {
            $first = $shell.Streams.Error | Select-Object -First 1
            throw "The runspace reported $($shell.Streams.Error.Count) error(s), the first: $(($first | Out-String).Trim())"
        }
        return @($output)
    }
    finally { $shell.Dispose() }
}

# The text of a script without its comments, so a comment cannot satisfy or trip a pattern. Comments are found by
# the PowerShell tokenizer, never by a regular expression, so a `#` inside a string stays.
function Remove-PowerShellComments([string] $Text) {
    $tokens = $null; $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors.Count -ne 0) { throw 'A script does not parse.' }
    $builder = [Text.StringBuilder]::new($Text)
    foreach ($token in @($tokens | Where-Object { $_.Kind -eq 'Comment' } | Sort-Object { $_.Extent.StartOffset } -Descending)) {
        [void]$builder.Remove($token.Extent.StartOffset, $token.Extent.EndOffset - $token.Extent.StartOffset)
    }
    return $builder.ToString()
}
