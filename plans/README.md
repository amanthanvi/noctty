# Plans

Working documents for cross-cutting engineering work. Each plan records
scope, acceptance checks, and completion evidence. Completed plans are
removed once their evidence lives in merged PRs and releases.

- [2026 competitive roadmap](2026-competitive-roadmap.md), which links the
  research behind it, and the [durable-session
  spike](wayfinder/competitive-analysis/research/durable-session-spike.md)
- [Terminal accessibility and Settings theme regression plan](2026-07-23-terminal-accessibility-settings-theme-regression.md)
- Upstream merges ([policy](../docs/upstream-merge-policy.md)):
  - [v1.4.0 drift report](1b/drift-report.md), with what is still open, beside
    the residual ledger and test-floor files the next window starts from
  - [Ledger generators](1b/tools/README.md)
  - [Stepping-stone drift report](stone-1a/drift-report.md) and its
    [decisions](stone-1a/drift-decisions.tsv)
  - [October 2026 drift report](upstream-drift-2026-10.md): maintainer
    decisions, divergences and review follow-ups

Use `git show v1.4.102:<path>` with the full repository path to recover
removed ledgers, drift reports and the validation, session restore and
update installation drafts under `docs/superpowers/specs/`. Of the 76
deleted files, 75 match the tag byte for byte. Recover the later research
synthesis with `git show 1f9dd7642:plans/wayfinder/competitive-analysis/research/synthesis.md`.
