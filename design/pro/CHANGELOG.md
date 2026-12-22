# JoobQ Pro changelog, up to 0.8.0

This is the changelog of the separate `joobq_pro` shard up to its last release, 0.8.0. From JoobQ 0.9.0 Pro is
part of the `joobq` shard (`require "joobq/pro"`) and its changes are in the [main changelog](../../CHANGELOG.md).
Entries about licence keys describe code that was not carried over: Pro needs no key.

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres
to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.5.0] to [0.8.0]

Everything after 0.4.2. The `joobq_pro` releases 0.5.0, 0.6.0, 0.7.2 and 0.8.0 were not given a heading each, and
nothing here is unreleased: all of it ships in JoobQ 0.9.0 (see the [main changelog](../../CHANGELOG.md)).

### Added

- Namespaces: `Store.new(redis, namespace: "acme")` scopes every workflow key to a tenant, so two namespaces can start,
  list, signal and retire runs with the same ids on one Redis (`Store#namespace`, `Store#prefix`, `Workflows::Namespace`;
  names `[a-z0-9][a-z0-9_-]{0,62}`, `ArgumentError` otherwise). `Client`, `Schedules`, `BuildIds` and the search
  attribute registry take the namespace from their store. The default namespace (no name, or `"default"`) keeps
  `joobq_pro:wf:`, so nothing is migrated; a named one uses `joobq_pro:ns:<name>:wf:`. Retention (`retire`) and attribute
  search now use the store's prefix instead of `Store::PREFIX`. `Client#store` is public, and `Schedules.new(store,
  client)` raises `ArgumentError` for a client of another store. See the comments of
  `src/pro/workflows/namespace.cr` and `store.cr` (the `joobq_pro` README's "Namespaces" section was not carried over).
- Namespaces, workers: a `Worker`, `Reconciler`, `Schedules` and `BuildIds` on a named store work in that namespace only.
  `Workflows::Namespace` (`Store#scope`) derives the names: `#queue` (`acme.wf_activities`), `#build_queue(set)`
  (`acme.wf_activities~<set>`), `#task_queue(name)` (`acme.wf_activities:<name>`) and `#activity_channel`
  (`joobq_pro:ns:acme:activities`); the default namespace keeps `wf_activities`, `wf_activities~<set>`,
  `wf_activities:<name>` and `joobq_pro:activities`, byte for byte (`QUEUE`, `ACTIVITY_CHANNEL`, `task_queue_name(name)`
  and `BuildIds.queue_name(set)` still answer for it; each takes an optional namespace). A `Worker` registers
  `JoobQ.queues[<its queue>]`, so workers of two namespaces can share a process, and refuses a `delivery:` runtime of
  another namespace when its own is named. `ActivityJob` carries a named namespace (`namespace`, absent from the default's
  payload); `ActivityRunner`, `RemoteActivities` and `ActivityContext` raise `NamespaceMismatch` for a job run against a
  store of another namespace (new `namespace:` option of `ActivityContext.new`), and `Runtime.store=` refuses a named
  store (pass `store:`). `BuildIds#retire` deletes only its own namespace's build-set queue. `Namespace.engine_queue?(name)`
  tells whether a queue name is the engine's, in any namespace (an SDK gateway must refuse them). A build queue name over
  128 characters (delivery ledger limit) is refused when the build is registered. Still shared: the event stream and live
  channel (#37), the archive (#39), the Redis ACL recipe (#38).
- Diagnostic codes JQ-601..605 (licensing) and JQ-701..760 (workflows): the message of a `LicenseError` subclass
  and of `WorkflowNotFound`, `WorkflowFailed`, `EventTooLarge`, `HistoryTooLarge`, `ConflictError`,
  `MigrationConflict`, `UpdateTimeout`, `ScheduleError`, `ScheduleNotFound`, `AttributeError`, `BuildError` (and
  `UnknownBuild`, `BuildRetired`, `BuildInUse`), `ScopeError`, `ArchiveError` (and its subclasses) and
  `DefinitionError` now ends with ` [JQ-n] https://joobq.io/errors/JQ-n`, exactly once; the text before it is
  unchanged except for `WorkflowNotFound` and `ScheduleNotFound` (below). `JoobQPro::ErrorCodes` lists them (`all`, `[]`, `to_json`, same shape as `JoobQ::ErrorCodes`), and
  `Coded#joobq_pro_error_code` gives an error's entry. New `FeatureNotLicensedError <
  LicenseError` (JQ-605) is raised when a valid license does not include the feature (it was a plain
  `LicenseError`; the subclass is still a `LicenseError`, so existing rescues keep working). `WorkflowNotFound` and
  `ScheduleNotFound` now have an `id` and the messages `workflow <id> not found` and `schedule <id> not found`
  (their message was the bare id). Wrappers, such as an API, must not match on message text: use the exception
  class and `id`, or strip the suffix (`Coded#joobq_pro_error_code.suffix`).
- `JoobQPro::Prometheus.render` (a `String`, or `render(io)`; `render(queues: [...])` to limit the backlog) returns
  Prometheus text for `joobq_pro_workflow_decision_seconds` and `joobq_pro_schedule_to_start_seconds` (histograms),
  `joobq_pro_queue_backlog{queue}` (gauge), `joobq_pro_workflow_conflicts_total` and
  `joobq_pro_activity_retries_total` (counters). It needs a license that grants `metrics`. Counters are per process:
  scrape every process and aggregate with `sum`; there is no scrape route. See the comment of
  `src/pro/metrics/prometheus.cr` (the `joobq_pro` README's "Prometheus metrics" section was not carried over).
- A write-time history cap: `Store.new(max_history_events: 50_000)` (nil lifts it). A run whose write would pass it
  (unless the write starts or closes the run) fails with `WorkflowFailed{type: "history_limit_exceeded",
  retryable: false}`; `Client#signal` then returns false. `Client#history_limit_failures` counts capped runs.
- `Store.new(max_event_bytes: 2 MiB)` (nil lifts it; otherwise at least 1024): an event over it raises
  `EventTooLarge` before anything is written. An oversized activity result or child output fails its step with
  type `JoobQPro::Workflows::EventTooLarge` (not retryable), an oversized failure message is cut to at most 512 bytes, and
  `Client#start` raises for an oversized input.

### Changed

- **Breaking: requires JoobQ Core `>= 0.8.0, < 0.9.0` and reads and writes its `joobq:v1:` keyspace (`JoobQ::Keys`).**
  Pro no longer builds a JoobQ key by hand. What moved: the waiting list of every engine queue (`wf_activities`,
  `wf_activities~<set>`, `wf_activities:<task queue>` and the named namespaces' forms) was the bare queue name and is
  now `joobq:v1:queue:<name>`, which is where `append.lua` pushes a dispatched activity, where the delivery bridge
  reads and removes its outbox entries, and what `BuildIds#backlog`, `sweep` and `retire` count and delete; the
  delivery-bridge marker is `joobq:v1:delivery-bridge:<queue>` (it was `joobq:delivery-bridge:<queue>`); the counters
  `MetricsService` reads are `joobq:v1:stats:{completed,processed,retries,dead_letter,total_*}` and
  `joobq:v1:error_counts`, its queue sizes are the `joobq:v1:queue:<name>` lengths, and the per-process hashes
  `MetricsCollector` stores are `joobq:v1:stats:<host>:<pid>:<queue>` (`Metrics.process_key`). A task queue's wake-up
  message still carries the queue name. A Redis that holds only the old keys reads as empty: **stop every JoobQ and Pro
  process, run `JoobQ.migrate_keyspace!(queues: [...])` once, then start them.** Name every engine queue that may hold
  jobs (`wf_activities`, each `wf_activities~<set>` and `wf_activities:<task queue>`, and the same under each namespace),
  because only the queues you name have their bare list renamed. A remote worker or SDK gateway that reads a task
  queue's list must read `joobq:v1:queue:wf_activities:<task queue>`. The version is 0.8.0, the family number of
  JoobQ Core 0.8.0 (`shard.yml`).

- Breaking, for code that calls these directly (note it in the release notes for 0.7.x consumers): `BuildPin#queue` takes
  the namespace, `queue(scope)` (it answered `wf_activities~<set>` before; use `BuildIds.queue_name(set)` for the default
  namespace), and `Workflows::Runtime.store=` raises `ArgumentError` for a store of a named namespace (pass `store:` to
  `RemoteActivities` and `ActivityContext`; the default namespace is unchanged).
- **The version is 0.7.2, the number of the JoobQ Core release it is built on.** From here JoobQ, JoobQ Pro, the
  JoobQUI server and the SDKs share one version number. Nothing in the library changed between 0.6.0 and 0.7.2
  besides a spec and the licensing docs; there is no 0.6.1, 0.7.0 or 0.7.1.
- **After a paid key's 7-day grace (or a trial key's expiry) only new Pro work is refused.** Runs in flight finish,
  after a restart too, with their child runs and continue-as-new successors; signals, cancels and reads work; rate
  limits, unique jobs and timeouts keep working, so no job fails because of the license. Refused with
  `ExpiredLicenseError`: starting a run (`Client#start`), creating, changing, resuming, triggering or backfilling a
  schedule, creating a batch or adding a member, and the metrics, alerting and log export entry points. Schedules
  stop firing and are kept. **Stricter than before in one case:** a process that outlived its key used to keep
  starting runs, firing schedules and creating batches until it restarted; it now stops at the lapse. A missing or
  forged key is refused everywhere, as before. See `docs/licensing.md`, "When a key expires".
- **Requires JoobQ Core `>= 0.7.2, < 0.8.0`** (0.5.0 accepted 0.7.1). Core 0.7.1 could run an activity twice when a
  worker of the default task queue and a worker of a named one ran together: crash recovery on `wf_activities` took
  the in-flight jobs of `wf_activities:<task queue>` from a live worker. Core 0.7.2 fixes it; upgrade from 0.5.0.
- 0.5.0: **Requires JoobQ Core `>= 0.7.1, < 0.8.0`** (was `>= 0.5.6, < 0.6.0`); `shard.lock` recorded the tested 0.7.1. What
  Core changed between them and you may notice: jobs in flight are kept in one Redis list per process
  (`joobq:processing:<queue>:<owner>`) with a heartbeat, so a crashed worker's jobs return within about a minute;
  retries wait a random time between 1 second and the exponential ceiling (`config.retry_jitter = false` restores
  fixed delays); pausing a queue can let one more job start for up to 0.5 seconds; Core's own errors end with a
  `[JQ-n]` code and URL (a `NonRetryableError` you raise keeps its message). Upgrade every process together.

- Upgrade risk: an open run that already holds more than 50,000 events fails at its next non-closing write. Rotate
  such runs (continue-as-new) first, or build the `Store` with `max_history_events: nil` or a higher value. Limits
  are per `Store`, so every process should use the same values. Upgrade every process together: an older process reads
  a `ChildWorkflowCompleted` that carries an `error` as completed with no output.

### Fixed

- `OvertimeSeries` is thread-safe (#34): `update` and `current_state` hold a lock, and `overtime_series` returns a
  snapshot, so concurrent `global_metrics` calls lose no point and never pass `MAX_DATA_POINTS` (60).
- Search attribute upserts (`Client#upsert_search_attributes`, `ActivityContext#upsert_search_attributes`) and
  `Client#update` over `max_event_bytes` raise `EventTooLarge` naming the writer (#44); nothing is written.
- `RemoteActivities.fail` cuts a failure `type` to at most 512 bytes, ellipsis included
  (`ActivityRunner::FAILURE_TYPE_BYTES`; a cut type no longer equals the original, so a `non_retryable` entry naming
  a longer type does not match it), and a failure still over `max_event_bytes` is recorded as a non-retryable
  `EventTooLarge` step failure instead of raising (#44).
- `Client#start` measures the `WorkflowStarted` event, not the raw input, against `max_event_bytes` (#44).
- A step input that outgrows `max_event_bytes` when resolved from run data fails that step (activity or child
  workflow) with type `JoobQPro::Workflows::EventTooLarge` (not retryable) instead of quarantining the run as
  `engine_error` (#44). The rest of the decision is kept, the child is not started, the failed step keeps its kind,
  activity and attempt, and `Client#replay`/`migrate` accept the history. A start or upsert refused with
  `EventTooLarge` leaves no visibility repair mark behind.

### Removed

- `OvertimeSeries#overtime_series=` (#34): the series is replaced by nobody outside the class, and `overtime_series` now returns a
  copy, so a caller that mutated the live array must call `update` instead.

## [0.4.2]

### Changed

- Developer keys are refused everywhere, not only in production: the license portal no longer issues free
  developer keys, and a key with `typ: developer` now raises `InvalidLicenseError` ("developer keys are no longer
  accepted; use a paid or trial key") in development, test and CI too. Keys already issued stop working once a
  host upgrades; replace them with a paid or trial key from <https://app.joobq.io>. An unknown `typ` is reported as
  "not paid or trial".

### Removed

- `LicenseType::Developer` and `DeveloperLicenseError`.
- The `production:` parameter of `LicenseValidator.check` and `LicenseValidator.validate`: no license rule depends
  on the environment any more. `Licensing.production?` stays: `Licensing.trusted_keys=` is still refused in
  production.

## [0.4.1]

### Fixed

- A `Workflows::Worker` built with `activity_workers: 0` (and no `delivery`) is now a conductor only: it decides
  runs but no longer starts or advertises the shared activity queue or a build's. Starting that queue moved a job
  another process's worker was still running back onto the queue, so it ran twice. `Worker#conductor_only?` says
  which a worker is. For hosts whose activities run elsewhere (`Definition#task_queue`).

## [0.4.0]

### Added

- `Definition#task_queue`: a workflow whose activities run outside this process (for example in a polyglot SDK
  worker). Its activities, compensations and update handlers are queued on `Workflows.task_queue_name(name)`
  (`wf_activities:<name>`) instead of the shared `wf_activities` queue, so Crystal workers never take them, and each
  dispatch is published on `Workflows::ACTIVITY_CHANNEL` (payload: the queue) in the same atomic append, so a waiting
  remote worker wakes at once. The engine still decides every step (retries, timeouts, compensation, waits). A
  definition without a task queue serialises exactly as before, so existing definition hashes are unchanged.
- `RemoteActivities.begin` / `complete` / `fail` / `heartbeat`: how such a worker starts and reports the
  `ActivityJob` it took, with exactly the checks `ActivityRunner` applies (stale or duplicate attempts are refused,
  start-to-close and heartbeat deadlines armed, cancellation reported).

### Changed

- A run of a definition with a task queue is not pinned to a default build (`"*"` or the workflow's own): its
  workers are not Crystal workers of a build. Asking for an explicit `build:` raises `BuildError`. Its child
  workflows inherit no default pin either (children inherit their parent's pin).
- The DSL's `workflow(..., task_queue:)` sets it. Pub/sub wake-ups are best effort: a remote worker still checks
  its list periodically.

## [0.3.2]

### Fixed

- Fix `EVP_PKEY_free` symbol clash with `openssl_ext` so joobq-pro compiles inside
  hosts that use `openssl_ext` (joobqui). The Ed25519 license verifier now reuses
  `openssl_ext`'s `LibCrypto::EvpPKey` type and `EVP_PKEY_free` binding and declares
  its remaining raw-key/verify funs with signatures identical to those a host links,
  instead of re-binding `EVP_PKEY_free(Void*)` in a private `lib`. The license wire
  format, EdDSA verification semantics and embedded public keys are unchanged.
