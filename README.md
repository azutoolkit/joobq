# JoobQ

<div align="center">

![JoobQ Logo](./joobq-logo.png)

**Background jobs for Crystal on your own Redis: typed jobs, retries, dead letters and cron. MIT licensed.**

[![CI](https://github.com/azutoolkit/joobq/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/azutoolkit/joobq/actions/workflows/ci.yml)
[![Version](https://img.shields.io/github/v/tag/azutoolkit/joobq?label=version&sort=semver)](https://github.com/azutoolkit/joobq/tags)
[![Crystal](https://img.shields.io/badge/crystal-%3E%3D%201.22.0-black)](docs/reference/compatibility.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[Quickstart](#quickstart) • [Documentation](https://azutoolkit.github.io/azu/docs/joobq/) • [Other languages, workflows, console](#beyond-crystal-sdks-workflows-and-a-console) • [joobq.io](https://www.joobq.io)

</div>

---

JoobQ is the open-source core of [joobq.io](https://www.joobq.io). This shard runs jobs in any Crystal program, straight on
your Redis, with no server and no licence key. Durable workflows ship in the same shard (`require "joobq/pro"`); worker
SDKs for nine more languages and an operator console build on it: see [Beyond Crystal](#beyond-crystal-sdks-workflows-and-a-console).

## Quickstart

You need Crystal 1.22 or newer and a Redis 6.2 or newer server on `localhost:6379`.

**1. Add the shard** to your `shard.yml`, then run `shards install`:

```yaml
dependencies:
  joobq:
    github: azutoolkit/joobq
    version: ~> 0.9.0
```

**2. Write a job and a worker** in `src/worker.cr`:

<!-- The same program as examples/docs/core/first_job.cr, which CI compiles. Change both together. -->
```crystal
require "joobq"

struct ProcessOrderJob
  include JoobQ::Job

  @queue = "orders"
  getter order_id : Int64

  def initialize(@order_id : Int64)
  end

  def perform
    puts "Processed order #{order_id}"
  end
end

JoobQ.configure do |config|
  config.rest_api_enabled = false
  queue "orders", 2, ProcessOrderJob
end

ProcessOrderJob.enqueue(order_id: 42_i64)
JoobQ.forge
```

**3. Run it:**

```sh
crystal run src/worker.cr
```

Among JoobQ's log lines you should see `Processed order 42`. Press Ctrl-C to stop: the worker finishes its job first.

Next: the [first background job tutorial](docs/tutorials/first-background-job.md) explains each line, and
[Write and enqueue jobs](docs/how-to/write-and-enqueue-jobs.md), [Handle failures](docs/how-to/handle-failures.md) and
[Run cron and recurring jobs](docs/how-to/run-cron-and-recurring-jobs.md) cover what most applications need next.

## Beyond Crystal: SDKs, workflows and a console

| You need | Use | Licence |
| --- | --- | --- |
| Jobs, retries, dead letters and cron in a Crystal application | This shard | MIT, free |
| Workers in Python, TypeScript, Ruby, Go, Rust, Java, PHP, .NET or Elixir, on queues every language shares | The [JoobQ SDKs](https://www.joobq.io/languages) | SDKs are MIT; they connect to a JoobQUI server |
| Durable workflows, sagas with compensation, batches, unique jobs, rate limits | [JoobQ Pro](docs/explanation/pro-features.md), in this shard: `require "joobq/pro"` | MIT, free |
| A console for operators: live queues, dead-letter triage, roles, audit log | [JoobQUI](https://www.joobq.io/console), self-hosted on your servers | Commercial, 14-day trial without a card |

[![The JoobQUI console: live throughput, latency percentiles, queues and dead letters](./joobqui-console.webp)](https://www.joobq.io/console)

*The JoobQUI console, shown with synthetic data.*

SDK workers long-poll the gateway of a JoobQUI server that you host; they never hold Redis credentials. Six SDKs
install from their registries:

```sh
pip install joobq                             # Python
npm install joobq                             # TypeScript
gem install joobq                             # Ruby
go get github.com/azutoolkit/joobq-sdk-go     # Go
cargo add joobq                               # Rust
composer require azutoolkit/joobq             # PHP
```

Java, .NET and Elixir are in the [SDK install guide](https://www.joobq.io/docs/develop/).

- [Start a server and run your first worker](https://www.joobq.io/docs/quickstart.html)
- [What is open source and what a licence adds](https://www.joobq.io/comparison)
- [Pricing](https://www.joobq.io/pricing): one flat price per deployment; workers, accounts and jobs are not counted

## Overview

Start with the **[unified JoobQ and JoobQ Pro documentation](docs/README.md)**: released-version quick starts, Core concepts, Pro workflows, configuration, and recovery guides. [Adding Pro](docs/how-to/add-pro.md) explains repository access, the compatible dependency pair, and feature setup.

For workflows, follow the [typed DSL quick start](docs/tutorials/first-pro-workflow.md), part of the `joobq` shard since **0.9.0** (`require "joobq/pro"`), then explore [sequential and parallel flows](docs/tutorials/parallel-workflow-dsl.md). The authoring API remains a preview; existing constructors remain supported.

Explore task-based [Guides](docs/how-to/README.md), reusable [Design Patterns](docs/explanation/application-architecture.md), [Production Deployment](docs/explanation/application-architecture.md), and [preparing a cloud deployment](docs/how-to/prepare-a-cloud-deployment.md) on your own infrastructure.

> Enterprise v1 remains under review. The opt-in [leased runtime and migration guide](design/durable-runtime-guide.md) describes the new delivery API, management authentication and compatibility changes. See [validation and open release gates](design/implementation-validation.md) before deployment.

**JoobQ** is an asynchronous job queue system built for the Crystal programming language. Designed for both simplicity and scalability, JoobQ provides a robust framework for managing background job processing in applications of any size—from startup MVPs to large-scale distributed systems.

### Why Choose JoobQ?

JoobQ combines the performance advantages of Crystal with the reliability of Redis to deliver a job queue system that doesn't compromise on speed, reliability, or developer experience.

**Performance**

- Batched Redis operations; measure sustained completion throughput for your workload
- Built on Crystal's efficient concurrency model
- Optimized Redis operations for minimal latency

**Reliability**

- Automatic retry mechanisms with exponential backoff
- Dead letter queue for failed job analysis
- Job expiration: a job past its `expires` deadline is dead-lettered instead of started (there is no execution timeout: a running job is not stopped)
- At-least-once delivery: a job can run more than once, and enqueues are not deduplicated
- Graceful draining and best-effort requeue; jobs must tolerate redelivery

**Developer Experience**

- Clean, intuitive API following Crystal idioms
- Optional REST management API: off by default, guarded by bearer tokens
- Type-safe job definitions
- Minimal configuration required

**Flexibility**

- Priority-based queue processing
- Cron-like recurring job scheduling
- Dynamic throttling and rate limiting
- Middleware support for cross-cutting concerns

### Key Features

- **🚀 Measured Performance**: Benchmark completed work with your payloads, TLS and durability settings; see [current evidence and open release gates](design/implementation-validation.md)
- **⚡ Priority Queues**: Configure worker allocation based on queue priority
- **🔄 Retry Logic**: Built-in exponential backoff and customizable retry strategies
- **⏰ Scheduling**: Cron-style recurring jobs and delayed execution
- **🎯 Throttling**: Fine-grained rate limiting to prevent system overload
- **📊 Monitoring**: Comprehensive REST API for metrics and job management
- **🔌 REST Management API**: Routes under `/joobq/*`, off by default, with bearer tokens for reader, operator and admin roles
- **🛡️ Error Tracking**: Detailed error monitoring and reporting
- **♻️ Dead Letter Queue**: Automatic handling of failed jobs
- **🔒 Type Safety**: Compile-time guarantees for job definitions

### Table of Contents

- [JoobQ](#joobq)
  - [Quickstart](#quickstart)
  - [Beyond Crystal: SDKs, workflows and a console](#beyond-crystal-sdks-workflows-and-a-console)
  - [Overview](#overview)
    - [Why Choose JoobQ?](#why-choose-joobq)
    - [Key Features](#key-features)
    - [Table of Contents](#table-of-contents)
  - [Getting Started](#getting-started)
    - [Prerequisites](#prerequisites)
    - [Quick Installation](#quick-installation)
  - [Installation](#installation)
  - [Usage](#usage)
    - [Environment Variables](#environment-variables)
    - [Configuration](#configuration)
    - [Configuration Properties](#configuration-properties)
    - [Example Configuration with All Properties](#example-configuration-with-all-properties)
    - [Defining Queues](#defining-queues)
    - [Queue Throttling](#queue-throttling)
      - [Queue Throttle Limit Property](#queue-throttle-limit-property)
      - [How They Work Together](#how-they-work-together)
      - [Summary](#summary)
    - [Defining Jobs](#defining-jobs)
      - [Best Practices for Defining Jobs](#best-practices-for-defining-jobs)
    - [Encrypting Job Arguments](#encrypting-job-arguments)
        - [Idempotency](#idempotency)
        - [Simple Primitive Types for Arguments](#simple-primitive-types-for-arguments)
        - [Number of Arguments](#number-of-arguments)
  - [JoobQ HTTP Server](#joobq-http-server)
    - [Rest API](#rest-api)
    - [GET /joobq/jobs/registry](#get-joobqjobsregistry)
    - [POST /joobq/jobs](#post-joobqjobs)
  - [REST API](#rest-api-1)
    - [API Endpoints](#api-endpoints)
    - [Quick Start with the API](#quick-start-with-the-api)
  - [Performance](#performance)
  - [Contributing](#contributing)
  - [Security](#security)
  - [Testing](#testing)
  - [Deployment](#deployment)
  - [License](#license)
  - [Acknowledgments](#acknowledgments)

## Getting Started

### Prerequisites

Before you begin, ensure you have the following installed:

- **Crystal** 1.22.0 or newer (CI tests 1.22.0, 1.22.1 and, reported but not gating, the latest release)
- **Redis** 6.2 or newer (workers claim jobs with `BLMOVE`/`LMOVE`; CI tests 6.2, 7.4 and 8.0, on Linux x86-64 with musl, see [Compatibility](docs/reference/compatibility.md))

### Quick Installation

1. **Clone the repository** (for development):

   ```bash
   git clone https://github.com/azutoolkit/joobq.git
   cd joobq
   ```

2. **Install dependencies**:

   ```bash
   shards install
   ```

3. **Start Redis** (if not already running):

   ```bash
   redis-server
   ```

## Installation

Add the following to your `shard.yml`:

```yaml
dependencies:
  joobq:
    github: azutoolkit/joobq
    version: ~> 0.9.0
```

Then run:

```sh
shards install
```

## Usage

```crystal
require "joobq"
```

### Environment Variables

```sh
REDIS_HOST=localhost
REDIS_PORT=6379
REDIS_POOL_SIZE=500
REDIS_POOL_TIMEOUT=5.0
REDIS_PASS=somepass
REDIS_URL=rediss://user:password@redis.example.com:6380/0 # see "Connecting with a URL"
REDIS_CONNECT_TIMEOUT=5.0
REDIS_COMMAND_TIMEOUT=5.0
JOOBQ_EVENTS_MAX_BYTES=67108864
JOOBQ_PAYLOAD_KEYS=2026a:<64 hex digits>,2025:<64 hex digits> # see "Encrypting Job Arguments"
```

`JOOBQ_EVENTS_MAX_BYTES` is the most memory the `joobq:v1:events` stream may use (0 turns the limit off). The stream is also capped at about 50 000 entries. The byte limit is enforced from the worker heartbeat (every 10 s, at most one process checks per 10 s), so it is approximate: the stream can overshoot between beats, and it is trimmed to 90 % of the limit, never below 100 entries.

### Connecting with a URL

`REDIS_URL` (or `redis.url` in the YAML file) names the server in one value: `redis://[user:password@]host[:port][/database]`, `rediss://` for TLS, or `unix:///path/to/redis.sock[?db=N]`. A user name selects a Redis 6+ ACL user (`AUTH user password`; the `redis` shard alone only authenticates the default user), a password alone is the default user's, and the path is the database. Percent-encode `@ / : ? # %` inside the user name or password; a literal `+` stays a `+`. A query or fragment is refused (a credential put there would otherwise be ignored), except `db` on a unix URL.

`REDIS_URL` is used as it is, by the YAML loader and by the default store alike: `REDIS_HOST`, `REDIS_PORT` and `REDIS_PASS` do not change it, and it wins over `redis.url`. A URL that cannot be used stops start-up with a message that does not repeat it; JoobQ never falls back to a plain connection to `REDIS_HOST` because of a bad URL.

For `rediss://` the server certificate must be signed by a certificate authority JoobQ trusts (the system's, plus the PEM file in `REDIS_CA_FILE` / `redis.ca_file` if given: the file adds to the system's authorities, it does not replace them) and must be issued for the host in the URL. A certificate any trusted authority issued for another host is refused. `REDIS_TLS_VERIFY=false` (`redis.tls_verify: false`) turns both checks off; any value other than true/false/1/0/yes/no/on/off is an error. SSLv3 and TLS 1.0/1.1 are refused. The `redis` shard sends no server name (SNI), so a server that chooses its certificate by name needs a default one. For a store made from a URL the password never appears in logs, error messages or `inspect`/`pp`, and a connection that fails to authenticate is closed, never used as the default user. The host/port constructor uses the same credential-safe client and timeout policy. When several YAML files are merged, the `redis` section of the last one that has one wins. A host written with a trailing dot or an IPv6 literal in brackets is accepted.

In code: `JoobQ::RedisStore.new(url: "rediss://...", ca_file: "ca.pem")`; `store.close` ends current connections for either constructor; later requests reconnect.

### Configuration

JoobQ can be configured using the `JoobQ.configure` method. Here is an example configuration:

```crystal
JoobQ.configure do
  queue "default", 10, EmailJob

  scheduler do
    cron("*/1 * * * *") do
      # Do Something
    end
    every 1.hour, EmailJob, email_address: "john.doe@example.com"
  end
end
```

The YAML `schedulers:` section is fired by `JoobQ.forge`: each due `cron_jobs` or `recurring_jobs` entry enqueues a new
job of its class onto the queue that serves it (an unregistered job, bad `args` or a job without a queue stop `forge` with
a `ConfigValidationError`). Several processes may run `forge`: each tick is claimed in Redis and one of them enqueues it. Set
`fire_yaml_schedulers: false` under `settings:` (or `JOOBQ_FIRE_YAML_SCHEDULERS=false`) for a host that fires the entries
itself. In your own code schedule with the scheduler DSL, `config.scheduler { cron "*/5 * * * *" { ... } }`.

### Configuration Properties

The `JoobQ::Configure` struct provides several properties that can be customized to configure the JoobQ system:

- `default_queue`: The name of the default queue. Defaults to `"default"`.
- `retries`: The number of retries for a job. Defaults to `3`.
- `expires`: The expiration time for a job. Defaults to `3.days`.
- `timeout`: Deprecated. Not enforced: JoobQ Core does not stop a job that runs longer, and setting it (YAML `timeout`, `JOOBQ_TIMEOUT` or `config.timeout =`) logs one warning per process saying so. Its only reader is JoobQ Pro, whose `Job#with_timeout` uses it as the default limit. Defaults to `2.seconds`.
- `failed_ttl`: The time-to-live for failed jobs. Defaults to `7.days`.
- `dead_letter_ttl`: The time-to-live for jobs in the dead letter queue. Defaults to `7.days`.
- `job_registry`: An instance of `JobSchemaRegistry` for managing job schemas.
- `store`: The store instance used for job storage and retrieval. Defaults to `RedisStore`.

### Example Configuration with All Properties

```crystal
JoobQ.configure do |config|
  config.default_queue = "default"
  config.retries = 5
  config.expires = 2.days
  config.failed_ttl = 1.minute
  config.dead_letter_ttl = 14.days

  queue "default", 10, EmailJob
  queue "priority", 5, PriorityJob, throttle: { limit: 100, period: 1.minute }

  scheduler do
    cron("*/1 * * * *") do
      # Do Something
    end
    every 1.hour, EmailJob, email_address: "john.doe@example.com"
  end
end
```

### Shutting Down

**Changed:** `JoobQ.forge` now traps `SIGTERM`, `SIGINT` and `SIGHUP` by default, replacing any handler your
application installed for them earlier (use `trap_signals: false` to keep yours).

`JoobQ.forge` traps `SIGTERM`, `SIGINT` and `SIGHUP` (`Process.on_terminate` covers all three): it calls
`JoobQ.shutdown` and then exits the process. **With the trap installed `forge` never returns**, and code after the
call does not run.

| Exit status | Meaning |
|---|---|
| 0 | clean shutdown: every job finished |
| 3 | the deadline passed with jobs still running; they were returned to their queues |
| 1 | a second signal, more than a second after the first, ended the shutdown early |

Pass `trap_signals: false` (or set `JOOBQ_TRAP_SIGNALS=0`) when your application installs its own handlers and
calls `JoobQ.shutdown` itself; `forge` then returns once the shutdown has finished.

```crystal
JoobQ.forge(trap_signals: false, shutdown_timeout: 20.seconds)
# elsewhere, in your own handler:
JoobQ.shutdown(20.seconds)
```

`JoobQ.shutdown(timeout = JoobQ::SHUTDOWN_TIMEOUT)` (15 seconds) stops, in order and within `timeout` in total: the
REST API started by `forge`, the schedulers (cron, recurring, delayed, the reaper) and the workers of every queue. It
then waits for the jobs that are running, and at the deadline (one second before `timeout`, which is kept for what
follows) it puts every job that is still running, and every job that was claimed but had not started, back at the head
of its queue, so they run next, in the order this process took them, and flushes the latency counters. `JoobQ.abandoned_jobs` says how many it had
to put back. It is safe to call more than once and from any fiber: the first call does the work and returns `true`,
later calls (also while the first runs) wait for it and return `false`. After a shutdown the queues of the process
cannot be started again.

A job that is put back keeps executing in the old process until it ends (a fiber cannot be killed), and may finish
its own side effects inside `perform`. What JoobQ does for that execution is switched off: it is not retried,
dead-lettered, counted, announced or removed from the processing list, so the requeued copy is the only one JoobQ
schedules. Workers claim nothing once the shutdown has begun.

Jobs put back run again from the start, possibly in another process while this one winds down, so they must be safe to
run twice, as they must be after a crash. A process that is killed (`SIGKILL`) cannot do this; its jobs stay in its
own processing list (`joobq:v1:processing:<queue>:<owner>`). Each process claims into its own list and publishes a
heartbeat (the `joobq:v1:processing-owners` sorted set). Start-up recovery (`Queue#start`), the expired-job reaper and
`POST /joobq/queues/:name/reprocess` return **every** job a crashed or stopped process left in processing back to the
head of its queue, in the order it was claimed, so it runs before newer work. Recovery reclaims a process's list only
once that process's heartbeat has lapsed (`owner_ttl`, 30 seconds; the reaper looks every `reaper_interval`, 30 seconds, so recovery after a crash takes at most 60 seconds; both are configurable), so a process that starts beside live workers never
moves their in-flight jobs and never makes them run twice. Prefer a graceful stop (`SIGTERM`) in rolling deploys so
jobs come back at once rather than after the heartbeat times out. (Workers from 0.5 share one
`joobq:v1:processing:<queue>` list and publish no heartbeat; stop them before relying on 0.6 recovery — see the
CHANGELOG.)

### Defining Queues

Queues are of type Hash(String, BaseQueue) where the name of the key matches the name of the Queue.

**Example:**

```crystal
JoobQ.configure do
  queue "single", 10, Job1, {limit: 20, period: 1.minute}
  queue "example", 10, ExampleJob
  queue "failures", 5, FailJob

  # Scheduling Recurring Jobs
  scheduler do
    cron("*/1 * * * *") do
      # Do Something
    end
    cron("*/5 20-23 * * *") do
      # Do Something
    end
    every 1.hour, ExampleJob, x: 1
  end
end
```

#### Job order

A queue is first in, first out: `enqueue` appends a job to the tail of the queue's Redis list and a worker claims from
the head (`BLMOVE`/`LMOVE ... LEFT LEFT`), so with one worker claiming one job at a time jobs run in the order they were
enqueued. With several workers, or a `worker_batch_size` above one, jobs claimed together run at the same time, so they
can finish in any order. Jobs put back after a crash or at shutdown go to the head and run next; a delayed or retried
job joins the tail when it is due. Before 0.6 queues were last in, first out.

### Queue Throttling

The worker throttle mechanism in JoobQ works in conjunction with the Queue Throttle Limit property to manage the rate at
which jobs are processed. Here's how it works:

#### Queue Throttle Limit Property

The Queue Throttle limit property sets a maximum number of jobs that can be processed within a specific time frame. This
helps to control the load on the system and ensures that the job processing rate does not exceed a certain threshold.

#### How They Work Together

- **Job Availability and Throttle Limit:** The worker checks the queue for available jobs. If the number of jobs processed
  within the specified time frame reaches the throttle limit, the worker will wait until it is allowed to process more
  jobs. This prevents the system from being overwhelmed by too many jobs at once.

- **Job Expiration:** Before processing a job, the worker checks if the job has expired. If the job has expired, it is
  marked as expired and not processed. This ensures that only valid jobs are processed, reducing unnecessary work.

- **Controlled Shutdown:** The worker can be stopped gracefully by sending a termination signal. This allows for a
  controlled shutdown, ensuring that no jobs are abruptly terminated.

**Example:**

Here is an example of how you might configure the Queue Throttle limit property:

```crystal
JoobQ.configure do
  queue "default", 10, EmailJob, throttle: { limit: 100, period: 60.seconds }
end
```

In this example, the throttle limit is set to 100 jobs per 60 seconds. This means that the worker will process up to 100
jobs every 60 seconds. If the limit is reached, the worker will wait until the next period to continue processing jobs.

#### Summary

The worker throttle mechanism, combined with the Queue Throttle limit property, ensures that job processing is controlled
and efficient. By managing job availability, expiration, and processing rate, JoobQ provides a robust system for
handling job queues without overwhelming the system.

### Defining Jobs

To define Jobs, include the JoobQ::Job module, and implement the perform method.

```crystal
struct EmailJob
  include JoobQ::Job

  # Name of the queue to be processed by
  @queue   = "default"
  # Number Of Retries for this job
  @retries = 0
  # Job Expiration
  # Job expiration: an absolute deadline in Unix milliseconds
  @expires = 1.day.from_now.to_unix_ms

  # Initialize as normal with or without named tuple arguments
  def initialize(@email_address : String)
  end

  def perform
    # Logic to handle job execution
  end
end
```

**Executing Job:**

```crystal
# Enqueue the job (Async)
EmailJob.enqueue(email_address: "john.doe@example.com")

# Batch enqueue jobs
EmailJob.batch_enqueue([job1, job2, job3])

# Perform Immediately
EmailJob.new(email_address: "john.doe@example.com").perform

# Delayed
EmailJob.delay(for: 1.hour, email_address: "john.doe@example.com")

# Recurring at given interval
EmailJob.schedule(every: 1.second, email_address: "john.doe@example.com")
```

#### Best Practices for Defining Jobs

When defining jobs in JoobQ, it's important to follow certain best practices to ensure reliability and maintainability. Here are some key recommendations:

##### Idempotency

JoobQ delivers at least once, so a job can run more than once: [Delivery guarantees](docs/reference/delivery-guarantees.md) lists when. Jobs must be idempotent. This means that running the same job multiple times should produce the same result. Idempotency is crucial for ensuring that jobs can be retried safely without causing unintended side effects. To achieve idempotency:

- Avoid modifying external state directly within the job.
- Use unique identifiers (an idempotency key of your own) so that a second run of the same job is detected and does nothing: JoobQ itself does not deduplicate jobs.
- Ensure that any side effects (e.g., database updates, API calls) are safe to repeat.

##### Simple Primitive Types for Arguments

Job arguments must be simple primitive types such as integers, strings, and booleans. This ensures that the job data can be easily serialized and deserialized, and reduces the risk of errors during job execution. Complex objects or data structures should be avoided as job arguments.

##### Number of Arguments

Keep the number of arguments for jobs to a minimum. Having too many arguments can make the job definition complex and harder to maintain. As a best practice:

- Limit the number of arguments to 3-5.
- Group related arguments into a single object if necessary.
- Use default values for optional arguments to simplify job invocation.

By following these best practices, you can ensure that your jobs are reliable, maintainable, and easy to work with in the JoobQ framework.

### Encrypting Job Arguments

A job is stored as JSON in Redis (queue, processing list, retry and scheduled sets, dead letters), readable by anyone with access to Redis or a backup. Declare the sensitive properties with `encrypted_property` and they are written as AES-256-GCM sealed strings and opened again when the worker loads the job, before `perform` runs. Jobs that do not use it pay nothing.

```crystal
class ChargeJob
  include JoobQ::Job

  property order_id : Int64 = 0 # stays readable
  encrypted_property card_token : String = ""
  encrypted_property billing : Hash(String, String)? = nil

  def initialize(@order_id : Int64, @card_token : String)
  end

  def perform
    charge(card_token) # plain text here
  end
end
```

Keys: one is *current* and seals; older ones only open. A key is `id:key` (32 bytes as 64 hex digits or base64; the id is 1 to 16 of `a-z 0-9 _ -`, `default` when omitted).

```crystal
JoobQ.configure do
  payload_encryption current: "2026a:#{ENV["NEW_KEY"]}", previous: ["2025:#{ENV["OLD_KEY"]}"]
end
```

Without that call the keys come from `JOOBQ_PAYLOAD_KEYS` (comma separated `id:key`, first is current) or `JOOBQ_PAYLOAD_KEY` (one key). To rotate, put the new key first and keep the old one until no job sealed with it can still be in Redis; a retried job is rewritten with the current key.

- Each value carries its key id, a random 96 bit nonce and the tag. The job class and the property name are authenticated data, so a value copied to another field or class is refused. Renaming the class or the property makes stored values unreadable; pass `job_name:` to `encrypted_property` to pin the name.
- A job whose values cannot be opened because of the *job* (unknown key id, wrong class or field, altered, damaged) is never run: it goes to the dead-letter set as the job itself with error type `decryption_error` and a message that names the class and property but holds no value. Once the key is back, redrive it (dead-letter API or `DeadLetterQueue#redrive`) and it runs.
- A problem with the *process's keys* (none configured, `JOOBQ_PAYLOAD_KEYS` malformed) is a configuration error: the queue of a job class with encrypted properties refuses to start, enqueuing raises `JoobQ::Encryption::Error`, and a worker that meets such a job puts it back on its queue (atomically, not counted as processed) and stops claiming for a few seconds (`Encryption.key_backoff`, monotonic clock) instead of dead-lettering it.
- Values written before the property was encrypted are read as they are and sealed on the next write. Workers refuse them by default (`JoobQ.config.allow_plaintext_payloads` is `false`: the job is dead-lettered without its payload, which holds the plain values, so that legacy job is gone). When you start encrypting a property of a class that has jobs in Redis, set `allow_plaintext_payloads = true` until those jobs are drained, then remove it. The same withholding applies to any other parse error in a job class with encrypted properties (`Queue#add` and the HTTP API still accept plain values, which are then sealed). While it is true, anyone who can write to Redis can substitute an unsealed value and it will run. The management API never shows a sealed value opened, and hides plain arguments whose name looks secret (`config.redacted_payload_keys`).
- The library scrubs the plain values (and their `to_s`, `inspect`, JSON forms and the leaves of hashes and arrays; strings under 4 characters and numbers under 6 digits excepted, booleans never) from the error messages, causes and backtraces it records (error context, `job.failed` event, stored job error). It cannot scrub what your own `perform` logs. Scrubbing never raises: if it cannot be done the text is replaced by `[REDACTED: not scrubbable]`, so the job still retries or dead-letters.
- The sealed value is bound to the class and property, not to the job id: someone who can write to Redis can copy a sealed value between jobs of the same class and property. Nonces are random 96 bit values: rotate keys before about 2^32 seals per key.
- Sealing is not deterministic (random nonce per value): two serialisations of one job differ, so nothing may re-serialise a job to find it again by value.
- Properties are sealed only in the stored payload: in memory, and in your own logs, they are plain. `String` values are sealed as they are, other types as their JSON text. The size of a value is not hidden.

## JoobQ HTTP Server

The `JoobQ::APIServer` class provides a REST API to interact with the JoobQ job queue system. It listens for HTTP requests and handles job enqueuing, job registry retrieval, and queue metrics.

`JoobQ.forge` starts it when `rest_api_enabled` is set; to start it yourself (it serves until stopped):

```crystal
JoobQ::APIServer.start
```

### Rest API

JoobQ provides a REST API to interact with the job queue. Below are the available endpoints:

### GET /joobq/jobs/registry

This endpoint returns all available registered jobs and their JSON schemas that can be enqueued via the REST API.

**Request:**

```http
GET /joobq/jobs/registry HTTP/1.1
Host: localhost:8080
Authorization: Bearer <reader token>
```

**Response:**

```json
{
  "EmailJob": {
    "type": "object",
    "properties": {
      "email_address": {
        "type": "string"
      }
    },
    "required": ["email_address"]
  }
}
```

### POST /joobq/jobs

Deprecated (it answers with a `Deprecation: true` header): prefer `JoobQ.enqueue` in your own authenticated code.
The route enqueues a job and answers `201` with its id only when the job was stored.

**Request:**

```http
POST /joobq/jobs HTTP/1.1
Host: localhost:8080
Authorization: Bearer <operator token>
Content-Type: application/json

{
  "queue": "example",
  "job_type": "ExampleJob",
  "data": {"x": 10},
  "retries": 3,
  "delay": 60
}
```

`queue` and `job_type` must name a queue and the job class it runs. `data` is the job's own JSON (its arguments,
passed on unchanged). `retries` (0 to 10) and `delay` in seconds (0 to 86400) are optional. `priority` is validated and
has no effect. `data` that does not fit the job class answers `422` and nothing is enqueued; so does a `data` that sets
`jid`, `queue`, `retries`, `max_retries`, `expires`, `status`, `v` or `error` (use the request's own `retries` and `delay`).

**Response:**

```json
{
  "status": "Job enqueued",
  "queue": "example",
  "job_id": "a13324f4-bdd8-4cf5-b566-c0c9c312f68b"
}
```

## REST API

JoobQ has a REST management API under `/joobq/*` for job management, monitoring, and debugging. It is off by default: set `config.rest_api_enabled = true` and `JoobQ.forge` serves it on `127.0.0.1:8080`.

Every route except the `/healthz` and `/readyz` probes needs an `Authorization: Bearer <token>` header. The tokens are read from `JOOBQ_API_READER_TOKEN`, `JOOBQ_API_OPERATOR_TOKEN` and `JOOBQ_API_ADMIN_TOKEN` (at least 32 bytes each). `GET` and `HEAD` requests need a reader. Of the others, `DELETE` and any path containing `/reset` or `/config` need an admin, and the rest need an operator. A higher role may do what a lower one may.

This shard ships no OpenAPI document, and its server does not serve one. The [Core API reference](docs/reference/core-api.md#http-management-api) lists every route with the role it needs, and [Secure management access](docs/how-to/secure-management-access.md) shows how to turn the API on.

OpenAPI is a feature of [JoobQUI](https://www.joobq.io/console), the self-hosted console, not of this shard: the console describes its own `/api/v1` API in OpenAPI 3.1 at `/api/v1/openapi.json`. That document covers the console's `/api/v1` routes, not the `/joobq/*` routes of this shard.

### API Endpoints

- **Job Management**: Enqueue jobs, retrieve job registry
- **Queue Operations**: Reprocess busy jobs, monitor queue health
- **Error Monitoring**: Track errors, get statistics, filter by type/queue
- **Health Checks**: System status and monitoring

### Quick Start with the API

```bash
# Health check (reader token)
curl -H "Authorization: Bearer $JOOBQ_API_READER_TOKEN" http://localhost:8080/joobq/health/check

# Liveness and readiness probes (no token needed; /readyz is 503 when Redis does not answer or JoobQ shuts down)
curl http://localhost:8080/healthz
curl http://localhost:8080/readyz

# Enqueue a job (operator token; the route is deprecated: prefer JoobQ.enqueue in your own code)
curl -X POST http://localhost:8080/joobq/jobs \
  -H "Authorization: Bearer $JOOBQ_API_OPERATOR_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "queue": "email",
    "job_type": "EmailJob",
    "data": {
      "email": "user@example.com",
      "subject": "Welcome"
    }
  }'

# Get error statistics (reader token)
curl -H "Authorization: Bearer $JOOBQ_API_READER_TOKEN" http://localhost:8080/joobq/errors/stats

# Reprocess busy jobs (operator token)
curl -X POST -H "Authorization: Bearer $JOOBQ_API_OPERATOR_TOKEN" http://localhost:8080/joobq/queues/default/reprocess
```

## Performance

The historical 35,000 jobs/second claim is not a v1 acceptance result. This audit did not reproduce a durable, end-to-end benchmark or the earlier cross-language comparison. Measure successful completions, queue growth, p95/p99 latency and memory with your payloads, Redis persistence and telemetry enabled.

The opt-in leased runtime now supports bounded delivery batches. On the current
test host, three independent Redis primaries with verified TLS and AOF `always`
completed one million 1 KiB no-op jobs in 50.91 and 52.25 seconds, including
fixture startup/cleanup and per-job receipt verification. See the
[reproduction commands, raw evidence and limits](design/million-per-minute.md).
These finite no-op runs do not establish sustained application throughput.

Further [delivery allocation optimizations](design/delivery-allocation-optimization.md)
reduced measured GC allocations by 26.7% for single jobs and 32.4% for batches.
The optimized three-partition, 1 KiB run confirmed one million completions in
43.98 seconds on the same host, with TLS and AOF `always` retained.

The [Queue, Worker and Scheduler allocation pass](design/legacy-hotpath-optimization.md)
reduced managed allocations by 32.6%, 32.9% and 35.4%, respectively, in separate
1 KiB admission, execution/settlement and delayed-promotion benchmarks.
These optimize the existing list-based API; they do not enable Delivery leases.

The subsequent [core/Pro performance review](design/performance-review.md) adds
journal allocation improvements and fixes failed Redis transaction connection
reuse, with Pro reconciliation and metrics optimizations in the paired branch.

See the [production v1 audit and prioritized roadmap](design/production-v1-audit.md)
and [current implementation status](design/implementation-status.md). Safe receipt
retention, sustained soak and operational acceptance remain release gates.

### Runtime limits and structured logs

`worker_batch_size` caps claimed/executing jobs per worker. A queue's normal capacity is approximately `workers * worker_batch_size`; this is not yet a global cap across replacement workers or detached application fibers.

`REDIS_CONNECT_TIMEOUT` and `REDIS_COMMAND_TIMEOUT` configure DNS/connect and socket command limits in seconds (default `5.0`, positive). They are distinct from `REDIS_POOL_TIMEOUT`, and do not constitute an end-to-end request deadline. A command whose reply is lost raises `JoobQ::RedisOutcomeUnknown` instead of being replayed automatically. A later, explicit request reconnects. Resolve mutating requests by their application identity before retrying them.

```crystal
store = JoobQ::RedisStore.new(connect_timeout: 2.seconds, command_timeout: 3.seconds)
Log.setup(:info, Log::IOBackend.new(STDOUT, formatter: JoobQ::JSONLogFormatter))
```

The JSON formatter preserves structured identifiers in `data` and application correlation fields in `context`. Redact sensitive values before logging. Durability depends on Redis persistence, replication and recovery configuration; external side effects need idempotency keys.

## Contributing

1. Fork it (<https://github.com/azutoolkit/joobq/fork>)
2. Create your feature branch (git checkout -b my-new-feature)
3. Commit your changes (git commit -am 'Add some feature')
4. Push to the branch (git push origin my-new-feature)
5. Create a new Pull Request

## Versioning and support

JoobQ follows semantic versioning. The [public API](docs/reference/public-api.md) is frozen for 1.0, deprecations last at
least two minor releases, and only the latest release receives fixes: see the
[compatibility and support policy](docs/reference/compatibility.md).

## Security

Report vulnerabilities privately, not in a public issue: see [SECURITY.md](SECURITY.md) for the address, what to
include and what response to expect. Fixes ship in new releases and are announced with them
([policy](docs/reference/compatibility.md#security-fixes)).

## Testing

To run the tests, use the following command:

```bash
crystal spec
```

## Deployment

To deploy JoobQ, ensure that you have a running Redis instance. You can use the provided docker-compose.yml to set
up Redis.

```bash
docker-compose up -d
```

## License

The MIT License (MIT). Please see License File for more information.

## Acknowledgments

[Elias J. Perez](https://github.com/eliasjpr/) - creator and maintainer
[Crystal Language](https://crystal-lang.org/)
[Redis](https://redis.io/)

### Enterprise hardening

The delivery/storage migration is tracked in [the implementation status](design/implementation-status.md).
The Preview [delivery ledger](design/delivery-prototype.md) provides explicit admission outcomes,
claim tokens and index repair in a separate versioned namespace. Existing queues still use the legacy
protocol; this is not a production cutover or an enterprise-v1 release declaration.

Run integration specs with `python3 scripts/run_integration.py` (or add `--url`). It starts isolated
plain, second-store and verified TLS Redis fixtures and rejects skipped specs and runtime crashes.
`python3 scripts/redis_restart_smoke.py` exercises an owned Redis SIGKILL/AOF restart. Both require
Crystal, Redis with TLS support, OpenSSL and Python 3. They never use an inherited Redis endpoint.

`RedisPipeline#execute_batch` takes `Proc(Redis::PipelineApi, Nil)` operations and returns the actual
pipeline results. A batch uses one pooled connection; errors propagate and a failed pipeline's
connection is discarded so unread replies cannot reach another borrower. Pipelines are not atomic:
an error can follow partially applied commands. Resolve identities before retrying mutations.
Legacy zero-argument batch closures are deprecated and execute independently.

### Reviewed operator actions

For a UI or MCP client that separates review from execution, use the conditional APIs:

```crystal
require "digest/sha256"
dlq = JoobQ::DeadLetterQueue.new
entry = dlq.find(job_id) || raise "Job no longer in the DLQ"
reviewed_digest = Digest::SHA256.hexdigest(entry.member)
# Persist this digest with the operator's review, then execute later:
outcome = dlq.redrive_reviewed(job_id, reviewed_digest)

# Pause only if the queue is still unpaused at the Redis atomic update:
store = JoobQ.store.as(JoobQ::RedisStore)
changed = store.set_paused_reviewed("default", expected: false, paused: true)
```

A changed DLQ member returns `conflicted`; a removed member returns `missing`. Successful replay atomically
moves the exact reviewed member back to its queue. Replaying can repeat external effects, so handlers still need
idempotency. Queue pause/resume returns `false` when the current pause flag differs from the reviewed flag;
it does not stop jobs already running. These APIs enforce state preconditions, not operator authorization.

## Automatic releases

Prepare a new `shard.yml` version in a reviewed pull request. After merge and the
complete CI matrix, automation tags the exact tested commit and publishes a GitHub
release. Unchanged versions do not create releases; CI never pushes a version
commit to protected `master`. The tagged manifest and runtime `VERSION` stay in
sync. See [release automation](docs/releasing.md) for version policy, permissions,
retry recovery and validation.
