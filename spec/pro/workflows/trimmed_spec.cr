require "../spec_helper"

include JoobQPro::Workflows

# The size past which these specs announce an event whole.
LIMIT = 2000

private def big(bytes : Int32) : String
  "x" * bytes
end

describe HistoryEvent do
  describe "#trimmed" do
    it "returns the event as it is when there is nothing big in it" do
      event = HistoryEvent.build(EventType::StepCompleted, step_id: "a", attempt: 1, output: {ok: true})

      event.trimmed(LIMIT).to_json.should eq(event.to_json)
    end

    it "replaces a big output by a marker that records its size, and says what it touched" do
      event = HistoryEvent.build(EventType::StepCompleted, step_id: "a", attempt: 2, output: {blob: big(5000)})

      slim = event.trimmed(LIMIT).data.as_h

      slim["output"]["$truncated"].as_i.should be > 5000
      slim["truncated"].as_a.map(&.as_s).should eq(["output"])
      event.trimmed(LIMIT).step_id.should eq("a")
      event.trimmed(LIMIT).attempt.should eq(2)
    end

    it "keeps small values next to the big ones" do
      event = HistoryEvent.build(EventType::StepScheduled, step_id: "a", attempt: 1, kind: "activity",
        activity: "Charge", input: {blob: big(3000)})

      slim = event.trimmed(LIMIT).data.as_h

      slim["kind"].as_s.should eq("activity")
      slim["activity"].as_s.should eq("Charge")
      slim["input"]["$truncated"].as_i.should be > 3000
    end

    it "trims every payload key that is big, and only those" do
      event = HistoryEvent.build(EventType::WorkflowStarted, name: "w", input: {a: big(2000)}, payload: 1, output: {b: big(2000)})

      slim = event.trimmed(LIMIT).data.as_h

      slim["truncated"].as_a.map(&.as_s).sort!.should eq(["input", "output"])
      slim["payload"].as_i.should eq(1)
      slim["name"].as_s.should eq("w")
    end

    it "keeps the type and retryability of a failure whose message is huge" do
      event = HistoryEvent.build(EventType::StepFailed, step_id: "a", attempt: 1, type: "Boom", retryable: false, message: big(5000))

      slim = event.trimmed(LIMIT).data.as_h

      slim["type"].as_s.should eq("Boom")
      slim["retryable"].as_bool.should be_false
      slim["message"].as_s.size.should eq(HistoryEvent::TRIM_TEXT_CHARS + 1) # the cut text and an ellipsis
      slim["message"].as_s.should end_with("…")
      slim["truncated"].as_a.map(&.as_s).should eq(["message"])
    end

    it "cuts text on a character boundary, not in the middle of a multibyte character" do
      event = HistoryEvent.build(EventType::StepFailed, step_id: "a", type: "Boom", message: "é" * 3000)

      text = event.trimmed(3000).data["message"].as_s

      text.valid_encoding?.should be_true
      text.should eq("é" * HistoryEvent::TRIM_TEXT_CHARS + "…")
    end

    it "trims inside a big structured error and leaves its type and flag" do
      event = HistoryEvent.build(EventType::WorkflowFailed, error: {type: "Boom", retryable: false, message: big(4000), trace: [big(2000)]})

      error = event.trimmed(LIMIT).data["error"].as_h

      error["type"].as_s.should eq("Boom")
      error["retryable"].as_bool.should be_false
      error["message"].as_s.size.should eq(HistoryEvent::TRIM_TEXT_CHARS + 1)
      error["trace"]["$truncated"].as_i.should be > 2000
      event.trimmed(LIMIT).data["truncated"].as_a.map(&.as_s).should eq(["error"])
    end

    it "trims any big value, not only the usual payload keys" do
      event = HistoryEvent.build(EventType::WorkflowTerminated, reason: big(30_000))

      slim = event.trimmed(LIMIT)

      slim.data["reason"].as_s.size.should eq(HistoryEvent::TRIM_TEXT_CHARS + 1)
      slim.data["truncated"].as_a.map(&.as_s).should eq(["reason"])
      slim.to_json.bytesize.should be < 2000
    end

    it "trims a long list of small values" do
      event = HistoryEvent.build(EventType::StepCompleted, step_id: "a", output: 1, other: (1..3000).map { |i| "v#{i}" })

      slim = event.trimmed(LIMIT)

      slim.data["other"]["$truncated"].as_i.should be > 3000
      slim.data["output"].as_i.should eq(1)
    end

    it "shrinks what it allows when mid-sized values still add up to too much" do
      error = (1..40).to_h { |i| {"k#{i}", big(900)} }
      event = HistoryEvent.build(EventType::WorkflowFailed, error: error.merge({"type" => "Boom", "retryable" => false}))
      event.to_json.bytesize.should be > 30_000

      slim = event.trimmed(8192)

      slim.to_json.bytesize.should be <= 8192
      slim.data["error"]["type"].as_s.should eq("Boom")
      slim.data["error"]["retryable"].as_bool.should be_false
      slim.data["truncated"].as_a.map(&.as_s).should eq(["error"])
    end

    it "keeps short ids and type names even when everything else has to go" do
      fields = (1..60).to_h { |i| {"k#{i}", big(900)} }
      event = HistoryEvent.build(EventType::WorkflowFailed, error: fields.merge({"type" => "JoobQPro::Workflows::TimeoutError", "retryable" => true}),
        child_id: "parent-workflow-id-0123456789/step-name/1")

      slim = event.trimmed(8192)

      slim.to_json.bytesize.should be <= 8192
      slim.data["error"]["type"].as_s.should eq("JoobQPro::Workflows::TimeoutError")
      slim.data["child_id"].as_s.should eq("parent-workflow-id-0123456789/step-name/1")
    end

    it "does not return a copy that is larger than the event" do
      event = HistoryEvent.build(EventType::StepFailed, step_id: big(9000), type: "Boom", message: "m" * 20)

      event.trimmed(8192).to_json.should eq(event.to_json)
    end

    it "gives up gracefully when there is nothing it can leave out" do
      HistoryEvent.new(EventType::SignalReceived, JSON::Any.new(big(20_000))).trimmed(LIMIT).data.as_s.size.should eq(20_000) # not an object
      small = HistoryEvent.build(EventType::StepCompleted, step_id: "a", ok: true)
      small.trimmed(LIMIT).to_json.should eq(small.to_json)
    end

    it "does not change the original event" do
      event = HistoryEvent.build(EventType::StepCompleted, step_id: "a", output: {blob: big(5000)})
      before = event.to_json

      event.trimmed(LIMIT)

      event.to_json.should eq(before)
    end
  end
end
