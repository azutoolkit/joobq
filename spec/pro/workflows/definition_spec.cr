require "./support"

include JoobQPro::Workflows

describe Definition do
  it "validates a well-formed graph and hashes it by content" do
    a = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))
    b = Wf.define(Wf.activity("a"), Wf.activity("b", ["a"]))
    c = Wf.define(Wf.activity("a"), Wf.activity("c", ["a"]))

    a.hash_id.should eq(b.hash_id)
    a.hash_id.should_not eq(c.hash_id)
  end

  it "rejects cycles, unknown dependencies, duplicates and steps without a target" do
    expect_raises(DefinitionError, /cycle/) { Wf.define(Wf.activity("a", ["b"]), Wf.activity("b", ["a"])) }
    expect_raises(DefinitionError, /unknown dependency/) { Wf.define(Wf.activity("a", ["x"])) }
    expect_raises(DefinitionError, /duplicate/) { Wf.define(Wf.activity("a"), Wf.activity("a")) }
    expect_raises(DefinitionError, /missing its target/) { Wf.define(Step.new("t", StepKind::Timer)) }
    expect_raises(DefinitionError, /invalid step id/) { Wf.define(Wf.activity("a|b")) }
    expect_raises(DefinitionError, /invalid step id/) { Wf.define(Wf.activity("has space")) }
    expect_raises(DefinitionError, /no steps/) { Definition.new("empty", [] of Step).validate! }
  end

  it "round-trips through JSON" do
    definition = Wf.define(Wf.activity("a", retry: RetryPolicy.new(max_attempts: 3)), Wf.activity("b", ["a"]))
    Definition.from_json(definition.to_json).hash_id.should eq(definition.hash_id)
  end
end

describe RetryPolicy do
  it "backs off exponentially up to a cap and honours non-retryable errors" do
    policy = RetryPolicy.new(max_attempts: 4, initial_ms: 1000, backoff: 2.0, max_ms: 3000, non_retryable: ["Fatal"])

    [1, 2, 3].map { |n| policy.delay_ms(n) }.should eq([1000, 2000, 3000])
    policy.retry?(3, "Boom").should be_true
    policy.retry?(4, "Boom").should be_false
    policy.retry?(1, "Fatal").should be_false
  end
end

describe Expression do
  context = JSON.parse(%({"input":{"amount":10,"tags":["x","y"]},"steps":{"a":{"output":{"id":7}}}}))

  it "replaces whole-string expressions, recursively" do
    value = JSON.parse(%({"amount":"${input.amount}","id":"${steps.a.output.id}","nested":["${input.tags.1}"],"lit":"plain"}))

    Expression.resolve(value, context).to_json.should eq(%({"amount":10,"id":7,"nested":["y"],"lit":"plain"}))
  end

  it "yields null for a missing path and judges truthiness" do
    Expression.lookup("input.nope.deeper", context).raw.should be_nil
    Expression.truthy?(JSON::Any.new(nil)).should be_false
    Expression.truthy?(JSON::Any.new(false)).should be_false
    Expression.truthy?(JSON::Any.new(0_i64)).should be_true
  end
end
