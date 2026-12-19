# Durable Pro implementation and compatibility

This review builds on core PR #19 and the core reliability foundation. It adds
leased workflow delivery, durable batch membership/callback outboxes and unique
admission. It is **not yet enterprise v1 certified**. The performance, retention,
soak and operational acceptance gates remain open.

## Explicit services and breaking batch changes

Create one shared runtime and register every queue before starting it:

```crystal
require "joobq_pro"

transport = JoobQ::RedisStore.new(url: ENV.fetch("REDIS_URL"),
  ca_file: ENV.fetch("REDIS_CA_FILE"), operation_timeout: 2.seconds)
delivery = JoobQ::Delivery::Runtime.new(transport, "orders", capacity: 16)
delivery.register("work", ImportJob) # Your JoobQ::Job implementation
batches = JoobQPro::Durable::Batches.new(delivery)
unique = JoobQPro::Durable::UniqueJobs.new(delivery)

batch = JoobQPro::Batch.new(batches, description: "Import accounts")
batch.on_success(ImportCompleteCallback) # Your BatchCallback subclass
batch.jobs do
  batch.add_job("work", ImportJob.new(account_id: 42))
end
# Every callback-consuming process must register this class at startup:
JoobQPro::BatchCallbackRegistry.register(ImportCompleteCallback)
delivery.start
```

`Batch.new(service, ...)` and `Batch.find(id, service)` require the injected
service. `batch.jobs` seals membership when the block completes; calls to legacy
`Job.enqueue` inside the block **do not join the batch**. Use `batch.add_job` for
every member. A builder exception leaves an unsealed, repairable batch. Nested
fiber-local scopes are restored; spawned fibers do not inherit membership.

Membership is persisted before publication. Reconciliation admits children with
stable IDs and computes completion counts from fenced terminal core receipts.
A crash between sealing and publication is repaired. Callback dispatch is a
durable outbox, and retries reuse its stable identity. Callback **execution** is
at least once: external effects must be idempotent using batch ID + callback
kind. Register callback classes on every process before starting consumers.
`BatchCallbackJob#perform` intentionally rejects legacy execution. Batch deletion
is unsupported because it would destroy admission evidence. Batch limits are
1,000 members and a 2 MiB canonical document; split larger imports deliberately.

## Durable uniqueness

```crystal
job = ImportJob.new(account_id: 42) # include JoobQPro::UniqueJob
job.queue = "work"
result = JoobQPro::UniqueEnqueue.perform_unique(job, unique)
case result.code
when .accepted?  # admission confirmed
when .duplicate? # another request owns this uniqueness key
when .unknown?   # preserve identity; reconcile/retry the same operation
end
```

`perform_unique` now requires `Durable::UniqueJobs`. Default keys include canonical
application arguments and exclude generated job/queue/retry/batch metadata.
Object keys are sorted, array order is significant, and Int64 values are retained.
Encode exact decimal amounts as strings or scaled integers. A custom `unique_key`
DSL overrides argument identity. Queue identity scopes reservations.

Reservation intent is committed before admission; an unconfirmed intent never
expires ahead of its outbox. Confirmed reservations release at the configured
expiry or mode boundary: first execution for `UntilExecuting`, successful receipt
for `UntilExecuted`, expiry only for `WhileLocked`. Manual release requires the
current random owner token; stale owners cannot unlock a successor. Duration is
at least 1 ms. Legacy `UniqueLock`/middleware helpers remain compatibility APIs,
not the durable admission path. Do not mix them to implement atomic enqueue.
Use a fresh request ID for each logical unique operation and reuse it only with
the identical key/payload. Reusing IDs across different uniqueness keys is not a
supported operation. Journals are retained; safe archival remains a release gate.

## Opt into leased workflow activities

```crystal
history = JoobQPro::Workflows::Store.new(transport.redis)
worker = JoobQPro::Workflows::Worker.new(history, transport: transport,
  delivery: delivery, legacy_quiescent: true, activity_timeout: 30.seconds)
# register definitions before starting; the worker starts delivery after its
# build-specific queues have been registered.
worker.start
```

Do not call `delivery.start` before constructing/starting the workflow worker.
Use the example's shared setup without the standalone `delivery.start` line when
combining services. One runtime owns a worker's activity queues and optional
batch/unique queues. Runtime, history and transport must use the same store.
Stop all legacy workers before asserting `legacy_quiescent: true`.

The history dispatch list becomes an outbox: peek, normalize a stable workflow
attempt identity, admit, then remove the exact bytes. Lost replies and process
restarts replay the same logical delivery. Poisoned entries are preserved in a
namespace quarantine before removal from dispatch. A persistent bridge marker
prevents newly started legacy queue consumers from taking that list. It does not
stop an already running legacy process; operational quiescence is mandatory.
Build-specific queues also use the bridge. Leased delivery defaults activity
execution timeout to 30 seconds when no definition supplies one. Restart a
stopped leased worker with a new runtime; stopped runtimes cannot restart.

The legacy `Worker.new(..., delivery: nil)` path remains available. It has the
previous processing-list semantics. The new bridge does not rewrite all workflow
history transactions or certify every scheduler/build/archive failure mode.
History and bridge markers lie outside the core namespace backup; use coordinated
full-store backups for workflow deployments.

## Rate admission and operations

`RateLimiter.reserve(key, limit, client)` atomically expires entries, checks
capacity and reserves a permit using Redis time. The legacy middleware defers
without consuming retries, but is not invoked by leased runtime handlers. Reserve
explicitly in a leased handler and return `Outcome.retry` when denied. The v1
limiter's millisecond keys differ from the old seconds keys: stop old workers and
wait the longest window before cutover. `allow?` is advisory, not a reservation.

Core's `design/durable-runtime-guide.md` covers TLS, total operation deadlines,
management tokens, lease cancellation, retained capacity and namespace restore.
Metrics are per runtime. OTLP producer/consumer spans propagate core delivery
context; batch/unique maintenance does not yet retain complete parent workflow
trace linkage. External effects and callbacks require application idempotency.

## Validation and open gates

The previous foundation passed 404 local/hosted examples. This implementation
passed **414 full Pro examples with zero failures/errors/pending** on both
Redis 8.0.2 (four workers, legacy config) and 7.4.12 (one worker, URL config). New
coverage includes contention, owner fencing, unknown-outcome repair, callback
publication, typed public APIs and leased workflow completion/poison handling.
CI installs the exact pinned core graph and tests workers 1/4 × legacy/URL ×
Redis 7.4.12/8.0.6. Local workspace links alone do not certify fresh installation.

The paired core now uses atomic hot paths and a shared renewal scanner. Across
three repeated TLS/AOF-always runs, equal-concurrency median throughput improved
from 1,298 to 4,051 completions/s with 86.85% less allocation. All 150,000 jobs
across the concurrency comparison completed. See core's
`design/hotpath-optimization.md` for the raw evidence. The default optimized and
compatibility CAS paths share the same schema-1 records; no Pro data migration
is needed for this performance update. The 35k target, 30-minute reference
run, four-hour soak, safe receipt retention/compaction, full workflow-history
partial-write tests, multi-process Pro outbox faults, credential rotation,
deployment failover and measured disaster recovery remain release gates. The
version is deliberately unchanged. See [the full plan](enterprise-v1-plan.md).
