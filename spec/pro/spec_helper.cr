require "spec"
ENV["JOOBQ_ENV"] ||= "test"
require "../../src/pro"

# Polls until the block is truthy or the timeout lapses.
def eventually(timeout : Time::Span = 5.seconds, &) : Bool
  deadline = Time.instant + timeout
  until (ok = yield) || Time.instant >= deadline
    sleep 20.milliseconds
  end
  !!ok
end

def durable_batch_service
  runtime = JoobQ::Delivery::Runtime.new(JoobQ::RedisStore.instance, "batch-spec-#{UUID.random}")
  runtime.register("batch-work") { |raw, context| JoobQ::Delivery::Outcome.new }
  JoobQPro::Durable::Batches.new(runtime)
end
