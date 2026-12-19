# Core/Pro performance and resilience review — 2026-10-29

Scope: [core PR #20](https://github.com/azutoolkit/joobq/pull/20),
[Pro PR #16](https://github.com/azutoolkit/joobq-pro/pull/16), and the hardening/allocation changes carried into these branches. Pro pins core
commit `2e5be17d145ead36d2d419c8ba4e4029837dd9c5` for this review.

## Technical changelog and source

| Source | Change and reason |
| --- | --- |
| Core `src/joobq/redis_client.cr` | Abort failed MULTI connections without flushing buffered mutations or replaying unknown transactions. Reproduced a poisoned next borrower: PING returned OK after an aborted block, and a failed EXEC left an integer reply that caused TypeCastError. Both regressions now pass. |
| Core `src/joobq/delivery/journal.cr` | Cache CAS/quarantine scripts with EVALSHA; retry only explicit NOSCRIPT. Reuse private key arrays/capacity text and the existing checksum encoder. Size JSON output from the expected raw document instead of repeatedly growing buffers. Exact byte CAS, size/capacity rejection and quarantine source preservation remain intact. |
| [Durable uniqueness](../../src/pro/durable/unique.cr) | Write recursive canonical JSON into one IO buffer; sort only the temporary key array in place. Removes child result strings, array map/join buffers and primitive to_s intermediates. Preserve numeric normalization, array order, object order independence and persisted identity bytes. Serialize reconciliation cursor ownership. |
| [Durable batches](../../src/pro/durable/batches.cr) | Consume validated admission receipts instead of fetching them again. Skip readmission of journaled terminal members; skip no-change CAS writes. Merge new terminal observations into the latest document with CAS, retaining competing updates. Callbacks are still replayed by stable identity after a lost response/crash. Reject invalid terminal projections before suppressing admission. Count outcomes without allocating values arrays. |
| [Metrics registry](../../src/pro/metrics/registry.cr) | Protect first registration and snapshots with a short mutex. Build candidates and perform Redis I/O outside that mutex. Share atomic counters instead of losing observations to competing Hash insertions. Retain queue bindings for standalone queues. |
| [Metrics middleware](../../src/pro/metrics/metrics_middleware.cr) and [collector](../../src/pro/metrics/metrics_collector.cr) | Sample queue depth in the collector instead of LLEN on every job; pipeline the independent retry/dead counter reads. Snapshot the registry before collection, so Redis waits never hold its lock. |
| Core/pro stress fixtures and benchmarks | Support the modern execution-context scheduler and legacy preview_mt selection separately. Crystal 1.22 deprecates preview_mt; it is not an additional switch on the modern scheduler. |

### Value types and ownership

Existing `Dispatch`, `Claim`, `Outcome`, `Admission`, workflow effects and
`BatchExecution` already use records/structs. No additional class-to-struct
conversion was justified in this pass. `Context`, `ActiveLease`, mutable
journal documents and metrics registries retain reference identity: copying
cancellation flags, locks or document state can break fencing or updates.
Crystal structs are value types, not a guarantee of stack-only memory; retained
strings, arrays and boxed values still allocate. No object-count savings are
claimed from a conversion that was not performed.

### Metrics behavior

Depth is sampled at the configured collector interval (default one second),
not an instantaneous per-job Redis observation. Job counters and latency
histograms still update on execution. `metrics_by_queue` returns a map snapshot
with shared counter objects. A Hash passed to `MetricsCollector.new` is copied;
use a shared `MetricsRegistry` for dynamic registration. Queue size remains
approximate observability, never a delivery admission or ownership decision.

A job completing after the admission receipt was read becomes visible to batch
completion/callback eligibility on the next reconciliation pass. This trades a
redundant read per member for bounded, eventual observation; it does not make
callback completion synchronous with job settlement.

## Measurements

Release builds, Crystal 1.22.1, Redis 8.0.2, verified TLS, AOF always, four
execution threads, warning-level logs (identical across builds), five visible CPUs and a four-CPU cgroup quota shared by Redis
and the client. Before/after alternate across three repetitions per mode,
with owned fixtures and no competing compilers/tests. Results are medians:

| Operation | Managed bytes/operation, before → after | Reduction | Operations/s, before → after | Redis commands/operation, before → after |
| --- | ---: | ---: | ---: | ---: |
| Nested canonical JSON | 183,360 → 74,192 | 59.5% | 14,475 → 24,292 | 0 → 0 |
| Pending batch reconciliation (100 members) | 2,478,051 → 1,134,934 | 54.2% | 68 → 96 | 306 → 201 |
| Terminal batch reconciliation (100 members, no callbacks) | 2,705,535 → 277,708 | 89.7% | 60 → 1,400 | 306 → 1 |
| Journal CAS update (~100 KiB document) | 522,512 → 367,989 | 29.6% | 964 → 1,023 | 3 → 3 |

These are component/maintenance operations, **not completed jobs/second**.
The batch fixture has 100 members with 1 KiB payloads; pending receipts remain
pending, terminal receipts remain completed, and all 100 members/receipts are
checked after each run. Canonical encoding verifies identical output on every
iteration. Journal measurements include preparing expected JSON for the next
CAS. Commands include server-internal Lua calls, not network round trips.

See [raw runs and binary hashes](evidence/performance-review-2026-10-29.json).
GC total bytes are cumulative managed allocation, not live heap, peak RSS,
collection count or measured GC pause latency. Throughput samples are short;
one terminal-pass sample was substantially slower than the other two. No
sustained SLA follows from these numbers.

Reproduce from each source revision:

```sh
crystal build benchmarks/review.cr --release -o /tmp/joobq-pro-review
CRYSTAL_WORKERS=4 BENCH_MODE=canonical python3 lib/joobq/scripts/run_integration.py --probe /tmp/joobq-pro-review
# Repeat with pending_batch, terminal_batch and journal; three runs per mode/build.
```

## Architectural risks and limits

1. **Redis failure domain:** AOF always plus noeviction protects local acknowledged
   persistence under the tested restart model; it does not prove zero RPO after
   disk loss or asynchronous replica promotion. A failover contract requires
   topology-specific durability/replication acknowledgments and recovery tests.
   Multi-key core/Pro scripts are not a Redis Cluster compatibility guarantee.
2. **Partial mutations:** Lua and EXEC do not roll back commands after a runtime
   error. Core delivery journals retain canonical intent before derived indexes;
   Pro workflow append still has multiple authoritative writes. Type preflight
   cannot exclude ACL, OOM, disk and infrastructure failures. Never add automatic
   retries for unknown mutation outcomes or change destination/source ordering.
3. **Execution versus effects:** Lease fencing prevents stale settlement, not an
   old handler's external side effects. Handlers and callbacks need stable
   idempotency keys. Long CPU-bound code must yield or run in a suitable executor;
   cooperative cancellation cannot preempt it. Batched sequential handlers can
   delay later jobs, and their lease budget must cover that wait.
4. **Retention and saturation:** Completed receipts/outbox payloads remain
   retained. Terminal batch scans still parse the document. Safe archival,
   compaction, sustained soak, restore/failover tests and measured memory/p99
   budgets remain release work. Receipt eviction would invalidate deduplication
   and the immutable-terminal projection optimization.
5. **Remaining contention/integration:** Pool idle-list operations and duplicate
   checkin scans still run under a shared mutex; no unmeasured pool rewrite was
   substituted for the existing safety patch. Runtime registration is frozen
   before start. Other application/global queue registries must obey their
   lifecycle ownership contract. Use the hardened core RedisStore/RedisPool:
   arbitrary direct Redis shard clients do not inherit all deadline/no-replay
   guarantees.

No changes weaken TLS, persistence settings, ownership checks, payload checksum
validation or bounded delivery batches to improve benchmark results.

## Validation and unresolved observations

- Modern execution contexts, `CRYSTAL_WORKERS=6`, Redis URL/TLS fixture:
  **573 core and 420 Pro examples**, zero failures/errors/pending.
- Deprecated `-Dpreview_mt`: initial core run had one ordering-spec failure,
  corrected by explicitly limiting the characterization test to one active job;
  its focused rerun passed. A concurrent core/Pro stress run reported three
  connection-loss errors in Pro. The full isolated Pro rerun passed all 420
  examples. Root cause of the combined-run errors is not established; do not
  describe legacy saturation behavior as certified. Modern contexts are the
  recommended Crystal 1.22 execution mode.
- The registry regression performs 24,000 updates across six execution threads,
  with concurrent snapshots and exact counter assertions. Metrics execution
  verifies zero steady-state Redis commands per job, balanced failure counters,
  and collection for a standalone queue.
- Redis SIGKILL/AOF recovery retained 990 queued + 10 claimed payloads and 100
  canonical delivery records, recovering 20 expired leases.
- Batch-size-eight worker faults recovered 20/20 completions and distinct effects
  after SIGKILL (28 attempts), and 8/8 after SIGTERM (16 attempts, approximately
  114 ms bounded incomplete drain). Redelivery is expected at-least-once behavior.
- Formatting and whitespace checks passed. Source and evidence are included in
  these branches; Pro pins the reviewed core commit. Hosted CI must validate the
  pushed commits. The raw evidence retains its original pre-commit metadata.

[Machine-readable validation evidence](evidence/performance-review-validation-2026-10-29.json)
records initial failures as well as passing reruns. These local checks do not
replace deployment-specific failover, restore, soak and latency acceptance.
