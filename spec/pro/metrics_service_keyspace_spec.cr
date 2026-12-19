require "./spec_helper"
require "./support/overtime_series_reset"

# Issue #54: JoobQ 0.8 keeps every key under `joobq:v1:` (`JoobQ::Keys`). The metrics read what JoobQ writes there and
# write their own per-process hashes in the same family; a Redis that still has only the 0.7 keys reads as empty.
private QUEUE_NAME = "keys-spec-q"

private def redis : Redis::PooledClient
  JoobQ::RedisStore.instance.redis
end

private def seed_counters(prefix : String) : Nil
  redis.hset("#{prefix}stats:completed", QUEUE_NAME, "7")
  redis.hset("#{prefix}stats:processed", QUEUE_NAME, "9")
  redis.hset("#{prefix}stats:retries", QUEUE_NAME, "3")
  redis.hset("#{prefix}stats:dead_letter", QUEUE_NAME, "2")
  redis.hset("#{prefix}error_counts", QUEUE_NAME, "4")
  redis.hset("#{prefix}stats:total_completed", "global", "70")
  redis.hset("#{prefix}stats:total_processed", "global", "90")
  redis.hset("#{prefix}stats:total_retries", "global", "30")
  redis.hset("#{prefix}stats:total_dead_letter", "global", "20")
end

private def clean : Nil
  keys = redis.keys("joobq:*stats:*").map(&.to_s) + redis.keys("joobq:*error_counts").map(&.to_s)
  keys += redis.keys("joobq:v1:queue:#{QUEUE_NAME}").map(&.to_s) + [QUEUE_NAME]
  keys.each { |key| redis.del(key) }
end

describe "metrics and the joobq:v1 keyspace" do
  before_each { clean }
  after_each do
    clean
    JoobQPro::OvertimeSeries.reset_instance_for_spec
  end

  it "reads a queue's counters and error count from the keys JoobQ 0.8 writes" do
    seed_counters("joobq:v1:")
    metrics = JoobQPro::MetricsService.new.get_metrics_for(QUEUE_NAME)
    {metrics["completed"], metrics["current_size"], metrics["retried"], metrics["dead"], metrics["errors_per_second"]}
      .should eq({7_i64, 9_i64, 3_i64, 2_i64, 4.0})
  end

  it "does not read the 0.7 keys" do
    seed_counters("joobq:")
    metrics = JoobQPro::MetricsService.new.get_metrics_for(QUEUE_NAME)
    {metrics["completed"], metrics["current_size"], metrics["retried"], metrics["dead"], metrics["errors_per_second"]}
      .should eq({0_i64, 0_i64, 0_i64, 0_i64, 0.0})
  end

  it "reads the global totals, the per-queue sums and the error total from the v1 keys" do
    seed_counters("joobq:v1:")
    stats = JoobQPro::MetricsService.new.global_metrics["stats"].as(JoobQPro::MetricsService::QueueMetricsData)
    {stats["completed"], stats["current_size"], stats["retried"], stats["dead"], stats["errors_per_second"]}
      .should eq({70_i64, 90_i64, 30_i64, 20_i64, 4.0})
  end

  it "ignores the 0.7 global totals" do
    seed_counters("joobq:")
    stats = JoobQPro::MetricsService.new.global_metrics["stats"].as(JoobQPro::MetricsService::QueueMetricsData)
    {stats["completed"], stats["current_size"], stats["retried"], stats["dead"]}.should eq({0_i64, 0_i64, 0_i64, 0_i64})
  end

  it "averages the per-process hashes the collector writes under the v1 stats family" do
    redis.hset(JoobQ::Keys.stat("host-a:11:#{QUEUE_NAME}"), "total_workers", "2")
    redis.hset(JoobQ::Keys.stat("host-b:12:#{QUEUE_NAME}"), "total_workers", "3")
    redis.hset("joobq:stats:host-c:13:#{QUEUE_NAME}", "total_workers", "100") # a 0.7 leftover
    queue = JoobQ::Queue(JoobQPro::Workflows::ActivityJob).new(QUEUE_NAME, 1)
    JoobQ.queues[QUEUE_NAME] = queue
    begin
      JoobQPro::MetricsService.new.all_queue_metrics[QUEUE_NAME]["total_workers"].should eq(5_i64)
    ensure
      JoobQ.queues.delete(QUEUE_NAME)
    end
  end

  it "stores a process's hash under the v1 stats family, where the service looks for it" do
    metrics = {QUEUE_NAME => JoobQPro::Metrics.new(QUEUE_NAME, "Job", 1, 1, "running")} of String => JoobQPro::Metrics
    JoobQPro::MetricsCollector.new(metrics, "host-z", redis).collect_and_store_metrics
    key = JoobQ::Keys.stat("host-z:#{Process.pid}:#{QUEUE_NAME}")
    redis.exists(key).should eq(1)
    redis.exists("joobq:stats:host-z:#{Process.pid}:#{QUEUE_NAME}").should eq(0)
  end

  it "syncs a queue's retry and dead counts from the v1 hashes" do
    seed_counters("joobq:v1:")
    metrics = JoobQPro::Metrics.new(QUEUE_NAME, "Job", 1, 1, "running")
    JoobQPro::MetricsCollector.new({QUEUE_NAME => metrics} of String => JoobQPro::Metrics, "host-z", redis).collect_and_store_metrics
    {metrics.retried.get, metrics.dead.get}.should eq({3_i64, 2_i64})
  end

  it "counts a queue's backlog from JoobQ's waiting list, not from a list named like the queue" do
    queue = JoobQ::Queue(JoobQPro::Workflows::ActivityJob).new(QUEUE_NAME, 1)
    JoobQ.queues[QUEUE_NAME] = queue
    begin
      redis.rpush(JoobQ::Keys.queue(QUEUE_NAME), "a")
      redis.rpush(JoobQ::Keys.queue(QUEUE_NAME), "b")
      redis.rpush(QUEUE_NAME, "stale-0.7")
      series = JoobQPro::OvertimeSeries.new(redis)
      series.update
      series.overtime_series.first[:data].last[:y].should eq(2)
    ensure
      JoobQ.queues.delete(QUEUE_NAME)
    end
  end
end
