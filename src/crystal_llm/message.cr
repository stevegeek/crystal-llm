# ported from lib/ruby_llm/message.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  # A Message is a single entry in a chat conversation: a user prompt, an
  # assistant reply, a system instruction, or a tool result. `Chat#ask`
  # returns the model's reply as a Message, and `Chat#messages` holds the
  # transcript as an array of them.
  #
  #     response = chat.ask "What is the capital of France?"
  #     response.role          # => "assistant"
  #     response.content       # => "The capital of France is Paris."
  #     response.finish_reason # => "stop"
  #
  # A Message also carries everything else the provider returned: token usage
  # (`tokens`), reasoning output (`thinking`), source citations (`citations`),
  # and requested tool calls (`tool_calls`).
  #
  # Divergences from ruby_llm:
  # - The constructor takes keyword arguments where ruby_llm takes one options
  #   Hash, and `Message.new(hash)` reads the String-keyed
  #   `Hash(String, JSON::Any)` that `to_h` returns.
  # - `role` and `finish_reason` are Strings, given as a String or a Symbol.
  # - The chat a message belongs to is a `Message::Conversation` (ruby_llm
  #   duck-types it).
  # - `Message#with` takes only `content:` and `attachments:`; the compiler
  #   rejects another field where ruby_llm raises ArgumentError.
  class Message
    include Support::Inspectable
    include Accounting::Usage::Result

    # The chat a message belongs to: whatever answers `messages` with the
    # conversation's transcript.
    module Conversation
      abstract def messages : Array(Message)
    end

    # The raw provider response: an HTTP response, or the result body for
    # messages retrieved from a Batch.
    alias Raw = Transport::Response | Hash(String, JSON::Any)

    # A cache lifetime, in any form `Chat#with_caching` takes: a String such
    # as "1h", a number of seconds, or a `Time::Span`.
    alias CacheTTL = String | Int64 | Time::Span

    # Marks an argument of `Message#with` that was not given.
    #
    # :nodoc:
    struct Unset
    end

    # The valid message roles: "system", "user", "assistant", and "tool".
    ROLES = %w[system user assistant tool]

    # The role of the message: "system", "user", "assistant", or "tool".
    getter role : String

    # The message text as a String. Empty for assistant messages that only
    # request tool calls.
    getter content : String?

    # The files sent or returned with the message, as an array of Attachment
    # objects.
    getter attachments : Array(Attachment)

    # The ID of the model that produced the message, nil on user messages.
    getter model : String?

    # :ditto:
    def model_id : String?
      model
    end

    # :nodoc:
    def model_info=(model_info : Model?)
      @model_info = model_info
    end

    # Returns the slug of the provider that produced the message, from its
    # last successful attempt, or nil when none is recorded, as on user
    # messages. A reply from a model given to `Chat#with_fallbacks` names
    # that model's provider.
    def provider : String?
      @provider || last_successful_entry.try(&.provider)
    end

    # Marks the message as the work of a fallback model.
    #
    # :nodoc:
    def stood_in(*, model : String?, provider : String | Symbol | Nil) : self
      @model ||= model
      @provider = provider.try(&.to_s)
      @stood_in = true
      self
    end

    # :nodoc:
    def stood_in? : Bool
      @stood_in
    end

    # The tool calls the assistant requested, as an Enumerable of ToolCall
    # objects in provider order, also readable by call ID. Empty when there
    # are none.
    #
    #     response.tool_calls.map(&.name) # => ["weather"]
    #     response.tool_calls["call_1"]   # => #<CrystalLLM::ToolCall ...>
    getter tool_calls : ToolCall::Collection

    # The ID of the tool call this message answers. Set only on tool result
    # messages.
    getter tool_call_id : String?

    # The raw provider response: an HTTP response, or the result body for
    # messages retrieved from a Batch.
    getter raw : Raw?

    # The model's reasoning output as a Thinking object, or nil when the
    # provider returned none.
    getter thinking : Thinking?

    # The source citations as an array of Citation objects, normalized across
    # providers.
    getter citations : Array(Citation)

    # Why the model stopped: "stop", "max_tokens", "tool_calls", or
    # "content_filter". Any other reason comes through as the provider named
    # it, in lowercase, such as Anthropic's "pause_turn" or Gemini's
    # "malformed_function_call". Anthropic's "schema_enforcement_failed" marks
    # a response that never matched its schema: discard it, since its content
    # can be cut short or empty, and it carries no tool calls. The first result
    # of a call to a Tool declared with `Tool.background` has "background" (see
    # `background?`).
    getter finish_reason : String?

    # The ContentFilter verdicts the provider reported on the request and
    # this response, or an empty Array. Read them to see which filter ended a
    # response that is `content_filtered?`. Only the live response carries
    # them: `to_h` leaves them out, so a persisted chat never stores them.
    getter content_filters : Array(ContentFilter)

    # The provider-executed tool steps in this response, as an array of
    # ServerToolCall objects. Empty unless the chat enabled tools with
    # `Chat#with_provider_tools` and the model used one.
    getter server_tool_calls : Array(ServerToolCall)

    # The provider-shaped content blocks of this assistant message, kept
    # verbatim when the response used server tools so later requests can
    # replay the turn exactly. nil otherwise.
    #
    # :nodoc:
    getter raw_content : JSON::Any?

    # The MCP::Result behind a tool result message, when the MCP tool that
    # returned it has a UI and did not fail, so your app can render the UI
    # again with the result. nil otherwise.
    getter mcp_result : MCP::Result?

    # The provider-shaped reasoning payload of this assistant message, kept
    # verbatim so later requests can replay the model's reasoning exactly.
    # nil when the provider returned none.
    #
    # :nodoc:
    getter raw_reasoning : JSON::Any?

    # The provider's label for this assistant text within its turn, such as
    # OpenAI's "commentary" or "final_answer", kept so later requests can
    # send it back. nil when the provider gave none.
    #
    # :nodoc:
    getter phase : String?

    # The provider's opaque state for an assistant message it has not
    # finished, which a later request sends back to continue it. nil once the
    # message is complete.
    #
    # :nodoc:
    getter continuation : JSON::Any?

    # The Chat this message belongs to, set when it is added to a
    # conversation. Backs `tool_results`.
    #
    # :nodoc:
    property conversation : Conversation?

    @config : Configuration?
    @provider : String?
    @supplied_cost : Cost?
    @provider_call_id : String?
    @tokens : Tokens
    @model_info : Model?
    @parsed : JSON::Any?
    @stood_in = false
    @cache_until_here : Bool
    @cache_ttl : CacheTTL?

    # :nodoc:
    def initialize(*, role : String | Symbol, content : String?, tool_calls = nil, config : Configuration? = nil,
                   attachments = nil, model : String? = nil, provider : String | Symbol | Nil = nil,
                   cost : Cost | Hash(String, JSON::Any) | Nil = nil, tool_call_id : String? = nil,
                   provider_call_id : String? = nil, provider_tool_call_id : String? = nil,
                   tokens : Tokens? = nil, input_tokens : Int? = nil, output_tokens : Int? = nil,
                   cache_read_tokens : Int? = nil, cache_write_tokens : Int? = nil,
                   cache_write_tokens_by_ttl = nil, thinking_tokens : Int? = nil, server_tool_use = nil,
                   reported_cost : Number? = nil, raw : Raw? = nil, thinking = nil,
                   thinking_signature : String? = nil, citations = nil, server_tool_calls = nil,
                   raw_content : JSON::Any? = nil, raw_reasoning : JSON::Any? = nil, phase : String? = nil,
                   continuation : JSON::Any? = nil, finish_reason : String | Symbol | Nil = nil,
                   content_filters = nil, usage_entries : Array(Accounting::Usage::Entry)? = nil,
                   cache_until_here : Bool = false, cache_ttl : String | Int | Time::Span | Nil = nil,
                   mcp_result : MCP::Result | Hash(String, JSON::Any) | Nil = nil)
      @role = role.to_s
      @tool_calls = Message.coerce_tool_calls(tool_calls)
      @content = role.to_s == "assistant" && content.nil? && !@tool_calls.empty? ? "" : content
      @config = config
      @attachments = Attachment.wrap(attachments, config: config)
      @model = model
      @provider = provider.try(&.to_s)
      @supplied_cost = cost.is_a?(Hash) ? Cost.from_h(cost) : cost
      @tool_call_id = tool_call_id
      @provider_call_id = provider_call_id || provider_tool_call_id
      @tokens = tokens || Tokens.new(
        input: input_tokens,
        output: output_tokens,
        cache_read: cache_read_tokens,
        cache_write: cache_write_tokens,
        cache_write_by_ttl: cache_write_tokens_by_ttl,
        thinking: thinking_tokens,
        server_tool_use: server_tool_use,
        reported_cost: reported_cost
      )
      @raw = raw
      @thinking = Message.coerce_thinking(thinking, thinking_signature)
      @citations = Message.coerce_list(citations, Citation)
      @server_tool_calls = Message.coerce_list(server_tool_calls, ServerToolCall)
      @raw_content = raw_content
      @raw_reasoning = raw_reasoning
      @phase = phase
      @continuation = continuation
      @mcp_result = mcp_result.is_a?(Hash) ? MCP::Result.load(mcp_result) : mcp_result
      @finish_reason = finish_reason.try(&.to_s)
      @content_filters = Message.coerce_list(content_filters, ContentFilter)
      @cache_until_here = cache_until_here
      @cache_ttl = cache_until_here ? Message.normalize_ttl(cache_ttl) : nil
      self.crystal_llm_usage_entries = usage_entries if usage_entries

      ensure_valid_role
    end

    # Rebuilds a message from the Hash `to_h` returns, before or after a trip
    # through JSON. Raises KeyError when the Hash has no "role".
    #
    # :nodoc:
    def self.new(data : Hash(String, JSON::Any))
      new(
        role: Support::JSONValue.string?(data["role"]) || "",
        content: content_from(data["content"]?),
        tool_calls: data["tool_calls"]?,
        attachments: data["attachments"]?,
        model: Support::JSONValue.string?(data["model"]?),
        provider: Support::JSONValue.string?(data["provider"]?),
        cost: Support::JSONValue.hash?(data["cost"]?),
        tool_call_id: Support::JSONValue.string?(data["tool_call_id"]?),
        provider_call_id: Support::JSONValue.string?(data["provider_call_id"]?),
        provider_tool_call_id: Support::JSONValue.string?(data["provider_tool_call_id"]?),
        input_tokens: Support::JSONValue.integer?(data["input_tokens"]?),
        output_tokens: Support::JSONValue.integer?(data["output_tokens"]?),
        cache_read_tokens: Support::JSONValue.integer?(data["cache_read_tokens"]?),
        cache_write_tokens: Support::JSONValue.integer?(data["cache_write_tokens"]?),
        cache_write_tokens_by_ttl: Support::JSONValue.hash?(data["cache_write_tokens_by_ttl"]?),
        thinking_tokens: Support::JSONValue.integer?(data["thinking_tokens"]?),
        server_tool_use: Support::JSONValue.hash?(data["server_tool_use"]?),
        reported_cost: Support::JSONValue.float?(data["reported_cost"]?),
        thinking: data["thinking"]?,
        thinking_signature: Support::JSONValue.string?(data["thinking_signature"]?),
        citations: data["citations"]?,
        server_tool_calls: data["server_tool_calls"]?,
        raw_content: Support::JSONValue.presence(data["raw_content"]?),
        raw_reasoning: Support::JSONValue.presence(data["raw_reasoning"]?),
        phase: Support::JSONValue.string?(data["phase"]?),
        continuation: Support::JSONValue.presence(data["continuation"]?),
        mcp_result: Support::JSONValue.hash?(data["mcp_result"]?),
        finish_reason: Support::JSONValue.string?(data["finish_reason"]?),
        content_filters: data["content_filters"]?,
        cache_until_here: Support::JSONValue.truthy?(data["cache_until_here"]?),
        cache_ttl: ttl_from(data["cache_ttl"]?)
      )
    end

    # Returns `content` parsed as JSON, memoized after the first call. Useful
    # for reading structured output responses. When the provider marks part
    # of the turn as commentary before the final answer, only the final
    # answer is parsed.
    #
    #     response = chat.with_schema(PersonSchema).ask "Generate a person"
    #     response.parsed # => {"name" => "Alice", "age" => 30}
    def parsed : JSON::Any?
      text = answer_text
      return nil if text.nil? || text.empty?

      @parsed ||= JSON.parse(text)
    end

    # Returns the pages a hosted web search returned for this message, as an
    # array of WebSource objects with each address once. Reads what the
    # message keeps, so a restored message answers the same. Empty when the
    # message ran no search or its provider reports no sources.
    #
    #     response = chat.with_provider_tools(:web_search).ask "What changed in Crystal 1.21?"
    #     response.web_sources.map(&.url)
    #
    # Sources come from the outside world and are not a safe allowlist on
    # their own: a result can be attacker-controlled, and OpenAI can list a
    # page the model chose to open beside what its search found.
    def web_sources : Array(WebSource)
      provider = self.provider
      return [] of WebSource if server_tool_calls.empty? || provider.nil?

      sources = Provider.resolve(provider).try(&.web_sources(self)) || [] of WebSource
      sources.uniq(&.url)
    end

    # Returns a copy of the message with the given fields changed. The
    # message itself is left alone. Change *content* or *attachments*:
    #
    #     message.with(content: "[left out]")
    #
    # New content also drops what holds the old text: on an assistant message
    # its thinking, citations, server tool calls, raw response, and native
    # response blocks, and on a tool result its MCP result.
    def with(*, content : String | Unset | Nil = Unset.new, attachments = Unset.new) : Message
      message = self
      message = message.with_content(content) unless content.is_a?(Unset)
      message = message.with_attachments(attachments) unless attachments.is_a?(Unset)
      message
    end

    # :nodoc:
    def with_content(content : String?) : Message
      message = role == "assistant" ? without_native_content : dup
      message.content = normalize_content(content)
      message.mcp_result = nil
      if role == "assistant"
        message.citations = [] of Citation
        message.server_tool_calls = [] of ServerToolCall
        message.raw = nil
      end
      message.parsed = nil
      message
    end

    # Returns whether a tool ended the turn with this result, with
    # `Tool#halt`. Its finish reason is "halted".
    def halted? : Bool
      finish_reason == "halted"
    end

    # Returns whether this is the first result of a background tool call (see
    # `Tool.background`), the one that told the model the call was still going.
    # It stays true once the call has finished: the result the call ends with
    # follows in a later message. Its finish reason is "background".
    def background? : Bool
      finish_reason == "background"
    end

    # Returns whether this is the part of a streamed reply the chat kept when
    # it was cancelled (see `Chat#cancel`), or the result that closed a tool
    # call it left unfinished. Its finish reason is "cancelled".
    def cancelled? : Bool
      finish_reason == "cancelled"
    end

    # Returns the path, in the chat's files, of the whole of a tool result
    # too long to send whole, or nil when the result went whole. A chat with
    # a file store keeps such a result in a file and sends the model its
    # start and this path.
    #
    #     if path = message.spilled_path
    #       chat.file_store.read(path)
    #     end
    def spilled_path : String?
      Chat::FileReferences.spilled_path(Message.tool_error_text(content) || content) if tool_result?
    end

    # Returns the message of the failed tool result *content* serializes, or
    # nil for any other content.
    #
    # :nodoc:
    def self.tool_error_text(content : String?) : String?
      JSON.parse(content).as_h?.try(&.["error"]?).try(&.as_s?) if content
    rescue JSON::ParseException
      nil
    end

    # :nodoc:
    def mark_cancelled : self
      @finish_reason = "cancelled"
      self
    end

    # :nodoc:
    def with_attachments(attachments) : Message
      message = dup
      message.attachments = Attachment.wrap(attachments, config: @config)
      message
    end

    # :nodoc:
    def with_tool_calls(tool_calls) : Message
      message = dup
      message.tool_calls = Message.coerce_tool_calls(tool_calls)
      message
    end

    # :nodoc:
    def with_raw_content(raw_content : JSON::Any?) : Message
      message = dup
      message.raw_content = raw_content
      message
    end

    # :nodoc:
    def with_tool_call_id(tool_call_id : String?) : Message
      message = dup
      message.tool_call_id = tool_call_id
      message
    end

    # :nodoc:
    def without_native_content(*, raw_content : JSON::Any? = nil) : Message
      message = dup
      message.thinking = nil
      message.raw_reasoning = nil
      message.phase = nil
      message.continuation = nil
      message.raw_content = raw_content
      message.tool_calls = ToolCall::Collection.new(tool_calls_without_thought_signatures)
      message
    end

    # Returns true if the assistant requested one or more tool calls, false
    # otherwise.
    def tool_call? : Bool
      !tool_calls.empty?
    end

    # Returns true if the message carries the result of a tool call, false
    # otherwise.
    def tool_result? : Bool
      tool_call_id = @tool_call_id
      !tool_call_id.nil? && !tool_call_id.empty?
    end

    # Returns whether this message holds a compacted conversation, from
    # `Chat#with_compaction` or `Chat#compact`: a summary CrystalLLM wrote, or
    # the context the provider compacted itself. It stands in for the turns
    # before it in later requests and isn't a reply, so an application showing
    # the conversation to people usually leaves it out.
    def compaction? : Bool
      Message.compaction?(raw_content)
    end

    # The key in raw_content that marks a compaction message.
    #
    # :nodoc:
    COMPACTION = "crystal_llm.compaction"

    # :nodoc:
    def self.compaction?(raw_content : JSON::Any?) : Bool
      raw_content.try(&.as_h?).try(&.has_key?(COMPACTION)) || false
    end

    # Whether *raw_content* holds the compaction marker and nothing else: the
    # row a persistence layer makes for a summary before it arrives. Until the
    # summary is stored it is a placeholder, never an answer or a summary.
    #
    # :nodoc:
    def self.compaction_placeholder?(raw_content : JSON::Any?) : Bool
      fields = raw_content.try(&.as_h?)
      return false unless fields && fields.size == 1

      fields[COMPACTION]?.try(&.as_h?).try(&.empty?) || false
    end

    # :nodoc:
    def provider_call_id : String?
      @provider_call_id.try { |id| return id }
      conversation = @conversation
      return tool_call_id unless tool_result? && conversation

      conversation.messages.reverse_each do |message|
        call = message.tool_calls[tool_call_id]
        return call.provider_call_id if call
      end
      tool_call_id
    end

    # Returns the tool result messages answering this message's tool calls,
    # or an empty array when it made none.
    def tool_results : Array(Message)
      conversation = @conversation
      return [] of Message unless tool_call? && conversation

      conversation.messages.select do |message|
        message.tool_result? && tool_calls.key?(message.tool_call_id)
      end
    end

    # Returns true if `finish_reason` indicates the model finished normally,
    # false otherwise. A turn that stopped to call tools is reported by
    # `tool_call_stop?` instead, whatever the provider named it.
    def stopped? : Bool
      finish_reason == "stop" && !tool_call?
    end

    # Returns the error text of a failed tool result, or nil. An error that
    # is not text is returned as its JSON.
    def tool_error_message : String?
      error = Support::JSONValue.presence(tool_result_payload.try(&.["error"]?))
      return nil if error.nil? || error.raw == false

      error.as_s? || error.to_json
    end

    # Returns true if the response was cut off by a token limit, false
    # otherwise.
    def max_tokens? : Bool
      finish_reason == "max_tokens"
    end

    # :ditto:
    def truncated? : Bool
      max_tokens?
    end

    # Returns true if the model stopped to request tool calls, false
    # otherwise.
    def tool_call_stop? : Bool
      finish_reason == "tool_calls" || (tool_call? && finish_reason == "stop")
    end

    # Returns true if a provider safety filter stopped the response, false
    # otherwise.
    def content_filtered? : Bool
      finish_reason == "content_filter"
    end

    # Returns usage aggregated across every provider attempt that produced
    # this message. Messages constructed by hand report the token counts they
    # were built with.
    def tokens : Tokens
      return @tokens if crystal_llm_usage_entries.empty?

      crystal_llm_usage_tokens
    end

    # Returns a Cost pricing this message's token usage in US dollars. Uses
    # recorded attempt costs, an explicitly supplied `cost:`, or pricing from
    # `model_info`. An explicit *model* overrides those costs for repricing.
    #
    #     response.cost.total
    def cost(*, model : Model | String | Nil = nil) : Cost
      return crystal_llm_usage_cost if model.nil? && !crystal_llm_usage_entries.empty?

      supplied_cost = @supplied_cost
      return supplied_cost if model.nil? && supplied_cost

      Cost.new(tokens: model ? tokens.without_reported_cost : tokens, model: model || model_info)
    end

    # Marks this message as an explicit prompt cache boundary. Providers with
    # boundary controls use the conversation up to and including this message
    # as the cacheable prefix. Pass *ttl*, in any form `Chat#with_caching`
    # takes, to give this boundary its own cache lifetime instead of the
    # `ttl:` from `Chat#with_caching`, on providers that set a lifetime per
    # boundary. Returns self.
    #
    #     chat.add_message(role: :user, content: long_context).cache_until_here
    #     chat.add_message(role: :user, content: handbook).cache_until_here(ttl: "1h")
    #
    # To mark system instructions, pass `cache_until_here:` to
    # `Chat#with_instructions`.
    def cache_until_here(*, ttl : String | Int | Time::Span | Nil = nil) : self
      @cache_until_here = true
      @cache_ttl = Message.normalize_ttl(ttl)
      self
    end

    # Returns the cache lifetime given to this message's boundary, such as
    # "1h", or nil when the chat's caching policy applies.
    getter cache_ttl : CacheTTL?

    # Reads the `cache_until_here:` option of `Chat#with_instructions`: true
    # marks a boundary with the chat's lifetime, and a `ttl:` gives it its
    # own. Returns the keyword arguments for `cache_until_here`. Raises
    # ArgumentError for anything else.
    #
    # :nodoc:
    def self.cache_boundary_options(value : Bool) : NamedTuple(ttl: CacheTTL?)
      return {ttl: nil.as(CacheTTL?)} if value

      raise ArgumentError.new("cache_until_here accepts true, false, or ttl:, got #{value.inspect}")
    end

    # :ditto:
    def self.cache_boundary_options(value : NamedTuple) : NamedTuple(ttl: CacheTTL?)
      value.each_key do |key|
        next if key == :ttl

        raise ArgumentError.new("cache_until_here accepts true, false, or ttl:, got #{value.inspect}")
      end

      {ttl: normalize_ttl(value[:ttl]?)}
    end

    # :ditto:
    def self.cache_boundary_options(value : Hash(String, JSON::Any)) : NamedTuple(ttl: CacheTTL?)
      unless (value.keys - ["ttl"]).empty?
        raise ArgumentError.new("cache_until_here accepts true, false, or ttl:, got #{value.inspect}")
      end

      {ttl: ttl_from(value["ttl"]?)}
    end

    # Returns true if the message carries an explicit prompt cache boundary,
    # false otherwise.
    def cache_until_here? : Bool
      @cache_until_here
    end

    # Returns a Hash of the message's attributes, with token counts merged in
    # as "input_tokens", "output_tokens", and related keys. Omits nil values
    # and empty attachment and citation lists. Includes "cost" only when
    # supplied explicitly, preserving unknown costs on round-trip, and
    # "reported_cost" when the provider reported its own price.
    def to_h : Hash(String, JSON::Any)
      hash = {"role" => JSON::Any.new(role)}
      put(hash, "content", content)
      put(hash, "attachments", list_to_h(attachments.map(&.to_h)))
      put(hash, "model", model)
      put(hash, "provider", provider)
      hash["cost"] = JSON::Any.new(cost.to_h) if @supplied_cost
      tokens.reported_cost.try { |value| hash["reported_cost"] = JSON::Any.new(value) }
      put(hash, "tool_calls", tool_calls_to_h)
      put(hash, "tool_call_id", tool_call_id)
      put(hash, "provider_call_id", @provider_call_id)
      put(hash, "thinking", thinking.try(&.text))
      put(hash, "thinking_signature", thinking.try(&.signature))
      put(hash, "citations", list_to_h(citations.map(&.to_h)))
      put(hash, "server_tool_calls", list_to_h(server_tool_calls.map(&.to_h)))
      put(hash, "raw_content", raw_content)
      put(hash, "raw_reasoning", raw_reasoning)
      put(hash, "phase", phase)
      put(hash, "continuation", continuation)
      mcp_result.try { |result| hash["mcp_result"] = JSON::Any.new(result.dump) }
      put(hash, "finish_reason", finish_reason)
      hash["cache_until_here"] = JSON::Any.new(true) if cache_until_here?
      put(hash, "cache_ttl", ttl_to_json)
      hash.merge!(tokens.to_h)
    end

    # Returns the response's Model from its provider's registry, falling back
    # to the requested model when the response ID is unknown. Restored
    # messages use the last successful attempt's provider and model. Messages
    # without request context look up `model` at their `provider`, or return
    # nil if unknown.
    def model_info : Model?
      @model_info.try { |model_info| return model_info }

      entry = last_successful_entry
      @model_info = if entry && (entry_model = entry.model)
                      CrystalLLM.models.find(entry_model, provider: entry.provider)
                    elsif model = @model
                      CrystalLLM.models.find(model, provider: provider)
                    end
    rescue ModelNotFoundError | ConfigurationError
      nil
    end

    protected setter content : String?
    protected setter mcp_result : MCP::Result?
    protected setter attachments : Array(Attachment)
    protected setter tool_calls : ToolCall::Collection
    protected setter tool_call_id : String?
    protected setter thinking : Thinking?
    protected setter citations : Array(Citation)
    protected setter server_tool_calls : Array(ServerToolCall)
    protected setter raw : Raw?
    protected setter raw_content : JSON::Any?
    protected setter raw_reasoning : JSON::Any?
    protected setter phase : String?
    protected setter continuation : JSON::Any?
    protected setter parsed : JSON::Any?

    # :nodoc:
    def self.coerce_tool_calls(tool_calls : ToolCall::Collection) : ToolCall::Collection
      tool_calls
    end

    # :nodoc:
    def self.coerce_tool_calls(tool_calls : Nil) : ToolCall::Collection
      ToolCall::Collection.new
    end

    # :nodoc:
    def self.coerce_tool_calls(tool_calls : Enumerable(ToolCall)) : ToolCall::Collection
      ToolCall::Collection.new(ToolCall.index(tool_calls))
    end

    # :nodoc:
    def self.coerce_tool_calls(tool_calls : JSON::Any) : ToolCall::Collection
      case raw = tool_calls.raw
      when Nil  then ToolCall::Collection.new
      when Hash then coerce_tool_calls(raw)
      else           raise ArgumentError.new("Message tool_calls must be keyed by ID, got #{tool_calls.to_json}")
      end
    end

    # :nodoc:
    def self.coerce_tool_calls(tool_calls : Hash) : ToolCall::Collection
      calls = {} of ToolCall::Collection::Key => ToolCall
      tool_calls.each do |id, call|
        calls[id.is_a?(Int) ? id.to_i64 : id] = tool_call_from(id, call)
      end
      ToolCall::Collection.new(calls)
    end

    private def self.tool_call_from(id, call : ToolCall) : ToolCall
      call
    end

    private def self.tool_call_from(id, call : JSON::Any) : ToolCall
      tool_call_from(id, call.as_h)
    end

    private def self.tool_call_from(id, call : Hash(String, JSON::Any)) : ToolCall
      ToolCall.new(
        id: Support::JSONValue.string?(call["id"]?) || id.try(&.to_s),
        name: Support::JSONValue.string?(call["name"]?),
        provider_call_id: Support::JSONValue.string?(call["provider_call_id"]?) ||
                          Support::JSONValue.string?(call["provider_id"]?),
        arguments: Support::JSONValue.presence(call["arguments"]?) || JSON::Any.new({} of String => JSON::Any),
        malformed_arguments: Support::JSONValue.string?(call["malformed_arguments"]?),
        namespace: Support::JSONValue.string?(call["namespace"]?),
        thought_signature: Support::JSONValue.string?(call["thought_signature"]?),
        remote: Support::JSONValue.truthy?(call["remote"]?)
      )
    end

    # :nodoc:
    def self.coerce_thinking(thinking : Thinking, signature : String?) : Thinking?
      thinking
    end

    # :nodoc:
    def self.coerce_thinking(thinking : Nil, signature : String?) : Thinking?
      Thinking.build(signature: signature)
    end

    # :nodoc:
    def self.coerce_thinking(thinking : String, signature : String?) : Thinking?
      Thinking.build(text: thinking, signature: signature)
    end

    # :nodoc:
    def self.coerce_thinking(thinking : Hash(String, JSON::Any), signature : String?) : Thinking?
      Thinking.build(text: Support::JSONValue.string?(thinking["text"]?),
        signature: Support::JSONValue.string?(thinking["signature"]?))
    end

    # :nodoc:
    def self.coerce_thinking(thinking : JSON::Any, signature : String?) : Thinking?
      case raw = thinking.raw
      when Nil  then coerce_thinking(nil, signature)
      when Hash then coerce_thinking(raw, signature)
      else           coerce_thinking(raw.to_s, signature)
      end
    end

    # :nodoc:
    def self.coerce_list(values, klass : T.class) : Array(T) forall T
      list = [] of T
      case values
      when Nil
        # Nothing to coerce.
      when JSON::Any
        if array = values.as_a?
          array.each { |value| list << coerce_value(value, klass) }
        elsif !values.raw.nil?
          list << coerce_value(values, klass)
        end
      when Array
        values.each { |value| list << coerce_value(value, klass) }
      else
        list << coerce_value(values, klass)
      end
      list
    end

    private def self.coerce_value(value : T, klass : T.class) : T forall T
      value
    end

    private def self.coerce_value(value : Hash(String, JSON::Any), klass : T.class) : T forall T
      klass.from_h(value)
    end

    private def self.coerce_value(value : JSON::Any, klass : T.class) : T forall T
      klass.from_h(value.as_h)
    end

    # :nodoc:
    def self.normalize_ttl(ttl : String | Int | Time::Span | Nil) : CacheTTL?
      ttl.is_a?(Int) ? ttl.to_i64 : ttl
    end

    private def self.ttl_from(value : JSON::Any?) : CacheTTL?
      case raw = value.try(&.raw)
      when String  then raw
      when Int64   then raw
      when Float64 then raw.to_i64
      end
    end

    private def self.content_from(value : JSON::Any?) : String?
      case raw = value.try(&.raw)
      when Nil, String
        raw
      else
        raise ArgumentError.new("Message content must be a String, got #{raw.class}. " \
                                "Pass files via attachments: and structured data as JSON.")
      end
    end

    private def last_successful_entry : Accounting::Usage::Entry?
      crystal_llm_usage_entries.reverse_each.find(&.succeeded?)
    end

    private def answer_text : String?
      slug = provider if raw_content || phase
      (slug && Provider.resolve(slug).try(&.answer_text(self))) || content
    end

    private def tool_result_payload : Hash(String, JSON::Any)?
      content = @content
      return nil unless tool_result? && content

      JSON.parse(content).as_h?
    rescue JSON::ParseException
      nil
    end

    private def list_to_h(list : Array(Hash(String, JSON::Any))) : JSON::Any?
      list.empty? ? nil : JSON::Any.new(list.map { |item| JSON::Any.new(item) })
    end

    private def tool_calls_to_h : JSON::Any?
      return nil if tool_calls.empty?

      calls = {} of String => JSON::Any
      tool_calls.each_key { |key| calls[key.to_s] = JSON::Any.new(tool_calls.fetch(key).to_h) }
      JSON::Any.new(calls)
    end

    private def ttl_to_json : JSON::Any?
      case ttl = @cache_ttl
      when String     then JSON::Any.new(ttl)
      when Int64      then JSON::Any.new(ttl)
      when Time::Span then JSON::Any.new(ttl.total_seconds.to_i64)
      end
    end

    private def put(hash : Hash(String, JSON::Any), key : String, value : String?) : Nil
      hash[key] = JSON::Any.new(value) unless value.nil?
    end

    private def put(hash : Hash(String, JSON::Any), key : String, value : JSON::Any?) : Nil
      hash[key] = value unless value.nil?
    end

    private def tool_calls_without_thought_signatures : Hash(ToolCall::Collection::Key, ToolCall)
      tool_calls.transform_values do |call|
        copy = call.dup
        copy.thought_signature = nil
        copy
      end
    end

    private def normalize_content(content : String?) : String?
      return "" if role == "assistant" && content.nil? && tool_call?

      content
    end

    private def ensure_valid_role : Nil
      raise InvalidRoleError.new("Expected role to be one of: #{ROLES.join(", ")}") unless ROLES.includes?(role)
    end

    # :nodoc:
    def inspect_attributes
      {
        role:          role,
        content:       content,
        tool_calls:    tool_calls.map(&.name),
        tool_call_id:  tool_call_id,
        model:         model,
        finish_reason: finish_reason,
      }
    end
  end
end
