require "json"

module JoobQPro::Workflows
  # What a run that has no recorded version of a change is taken to have followed: the code as it was
  # before the change existed.
  DEFAULT_VERSION = 0

  # Raised when a run is on a version of a change that the definition no longer supports (the change's
  # `min` was raised before every run on the older path had drained).
  class UnsupportedVersion < DefinitionError; end

  # A change to a definition that runs already in flight may or may not have seen: the declarative form of
  # Temporal's `getVersion(changeId, minSupported, maxSupported)`.
  #
  # A run's version of a change is fixed the first time the run reaches a step gated by it, and recorded in
  # its history (`VersionMarked`): `max` for a run that reaches the point fresh, `DEFAULT_VERSION` for a run that
  # already went past it on the old path. Versions outside `min..max` are refused (`UnsupportedVersion`):
  # raise `min` only once no open run is on an older path.
  struct Change
    include JSON::Serializable

    getter id : String
    getter min : Int32 = DEFAULT_VERSION
    getter max : Int32 = 1

    def initialize(@id, @min = DEFAULT_VERSION, @max = 1)
    end

    def supports?(version : Int32) : Bool
      version >= min && version <= max
    end
  end

  # Puts a step on one side of a change: the step runs only for runs whose version of `change` is within
  # `min..max` (open ended when nil), and is skipped (`reason: "version"`) otherwise. A new path is
  # `VersionGate.new("c", min: 1)`; the path it replaces, kept until old runs drain, is `VersionGate.new("c", max: 0)`.
  struct VersionGate
    include JSON::Serializable

    getter change : String
    getter min : Int32?
    getter max : Int32?

    def initialize(@change, @min = nil, @max = nil)
    end

    def allows?(version : Int32) : Bool
      low = min
      high = max
      (low.nil? || version >= low) && (high.nil? || version <= high)
    end
  end

  module Versioning
    # `get_version(change_id, min, max)` for a run's state: the version recorded in its history, else
    # `DEFAULT_VERSION` when `passed` (the run already went by the point the change guards), else `max`.
    # Returns the version and whether the caller must record it (`VersionMarked`). Raises `UnsupportedVersion`
    # for a version outside `min..max`.
    def self.get_version(state : State, change_id : String, min : Int32, max : Int32,
                         passed : Bool = false) : {Int32, Bool}
      if recorded = state.versions[change_id]?
        version, record = recorded, false
      elsif passed
        version, record = DEFAULT_VERSION, false
      else
        version, record = max, true
      end
      unless version >= min && version <= max
        raise UnsupportedVersion.new("change #{change_id}: version #{version} is outside the supported range #{min}..#{max}")
      end
      {version, record}
    end
  end
end
