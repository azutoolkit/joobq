# JoobQ Pro: enterprise v1 release gates

Reviewed 2026-10-29 at `5f68249`, against JoobQ core `b38961d`, then tested with both local hardening branches. Pro declares 0.2.0 and depends on core master. **Not ready for an enterprise v1 release.** The companion core repository's `design/production-v1-audit.md` contains the complete cross-repository risk report and refactoring roadmap; this file records Pro's specific contract and gates.

## Architecture and top risks

Workflows use Redis history lists, metadata hashes, ready/timer/deadline sorted sets and sequence-checked Lua appends. Core jobs transport activities. Orchestrator leases avoid redundant decisions; history sequence checks and attempt checks protect state updates. Timers/deadlines are leased instead of destructively consumed. The reconciler repairs some lost transport/wake events. These are useful foundations, not a proof that every external effect executes once.

The three highest risks across core and Pro are:

1. **Partial state transitions.** A wrong-type activity queue caused `append.lua` to commit StepScheduled/history sequence, then fail dispatch. Redis Lua provides isolation, not rollback. Core also removed delayed/processing copies before destination writes. The patches mitigate these concrete cases; arbitrary runtime/ACL/resource failures and unknown replies still need durable intent and repair.
2. **Unfenced core claims.** The core processing list has no owner lease, startup can move a live peer's job, and cleanup removes payloads/IDs rather than checking claim tokens. Pro guards stale workflow attempts but cannot reverse external effects or fix every core recovery gap. Delivery must be documented as at-least-once with idempotency at side-effect boundaries.
3. **Unbounded work and incomplete failure limits.** Core repeatedly spawned batches without counting existing executions and omitted Redis command deadlines. The companion patch adds a per-worker budget and I/O limits. Global budgets, process replacement overlap, detached timeout fibers and realistic sustained-load validation remain open.

## Applied hardening

- `src/workflows/lua/append.lua` checks authoritative key types **before the first history mutation**: history/meta, ready/timers/deadlines/all index, changed status indexes, each dispatch queue, pin sets and parent metadata. It rejects conflicting expected key types and invalid/oversized parent wake counters. Event announcements remain best-effort and do not block authoritative writes.
- `src/workflows/store.cr` removes the inaccurate assertion that running one Lua script implies rollback on every failure.
- `src/log/backend.cr` includes structured `entry.data` and `entry.context`, preserving job, worker, queue and correlation fields that the formatter previously dropped.
- `spec/workflows/append_atomicity_spec.cr` proves that a dispatch type failure leaves history and sequence unchanged. It failed against the original code and passes after preflight. Redis absence is a test failure, not a skip.

Key preflight is a mitigation, not a general transaction engine: insufficient ACL permissions, OOM or other runtime errors can still occur after earlier writes. It adds Redis TYPE operations per append; benchmark the safe path. A Redis Cluster guarantee is not provided: dynamic keys/global indexes span slots.

## Prioritized action plan

### P0: accepted-work durability and ownership

- [ ] Release core leased claim tokens, owner/session epochs, visibility deadlines and compare-token settlement. Test stale acknowledgements, lost responses, startup during live processing and process death.
- [ ] Define producer idempotency IDs and accepted/rejected/unknown outcomes; avoid blindly retrying ambiguous writes. Pin a reviewed core release and a reproducible test dependency graph.
- [ ] Persist workflow effect intent that can reconstruct dispatches, deadlines and indexes after partial writes. Assert metadata sequence equals history sequence and surface corruption explicitly.
- [ ] Require activity execution/heartbeat recovery limits or a durable result outbox. `timeout_ms` and `heartbeat_ms` default to nil; loss of a result after StepStarted need not recover automatically.
- [ ] Unify runtime store injection. `Workflows::Worker` uses a supplied history store, core activity queues follow core config, multiple Pro services default to `RedisStore.instance`, and Runtime.store is global. Reject mismatched configurations and prove behavior with two Redis instances.

### P0: finish advertised enterprise primitives

- [ ] **Batches:** persist batch IDs on jobs; replace `BatchJob#batch_id`'s nil placeholder; replace global `@@current_batch` with safely scoped association; atomically deduplicate completions by jid; publish callbacks via an outbox. Current load/change/save loses concurrent updates and can duplicate callbacks.
- [ ] **Uniqueness:** hash stable application arguments rather than random job metadata; admit job and lock atomically; use per-owner tokens and compare-and-delete. Current DEL can release a newer lock; lock acquisition can survive an enqueue failure without a job.
- [ ] **Rate limiting:** replace separate check and post-success increment with a single Redis-time sliding-window/token-bucket admission script. Concurrent callers currently exceed the limit. Define failures, retries, fairness and cancellation without treating normal rate backpressure as a failed business job.
- [ ] Either complete these contracts and their documented examples or explicitly exclude them from supported enterprise v1 features.

### P1: concurrency, observability and security

- [ ] Protect the shared metrics Hash during registration/iteration; individual Atomic counters do not make its container safe. Refresh worker counts on resize and expire per-process snapshots. Define global versus per-process aggregation.
- [ ] Provide actual Prometheus exposition/OTel integration. JSON API metrics and the `prometheus_export` license name alone do not implement exporters. Track queue age, saturation, lease lag, ambiguous writes, dropped events and recovery failures. Keep job IDs out of metric labels.
- [ ] Make WebSocket logging failure-isolated with bounded buffers, reconnect jitter and drop counters. JSON fields are preserved now; arbitrary user messages are not automatically redacted.
- [ ] Treat telemetry as best-effort: `append.lua` deliberately ignores XADD/PUBLISH failure. History is authoritative, and “if and only if” observer delivery is not guaranteed. Add a history replay cursor for audit consumers.
- [ ] Expose/test verified Redis TLS, ACL credentials rotation and authenticated/authorized management routes. The core API's default all-interface listener has no built-in auth layer.
- [ ] Bound executing fibers, external I/O, payload/history sizes and shutdown time across process replacement. Crystal timeout helpers abandon work; they do not kill its fiber or external side effects.

### P1: operational and release proof

- [ ] Document supported single-primary Redis deployment, noeviction policy, persistence/replication settings, RPO/RTO and encryption/redaction. Do not imply Redis Cluster support without a key/script redesign.
- [ ] Test off-host backup restoration, failover and disk/full/OOM behavior, credential rotation, network partitions and outcomes whose responses were lost.
- [ ] Add deterministic state-machine fault tests, real Redis restart tests and multi-process soak/load tests; require no unexpected pending integration specs.
- [ ] Reproduce ≥35k **completed/settled** jobs/sec with bounded queue growth and agreed p95/p99, RSS and connection limits. Report job distribution, hardware, Redis fsync/replication, telemetry and fault rate. A fast enqueue loop does not prove this target.
- [ ] Pass hosted CI on the exact reviewed core/Pro graph, publish schema upgrade/rollback instructions and then cut 1.0.0. No version bump or production certification is part of this audit.

## Validation

Crystal 1.22.1, Redis 8.0.2, separate disposable localhost Redis with AOF and `appendfsync=always`. Pro's full suite passed twice: **398 examples, 0 failures, 0 errors, 0 pending**, with 2 and 4 Crystal workers. The four-worker run includes the logging metadata patch and tested the patched core (Redis/pool/cron dependencies reused from the workspace's installed locked graph).

The existing chaos suite includes history conflicts, leases, duplicate delivery, stale attempts and DEBUG RELOAD; these are useful checks. Pro CI currently starts Redis with persistence disabled, so its reload test is not durable failover proof. The companion core patch adds an owned-server SIGKILL/AOF probe: 990 queued + 10 claimed payloads survived restart with exact integer identities. That test does not prove activity execution recovery, replica promotion, disk-loss durability or 35k throughput.

No live application infrastructure was inspected, and hosted CI was not executed in this audit.
