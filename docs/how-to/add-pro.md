---
description: Add the Pro shard to an application that already uses JoobQ Core, and switch on one Pro feature.
---

# Add Pro to an existing application

*How-to · Pro*

## Prerequisites

- An application on JoobQ Core 0.8.0 or newer (below 0.9.0).
- Nothing else: JoobQ Pro 0.9.0 is MIT-licensed and free, and it has no licence key.

## Steps

1. Replace the `joobq` dependency with `joobq_pro`, which requires `joobq >= 0.8.0, < 0.9.0`:

   ```yaml
   dependencies:
     joobq_pro:
       github: azutoolkit/joobq-pro
       version: ~> 0.9.0
   ```

2. Run `shards install` and commit `shard.lock`.
3. Require Pro where you required Core; your job classes and queues stay as they are:

   <!-- illustrative: the application's boot file -->
   ```crystal
   require "joobq_pro"
   ```

4. Switch on one feature: a [workflow](build-and-run-workflows.md), a [rate limit](rate-limit-a-job-class.md), or the metrics middleware (`config.middlewares.unshift(JoobQPro::Middleware::Metrics.instance)`).
5. On shutdown, stop Pro before Core: `JoobQPro.shutdown`, then `JoobQ.shutdown`.

## Verify

- `shards install` lists `joobq` at a 0.8 release and `joobq_pro (0.9.0)`.
- At boot the log shows no licence warning: Pro 0.9.0 reads no licence key (`JOOBQ_PRO_LICENSE` is ignored).
- Run [Your first Pro workflow](../tutorials/first-pro-workflow.md): it prints `Processed order 42`.

## See also

- [Open Source vs Pro vs JoobQUI](../explanation/pro-features.md)
- [Compatibility and feature availability](../reference/compatibility.md)
