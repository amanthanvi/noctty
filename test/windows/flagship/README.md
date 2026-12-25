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

## Updating protected workflow digests

`contracts/Contracts.80-Release.ps1` freezes nine canonical SHA-256 values:
the full release and readiness workflows, the composite action file
`.github/actions/release-preflight/action.yml`, four protected step envelopes
(the release and readiness steps that call that action, the action's own
`Validate release configuration` step, and the release workflow's
`Require successful Test workflow for release SHA` step), and the two literal
`run` bodies among them (the action's step and the Test-run gate step, which
requires no interactive run). The two
workflow steps that call the action are `uses:` steps with no `run` body, so
they have an envelope pin only. A legitimate workflow edit requires semantic
review of the full file and protected steps before replacing any digest.

After the review, run `Test-VerificationContracts.ps1`. It reports
every stale digest at once, each with the pinned value, the value it found and
the file and line of every place the pinned one is written. A `release.yml` edit
names two: its value in `Contracts.90-Workflows.ps1`'s `$frozenSetSha256` must
equal Contracts.80's `$releaseWorkflowSha256`. Replace those values, then run
it again. The mutation tests must remain green.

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
