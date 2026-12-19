---
description: Load JoobQ Pro in an application that already uses JoobQ, switch on one Pro feature, and move over from the retired joobq_pro shard.
---

# Add Pro to an existing application

*How-to · Pro*

From JoobQ 0.9.0, Pro is part of the `joobq` shard under the same MIT licence. There is nothing to buy, no second shard to install and no licence key.

## Prerequisites

- An application on JoobQ 0.9 or newer.

## Steps

1. Keep the `joobq` dependency as it is:

   ```yaml
   dependencies:
     joobq:
       github: azutoolkit/joobq
       version: ~> 0.9
   ```

2. Require Pro where you required Core; it loads Core too, and your job classes and queues stay as they are:

   <!-- illustrative: Pro: the application's boot file -->
   ```crystal
   require "joobq/pro"
   ```

   `require "joobq"` alone does not load Pro, so an application that does not use it compiles none of it.
3. Switch on one feature: a [workflow](build-and-run-workflows.md), a [rate limit](rate-limit-a-job-class.md), or the metrics middleware (`config.middlewares.unshift(JoobQPro::Middleware::Metrics.instance)`).
4. On shutdown, stop Pro before Core: `JoobQPro.shutdown`, then `JoobQ.shutdown`.

## Move from the `joobq_pro` shard

Until 0.8, Pro was a separate shard in a private repository and needed a licence key. To move an application over:

1. In `shard.yml`, remove the `joobq_pro` entry and depend on `joobq` `~> 0.9`. Run `shards install` and commit `shard.lock`.
2. Replace `require "joobq_pro"` with `require "joobq/pro"`. The `JoobQPro` names are unchanged.
3. Delete calls to `JoobQPro.init`, `validate_license`, `licensed?`, `license`, `tier`, `feature?` and `with_feature`, and any `rescue JoobQPro::LicenseError`: they no longer exist. Every feature is available.
4. Remove `JOOBQ_PRO_LICENSE` and `JOOBQ_PRO_LICENSE_FILE` from your secrets, and the Git credentials your build used for the private repository.

Redis is untouched: Pro reads and writes the same `joobq_pro:` keys as before, so runs in flight continue and nothing is migrated. Deploy the new build the way you deploy any other.

## Verify

- `shards install` lists `joobq (0.9.0)` or newer, and no `joobq_pro`.
- The application starts with no `JOOBQ_PRO_LICENSE` set and logs no licence warning.
- Run [Your first Pro workflow](../tutorials/first-pro-workflow.md): it prints `Processed order 42`.

## See also

- [Open Source vs Pro vs JoobQUI](../explanation/pro-features.md)
- [Compatibility and feature availability](../reference/compatibility.md)
