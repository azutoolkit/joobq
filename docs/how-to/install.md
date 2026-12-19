---
description: Install Crystal, Redis and the JoobQ shard, and check that each one works.
---

# Install JoobQ and its prerequisites

*How-to · Core · Pro*

## Prerequisites

- Crystal 1.22 or newer and Shards (`joobq` 0.9.0 declares `crystal: ">= 1.22.0"`).
- A Redis server your workers can reach. JoobQ connects to `localhost:6379` unless `REDIS_URL` or `REDIS_HOST`/`REDIS_PORT` say otherwise.

## Steps

1. Add JoobQ to `shard.yml`:

   ```yaml
   dependencies:
     joobq:
       github: azutoolkit/joobq
       version: ~> 0.9
   ```

   Pro is in the same shard. A program that uses it requires `joobq/pro` instead of `joobq`; nothing else is installed.

2. Install, and commit the resulting `shard.lock`:

   ```sh
   shards install
   ```

3. Point JoobQ at your Redis if it is not on `localhost:6379`:

   ```sh
   export REDIS_URL=redis://redis.internal:6379/0
   ```

## Verify

- `shards install` prints `I: Installing joobq (0.9.0)`, then `I: Writing shard.lock`.
- `redis-cli -u "$REDIS_URL" ping` answers `PONG`.
- Run [Your first background job](../tutorials/first-background-job.md): it prints `Processed order 42`.

## See also

- [Compatibility and feature availability](../reference/compatibility.md)
- [Connect to Redis](connect-to-redis.md): TLS, ACL users and pool size.
