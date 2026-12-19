module JoobQPro::Workflows
  # What happens to a run's build pin when it continues as new (`ContinuePolicy#build`).
  enum BuildPolicy
    Pinned  # the next run stays on the build set the chain started on
    Upgrade # the next run goes to the current default build of its workflow (unpinned when it has none)
  end

  # The build a run is pinned to: `set` is the compatibility set whose workers may run the run's activities
  # (it names their queue), `id` the build that was current when the run was pinned.
  struct BuildPin
    include JSON::Serializable

    getter set : String
    getter id : String

    def initialize(@set, @id)
    end

    # The joobq queue that carries the activities of runs pinned to this set, in the namespace `scope`.
    def queue(scope : Namespace) : String
      scope.build_queue(set)
    end

    # The pin recorded in a run's state; nil for a run that is not pinned (it runs on any build).
    def self.of(state : State) : BuildPin?
      set = state.build_set || return
      new(set, state.build_id || set)
    end
  end
end
