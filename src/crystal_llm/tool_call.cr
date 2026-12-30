# ported from lib/ruby_llm/tool_call.rb @ ruby_llm 2.3.0
require "json"
require "./tool_call/collection"

module CrystalLLM
  # A ToolCall is a request to run a tool with specific arguments. Instances
  # appear in `Message#tool_calls`. Local calls are yielded to tool callbacks
  # such as `Chat#before_tool_call`. Remote calls awaiting approval return
  # true from `#remote?`, and their approvals appear among
  # `Chat#pending_questions`.
  #
  #     chat.before_tool_call do |tool_call|
  #       puts "Calling tool: #{tool_call.name}"
  #       puts "Arguments: #{tool_call.arguments}"
  #     end
  #
  # Divergences from ruby_llm:
  # - `arguments` is always a `Hash(String, JSON::Any)`. ruby_llm lets a
  #   streamed call hold its argument text as a String it appends to; here
  #   that text is `arguments_fragment`, set by giving `arguments:` a String
  #   and grown with `append_arguments_fragment`, and `arguments` is empty
  #   meanwhile. A call given `arguments: nil`, as a streamed delta without
  #   argument text is, holds an empty fragment.
  # - `name` is a String, empty on a streamed fragment that carries none
  #   (nil in ruby_llm); `to_h` leaves an empty name out.
  class ToolCall
    include Support::Inspectable

    # What `arguments:` accepts: the parsed arguments, or the argument text
    # of a call that is still streaming.
    alias Arguments = Hash(String, JSON::Any) | JSON::Any | String | Nil

    # What `ToolCall.parse_arguments` returns, ready to splat into
    # `ToolCall.new`.
    alias ParsedArguments = NamedTuple(arguments: Hash(String, JSON::Any), malformed_arguments: String?)

    # Keys *calls* by their id (or, with `by: :provider_call_id`, by the
    # provider's), falling back to the provider's id for a call that has no
    # id yet. Raises Error when two calls share one.
    #
    # :nodoc:
    def self.index(calls : Enumerable(ToolCall), *, by : String | Symbol = "id") : Hash(Collection::Key, ToolCall)
      indexed = {} of Collection::Key => ToolCall
      calls.each do |call|
        id = case by.to_s
             when "id"               then call.id
             when "provider_call_id" then call.provider_call_id
             else                         raise ArgumentError.new("Cannot index tool calls by #{by}")
             end
        id ||= call.provider_call_id
        raise Error.new("Duplicate tool call ID in one response: #{id.inspect}") if indexed.has_key?(id)

        indexed[id] = call
      end
      indexed
    end

    # The CrystalLLM identifier for this invocation. The tool result message
    # answering this call carries the same id, including after a reload. This
    # is independent of the ID in the provider's response.
    getter id : String?

    # The name of the tool the model wants to invoke.
    getter name : String

    # The namespace of the tool the model wants to invoke, or nil for a tool
    # without one. See `Tool.namespace`.
    getter namespace : String?

    # :nodoc:
    def qualified_name : String
      namespace ? "#{namespace}_#{name}" : name
    end

    # The arguments the model supplied for the invocation. Keys are ordered
    # the way PostgreSQL `jsonb` and MySQL `json` store them, shorter keys
    # first, so a call reloaded from the database renders the same request
    # bytes and keeps the provider's prompt cache.
    getter arguments : Hash(String, JSON::Any)

    # The argument text received so far for a call that is still streaming,
    # or nil for a complete call.
    #
    # :nodoc:
    getter arguments_fragment : String?

    # Returns true if the provider executes this call after approval. Local
    # tools executed by the application return false.
    def remote? : Bool
      @remote
    end

    # The Gemini thought signature attached to this call, or nil. CrystalLLM
    # replays it to the provider on later requests.
    property thought_signature : String?

    # Parses the argument text a provider sent. Returns the arguments, or
    # the text as `malformed_arguments` when it is not a JSON object. Raises
    # ToolCallTruncatedError when the text does not parse and *finish_reason*
    # is "max_tokens".
    #
    # :nodoc:
    def self.parse_arguments(text : Arguments, *, response : Transport::Response? = nil,
                             finish_reason : String | Symbol | Nil = nil) : ParsedArguments
      return parsed(text) if text.is_a?(Hash)

      if text.is_a?(JSON::Any)
        if hash = text.as_h?
          return parsed(hash)
        end
        text = text.raw.nil? ? nil : (text.as_s? || text.to_json)
      end
      return parsed({} of String => JSON::Any) if text.nil? || text.empty?

      begin
        value = JSON.parse(text)
        # Ruby's `Hash(value)`: an object is itself, null and an empty array
        # are empty, anything else is not arguments.
        if hash = value.as_h?
          return parsed(hash)
        elsif value.raw.nil? || value.as_a?.try(&.empty?)
          return parsed({} of String => JSON::Any)
        end
      rescue error : JSON::ParseException
        raise ToolCallTruncatedError.new(response: response, cause: error) if finish_reason.to_s == "max_tokens"
        return {arguments: {} of String => JSON::Any, malformed_arguments: text}
      end

      raise ToolCallTruncatedError.new(response: response) if finish_reason.to_s == "max_tokens"
      {arguments: {} of String => JSON::Any, malformed_arguments: text}
    end

    private def self.parsed(arguments : Hash(String, JSON::Any)) : ParsedArguments
      {arguments: arguments, malformed_arguments: nil}
    end

    # :nodoc:
    def initialize(*, name : String?, id : String? = nil, provider_call_id : String? = nil,
                   arguments : Arguments = {} of String => JSON::Any, thought_signature : String? = nil,
                   remote : Bool = false,
                   namespace : String | Symbol | Nil = nil, malformed_arguments : String? = nil)
      @id = id
      @provider_call_id = provider_call_id
      @name = name || ""
      @namespace = namespace.try(&.to_s)
      @malformed_arguments = malformed_arguments
      @arguments = {} of String => JSON::Any
      @arguments_fragment = nil
      unless malformed_arguments
        case arguments
        when String    then @arguments_fragment = arguments
        when Hash      then @arguments = canonical_arguments(arguments)
        when JSON::Any then assign_json_arguments(arguments)
        when Nil       then @arguments_fragment = ""
        end
      end
      @thought_signature = thought_signature
      @remote = remote
    end

    # Returns whether the call is still streaming its argument text.
    #
    # :nodoc:
    def streaming_arguments? : Bool
      !@arguments_fragment.nil?
    end

    # Adds *text* to the argument text of a call that is still streaming. A
    # complete call is left alone.
    #
    # :nodoc:
    def append_arguments_fragment(text : String?) : Nil
      fragment = @arguments_fragment
      return if fragment.nil?

      @arguments_fragment = fragment + (text || "")
    end

    # The provider's argument text when it was not a JSON object, or nil. A
    # call with such text has empty `arguments` and never runs.
    #
    # :nodoc:
    getter malformed_arguments : String?

    # :nodoc:
    def malformed_arguments? : Bool
      !@malformed_arguments.nil?
    end

    # :nodoc:
    def malformed_arguments_problem : String
      JSON.parse(@malformed_arguments || "")
      "not a JSON object"
    rescue error : JSON::ParseException
      "not valid JSON (#{error.message})"
    end

    # The provider's id for the call, or the CrystalLLM id when the provider
    # gave none.
    #
    # :nodoc:
    def provider_call_id : String?
      @provider_call_id || id
    end

    # Returns a copy of the call under the CrystalLLM id *id*, keeping the
    # provider's id.
    #
    # :nodoc:
    def with_id(id : String?) : ToolCall
      call = dup
      call.reidentify(id, provider_call_id)
      call
    end

    protected def reidentify(@id : String?, @provider_call_id : String?) : Nil
    end

    # :nodoc:
    def with_arguments(arguments : Arguments) : ToolCall
      ToolCall.new(name: name, id: id, provider_call_id: @provider_call_id, arguments: arguments,
        thought_signature: thought_signature, remote: remote?, namespace: namespace)
    end

    # :nodoc:
    def inspect_attributes
      {id: id, name: name, namespace: namespace, arguments: arguments_fragment || arguments,
       remote: remote? || nil, malformed_arguments: malformed_arguments}
    end

    # Returns the call as a Hash, omitting nil values.
    def to_h : Hash(String, JSON::Any)
      hash = {} of String => JSON::Any
      @id.try { |value| hash["id"] = JSON::Any.new(value) }
      @provider_call_id.try { |value| hash["provider_call_id"] = JSON::Any.new(value) }
      hash["name"] = JSON::Any.new(@name) unless @name.empty?
      @namespace.try { |value| hash["namespace"] = JSON::Any.new(value) }
      hash["arguments"] = (fragment = @arguments_fragment) ? JSON::Any.new(fragment) : JSON::Any.new(@arguments)
      @malformed_arguments.try { |value| hash["malformed_arguments"] = JSON::Any.new(value) }
      hash["remote"] = JSON::Any.new(true) if remote?
      @thought_signature.try { |value| hash["thought_signature"] = JSON::Any.new(value) }
      hash
    end

    private def assign_json_arguments(arguments : JSON::Any) : Nil
      if hash = arguments.as_h?
        @arguments = canonical_arguments(hash)
      elsif text = arguments.as_s?
        @arguments_fragment = text
      end
    end

    private def canonical_arguments(value : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
      sorted = {} of String => JSON::Any
      value.to_a.sort_by! { |(key, _)| {key.bytesize, key} }.each do |(key, nested)|
        sorted[key] = canonical_arguments(nested)
      end
      sorted
    end

    private def canonical_arguments(value : JSON::Any) : JSON::Any
      if hash = value.as_h?
        JSON::Any.new(canonical_arguments(hash))
      elsif array = value.as_a?
        JSON::Any.new(array.map { |item| canonical_arguments(item) })
      else
        value
      end
    end
  end
end
