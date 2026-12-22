---
description: Start with the installed version, then follow the job through its actual processing path.
---

# Troubleshoot

*How-to · Core · Pro*

## The worker starts but processes nothing

Check the queue registry first. “Memoized 0 queues” means there are no configured queues to start. Require job files before registration, register their concrete types, and ensure the job's `@queue` matches the configured queue.

Next compare producer and worker Redis host, port, database, and TLS configuration. Confirm the enqueue call actually ran. Do not print credentials or rely on Redis connectivity as proof that a worker is alive.

## The TUI shows zero jobs

Use `azu jobs:status --json` from the application directory. Confirm the initializer is loadable and workers are registered/alive. Very short jobs may finish between polls; inspect completion history or logs rather than expecting a permanent processing count.

`forge` in JoobQ 0.9.0 and earlier does not start `WorkerRegistry`, so the worker list can be empty while jobs complete. Update JoobQ, or call `JoobQ::WorkerRegistry.new.start` before `forge`; see [release-specific notes](../reference/compatibility.md).

The legacy queue view does not automatically include Delivery receipts or Pro workflow history. Use the matching integration and [management guide](../reference/azu-cli-and-terminal.md). An unavailable provider is different from zero work.

## “management tokens are required”

The management API was enabled without any nonempty role token. Either disable the API when it is not needed, or configure [management credentials](secure-management-access.md). `forge` logs `Rest API Enabled: true` or `false` at start.

## Pro cannot be loaded

Pro is part of the `joobq` shard from 0.9.0 and needs no licence key and no extra dependency. `can't find file 'joobq/pro'` means the installed `joobq` is older than 0.9.0: check `shard.lock`. An application that still depends on the retired `joobq_pro` shard should drop that entry and follow [Add Pro](add-pro.md).

## Compilation fails after an upgrade

Record `crystal --version`, `shard.lock`, and the complete `--error-trace`. Use Crystal 1.22.1 for these examples. Check that Core was not upgraded independently of Pro's pinned revision. Do not edit `lib/` as a permanent fix; update the dependency or application configuration and commit the lockfile.

## Jobs repeat or disappear from the DLQ

Retries and recovery can repeat attempts. Inspect the stable business identity and external result before replaying. The documented Redis DLQ does not enforce `dead_letter_ttl`. If records disappear, investigate replay, purge/reset operations, Redis eviction, and restore history rather than assuming the seven-day setting removed them. Define retention long enough for incident response and monitor DLQ growth.

## Redis TLS or pool failures

Check certificate hostname/trust, credentials, Redis database, connection limits, and timeout budgets. Never treat turning off TLS verification as a production fix. See [Redis connections](connect-to-redis.md).

When reporting an issue, include redacted configuration, exact revisions, processing API, reproduction steps, and observed versus expected outcomes.
