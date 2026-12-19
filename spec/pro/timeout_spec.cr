require "./spec_helper"

describe JoobQ::Timeout do
  it "returns true when the block finishes in time" do
    JoobQ::Timeout.run(1.second) { }.should be_true
  end

  it "raises TimeoutError when the block is too slow" do
    expect_raises(JoobQ::Timeout::TimeoutError, /expired/) do
      JoobQ::Timeout.run(50.milliseconds) { sleep 1.second }
    end
  end

  it "re-raises an exception from the block" do
    expect_raises(ArgumentError, "boom") do
      JoobQ::Timeout.run(1.second) { raise ArgumentError.new("boom") }
    end
  end

  it "survives an exception raised after the timeout" do
    expect_raises(JoobQ::Timeout::TimeoutError) do
      JoobQ::Timeout.run(20.milliseconds) do
        sleep 100.milliseconds
        raise "too late"
      end
    end
    sleep 200.milliseconds
  end
end
