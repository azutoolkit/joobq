require "json"

module JoobQPro::Workflows
  # Raised for attributes that are not registered, have the wrong type or break a limit.
  class AttributeError < ArgumentError
    include JoobQPro::Coded
    joobq_pro_error_code "JQ-722"
  end

  enum AttributeType
    Keyword # text: exact and prefix lookups
    Int     # whole numbers within +-2**53: exact and range lookups
    Float   # finite decimals: exact and range lookups
    Bool    # exact lookups
    Time    # instants, kept as epoch milliseconds: exact and range lookups

    def numeric? : Bool
      !keyword?
    end

    def wire : String
      to_s.underscore
    end
  end

  # Typed attributes attached to a workflow so runs can be found by what they are about (customer, region,
  # amount, deadline) and not only by id or status.
  #
  # * Names are registered once with a type (`Workflows.register_attribute`); the type never changes.
  # * Set at start (`Client#start(..., search_attributes:)`), changed later with `Client#upsert_search_attributes`
  #   or, from inside a running activity, `ActivityContext#upsert_search_attributes`. Every change is a
  #   `SearchAttributesUpserted` event in the history, and `State#search_attributes` is the fold of them.
  # * The Redis indexes (`Visibility`) are derived from that state and kept exactly in step with it, so they can
  #   always be rebuilt. They hold nothing but what the limits below allow, and `Retention#retire` removes a
  #   workflow's entries together with the workflow.
  module SearchAttributes
    MAX_PER_WORKFLOW  =  20 # attributes one run may carry
    MAX_REGISTERED    = 100 # distinct attribute names
    MAX_KEYWORD_BYTES = 256
    MAX_SAFE_INT      = 2_i64**53
    MAX_SCAN          = 5000 # candidates a query looks at; beyond that the page says it was truncated
    MAX_CONDITIONS    =    8
    NAME_PATTERN      = /\A[a-z][a-z0-9_]{0,47}\z/

    # Set by the engine itself (the schedule that started a run); applications cannot write them.
    SYSTEM = {"schedule_id" => AttributeType::Keyword, "scheduled_at" => AttributeType::Time}

    # The value in the form stored and indexed, or AttributeError.
    def self.normalize(name : String, type : AttributeType, value : JSON::Any) : JSON::Any
      case type
      in .keyword?
        text = value.as_s? || bad(name, type, value)
        bad(name, type, "empty text") if text.empty?
        bad(name, type, "text with a NUL byte") if text.includes?('\0')
        bad(name, type, "text over #{MAX_KEYWORD_BYTES} bytes") if text.bytesize > MAX_KEYWORD_BYTES
        value
      in .int?
        number = whole(value) || bad(name, type, value)
        bad(name, type, "a number beyond +-2**53") if number.abs > MAX_SAFE_INT
        JSON::Any.new(number)
      in .float?
        number = value.as_f? || value.as_i64?.try(&.to_f) || bad(name, type, value)
        bad(name, type, "a number that is not finite") unless number.finite?
        JSON::Any.new(number)
      in .bool?
        value.as_bool?.nil? ? bad(name, type, value) : value
      in .time?
        JSON::Any.new(instant(value) || bad(name, type, value))
      end
    end

    # The form the Lua scripts take: always text, so no digits are lost on the way.
    def self.encode(type : AttributeType, value : JSON::Any) : String
      case type
      in .keyword?     then value.as_s
      in .int?, .time? then value.as_i64.to_s
      in .float?       then value.as_f.to_s
      in .bool?        then value.as_bool.to_s
      end
    end

    private def self.whole(value : JSON::Any) : Int64?
      value.as_i64? || value.as_f?.try { |f| f == f.floor && f.abs <= MAX_SAFE_INT ? f.to_i64 : nil }
    end

    # Epoch milliseconds, or an RFC 3339 / ISO 8601 timestamp.
    private def self.instant(value : JSON::Any) : Int64?
      return whole(value) if value.as_i64? || value.as_f?

      text = value.as_s? || return
      Time.parse_rfc3339(text).to_unix_ms
    rescue Time::Format::Error
      nil
    end

    private def self.bad(name : String, type : AttributeType, found) : NoReturn
      raise AttributeError.new("search attribute #{name} is a #{type.wire}; cannot take #{found.is_a?(String) ? found : found.to_json[0, 60]}")
    end
  end

  # What a search matches: the workflow's type, status and conditions on attributes (all must hold).
  #
  #     Filter.new.eq("customer", "acme").range("total", min: 100).prefix("region", "eu-").status(WorkflowStatus::Running)
  class Filter
    alias Scalar = String | Int32 | Int64 | Float64 | Bool | Time

    enum Op
      Eq
      Range
      Prefix
    end

    record Condition, name : String, op : Op, value : JSON::Any? = nil, min : JSON::Any? = nil, max : JSON::Any? = nil

    getter conditions = [] of Condition
    getter workflow : String?
    getter status : WorkflowStatus?

    # Only runs of this workflow type.
    def workflow(name : String) : self
      @workflow = name
      self
    end

    def status(status : WorkflowStatus?) : self
      @status = status
      self
    end

    def eq(name : String, value : Scalar) : self
      @conditions << Condition.new(name, Op::Eq, any(value))
      self
    end

    # Inclusive on both ends; leave one end out for an open range. Numbers and times only.
    def range(name : String, min : Scalar? = nil, max : Scalar? = nil) : self
      raise AttributeError.new("range on #{name} needs a min or a max") if min.nil? && max.nil?

      @conditions << Condition.new(name, Op::Range, nil, min.try { |v| any(v) }, max.try { |v| any(v) })
      self
    end

    # Text starting with `text`. Keywords only.
    def prefix(name : String, text : String) : self
      @conditions << Condition.new(name, Op::Prefix, JSON::Any.new(text))
      self
    end

    private def any(value : Scalar) : JSON::Any
      case value
      in Time    then JSON::Any.new(value.to_unix_ms)
      in String  then JSON::Any.new(value)
      in Int32   then JSON::Any.new(value.to_i64)
      in Int64   then JSON::Any.new(value)
      in Float64 then JSON::Any.new(value)
      in Bool    then JSON::Any.new(value)
      end
    end
  end

  # One page of a search: the ids on the page, how many matched among the candidates looked at, and whether the
  # scan stopped at `SearchAttributes::MAX_SCAN` candidates (narrow the filter to see the rest).
  record Page, ids : Array(String), matched : Int64, truncated : Bool

  # The same page, with each run's state.
  record Found, states : Array(State), matched : Int64, truncated : Bool

  # Registers a name, once, for every process (stored in Redis). Re-registering with the same type is a no-op.
  def self.register_attribute(name : String, type : AttributeType, store : Store = Store.new) : Nil
    Visibility.new(store).register(name, type)
  end

  # Runs matching `filter`, newest first.
  def self.list(filter : Filter, offset : Int32 = 0, limit : Int32 = 50, store : Store = Store.new) : Array(State)
    Client.new(store).list(filter, offset, limit)
  end

  # The Redis side of search attributes: the registry of names, the indexes, and the query.
  class Visibility
    SYNC  = {{ read_file("#{__DIR__}/lua/attrs_sync.lua") }}
    QUERY = {{ read_file("#{__DIR__}/lua/attrs_query.lua") }}

    # How long an unfinished update may sit before the reconciler re-derives that workflow's index entries.
    REPAIR_AFTER_MS = 30_000_i64

    def initialize(@store : Store, @scan_cap : Int32 = SearchAttributes::MAX_SCAN)
    end

    private def redis
      @store.redis
    end

    private def schema_key : String
      @store.key("attr_schema")
    end

    private def dirty_key : String
      @store.key("attr_dirty")
    end

    # ---- registry -----------------------------------------------------------------

    def register(name : String, type : AttributeType) : Nil
      raise AttributeError.new("invalid attribute name #{name.inspect} (lowercase letters, digits and _, at most 48)") unless SearchAttributes::NAME_PATTERN.matches?(name)
      raise AttributeError.new("#{name} is reserved") if SearchAttributes::SYSTEM.has_key?(name)

      existing = schema[name]?
      return if existing == type
      raise AttributeError.new("#{name} is already registered as #{existing.wire}") if existing
      raise AttributeError.new("too many search attributes (at most #{SearchAttributes::MAX_REGISTERED})") if redis.hlen(schema_key) >= SearchAttributes::MAX_REGISTERED

      redis.hsetnx(schema_key, name, type.wire)
      actual = schema[name]?
      raise AttributeError.new("#{name} is already registered as #{actual.wire}") if actual && actual != type
    end

    # Name -> type, including the engine's own.
    def schema : Hash(String, AttributeType)
      result = SearchAttributes::SYSTEM.dup
      redis.hgetall(schema_key).each { |name, type| result[name.to_s] = AttributeType.parse(type.to_s.camelcase) }
      result
    end

    # ---- validation -----------------------------------------------------------------

    # Checks names against the registry and values against their types; returns them in stored form.
    # `system` lets the engine set its own attributes.
    def normalize(values : Hash(String, JSON::Any), system : Bool = false) : Hash(String, JSON::Any)
      return values if values.empty?

      known = schema
      values.each_with_object({} of String => JSON::Any) do |(name, value), result|
        raise AttributeError.new("#{name} is reserved") if !system && SearchAttributes::SYSTEM.has_key?(name)

        type = known[name]? || raise AttributeError.new("search attribute #{name} is not registered")
        result[name] = SearchAttributes.normalize(name, type, value)
      end
    end

    # What a run's attributes would be after the change; raises when that breaks a limit.
    def self.apply(current : Hash(String, JSON::Any), set : Hash(String, JSON::Any), remove : Array(String)) : Hash(String, JSON::Any)
      result = current.dup
      remove.each { |name| result.delete(name) }
      set.each { |name, value| result[name] = value }
      raise AttributeError.new("a workflow can carry at most #{SearchAttributes::MAX_PER_WORKFLOW} search attributes") if result.size > SearchAttributes::MAX_PER_WORKFLOW

      result
    end

    # ---- writing ----------------------------------------------------------------------

    # Records that `id`'s indexes may lag its state (cleared by `sync`). A mark for a run that is retired
    # meanwhile heals itself: `sync` of a run that is gone removes the mark again.
    def mark(id : String, now : Int64 = Time.utc.to_unix_ms) : Nil
      redis.zadd(dirty_key, now, id)
    end

    # Makes the indexes for `id` match `attributes` exactly.
    #
    # `seq` is the history position the attributes were read at: a write that carries an older position than the
    # one the indexes already reflect is dropped, so two racing writers (a stale reindex and a newer one) cannot
    # leave the indexes behind the state.
    def sync(id : String, attributes : Hash(String, JSON::Any), seq : Int64? = nil) : Nil
      known = schema
      desired = attributes.compact_map do |name, value|
        type = known[name]? || next
        {n: name, t: type.wire, v: SearchAttributes.encode(type, value)}
      end
      applied = redis.eval(SYNC, [@store.key("attr", id), @store.key("attr_seq", id), @store.key("meta", id)],
        [@store.key("idx", "attr") + ":", id, desired.to_json, seq.to_s])
      # -1: a newer write already landed (it clears the mark itself). -2: the run was retired meanwhile; nothing was
      # written, and the mark has nothing left to guard.
      redis.zrem(dirty_key, id) unless applied == -1
    end

    # Re-derives the indexes of `id` from its history.
    def reindex(id : String) : Bool
      state, seq = @store.load(id) || return false
      # a run that continued as new is superseded: only the chain's current run is findable
      sync(id, state.status.continued_as_new? ? {} of String => JSON::Any : state.search_attributes, seq)
      true
    end

    # Sets and removes attributes on an open workflow, as one event; false when it has already finished.
    # Raises AttributeError for a bad name, type or count, WorkflowNotFound for an unknown id, EventTooLarge (nothing
    # written) when the event is over the store's `max_event_bytes`.
    def upsert(id : String, set : Hash(String, JSON::Any) = {} of String => JSON::Any, remove : Array(String) = [] of String) : Bool
      values = normalize(set)
      remove.each { |name| raise AttributeError.new("#{name} is reserved") if SearchAttributes::SYSTEM.has_key?(name) }
      return true if values.empty? && remove.empty?

      mark(id)
      changed = false
      result = begin
        @store.modify(id) do |state, _|
          next if state.closed?

          Visibility.apply(state.search_attributes, values, remove)
          changed = true
          data = {"set" => JSON::Any.new(values), "remove" => JSON::Any.new(remove.map { |n| JSON::Any.new(n) })}
          Store::Change.new([HistoryEvent.new(EventType::SearchAttributesUpserted, JSON::Any.new(data))], wake: false)
        end
      rescue ex : EventTooLarge # nothing was written: the mark guards no write
        reindex(id)
        raise ex.naming("search attributes upsert")
      end
      raise WorkflowNotFound.new(id) if result.nil? && !@store.exists?(id)

      reindex(id)
      changed && !!result.try(&.ok?)
    end

    # Drops one workflow's index entries and attribute record.
    def remove(id : String) : Nil
      sync(id, {} of String => JSON::Any)
    end

    # Re-derives the indexes of workflows whose update was cut short (a crash between the append and the
    # index write). Returns how many it looked at.
    def repair(now : Int64 = Time.utc.to_unix_ms, limit : Int32 = 100) : Int32
      stale = redis.zrangebyscore(dirty_key, "-inf", now - REPAIR_AFTER_MS, limit: {0, limit}).map(&.to_s)
      stale.each do |id|
        reindex(id) || remove(id)
      rescue ex : Redis::Error
        next
      end
      stale.size
    end

    # ---- reading ------------------------------------------------------------------------

    def search(filter : Filter, offset : Int32 = 0, limit : Int32 = 50) : Page
      raise AttributeError.new("a filter takes at most #{SearchAttributes::MAX_CONDITIONS} conditions") if filter.conditions.size > SearchAttributes::MAX_CONDITIONS

      known = schema
      conds = filter.conditions.map { |condition| query_condition(condition, known) }
      request = {
        attr_prefix: @store.key("idx", "attr") + ":", wf_prefix: @store.prefix,
        status: filter.status.try(&.to_s.underscore), workflow: filter.workflow, conds: conds,
        cap: @scan_cap, offset: Math.max(offset, 0), limit: Math.max(limit, 0),
      }
      reply = redis.eval(QUERY, [] of String, [request.to_json]).as(Array)
      Page.new(reply[0].as(Array).map(&.to_s), reply[1].as(Int64), reply[2].as(Int64) == 1)
    end

    # A fractional bound on a whole-number attribute (int, time) means the nearest whole number inside the range:
    # `min: 1.5` is 2, `max: 1.5` is 1.
    private def whole_bound(type : AttributeType, value : JSON::Any, up : Bool) : JSON::Any
      return value unless type.int? || type.time?

      number = value.as_f?
      return value if number.nil? || !number.finite? || number == number.floor || number.abs > SearchAttributes::MAX_SAFE_INT

      JSON::Any.new((up ? number.ceil : number.floor).to_i64)
    end

    private def query_condition(condition : Filter::Condition, known : Hash(String, AttributeType))
      name = condition.name
      type = known[name]? || raise AttributeError.new("search attribute #{name} is not registered")
      case condition.op
      in .prefix?
        raise AttributeError.new("prefix needs a keyword attribute; #{name} is a #{type.wire}") unless type.keyword?
        {n: name, t: type.wire, op: "prefix", v: SearchAttributes.encode(type, SearchAttributes.normalize(name, type, condition.value.not_nil!))}
      in .range?
        raise AttributeError.new("range needs a numeric or time attribute; #{name} is a #{type.wire}") if type.keyword? || type.bool?
        {n: name, t: type.wire, op: "range",
         min: condition.min.try { |v| SearchAttributes.encode(type, SearchAttributes.normalize(name, type, whole_bound(type, v, true))) },
         max: condition.max.try { |v| SearchAttributes.encode(type, SearchAttributes.normalize(name, type, whole_bound(type, v, false))) }}
      in .eq?
        value = SearchAttributes.normalize(name, type, condition.value.not_nil!)
        text = type.bool? ? (value.as_bool ? "1" : "0") : SearchAttributes.encode(type, value)
        {n: name, t: type.wire, op: "eq", v: text}
      end
    end
  end
end
