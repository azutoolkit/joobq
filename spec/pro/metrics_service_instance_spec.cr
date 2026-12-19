require "./spec_helper"
require "./support/overtime_series_reset"

# Issue #28: `OvertimeSeries.instance` (the singleton behind `MetricsService`) must be created once, even when many
# threads ask for it at the same moment. The race needs real threads. Crystal 1.22's default execution context is
# parallel, and this spec spawns its callers in an explicit `Fiber::ExecutionContext::Parallel`, so no flag is needed:
#
#   JOOBQ_ENV=test REDIS_PORT=6380 crystal spec spec/metrics_service_instance_spec.cr --no-debug
#
# With `-Dpreview_mt` (without `-Dexecution_context`) it falls back to `spawn`, as spec/performance_review_spec.cr does.

THREADS =  32
ROUNDS  = 200

{% unless flag?(:preview_mt) && !flag?(:execution_context) %}
  # Created once (constants initialise lazily), so 200 rounds reuse THREADS threads instead of leaking a pool per round.
  CONTEXT = Fiber::ExecutionContext::Parallel.new("overtime-series-instance", THREADS)
{% end %}

# Runs `THREADS` callers of `OvertimeSeries.instance` released by a common barrier and returns what each got.
private def concurrent_instances : Array(JoobQPro::OvertimeSeries)
  ready = Atomic(Int32).new(0)
  go = Atomic(Int32).new(0)
  results = Channel(JoobQPro::OvertimeSeries | Exception).new(THREADS)
  THREADS.times do
    work = -> do
      ready.add(1)
      until go.get != 0
        Fiber.yield
      end
      results.send(JoobQPro::OvertimeSeries.instance)
  rescue ex
    results.send(ex)
    end
    {% if flag?(:preview_mt) && !flag?(:execution_context) %}
      spawn &work
    {% else %}
      CONTEXT.spawn &work
    {% end %}
  end
  while ready.get < THREADS
    Fiber.yield
  end
  go.set(1)
  Array(JoobQPro::OvertimeSeries).new(THREADS) do
    select
    when result = results.receive
      raise result if result.is_a?(Exception)
      result
    when timeout(10.seconds)
      fail "OvertimeSeries.instance callers stalled"
    end
  end
end

describe "JoobQPro::OvertimeSeries.instance" do
  after_each { JoobQPro::OvertimeSeries.reset_instance_for_spec }

  it "returns one object to 32 threads asking at the same time" do
    ROUNDS.times do |round|
      JoobQPro::OvertimeSeries.reset_instance_for_spec
      instances = concurrent_instances
      distinct = instances.map(&.object_id).uniq!.size
      distinct.should eq(1), "round #{round}: #{distinct} distinct OvertimeSeries instances for #{THREADS} callers"
    end
  end

  it "keeps returning the same object after it was created" do
    first = JoobQPro::OvertimeSeries.instance
    JoobQPro::OvertimeSeries.instance.should be(first)
  end

  it "guards its creation with a lock, like the other singletons" do
    source = File.read(File.join(__DIR__, "../../src/pro/metrics/metrics_service.cr"))
    source.matches?(/@@instance_lock\s*=\s*Sync::Mutex\.new/).should be_true
    source.matches?(/@@instance_lock\.synchronize\s*\{\s*@@instance \|\|= new\s*\}/).should be_true
  end

  it "leaves no unguarded `@@instance ||=` in src/" do
    unguarded = Dir.glob(File.join(__DIR__, "../../src/pro/**/*.cr")).flat_map do |path|
      File.read_lines(path).each_with_index.compact_map do |line, index|
        "#{path}:#{index + 1}: #{line.strip}" if line.matches?(/@@\w+\s*\|\|=/) && !line.includes?("synchronize")
      end.to_a
    end
    unguarded.should be_empty
  end
end
