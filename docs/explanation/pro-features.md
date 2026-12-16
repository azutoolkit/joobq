---
description: What the open-source core, the Pro shard and the JoobQUI console each add, and how a team grows from one to the next.
---

# Open Source vs Pro vs JoobQUI

*Explanation · Core · Pro · JoobQUI*

JoobQ comes in three layers that stack, all MIT-licensed and free: the open-source `joobq` shard runs jobs, the `joobq_pro` shard adds durable workflows and coordination on top of it, and JoobQUI is a self-hosted console and API that operates both. You can start with Core alone and add the others without rewriting your jobs.

## When to use it

- **A single app with background emails and exports.** Core is enough: typed jobs, retries, dead letters, throttling, expiry.
- **Multi-step business processes.** Add Pro when a checkout or onboarding needs steps, signals, timers and compensation.
- **A team that operates queues in production.** Add JoobQUI for a console with roles, audit, alerts, `/metrics`, and workers in eight more languages.

## How it works

```mermaid
flowchart LR
  App[Your Crystal app] --> Core[joobq shard]
  App --> Pro[joobq_pro shard]
  Pro --> Core
  Core --> Redis[(Your Redis)]
  UI[JoobQUI, self-hosted] --> Redis
  UI --> PG[(Your PostgreSQL)]
  SDK[Python, TypeScript, Go, ... workers] -->|HTTPS| UI
```

Pro requires Core (`joobq >= 0.8.0, < 0.9.0` for Pro 0.9.0) and uses the same Redis. JoobQUI reads and writes the same Redis keys as your workers, and keeps accounts, tokens and the audit log in PostgreSQL.

## Example

The two shard entries, as the documentation fixtures pin them:

```yaml
# Core only
dependencies:
  joobq:
    github: azutoolkit/joobq
    version: "= 0.5.6"
```

```yaml
# Pro; it brings joobq with it
dependencies:
  joobq_pro:
    github: azutoolkit/joobq-pro
    version: ~> 0.9.0
```

A Pro program needs nothing else: Pro 0.9.0 has no licence key, reads no `JOOBQ_PRO_LICENSE` and prints no licence warning at boot.

## Options

| Capability | Core | Pro | JoobQUI |
| --- | --- | --- | --- |
| Typed jobs, Redis queues, workers, retries, DLQ, redrive | yes | yes (Core's) | operate them: pause, resize, redrive, purge, export |
| Delayed, recurring and cron jobs | process-local | + workflow schedules | fires YAML `schedulers:`; manages workflow schedules |
| Throttle per queue, job expiry | yes | yes (Core's) | |
| Cross-process rate limit, durable batches, unique jobs | | yes | |
| Durable workflows, sagas, signals, timers, build ids | | yes | inspect and act on runs |
| Worker languages | Crystal | Crystal | + Python, TypeScript, Ruby, Go, Rust, Java, PHP, .NET through the SDK gateway |
| Prometheus `/metrics`, roles, API tokens, audit log, TOTP, OIDC | | | yes |
| HTTP management API | `/joobq/*`, bearer tokens, off by default | + JSON metrics routes | `/api/v1`, described at `/api/v1/openapi.json` |

The full, row-by-row list is the [feature matrix](../reference/compatibility.md).

{% hint style="info" %}
**JoobQ Pro 0.9.0 is MIT-licensed and free.** It has no licence key and no tiers: workflows, batches, unique jobs, rate limits, timeouts, metrics, alerting and log export work for everyone. `JOOBQ_PRO_LICENSE` is read by nothing.
{% endhint %}

{% hint style="info" %}
**JoobQUI 0.9.0 is MIT-licensed and free too.** You host it next to your own PostgreSQL and Redis; its setup page asks only for those two connections. There is no licence, no portal, no trial and no tiers.
{% endhint %}

## Next steps

- [Why JoobQ](why-joobq.md): what each layer is good at.
- [Add Pro to an existing application](../how-to/add-pro.md).
- [Deploy self-hosted JoobQUI](https://www.joobq.io/docs/).
