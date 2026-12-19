module JoobQ
  module Job
    # With timeout method to run a block of code with a timeout limit set
    #
    # ```
    # @timeout = 5.seconds
    #
    # with_timeout do
    #   # Simulate a long-running task
    #   puts "Starting a task that should timeout..."
    #   sleep 10.seconds
    #   puts "This should not print because the task should be timed out"
    # rescue Timeout::TimeoutError => e
    #   puts e.message # => "execution expired after 5 seconds"
    # end
    # ```
    def with_timeout(timeout : Time::Span = JoobQ.config.timeout, &block : ->)
      Timeout.run(timeout) do
        block.call
      end
    end
  end

  class Timeout
    # The `Timeout` class in the [`JoobQ`](JoobQ ) module provides a mechanism to execute a block of code with a
    # specified timeout. If the block takes longer than the specified timeout to complete, it
    # raises a `Timeout::TimeoutError`.
    #
    # ### Properties
    #
    # - `TimeoutError < Exception` - Custom exception raised when a block exceeds the specified timeout.
    #
    # ### Methods
    #
    # #### `run`
    #
    # ```
    # def self.run(timeout : Time::Span, &block : ->)
    # ```
    #
    class TimeoutError < Exception; end

    # Runs the block and raises `TimeoutError` if it takes longer than `timeout`.
    # An exception raised by the block is re-raised to the caller.
    #
    # Fibers cannot be killed in Crystal: on timeout the block is abandoned, not
    # interrupted, and may still be running. Callers that retry the work must
    # therefore treat it as idempotent. A late exception is discarded.
    #
    # ```
    # JoobQ::Timeout.run(5.seconds) { slow_call }
    # ```
    def self.run(timeout : Time::Span, &block : ->) : Bool
      JoobQPro::Licensing.permit!("timeouts")
      result = Channel(Exception?).new(1)

      spawn do
        block.call
        result.send(nil)
      rescue ex
        result.send(ex)
      end

      select
      when error = result.receive
        raise error if error
        true
      when timeout(timeout)
        raise TimeoutError.new("execution expired after #{timeout.total_seconds} seconds")
      end
    end
  end
end
