require "./license/license_support"

private SRC = File.expand_path("../src", __DIR__)

private alias W = JoobQPro::Workflows

# One coded exception: how to build it from a text, the message it then has before the suffix, its code and area.
private record Case, name : String, code : String, area : Int32, build : Proc(String, Exception), plain : Proc(String, String)

private def same(text : String) : String
  text
end

private macro coded(code, area, klass)
  Case.new({{ klass.stringify }}, {{ code }}, {{ area }}, ->(m : String) { {{ klass }}.new(m).as(Exception) }, ->same(String))
end

private CODED = [
  coded("JQ-601", 6, JoobQPro::MissingLicenseError),
  coded("JQ-602", 6, JoobQPro::InvalidLicenseError),
  coded("JQ-603", 6, JoobQPro::ExpiredLicenseError),
  coded("JQ-604", 6, JoobQPro::LicenseSignatureError),
  coded("JQ-605", 6, JoobQPro::FeatureNotLicensedError),
  coded("JQ-712", 7, W::ConflictError),
  coded("JQ-713", 7, W::MigrationConflict),
  coded("JQ-714", 7, W::UpdateTimeout),
  coded("JQ-720", 7, W::ScheduleError),
  coded("JQ-722", 7, W::AttributeError),
  coded("JQ-730", 7, W::BuildError),
  coded("JQ-731", 7, W::UnknownBuild),
  coded("JQ-732", 7, W::BuildRetired),
  coded("JQ-733", 7, W::BuildInUse),
  coded("JQ-740", 7, W::ScopeError),
  coded("JQ-750", 7, W::ArchiveError),
  coded("JQ-751", 7, W::ArchiveTooLarge),
  coded("JQ-752", 7, W::ArchiveRedacted),
  coded("JQ-760", 7, W::DefinitionError),
  # Their constructors are their own: the message they build is not the text given.
  Case.new("WorkflowNotFound", "JQ-701", 7, ->(m : String) { W::WorkflowNotFound.new(m).as(Exception) },
    ->(m : String) { "workflow #{m} not found" }),
  Case.new("ScheduleNotFound", "JQ-721", 7, ->(m : String) { W::ScheduleNotFound.new(m).as(Exception) },
    ->(m : String) { "schedule #{m} not found" }),
  Case.new("WorkflowFailed", "JQ-702", 7, ->(m : String) { W::WorkflowFailed.new(W::WorkflowStatus::Failed, nil).as(Exception) },
    ->(m : String) { "workflow failed" }),
  Case.new("EventTooLarge", "JQ-710", 7, ->(m : String) { W::EventTooLarge.new(5, 3).as(Exception) },
    ->(m : String) { "event of 5 bytes is over the limit of 3 bytes" }),
  Case.new("HistoryTooLarge", "JQ-711", 7, ->(m : String) { W::HistoryTooLarge.new(9_i64, 99_i64, m).as(Exception) },
    ->same(String)),
]

private def suffix(code : String) : String
  " [#{code}] https://joobq.io/errors/#{code}"
end

private def ends_once(message : String?, code : String) : Nil
  message = message.to_s
  message.should end_with(suffix(code))
  message.scan("[#{code}]").size.should eq(1)
  message.scan("https://joobq.io/errors/#{code}").size.should eq(1)
end

# `joobq_pro_error_code "JQ-n"` declarations in src, outside the catalog itself.
private def codes_used_in_src : Set(String)
  used = Set(String).new
  Dir.glob("#{SRC}/**/*.cr").each do |path|
    next if path.ends_with?("/error_codes.cr")
    File.read(path).scan(/joobq_pro_error_code "(JQ-\d+)"/) { |m| used << m[1] }
  end
  used
end

describe JoobQPro::ErrorCodes do
  it "has well-formed, unique codes with a resolution URL" do
    codes = JoobQPro::ErrorCodes.all.map(&.code)
    codes.should_not be_empty
    codes.uniq.size.should eq(codes.size)
    JoobQPro::ErrorCodes.all.each do |entry|
      entry.code.should match(/\AJQ-[67]\d\d\z/)
      entry.url.should eq("https://joobq.io/errors/#{entry.code}")
      entry.title.should_not be_empty
      entry.summary.should_not be_empty
      entry.fix.should_not be_empty
      JoobQPro::ErrorCodes[entry.code].should eq(entry)
    end
  end

  it "raises KeyError for an unknown code" do
    expect_raises(KeyError) { JoobQPro::ErrorCodes["JQ-999"] }
    JoobQPro::ErrorCodes["JQ-999"]?.should be_nil
  end

  it "serializes the catalog ordered by code, and the JSON round-trips" do
    json = JoobQPro::ErrorCodes.to_json
    parsed = Array(JoobQ::ErrorCode).from_json(json)
    parsed.should eq(JoobQPro::ErrorCodes.all)
    parsed.map(&.code).should eq(parsed.map(&.code).sort)
    JSON.parse(json).as_a.first.as_h.keys.should eq(%w[code title summary fix url])
    io = IO::Memory.new
    JoobQPro::ErrorCodes.to_json(io)
    io.to_s.should eq(json)
  end

  it "keeps clear of JoobQ's own codes" do
    JoobQPro::ErrorCodes.all.each { |entry| JoobQ::ErrorCodes[entry.code]?.should be_nil }
  end

  it "cannot drift from src: every code used exists, every code is used" do
    used = codes_used_in_src
    catalog = JoobQPro::ErrorCodes.all.map(&.code).to_set
    (used - catalog).should be_empty
    (catalog - used).should be_empty
  end

  it "has a class per coded exception, in the code's own area" do
    CODED.each do |kase|
      error = kase.build.call("boom")
      error.should be_a(JoobQPro::Coded)
      error.as(JoobQPro::Coded).joobq_pro_error_code.should eq(JoobQPro::ErrorCodes[kase.code])
      kase.code[3].to_i.should eq(kase.area)
    end
    CODED.map(&.code).uniq.size.should eq(CODED.size)
    CODED.map(&.code).to_set.should eq(JoobQPro::ErrorCodes.all.map(&.code).to_set)
  end
end

describe JoobQPro::Coded do
  it "ends every coded message with its code and URL exactly once" do
    CODED.each do |kase|
      error = kase.build.call("boom")
      ends_once(error.message, kase.code)
      error.message.should eq("#{kase.plain.call("boom")}#{suffix(kase.code)}")
    end
  end

  it "puts the title before the suffix when the message is nil" do
    [JoobQPro::MissingLicenseError.new, W::UpdateTimeout.new, W::ConflictError.new, W::ArchiveError.new].each do |error|
      entry = error.as(JoobQPro::Coded).joobq_pro_error_code
      error.message.should eq("#{entry.title}#{suffix(entry.code)}")
    end
    # ScheduleError and AttributeError inherit ArgumentError's stdlib default message.
    [W::ScheduleError.new, W::AttributeError.new].each do |error|
      error.message.should eq("Argument error#{suffix(error.as(JoobQPro::Coded).joobq_pro_error_code.code)}")
    end
  end

  it "does not repeat the suffix when a coded message is rebuilt or re-raised" do
    CODED.reject { |kase| kase.plain.call("boom") != "boom" }.each do |kase|
      first = kase.build.call("boom")
      rebuilt = kase.build.call("#{first.message} while checking")
      rebuilt.message.should eq("boom while checking#{suffix(kase.code)}")

      caught = begin
        begin
          raise first
        rescue ex
          raise ex
        end
      rescue ex
        ex
      end
      ends_once(caught.message, kase.code)
      caught.to_s.should eq(caught.message)
    end
  end

  it "is inherited by a subclass that declares no code, and overridden by one that does" do
    error = W::ArchiveRefused.new("refused")
    error.joobq_pro_error_code.code.should eq("JQ-750")
    ends_once(error.message, "JQ-750")
    W::UnknownBuild.new("x").joobq_pro_error_code.code.should eq("JQ-731")
    W::BuildError.new("x").joobq_pro_error_code.code.should eq("JQ-730")
  end

  it "leaves the uncoded errors as they were" do
    JoobQPro::LicenseError.new("plain").should_not be_a(JoobQPro::Coded)
    JoobQPro::LicenseError.new("plain").message.should eq("plain")
    JoobQPro::RateLimitExceeded.new("slow").message.should eq("slow")
    W::NonRetryableError.new("declined").message.should eq("declined")
    W::NonRetryableError.new("declined").joobq_error_code.code.should eq("JQ-302")
  end
end

describe "error codes on real errors" do
  it "WorkflowNotFound and ScheduleNotFound carry their id" do
    missing = W::WorkflowNotFound.new("wf-1")
    missing.id.should eq("wf-1")
    missing.message.should eq("workflow wf-1 not found#{suffix("JQ-701")}")
    absent = W::ScheduleNotFound.new("nightly")
    absent.id.should eq("nightly")
    absent.message.should eq("schedule nightly not found#{suffix("JQ-721")}")
  end

  it "JQ-6xx: a missing, malformed, forged, expired key, and a feature outside the license" do
    with_license(nil) do
      error = expect_raises(JoobQPro::MissingLicenseError, GET_A_KEY) { JoobQPro::Licensing.require!("workflows") }
      ends_once(error.message, "JQ-601")
      warning = JoobQPro::Licensing.validation_warnings.first
      # The code and its URL come last, once each, with no period glued to the URL.
      warning.should end_with("Get a key at https://app.joobq.io#{suffix("JQ-601")}")
      warning.scan("JQ-601").size.should eq(2)
    end
    with_license("not-a-jwt") do
      error = expect_raises(JoobQPro::InvalidLicenseError, /needs a valid license: the key is not a JWT/) do
        JoobQPro::Licensing.require!("workflows")
      end
      ends_once(error.message, "JQ-602")
    end
    with_license(TestLicense.sign(pair: TestLicense::KeyPair.new)) do
      error = expect_raises(JoobQPro::LicenseSignatureError, GET_A_KEY) { JoobQPro::Licensing.require!("workflows") }
      ends_once(error.message, "JQ-604")
    end
    with_license(TestLicense.sign(TestLicense.claims("paid", 30.days, Time.utc - 60.days))) do
      error = expect_raises(JoobQPro::ExpiredLicenseError, GET_A_KEY) { JoobQPro::Licensing.require!("workflows") }
      ends_once(error.message, "JQ-603")
    end
    only_batches = TestLicense.claims.merge({"features" => JSON::Any.new([JSON::Any.new("batches")])})
    with_license(TestLicense.sign(only_batches)) do
      [-> { JoobQPro::Licensing.require!("workflows") }, -> { JoobQPro::Licensing.permit!("workflows") }].each do |call|
        error = expect_raises(JoobQPro::FeatureNotLicensedError, /feature workflows is not in this license/) { call.call }
        ends_once(error.message, "JQ-605")
      end
    end
  end

  it "keeps the base LicenseError uncoded" do
    with_license(TestLicense.paid, {"CRYSTAL_ENV" => "production"}) do
      error = expect_raises(JoobQPro::LicenseError, /cannot be replaced in production/) do
        JoobQPro::Licensing.trusted_keys = TestLicense.keys
      end
      error.should_not be_a(JoobQPro::Coded)
      error.message.to_s.should_not contain("[JQ-")
    end
  end

  it "JQ-720: a bad cron expression is a ScheduleError" do
    error = expect_raises(W::ScheduleError, /5 fields/) { W::Schedule.new("s", "hold", cron: "* * *").validate! }
    ends_once(error.message, "JQ-720")
  end

  it "JQ-710: the stand-in written for an oversized event keeps one suffix, whole, and is still recognised" do
    big = W::EventTooLarge.new(5_000, 2_000)
    event = W::HistoryEvent.build(W::EventType::StepScheduled, step_id: "a", attempt: 1, input: {"x" => "y" * 5_000})
    stand = W::EventTooLarge.stand_in(event, big)
    message = stand.data["message"].as_s
    ends_once(message, "JQ-710")
    message.bytesize.should be < W::ActivityRunner::FAILURE_MESSAGE_BYTES
    W::EventTooLarge.stand_in?(stand).should be_true
    W::EventTooLarge.stand_in?(stand, event).should be_true
    # A writer's name goes in front; the suffix stays once at the end.
    ends_once(big.naming("search attributes upsert").message, "JQ-710")
    big.naming("x").naming("y").message.to_s.scan("[JQ-710]").size.should eq(1)
  end
end
