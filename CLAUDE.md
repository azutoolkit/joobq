# JoobQ - Claude Code Context

## Project Overview

JoobQ is an enterprise-grade, high-performance asynchronous job queue system for the Crystal programming language. It uses Redis-backed persistence and Crystal's fiber-based concurrency.

- **Version:** 0.9.0
- **License:** MIT
- **Crystal:** 1.22.0+ (CI tests 1.22.0, 1.22.3 and `latest`; `latest` is reported, not gating)
- **Dependencies:** redis, cron_parser
- **Redis:** 6.2+ (FIFO claims use `BLMOVE`/`LMOVE`; per-process recovery uses per-owner processing lists and a heartbeat sorted set); CI tests 6.2.24, 7.4.12 and 8.0.6 (`.github/workflows/ci.yml`; `.github/scripts/test_ci_matrix.py` keeps this line, the README and `docs/reference/compatibility.md` in step with it)

## Architecture Summary

### Core Components

| Component | File | Purpose |
|-----------|------|---------|
| Job | `src/joobq/job.cr` | Job module with status tracking, serialization, scheduling |
| Queue | `src/joobq/queue.cr` | Generic Queue(T) managing job lifecycle and workers |
| Worker | `src/joobq/worker.cr` | Fiber-based job processors with batch processing |
| RedisStore | `src/joobq/redis_store.cr` | Redis persistence, FIFO reliable queue (RPUSH + BLMOVE LEFT LEFT), per-process recovery |
| Scheduler | `src/joobq/scheduler.cr` | Cron and recurring job scheduling |
| Configure | `src/joobq/configure.cr` | Central configuration with DSL macros |

### Middleware Pipeline

- **Throttle** (`src/joobq/middlewares/throttle.cr`) - Rate limiting per queue
- **Retry** (`src/joobq/middlewares/retry.cr`) - Exponential backoff retry logic
- **Timeout** (`src/joobq/middlewares/timeout.cr`) - Job expiration handling

### JoobQ Pro (`src/pro/`, opt-in)

`require "joobq/pro"` (`src/pro.cr`) loads Core and Pro; `require "joobq"` does not load Pro (`src/joobq.cr` globs
`src/joobq/**` only, so nothing of Pro may live there). Module `JoobQPro`: `workflows/` (durable workflow engine, DSL,
Lua scripts), `durable/` and `batches/`, `unique_jobs/`, `rate_limiting/`, `timeout/`, `metrics/`, `log/`,
`error_codes.cr` (JQ-7xx). Redis keys stay under `joobq_pro:`. MIT, no licence key. Specs are in `spec/pro/` with
their own `spec_helper.cr`; `crystal spec spec/pro` runs them alone.

### Supporting Components

- **QueueFactory** - Runtime queue creation from YAML config
- **ErrorMonitor** - Error tracking and alerting system
- **DeadLetterManager** - Failed job management
- **APIServer** - REST API on port 8080

## Build and Test Commands

```bash
# Install dependencies
shards install

# Run all tests (requires Redis)
crystal spec

# Run specific test file
crystal spec spec/job_spec.cr

# Start Redis for testing
docker-compose up -d

# Build the project
crystal build src/joobq.cr

# Run with configuration
JOOBQ_ENV=development crystal run src/joobq.cr
```

## Code Conventions

### Naming

- Classes/Modules: `PascalCase` (e.g., `RedisStore`, `BaseQueue`)
- Methods/Variables: `snake_case` (e.g., `claim_jobs_batch`, `worker_id`)
- Constants: `SCREAMING_SNAKE_CASE` (e.g., `DELAYED_SET`, `BLOCKING_TIMEOUT`)
- Predicate methods: `?` suffix (e.g., `running?`, `past_expiration?`)
- State mutators: `!` suffix (e.g., `running!`, `dead!`, `stop!`)

### Crystal Idioms

- 2-space indentation
- Doc comments with `#` above declarations
- Use `getter`/`property` for instance variables with auto-generated accessors
- Generic types: `Queue(T)`, `Worker(T)` where T is job class
- JSON serialization via `include JSON::Serializable`
- Macros for DSL: `macro queue(...)`, `macro register_job(...)`

### Error Handling

- Custom exception classes: `ConfigValidationError`, `QueueFactoryError`
- Use `Log.error &.emit(...)` for structured logging
- ErrorContext class for rich error information
- Automatic retry with exponential backoff

## Key Files Reference

### Entry Points

- `src/joobq.cr` (198 lines) - Main entry point, module definition, configuration API
- `src/joobq/configure.cr` (324 lines) - Configuration DSL and settings

### Core Logic

- `src/joobq/job.cr` (233 lines) - Job module with status enum, enqueue methods
- `src/joobq/queue.cr` (198 lines) - Queue class, BaseQueue interface
- `src/joobq/worker.cr` (232 lines) - Worker with batch processing, error handling
- `src/joobq/redis_store.cr` - Redis operations, FIFO claim (BLMOVE/LMOVE, Redis 6.2+) and recovery to the head

### Configuration

- `config/joobq.base.yml` - Base YAML configuration
- `config/joobq.test.yml` - Test environment configuration
- `src/joobq/yaml_config_loader.cr` - YAML loading and validation

### Testing

- `spec/spec_helper.cr` - Test setup with Redis, job registration
- `spec/helpers/all_test_jobs.cr` - Test job definitions

## Common Development Tasks

### Creating a New Job

1. Create class including `JoobQ::Job`
2. Define `@queue` name
3. Implement `perform` method
4. Register with `QueueFactory.register_job_type(MyJob)`

### Adding a Queue

Use macro in configuration:
```crystal
JoobQ.configure do
  queue "my_queue", 10, MyJob, {limit: 100, period: 1.minute}
end
```

### Creating Middleware

1. Create class including `JoobQ::Middleware`
2. Implement `matches?(job, queue)` - when to apply
3. Implement `call(job, queue, worker_id, next_middleware)` - middleware logic

## Environment Variables

| Variable | Purpose | Default |
|----------|---------|---------|
| `REDIS_HOST` | Redis server host | localhost |
| `REDIS_PORT` | Redis server port | 6379 |
| `REDIS_PASS` | Redis password | nil |
| `REDIS_URL` | `redis://[user:password@]host[:port][/db]`, `rediss://` (TLS, ACL user) or `unix:///path.sock[?db=N]`; used as is, wins over `REDIS_HOST/PORT/PASS` | nil |
| `REDIS_TLS_VERIFY`, `REDIS_CA_FILE` | Check the TLS certificate chain and host name (default true; bad values are errors), extra CA PEM to trust beside the system's | true, system CAs |
| `REDIS_POOL_SIZE` | Connection pool size | 500 |
| `REDIS_POOL_TIMEOUT` | Pool timeout seconds | 2.0 |
| `JOOBQ_ENV` | Environment (development/test/production) | development |
| `JOOBQ_CONFIG_PATH` | Custom config file path | auto-discovered |

## Job Status Flow

```
Enqueued -> Running -> Completed
    |          |
    v          v
Scheduled   Retrying -> Dead
    |          ^
    v          |
Expired -------+
```

## Redis Key Patterns

Every key is under `joobq:v1:` (`JoobQ::Keys`, `src/joobq/keys.cr`): ask `Keys` for a name, never build the string.

| Key | Purpose |
|-----|---------|
| `joobq:v1:queue:{queue}` | Jobs waiting (list; RPUSH to the tail, claim from the head) |
| `joobq:v1:processing:{queue}:{owner}` | Jobs one process is running (list; `joobq:v1:processing:{queue}` is the pre-0.6 shared list) |
| `joobq:v1:processing-owners` | Process heartbeats (sorted set, score = last beat in ms) |
| `joobq:v1:delayed_jobs` | Scheduled/retry jobs (sorted set) |
| `joobq:v1:dead_letter` / `joobq:v1:dead_letter:counts` | Failed jobs (sorted set) / per-queue counts |
| `joobq:v1:stats:{name}` | Counter hashes (`processed`, `completed`, ...; one field per queue, plus `global`); `stats:latency` |
| `joobq:v1:retry_lock:{jid}` | Idempotent retry locks |
| `joobq:v1:error_counts` / `recent_errors` / `error_index` | Error counts (hash) / error contexts / index |
| `joobq:v1:paused:{queue}` | Pause flag, shared across processes |
| `joobq:v1:config:{queue}` | Desired concurrency + `set_at` (hash) |
| `joobq:v1:worker:{id}` / `joobq:v1:workers` | Worker heartbeat (TTL'd JSON) / index (zset) |
| `joobq:v1:schedule:{entry}[:{tick}]` | Claims of YAML `schedulers:` ticks |
| `joobq:v1:events` / `joobq:v1:events:live` | Lifecycle event stream / pub-sub channel |
| `joobq:v1:delivery-bridge:{queue}` | Set while JoobQ Pro's leased delivery (`src/pro/`) owns the queue |

## Reviews go through Vintage

Changes to this repository are reviewed and landed in Vintage (https://vintage-90pk.onrender.com/azutoolkit).

- Push the branch, then open the review with the Vintage MCP tool `vintage_submit_changeset` (repository, head,
  title, intent, why, claims). For a new commit on an open review, push and call it again with `review`.
- Do not open a pull request with `gh` or the GitHub API unless the user asks for one. Vintage adopts a
  hand-opened pull request with the owner of the GitHub account as the review's author, and the author of a review
  cannot approve it: with one maintainer, nobody can. A review opened by the agent is approved by its supervisor.
- Follow the review with `vintage_wait_for_work`, and ask to land with `vintage_request_land` once its policy is met.
- A session without the Vintage tools pushes the branch and says so.
