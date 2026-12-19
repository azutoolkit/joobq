require "./spec_helper"
require "./support/overtime_series_reset"

# Issue #28: like AlertManager, PercentileTracker and Metrics, the singleton has a non-creating `instance?`.
describe "JoobQPro::OvertimeSeries.instance?" do
  after_each { JoobQPro::OvertimeSeries.reset_instance_for_spec }

  it "is nil until the singleton exists and never creates it" do
    JoobQPro::OvertimeSeries.reset_instance_for_spec
    JoobQPro::OvertimeSeries.instance?.should be_nil
    JoobQPro::OvertimeSeries.instance?.should be_nil
    created = JoobQPro::OvertimeSeries.instance
    JoobQPro::OvertimeSeries.instance?.should be(created)
  end
end
