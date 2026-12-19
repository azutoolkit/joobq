# JoobQ Pro enterprise v1 implementation plan

Status: proposed, 2026-10-29. This is the Pro execution companion to the canonical cross-repository plan in **`azutoolkit/joobq`, `design/enterprise-v1-plan.md`**. That plan defines P00–P16, all 32 tracked findings, durability decisions, migration policy, test profiles and release gates. This companion preserves the Pro-specific sequencing and review obligations. Neither document claims completion.

Inputs: [Pro audit](production-v1-audit.md); core's `design/production-v1-audit.md` and `design/validation.md`. The existing local patches are partial mitigations and remain the starting point for P00.

## PR #19 changes the starting point

Use [core PR #19](https://github.com/azutoolkit/joobq/pull/19), reviewed at **`498ac5f5f0c7e78f35f9fd380f2290495c3022e1`**, as the feature baseline before applying overlapping changes. The canonical plan's `design/pr-19-reconciliation.md` records exact source/test evidence.

- Default `RedisStore.instance` now follows the configured RedisStore. Preserve that fix; P02 extends it to multiple runtimes, preconstructed services and Pro history/activity routing instead of implementing the same default-store fix again.
- Strict `Queue#add!`, `JoobQ.enqueue` and `Queue#add_delayed` now raise on malformed payloads and enforce the named queue. Pro admission/transport should build on these APIs; durable receipts, Unknown outcomes and strict batch semantics remain open.
- Redis URL/YAML handling, ACL username authentication and certificate/hostname verification are implemented. P03/P13 must extend these paths with uniform end-to-end deadlines, successful credential/certificate refresh, production ACL tests and remaining legacy credential redaction. The URL pool currently defaults command_timeout to nil.
- The unauthenticated enqueue route is deprecated, not secured. Authorization and private-management defaults remain required.
- New F32: core CI still sets invalid `REDIS_URL: redis:6379`; its parser rejects startup. Correct the CI value or intentionally test the legacy host/port path before using PR #19 as a passing dependency baseline.

The unmodified PR head passed **76 focused local examples with no failures/pending**, using real TLS Redis, ACLs and two-server wiring. These are core-only results, not validation of Pro on the combined branch. Hosted PR status/checks could not be read because GitHub's API denied access. The plan update does not itself merge or rebase either implementation branch.

## Scope and delivery contract

Complete all currently advertised batches, unique jobs, rate limiting, workflows, metrics and logging features. Use at-least-once execution with explicit application idempotency for external effects. Workflow histories and accepted-work receipts are authoritative; telemetry streams and derived indexes are repairable observations. Redis Lua isolation must not be described as rollback.

Initial compatibility matrix: Crystal 1.22.x, Redis 7.4/8.0, one primary per namespace with an explicitly tested persistence/acknowledgement policy. Redis Cluster stays unsupported unless a separate hash-slot-safe design is completed. Automatic failover cannot carry a zero-loss claim without evidence that acknowledged history survives the selected promotion policy; a stronger durable journal may be required by the failure model.

## Pro work sequence

| Order / package | Pro changes | Prerequisite | Acceptance |
| --- | --- | --- | --- |
| P00 baseline | Adopt pinned core PR #19, fix F32 and replay distinct audit patches; pin paired SHA in fresh-install CI; require real TLS/two-server integrations | Existing branches | Reproducible baseline, no hidden dependency symlinks/skips |
| P01 contract | Version history/effect records and operation IDs; define Unknown outcomes, retained deduplication evidence, supported topology and recovery policy | Baseline | Reviewed storage/durability/migration ADRs and executable invariants |
| P02 runtime | Preserve PR #19 default store fix; extend explicit runtime injection across history, activity transport, metrics, batches, locks and limits | P01 | Two runtimes/two Redis servers remain fully isolated; mismatched routing rejected |
| P03–P07 core integration | Adopt bounded/replay-aware transport, durable receipts, claim tokens, fenced settlement and process resource budgets | Matching core PRs | Paired tests cover timeout, process replacement, stale activity transport and shutdown |
| P08 workflow authority | Persist reconstructible effect intent, repair dispatch/timers/deadlines/indexes, validate replay, enforce activity recovery deadlines and result recording | Core contracts | Partial writes/lost outcomes recover; no indefinitely stuck run under production policy |
| P09 batches | Persist association/membership; scope contexts safely; deduplicate terminal accounting; callback outbox | Durable admission/settlement | Independent producer/worker example, concurrent completions and callback crash tests |
| P10 uniqueness | Stable application-argument identity, coupled durable admission and ownership-checked lock release/renewal | Durable admission/claims | Equivalent arguments dedupe; old owners cannot delete newer locks; unknown admission resolves |
| P11 limits | Atomic Redis-time rate admission, idempotent tokens and fair scheduler deferral | Scheduler + receipt contracts | Concurrent processes respect windows without consuming business retry budgets |
| P12 observability | Protect metrics registries, refresh capacity, expire snapshots, correct aggregation, actual Prometheus/OTel adapters, bounded reconnecting log sinks and redaction | Runtime; finalized outcome APIs | Correct scrapes/spans under load and collector failure; no job-path blocking |
| P13 security | Reuse PR #19 verified TLS/ACL; add rotation/deadline/production-policy coverage, authorized management APIs, guarded deletion and redaction | Runtime/transport | Rotation/certificate/role/secret fixtures pass |
| P14 migration | Version histories/keys, resume interrupted migration, preserve accepted work and parent/child/build state, restore backups | Complete protocols | Replay-equivalent cutover/restore; explicit rollback boundary after new admissions |
| P15 proof | Run workflow/load/fault/soak profiles and independent accepted-ID verifier | Correctness/security/telemetry gates | Supported fault model has no lost accepted work; latency/capacity/resource evidence published |
| P16 release | Exact-pair hosted CI, executable docs/examples, v1 dependency/version alignment, artifact/install verification | All gates | Reviewed 1.0.0 artifacts match validated release trees |

Ownership is by role: Pro maintainers own P08–P11, with runtime/core maintainers accountable for cross-repository integration; observability/security/platform/release owners supply the other gates. Assign people and dates when each package starts.

## Mandatory workflow tests

- Failure before and after every authoritative append and derived effect update, including dropped replies, WRONGTYPE, insufficient ACL, resource refusal and process death.
- History/metadata sequence consistency and replay-equivalent state, including corrupt records and unknown schema versions with actionable rejection/quarantine.
- Missing activity dispatch, missing timer/deadline/index, lost activity completion, lease expiry, late result and duplicate transport delivery.
- Child workflows, cancellation, compensation, continuation, scopes, build pinning/routing, retirement and snapshot/archive recovery.
- History-cursor recovery when announcements fail, are truncated or are disabled; telemetry cannot serve as the only recovery ledger.
- Long-running workflows with enforced execution/heartbeat recovery policy; test retention and deduplication windows rather than assuming they last forever.

## Mandatory enterprise primitive tests

- **Batches:** nested/scoped association, serialized batch IDs, partial admission, repeated job outcomes, concurrent completion, callback crash/retry and retention.
- **Uniqueness:** stable canonical argument encoding, all three modes, expiry/reacquisition, stale release, retry/cancellation and disconnect between logical admission steps.
- **Rate limiting:** concurrent multi-process admission, repeated request tokens, server clock changes, rejected attempts, retries/failures, bounded fair deferral and no accidental refunds for still-running work.
- **Metrics/logging:** concurrent registry mutation, process exit/TTL, resizing, aggregate counter correctness, trace propagation, numeric JSON fields, secret redaction, WebSocket disconnect and exporter saturation.

## Release evidence and thresholds

Use the canonical plan's Q1/Q2/W1/F1/S1 profiles. Core Q1 requires >=35k successful settlements/sec for 30 minutes with durability and ordinary instrumentation enabled; that number is not a claim of 35k multi-step workflows/sec. Report workflow rates and latency separately. Run realistic jobs, fault windows and a four-hour bounded-resource soak. Proposed Q1 latency targets (to be frozen in P01) are p99 admission <=50 ms, queue wait <=250 ms and end-to-end <=500 ms on the declared reference topology.

Run required CI with 1/4 Crystal workers and scheduled stress at 8, Redis 7.4/8.0, TLS and persistence profiles. Missing Redis is a failure in mandatory integration jobs. Keep exact core/Pro SHAs and fresh resolved dependencies in the evidence manifest. A benchmark that quietly disables persistence or counts enqueues/retries as completions does not pass.

Before v1, publish upgrade/cutover guidance that fences old writers, checks histories and defines forward recovery after new-format admissions. Test empty-environment backup restore and the selected promotion policy; record measured RPO/RTO. Passing local library tests does not certify an application's infrastructure.

Immediate work: P00 PR #19 baseline integration and F32 correction with distinct audit mitigations, P01 workflow commit/durability ADRs, then P02 expansion of existing configured-store support into isolated runtimes. Complete these prerequisites before replacing activity settlement or implementing batch/unique/limit admission against an unstable protocol.
