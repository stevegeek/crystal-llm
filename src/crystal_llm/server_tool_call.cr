# ported from lib/ruby_llm/server_tool_call.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  # A ServerToolCall records one provider-executed tool step in an assistant
  # response: a web search the model ran, a code execution, or the results
  # block a provider returned for one. They appear on
  # `Message#server_tool_calls` when a chat enables tools with
  # `Chat#with_provider_tools`.
  #
  #     response = chat.with_provider_tools(:web_search).ask "What changed in Crystal 1.21?"
  #     response.server_tool_calls.map(&.type) # => ["server_tool_use", "web_search_tool_result"]
  #
  # CrystalLLM does not model each tool's result schema. `raw` always holds
  # the provider's block exactly as received, and is what CrystalLLM replays
  # to the provider in subsequent turns when the wire format requires it.
  class ServerToolCall
    include Support::Inspectable

    # The provider's block or item type, such as "server_tool_use",
    # "web_search_tool_result", or "web_search_call".
    getter type : String

    # The tool name when the provider reports one, such as "web_search", or
    # nil.
    getter name : String?

    # The provider's identifier for the call, or nil.
    getter id : String?

    # The input the model gave the tool (a query, code to run), in the
    # provider's shape, or nil.
    getter input : JSON::Any?

    # The tool's output in the provider's shape, or nil for blocks that only
    # record the invocation.
    getter result : JSON::Any?

    # The complete provider block as received, used verbatim when the
    # conversation is sent back to the provider.
    getter raw : JSON::Any

    # The HTML of the search suggestions the provider requires you to show
    # with a grounded answer, such as Google's for Google Search grounding,
    # or nil. Only the live response carries them: `to_h` leaves them out, so
    # a persisted chat never stores them.
    getter search_suggestions : String?

    # :nodoc:
    def self.from_h(data : Hash(String, JSON::Any)) : ServerToolCall
      new(
        type: Support::JSONValue.string?(data["type"]?) || "",
        name: Support::JSONValue.string?(data["name"]?),
        id: Support::JSONValue.string?(data["id"]?),
        input: Support::JSONValue.presence(data["input"]?),
        result: Support::JSONValue.presence(data["result"]?),
        raw: data["raw"]? || JSON::Any.new(nil)
      )
    end

    # :nodoc:
    def initialize(*, type : String, raw : JSON::Any | Hash(String, JSON::Any), name : String? = nil,
                   id : String? = nil, input : JSON::Any | Hash(String, JSON::Any) | Nil = nil,
                   result : JSON::Any | Hash(String, JSON::Any) | Nil = nil, search_suggestions : String? = nil)
      @type = type
      @name = name
      @id = id
      @input = input.try { |value| Support::JSONValue.from(value) }
      @result = result.try { |value| Support::JSONValue.from(value) }
      @raw = Support::JSONValue.from(raw)
      @search_suggestions = search_suggestions
    end

    # Returns the call's attributes as a Hash, omitting nil values and
    # `search_suggestions`.
    def to_h : Hash(String, JSON::Any)
      hash = {"type" => JSON::Any.new(type)}
      name.try { |value| hash["name"] = JSON::Any.new(value) }
      id.try { |value| hash["id"] = JSON::Any.new(value) }
      input.try { |value| hash["input"] = value }
      result.try { |value| hash["result"] = value }
      hash["raw"] = raw unless raw.raw.nil?
      hash
    end

    # :nodoc:
    def inspect_attributes
      {type: type, name: name, id: id, input: input}
    end
  end
end
