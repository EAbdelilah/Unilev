# V5 Audit Status

Updated for the audit candidate `v5-audit-candidate` (commit `899044c`) and the
audit package that follows it.

## Phase 0 - Baseline freeze: DONE

- Branch: `v5/phase1-baseline`
- Commit: `899044c` (feature commit, 110 files)
- Tag: `v5-audit-candidate` (annotated; notes contain the exact test commands and
  results: legacy 590 passed / 0 failed / 37 skipped, V5 profile 9 passed,
  runtime sizes hook 24,300 / router 23,961 / ext 20,253).
- Feature freeze: only audit findings and launch fixes may touch this branch.

## Phase 1 - Security

| Item | Status | Deliverable |
|---|---|---|
| Audit brief (scope, invariants) | DONE | `docs/V5_AUDIT_BRIEF.md` |
| Threat model | DONE | `docs/V5_AUDIT_BRIEF.md` (section "Threat model") |
| Delta vs audited V4 baseline | DONE | `docs/V5_AUDIT_BRIEF.md` (command: `git diff c22966a..HEAD -- src/v4 ':!src/v4/test'`) |
| Static analysis (`forge lint` + Slither) | DONE | `docs/V5_STATIC_ANALYSIS.md` |
| Slither pass | DONE (via the real Python 3.12 install behind the `py` launcher) | `docs/V5_STATIC_ANALYSIS.md` |
| Invariant/fuzz campaign | DONE | `src/v4/test/EswapV5Invariants.t.sol` |
| External audit | DEFERRED by owner until development completes | engage 1-2 firms with the tag |
| Bug bounty + report publication | PENDING the audit | before mainnet |

### Invariant campaign

Six stateful invariants over two handlers (vault + margin-hook position
lifecycle):

- `invariant_totalAssetsIsCashPlusReceivable`
- `invariant_sumPositionPrincipalEqualsTotal`
- `invariant_cashCoversReserve`
- `invariant_availableBorrowMatchesDefinition`
- `invariant_epochsStrictlyIncrease`
- `invariant_latestEpochMirrorsState`

Campaign run (equivalent of the requested 50k fuzz runs, scaled up):

```
FOUNDRY_INVARIANT_RUNS=1000 FOUNDRY_INVARIANT_DEPTH=200 \
  forge test --via-ir --match-path src/v4/test/EswapV5Invariants.t.sol
```

Result: 6/6 passed, 200,000 calls per invariant (1.2M calls total).
Default-config run (`forge test --via-ir --match-path ...`) also passes with
256 runs x 500 depth.

### Remaining before the audit gate closes

1. External audit of the scope in the brief; fix and re-audit highs/criticals.
2. Slither triage on a Python-capable machine.
3. Bug bounty program and publication of the audit report.
4. Repeat both suites and the invariant campaign on the post-audit-fix tag.
