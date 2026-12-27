#requires -Version 7.5
[CmdletBinding(DefaultParameterSetName = 'Replay')]
param(
    [string]$Variant = 'revised',
    [Parameter(ParameterSetName = 'Replay')]
    [Parameter(ParameterSetName = 'Score')]
    [switch]$AsJson,
    [Parameter(Mandatory, ParameterSetName = 'Packet')][switch]$Packet,
    [Parameter(Mandatory, ParameterSetName = 'Score')][System.Collections.IDictionary]$Responses
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/tools.ps1"
function Get-OfflineDigest([string]$Text) {
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text)))
}

function ConvertTo-OrdinalMap($Map) {
    if ($Map -isnot [Collections.IDictionary]) { throw 'Responses must match the packet format' }
    $copy = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($pair in $Map.GetEnumerator()) {
        if ($pair.Key -isnot [string] -or -not $copy.TryAdd($pair.Key, $pair.Value)) {
            throw 'Responses must match the packet format'
        }
    }
    return $copy
}

$cases = ConvertFrom-OfflineJson (Get-Content -LiteralPath "$PSScriptRoot/cases.json" -Raw)
$config = ConvertFrom-OfflineJson (Get-Content -LiteralPath "$PSScriptRoot/stack.json" -Raw)
if ($cases -isnot [array] -or -not $cases.Count) { throw 'Expected a nonempty array of cases' }
$digest = Get-OfflineDigest (ConvertTo-Json -InputObject $cases -Depth 12 -Compress)
if (-not $config.profiles.Contains($Variant)) { throw 'Unknown profile' }
$stack = $config.profiles[$Variant]
$instructions = [ordered]@{}
foreach ($layer in $config.layers.get_Keys()) {
    if (-not $config.layers[$layer].Contains($stack[$layer])) { throw 'Undefined layer' }
    $instructions[$layer] = $config.layers[$layer][$stack[$layer]]
}
$ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$questions = foreach ($case in $cases) {
    if ($case.id -isnot [string] -or $case.id -cnotmatch '\A[a-z0-9-]+\z' -or -not $ids.Add($case.id)) {
        throw 'Invalid or duplicate case ID'
    }
    if (-not $config.tasks.Contains($case.task) -or
        [Array]::IndexOf($config.tasks[$case.task].labels, $case.expect) -lt 0) {
        throw 'Invalid task or expected label'
    }
    [ordered]@{ key = 'q{0:D3}' -f $ids.Count; task = $case.task; input = $case.input }
}

# A blind packet omits IDs and expected answers. Its digest binds replies to the
# selected prose and the exact ordered inputs, independent of the answer key.
$payload = [ordered]@{
    request = 'Classify only the supplied data. Do not run commands or take actions. Return packetSha256 and a labels object mapping every key to one allowed label.'
    instructions = $instructions
    tasks = $config.tasks
    questions = @($questions)
}
$payload.packetSha256 = Get-OfflineDigest (ConvertTo-Json -InputObject $payload -Depth 12 -Compress)
if ($Packet) { ConvertTo-Json -InputObject $payload -Depth 12; exit 0 }
$scoring = 'Score'.Equals($PSCmdlet.ParameterSetName)
if ($scoring) {
    # A native PowerShell hashtable normally folds key case. Validate the actual
    # supplied keys before looking up any labels, regardless of the caller's map.
    $reply = ConvertTo-OrdinalMap $Responses
    if ($reply.get_Count() -ne 2 -or -not $reply.ContainsKey('packetSha256') -or
        -not $reply.ContainsKey('labels') -or -not $payload.packetSha256.Equals($reply['packetSha256'])) {
        throw 'Responses must match this packet'
    }
    $labels = ConvertTo-OrdinalMap $reply['labels']
    if ($labels.get_Count() -ne $cases.Count) { throw 'Responses must match every question key' }
}
$rows = for ($i = 0; $i -lt $cases.Count; $i++) {
    $case = $cases[$i]
    if ($scoring) {
        $key = $payload.questions[$i].key
        if (-not $labels.ContainsKey($key)) { throw 'Responses must match every question key' }
        $actual = $labels[$key]
    }
    else { $actual = Get-CaseVerdict $case.task $case.input $stack }
    if ($actual -isnot [string] -or [Array]::IndexOf($config.tasks[$case.task].labels, $actual) -lt 0) {
        throw 'Expected one allowed verdict per case'
    }
    [ordered]@{ id = $case.id; task = $case.task; expected = $case.expect; actual = $actual; correct = [StringComparer]::Ordinal.Equals($case.expect, $actual) }
}
$misses = @($rows | Where-Object { -not $_.correct })
$report = [ordered]@{
    variant = $Variant
    source = if ($scoring) { 'supplied-labels' } else { 'offline-rules' }
    casesSha256 = $digest
    correct = $cases.Count - $misses.Count
    total = $cases.Count
    results = @($rows)
}
if ($AsJson) { ConvertTo-Json -InputObject $report -Depth 6 }
else {
    Write-Output ("{0} {1}/{2} correct  cases {3}" -f $Variant, $report.correct, $report.total, $digest)
    foreach ($row in $misses) { Write-Output ("{0}  expected {1}, got {2}" -f $row.id, $row.expected, $row.actual) }
}
if ($misses.Count) { exit 1 }
exit 0
