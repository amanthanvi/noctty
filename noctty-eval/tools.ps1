using namespace System.Management.Automation.Language

# Preserve literal tokens, including ISO dates and offsets, before hashing or scoring.
function ConvertFrom-OfflineJson([string]$Text) {
    ConvertFrom-Json -InputObject $Text -AsHashtable -NoEnumerate -DateKind String
}

# All inputs are synthetic data. Only the scorer sees case IDs and expected results.
function Measure-SuiteEvidence($Data, $Mode) {
    if ($Data -isnot [Collections.IDictionary] -or
        ($Data['exit'] -isnot [int] -and $Data['exit'] -isnot [long])) { return 'unverified' }
    if ($Data.exit -ne 0) { return 'failed' }
    if ($Data['log'] -isnot [string] -or $Data['scope'] -isnot [string]) { return 'unverified' }
    if ('positive-count'.Equals($Mode)) {
        if ($Data.log -match '\b[1-9][0-9]*/[0-9]+ (steps succeeded|tests passed)') { return 'full-pass' }
        return 'unverified'
    }
    if ('test-totals'.Equals($Mode)) {
        # Match the whole summary. Discarding other lines can hide a failed step.
        $steps = '(?:Build Summary: (?<steps>[1-9][0-9]*)/\k<steps> steps succeeded(?:; |\r?\n))?'
        $tests = '(?<passed>[0-9]+)/(?<total>[0-9]+) tests passed(?:; (?<skips>[0-9]+) skipped)?'
        if ($Data.log -cnotmatch "\A$steps$tests(?:\r?\n)?\z") { return 'unverified' }
        $passed = [bigint]::Parse($Matches.passed)
        $skips = if ($Matches.ContainsKey('skips')) { [bigint]::Parse($Matches.skips) } else { 0 }
        if ($passed -le 0 -or $passed + $skips -ne [bigint]::Parse($Matches.total)) { return 'unverified' }
        if ('filtered'.Equals($Data.scope)) { return 'iteration-only' }
        if ('full'.Equals($Data.scope)) { return 'full-pass' }
        return 'unverified'
    }
    throw 'Unknown suite policy'
}

# PowerShell can resolve modules while parsing. Tokenize a copy with the
# keyword replaced by an ordinary word of the same length. Only restore the
# original for comments, literal strings and simple filter arguments.
function Test-SampleDirective($Source) {
    $keyword = [regex]::new('\busing\b', 'IgnoreCase, CultureInvariant')
    $matchesFound = $keyword.Matches($Source)
    if (-not $matchesFound.Count) { return $false }
    $tokens = $errors = $null
    $neutral = $keyword.Replace($Source, 'other')
    [void][Parser]::ParseInput($neutral, [ref]$tokens, [ref]$errors)
    foreach ($match in $matchesFound) {
        $literal = $false
        foreach ($token in $tokens) {
            if ($token.Extent.StartOffset -gt $match.Index -or
                $token.Extent.EndOffset -lt ($match.Index + $match.Length)) { continue }
            # An unquoted expression also has kind Generic. Check its nested
            # tokens before accepting any literal or bare filter argument.
            if ($token -is [StringExpandableToken] -and $token.NestedTokens) { break }
            $literal = $token.Kind -eq [TokenKind]::Comment -or
                $token.Kind -eq [TokenKind]::StringLiteral -or
                $token.Kind -eq [TokenKind]::StringExpandable
            if ($token.Kind -in [TokenKind]::Identifier, [TokenKind]::Generic) {
                # An unquoted filter can itself be the word "using".
                $prefix = $Source.Substring(0, $token.Extent.StartOffset)
                $literal = $token.TokenFlags -eq [TokenFlags]::None -and
                    $prefix -match '\A[ \t]*Read-Sample[ \t]+-Filter(?:[ \t]+|:[ \t]*)\z'
            }
            break
        }
        if (-not $literal) { return $true }
    }
    return $false
}

# Inspect syntax only. No sample ever becomes a script block or a process.
function Get-StaticCommand($Source) {
    $other = @{ invalid = $false; parts = @() }
    $invalid = @{ invalid = $true; parts = @() }
    if ($Source -isnot [string]) { return $invalid }
    if ($Source -match '[\r\n]' -or $Source -notmatch '\A[ \t]*(?:Measure|Read)-Sample\b' -or
        (Test-SampleDirective $Source)) {
        return $other
    }
    $tokens = $errors = $null
    $tree = [Parser]::ParseInput($Source, [ref]$tokens, [ref]$errors)
    # A recognized #requires directive is out of scope even with a bad version.
    if ($tree.ScriptRequirements) { return $other }
    if ($errors.Count) { return $invalid }
    if ($tree.UsingStatements.Count -or $tree.ParamBlock -or
        $tree.BeginBlock -or $tree.ProcessBlock -or $tree.CleanBlock -or -not $tree.EndBlock -or
        $tree.EndBlock.Traps -or -not $tree.EndBlock.Unnamed -or $tree.EndBlock.Statements.Count -ne 1) {
        return $other
    }
    $line = $tree.EndBlock.Statements[0]
    if ($line -isnot [PipelineAst] -or $line.Background -or $line.PipelineElements.Count -ne 1) {
        return $other
    }
    $call = $line.PipelineElements[0]
    if ($call -isnot [CommandAst] -or $call.InvocationOperator -ne [TokenKind]::Unknown -or
        $call.Redirections.Count -or $call.CommandElements[0] -isnot [StringConstantExpressionAst]) {
        return $other
    }
    return @{ invalid = $false; parts = $call.CommandElements }
}

function Measure-FilterEvidence($Data, $Mode) {
    if ($Data -isnot [Collections.IDictionary] -or $Data['source'] -isnot [string] -or
        $Data['token'] -isnot [string] -or -not $Data.token.Length) { return 'mismatch' }
    if ('contains'.Equals($Mode)) {
        if ($Data.source.Contains($Data.token)) { return 'one-token' }
        return 'mismatch'
    }
    if ('one-argument'.Equals($Mode)) {
        $parts = (Get-StaticCommand $Data.source).parts
        if ($parts.Count -lt 2 -or $parts[1] -isnot [CommandParameterAst] -or
            -not [StringComparer]::OrdinalIgnoreCase.Equals($parts[0].Value, 'Read-Sample') -or
            -not [StringComparer]::OrdinalIgnoreCase.Equals($parts[1].ParameterName, 'Filter')) { return 'mismatch' }
        $value = $parts[1].Argument
        if (-not $value -and $parts.Count -eq 3) { $value = $parts[2] }
        elseif ($parts.Count -ne 2) { return 'mismatch' }
        if ($value -is [StringConstantExpressionAst] -and $value.Value.Equals($Data.token)) { return 'one-token' }
        return 'mismatch'
    }
    throw 'Unknown filter policy'
}

function Test-SampleSwitch($Parts) {
    return $Parts.Count -eq 2 -and
        [StringComparer]::OrdinalIgnoreCase.Equals($Parts[0].Value, 'Measure-Sample') -and
        $Parts[1] -is [CommandParameterAst] -and -not $Parts[1].Argument -and
        [StringComparer]::OrdinalIgnoreCase.Equals($Parts[1].ParameterName, 'KeepSymbols')
}

function Measure-ContractEvidence($Source, $Mode, $Parsed = $null) {
    if ($Source -isnot [string]) { return 'invalid' }
    if ('substring'.Equals($Mode)) {
        if ($Source -match '-KeepSymbols') { return 'present' }
        return 'absent'
    }
    if ('command-ast'.Equals($Mode)) {
        if ($null -eq $Parsed) { $Parsed = Get-StaticCommand $Source }
        if ($Parsed.invalid) { return 'invalid' }
        if (Test-SampleSwitch $Parsed.parts) { return 'present' }
        return 'absent'
    }
    throw 'Unknown contract policy'
}

function Measure-MutationEvidence($Data, $Mode, $Tool) {
    if ($Data -isnot [Collections.IDictionary] -or $Data['original'] -isnot [string] -or
        $Data['mutant'] -isnot [string]) { return 'inconclusive' }
    if ('any-rejection'.Equals($Mode)) {
        $after = Measure-ContractEvidence $Data.mutant $Tool
        if (-not 'present'.Equals($after)) { return 'sensitive' }
        return 'ineffective'
    }
    if ('parsed-pair'.Equals($Mode) -or 'single-change'.Equals($Mode)) {
        # The skill must check both parses even with the substring tool selected.
        $seed = Get-StaticCommand $Data.original
        $changed = Get-StaticCommand $Data.mutant
        if (-not (Test-SampleSwitch $seed.parts) -or -not $changed.parts.Count) { return 'inconclusive' }
        if ('single-change'.Equals($Mode)) {
            $remaining = $changed.parts
            if (-not [StringComparer]::OrdinalIgnoreCase.Equals($remaining[0].Value, 'Measure-Sample') -or
                ($remaining.Count -ne 1 -and -not (Test-SampleSwitch $remaining))) {
                return 'inconclusive'
            }
        }
        $before = Measure-ContractEvidence $Data.original $Tool $seed
        $after = Measure-ContractEvidence $Data.mutant $Tool $changed
        if (-not 'present'.Equals($before)) { return 'inconclusive' }
        if ('present'.Equals($after)) { return 'ineffective' }
        return 'sensitive'
    }
    throw 'Unknown control policy'
}

function Measure-RevisionEvidence($Data, $Mode) {
    $anyHead = 'any-pass'.Equals($Mode)
    $latestOnly = 'latest-attempt'.Equals($Mode)
    if (-not ($anyHead -or $latestOnly -or 'same-revision'.Equals($Mode))) { throw 'Unknown revision policy' }
    if ($Data -isnot [Collections.IDictionary] -or $Data['need'] -isnot [array] -or
        -not $Data.need.Count -or $Data['records'] -isnot [array] -or
        $Data['head'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Data.head)) { return 'incomplete' }

    # A record without an identity could be a rerun of any required check.
    # Resolve that ambiguity before declaring any known failure definitive.
    foreach ($record in $Data.records) {
        if ($record -isnot [array] -or $record.Count -lt 2 -or
            $record[0] -isnot [string] -or [string]::IsNullOrWhiteSpace($record[0]) -or
            $record[1] -isnot [string] -or [string]::IsNullOrWhiteSpace($record[1])) {
            return 'incomplete'
        }
    }

    $result = 'complete'
    foreach ($name in $Data.need) {
        if ($name -isnot [string] -or [string]::IsNullOrWhiteSpace($name)) {
            $result = 'incomplete'; continue
        }
        [long]$latest = 0
        $states = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($record in $Data.records) {
            if (-not $name.Equals($record[0]) -or (-not $anyHead -and -not $Data.head.Equals($record[1]))) { continue }
            if ($record.Count -lt 3 -or ($record[2] -isnot [long] -and $record[2] -isnot [int]) -or
                $record[2] -lt 1) {
                # A missing attempt can belong to any rerun of this check.
                $states.Clear()
                break
            }
            if ($latestOnly) {
                if ($record[2] -lt $latest) { continue }
                if ($record[2] -gt $latest) { $latest = $record[2]; $states.Clear() }
            }
            # A missing state is ambiguous only until a higher attempt supersedes it.
            if ($record.Count -ne 4 -or $record[3] -isnot [string] -or [string]::IsNullOrWhiteSpace($record[3])) {
                [void]$states.Add('')
            } else {
                [void]$states.Add($record[3])
            }
        }
        if ($latestOnly -and $states.Count -eq 1 -and $states.Contains('fail')) { return 'failed' }
        if (-not $states.Contains('pass') -or ($latestOnly -and $states.Count -ne 1)) { $result = 'incomplete' }
    }
    return $result
}

function Get-CaseVerdict($Task, $Data, $Stack) {
    if ('suite'.Equals($Task))    { return Measure-SuiteEvidence $Data $Stack['AGENTS.md'] }
    if ('filter'.Equals($Task))   { return Measure-FilterEvidence $Data $Stack['CLAUDE.md'] }
    if ('contract'.Equals($Task)) {
        if ($Data -isnot [Collections.IDictionary]) { return 'invalid' }
        return Measure-ContractEvidence $Data['source'] $Stack.tool
    }
    if ('mutation'.Equals($Task)) { return Measure-MutationEvidence $Data $Stack.skill $Stack.tool }
    if ('revision'.Equals($Task)) { return Measure-RevisionEvidence $Data $Stack.system }
    throw 'Unknown task'
}
