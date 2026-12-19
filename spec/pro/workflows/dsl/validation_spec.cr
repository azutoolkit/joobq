require "./support"

describe "DSL validation" do
  it "rejects duplicates, unknown aliases and dependency cycles before publication" do
    expect_raises(DefinitionError, /duplicate step id/) do
      DSLSpec.workflow "duplicate" do
        step :a, DSLSpec::Echo
        step :a, DSLSpec::Echo
      end
    end
    expect_raises(DefinitionError, /unknown activity/) { DSLSpec.workflow("missing") { step :a, :missing } }
    expect_raises(DefinitionError, /dependency cycle/) do
      DSLSpec.workflow "cycle" do
        step :a, DSLSpec::Echo, after: [:b]
        step :b, DSLSpec::Echo
      end
    end
    expect_raises(DefinitionError, /unknown dependency/) { DSLSpec.workflow("missing") { step :a, DSLSpec::Echo, after: [:missing] } }
  end

  it "rejects empty groups, invalid references and invalid durations" do
    expect_raises(DefinitionError, /empty parallel/) { DSLSpec.workflow("empty") { parallel { } } }
    expect_raises(DefinitionError, /empty sequence/) { DSLSpec.workflow("empty") { sequence { } } }
    expect_raises(DefinitionError, /unknown step reference/) { DSLSpec.workflow("ref") { step :a, DSLSpec::Echo, input: output(:missing) } }
    expect_raises(DefinitionError, /unknown reference root/) { DSLSpec.workflow("ref") { step :a, DSLSpec::Echo, input: ref("secret.value") } }
    expect_raises(DefinitionError, /whole-millisecond/) { DSLSpec.workflow("duration") { timer :wait, for: 1.nanosecond } }
    expect_raises(DefinitionError, /whole-millisecond/) { DSLSpec.workflow("duration", timeout: -1.second) { step :a, DSLSpec::Echo } }
  end

  it "rejects invalid policies and lifecycle controls" do
    expect_raises(DefinitionError, /attempts/) { DSLSpec.workflow("retry") { step :a, DSLSpec::Echo, retry: retry_policy(attempts: 0) } }
    expect_raises(DefinitionError, /backoff/) { DSLSpec.workflow("retry") { step :a, DSLSpec::Echo, retry: retry_policy(backoff: Float64::NAN) } }
    expect_raises(DefinitionError, /non_cancellable/) do
      DSLSpec.workflow "scope" do
        scope :cleanup, non_cancellable: true, timeout: 1.second do
          step :a, DSLSpec::Echo
        end
      end
    end
    expect_raises(DefinitionError, /nested scopes/) do
      DSLSpec.workflow "scope" do
        scope :a do
          scope :b do
            step :a, DSLSpec::Echo
          end
        end
      end
    end
    expect_raises(DefinitionError, /unknown change/) { DSLSpec.workflow("gate") { step :a, DSLSpec::Echo, gate: version_gate(:missing) } }
    expect_raises(DefinitionError, /max_events/) do
      DSLSpec.workflow "continue" do
        step :a, DSLSpec::Echo
        continue_as_new max_events: 1
      end
    end
  end

  it "rejects conflicting aliases and catalogs before installing anything" do
    expect_raises(DefinitionError, /conflicting activity alias/) do
      DSLSpec.workflow "aliases" do
        activity :echo, DSLSpec::Echo
        activity :echo, DSLSpec::Other
        step :a, :echo
      end
    end
    expect_raises(DefinitionError, /duplicate workflow/) do
      DSLSpec.workflows do
        workflow("same") { step :a, DSLSpec::Echo }
        workflow("same") { step :b, DSLSpec::Echo }
      end
    end
    expect_raises(DefinitionError, /conflicting implementations/) do
      DSLSpec.workflows do
        workflow "one" do
          activity :shared, DSLSpec::Echo
          step :a, :shared
        end
        workflow "two" do
          activity :shared, DSLSpec::Other
          step :a, :shared
        end
      end
    end
  end
end

module DSLSpec
  class NeverExecuted
    def initialize
      raise "constructor must not execute during definition building" if Time.utc.year > 2000
    end

    def perform(input : JSON::Any, context : ActivityContext) : JSON::Any
      raise "handler must not execute during definition building"
    end
  end
end

describe "DSL registration" do
  it "does not invoke constructors, execute handlers or install bindings during construction" do
    DSLSpec.workflow("offline") { step :run, DSLSpec::NeverExecuted }.definition.steps.size.should eq(1)
    expect_raises(Exception, /no activity registered/) { Activities.fetch("DSLSpec::NeverExecuted") }
  end

  it "installs repeated concurrent bindings idempotently and rejects replacements atomically" do
    binding = ActivityBinding.build(DSLSpec::Echo, "dsl-spec-shared")
    done = Channel(Exception?).new(8)
    8.times do
      spawn do
        Activities.install([binding])
        done.send(nil)
      rescue ex
        done.send(ex)
      end
    end
    8.times { done.receive.should be_nil }
    original = Activities.fetch(binding.name)
    expect_raises(DefinitionError, /already registered/) do
      Activities.install([ActivityBinding.build(DSLSpec::Other, "dsl-spec-not-installed"), ActivityBinding.build(DSLSpec::Other, binding.name)])
    end
    Activities.fetch(binding.name).should eq(original)
    expect_raises(Exception, /no activity registered/) { Activities.fetch("dsl-spec-not-installed") }
    expect_raises(DefinitionError, /already owns/) { Activities.register(binding.name) { |raw, ctx| raw } }
  end

  it "supports migration from an existing typed registration with the same alias" do
    JoobQPro::Workflows.register_activity(DSLSpec::Echo, "dsl-legacy-alias")
    blueprint = DSLSpec.workflow "legacy" do
      activity "dsl-legacy-alias", DSLSpec::Echo
      step :run, "dsl-legacy-alias"
    end
    Activities.install(blueprint.bindings)
    JoobQPro::Workflows.register_activity(DSLSpec::Echo, "dsl-legacy-alias")
  end
end
