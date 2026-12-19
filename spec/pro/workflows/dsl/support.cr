require "../support"
include JoobQPro::Workflows

module DSLSpec
  include JoobQPro::Workflows
  extend DSL

  class Echo
    def perform(input : JSON::Any, context : ActivityContext) : JSON::Any
      input
    end
  end

  class Other
    def perform(input : JSON::Any, context : ActivityContext) : JSON::Any
      input
    end
  end

  struct Payload
    include JSON::Serializable
    getter value : Int32
  end

  class BaseActivity
    def initialize(@offset : Int32 = 1)
    end

    def perform(input : Payload, context : ActivityContext) : Int32
      input.value + @offset
    end
  end

  class InheritedActivity < BaseActivity
  end
end
