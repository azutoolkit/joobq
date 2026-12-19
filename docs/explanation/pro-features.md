---
description: What the core, JoobQ Pro and the JoobQUI console each add, and how a team grows from one to the next.
---

# Open Source vs Pro vs JoobQUI

*Explanation · Core · Pro · JoobQUI*

JoobQ comes in three layers that stack: the open-source `joobq` shard runs jobs, Pro adds durable workflows and coordination on top of it, and JoobQUI is a self-hosted console and API that operates both. Core and Pro are one MIT-licensed shard: `require "joobq"` loads Core, `require "joobq/pro"` loads both. JoobQUI is commercial. You can start with Core alone and add the others without rewriting your jobs.

## When to use it

- **A single app with background emails and exports.** Core is enough: typed jobs, retries, dead letters, throttling, expiry.
- **Multi-step business processes.** Add Pro when a checkout or onboarding needs steps, signals, timers and compensation.
- **A team that operates queues in production.** Add JoobQUI for a console with roles, audit, alerts, `/metrics`, and workers in eight more languages.

## How it works

```mermaid
flowchart LR
  App[Your Crystal app] --> Core[joobq shard]
  App --> Pro["joobq/pro, same shard"]
  Pro --> Core
  Core --> Redis[(Your Redis)]
  UI[JoobQUI, self-hosted] --> Redis
  UI --> PG[(Your PostgreSQL)]
  SDK[Python, TypeScript, Go, ... workers] -->|HTTPS| UI
```

Pro uses the same Redis as Core. JoobQUI reads and writes the same Redis keys as your workers, and keeps accounts, tokens and the audit log in PostgreSQL.

## Example

One shard entry serves both; the require line chooses what is loaded:

```yaml
dependencies:
  joobq:
    github: azutoolkit/joobq
    version: ~> 0.9
```

<!-- illustrative: Pro: the two require lines an application chooses between -->
```crystal
require "joobq"     # Core only
require "joobq/pro" # Core and Pro
```

Pro needs no licence key. Until 0.8 it was the separate `joobq_pro` shard and did: [Add Pro](../how-to/add-pro.md#move-from-the-joobq_pro-shard) lists what to change.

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
**JoobQUI** is sold as self-hosted software that you run next to your Redis and PostgreSQL. The JoobQ portal (app.joobq.io) is where you buy the licence and get the licence token you set as `JOOBQUI_LICENSE`: see [Get a licence and connect your deployment](../how-to/README.md#production-ops).
{% endhint %}

## Next steps

- [Why JoobQ](why-joobq.md): what each layer is good at.
- [Add Pro to an existing application](../how-to/add-pro.md).
- [Deploy self-hosted JoobQUI](https://joobq-website.onrender.com/docs/how-to/deploy-licensed-self-hosted).
