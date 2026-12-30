# ported from lib/ruby_llm/protocols/converse/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Chat methods for Bedrock Converse API.
      #
      # Divergences from ruby_llm:
      # - Finish reasons and tool choices are Strings, and rendered blocks
      #   have String keys.
      # - ruby_llm's `module_function` makes every helper callable on the
      #   module. The helpers that need no protocol (`foundation_model_id`,
      #   `parse_citation`, the usage readers, and the server-tool
      #   predicates) are also class methods of the module, which the
      #   streaming code and the provider call.
      module Chat
        FINISH_REASONS = {
          "end_turn" => "stop", "stop_sequence" => "stop", "max_tokens" => "max_tokens",
          "model_context_window_exceeded" => "max_tokens", "tool_use" => "tool_calls",
          "guardrail_intervened" => "content_filter", "content_filtered" => "content_filter",
        }

        BEDROCK_INLINE_DOCUMENT_LIMIT = 4_500_000
        PROMPT_CACHE_OPTIONS          = %w[ttl]
        # Bedrock accepts at most four cache points in one request, and
        # Converse takes them only for Claude and Nova models; Nova takes
        # none in toolConfig.tools. See "Supported models, Regions, and
        # explicit caching limits" in
        # https://docs.aws.amazon.com/bedrock/latest/userguide/prompt-caching.html
        MAX_CACHE_POINTS        = 4
        CACHE_POINT_MODELS      = %w[anthropic. amazon.nova]
        TOOL_CACHE_POINT_MODELS = %w[anthropic.]
        # Converse refuses searchResult blocks from every model but Claude, so
        # an application inference profile, which doesn't name its model,
        # gets text.
        SEARCH_RESULT_MODELS = %w[anthropic.]
        # Bedrock forwards an S3 source to other models untranslated, and
        # Claude rejects it.
        S3_SOURCE_MODELS        = %w[amazon.nova]
        OFFICE_DOCUMENT_FORMATS = %w[doc docx xls xlsx]
        CACHE_LIFETIME_UNITS    = {"s" => 1_i64, "m" => 60_i64, "h" => 3600_i64}
        COUNT_TOKENS_KEYS       = %w[messages system toolConfig additionalModelRequestFields]

        @used_document_names : Hash(String, Int32) = {} of String => Int32

        def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        def normalize_finish_reason(reason : JSON::Any | String | Nil) : String?
          text = reason.is_a?(JSON::Any) ? Support::JSONValue.string?(reason) : reason
          return nil if text.nil?

          finish_reasons.fetch(text) { text.downcase }
        end

        def completion_url : String
          "/model/#{escape_model_id(request_model.id)}/converse"
        end

        # Application inference profile ARNs contain '/', but Bedrock expects
        # the model id to remain one path segment.
        def escape_model_id(model_id : String?) : String
          model_id.to_s.gsub('/', "%2F")
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          tool_prefs ||= Payload.new
          max_output_tokens ||= model.max_output_tokens
          @used_document_names = {} of String => Int32
          system_messages, chat_messages = messages.partition { |msg| msg.role == "system" }
          prompt_cache_options(caching)
          payload = Payload{
            "messages" => JSON::Any.new(render_messages(chat_messages, caching: caching, citations: citations,
              search_results: search_results?(model), tool_text: tools.empty?)),
          }

          system_blocks = render_system(system_messages, caching: caching)
          payload["system"] = JSON::Any.new(system_blocks) unless system_blocks.empty?

          payload["inferenceConfig"] = JSON::Any.new(render_inference_config(model, temperature, max_output_tokens))

          if tool_config = render_tool_config(tools, tool_prefs)
            payload["toolConfig"] = JSON::Any.new(tool_config)
          end

          additional_fields = render_additional_model_request_fields(thinking, model, max_output_tokens)
          additional_fields = bind_thinking(additional_fields, model)
          payload["additionalModelRequestFields"] = JSON::Any.new(additional_fields) if additional_fields

          if output_config = build_output_config(schema)
            payload["outputConfig"] = JSON::Any.new(output_config)
          end

          add_automatic_cache_points(payload, model, caching)
          payload
        end

        def count_tokens_url : String
          "/model/#{escape_model_id(request_model.id)}/count-tokens"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          request = render_payload(
            messages,
            tools: tools,
            tool_prefs: tool_prefs,
            temperature: nil,
            model: model,
            schema: schema,
            thinking: thinking,
            citations: citations,
            caching: caching
          ).select(COUNT_TOKENS_KEYS)

          json(input: {converse: request})
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body["inputTokens"].as_i64
        end

        private def provider_file_references? : Bool
          S3_SOURCE_MODELS.any? { |prefix| Chat.foundation_model_id(@model.try(&.id)).starts_with?(prefix) }
        end

        private def default_large_file_upload_threshold : Float64
          BEDROCK_INLINE_DOCUMENT_LIMIT.to_f64
        end

        private def provider_file_attachable?(attachment : Attachment) : Bool
          (attachment.pdf? || attachment.document? || attachment.text?) &&
            Media.supported_document_format?(attachment)
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          content_blocks = Support::JSONValue.dig?(data, "output", "message", "content").try(&.as_a?) || [] of JSON::Any
          usage = Support::JSONValue.dig?(data, "usage").try(&.as_h?) || {} of String => JSON::Any
          thinking_text, thinking_signature = parse_thinking(content_blocks)
          text_content, citations = parse_text_and_citations(content_blocks)

          Message.new(
            role: "assistant",
            content: text_content,
            citations: citations,
            thinking: Thinking.build(text: thinking_text, signature: thinking_signature),
            raw_reasoning: parse_thinking_blocks(content_blocks),
            tool_calls: parse_tool_calls(content_blocks),
            server_tool_calls: parse_server_tool_calls(content_blocks),
            input_tokens: Chat.input_tokens(usage),
            output_tokens: Support::JSONValue.integer?(usage["outputTokens"]?),
            cache_read_tokens: Support::JSONValue.integer?(usage["cacheReadInputTokens"]?),
            cache_write_tokens: Support::JSONValue.integer?(usage["cacheWriteInputTokens"]?),
            cache_write_tokens_by_ttl: Chat.cache_write_by_ttl(usage),
            thinking_tokens: Chat.reasoning_tokens(usage),
            finish_reason: normalize_finish_reason(Support::JSONValue.dig?(data, "stopReason")),
            model: Support::JSONValue.string?(Support::JSONValue.dig?(data, "modelId")) || @model.try(&.id),
            raw: raw
          )
        end

        # AWS Bedrock reports inputTokens as already non-cached;
        # cacheReadInputTokens and cacheWriteInputTokens are separate
        # buckets, not folded into inputTokens. Subtracting them (as
        # inclusive providers require) understates input and floors to zero
        # on cache hits. See
        # https://docs.aws.amazon.com/bedrock/latest/userguide/prompt-caching.html
        def self.input_tokens(usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(usage["inputTokens"]?)
        end

        def self.reasoning_tokens(usage : Hash(String, JSON::Any)) : Int64?
          Support::JSONValue.integer?(usage["reasoningTokens"]?) ||
            Support::JSONValue.integer?(Support::JSONValue.dig?(usage, "outputTokensDetails", "reasoningTokens"))
        end

        def self.cache_write_by_ttl(usage : Hash(String, JSON::Any)) : Hash(String, Int64)?
          details = usage["cacheDetails"]?.try(&.as_a?)
          return unless details

          details.each_with_object(Hash(String, Int64).new(0_i64)) do |detail, counts|
            ttl = Support::JSONValue.string?(Support::JSONValue.dig?(detail, "ttl"))
            next unless ttl

            counts[ttl] += Support::JSONValue.integer?(Support::JSONValue.dig?(detail, "inputTokens")) || 0_i64
          end
        end

        # Converse refuses toolUse and toolResult blocks in a request without
        # a toolConfig, and has no tool choice of none, so a request that
        # declares no tools, such as a summary of a chat that called them,
        # gets its tool rounds as text (*tool_text*).
        def render_messages(messages : Array(Message), *, caching : Caching = nil, citations : Bool = false,
                            search_results : Bool = false, tool_text : Bool = false) : Array(JSON::Any)
          rendered = [] of JSON::Any
          tool_result_blocks = [] of JSON::Any
          assistant_attachments = [] of JSON::Any
          dropped_assistant = false
          calls = {} of ToolCall::Collection::Key => ToolCall

          messages.each do |msg|
            calls.merge!(msg.tool_calls.to_h)
            if msg.tool_result?
              call = tool_text ? calls[msg.tool_call_id]? : nil
              tool_result_blocks.concat(render_tool_result_blocks(msg, caching: caching, citations: citations,
                search_results: search_results, tool_text: tool_text, call: call))
              next
            end

            tool_result_blocks.concat(assistant_attachments)
            assistant_attachments = render_assistant_attachments(msg, citations: citations)
            message = render_non_tool_message(msg, caching: caching, citations: citations, tool_text: tool_text)
            if message && joins_tool_results?(message, tool_result_blocks)
              tool_result_blocks.concat(message["content"].as_a)
              next
            end

            flush_user_blocks(rendered, tool_result_blocks, merge: dropped_assistant)
            dropped_assistant = apply_rendered_message(rendered, msg, message, merge: dropped_assistant)
          end

          tool_result_blocks.concat(assistant_attachments)
          flush_user_blocks(rendered, tool_result_blocks, merge: dropped_assistant)
          rendered
        end

        def flush_user_blocks(rendered : Array(JSON::Any), blocks : Array(JSON::Any), *, merge : Bool = false) : Nil
          return if blocks.empty?

          append_rendered_message(rendered, json(role: "user", content: blocks.dup), merge: merge)
          blocks.clear
        end

        # Returns whether an assistant message was left out just before the
        # next one, so the user messages around it become one.
        def apply_rendered_message(rendered : Array(JSON::Any), msg : Message, message : Payload?, *,
                                   merge : Bool = false) : Bool
          return msg.role == "assistant" || merge unless message

          append_rendered_message(rendered, message, merge: merge)
          false
        end

        def append_rendered_message(rendered : Array(JSON::Any), message : Payload, *, merge : Bool = false) : Nil
          last = rendered.last?.try(&.as_h)
          if merge && last && last["role"] == message["role"]
            last["content"].as_a.concat(message["content"].as_a)
          else
            rendered << JSON::Any.new(message)
          end
        end

        # Only user messages take images and documents, so a replayed turn's
        # attachments ride the user message after it, behind any tool results.
        def render_assistant_attachments(msg : Message, *, citations : Bool = false) : Array(JSON::Any)
          return [] of JSON::Any unless msg.role == "assistant" && !msg.attachments.empty?

          [JSON::Any.new(json(text: "Attachments from the assistant:"))] +
            Media.render_content(nil, msg.attachments, used_document_names: @used_document_names, citations: citations)
        end

        def joins_tool_results?(message : Payload?, tool_result_blocks : Array(JSON::Any)) : Bool
          !message.nil? && Support::JSONValue.string?(message["role"]?) == "user" && !tool_result_blocks.empty?
        end

        def render_non_tool_message(msg : Message, *, caching : Caching = nil, citations : Bool = false,
                                    tool_text : Bool = false) : Payload?
          msg = msg.with_attachments([] of Attachment) if msg.role == "assistant"
          content = render_message_content(msg, caching: caching, citations: citations, tool_text: tool_text)
          return nil if content.empty?

          json(role: render_role(msg.role), content: content)
        end

        def render_message_content(msg : Message, *, caching : Caching = nil, citations : Bool = false,
                                   tool_text : Bool = false) : Array(JSON::Any)
          blocks = render_structured_message_content(msg, citations: citations)

          if msg.tool_call?
            msg.tool_calls.each do |tool_call|
              if tool_text
                blocks << JSON::Any.new(tool_call_text_block(tool_call))
                next
              end

              blocks << json_value({
                toolUse: {
                  toolUseId: tool_call.provider_call_id,
                  name:      tool_call.name,
                  input:     tool_call.arguments,
                },
              })
            end
          end
          blocks << JSON::Any.new(converse_cache_block_for(caching, ttl: msg.cache_ttl)) if cache_boundary?(msg, caching: caching)

          blocks
        end

        def tool_call_text_block(tool_call : ToolCall) : Payload
          json(text: "Called the #{tool_call.name} tool with #{tool_call.arguments.to_json}")
        end

        def render_structured_message_content(msg : Message, *, citations : Bool = false) : Array(JSON::Any)
          blocks = msg.role == "assistant" ? render_thinking_blocks(msg) : [] of JSON::Any

          blocks.concat(
            Media.render_content(replayed_text(msg), msg.attachments, used_document_names: @used_document_names,
              citations: citations)
          )

          blocks
        end

        # A turn can hold blank text, which Claude writes but Bedrock refuses.
        def replayed_text(msg : Message) : String?
          msg.content unless msg.content.to_s.strip.empty? && msg.role == "assistant"
        end

        # Reasoning rebuilt from thinking text goes back only to the
        # provider that produced it: Claude refuses another provider's
        # signature, and a block without one.
        def render_thinking_blocks(msg : Message) : Array(JSON::Any)
          blocks = msg.raw_reasoning.try(&.as_h?).try(&.["converse"]?)
          if blocks && Support::JSONValue.truthy?(blocks)
            copy = Support::Utils.deep_dup(blocks)
            return copy.as_a? || [copy]
          end
          thinking = msg.thinking
          return [] of JSON::Any unless thinking && producer_slug(msg) == @provider.slug

          [render_thinking_block(thinking)].compact
        end

        def render_tool_result_blocks(msg : Message, *, caching : Caching = nil, citations : Bool = false,
                                      search_results : Bool = false, tool_text : Bool = false,
                                      call : ToolCall? = nil) : Array(JSON::Any)
          blocks = if tool_text
                     render_tool_result_text(msg, call, citations: citations)
                   else
                     [JSON::Any.new(render_tool_result_block(msg, citations: citations, search_results: search_results))]
                   end
          blocks << JSON::Any.new(converse_cache_block_for(caching, ttl: msg.cache_ttl)) if cache_boundary?(msg, caching: caching)
          blocks
        end

        def render_tool_result_block(msg : Message, *, citations : Bool = false, search_results : Bool = false) : Payload
          json(
            toolResult: {
              toolUseId: msg.provider_call_id,
              content:   render_tool_result_content(msg, citations: citations, search_results: search_results),
            }
          )
        end

        def render_tool_result_text(msg : Message, call : ToolCall?, *, citations : Bool = false) : Array(JSON::Any)
          label = call ? "The #{call.name} tool returned:" : "The tool returned:"
          blocks = render_tool_result_content(msg, citations: citations)
          first = blocks.first
          rest = blocks[1..]
          if text = first.as_h?.try(&.["text"]?)
            return [JSON::Any.new(json(text: "#{label}\n#{text.as_s? || text.to_json}"))] + rest
          end

          [JSON::Any.new(json(text: label)), first] + rest
        end

        def render_tool_result_content(msg : Message, *, citations : Bool = false,
                                       search_results : Bool = false) : Array(JSON::Any)
          results = search_results ? SearchResults.from_content(msg.content) : nil
          return results.results.map { |result| JSON::Any.new(search_result_block(result)) } if results

          content = msg.content
          content = nil if content && content.strip.empty?
          blocks = Media.render_content(content, msg.attachments, used_document_names: @used_document_names,
            citations: citations)
          blocks.empty? ? [JSON::Any.new(text_tool_result_block(nil))] : blocks
        end

        def search_result_block(result : Hash(String, JSON::Any)) : Payload
          source = [result["source_id"]?, result["url"]?, result["title"]?].find { |value| Support::JSONValue.truthy?(value) }
          json(
            searchResult: {
              source:    source,
              title:     result["title"]?,
              content:   [{text: result["text"]?}],
              citations: {enabled: true},
            }
          )
        end

        def text_tool_result_block(text : String?) : Payload
          text = text.to_s
          text = "(no output)" if text.empty?
          json(text: text)
        end

        def render_role(role : String) : String
          role == "assistant" ? "assistant" : "user"
        end

        def render_system(messages : Array(Message), *, caching : Caching = nil) : Array(JSON::Any)
          messages.flat_map do |msg|
            blocks = Media.render_content(msg.content, msg.attachments, used_document_names: @used_document_names)
            cache_boundary?(msg, caching: caching) ? blocks + [JSON::Any.new(converse_cache_block_for(caching, ttl: msg.cache_ttl))] : blocks
          end
        end

        def cache_boundary?(message : Message, *, caching : Caching = nil) : Bool
          caching != false && message.cache_until_here?
        end

        # Bedrock's own caching of Claude and Nova prompts is best effort,
        # so with caching on CrystalLLM places explicit points: at the end of
        # the conversation, so the next tool round or question can read what
        # was sent so far; after the system prompt (or the tools without
        # one), which stays cached when a later message changes; and after
        # the previous assistant message, because Bedrock looks for an
        # earlier cache entry only about 20 content blocks back from each
        # point, and a round of parallel tool calls can be longer than that.
        # Points the messages already mark count toward the limit of four,
        # and an automatic point never puts a shorter lifetime before a
        # longer one, which Bedrock refuses.
        def add_automatic_cache_points(payload : Payload, model : Model?, caching : Caching) : Nil
          return unless caching && automatic_cache_points?(model)

          budget = MAX_CACHE_POINTS - cache_points(payload).size
          automatic_cache_targets(payload, model).each do |blocks|
            index = automatic_cache_point_index(blocks)
            next unless index
            break if budget <= 0

            blocks.insert(index, JSON::Any.new(converse_cache_block_for(caching)))
            unless cache_lifetimes_descend?(payload)
              blocks.delete_at(index)
              next
            end

            budget -= 1
          end
        end

        # Claude refuses a cache point right after an Office document, so
        # the point goes after the last block that takes one.
        def automatic_cache_point_index(blocks : Array(JSON::Any)) : Int32?
          last = blocks.rindex { |block| !office_document?(block) }
          last + 1 if last && !cache_point?(blocks[last])
        end

        def office_document?(block : JSON::Any) : Bool
          format = Support::JSONValue.string?(Support::JSONValue.dig?(block, "document", "format"))
          OFFICE_DOCUMENT_FORMATS.includes?(format)
        end

        def search_results?(model : Model?) : Bool
          model_id = Chat.foundation_model_id(model.try(&.id))
          SEARCH_RESULT_MODELS.any? { |prefix| model_id.starts_with?(prefix) }
        end

        def automatic_cache_points?(model : Model?) : Bool
          model_id = Chat.foundation_model_id(model.try(&.id))
          # An application inference profile ARN does not name its model.
          CACHE_POINT_MODELS.any? { |prefix| model_id.starts_with?(prefix) } || !model_id.includes?('.')
        end

        def automatic_cache_targets(payload : Payload, model : Model?) : Array(Array(JSON::Any))
          messages = payload["messages"].as_a
          earlier_answer = messages[0...-1].reverse.find do |message|
            Support::JSONValue.string?(Support::JSONValue.dig?(message, "role")) == "assistant"
          end

          [
            messages.last?.try { |message| Support::JSONValue.dig?(message, "content").try(&.as_a?) },
            stable_prefix_blocks(payload, model),
            earlier_answer.try { |message| Support::JSONValue.dig?(message, "content").try(&.as_a?) },
          ].compact
        end

        def stable_prefix_blocks(payload : Payload, model : Model?) : Array(JSON::Any)?
          if system = payload["system"]?.try(&.as_a?)
            return system
          end

          tools = Support::JSONValue.dig?(payload, "toolConfig", "tools").try(&.as_a?)
          model_id = Chat.foundation_model_id(model.try(&.id))
          tools if tools && TOOL_CACHE_POINT_MODELS.any? { |prefix| model_id.starts_with?(prefix) }
        end

        # In the order Bedrock reads them: tools, system, then messages.
        def cache_points(payload : Payload) : Array(JSON::Any)
          blocks = json_list(Support::JSONValue.dig?(payload, "toolConfig", "tools")) + json_list(payload["system"]?) +
                   json_list(payload["messages"]?).flat_map { |message| json_list(Support::JSONValue.dig?(message, "content")) }
          blocks.select { |block| cache_point?(block) }
        end

        def cache_lifetimes_descend?(payload : Payload) : Bool
          lifetimes = cache_points(payload).map { |block| cache_lifetime(block["cachePoint"]?) }
          (0...lifetimes.size - 1).all? { |index| lifetimes[index] >= lifetimes[index + 1] }
        end

        def cache_lifetime(point : JSON::Any?) : Int64
          ttl = point.try(&.as_h?).try(&.["ttl"]?)
          text = ttl.try { |value| value.as_s? || value.to_json } || ""
          match = text.match(/\A(\d+)([smh])\z/)
          match ? match[1].to_i64 * CACHE_LIFETIME_UNITS[match[2]] : 300_i64
        end

        def cache_point?(block : JSON::Any) : Bool
          block.as_h?.try(&.has_key?("cachePoint")) || false
        end

        def converse_cache_block_for(caching : Caching, *, ttl : Message::CacheTTL? = nil) : Payload
          options = prompt_cache_options(caching)
          point = json(type: "default")
          if ttl
            point["ttl"] = JSON::Any.new(Protocol::CacheLifetime.render(ttl))
          elsif lifetime = render_cache_lifetime(options["ttl"]?)
            point["ttl"] = JSON::Any.new(lifetime)
          end
          json(cachePoint: point)
        end

        def prompt_cache_options(caching : Caching) : Payload
          return Payload.new unless caching

          options = caching.is_a?(Hash) ? caching : Payload.new
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError.new(
            "Bedrock Converse prompt caching accepts :ttl, got #{format_cache_option_keys(unsupported)}")
        end

        private def cache_option_names : Array(String)?
          PROMPT_CACHE_OPTIONS
        end

        def format_cache_option_keys(keys : Array(String)) : String
          keys.join(", ") { |key| ":#{key}" }
        end

        def render_inference_config(model : Model?, temperature : Float64?, max_output_tokens : Int64? = nil) : Payload
          config = Payload.new
          config["temperature"] = JSON::Any.new(temperature) unless temperature.nil?
          config["maxTokens"] = JSON::Any.new(max_output_tokens) unless max_output_tokens.nil?
          config
        end

        def render_tool_config(tools : ToolSet, tool_prefs : Payload?) : Payload?
          return nil if tools.empty?

          config = Payload{"tools" => JSON::Any.new(tools.values.map { |tool| JSON::Any.new(render_tool(tool)) })}

          choice = tool_prefs.try(&.["choice"]?)
          return config if choice.nil? || choice.raw.nil?

          config.merge({"toolChoice" => JSON::Any.new(render_tool_choice(Support::JSONValue.string?(choice).to_s))})
        end

        def render_tool_choice(choice : String) : Payload
          case choice
          when "auto"
            json(auto: Payload.new)
          when "none"
            raise ArgumentError.new("Bedrock Converse has no tool choice of none; remove the tools from this request")
          when "required"
            json(any: Payload.new)
          else
            json(tool: {name: choice})
          end
        end

        def render_tool(tool : Tool) : Payload
          input_schema = tool.parameters_schema ||
                         Tool::SchemaDefinition.from_parameters(tool.declared_parameters).try(&.json_schema)

          tool_spec = json(
            toolSpec: {
              name:        tool.name,
              description: tool.description,
              inputSchema: {
                json: input_schema || default_input_schema,
              },
            }
          )

          return tool_spec if tool.provider_options.empty?

          Support::Utils.deep_merge(tool_spec, tool.provider_options)
        end

        def render_additional_model_request_fields(thinking : Thinking::Config?, model : Model?,
                                                   max_output_tokens : Int64? = nil) : Payload?
          fields = Payload.new

          reasoning_fields = Reasoning.render_reasoning_fields(thinking, model, max_output_tokens)
          fields = Support::Utils.deep_merge(fields, reasoning_fields) if reasoning_fields

          fields.empty? ? nil : fields
        end

        # Bound from the first request, as on the Anthropic API, so the
        # thinking setting never changes mid-conversation.
        def bind_thinking(fields : Payload?, model : Model?) : Payload?
          return fields unless Anthropic::BlockBinding.binds?(Chat.foundation_model_id(model.try(&.id)))
          return fields if fields.try(&.has_key?("reasoning_config"))

          bound = Anthropic::BlockBinding.apply(fields.try(&.["thinking"]?).try(&.as_h?))
          return fields unless bound

          (fields || Payload.new).merge({
            "thinking"       => JSON::Any.new(bound),
            "anthropic_beta" => Support::JSONValue.from([Anthropic::BlockBinding::BETA]),
          })
        end

        def build_output_config(schema : Payload?) : Payload?
          return nil unless schema

          cleaned = Support::Utils.deep_dup(schema["schema"]? || JSON::Any.new(nil))
          cleaned.as_h?.try(&.delete("strict"))

          json(
            textFormat: {
              type:      "json_schema",
              structure: {
                jsonSchema: {
                  schema: cleaned.to_json,
                  name:   schema["name"]?,
                },
              },
            }
          )
        end

        # Inference profile and foundation model ARNs name the model in their
        # last segment.
        def self.foundation_model_id(model_id : String?) : String
          prefixes = Converse::REGION_PREFIXES.join('|')
          model_id.to_s.rpartition('/').last.sub(/\A(?:#{prefixes})\./, "")
        end

        def foundation_model_id(model_id : String?) : String
          Chat.foundation_model_id(model_id)
        end

        def render_thinking_block(thinking : Thinking?) : JSON::Any?
          return nil unless thinking

          if text = thinking.text
            reasoning_text = Payload{"text" => JSON::Any.new(text)}
            thinking.signature.try { |signature| reasoning_text["signature"] = JSON::Any.new(signature) }
            json_value({reasoningContent: {reasoningText: reasoning_text}})
          elsif signature = thinking.signature
            json_value({reasoningContent: {redactedContent: signature}})
          end
        end

        def parse_text_and_citations(content_blocks : Array(JSON::Any)) : {String?, Array(Citation)}
          text = ""
          citations = [] of Citation

          content_blocks.each do |block|
            fields = block.as_h?
            next unless fields

            if block_text = fields["text"]?.try(&.as_s?)
              text += block_text
            elsif citations_content = fields["citationsContent"]?.try(&.as_h?)
              text = append_citations_content(citations_content, text, citations)
            end
          end

          {text.empty? ? nil : text, citations}
        end

        # A citationsContent block replaces the text block for a cited span:
        # the generated text lives in its content member, and each citation
        # points back at the source document or search result. Returns the
        # text with the span's text added.
        def append_citations_content(citations_content : Hash(String, JSON::Any), text : String,
                                     citations : Array(Citation)) : String
          block_text = Chat.joined_text(citations_content["content"]?)
          span_text = nil
          start_index = nil
          end_index = nil
          unless block_text.empty?
            span_text = block_text
            start_index = text.size.to_i64
            end_index = (text.size + block_text.size).to_i64
          end

          Converse.json_list(citations_content["citations"]?).each do |citation|
            citations << Chat.parse_citation(citation, text: span_text, start_index: start_index, end_index: end_index)
          end
          text + block_text
        end

        def self.parse_citation(data : JSON::Any, *, text : String? = nil, start_index : Int64? = nil,
                                end_index : Int64? = nil) : Citation
          fields = data.as_h? || {} of String => JSON::Any
          location = fields["location"]?.try(&.as_h?) || {} of String => JSON::Any
          page = location["documentPage"]?.try(&.as_h?) || {} of String => JSON::Any
          end_page = Support::JSONValue.integer?(page["end"]?)
          cited_text = joined_text(fields["sourceContent"]?)

          Citation.new(
            url: citation_url(fields, location),
            title: Support::JSONValue.string?(fields["title"]?),
            cited_text: cited_text.empty? ? nil : cited_text,
            text: text,
            start_index: start_index,
            end_index: end_index,
            source_id: Support::JSONValue.string?(fields["source"]?),
            source_index: citation_source_index(location),
            start_page: Support::JSONValue.integer?(page["start"]?),
            end_page: end_page.try { |value| value - 1 }
          )
        end

        def self.joined_text(parts : JSON::Any?) : String
          Converse.json_list(parts).compact_map { |part| part.as_h?.try(&.["text"]?).try(&.as_s?) }.join
        end

        # Search result citations carry the developer-provided source string.
        def self.citation_url(data : Hash(String, JSON::Any), location : Hash(String, JSON::Any)) : String?
          url = Support::JSONValue.string?(Support::JSONValue.dig?(location, "web", "url")) ||
                Support::JSONValue.string?(data["source"]?)
          url if url && url.matches?(/\Ahttps?:\/\//i)
        end

        def self.citation_source_index(location : Hash(String, JSON::Any)) : Int64?
          %w[documentChar documentPage documentChunk].each do |key|
            index = Support::JSONValue.integer?(Support::JSONValue.dig?(location, key, "documentIndex"))
            return index if index
          end

          Support::JSONValue.integer?(Support::JSONValue.dig?(location, "searchResultLocation", "searchResultIndex"))
        end

        def parse_thinking(content_blocks : Array(JSON::Any)) : {String?, String?}
          text = nil
          signature = nil

          content_blocks.each do |block|
            chunk_text, chunk_signature = parse_reasoning_content_block(block)
            text = (text || "") + chunk_text if chunk_text
            signature ||= chunk_signature
          end

          {text, signature}
        end

        def parse_thinking_blocks(content_blocks : Array(JSON::Any)) : JSON::Any?
          blocks = content_blocks.select { |block| block.as_h?.try(&.["reasoningContent"]?).try(&.as_h?) }
          json_value({"converse" => blocks}) unless blocks.empty?
        end

        def parse_reasoning_content_block(block : JSON::Any) : {String?, String?}
          reasoning_content = block.as_h?.try(&.["reasoningContent"]?).try(&.as_h?)
          return {nil, nil} unless reasoning_content

          reasoning_text = reasoning_content["reasoningText"]?.try(&.as_h?) || {} of String => JSON::Any
          text = reasoning_text["text"]?.try(&.as_s?)
          signature = reasoning_text["signature"]?.try(&.as_s?)
          signature ||= reasoning_content["redactedContent"]?.try(&.as_s?)
          {text, signature}
        end

        def parse_tool_calls(content_blocks : Array(JSON::Any)) : Hash(ToolCall::Collection::Key, ToolCall)?
          calls = content_blocks.compact_map do |block|
            tool_use = block.as_h?.try(&.["toolUse"]?).try(&.as_h?)
            next unless tool_use
            next if Chat.server_tool_use?(tool_use)

            input = tool_use["input"]?
            ToolCall.new(
              provider_call_id: Support::JSONValue.string?(tool_use["toolUseId"]?),
              name: Support::JSONValue.string?(tool_use["name"]?),
              arguments: input && Support::JSONValue.truthy?(input) ? input : {} of String => JSON::Any
            )
          end

          ToolCall.index(calls, by: "provider_call_id") unless calls.empty?
        end

        # Provider-executed tool steps come back with a distinguishing type,
        # such as server_tool_use; function calls carry no type or the plain
        # tool_use type.
        def self.server_tool_use?(tool_use : Hash(String, JSON::Any)) : Bool
          type = Support::JSONValue.presence(tool_use["type"]?)
          !type.nil? && Support::JSONValue.string?(type) != "tool_use"
        end

        def self.server_tool_result?(tool_result : Hash(String, JSON::Any)) : Bool
          type = Support::JSONValue.presence(tool_result["type"]?)
          !type.nil? && Support::JSONValue.string?(type) != "tool_result"
        end

        def parse_server_tool_calls(content_blocks : Array(JSON::Any)) : Array(ServerToolCall)
          content_blocks.compact_map do |block|
            fields = block.as_h?
            next unless fields

            tool_use = fields["toolUse"]?.try(&.as_h?)
            tool_result = fields["toolResult"]?.try(&.as_h?)

            if tool_use && Chat.server_tool_use?(tool_use)
              ServerToolCall.new(type: Support::JSONValue.string?(tool_use["type"]?).to_s,
                name: Support::JSONValue.string?(tool_use["name"]?), id: Support::JSONValue.string?(tool_use["toolUseId"]?),
                input: tool_use["input"]?, raw: block)
            elsif tool_result && Chat.server_tool_result?(tool_result)
              ServerToolCall.new(type: Support::JSONValue.string?(tool_result["type"]?).to_s,
                id: Support::JSONValue.string?(tool_result["toolUseId"]?), result: tool_result["content"]?, raw: block)
            end
          end
        end

        def default_input_schema : Payload
          {
            "type"       => JSON::Any.new("object"),
            "properties" => JSON::Any.new({} of String => JSON::Any),
            "required"   => JSON::Any.new([] of JSON::Any),
          }
        end

        private def render_cache_lifetime(ttl : JSON::Any?) : String?
          case raw = ttl.try(&.raw)
          when Nil, false             then nil
          when String, Int64, Float64 then Protocol::CacheLifetime.render(raw)
          else                             ttl.to_json
          end
        end

        private def json_list(value : JSON::Any?) : Array(JSON::Any)
          Converse.json_list(value)
        end
      end

      # Ruby's `Array(value)` for a JSON value.
      #
      # :nodoc:
      def self.json_list(value : JSON::Any?) : Array(JSON::Any)
        list = [] of JSON::Any
        return list if value.nil? || value.raw.nil?

        value.as_a? || list.push(value)
      end
    end
  end
end
