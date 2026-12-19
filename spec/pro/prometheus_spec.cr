require "./spec_helper"
require "./license/license_support"

private alias Prom = JoobQPro::Prometheus

private def sample(text : String, name : String) : Float64
  line = text.lines.find { |l| l.starts_with?(name + " ") } || raise "missing sample #{name}"
  line.split(' ').last.to_f
end

private def buckets(text : String) : Array({String, Float64})
  text.lines.select(&.starts_with?("joobq_pro_workflow_decision_seconds_bucket{")).map do |l|
    {l[/le="([^"]+)"/, 1], l.split(' ').last.to_f}
  end
end

describe JoobQPro::Prometheus do
  it "renders each family once with HELP and TYPE, ending in a newline" do
    text = Prom.render
    {"joobq_pro_workflow_decision_seconds histogram", "joobq_pro_schedule_to_start_seconds histogram",
     "joobq_pro_workflow_conflicts_total counter", "joobq_pro_activity_retries_total counter"}.each do |family|
      name = family.split(' ').first
      text.scan("# TYPE #{family}\n").size.should eq 1
      text.scan("# HELP #{name} ").size.should eq 1
    end
    text.ends_with?("\n").should be_true
  end

  it "buckets, counts and sums observations as cumulative, ascending buckets" do
    before = Prom.render
    Prom::DECISION_SECONDS.observe(3.milliseconds)
    Prom::DECISION_SECONDS.observe(2.seconds)
    after = Prom.render
    delta = ->(le : String) { buckets(after).to_h[le] - (buckets(before).to_h[le]? || 0.0) }
    delta.call("0.0025").should eq 0
    delta.call("0.005").should eq 1
    delta.call("2.5").should eq 2
    delta.call("+Inf").should eq 2
    (sample(after, "joobq_pro_workflow_decision_seconds_count") - sample(before, "joobq_pro_workflow_decision_seconds_count")).should eq 2
    (sample(after, "joobq_pro_workflow_decision_seconds_sum") - sample(before, "joobq_pro_workflow_decision_seconds_sum")).should be_close(2.003, 0.0005)
    counts = buckets(after).map(&.[1])
    counts.each_cons(2) { |pair| pair[0].should be <= pair[1] }
    bounds = buckets(after).map(&.[0]).reject("+Inf").map(&.to_f)
    bounds.should eq bounds.sort
    buckets(after).last[0].should eq "+Inf"
  end

  it "counts conflicts" do
    before = sample(Prom.render, "joobq_pro_workflow_conflicts_total")
    2.times { Prom::WORKFLOW_CONFLICTS.inc }
    (sample(Prom.render, "joobq_pro_workflow_conflicts_total") - before).should eq 2
  end

  it "records without allocating" do
    2_000.times { Prom::DECISION_SECONDS.observe(1.millisecond); Prom::WORKFLOW_CONFLICTS.inc }
    GC.collect
    # GC.stats counts the whole process, and fibers left by other examples (heartbeats, queue loops) allocate
    # now and then: an allocating record path would show in every round, so the quietest round decides.
    allocated = (1..5).min_of do
      start = GC.stats.total_bytes
      100_000.times { Prom::DECISION_SECONDS.observe(1.millisecond); Prom::WORKFLOW_CONFLICTS.inc }
      GC.stats.total_bytes - start
    end
    allocated.should be < 1024
  end

  it "needs a license granting metrics" do
    claims = TestLicense.claims
    claims["features"] = JSON::Any.new([JSON::Any.new("workflows")])
    with_license(TestLicense.sign(claims)) { expect_raises(JoobQPro::LicenseError, /metrics/) { Prom.render } }
    with_license(nil) { expect_raises(JoobQPro::LicenseError) { Prom.render } }
  end
end
