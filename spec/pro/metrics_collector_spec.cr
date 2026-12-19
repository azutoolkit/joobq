require "./spec_helper"

# Fails its first `failures` collections, then counts successful ones.
class FlakyMetricsCollector < JoobQPro::MetricsCollector
  getter attempts = Atomic(Int32).new(0)
  getter successes = Atomic(Int32).new(0)
  property failures = 0

  def collect_and_store_metrics
    if attempts.add(1) < @failures
      raise IO::Error.new("redis went away")
    end
    successes.add(1)
  end
end

def build(redis, failures : Int32)
  collector = FlakyMetricsCollector.new(
    {} of String => JoobQPro::Metrics, "spec", redis,
    interval: 10.milliseconds, error_backoff: 10.milliseconds)
  collector.failures = failures
  collector
end

describe JoobQPro::MetricsCollector do
  redis = Redis::PooledClient.new(host: "localhost", port: ENV.fetch("REDIS_PORT", "6379").to_i)

  it "keeps collecting after a collection raises" do
    collector = build(redis, failures: 3)
    collector.start_metrics_collection.should be_true

    eventually { collector.successes.get >= 2 }.should be_true
    collector.stop_metrics_collection

    # three failures happened first, so later iterations ran past them
    collector.attempts.get.should be >= 5
  end

  it "backs off after a failure instead of retrying immediately" do
    collector = FlakyMetricsCollector.new(
      {} of String => JoobQPro::Metrics, "spec", redis,
      interval: 10.milliseconds, error_backoff: 300.milliseconds)
    collector.failures = 1_000
    collector.start_metrics_collection
    sleep 500.milliseconds
    collector.stop_metrics_collection

    # a spinning loop would have made hundreds of attempts
    collector.attempts.get.should be <= 4
  end

  it "stops: no collection runs after stop returns" do
    collector = build(redis, failures: 0)
    collector.start_metrics_collection
    eventually { collector.successes.get >= 1 }.should be_true
    collector.stop_metrics_collection.should be_true

    after_stop = collector.attempts.get
    sleep 100.milliseconds
    collector.attempts.get.should eq(after_stop)
    collector.stop_metrics_collection.should be_false
  end

  it "does not start a second loop when started twice" do
    collector = build(redis, failures: 0)
    collector.start_metrics_collection.should be_true
    collector.start_metrics_collection.should be_false
    collector.stop_metrics_collection
  end
end
