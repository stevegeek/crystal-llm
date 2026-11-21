# ported from lib/ruby_llm/protocols/gemini/chat.rb @ ruby_llm 2.2.3
require "json"
require "./media"
require "./schemas"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Chat methods for the Gemini API implementation.
      #
      # Divergences from ruby_llm:
      # - A model's replayed parts (`Message#raw_content`) and the parts
      #   rendered here are both JSON with String keys. ruby_llm signs a step
      #   only when its parts have Symbol keys, which is to say when it
      #   rendered them, so `MessageFormatter` asks `replayed_parts` first and
      #   signs only what `render_parts` rendered.
      # - `MessageFormatter` cannot call the protocol's private methods as
      #   ruby_llm does with `send`, so `replayed_parts`, `render_parts`,
      #   `sign_step`, and `render_role` are public and undocumented.
      # - Finish reasons are Strings.
      # - `parse_count_tokens_response` returns an `Int64`, as the seam does,
      #   so a body without `totalTokens` raises an Error where ruby_llm
      #   returns nil.
      module Chat
        FINISH_REASONS = {
          "STOP" => "stop", "MAX_TOKENS" => "max_tokens", "CONTINUATION" => nil,
          "SAFETY" => "content_filter", "RECITATION" => "content_filter", "BLOCKLIST" => "content_filter",
          "PROHIBITED_CONTENT" => "content_filter", "SPII" => "content_filter", "IMAGE_SAFETY" => "content_filter",
          "IMAGE_RECITATION" => "content_filter", "IMAGE_PROHIBITED_CONTENT" => "content_filter",
          "MODEL_ARMOR" => "content_filter",
        } of String => String?

        GEMINI_INLINE_FILE_THRESHOLD = 20 * 1024 * 1024
        VERTEX_INLINE_FILE_THRESHOLD = 7 * 1024 * 1024

        THINKING_DISPLAYS = [nil, "summarized", "omitted"]

        def finish_reasons : Hash(String, String?)
          FINISH_REASONS
        end

        def normalize_finish_reason(reason : String?) : String?
          return nil if reason.nil?

          finish_reasons.fetch(reason) { reason.downcase }
        end

        def completion_url : String
          "models/#{request_model.id}:generateContent"
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          warn_unsupported_citations(model) if citations && !model.supports?("citations")
          tool_prefs ||= Payload.new
          unfinished = messages.last?.try { |message| message if message.continuation }
          contents = render_messages(messages.reject { |msg| msg.role == "system" || msg.same?(unfinished) })
          # The generation config is filled in below; the payload holds the same Hash.
          generation_config = Payload.new
          payload = Payload.new
          payload["contents"] = JSON::Any.new(contents)
          payload["generationConfig"] = JSON::Any.new(generation_config)
          unfinished.try(&.continuation).try { |token| payload["continuationToken"] = token }
          render_system_instruction(messages).try { |instruction| payload["systemInstruction"] = instruction }

          generation_config["temperature"] = JSON::Any.new(temperature) unless temperature.nil?
          generation_config["maxOutputTokens"] = JSON::Any.new(max_output_tokens) unless max_output_tokens.nil?

          generation_config.merge!(structured_output_config(schema)) if schema
          if thinking && thinking.enabled?
            generation_config["thinkingConfig"] = JSON::Any.new(build_thinking_config(model, thinking))
          end

          unless tools.empty?
            payload["tools"] = json_value(render_tools(tools))
            # Gemini doesn't support controlling parallel tool calls
            choice = tool_prefs["choice"]?
            unless choice.nil? || choice.raw.nil?
              payload["toolConfig"] = JSON::Any.new(build_tool_config(choice))
            end
          end

          if caching.is_a?(Hash) && (id = Support::JSONValue.string?(truthy_value(caching["id"]?)))
            payload["cachedContent"] = JSON::Any.new(cache_name(id))
          end
          maybe_log_implicit_caching_note(messages, caching)

          payload
        end

        def maybe_log_implicit_caching_note(messages : Array(Message), caching : Caching) : Nil
          return if caching == false
          wanted = case caching
                   when Hash then truthy_value(caching["id"]?).nil?
                   when true then true
                   else           false
                   end
          return unless wanted || messages.any?(&.cache_until_here?)

          CrystalLLM.logger.debug do
            "Gemini caches repeated prompt prefixes automatically (implicit caching). " \
            "For explicit caching, create a cache with CrystalLLM.cache and attach it with " \
            "chat.with_caching(id: cache)."
          end
        end

        def warn_unsupported_citations(model : Model) : Nil
          CrystalLLM.logger.warn do
            "#{model.id} does not support citations according to the model registry. " \
            "Gemini citations come from Google Search grounding: " \
            "with_provider_options(tools: [{ google_search: {} }])."
          end
        end

        def count_tokens_url : String
          "models/#{request_model.id}:countTokens"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          request = count_tokens_request(messages, tools: tools, model: model, tool_prefs: tool_prefs,
            thinking: thinking, schema: schema, citations: citations, caching: caching)
          json(generateContentRequest: request.merge({"model" => JSON::Any.new("models/#{model.id}")}))
        end

        def count_tokens_request(messages : Array(Message), *, tools : ToolSet, model : Model,
                                 tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                 schema : Payload? = nil, citations : Bool = false,
                                 caching : Caching = nil) : Payload
          render_payload(
            messages,
            tools: tools,
            tool_prefs: tool_prefs,
            temperature: nil,
            model: model,
            schema: schema,
            thinking: thinking,
            citations: citations,
            caching: caching
          ).select("contents", "systemInstruction", "tools")
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          Support::JSONValue.integer?(dig(response.body, "totalTokens")) ||
            raise Error.new("Gemini returned no token count", response: response)
        end

        def build_thinking_config(model : Model, thinking : Thinking::Config) : Hash(String, JSON::Any)
          off = thinking.enabled == false || thinking.budget == 0
          return json(includeThoughts: false, thinkingBudget: 0) if off

          config = json(includeThoughts: include_thoughts?(thinking.display))

          thinking.effort.try { |effort| config["thinkingLevel"] = JSON::Any.new(effort) }
          thinking.budget.try { |budget| config["thinkingBudget"] = JSON::Any.new(budget) }
          config["thinkingBudget"] = JSON::Any.new(-1_i64) if thinking.enabled == true

          config
        end

        def include_thoughts?(display : String?) : Bool
          unless THINKING_DISPLAYS.includes?(display)
            raise ArgumentError.new("Gemini thinking display must be summarized or omitted")
          end

          display != "omitted"
        end

        # The parts a model sent, which replay as they are, or nil for a
        # message that is rendered.
        #
        # :nodoc:
        def replayed_parts(msg : Message) : Array(JSON::Any)?
          msg.raw_content.try(&.as_a?) if msg.role == "assistant"
        end

        # :nodoc:
        def render_parts(msg : Message) : Array(Media::Part)
          if msg.tool_call?
            render_tool_call(msg)
          elsif msg.tool_result?
            render_tool_result(msg)
          else
            render_message_parts(msg)
          end
        end

        # :nodoc:
        def render_role(role : String) : String
          case role
          when "assistant"      then "model"
          when "system", "tool" then "user"
          else                       role
          end
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          parts = json_list(dig(data, "candidates", 0, "content", "parts"))
          tool_calls = parse_tool_calls(data)
          content, attachments = parse_content(data)
          continuation = parse_continuation(data)
          replay = continuation || parts.any? { |part| server_tool_part?(part) }

          Message.new(
            role: "assistant",
            content: content,
            attachments: attachments,
            citations: parse_citations(data, parts),
            thinking: Thinking.build(
              text: parse_thought_parts(parts),
              signature: parse_thought_signature(parts)
            ),
            tool_calls: tool_calls,
            server_tool_calls: parse_server_tool_calls(data, parts),
            raw_content: replay ? JSON::Any.new(without_search_suggestions(parts)) : nil,
            continuation: continuation,
            input_tokens: input_tokens(data),
            output_tokens: calculate_output_tokens(data),
            cache_read_tokens: Support::JSONValue.integer?(dig(data, "usageMetadata", "cachedContentTokenCount")),
            thinking_tokens: Support::JSONValue.integer?(dig(data, "usageMetadata", "thoughtsTokenCount")),
            server_tool_use: parse_server_tool_use(data),
            finish_reason: normalize_finish_reason(parse_finish_reason(data)),
            model: Support::JSONValue.string?(truthy_value(dig(data, "modelVersion"))) || @model.try(&.id),
            raw: raw
          )
        end

        private def provider_file_references? : Bool
          true
        end

        private def default_large_file_upload_threshold : Float64
          (@provider.slug == "vertexai" ? VERTEX_INLINE_FILE_THRESHOLD : GEMINI_INLINE_FILE_THRESHOLD).to_f64
        end

        private def provider_file_attachable?(attachment : Attachment) : Bool
          attachment.image? || attachment.video? || attachment.audio? || attachment.pdf? || attachment.text?
        end

        private def render_system_instruction(messages : Array(Message)) : JSON::Any?
          parts = messages.select { |msg| msg.role == "system" }.flat_map do |msg|
            text = msg.content.to_s
            Media.render_content(text.empty? ? nil : text, msg.attachments)
          end

          json_value({parts: parts}) unless parts.empty?
        end

        private def render_messages(messages : Array(Message)) : Array(JSON::Any)
          MessageFormatter.new(self, messages).format
        end

        private def render_message_parts(msg : Message) : Array(Media::Part)
          content = msg.content unless msg.role == "assistant" && msg.content.to_s.empty?
          parts = Media.render_content(content, msg.attachments)
          thinking = msg.thinking if msg.role == "assistant"
          return parts unless thinking

          signature = own_signature(msg)
          parts = sign_last_part(parts, signature) if signature
          if text = thinking.text
            [json(thought: true, text: text)] + parts
          else
            parts
          end
        end

        # Gemini signs the last part of an answer. An answer without parts gets
        # the empty text part a stream ends with: Gemini refuses a part without data.
        private def sign_last_part(parts : Array(Media::Part), signature : String) : Array(Media::Part)
          parts = [Media.render_text("")] if parts.empty?
          parts[...-1] + [parts.last.merge({"thoughtSignature" => JSON::Any.new(signature)})]
        end

        private def parse_finish_reason(data : JSON::Any | Hash(String, JSON::Any)) : String?
          Support::JSONValue.string?(
            truthy_value(dig(data, "candidates", 0, "finishReason")) ||
            truthy_value(dig(data, "promptFeedback", "blockReason")))
        end

        # Long decode hands back a token whenever it pauses, including at
        # stream checkpoints and on MAX_TOKENS; only CONTINUATION leaves the
        # response unfinished.
        private def parse_continuation(data : JSON::Any | Hash(String, JSON::Any)) : JSON::Any?
          candidate = dig(data, "candidates", 0)
          return unless Support::JSONValue.string?(dig(candidate, "finishReason")) == "CONTINUATION"

          truthy_value(dig(candidate, "continuationToken"))
        end

        # Gemini 3 bills each distinct, non-empty query a grounding ran.
        private def parse_server_tool_use(data : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          searches = json_list(dig(data, "candidates")).sum(0_i64) do |candidate|
            queries = json_list(dig(candidate, "groundingMetadata", "webSearchQueries"))
            queries.reject { |query| query.as_s?.try(&.empty?) }.uniq!.size.to_i64
          end
          {"web_search_requests" => searches}
        end

        # Gemini reports what a server-side tool loaded for the model, such as
        # the frames of an agentic video, apart from the prompt, and bills it
        # as input.
        private def input_tokens(data : JSON::Any | Hash(String, JSON::Any)) : Int64?
          usage = dig(data, "usageMetadata")
          prompt_tokens = Support::JSONValue.integer?(dig(usage, "promptTokenCount"))
          return unless prompt_tokens

          tool_use = Support::JSONValue.integer?(dig(usage, "toolUsePromptTokenCount")) || 0_i64
          cached = Support::JSONValue.integer?(dig(usage, "cachedContentTokenCount")) || 0_i64
          {prompt_tokens + tool_use - cached, 0_i64}.max
        end

        private def parse_content(data : JSON::Any | Hash(String, JSON::Any)) : {String?, Array(Attachment)}
          empty = {"".as(String?), [] of Attachment}
          parts = json_list(dig(data, "candidates", 0, "content", "parts"))
          return empty if parts.empty?

          non_thought_parts = parts.reject { |part| truthy_value(dig(part, "thought")) }
          return empty if non_thought_parts.empty?

          build_response_content(non_thought_parts)
        end

        # Code execution runs come back as parts inside the model turn and
        # must be replayed in history; search and URL fetches come back as
        # response-level metadata.
        private def server_tool_part?(part : JSON::Any) : Bool
          hash = part.as_h?
          !hash.nil? && (hash.has_key?("executableCode") || hash.has_key?("codeExecutionResult"))
        end

        private def server_tool_part_call(part : JSON::Any) : ServerToolCall
          ServerToolCall.new(
            type: part.as_h.has_key?("executableCode") ? "executable_code" : "code_execution_result",
            input: truthy_value(dig(part, "executableCode")),
            result: truthy_value(dig(part, "codeExecutionResult")),
            raw: part
          )
        end

        # Google's terms forbid storing search suggestions, and Gemini takes
        # a replayed search result without them.
        private def without_search_suggestions(parts : Array(JSON::Any)) : Array(JSON::Any)
          parts.map do |part|
            tool_response = dig(part, "toolResponse").try(&.as_h?)
            response = tool_response.try(&.["response"]?).try(&.as_h?)
            next part unless tool_response && response && response.has_key?("search_suggestions")

            cleaned = tool_response.merge({"response" => JSON::Any.new(response.reject("search_suggestions"))})
            JSON::Any.new(part.as_h.merge({"toolResponse" => JSON::Any.new(cleaned)}))
          end
        end

        private def parse_server_tool_calls(data : JSON::Any | Hash(String, JSON::Any),
                                            parts : Array(JSON::Any)) : Array(ServerToolCall)
          calls = parts.select { |part| server_tool_part?(part) }.map { |part| server_tool_part_call(part) }
          calls.concat(metadata_server_tool_calls(data))
          calls
        end

        private def metadata_server_tool_calls(data : JSON::Any | Hash(String, JSON::Any)) : Array(ServerToolCall)
          candidate = dig(data, "candidates", 0)
          calls = [] of ServerToolCall

          queries = dig(candidate, "groundingMetadata", "webSearchQueries")
          if queries && !json_list(queries).empty?
            calls << ServerToolCall.new(
              type: "google_search",
              input: {"queries" => queries},
              result: web_grounding_chunks(candidate),
              raw: {"webSearchQueries" => queries},
              search_suggestions: Support::JSONValue.string?(
                dig(candidate, "groundingMetadata", "searchEntryPoint", "renderedContent"))
            )
          end

          if url_metadata = truthy_value(dig(candidate, "urlContextMetadata"))
            calls << ServerToolCall.new(type: "url_context", result: url_metadata, raw: url_metadata)
          end
          calls
        end

        # Grounding on a store of documents reports retrievedContext chunks,
        # which are not web pages.
        private def web_grounding_chunks(candidate : JSON::Any?) : JSON::Any?
          chunks = json_list(dig(candidate, "groundingMetadata", "groundingChunks")).select do |chunk|
            truthy_value(dig(chunk, "web"))
          end
          JSON::Any.new(chunks) unless chunks.empty?
        end

        # Normalizes grounding metadata (Google Search grounding) into citations.
        private def parse_citations(data : JSON::Any | Hash(String, JSON::Any),
                                    parts : Array(JSON::Any)) : Array(Citation)
          metadata = truthy_value(dig(data, "candidates", 0, "groundingMetadata"))
          return [] of Citation unless metadata

          chunks = json_list(dig(metadata, "groundingChunks"))
          supports = json_list(dig(metadata, "groundingSupports"))
          return chunk_citations(chunks) if supports.empty?

          supports.flat_map { |support| support_citations(support, chunks, parts) }
        end

        private def support_citations(support : JSON::Any, chunks : Array(JSON::Any),
                                      parts : Array(JSON::Any)) : Array(Citation)
          segment = dig(support, "segment").try(&.as_h?) || {} of String => JSON::Any
          start_index, end_index = citation_indices(parts, segment)

          json_list(dig(support, "groundingChunkIndices")).compact_map do |value|
            index = value.as_i64?
            source = chunk_source(chunks[index]?) if index
            next unless index && source

            Citation.new(
              url: Support::JSONValue.string?(dig(source, "uri")),
              title: Support::JSONValue.string?(dig(source, "title")),
              text: Support::JSONValue.string?(segment["text"]?),
              start_index: start_index,
              end_index: end_index,
              source_index: index
            )
          end
        end

        private def citation_indices(parts : Array(JSON::Any),
                                     segment : Hash(String, JSON::Any)) : {Int64?, Int64?}
          first = citation_offset(parts, segment, segment.fetch("startIndex") { JSON::Any.new(0_i64) })
          last = citation_offset(parts, segment, segment["endIndex"]?)
          first && last && first <= last ? {first, last} : {nil, nil}
        end

        # Without a partIndex, offsets count across the visible text, which
        # keeps thinking parts ahead of the answer from absorbing the span.
        private def citation_offset(parts : Array(JSON::Any), segment : Hash(String, JSON::Any),
                                    byte_index : JSON::Any?) : Int64?
          return byte_to_char_index(visible_text(parts), byte_index) unless segment.has_key?("partIndex")

          part_index = segment["partIndex"].as_i64?
          return unless part_index && 0 <= part_index < parts.size

          part = parts[part_index]
          return if truthy_value(dig(part, "thought"))

          index = byte_to_char_index(dig(part, "text").try(&.as_s?), byte_index)
          visible_text(parts.first(part_index.to_i32)).size.to_i64 + index if index
        end

        private def visible_text(parts : Array(JSON::Any)) : String
          parts.reject { |part| truthy_value(dig(part, "thought")) }.join { |part| part_text(part) }
        end

        # Ruby's `part['text'].to_s`.
        private def part_text(part : JSON::Any) : String
          value = dig(part, "text")
          return "" if value.nil? || value.raw.nil?

          value.as_s? || value.to_json
        end

        private def chunk_citations(chunks : Array(JSON::Any)) : Array(Citation)
          citations = [] of Citation
          chunks.each_with_index do |chunk, index|
            source = chunk_source(chunk)
            next unless source

            citations << Citation.new(url: Support::JSONValue.string?(dig(source, "uri")),
              title: Support::JSONValue.string?(dig(source, "title")), source_index: index)
          end
          citations
        end

        private def chunk_source(chunk : JSON::Any?) : JSON::Any?
          return nil unless chunk && chunk.as_h?

          truthy_value(dig(chunk, "web")) || truthy_value(dig(chunk, "retrievedContext"))
        end

        # Grounding segment indices are byte offsets within the selected UTF-8 part.
        private def byte_to_char_index(content : String?, byte_index : JSON::Any?) : Int64?
          index = byte_index.try(&.as_i64?)
          return unless content && index && 0 <= index <= content.bytesize

          prefix = content.byte_slice(0, index.to_i32)
          prefix.size.to_i64 if prefix.valid_encoding?
        end

        private def parse_thought_parts(parts : Array(JSON::Any)) : String?
          thought_parts = parts.select { |part| truthy_value(dig(part, "thought")) }
          thoughts = thought_parts.compact_map { |part| truthy_value(dig(part, "text")).try { |_| part_text(part) } }.join
          thoughts.empty? ? nil : thoughts
        end

        # Agentic video navigation steps carry signatures of their own, which
        # Gemini refuses on the answer they precede.
        private def parse_thought_signature(parts : Array(JSON::Any)) : String?
          parts.each do |part|
            hash = part.as_h?
            next if hash.nil? || hash.has_key?("toolCall") || hash.has_key?("toolResponse")

            signature = truthy_value(hash["thoughtSignature"]?) ||
                        truthy_value(hash["thought_signature"]?) ||
                        truthy_value(dig(part, "functionCall", "thoughtSignature")) ||
                        truthy_value(dig(part, "functionCall", "thought_signature"))
            return Support::JSONValue.string?(signature) if signature
          end

          nil
        end

        private def calculate_output_tokens(data : JSON::Any | Hash(String, JSON::Any)) : Int64?
          counts = {"candidatesTokenCount", "thoughtsTokenCount"}.compact_map do |name|
            Support::JSONValue.integer?(dig(data, "usageMetadata", name))
          end
          counts.sum unless counts.empty?
        end

        private def build_json_schema(schema : Payload) : Hash(String, JSON::Any)
          normalized = Support::Utils.deep_dup(schema["schema"]?.try(&.as_h?) || Payload.new)
          normalized.delete("strict")
          Schemas.render_schema(normalized)
        end

        private def structured_output_config(schema : Payload) : Hash(String, JSON::Any)
          json(responseMimeType: "application/json", responseJsonSchema: build_json_schema(schema))
        end

        # Formats the messages of a conversation as Gemini contents.
        class MessageFormatter
          @index = 0
          @tool_call_names = {} of ToolCall::Collection::Key => String
          @turn_start : Int32?

          def initialize(@protocol : Gemini, @messages : Array(Message))
            @turn_start = messages.rindex { |message| message.role == "user" }
          end

          def format : Array(JSON::Any)
            formatted = [] of JSON::Any

            while message = current_message
              if tool_message?(message)
                tool_parts, next_index = collect_tool_parts
                formatted << build_tool_response(tool_parts)
                @index = next_index
              else
                remember_tool_calls(message) if message.tool_call?
                role, parts = build_standard_message(message)
                # Vertex AI refuses a turn without parts, which is what an empty
                # answer is once another provider's signature is left out.
                if !parts.empty? || message.role != "assistant"
                  formatted << Support::JSONValue.any({role: role, parts: parts})
                end
                @index += 1
              end
            end

            formatted
          end

          private def current_message : Message?
            @messages[@index]?
          end

          private def tool_message?(message : Message?) : Bool
            !message.nil? && message.role == "tool"
          end

          private def collect_tool_parts : {Array(Media::Part), Int32}
            results = [] of Message
            index = @index

            while (message = @messages[index]?) && tool_message?(message)
              results << message
              index += 1
            end

            parts = in_call_order(results).flat_map do |tool_message|
              @protocol.render_tool_result(tool_message, @tool_call_names.delete(tool_message.tool_call_id))
            end

            {parts, index}
          end

          # functionResponse parts carry no call id, so Gemini pairs them with
          # the functionCall parts by position. Results that arrived out of
          # call order have to be put back in it.
          private def in_call_order(tool_messages : Array(Message)) : Array(Message)
            order = @tool_call_names.keys
            indexed = tool_messages.map_with_index { |tool_message, index| {tool_message, index} }
            indexed.sort_by! { |(tool_message, index)| {order.index(tool_message.tool_call_id) || order.size, index} }
            indexed.map(&.first)
          end

          private def build_tool_response(parts : Array(Media::Part)) : JSON::Any
            Support::JSONValue.any({role: "user", parts: parts})
          end

          private def remember_tool_calls(message : Message) : Nil
            message.tool_calls.to_h.each do |tool_call_id, tool_call|
              @tool_call_names[tool_call_id] = tool_call.name
            end
          end

          private def build_standard_message(message : Message) : {String, Array(JSON::Any)}
            role = @protocol.render_role(message.role)
            if replayed = @protocol.replayed_parts(message)
              return {role, replayed}
            end

            parts = @protocol.render_parts(message)
            parts = @protocol.sign_step(parts) if message.tool_call? && current_turn?
            {role, parts.map { |part| JSON::Any.new(part) }}
          end

          # Gemini checks signatures only in the current turn, which starts at
          # the last user message.
          private def current_turn? : Bool
            turn_start = @turn_start
            turn_start.nil? || @index > turn_start
          end
        end
      end
    end
  end
end
