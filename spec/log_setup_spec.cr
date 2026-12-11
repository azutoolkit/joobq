require "./spec_helper"

LOG_PROBE_SOURCE = File.expand_path("fixtures/log_setup_probe.cr", __DIR__)
LOG_PROBE_BINARY = File.join(Dir.tempdir, "joobq-log-setup-probe-#{Random::Secure.hex(4)}")
Spec.after_suite { File.delete?(LOG_PROBE_BINARY) }

# Runs the probe with `LOG_LEVEL` set to *level* (nil: not set) and returns what it printed.
def run_log_probe(level : String?) : String
  unless File.exists?(LOG_PROBE_BINARY)
    output = IO::Memory.new
    status = Process.run("crystal", ["build", "--no-debug", LOG_PROBE_SOURCE, "-o", LOG_PROBE_BINARY], output: output, error: output)
    raise "probe did not build:\n#{output}" unless status.success?
  end
  output = IO::Memory.new
  Process.run(LOG_PROBE_BINARY, env: {"LOG_LEVEL" => level, "JOOBQ_ENV" => "test"}, output: output, error: Process::Redirect::Close)
  output.to_s
end

describe "Log setup when JoobQ is loaded" do
  it "leaves the application's Log setup alone when LOG_LEVEL is not set" do
    run_log_probe(nil).should contain "KEPT=true"
    run_log_probe("").should contain "KEPT=true"
  end

  it "sets Log up from LOG_LEVEL when it is set" do
    run_log_probe("error").should contain "KEPT=false"
  end
end
