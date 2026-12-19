module JoobQPro::Workflows
  record ActivityBinding, name : String, type_name : String, handler : Activities::Handler do
    # Reflection is confined to this boundary. The closure is compiled here but
    # constructors and user code run only when the activity is actually invoked.
    def self.build(type : T.class, name : String = T.name) : self forall T
      {% begin %}
      {% owner = T %}
      {% methods = T.methods.select { |method| method.name == "perform" } %}
      {% if methods.empty? %}
        {% for ancestor in T.ancestors %}
          {% inherited = ancestor.methods.select { |method| method.name == "perform" } %}
          {% if methods.empty? && !inherited.empty? %}
            {% methods = inherited %}
            {% owner = ancestor %}
          {% end %}
        {% end %}
      {% end %}
      {% unless methods.size == 1 %}
        {% raise "Workflow activity #{T} must expose exactly one perform(input : InputType, context : JoobQPro::Workflows::ActivityContext); remove ambiguous overloads" %}
      {% end %}
      {% signature = methods.first %}
      {% unless signature.args.size == 2 && signature.args[0].restriction && signature.args[1].restriction %}
        {% raise "Workflow activity #{T}: annotate both perform(input : InputType, context : JoobQPro::Workflows::ActivityContext) arguments" %}
      {% end %}
      {% unless signature.args[1].restriction.resolve == JoobQPro::Workflows::ActivityContext %}
        {% raise "Workflow activity #{T}: second perform argument must be JoobQPro::Workflows::ActivityContext" %}
      {% end %}
      {% constructors = T.methods.select { |method| method.name == "initialize" } %}
      {% if constructors.empty? %}
        {% for ancestor in T.ancestors %}
          {% inherited_constructors = ancestor.methods.select { |candidate| candidate.name == "initialize" } %}
          {% constructors = inherited_constructors unless inherited_constructors.empty? || !constructors.empty? %}
        {% end %}
      {% end %}
      {% if !constructors.empty? && !constructors.any? { |method| method.args.all? { |arg| arg.default_value } } %}
        {% raise "Workflow activity #{T}: provide a zero-argument constructor (or defaults for all initialize arguments)" %}
      {% end %}
      {% input_ast = signature.args[0].restriction %}
      {% resolved_input = nil %}
      {% namespaces = owner.name.stringify.split("::") %}
      {% if input_ast.is_a?(Path) && !input_ast.stringify.starts_with?("::") %}
        {% for index in 0...namespaces.size %}
          {% candidate = parse_type(namespaces[0, namespaces.size - index].join("::") + "::" + input_ast.stringify) %}
          {% resolved_input = candidate.resolve? unless resolved_input %}
        {% end %}
      {% end %}
      {% resolved_input = input_ast.resolve? unless resolved_input %}
      {% unless resolved_input %}
        {% raise "Workflow activity #{T}: qualify the input annotation (including generic arguments) so #{input_ast} resolves outside its declaring namespace" %}
      {% end %}
      handler = Activities::Handler.new do |raw, context|
        decoded = {{resolved_input}}.from_json(raw.to_json)
        result = T.new.perform(decoded, context)
        JSON.parse(result.to_json).as(JSON::Any)
      end
      new(name, T.name, handler)
      {% end %}
    end
  end

  module Activities
    @@dsl_types = {} of String => String
    @@activity_types = {} of String => String

    # Legacy typed registration shares identity metadata, so migrating a known
    # alias to a blueprint is idempotent. Untyped closures remain opaque.
    def self.register_typed(name : String, type_name : String, &handler : Handler) : Nil
      @@lock.synchronize do
        if owner = @@dsl_types[name]?
          raise DefinitionError.new("activity #{name}: DSL binding is owned by #{owner}; choose a distinct alias") unless owner == type_name
          return
        end
        @@handlers[name] = handler
        @@activity_types[name] = type_name
      end
    end

    # Check the whole bundle under one lock before changing any handler.
    def self.install(bindings : Array(ActivityBinding)) : Nil
      @@lock.synchronize do
        proposed = {} of String => String
        bindings.each do |binding|
          previous = proposed[binding.name]? || @@activity_types[binding.name]?
          if (previous && previous != binding.type_name) || (@@handlers.has_key?(binding.name) && !@@activity_types.has_key?(binding.name))
            raise DefinitionError.new("activity #{binding.name}: already registered to another implementation; choose an explicit activity alias")
          end
          proposed[binding.name] = binding.type_name
        end
        bindings.each do |binding|
          @@handlers[binding.name] ||= binding.handler
          @@dsl_types[binding.name] = binding.type_name
          @@activity_types[binding.name] = binding.type_name
        end
      end
    end
  end
end
