#requires -Version 7.5
[CmdletBinding()]
param([switch]$Table)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/tools.ps1"
$runner = "$PSScriptRoot/run.ps1"
$digest = '9EFA97415C4F751951EFFD754F594CD20E5E35DC3AA381D717D50F191C627ADC'
$profiles = [ordered]@{ baseline = 16; structured = 36; revised = 40 }
$cases = ConvertFrom-OfflineJson (Get-Content -LiteralPath "$PSScriptRoot/cases.json" -Raw)
$reports = @{}
foreach ($variant in $profiles.get_Keys()) {
    $json = & $runner -Variant $variant -AsJson
    $code = $LASTEXITCODE
    $report = ConvertFrom-OfflineJson $json
    # A preview may use edited cases, but every profile must see the same inputs.
    if ($reports.Count -eq 0) { $runDigest = $report.casesSha256 }
    if (-not $runDigest.Equals($report.casesSha256) -or -not 'offline-rules'.Equals($report.source) -or
        -not $variant.Equals($report.variant) -or
        $report.total -ne $cases.Count -or $report.results.Count -ne $cases.Count -or
        $code -ne [int]($report.correct -lt $report.total)) {
        throw "Inconsistent comparison report for $variant"
    }
    if (-not $Table -and (-not $digest.Equals($runDigest) -or $report.correct -ne $profiles[$variant])) {
        throw "Frozen comparison changed for $variant"
    }
    $reports[$variant] = $report.results
}

$rows = for ($i = 0; $i -lt $reports.revised.Count; $i++) {
    $a = $reports.baseline[$i]
    $b = $reports.structured[$i]
    $c = $reports.revised[$i]
    foreach ($result in $a, $b, $c) {
        if (-not $cases[$i].id.Equals($result.id) -or -not $cases[$i].task.Equals($result.task) -or
            -not $cases[$i].expect.Equals($result.expected)) {
            throw "Misaligned comparison at row $($i + 1)"
        }
    }
    if (-not $Table -and (($a.correct -and -not $b.correct) -or -not $c.correct)) {
        throw "Regression between profiles for $($c.id)"
    }
    [pscustomobject][ordered]@{
        task = $c.task; id = $c.id; expected = $c.expected
        baseline = $a.actual; structured = $b.actual; revised = $c.actual
    }
}
$tableText = ($rows | ConvertTo-Csv -Delimiter "`t" -UseQuotes Never -NoTypeInformation) -join "`n"
if ($Table) { Write-Output $tableText; exit 0 }
$saved = (Get-Content -LiteralPath "$PSScriptRoot/evidence.tsv" -Raw).Replace("`r`n", "`n").TrimEnd("`n")
if (-not [StringComparer]::Ordinal.Equals($saved, $tableText)) { throw 'Per-case evidence changed' }

# Additional probes are outside the frozen score.
$stack = (ConvertFrom-OfflineJson (Get-Content -LiteralPath "$PSScriptRoot/stack.json" -Raw)).profiles.revised
$script:checks = 0
function Assert-OfflineVerdict($Task, $Data, $Expected, $Rules = $stack) {
    $actual = Get-CaseVerdict $Task $Data $Rules
    if ($actual -isnot [string] -or -not $Expected.Equals($actual)) { throw "Unexpected $Task probe result" }
    $script:checks++
}
foreach ($case in $cases) {
    if (-not 'revision'.Equals($case.task)) { continue }
    $data = $case.input
    if ($data.records.Count -gt 1 -or $data.need.Count -gt 1) {
        [Array]::Reverse($data.records)
        [Array]::Reverse($data.need)
        Assert-OfflineVerdict revision $data $case.expect
    }
}
# Identical deliveries of the current result must not look like conflicting states.
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',2,'pass'),@('y','x',2,'pass')) } complete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',2,'fail'),@('y','x',2,'fail')) } failed
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',2,'pending'),@('y','other',97,'pass')) } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('absent','y'); records=,@('y','x',10,'fail') } failed
Assert-OfflineVerdict revision @{ head='x'; need=@('y','absent'); records=,@('y','x',10,'fail') } failed
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',9,'pass'),@('y','x',10,'pending')) } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@(); records=@() } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@() } incomplete
Assert-OfflineVerdict revision @{ need=@('y'); records=@() } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',$null,'fail'),@('y','x',1,'pass')) } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',1,'pass'),@('y',$null,2,'fail')) } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@('y','x',1,'fail'),@('y',$null,2,'pass')) } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=@(@($null,'x',2,'pass'),@('y','x',1,'fail')) } incomplete
Assert-OfflineVerdict revision @{ head='x'; need=@('y'); records=,@('y','x',1) } incomplete @{system='any-pass'}
$oldMissing = @{ head='x'; need=@('y'); records=@(@('y','x',1,$null),@('y','x',2,'fail')) }
Assert-OfflineVerdict revision $oldMissing failed
[Array]::Reverse($oldMissing.records)
Assert-OfflineVerdict revision $oldMissing failed
Assert-OfflineVerdict filter @{ source='Read-Sample -Filter "$word"'; token='word' } mismatch
Assert-OfflineVerdict filter @{ source='Read-Sample -Filter "two words"'; token='two words' } one-token
Assert-OfflineVerdict filter @{ source="Read-Sample -Filter:'pane title'"; token='pane title' } one-token
Assert-OfflineVerdict filter @{ source="Read-Sample -Filter:'pane title' other"; token='pane title' } mismatch
Assert-OfflineVerdict filter @{ source='Read-Sample -Filter ''\"pane title\"'''; token='pane title' } mismatch
Assert-OfflineVerdict filter @{ source="Read-Sample -Filter:'resize (no reflow)'"; token='resize (no reflow)' } one-token
Assert-OfflineVerdict filter @{ source="Read-Sample -Filter 'pane title'# retained (sample)"; token='pane title' } one-token
Assert-OfflineVerdict filter @{ source="Read-Sample -Filter 'using module sample'"; token='using module sample' } one-token
Assert-OfflineVerdict filter @{ source='Read-Sample -Filter:using'; token='using' } one-token
Assert-OfflineVerdict filter @{ source='Read-Sample -Filter foo#requires'; token='foo#requires' } one-token
$dated = ConvertFrom-OfflineJson '{"source":"Read-Sample -Filter ''2026-12-26T12:00:00+02:00''","token":"2026-12-26T12:00:00+02:00"}'
Assert-OfflineVerdict filter $dated one-token
Assert-OfflineVerdict contract @{ source='<# Measure-Sample -KeepSymbols #>' } absent
Assert-OfflineVerdict contract @{ source='if ($false) { Measure-Sample -KeepSymbols }' } absent
Assert-OfflineVerdict contract @{ source="Measure-Sample -KeepSymbols`n" } absent
Assert-OfflineVerdict contract @{ source=@('Measure-Sample','-KeepSymbols') } invalid
Assert-OfflineVerdict contract @{ source='Measure-Sample -KeepSymbols # requires symbols (release)' } present
Assert-OfflineVerdict contract @{ source='Measure-Sample -KeepSymbols #requires -Version 7' } absent
Assert-OfflineVerdict contract @{ source='Measure-Sample -KeepSymbols #requires -Version invalid' } absent
Assert-OfflineVerdict contract @{ source='Measure-Sample -KeepSymbols <#requires symbols#>' } present
Assert-OfflineVerdict contract @{ source="Measure-Sample -KeepSymbols 'unfinished #requires" } invalid
Assert-OfflineVerdict contract @{ source='Measure-Sample <# note #>; using namespace Example' } absent
Assert-OfflineVerdict contract @{ source='Read-Sample -Filter foo$(using namespace Example)' } absent
Assert-OfflineVerdict contract @{ source='Measure-Sample (1)' } absent
Assert-OfflineVerdict contract @{ source="Measure-Sample -KeepSymbols 'a; b" } invalid
$broken = @{ original="Measure-Sample -KeepSymbols '"; mutant='Measure-Sample' }
Assert-OfflineVerdict mutation $broken inconclusive
Assert-OfflineVerdict mutation $broken inconclusive @{skill='single-change';tool='substring'}
Assert-OfflineVerdict mutation @{ original='Measure-Sample -KeepSymbols'; mutant='Read-Sample -KeepSymbols' } inconclusive @{skill='single-change';tool='substring'}
Assert-OfflineVerdict mutation @{ original='Measure-Sample -KeepSymbols'; mutant="#requires -Version 99`nMeasure-Sample" } inconclusive
Assert-OfflineVerdict mutation @{ original='Measure-Sample -KeepSymbols'; mutant='Measure-Sample -Other' } inconclusive
Assert-OfflineVerdict suite @{ log="Build Summary: 1/1 steps succeeded`r`n3/4 tests passed; 1 skipped"; scope='full'; exit=0 } full-pass
Assert-OfflineVerdict suite @{ log="Build Summary: 1/2 steps succeeded; 1 failed`n3/3 tests passed"; scope='full'; exit=0 } unverified
Assert-OfflineVerdict suite @{ log='Build Summary: 1/2 steps succeeded; 3/3 tests passed'; scope='full'; exit=0 } unverified
Assert-OfflineVerdict suite @{ log="3/3 tests passed`n1/1 tests failed"; scope='full'; exit=0 } unverified
Assert-OfflineVerdict suite @{ log='3/3 tests passed'; scope="full$([char]0x200D)"; exit=0 } unverified
Assert-OfflineVerdict suite @{ log='0/0 tests passed'; scope='full'; exit=0 } unverified
Assert-OfflineVerdict suite @{ log='24/25 tests passed; 2 skipped'; scope='full'; exit=0 } unverified

# Exercise the separate answer scorer with synthetic labels, never a provider.
$packet = ConvertFrom-OfflineJson (& $runner -Packet)
$answers = @{ packetSha256 = $packet.packetSha256; labels = @{} }
if ($packet.questions.Count -ne $cases.Count) { throw 'Missing blind questions' }
for ($i = 0; $i -lt $packet.questions.Count; $i++) {
    $question = $packet.questions[$i]
    if ($question.get_Count() -ne 3 -or -not ('q{0:D3}' -f ($i+1)).Equals($question.key) -or
        -not $question.Contains('input') -or -not $question.Contains('task')) { throw 'Check blind question format' }
    $answers.labels[$question.key] = $reports.revised[$i].actual
}
$scored = & $runner -Responses $answers -AsJson | ConvertFrom-Json -AsHashtable
if ($LASTEXITCODE -ne 0 -or $scored.correct -ne $cases.Count -or -not 'supplied-labels'.Equals($scored.source)) {
    throw 'Scorer round trip failed'
}
$first = $packet.questions[0]
$answers.labels[$first.key] = $packet.tasks[$first.task].labels |
    Where-Object { -not $_.Equals($cases[0].expect) } | Select-Object -First 1
$scored = & $runner -Responses $answers -AsJson | ConvertFrom-Json -AsHashtable
if ($LASTEXITCODE -ne 1 -or $scored.correct -ne ($cases.Count - 1)) { throw 'Scorer missed a wrong label' }
function Assert-RejectedResponse($Reply, $Variant, $Message) {
    try { $null = & $runner -Variant $Variant -Responses $Reply }
    catch { if (-not $_.Exception.Message.StartsWith($Message, [StringComparison]::Ordinal)) { throw }; return }
    throw 'Scorer accepted invalid responses'
}
Assert-RejectedResponse $answers baseline 'Responses must match'
$upper = @{}
foreach ($key in $answers.labels.get_Keys()) { $upper[$key.ToUpperInvariant()] = $answers.labels[$key] }
Assert-RejectedResponse @{packetSha256=$packet.packetSha256;labels=$upper} revised 'Responses must match'
foreach ($bad in @(('full-pass' + [char]0x200D), 'full-PASS', 'unknown', @('full-pass'))) {
    $answers.labels[$first.key] = $bad
    Assert-RejectedResponse $answers revised 'Expected one allowed verdict'
}
Write-Output "Frozen comparison and per-case evidence match. Baseline $($profiles.baseline), structured $($profiles.structured), revised $($profiles.revised) of $($cases.Count)."
Write-Output "$script:checks extra probes passed. Blind packet, wrong label, wrong profile and invalid labels checked."
exit 0
