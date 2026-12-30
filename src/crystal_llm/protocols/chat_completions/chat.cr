# ported from lib/ruby_llm/protocols/chat_completions/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class ChatCompletions < Protocol
      # Chat methods of the OpenAI API integration.
      #
      # Divergences from ruby_llm:
      # - Finish reasons, tool choices, and the settings `wire_parameters`
      #   names are Strings.
      # - A rendered message is a `Hash(String, JSON::Any)`, its content a
      #   `Media::Content`, and the usage a response reports a
      #   `Hash(String, JSON::Any)`.
      # - ruby_llm's `render_content` here is shadowed by `Media`'s, which is
      #   included later, so the protocol has the one in `Media`.
      # - A response body that is not a JSON object has no completion message.
      module Chat
        FINISH_REASONS = {
          "stop" => "stop", "length" => "max_tokens", "tool_calls" => "tool_calls",
          "function_call" => "tool_calls", "content_filter" => "content_filter",
        }

        OPENAI_INLINE_FILE_LIMIT = 50 * 1024 * 1024
        PROMPT_CACHE_OPTIONS     = %w[key ttl mode retention]

        UNSUPPORTED_PARAMETER_CODES = %w[unsupported_parameter unsupported_value unknown_parameter]
        # The Responses API reports some of these, such as a temperature,
        # with a `param` and no `code`.
        UNSUPPORTED_PARAMETER_MESSAGE = /\AUnsupported (?:parameter|value): /
        PARAMETERS                    = {
          "temperature" => "temperature", "reasoning_effort" => "thinking",
          "max_tokens" => "max_output_tokens", "max_completion_tokens" => "max_output_tokens",
        }

        # The usage a completion reports, as the keywords of `Message.new`.
        # An override of `parse_completion_usage` returns this type too.
        alias Usage = NamedTuple(input_tokens: Int64?, output_tokens: Int64?, cache_read_tokens: Int64?,
          cache_write_tokens: Int64?, thinking_tokens: Int64?, server_tool_use: Hash(String, JSON::Any),
          reported_cost: Float64?)

        def completion_url : String
          "chat/completions"
        end

        # OpenAI names the rejected parameter in `param` and why in `code`.
        def parse_unsupported_parameter(response : Transport::Response) : String?
          body = response.body
          if text = body.as_s?
            body = JSON.parse(text)
          end
          error = body.as_h?.try(&.["error"]?).try(&.as_h?)
          return unless error && unsupported_parameter_error?(error)

          param = error["param"]?.try(&.as_s?)
          return if param.nil? || param.empty?

          param
        rescue JSON::ParseException
          nil
        end

        def unsupported_parameter_error?(error : Hash(String, JSON::Any)) : Bool
          if code = truthy_value(error["code"]?)
            return UNSUPPORTED_PARAMETER_CODES.includes?(code.as_s?)
          end

          Support::JSONValue.string?(error["message"]?).to_s.matches?(UNSUPPORTED_PARAMETER_MESSAGE)
        end

        # The wire parameters that carry CrystalLLM settings, by name.
        def wire_parameters : Hash(String, String)
          PARAMETERS
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          warn_unsupported_citations(model) if citations && !model.supports?("citations")
          tool_prefs ||= Payload.new
          payload = json(
            model: model.id,
            messages: render_messages(messages, caching: caching),
            stream: stream
          )

          payload["temperature"] = json_value(temperature) unless temperature.nil?
          payload[max_output_tokens_field(model)] = json_value(max_output_tokens) unless max_output_tokens.nil?
          unless tools.empty?
            payload["tools"] = json_value(tools.map { |_, tool| tool_for(tool) })
            if choice = Support::JSONValue.presence(tool_prefs["choice"]?)
              payload["tool_choice"] = build_tool_choice(choice)
            end
            if calls = Support::JSONValue.presence(tool_prefs["calls"]?)
              payload["parallel_tool_calls"] = JSON::Any.new(calls.as_s? == "many")
            end
          end

          if schema
            payload["response_format"] = json_value({
              type:        "json_schema",
              json_schema: {
                name:   schema["name"]?,
                schema: schema["schema"]?,
                strict: schema_strict(schema),
              },
            })
          end

          effort = resolve_effort(thinking)
          payload["reasoning_effort"] = JSON::Any.new(effort) if effort

          payload["stream_options"] = json_value({include_usage: true}) if stream
          apply_prompt_cache_params(payload, caching)
          payload
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          raise_stream_error(data.to_json, data, nil) if Support::JSONValue.truthy?(data.as_h?.try(&.["error"]?))

          fields = data.as_h? || {} of String => JSON::Any
          message_data = Support::JSONValue.dig?(data, "choices", 0, "message").try(&.as_h?)
          raise no_completion_message_error(fields, raw) unless message_data

          content, thinking_from_blocks = parse_content_and_thinking(
            truthy_value(message_data["content"]?) || message_data["refusal"]?)
          thinking_text = thinking_from_blocks || parse_thinking_text(message_data)
          thinking_signature = parse_thinking_signature(message_data)
          answer, thinking_text, offset = parse_think_tags(content, thinking_text)

          finish_reason = parse_finish_reason(data)

          # A protocol that reports usage in another shape parses its own
          # completions, so only this shape arrives here.
          usage = parse_completion_usage(fields).as(Usage)

          Message.new(
            **usage,
            role: "assistant",
            content: answer,
            citations: offset_citations(extract_citations(message_data, fields, content), offset),
            thinking: Thinking.build(text: thinking_text, signature: thinking_signature),
            raw_reasoning: parse_raw_reasoning(message_data),
            tool_calls: parse_tool_calls(message_data["tool_calls"]?, response: raw.as?(Transport::Response),
              finish_reason: finish_reason),
            finish_reason: finish_reason,
            content_filters: ContentFilters.parse_content_filters(fields),
            model: Support::JSONValue.string?(fields["model"]?),
            raw: raw
          )
        end

        # safety_identifier is an OpenAI parameter; the other services on
        # this wire format reject or ignore it, so only OpenAI's own
        # endpoints receive it.
        def apply_end_user(payload : Payload, identifier : String) : Payload
          return super unless %w[openai azure].includes?(@provider.slug)

          payload.merge({"safety_identifier" => JSON::Any.new(identifier)})
        end

        private def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        private def normalize_finish_reason(reason : JSON::Any | String | Nil) : String?
          text = reason.is_a?(JSON::Any) ? Support::JSONValue.string?(reason) : reason
          return nil if text.nil?

          finish_reasons.fetch(text) { text.downcase }
        end

        private def parse_finish_reason(data : JSON::Any) : String?
          normalize_finish_reason(Support::JSONValue.dig?(data, "choices", 0, "finish_reason"))
        end

        # OpenAI strict mode rejects an object whose properties are not all
        # required, so a schema with optional properties goes out non-strict
        # unless the caller asked for strict explicitly.
        private def schema_strict(schema : Payload) : JSON::Any
          schema.has_key?("strict") ? schema["strict"] : JSON::Any.new(strict_schema?(schema["schema"]?))
        end

        private def strict_schema?(node : JSON::Any?) : Bool
          fields = node.try(&.as_h?)
          return true unless fields
          return false if optional_properties?(fields)

          subschemas(fields).all? { |schema| strict_schema?(schema) }
        end

        private def subschemas(node : Hash(String, JSON::Any)) : Array(JSON::Any)
          keyed = %w[properties $defs definitions].compact_map { |key| node[key]?.try(&.as_h?) }.flat_map(&.values)
          listed = %w[items prefixItems anyOf oneOf allOf additionalProperties].flat_map do |key|
            value = node[key]?
            value.nil? ? [] of JSON::Any : (value.as_a? || [value])
          end
          keyed + listed
        end

        private def optional_properties?(node : Hash(String, JSON::Any)) : Bool
          properties = node["properties"]?.try(&.as_h?)
          return false unless properties

          !(properties.keys - Support::JSONValue.strings(node["required"]?)).empty?
        end

        # OpenAI and Azure reject max_tokens on their reasoning models and
        # accept max_completion_tokens on every model; the rest of the wire
        # format only knows max_tokens.
        private def max_output_tokens_field(model : Model) : String
          %w[openai azure].includes?(@provider.slug) ? "max_completion_tokens" : "max_tokens"
        end

        private def warn_unsupported_citations(model : Model) : Nil
          CrystalLLM.logger.warn do
            "#{model.id} does not support citations according to the model registry. " \
            "with_citations may have no effect."
          end
        end

        private def parse_completion_usage(data : Hash(String, JSON::Any)) : Usage
          usage = data["usage"]?.try(&.as_h?) || {} of String => JSON::Any

          {
            input_tokens:       input_tokens(usage),
            output_tokens:      output_tokens(usage),
            cache_read_tokens:  cache_read_tokens(usage),
            cache_write_tokens: cache_write_tokens(usage),
            thinking_tokens:    thinking_tokens(usage),
            server_tool_use:    server_tool_use(usage),
            reported_cost:      reported_cost(usage),
          }
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          nil
        end

        # Per-tool counters end in _requests; OpenRouter's tool_calls_requested
        # and tool_calls_executed count every tool at once.
        private def server_tool_use(usage : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          counters = truthy_value(usage["server_tool_use"]?) || usage["server_tool_use_details"]?
          (counters.try(&.as_h?) || {} of String => JSON::Any).select { |counter, _| counter.ends_with?("_requests") }
        end

        private def no_completion_message_error(data : Hash(String, JSON::Any), raw : Message::Raw?) : Error
          finish_reason = Support::JSONValue.string?(Support::JSONValue.dig?(data, "choices", 0, "finish_reason"))
          message = "Provider returned no completion message"
          message = "#{message} (finish_reason: #{finish_reason})" if finish_reason
          Error.new(message, response: raw.as?(Transport::Response))
        end

        private def input_tokens(usage : Hash(String, JSON::Any)) : Int64?
          if missed = truthy_value(usage["prompt_cache_miss_tokens"]?)
            return Support::JSONValue.integer?(missed)
          end

          prompt_tokens = truthy_value(usage["prompt_tokens"]?)
          return unless prompt_tokens

          {token_count(prompt_tokens) - (cache_read_tokens(usage) || 0_i64) - (cache_write_tokens(usage) || 0_i64),
           0_i64}.max
        end

        private def output_tokens(usage : Hash(String, JSON::Any)) : Int64?
          completion_tokens = truthy_value(usage["completion_tokens"]?)
          return unless completion_tokens

          completion_tokens = token_count(completion_tokens)
          generated_tokens = generated_tokens_from_total(usage)
          return completion_tokens unless generated_tokens && generated_tokens > completion_tokens

          generated_tokens
        end

        private def generated_tokens_from_total(usage : Hash(String, JSON::Any)) : Int64?
          prompt_tokens = truthy_value(usage["prompt_tokens"]?)
          total_tokens = truthy_value(usage["total_tokens"]?)
          return unless prompt_tokens && total_tokens

          {token_count(total_tokens) - token_count(prompt_tokens), 0_i64}.max
        end

        private def cache_read_tokens(usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(
            Support::JSONValue.dig?(usage, "prompt_tokens_details", "cached_tokens") ||
            usage["prompt_cache_hit_tokens"]?)
        end

        private def cache_write_tokens(usage : Hash(String, JSON::Any)) : Int64?
          return if usage.empty?

          Support::JSONValue.integer?(
            Support::JSONValue.dig?(usage, "prompt_tokens_details", "cache_write_tokens") ||
            Support::JSONValue.dig?(usage, "prompt_tokens_details", "created_cache_tokens") ||
            Support::JSONValue.dig?(usage, "input_tokens_details", "cache_write_tokens")) || 0_i64
        end

        private def thinking_tokens(usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(
            Support::JSONValue.dig?(usage, "completion_tokens_details", "reasoning_tokens") ||
            usage["reasoning_tokens"]?)
        end

        private def extract_citations(message_data : Hash(String, JSON::Any), data : Hash(String, JSON::Any),
                                      content : String?) : Array(Citation)
          annotations = parse_annotations(message_data["annotations"]?, content)
          return annotations unless annotations.empty?

          parse_root_citations(data)
        end

        private def parse_annotations(annotations : JSON::Any?, content : String?) : Array(Citation)
          json_list(annotations).compact_map do |entry|
            details = Support::JSONValue.dig?(entry, "url_citation").try(&.as_h?)
            next unless details

            start_index = Support::JSONValue.integer?(details["start_index"]?)
            end_index = Support::JSONValue.integer?(details["end_index"]?)

            Citation.new(
              url: Support::JSONValue.string?(details["url"]?),
              title: Support::JSONValue.string?(details["title"]?),
              text: annotated_text(content, start_index, end_index),
              start_index: start_index,
              end_index: end_index
            )
          end
        end

        private def annotated_text(content : String?, start_index : Int64?, end_index : Int64?) : String?
          return nil unless content && start_index && end_index

          content[start_index...end_index]?
        end

        # Perplexity and xAI return search citations at the root of the response.
        private def parse_root_citations(data : Hash(String, JSON::Any)) : Array(Citation)
          search_results = data["search_results"]?.try(&.as_a?)
          return parse_search_results(search_results) if search_results && !search_results.empty?

          citations = [] of Citation
          json_list(data["citations"]?).each_with_index do |url, index|
            url.as_s?.try { |text| citations << Citation.new(url: text, source_index: index) }
          end
          citations
        end

        private def parse_search_results(results : Array(JSON::Any)) : Array(Citation)
          citations = [] of Citation
          results.each_with_index do |result, index|
            fields = result.as_h?
            next unless fields

            citations << Citation.new(
              url: Support::JSONValue.string?(fields["url"]?),
              title: Support::JSONValue.string?(fields["title"]?),
              cited_text: Support::JSONValue.string?(fields["snippet"]?),
              source_index: index
            )
          end
          citations
        end

        private def apply_prompt_cache_params(payload : Payload, caching : Caching) : Nil
          return unless openai_prompt_caching?

          payload.merge!(prompt_cache_params(caching)) if caching
        end

        private def openai_prompt_caching? : Bool
          true
        end

        private def prompt_cache_params(caching : Caching) : Payload
          options = prompt_cache_options(caching)
          cache_options = build_prompt_cache_options(options)

          params = Payload.new
          truthy_value(options["key"]?).try { |key| params["prompt_cache_key"] = key }
          params["prompt_cache_options"] = JSON::Any.new(cache_options) unless cache_options.empty?
          params
        end

        private def build_prompt_cache_options(options : Payload) : Payload
          ttl = truthy_value(options["ttl"]?) || retention_ttl(options["retention"]?)

          cache_options = Payload.new
          truthy_value(options["mode"]?).try { |mode| cache_options["mode"] = mode }
          cache_options["ttl"] = JSON::Any.new(render_cache_lifetime(ttl)) if ttl
          cache_options
        end

        private def render_cache_lifetime(ttl : JSON::Any) : String
          case raw = ttl.raw
          when String, Int64, Float64 then Protocol::CacheLifetime.render(raw)
          else                             ttl.to_json
          end
        end

        private def retention_ttl(retention : JSON::Any?) : JSON::Any?
          retention = truthy_value(retention)
          return unless retention

          CrystalLLM.logger.warn do
            "with_caching retention: is deprecated; OpenAI replaced prompt_cache_retention " \
            "with prompt_cache_options. Use ttl: instead."
          end
          retention
        end

        private def prompt_cache_options(caching : Caching) : Payload
          options = caching.is_a?(Hash) ? caching : Payload.new
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError.new("Chat Completions prompt caching accepts :key, :ttl, and :mode, " \
                                  "got #{format_cache_option_keys(unsupported)}")
        end

        private def cache_option_names : Array(String)?
          PROMPT_CACHE_OPTIONS
        end

        private def format_cache_option_keys(keys : Array(String)) : String
          keys.join(", ") { |key| ":#{key}" }
        end

        private def render_messages(messages : Array(Message), *, caching : Caching = nil) : Array(Payload)
          messages_for_provider(messages)
            .chunk_while { |previous, current| current.tool_result? && (previous.tool_result? || carrier?(previous)) }
            .flat_map { |group| render_message_group(group, caching: caching) }
            .to_a
        end

        # An assistant turn's tool results must stay consecutive, so the
        # attachment carriers of a round follow the whole run.
        private def render_message_group(group : Array(Message), *, caching : Caching = nil) : Array(Payload)
          formatted = group.compact_map do |msg|
            next if attachments_only_assistant_message?(msg)

            render_message(msg.role == "assistant" ? msg.with_attachments([] of Attachment) : msg, caching: caching)
          end
          carriers = group.select { |msg| carrier?(msg) }.map do |msg|
            msg.tool_result? ? tool_attachment_message(msg) : assistant_attachment_message(msg)
          end

          formatted + carriers
        end

        private def carrier?(msg : Message) : Bool
          (msg.tool_result? || msg.role == "assistant") && !msg.attachments.empty?
        end

        private def attachments_only_assistant_message?(msg : Message) : Bool
          msg.role == "assistant" && !msg.attachments.empty? && !msg.tool_call? && msg.thinking.nil? &&
            msg.content.to_s.empty?
        end

        private def render_message(msg : Message, *, caching : Caching = nil) : Payload
          compact(json(
            role: render_role(msg.role),
            content: render_message_content(msg, caching: caching),
            tool_calls: render_tool_calls(msg.tool_calls),
            tool_call_id: msg.provider_call_id
          )).merge(render_thinking(msg))
        end

        # Chat Completions tool messages are text-only on the wire, so tool
        # attachments ride a user message spliced in after the results.
        private def tool_attachment_message(msg : Message) : Payload
          attachment_message("Attachments from tool call #{msg.provider_call_id}:", msg.attachments)
        end

        # Assistant messages take only text, so a replayed turn's attachments
        # ride a user message after it, as on Responses.
        private def assistant_attachment_message(msg : Message) : Payload
          attachment_message("Attachments from the assistant:", msg.attachments)
        end

        private def attachment_message(label : String, attachments : Array(Attachment)) : Payload
          parts = [JSON::Any.new(Media.render_text(label))]
          rendered = render_content(nil, attachments)
          parts.concat(rendered) if rendered.is_a?(Array)
          json(role: "user", content: parts)
        end

        private def messages_for_provider(messages : Array(Message)) : Array(Message)
          system_messages, other_messages = messages.partition { |msg| msg.role == "system" }
          system_messages + other_messages
        end

        private def render_message_content(msg : Message, *, caching : Caching = nil) : Media::Content
          content = render_content(msg.content, msg.tool_result? ? [] of Attachment : msg.attachments)
          return "" if content.nil? && thinking_only_assistant_message?(msg)
          return inject_cache_breakpoint(content) if caching != false && msg.cache_until_here? && openai_prompt_caching?

          content
        end

        private def inject_cache_breakpoint(content : Media::Content) : Media::Content
          parts = cache_breakpoint_parts(content)
          last = parts.try(&.last?).try(&.as_h?)
          return content unless parts && last

          parts[-1] = JSON::Any.new(last.merge(json(prompt_cache_breakpoint: {mode: "explicit"})))
          parts
        end

        private def cache_breakpoint_parts(content : Media::Content) : Array(JSON::Any)?
          case content
          when Array  then content.dup
          when String then content.empty? ? nil : [JSON::Any.new(Media.render_text(content))]
          end
        end

        private def thinking_only_assistant_message?(msg : Message) : Bool
          msg.role == "assistant" && !msg.thinking.nil? && !msg.tool_call?
        end

        private def render_role(role : String) : String
          case role
          when "system"
            @config.openai_use_system_role ? "system" : "developer"
          else
            role
          end
        end

        private def resolve_effort(thinking : Thinking::Config?) : String?
          thinking.try(&.effort)
        end

        private def provider_file_references? : Bool
          @provider.slug == "openai"
        end

        private def default_large_file_upload_threshold : Float64
          OPENAI_INLINE_FILE_LIMIT.to_f64
        end

        private def provider_file_attachable?(attachment : Attachment) : Bool
          attachment.pdf?
        end

        private def provider_file_upload_options(attachment : Attachment) : Payload
          json(purpose: "user_data")
        end

        private def render_thinking(msg : Message) : Payload
          payload = Payload.new
          return payload unless msg.role == "assistant"

          thinking = msg.thinking
          return payload unless thinking

          if text = thinking.text
            payload["reasoning"] = JSON::Any.new(text)
            payload["reasoning_content"] = JSON::Any.new(text)
          end
          thinking.signature.try { |signature| payload["reasoning_signature"] = JSON::Any.new(signature) }
          payload
        end

        private def parse_thinking_text(message_data : Hash(String, JSON::Any)) : String?
          candidate = truthy_value(message_data["reasoning_content"]?) || truthy_value(message_data["reasoning"]?) ||
                      message_data["thinking"]?
          candidate.try(&.as_s?)
        end

        private def parse_thinking_signature(message_data : Hash(String, JSON::Any)) : String?
          candidate = truthy_value(message_data["reasoning_signature"]?) || message_data["signature"]?
          candidate.try(&.as_s?)
        end

        # Returns the answer, the thinking, and the number of characters the
        # think block took from the start of the content.
        private def parse_think_tags(content : String?, thinking_text : String?) : {String?, String?, Int32}
          return {content, thinking_text, 0} unless split_think_tags? && thinking_text.nil?
          return {content, nil, 0} unless content && !content.empty?

          ThinkTags.split(content)
        end

        # Annotation indices count from the start of the content the server
        # sent, before the think block was removed.
        private def offset_citations(citations : Array(Citation), offset : Int32) : Array(Citation)
          return citations if offset.zero?

          citations.map do |citation|
            first = citation.start_index
            last = citation.end_index
            next citation unless first && last

            start_index = first - offset
            end_index = start_index >= 0 ? last - offset : nil
            Citation.new(url: citation.url, title: citation.title, cited_text: citation.cited_text,
              text: citation.text, start_index: end_index && start_index, end_index: end_index,
              source_id: citation.source_id, source_index: citation.source_index,
              start_page: citation.start_page, end_page: citation.end_page)
          end
        end

        private def split_think_tags? : Bool
          @config.split_think_tags
        end

        private def parse_raw_reasoning(message_data : Hash(String, JSON::Any)) : JSON::Any?
          nil
        end

        # Returns the text and the thinking of a content that is a String or
        # an Array of blocks.
        private def parse_content_and_thinking(content : JSON::Any?) : {String?, String?}
          blocks = content.try(&.as_a?)
          return {content.try(&.as_s?), nil} unless blocks

          text = parse_text_from_blocks(blocks)
          thinking = parse_thinking_from_blocks(blocks)

          {text.empty? ? nil : text, thinking.empty? ? nil : thinking}
        end

        private def parse_text_from_blocks(blocks : Array(JSON::Any)) : String
          blocks.compact_map do |block|
            fields = block.as_h?
            fields["text"]?.try(&.as_s?) if fields && fields["type"]?.try(&.as_s?) == "text"
          end.join
        end

        private def parse_thinking_from_blocks(blocks : Array(JSON::Any)) : String
          blocks.compact_map do |block|
            fields = block.as_h?
            next unless fields && fields["type"]?.try(&.as_s?) == "thinking"

            parse_thinking_text_from_block(fields)
          end.join
        end

        private def parse_thinking_text_from_block(block : Hash(String, JSON::Any)) : String?
          thinking_block = block["thinking"]?
          if text = thinking_block.try(&.as_s?)
            return text
          end

          if items = thinking_block.try(&.as_a?)
            return items.compact_map do |item|
              fields = item.as_h?
              Support::JSONValue.string?(fields["text"]?) if fields && fields["type"]?.try(&.as_s?) == "text"
            end.join
          end

          block["text"]?.try(&.as_s?)
        end

        # Ruby's `value || other` over wire data: *value* unless it is
        # missing, JSON null, or false.
        private def truthy_value(value : JSON::Any?) : JSON::Any?
          value if Support::JSONValue.truthy?(value)
        end

        # Ruby's `Array(value)` over wire data.
        private def json_list(value : JSON::Any?) : Array(JSON::Any)
          return [] of JSON::Any if value.nil? || value.raw.nil?

          value.as_a? || [value]
        end

        private def token_count(value : JSON::Any) : Int64
          Support::JSONValue.integer?(value) || 0_i64
        end
      end
    end
  end
end
