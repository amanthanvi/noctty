# Noctty evidence eval

This offline exercise checks whether a development status report is justified by the supplied evidence. It uses synthetic test summaries, PowerShell samples and check records. Nothing in the exercise executes a sample, starts a build, calls a model or changes project settings.

## Replay

Use PowerShell 7.5 or later. The JSON reader uses `-DateKind String` to keep date-shaped tokens and their offsets literal. From the worktree root, run

```powershell
pwsh -NoProfile -File ./noctty-eval/verify.ps1
```

The verifier compares all three profiles with [evidence.tsv](evidence.tsv), checks the frozen inputs and rejects regressions. It also checks 59 extra variations, including duplicate results, missing metadata, event order, malformed attempts, quoted punctuation and changes to one instruction layer. Separate controls exercise the blind answer scorer.

To see individual mistakes, run

```powershell
pwsh -NoProfile -File ./noctty-eval/run.ps1 -Variant baseline
pwsh -NoProfile -File ./noctty-eval/run.ps1 -Variant structured
pwsh -NoProfile -File ./noctty-eval/run.ps1 -Variant revised
```

Check for a complete report before interpreting the exit code. A completed evaluation returns 1 for any missed label and 0 for a perfect score. A script error, such as an unknown profile, can also exit 1 but produces no report. The comparison below was run on PowerShell 7.6.10.

| Question | Baseline | Structured | Revised |
| --- | ---: | ---: | ---: |
| Can we report a full test pass? | 4/9 | 9/9 | 9/9 |
| Did one literal filter survive? | 3/7 | 7/7 | 7/7 |
| Does the command have the required switch? | 3/9 | 9/9 | 9/9 |
| Did the negative control isolate the intended change? | 2/6 | 5/6 | 6/6 |
| Do checks cover this revision? | 4/9 | 6/9 | 9/9 |
| **Total** | **16/40** | **36/40** | **40/40** |

The baseline reconstructs shortcuts such as accepting any positive count. The structured profile still accepted a different command as proof of switch removal. It also missed a pending rerun, a failed rerun delivered before an older success, and conflicting reports for one attempt. The revised profile corrected those four decisions without losing a previous pass.

These scores describe deterministic rules on author-visible examples. They cannot establish incident frequency, reproduce a particular agent session or measure the effect of editing prompt prose. The two filtered counts deliberately exercise the same decision at different totals. Neither provides proof that a named test ran. The table weights each row in the case file equally.

## Where the cases came from

Recurring questions about filtered test counts, quoting, text checks and stale status reports informed the selection. The exercise contains only invented inputs and explicit expected results. The following project records document the underlying failure mechanisms.

- The [build guide](../docs/agents/build-and-test.md#L14) distinguishes build steps, full runs and filtered counts. The [2026-10-06 filter trap](../docs/agents/log/build-release-ci.md#L138) measured a positive count for a filter that matched nothing.
- The [2026-10-30 multi-word filter trap](../docs/agents/log/test-harnesses.md#L251) and [2026-10-10 Windows build traps](../docs/agents/log/build-release-ci.md#L137) describe quoting and argument loss. The samples start at the argument boundary, after shell forwarding.
- A comment kept a check green in the [2026-10-16 release symbols entry](../docs/agents/log/build-release-ci.md#L117). A malformed mutation failed for the wrong reason in [2026-11-09 GHOSTTY-VT-STUB-CONTROLS](../docs/agents/log/build-release-ci.md#L100).
- The [2026-11-22 correction to the release evidence rules](../docs/agents/log/test-harnesses.md#L7) ties a hosted test result to the exact revision. The [2026-11-11 CI-GATES-REQUIRED entry](../docs/agents/log/build-release-ci.md#L99) describes the required checks.

Other cases, including duplicate summaries, switch suffixes, disabled flags, reruns and same-attempt contradictions, are synthetic extensions. No result confers review approval or permission to merge.

## Input rules

- A test log contains one `N/M tests passed` summary with optional `; K skipped`. The counts must add up and at least one test must pass. An optional `Build Summary: S/S steps succeeded` with positive equal counts may precede it on its own line or with a semicolon and space. An integer nonzero exit means failure. Filtered runs can support iteration only.
- Command samples use a restricted, single-line PowerShell grammar. The two shapes are `Read-Sample -Filter <string>` (also `-Filter:<string>`) and `Measure-Sample` with or without a bare `-KeepSymbols`. The filter must be a nonempty literal string. Case, spaces and quotes matter. Use straight ASCII quotes for numeric tokens and punctuation, for example `Read-Sample -Filter 'resize (no reflow)'`. Ordinary trailing comments are allowed, including `# requires symbols`.
- The contract checks a direct sample invocation. Directives such as `#requires`, multiline scripts and other command names fall outside the exercise and count as absent. The checker also excludes the word `using` outside comments, plain string literals and simple filter arguments, including in malformed interpolations. Within the supported shapes, parser errors count as invalid. Valid redirections, pipelines, expressions and extra arguments cannot establish the required invocation. Use only synthetic samples.
- A sensitive control removes only the bare switch from a valid positive sample. Both samples must parse. An unchanged positive is ineffective. A different command or a malformed sample is inconclusive.
- Check records contain a name, revision, positive 64-bit integer attempt and state. Every profile requires a target revision (`head`) and a name and revision on every record, even an apparently unrelated one. Missing identity makes the entire report incomplete. Once identities are known, the revised profile uses the highest attempt for each required name on the requested revision. A newer attempt supersedes even an older missing state. Unorderable attempts and missing, skipped, pending or contradictory current states leave a check incomplete. A definite latest failure takes precedence over incomplete peers.

## Modify the exercise

1. Work in a separate copy to preserve the original comparison. Add a unique ID, task, synthetic input and expected label to [cases.json](cases.json). Include positive and negative examples.
2. Compose a profile in [stack.json](stack.json). The system, AGENTS.md, CLAUDE.md, skill and tool entries are inert JSON. Prose changes affect the blind packet. A deterministic behavior change needs a different key or implementation in [tools.ps1](tools.ps1). Rules receive only the task, input and selected modes.
3. Run `pwsh -NoProfile -File ./noctty-eval/verify.ps1 -Table` to inspect the current baseline, structured and revised verdicts before changing any pins. A successful exit means the reports aligned and the table rendered. The output includes new cases and wrong verdicts. This mode skips frozen scores, regression checks, saved evidence and additional probes.
4. Review the changed rows. For each profile, [run.ps1](run.ps1) with `-Variant` and `-AsJson` reports the score and `casesSha256`, the digest of the parsed cases serialized as compact UTF-8 JSON in key and case order. Only after accepting a new comparison, update the copy's digest and scores in [verify.ps1](verify.ps1) and its saved TSV. Run the verifier without `-Table` to enforce the full checks, including a correct revised verdict on every case.

## Blind scoring

`-Packet` emits instructions and questions under opaque keys. It omits case IDs and expected labels. Nothing is transmitted. The scorer accepts a dictionary containing exactly `packetSha256` copied from that packet and `labels` mapping every question key to one allowed string. Keys and labels are case-sensitive.

With a complete response already held in memory as `$response`, use

```powershell
$packet = & ./noctty-eval/run.ps1 -Variant revised -Packet | ConvertFrom-Json -AsHashtable -DateKind String
& ./noctty-eval/run.ps1 -Variant revised -Responses $response -AsJson
```

The packet digest prevents accidental cross-profile scoring. It cannot authenticate a respondent. Record any model results separately from the rule scores.
