# Flagship verification contracts

Versioned, machine-readable contracts for the flagship runtime rewrite.

- `scenario.schema.json`: stable scenario definition format.
- `result.schema.json`: runner output consumed by CI and baseline comparisons.
- `baseline-manifest.schema.json`: checksummed frozen-oracle inventory.
- `scenarios/`: workflow-runnable scenario definitions.
- `examples/`: format examples; hashes are placeholders, not frozen evidence.
- `baselines/`: immutable manifests tied to a base commit and verified hashes.
- `Test-VerificationContracts.ps1`: stable entry point and aggregate-failure
  runner.
- `contracts/ContractHelpers.ps1`: shared assertions, AST helpers, and the
  table-contract failure collector.
- `contracts/Contracts.*.ps1`: ordered per-target contract fragments. A thrown
  code assertion stops only its fragment; table rows continue and report every
  failed row.

Validate the contracts:

```powershell
pwsh -NoProfile -File test/windows/flagship/Test-VerificationContracts.ps1
./test/windows/flagship/Test-VerificationContracts.ps1
```

Both forms resolve fragments relative to the entry point, independent of the
caller's current directory.

### Zig fixtures

Fragments register the Zig tests they depend on with `Register-ZigFixture` (or
`Register-ZigTestsDiscoveredAndRun`, which also pins declared names). Nothing
runs while a fragment loads. After the last fragment, a local run builds the
test executable once with every registered `-Dtest-filter` (a filtered build
compiles the whole tree, so one build replaces one per fixture), runs the
executable from its own install prefix (`.zig-cache\flagship-fixtures`, so a
full-suite `zig-out\bin\ghostty-test.exe` is not replaced) and attributes each
filter from the qualified test names it prints: a filter that matches no test,
an expected test that did not run exactly once, a failed test, any nonzero
exit, and a test that matches no filter (an unfiltered executable) are each
reported. CI skips the build because the
mandatory full Zig suite in the same job covers it, but it still runs the
judge on synthetic output at the end of `Contracts.20-Zig.ps1`.

## Regenerating protected workflow digests

`contracts/Contracts.80-Release.ps1` freezes three canonical SHA-256 values: the
full release and readiness workflows and the composite action file
`.github/actions/release-preflight/action.yml`. A legitimate edit requires
semantic review of the full file before replacing its digest.

From the repository root, calculate the candidate values with the
canonicalization the contracts use. The names are those of the variables near
the top of `Contracts.80-Release.ps1`:

```powershell
$repoRoot = (Resolve-Path '.').Path
. (Join-Path $repoRoot 'test/windows/flagship/contracts/ContractHelpers.ps1')

$files = [ordered]@{
    releasePreflightActionSha256 = '.github/actions/release-preflight/action.yml'
    releaseWorkflowSha256 = '.github/workflows/release.yml'
    readinessWorkflowSha256 = '.github/workflows/release-readiness.yml'
}
foreach ($name in $files.Keys) {
    '{0} = {1}' -f $name, (Get-CanonicalTextSha256 -Text (Get-Content -LiteralPath (Join-Path $repoRoot $files[$name]) -Raw))
}
```

On an unedited tree the three printed values equal the three committed ones.
Update only the corresponding values near the top of
`Contracts.80-Release.ps1`. A `release.yml` edit also re-pins its value in
`Contracts.90-Workflows.ps1`'s `$frozenSetSha256`, which must equal
Contracts.80's `$releaseWorkflowSha256`. Then rerun the contract entry point.

Hosted Windows CI runs the x64 portable smoke through
`Invoke-PortableSmoke.ps1`. The full composite runs only on opted-in
manual dispatches (`run_interactive_win11=true`) on the unlocked
self-hosted runner labeled `noctty-interactive`; no standing runner
exists, so the machine is registered ephemerally when someone chooses to
run it. No release or check requires it (the maintainer's decision,
2026-11-22). Fork pull requests never execute on that runner.
The job fails unless the runner is Windows 11 x64, non-system, attached to the
active console session with an Explorer shell, on the `Default` input desktop,
and checked out at the exact workflow SHA. Its name, user, session, exact
commit, workflow run, and machine are persisted as a provenance artifact. This
narrows accidental runner drift; the self-hosted machine remains an explicit CI
trust boundary and is registered ephemerally, only for an optional run.
