# ported from lib/ruby_llm/protocol/stream_accumulator.rb @ ruby_llm 2.3.0
require "json"
require "uuid"

module CrystalLLM
  class Protocol
    # Assembles the chunks of a streamed response into its Message.
    #
    # Divergences from ruby_llm:
    # - The argument text of a tool call that is still streaming lives in
    #   `ToolCall#arguments_fragment` and grows with
    #   `ToolCall#append_arguments_fragment`; ruby_llm appends to a String in
    #   `arguments`.
    # - A chunk keys its tool calls by `ToolCall::Collection::Key`: the
    #   provider's stream index, a call id, or nil.
    # - `log:` is a Proc that receives the message as a Proc.
    #
    # :nodoc:
    class StreamAccumulator
      # A stream key: what a chunk keys a tool call fragment by.
      alias StreamKey = ToolCall::Collection::Key

      # Receives a debug message to write, as a Proc that builds it.
      alias Log = Proc(Proc(String), Nil)

      getter model : String?

      # The tool calls received so far, keyed by the provider's call id.
      getter tool_calls : Hash(String, ToolCall)

      @thinking_text : String?
      @thinking_signature : String?
      @raw_content : JSON::Any?
      @raw_reasoning : JSON::Any?
      @phase : String?
      @continuation : JSON::Any?
      @finish_reason : String?
      @latest_provider_call_id : String?

      def initialize(*, @log : Log? = nil)
        @text = ""
        @attachments = [] of Attachment
        @citations = [] of Citation
        @citation_keys = Set(Hash(String, JSON::Any)).new
        @tool_calls = {} of String => ToolCall
        @tokens = Tokens.new
        @server_tool_calls = [] of ServerToolCall
        @content_filters = {} of {String?, String} => ContentFilter
        @provider_call_ids_by_index = {} of StreamKey => String
      end

      # The text received so far.
      def content : String
        @text
      end

      def add(chunk : Chunk) : Nil
        log_stream_debug { chunk.inspect }
        @model = chunk.model if @model.to_s.empty?

        handle_chunk_content(chunk)
        @attachments.concat(chunk.attachments)
        accumulate_citations(chunk.citations)
        append_thinking_from_chunk(chunk)
        accumulate_server_tool_calls(chunk.server_tool_calls)
        keep_native_fields(chunk)
        chunk.finish_reason.try { |reason| @finish_reason = reason }
        accumulate_content_filters(chunk.content_filters)
        count_tokens chunk
        log_stream_debug { inspect }
      end

      def to_message(response : Transport::Response?) : Message
        Message.new(
          role: "assistant",
          content: content.empty? ? nil : content,
          attachments: @attachments,
          citations: resolved_citations,
          thinking: Thinking.build(
            text: @thinking_text,
            signature: @thinking_signature
          ),
          tokens: @tokens,
          server_tool_calls: @server_tool_calls,
          raw_content: @raw_content,
          raw_reasoning: @raw_reasoning,
          phase: @phase,
          continuation: @continuation,
          finish_reason: @finish_reason,
          content_filters: @content_filters.values,
          model: model,
          tool_calls: tool_calls_from_stream(response),
          raw: response
        )
      end

      private def keep_native_fields(chunk : Chunk) : Nil
        chunk.raw_content.try { |value| @raw_content = value }
        chunk.raw_reasoning.try { |value| @raw_reasoning = value }
        chunk.phase.try { |value| @phase = value }
        chunk.continuation.try { |value| @continuation = value }
      end

      # A stream can judge the same category again as it goes; a verdict
      # that filtered stays, and otherwise the latest one does.
      private def accumulate_content_filters(filters : Array(ContentFilter)) : Nil
        filters.each do |filter|
          key = {filter.source, filter.category}
          @content_filters[key] = filter unless @content_filters[key]?.try(&.filtered?)
        end
      end

      # Providers like Perplexity repeat the full citation list on every chunk.
      private def accumulate_citations(new_citations : Array(Citation)) : Nil
        new_citations.each do |citation|
          next unless @citation_keys.add?(citation.to_h)

          @citations << citation
        end
      end

      private def accumulate_server_tool_calls(calls : Array(ServerToolCall)) : Nil
        calls.each do |call|
          index = @server_tool_calls.index do |existing|
            !call.id.nil? && existing.id == call.id && existing.type == call.type
          end
          if index
            @server_tool_calls[index] = call
          else
            @server_tool_calls << call
          end
        end
      end

      private def resolved_citations : Array(Citation)
        @citations.map { |citation| resolve_citation_text(citation) }
      end

      private def resolve_citation_text(citation : Citation) : Citation
        start_index = citation.start_index
        end_index = citation.end_index
        return citation if citation.text || start_index.nil? || end_index.nil?

        span = content[start_index...end_index]?
        span ? Citation.from_h(citation.to_h.merge({"text" => JSON::Any.new(span)})) : citation
      end

      private def tool_calls_from_stream(response : Transport::Response?) : Hash(String, ToolCall)
        tool_calls.transform_values do |call|
          ToolCall.new(
            **streamed_arguments(call, response),
            id: call.id,
            provider_call_id: call.provider_call_id,
            name: call.name,
            namespace: call.namespace,
            thought_signature: call.thought_signature,
            remote: call.remote?
          )
        end
      end

      private def streamed_arguments(tool_call : ToolCall, response : Transport::Response?) : ToolCall::ParsedArguments
        if tool_call.malformed_arguments?
          return {arguments: {} of String => JSON::Any, malformed_arguments: tool_call.malformed_arguments}
        end

        fragment = tool_call.arguments_fragment
        return {arguments: tool_call.arguments, malformed_arguments: nil} if fragment.nil?
        raise ToolCallTruncatedError.new(response: response) if fragment.empty? && cut_off?(tool_call)

        ToolCall.parse_arguments(fragment, response: response, finish_reason: @finish_reason)
      end

      private def cut_off?(tool_call : ToolCall) : Bool
        @finish_reason == "max_tokens" && !!tool_calls.values.last?.try(&.same?(tool_call))
      end

      private def accumulate_tool_calls(new_tool_calls : ToolCall::Collection) : Nil
        log_stream_debug { "Accumulating tool calls: #{new_tool_calls.to_h}" }
        new_tool_calls.to_h.each do |stream_key, tool_call|
          if continues_tool_call?(stream_key, tool_call)
            append_tool_call_fragment(stream_key, tool_call)
          else
            if tool_call.provider_call_id.to_s.empty?
              tool_call = ToolCall.new(
                id: tool_call.id,
                provider_call_id: UUID.random.to_s,
                name: tool_call.name,
                namespace: tool_call.namespace,
                arguments: tool_call.arguments_fragment || tool_call.arguments,
                malformed_arguments: tool_call.malformed_arguments,
                thought_signature: tool_call.thought_signature,
                remote: tool_call.remote?
              )
              new_tool_calls[stream_key] = tool_call
            end
            start_tool_call(stream_key, tool_call)
          end
        end
      end

      private def continues_tool_call?(stream_key : StreamKey, tool_call : ToolCall) : Bool
        case provider_call_id = tool_call.provider_call_id
        when nil then tool_call.name.empty? || !find_tool_call(stream_key).nil?
        when ""  then tool_call.name.empty?
        else
          tool_call.streaming_arguments? && @provider_call_ids_by_index[stream_key]? == provider_call_id
        end
      end

      private def start_tool_call(stream_key : StreamKey, tool_call : ToolCall) : Nil
        provider_call_id = tool_call.provider_call_id || ""
        if @tool_calls.has_key?(provider_call_id) && @provider_call_ids_by_index[stream_key]? != provider_call_id
          raise Error.new("Duplicate tool call ID in one response: #{provider_call_id.inspect}")
        end

        @tool_calls[provider_call_id] = ToolCall.new(
          id: tool_call.id,
          provider_call_id: provider_call_id,
          name: tool_call.name,
          namespace: tool_call.namespace,
          arguments: initial_tool_call_arguments(tool_call),
          malformed_arguments: tool_call.malformed_arguments,
          thought_signature: tool_call.thought_signature,
          remote: tool_call.remote?
        )
        @provider_call_ids_by_index[stream_key] = provider_call_id unless stream_key.nil?
        @latest_provider_call_id = provider_call_id
      end

      # Arguments that arrive empty are the start of argument text still to
      # come; arguments that arrive whole are kept as they are.
      private def initial_tool_call_arguments(tool_call : ToolCall) : ToolCall::Arguments
        fragment = tool_call.arguments_fragment
        return fragment if fragment
        return "" if tool_call.arguments.empty?

        tool_call.arguments.dup
      end

      private def append_tool_call_fragment(stream_key : StreamKey, tool_call : ToolCall) : Nil
        existing = find_tool_call(stream_key)
        return unless existing

        existing.append_arguments_fragment(tool_call.arguments_fragment) if existing.streaming_arguments?
        signature = tool_call.thought_signature
        return unless signature && existing.thought_signature.nil?

        existing.thought_signature = signature
      end

      private def find_tool_call(stream_key : StreamKey) : ToolCall?
        if stream_key.nil?
          return @latest_provider_call_id.try { |id| @tool_calls[id]? }
        end

        @provider_call_ids_by_index[stream_key]?.try { |id| @tool_calls[id]? } ||
          (stream_key.is_a?(String) ? @tool_calls[stream_key]? : nil)
      end

      private def count_tokens(chunk : Chunk) : Nil
        @tokens = @tokens.merge(chunk.tokens)
      end

      private def handle_chunk_content(chunk : Chunk) : Nil
        accumulate_tool_calls(chunk.tool_calls) if chunk.tool_call?

        chunk.content.try do |text|
          @text += text
        end
      end

      private def append_thinking_from_chunk(chunk : Chunk) : Nil
        thinking = chunk.thinking
        return unless thinking

        thinking.text.try { |text| @thinking_text = (@thinking_text || "") + text }
        @thinking_signature ||= thinking.signature
      end

      private def log_stream_debug(&message : -> String) : Nil
        @log.try(&.call(message))
      end
    end
  end
end
