require "./support"

describe "Workflow DSL" do
  it "lowers sequential and nested parallel groups without synthetic steps" do
    blueprint = DSLSpec.workflow "checkout", timeout: 1.minute do
      step :reserve, DSLSpec::Echo
      parallel do
        step :receipt, DSLSpec::Echo, input: output(:reserve)
        sequence do
          step :pack, DSLSpec::Echo, input: {id: output(:reserve, :id)}
          step :ship, DSLSpec::Echo
        end
      end
      step :done, DSLSpec::Echo
    end
    definition = blueprint.definition
    definition.steps.map(&.id).should eq(%w(reserve receipt pack ship done))
    definition.steps.map(&.depends_on).should eq([[] of String, ["reserve"], ["reserve"], ["pack"], ["receipt", "ship"]])
    definition.step("pack").input.should eq(JSON.parse(%({"id":"${steps.reserve.output.id}"})))
    definition.timeout_ms.should eq(60_000)
  end

  it "matches manual JSON and hashes and detaches mutable definition copies" do
    blueprint = DSLSpec.workflow "simple" do
      activity :Echo, DSLSpec::Echo
      step :first, :Echo
      step :last, :Echo, input: output(:first)
    end
    manual = Definition.new("simple", [
      Step.activity("first", "Echo", input: JSON::Any.new("${input}")),
      Step.activity("last", "Echo", ["first"], input: JSON::Any.new("${steps.first.output}")),
    ])
    blueprint.definition.to_json.should eq(manual.to_json)
    blueprint.definition.hash_id.should eq(manual.hash_id)
    blueprint.definition.steps.clear
    blueprint.definition.steps.size.should eq(2)
  end

  it "rejects unfinished sibling references with remediation" do
    expect_raises(DefinitionError, /add after/) do
      DSLSpec.workflow "invalid" do
        parallel do
          step :a, DSLSpec::Echo
          step :b, DSLSpec::Echo, input: output(:a)
        end
      end
    end
  end
end

describe "Complete DSL definitions" do
  it "accepts inherited typed activities and aggregate queries without running user code" do
    blueprint = DSLSpec.workflow "inherited" do
      step :run, DSLSpec::InheritedActivity
      query :steps, ref("steps")
    end
    blueprint.definition.step("run").activity.should eq("DSLSpec::InheritedActivity")
    blueprint.definition.queries["steps"].should eq("${steps}")
  end

  it "preserves every lifecycle option and manual serialized representation" do
    blueprint = DSLSpec.workflow "advanced", version: 2, timeout: 2.minutes do
      activity :echo, DSLSpec::Echo
      change :pricing, min: 0, max: 2
      query :answer, output(:charge)
      update :amend, activity: :echo, input: ref("update.input"), result: ref("update.input"),
        validate: ref("update.input.valid"), validator: "valid_amendment", message: "invalid", timeout: 5.seconds
      continue_as_new input: input, only_if: input(:again), max_events: 100, max_runs: 2, build: BuildPolicy::Upgrade
      scope :payment, timeout: 1.minute do
        step :charge, :echo, input: {amount: input(:amount)},
          retry: retry_policy(attempts: 3, initial: 50.milliseconds, backoff: 1.0, maximum: 1.second, non_retryable: ["Fatal"]),
          compensate: compensation(:echo, input: output(:charge)),
          timeout: 10.seconds, heartbeat: 1.second, schedule_to_start: 2.seconds,
          only_if: input(:pay), gate: version_gate(:pricing, min: 1, max: 2)
      end
      wait_for :approve, signal: :approved, timeout: 5.seconds, compensate: compensation(:echo, input: output(:approve))
      timer :cooldown, for: 50.milliseconds, compensate: compensation(:echo, input: nil)
      child :ship, workflow: :shipping, input: output(:charge), timeout: 20.seconds
    end
    manual = Definition.new("advanced", [
      Step.activity("charge", "echo", input: JSON.parse(%({"amount":"${input.amount}"})),
        retry: RetryPolicy.new(3, 50_i64, 1.0, 1000_i64, ["Fatal"]),
        compensate: Compensation.new("echo", JSON::Any.new("${steps.charge.output}")),
        timeout_ms: 10000_i64, heartbeat_ms: 1000_i64, schedule_to_start_ms: 2000_i64,
        condition: "${input.pay}", gate: VersionGate.new("pricing", 1, 2), scope: "payment"),
      Step.signal("approve", "approved", ["charge"], timeout_ms: 5000_i64,
        compensate: Compensation.new("echo", JSON::Any.new("${steps.approve.output}"))),
      Step.timer("cooldown", 50_i64, ["approve"], compensate: Compensation.new("echo")),
      Step.child("ship", "shipping", ["cooldown"], input: JSON::Any.new("${steps.charge.output}"), timeout_ms: 20000_i64),
    ], version: 2, timeout_ms: 120000_i64, queries: {"answer" => "${steps.charge.output}"},
      changes: [Change.new("pricing", 0, 2)],
      updates: {"amend" => UpdateHandler.new("${update.input.valid}", "valid_amendment", "invalid", "echo",
        JSON::Any.new("${update.input}"), JSON::Any.new("${update.input}"), 5000_i64)},
      continue_as_new: ContinuePolicy.new(JSON::Any.new("${input}"), "${input.again}", 100, 2, BuildPolicy::Upgrade),
      scopes: [Scope.new("payment", 60000_i64)])
    blueprint.definition.to_json.should eq(manual.to_json)
    blueprint.definition.hash_id.should eq(manual.hash_id)
    Definition.from_json(blueprint.definition.to_json).hash_id.should eq(manual.hash_id)
  end

  it "keeps scope ordering inside parallel branches and accepts explicit dependencies" do
    blueprint = DSLSpec.workflow "scoped" do
      parallel do
        scope :safe, non_cancellable: true do
          step :a, DSLSpec::Echo
          step :b, DSLSpec::Echo
        end
        step :c, DSLSpec::Echo, after: [:a], input: output(:a)
      end
      step :last, DSLSpec::Echo
    end
    definition = blueprint.definition
    definition.step("a").depends_on.should be_empty
    definition.step("b").depends_on.should be_empty
    definition.step("a").scope.should eq("safe")
    definition.step("c").depends_on.should eq(["a"])
    definition.step("last").depends_on.should eq(%w(a b c))
  end

  it "serializes nested references and preserves nil explicitly" do
    blueprint = DSLSpec.workflow "nested" do
      step :a, DSLSpec::Echo, input: {"list" => [input(:id), ref("input.other.id")]}
      step :b, DSLSpec::Echo, input: nil
    end
    blueprint.definition.step("a").input.to_json.should eq(%({"list":["${input.id}","${input.other.id}"]}))
    blueprint.definition.step("b").input.raw.should be_nil
  end

  it "constructs a catalog and protects its validated entries" do
    catalog = DSLSpec.workflows do
      workflow "one" do
        step :run, DSLSpec::Echo
      end
      workflow "two" do
        step :run, DSLSpec::Echo
      end
    end
    catalog.blueprints.size.should eq(2)
    catalog.blueprints.clear
    catalog.blueprints.size.should eq(2)
  end
end
