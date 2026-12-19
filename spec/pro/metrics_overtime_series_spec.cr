require "./spec_helper"

# Issue #34: `OvertimeSeries#update` appends to and trims the shared series arrays while `MetricsService#global_metrics`,
# the alert evaluator and the JSON readers call it from several threads. The race needs real threads: this spec spawns
# its callers in an explicit `Fiber::ExecutionContext::Parallel`, so no flag is needed:
#
#   JOOBQ_ENV=test crystal spec spec/metrics_overtime_series_spec.cr --no-debug
#
# The snapshot example is the deterministic proof (it fails on the live array at once); the two race examples can only fail
# by chance on unlocked code, and pin that no point is lost and none crosses the cap.
#
# With `-Dpreview_mt` (without `-Dexecution_context`) it falls back to `spawn`, as spec/metrics_service_instance_spec.cr does.

OVERTIME_WRITERS = 8

{% unless flag?(:preview_mt) && !flag?(:execution_context) %}
  OVERTIME_CONTEXT = Fiber::ExecutionContext::Parallel.new("overtime-series-update", OVERTIME_WRITERS + 1)
{% end %}

private def overtime_spawn(work : Proc(Nil)) : Nil
  {% if flag?(:preview_mt) && !flag?(:execution_context) %}
    spawn { work.call }
  {% else %}
    OVERTIME_CONTEXT.spawn { work.call }
  {% end %}
end

private def point_counts(series : Array(JoobQPro::OvertimeSeries::Series)) : Array(Int32)
  series.map(&.[:data].size)
end

private record OvertimeRun, errors : Array(Exception), max_counts : Array(Int32)

# `OVERTIME_WRITERS` threads call `update(enqueued, rate)` `per_writer` times, released by a common barrier, while one
# reader keeps reading `overtime_series` and `current_state` and serialising the series, until every writer is done.
private def concurrent_updates(series : JoobQPro::OvertimeSeries, per_writer : Int32) : OvertimeRun
  ready = Atomic(Int32).new(0)
  go = Atomic(Int32).new(0)
  writers_left = Atomic(Int32).new(OVERTIME_WRITERS)
  writer_results = Channel(Exception?).new(OVERTIME_WRITERS)
  reader_result = Channel({Exception?, Array(Int32)}).new(1)

  overtime_spawn(-> do
    max_counts = [0, 0]
    error = nil.as(Exception?)
    begin
      ready.add(1)
      until go.get != 0
        Fiber.yield
      end
      loop do
        done = writers_left.get == 0
        snapshot = series.overtime_series
        counts = point_counts(snapshot)
        max_counts[0] = counts[0] if counts[0] > max_counts[0]
        max_counts[1] = counts[1] if counts[1] > max_counts[1]
        snapshot.to_json
        series.overtime_series.to_json
        series.current_state
        break if done
        Fiber.yield
      end
    rescue ex
      error = ex
    end
    reader_result.send({error, max_counts})
  end)

  OVERTIME_WRITERS.times do |writer|
    overtime_spawn(-> do
      error = nil.as(Exception?)
      begin
        ready.add(1)
        until go.get != 0
          Fiber.yield
        end
        per_writer.times do |round|
          series.update((writer * 1000 + round).to_i64, (round + 1).to_i64)
          Fiber.yield if round.odd?
        end
      rescue ex
        error = ex
      end
      writers_left.sub(1)
      writer_results.send(error)
    end)
  end

  while ready.get < OVERTIME_WRITERS + 1
    Fiber.yield
  end
  go.set(1)

  errors = [] of Exception
  OVERTIME_WRITERS.times do
    select
    when result = writer_results.receive
      errors << result if result
    when timeout(30.seconds)
      fail "OvertimeSeries#update callers stalled"
    end
  end
  select
  when result = reader_result.receive
    error, max_counts = result
    errors << error if error
    OvertimeRun.new(errors, max_counts)
  when timeout(30.seconds)
    fail "OvertimeSeries reader stalled"
  end
end

describe "JoobQPro::OvertimeSeries#update" do
  it "loses no update below MAX_DATA_POINTS when 8 threads write while another reads and serialises" do
    series = JoobQPro::OvertimeSeries.new
    updates = OVERTIME_WRITERS * 7
    updates.should be < JoobQPro::OvertimeSeries::MAX_DATA_POINTS

    run = concurrent_updates(series, 7)

    run.errors.map(&.inspect).should be_empty
    point_counts(series.overtime_series).should eq([updates, updates])
    series.current_state["queue_size_points"].should eq(updates)
    series.current_state["completed_points"].should eq(updates)
  end

  it "never exceeds MAX_DATA_POINTS and ends at exactly MAX_DATA_POINTS after 8 x 100 updates" do
    series = JoobQPro::OvertimeSeries.new
    max = JoobQPro::OvertimeSeries::MAX_DATA_POINTS

    run = concurrent_updates(series, 100)

    run.errors.map(&.inspect).should be_empty
    run.max_counts.each { |count| count.should be <= max }
    point_counts(series.overtime_series).should eq([max, max])
    series.current_state["queue_size_points"].should eq(max)
    series.current_state["completed_points"].should eq(max)
  end

  it "hands the reader a snapshot that later updates do not change" do
    series = JoobQPro::OvertimeSeries.new
    3.times { |i| series.update(i.to_i64, i.to_i64) }

    snapshot = series.overtime_series
    before = point_counts(snapshot)
    json_before = snapshot.to_json
    before.should eq([3, 3])

    5.times { |i| series.update(i.to_i64, i.to_i64) }

    point_counts(snapshot).should eq(before)
    snapshot.to_json.should eq(json_before)
    point_counts(series.overtime_series).should eq([8, 8])
  end
end
