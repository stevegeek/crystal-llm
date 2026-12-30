# ported from lib/ruby_llm/protocols/anthropic/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Chat methods for the Anthropic API implementation.
      #
      # Divergences from ruby_llm:
      # - Finish reasons, tool choices, and thinking modes are Strings.
      # - A rendered message, a content block, and a block of a response are
      #   all `Hash(String, JSON::Any)`; ruby_llm renders with Symbol keys
      #   and reads responses with String keys, and looks a key up both ways
      #   (`block_value`) where a hook may have added parsed JSON.
      # - ruby_llm's `module_function` makes every helper callable on the
      #   module. Here they are methods of the protocol; `Chat.parse_citation`,
      #   `Chat.parse_web_sources`, and `Chat.parse_answer_text`, which need no
      #   protocol, are also class methods of the module.
      # - A turn's raw content that is not a list of blocks replays as it is.
      module Chat
        FINISH_REASONS = {
          "end_turn" => "stop", "stop_sequence" => "stop", "max_tokens" => "max_tokens",
          "model_context_window_exceeded" => "max_tokens", "tool_use" => "tool_calls", "refusal" => "content_filter",
          "schema_enforcement_failed" => "schema_enforcement_failed",
        }
        SCHEMA_ENFORCEMENT_FAILED = "schema_enforcement_failed"

        ANTHROPIC_INLINE_REQUEST_LIMIT = 24 * 1024 * 1024
        CACHE_CONTROL_TYPE             = "ephemeral"
        PROMPT_CACHE_OPTIONS           = %w[ttl]
        BETA_HEADER                    = "anthropic-beta"
        COMPACTION_BETA                = "compact-2026-01-12"
        COMPACTION_EDIT_TYPE           = "compact_20260112"
        COUNT_TOKENS_KEYS              = %w[model messages system tools tool_choice thinking]
        THINKING_BLOCK_TYPES           = %w[thinking redacted_thinking]
        PORTABLE_BLOCK_TYPES           = %w[text tool_use]
        PLAIN_BLOCK_TYPES              = PORTABLE_BLOCK_TYPES + THINKING_BLOCK_TYPES
        CONTAINER                      = "container"
        EFFORT_BUDGETS                 = {"low" => 1024_i64, "medium" => 40_000_i64, "high" => 63_999_i64}

        UNSUPPORTED_PARAMETER_MESSAGE = /\A(?<path>[a-z_]+(?:\.\w+)*): /
        PARAMETERS                    = {
          "temperature" => "temperature", "thinking" => "thinking", "output_config.effort" => "thinking",
        }
        REQUEST_FIELDS = %w[model messages system max_tokens tools tool_choice output_config]

        # Claude starts the message with the path of the field it rejected.
        # Fields CrystalLLM builds the request from are never reported, since
        # leaving them out cannot make the request valid.
        def parse_unsupported_parameter(response : Transport::Response) : String?
          message = parse_error(response)
          message = message.as_s? || message.to_json if message.is_a?(JSON::Any)
          path = message.to_s.match(UNSUPPORTED_PARAMETER_MESSAGE).try(&.["path"])
          return unless path
          return path if PARAMETERS.has_key?(path)

          field = path.split('.').first
          return field if PARAMETERS.has_key?(field)

          path unless REQUEST_FIELDS.includes?(field)
        end

        def wire_parameters : Hash(String, String)
          PARAMETERS
        end

        def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        # :nodoc:
        def native_tool_namespace?(namespace : String) : Bool
          Tools::CLIENT_TOOLSETS.has_key?(namespace)
        end

        def normalize_finish_reason(reason : JSON::Any | String | Nil) : String?
          text = reason.is_a?(JSON::Any) ? Support::JSONValue.string?(reason) : reason
          return nil if text.nil?

          finish_reasons.fetch(text) { text.downcase }
        end

        def completion_url : String
          "v1/messages"
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          warn_unsupported_citations(model) if citations && !model.supports?("citations")
          tool_prefs ||= Payload.new
          system_messages, chat_messages = separate_messages(messages)
          system_content = build_system_content(system_messages, caching: caching)

          payload = build_base_payload(chat_messages, model, stream, thinking, citations: citations,
            caching: caching, max_output_tokens: max_output_tokens)
          add_optional_fields(payload, system_content: system_content, tools: tools, tool_prefs: tool_prefs,
            temperature: temperature, schema: schema)
          payload["cache_control"] = JSON::Any.new(prompt_cache_control(caching)) if caching
          continued_container(chat_messages).try { |container| payload["container"] = container }
          payload
        end

        # A turn that paused, for a server tool or for the results of the
        # tool calls its code made, continues in the container it ran in.
        # The API rejects a continuation of paused code without it.
        def continued_container(messages : Array(Message)) : JSON::Any?
          index = messages.rindex { |message| message.role == "assistant" }
          return unless index

          blocks = messages[index].raw_content.try(&.as_a?)
          return unless blocks

          later = messages[(index + 1)..]
          return unless later.empty? || later.any?(&.tool_result?)

          container = blocks.reverse_each.find { |block| container_block?(block) }
          truthy_value(container.try(&.as_h["id"]?))
        end

        def own_block?(block : JSON::Any) : Bool
          thinking_block?(block) || container_block?(block)
        end

        def container_block?(block : JSON::Any) : Bool
          block_type(block) == CONTAINER
        end

        # The response names its container beside the content, and CrystalLLM
        # keeps it with the blocks it replays so the continuation finds it.
        def with_container(blocks : Array(JSON::Any), container : JSON::Any?) : Array(JSON::Any)
          fields = container.try(&.as_h?)
          return blocks unless fields

          blocks + [JSON::Any.new(fields.merge({"type" => JSON::Any.new(CONTAINER)}))]
        end

        def count_tokens_url : String
          "v1/messages/count_tokens"
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          payload = render_payload(
            messages,
            tools: tools,
            tool_prefs: tool_prefs,
            temperature: nil,
            model: model,
            schema: schema,
            thinking: thinking,
            citations: citations,
            caching: caching
          )
          payload = apply_code_tools(payload, tool_prefs.try(&.["code"]?))
          Tools.apply_tool_search(payload).select(COUNT_TOKENS_KEYS)
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body["input_tokens"].as_i64
        end

        def warn_unsupported_citations(model : Model) : Nil
          CrystalLLM.logger.warn do
            "#{model.id} does not support citations according to the model registry. " \
            "with_citations may have no effect."
          end
        end

        def separate_messages(messages : Array(Message)) : {Array(Message), Array(Message)}
          messages.partition { |msg| msg.role == "system" }
        end

        # Anthropic's `system` parameter accepts an array of text content
        # blocks (each optionally with cache_control); each system message
        # becomes its own block in the resulting array.
        def build_system_content(system_messages : Array(Message), *, caching : Caching = nil) : Array(JSON::Any)
          system_messages.flat_map do |msg|
            blocks = Media.render_content(msg.content, msg.attachments)
            cache_boundary?(msg, caching: caching) ? inject_cache_control(blocks, caching: caching, ttl: msg.cache_ttl) : blocks
          end
        end

        def build_base_payload(chat_messages : Array(Message), model : Model, stream : Bool,
                               thinking : Thinking::Config?, *, citations : Bool = false, caching : Caching = nil,
                               max_output_tokens : Int64? = nil) : Payload
          payload = json(
            model: model.id,
            messages: render_messages(chat_messages, thinking: thinking, citations: citations, caching: caching),
            stream: stream,
            max_tokens: max_output_tokens || model.max_output_tokens || DEFAULT_MAX_OUTPUT_TOKENS
          )

          add_thinking_fields(payload, thinking, model)
          bind_thinking(payload, model)

          payload
        end

        # The binding goes on every request, not only once thinking appears
        # in the history: a thinking setting that changes mid-conversation
        # invalidates the prompt cache.
        def bind_thinking(payload : Payload, model : Model) : Nil
          return unless thinking_block_binding? && BlockBinding.binds?(model.id)

          bound = BlockBinding.apply(payload["thinking"]?.try(&.as_h?))
          payload["thinking"] = JSON::Any.new(bound) if bound
        end

        # Hosts that don't take the binding's beta override this.
        def thinking_block_binding? : Bool
          true
        end

        def render_messages(messages : Array(Message), *, thinking : Thinking::Config? = nil,
                            citations : Bool = false, caching : Caching = nil) : Array(Payload)
          rendered = [] of Payload
          tool_result_blocks = [] of JSON::Any
          calls = {} of ToolCall::Collection::Key => ToolCall

          messages.each do |msg|
            calls.merge!(msg.tool_calls.to_h)
            if msg.tool_result?
              tool_result_blocks << JSON::Any.new(
                Tools.render_tool_result_block(msg, citations: citations, tool_call: calls[msg.tool_call_id]?,
                  background: background_tool_calls?))
              if cache_boundary?(msg, caching: caching)
                inject_cache_control(tool_result_blocks, caching: caching, ttl: msg.cache_ttl)
              end
              next
            end

            unless tool_result_blocks.empty?
              rendered << json(role: "user", content: tool_result_blocks)
              tool_result_blocks = [] of JSON::Any
            end

            formatted = render_message(msg, thinking: thinking, citations: citations, caching: caching)
            rendered << formatted unless empty_content?(formatted["content"]?)
          end

          rendered << json(role: "user", content: tool_result_blocks) unless tool_result_blocks.empty?
          results_before_text(rendered)
        end

        # The result of a background call can arrive after the person's
        # next messages, and the API reads consecutive user messages as one,
        # whose tool results must come first.
        def results_before_text(rendered : Array(Payload)) : Array(Payload)
          merged = [] of Payload
          rendered.each do |message|
            run = late_result?(message) ? user_run(merged) : 0
            if run.positive?
              earlier = merged.pop(run).flat_map { |previous| block_list(previous["content"]?) }
              merged << message.merge({"content" => JSON::Any.new(block_list(message["content"]?) + earlier)})
            else
              merged << message
            end
          end
          merged
        end

        def user_run(merged : Array(Payload)) : Int32
          merged.reverse_each.take_while { |previous| previous["role"]?.try(&.as_s?) == "user" }.size
        end

        def late_result?(message : Payload) : Bool
          message["role"]?.try(&.as_s?) == "user" && tool_results?(message)
        end

        def tool_results?(message : Payload) : Bool
          block_list(message["content"]?).any? { |block| block_type(block) == "tool_result" }
        end

        def add_optional_fields(payload : Payload, *, system_content : Array(JSON::Any), tools : ToolSet,
                                tool_prefs : Payload, temperature : Float64?, schema : Payload? = nil) : Nil
          unless tools.empty?
            payload["tools"] = JSON::Any.new(Tools.render_tools(tools))
            choice = Support::JSONValue.presence(tool_prefs["choice"]?)
            unless choice.nil? && Support::JSONValue.presence(tool_prefs["calls"]?).nil?
              Protocol::ToolNamespaces.validate_tool_choice(tools, Support::JSONValue.string?(choice))
              payload["tool_choice"] = Tools.build_tool_choice(tool_prefs)
            end
          end
          payload["system"] = JSON::Any.new(system_content) unless system_content.empty?
          payload["temperature"] = JSON::Any.new(temperature) unless temperature.nil?
          merge_output_config(payload, build_output_config(schema)) if schema
        end

        def apply_end_user(payload : Payload, identifier : String) : Payload
          Support::Utils.deep_merge(payload, json(metadata: {user_id: identifier}))
        end

        # Anthropic compacts through a context_management edit. Omitting the
        # trigger leaves the API on its own default threshold; the API
        # rejects an explicit one below its minimum, so CrystalLLM passes the
        # value through rather than second-guessing it.
        def apply_compaction(payload : Payload, compaction : Payload) : Payload
          Support::Utils.deep_merge(payload, json(context_management: {edits: [compaction_edit(compaction)]}))
        end

        def compaction_edit(compaction : Payload) : Payload
          edit = json(type: COMPACTION_EDIT_TYPE)
          if at = truthy_value(compaction["at"]?)
            edit["trigger"] = json_value({type: "input_tokens", value: at})
          end
          truthy_value(compaction["instructions"]?).try { |instructions| edit["instructions"] = instructions }
          edit["pause_after_compaction"] = JSON::Any.new(true) if truthy_value(compaction["pause_after"]?)
          edit
        end

        def apply_compaction_headers(headers : Headers, compaction : Payload) : Headers
          add_beta(headers, COMPACTION_BETA)
        end

        def apply_binding_beta(headers : Headers, payload : Payload) : Headers
          return headers unless payload["thinking"]?.try(&.as_h?).try(&.has_key?("block_binding"))

          add_beta(headers, BlockBinding::BETA)
        end

        # The Files API is still a beta, so a request that references an
        # uploaded file has to carry its beta header too.
        def apply_files_beta(headers : Headers, payload : Payload) : Headers
          return headers unless provider_file_source?(payload)

          add_beta(headers, Files::BETA_HEADER)
        end

        def apply_mcp_beta(headers : Headers) : Headers
          add_beta(headers, MCP_BETA)
        end

        def provider_file_source?(payload : Payload) : Bool
          blocks = block_list(payload["messages"]?).flat_map do |message|
            block_list(message.as_h?.try(&.["content"]?))
          end
          blocks.concat(block_list(payload["system"]?))
          file_source?(blocks)
        end

        def file_source?(blocks : Array(JSON::Any)) : Bool
          blocks.any? do |entry|
            block = entry.as_h?
            next false unless block

            source = block["source"]?.try(&.as_h?)
            (!source.nil? && source["type"]?.try(&.as_s?) == "file") || file_source?(block_list(block["content"]?))
          end
        end

        # Anthropic takes several betas as one comma-separated header, so an
        # added beta joins whatever a server tool or with_headers already set.
        def join_betas(existing : String?, beta : String?) : String
          [existing, beta].flat_map(&.to_s.split(',')).map(&.strip).reject(&.empty?).uniq!.join(",")
        end

        def add_beta(headers : Headers, beta : String) : Headers
          headers = canonical_beta_headers(headers)
          headers.merge({BETA_HEADER => join_betas(headers[BETA_HEADER]?, beta)})
        end

        # HTTP header names ignore case but Hash keys do not, so every
        # spelling a caller used folds into BETA_HEADER before a beta joins it.
        def canonical_beta_headers(headers : Headers) : Headers
          names = headers.keys.select { |name| name.compare(BETA_HEADER, case_insensitive: true).zero? }
          return headers if names.empty?

          betas = names.map { |name| headers[name] }.reduce { |joined, beta| join_betas(joined, beta) }
          headers.reject(names).merge({BETA_HEADER => betas})
        end

        private def provider_file_references? : Bool
          true
        end

        private def default_large_file_upload_threshold : Float64
          ANTHROPIC_INLINE_REQUEST_LIMIT.to_f64
        end

        private def provider_file_attachable?(attachment : Attachment) : Bool
          attachment.image? || attachment.pdf? || attachment.text?
        end

        def build_output_config(schema : Payload) : Payload
          normalized = Support::Utils.deep_dup(schema["schema"]? || JSON::Any.new(nil))
          normalized.as_h?.try(&.delete("strict"))
          json(format: {type: "json_schema", schema: normalized})
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          fields = data.as_h? || Payload.new
          content_blocks = without_unenforced_calls(fields["content"]?.try(&.as_a?) || [] of JSON::Any,
            Support::JSONValue.string?(fields["stop_reason"]?))

          text_content, citations = parse_text_and_citations(content_blocks)
          thinking_content = parse_thinking_content(content_blocks)
          thinking_signature = parse_thinking_signature(content_blocks)
          tool_use_blocks = Tools.find_tool_uses(content_blocks)
          server_tool_calls = parse_server_tool_calls(content_blocks)

          build_message(fields, content: text_content, citations: citations, thinking: thinking_content,
            thinking_signature: thinking_signature, tool_use_blocks: tool_use_blocks,
            server_tool_calls: server_tool_calls,
            raw_content: keep_raw_content(content_blocks, fields["container"]?), raw: raw)
        end

        # A response that never matched its schema can keep the strict tool
        # calls made before the one that failed, and Claude says to run none.
        def without_unenforced_calls(blocks : Array(JSON::Any), stop_reason : String?) : Array(JSON::Any)
          return blocks unless stop_reason == SCHEMA_ENFORCEMENT_FAILED

          blocks.reject { |block| block_type(block) == "tool_use" }
        end

        def keep_raw_content(blocks : Array(JSON::Any), container : JSON::Any?) : JSON::Any?
          JSON::Any.new(with_container(blocks, container)) if @continuing_turn || native_order?(blocks)
        end

        def native_order?(blocks : Array(JSON::Any)) : Bool
          blocks.any? { |block| native_block?(block) } || interleaved_thinking?(blocks)
        end

        # Claude takes a thinking block back only in the position it wrote it
        # in, and a progress update sits between the tool calls of one turn.
        def interleaved_thinking?(blocks : Array(JSON::Any)) : Bool
          blocks.skip_while { |block| thinking_block?(block) }.any? { |block| thinking_block?(block) }
        end

        def thinking_block?(block : JSON::Any) : Bool
          type = block_type(block)
          !type.nil? && THINKING_BLOCK_TYPES.includes?(type)
        end

        # The API requires every block that is not text, thinking, or a
        # function tool_use back as it sent it, such as the tool list it
        # recorded for an MCP server, including types it ships later.
        def native_block?(block : JSON::Any) : Bool
          type = block_type(block)
          (!type.nil? && !PLAIN_BLOCK_TYPES.includes?(type)) || Tools.programmatic_tool_use?(block)
        end

        # Whether *block* is a step of a tool the provider ran.
        def server_tool_block?(block : Hash(String, JSON::Any)) : Bool
          Chat.server_tool_block?(block)
        end

        # :ditto:
        def self.server_tool_block?(block : Hash(String, JSON::Any)) : Bool
          type = Support::JSONValue.string?(block["type"]?).to_s
          type == "server_tool_use" || type == "mcp_tool_use" || type == "compaction" ||
            type.ends_with?("_tool_result")
        end

        def parse_server_tool_calls(blocks : Array(JSON::Any)) : Array(ServerToolCall)
          blocks.compact_map do |entry|
            block = entry.as_h?
            next unless block && server_tool_block?(block)

            ServerToolCall.new(
              type: Support::JSONValue.string?(block["type"]?).to_s,
              name: Support::JSONValue.string?(block["name"]?),
              id: Support::JSONValue.string?(truthy_value(block["id"]?) || block["tool_use_id"]?),
              input: Support::JSONValue.presence(block["input"]?),
              result: Support::JSONValue.presence(block["content"]?),
              raw: block
            )
          end
        end

        # A failed search holds one error object instead of a list of results.
        def self.parse_web_sources(message : Message) : Array(WebSource)
          blocks = message.server_tool_calls.select { |call| call.type == "web_search_tool_result" }
          results = blocks.flat_map { |call| call.result.try(&.as_a?) || [] of JSON::Any }
          results.compact_map do |entry|
            result = entry.as_h?
            next unless result && result["type"]?.try(&.as_s?) == "web_search_result"

            url = Support::JSONValue.string?(result["url"]?)
            WebSource.new(url: url, title: Support::JSONValue.string?(result["title"]?)) if url
          end
        end

        # :ditto:
        def parse_web_sources(message : Message) : Array(WebSource)
          Chat.parse_web_sources(message)
        end

        # A turn that ran server tools holds its structured output in the
        # last text block; earlier ones are what Claude wrote around a call.
        def self.parse_answer_text(message : Message) : String?
          blocks = message.raw_content.try(&.as_a?)
          return unless blocks
          return unless blocks.any? { |block| block.as_h?.try { |fields| server_tool_block?(fields) } }

          text = blocks.reverse_each.find { |block| block.as_h?.try(&.["type"]?).try(&.as_s?) == "text" }
          Support::JSONValue.string?(text.try(&.as_h["text"]?))
        end

        # :ditto:
        def parse_answer_text(message : Message) : String?
          Chat.parse_answer_text(message)
        end

        def parse_text_and_citations(blocks : Array(JSON::Any)) : {String, Array(Citation)}
          text = ""
          citations = [] of Citation

          blocks.each do |entry|
            block = entry.as_h?
            next unless block && block["type"]?.try(&.as_s?) == "text"

            block_text = Support::JSONValue.string?(block["text"]?).to_s
            block_list(block["citations"]?).each do |citation|
              citations << parse_citation(citation, text: block_text,
                start_index: text.size,
                end_index: text.size + block_text.size)
            end
            text += block_text
          end

          {text, citations}
        end

        def self.parse_citation(data : JSON::Any | Hash(String, JSON::Any), *, text : String? = nil,
                                start_index : Int? = nil, end_index : Int? = nil) : Citation
          fields = (data.is_a?(JSON::Any) ? data.as_h? : data) || {} of String => JSON::Any
          end_page = Support::JSONValue.integer?(fields["end_page_number"]?)

          Citation.new(
            url: citation_url(fields),
            title: Support::JSONValue.string?(truthy(fields["document_title"]?) || fields["title"]?),
            cited_text: Support::JSONValue.string?(fields["cited_text"]?),
            text: text,
            start_index: start_index,
            end_index: end_index,
            source_id: Support::JSONValue.string?(fields["source"]?),
            source_index: Support::JSONValue.integer?(truthy(fields["document_index"]?) || fields["search_result_index"]?),
            start_page: Support::JSONValue.integer?(fields["start_page_number"]?),
            end_page: end_page && (end_page - 1)
          )
        end

        # :ditto:
        def parse_citation(data : JSON::Any | Hash(String, JSON::Any), *, text : String? = nil,
                           start_index : Int? = nil, end_index : Int? = nil) : Citation
          Chat.parse_citation(data, text: text, start_index: start_index, end_index: end_index)
        end

        # Search result citations carry the developer-provided source string.
        def self.citation_url(data : Hash(String, JSON::Any)) : String?
          url = Support::JSONValue.string?(truthy(data["url"]?) || data["source"]?)
          url if url && url.matches?(/\Ahttps?:\/\//i)
        end

        private def self.truthy(value : JSON::Any?) : JSON::Any?
          value if Support::JSONValue.truthy?(value)
        end

        # An empty thinking text is a real block whose display was omitted;
        # collapsing it to nil would replay the signature as redacted data.
        def parse_thinking_content(blocks : Array(JSON::Any)) : String?
          thinking_blocks = blocks.select { |block| block_type(block) == "thinking" }
          return nil if thinking_blocks.empty?

          thinking_blocks.join do |block|
            Support::JSONValue.string?(truthy_value(block["thinking"]?) || block["text"]?).to_s
          end
        end

        def parse_thinking_signature(blocks : Array(JSON::Any)) : String?
          thinking_block = blocks.find { |block| block_type(block) == "thinking" } ||
                           blocks.find { |block| block_type(block) == "redacted_thinking" }
          return unless thinking_block

          Support::JSONValue.string?(truthy_value(thinking_block["signature"]?) || thinking_block["data"]?)
        end

        def parse_thinking_blocks(blocks : Array(JSON::Any)) : JSON::Any?
          thinking = blocks.select { |block| THINKING_BLOCK_TYPES.includes?(block_type(block)) }
          json_value({"anthropic" => thinking}) unless thinking.empty?
        end

        def build_message(data : Hash(String, JSON::Any), *, content : String?, citations : Array(Citation),
                          thinking : String?, thinking_signature : String?, tool_use_blocks : Array(JSON::Any),
                          raw : Message::Raw?, server_tool_calls : Array(ServerToolCall) = [] of ServerToolCall,
                          raw_content : JSON::Any? = nil) : Message
          usage = aggregate_usage(data["usage"]?)

          Message.new(
            role: "assistant",
            content: content,
            citations: citations,
            thinking: Thinking.build(text: thinking, signature: thinking_signature),
            raw_reasoning: parse_thinking_blocks(data["content"]?.try(&.as_a?) || [] of JSON::Any),
            tool_calls: Tools.parse_tool_calls(tool_use_blocks),
            server_tool_calls: server_tool_calls,
            raw_content: raw_content,
            input_tokens: usage_count(usage["input_tokens"]?),
            output_tokens: usage_count(usage["output_tokens"]?),
            cache_read_tokens: parse_cache_read_tokens(data),
            cache_write_tokens: parse_cache_write_tokens(data),
            cache_write_tokens_by_ttl: parse_cache_write_by_ttl(data),
            thinking_tokens: usage_thinking_tokens(usage),
            server_tool_use: usage["server_tool_use"]?.try(&.as_h?),
            finish_reason: normalize_finish_reason(data["stop_reason"]?),
            model: parse_response_model_id(data),
            raw: raw
          )
        end

        # The model a response names. A host that calls the model by another
        # id overrides it.
        def parse_response_model_id(data : Hash(String, JSON::Any)) : String?
          Support::JSONValue.string?(data["model"]?)
        end

        # Stored thinking blocks replay whether or not this request asks for
        # thinking: Claude emits them on its own and requires them back on
        # tool-use turns.
        def render_message(msg : Message, *, thinking : Thinking::Config? = nil, citations : Bool = false,
                           caching : Caching = nil) : Payload
          if msg.role == "assistant" && msg.raw_content
            render_raw_assistant_message(msg, caching: caching)
          elsif msg.tool_call?
            render_tool_call_with_thinking(msg, caching: caching)
          elsif msg.tool_result?
            Tools.render_tool_result(msg, citations: citations)
          else
            render_basic_message_with_thinking(msg, citations: citations, caching: caching)
          end
        end

        private def portable_raw_content(message : Message) : JSON::Any?
          blocks = message.raw_content.try(&.as_a?)
          return unless blocks && blocks.any? { |block| Tools.tool_search_block?(block) }

          kept = blocks.reject { |block| own_block?(block) }
          portable = kept.all? do |block|
            PORTABLE_BLOCK_TYPES.includes?(block_type(block)) || Tools.tool_search_block?(block)
          end
          JSON::Any.new(kept) if portable
        end

        # Turns that used server tools, or whose thinking sits between other
        # blocks, replay their provider-shaped blocks verbatim: the API
        # requires the tool_use/result blocks, their citations, and each
        # thinking block's position back exactly as returned.
        def render_raw_assistant_message(msg : Message, *, caching : Caching = nil) : Payload
          raw_content = msg.raw_content
          list = raw_content.try(&.as_a?)
          return json(role: "assistant", content: raw_content) unless list

          blocks = list.reject { |block| container_block?(block) }
          blocks = Protocol::ReplayedArguments.blank(blocks, msg, id: "id", arguments: "input",
            empty: JSON::Any.new({} of String => JSON::Any))
          inject_cache_control(blocks, caching: caching, ttl: msg.cache_ttl) if cache_boundary?(msg, caching: caching)

          json(role: "assistant", content: blocks)
        end

        def render_basic_message_with_thinking(msg : Message, *, citations : Bool = false,
                                               caching : Caching = nil) : Payload
          content_blocks = msg.role == "assistant" ? render_thinking_blocks(msg) : [] of JSON::Any

          append_formatted_content(content_blocks, msg, citations: citations)
          if cache_boundary?(msg, caching: caching)
            inject_cache_control(content_blocks, caching: caching, ttl: msg.cache_ttl)
          end

          json(role: convert_role(msg.role), content: content_blocks)
        end

        def render_tool_call_with_thinking(msg : Message, *, caching : Caching = nil) : Payload
          content_blocks = prepend_thinking_blocks([] of JSON::Any, msg)
          content = msg.content
          append_formatted_content(content_blocks, msg) unless content.nil? || content.empty?

          msg.tool_calls.each do |tool_call|
            content_blocks << JSON::Any.new(compact(json(
              type: "tool_use",
              id: tool_call.provider_call_id,
              name: tool_call.name,
              input: tool_call.arguments,
              toolset_name: tool_call.namespace
            )))
          end
          if cache_boundary?(msg, caching: caching)
            inject_cache_control(content_blocks, caching: caching, ttl: msg.cache_ttl)
          end

          json(role: "assistant", content: content_blocks)
        end

        def prepend_thinking_blocks(content_blocks : Array(JSON::Any), msg : Message) : Array(JSON::Any)
          render_thinking_blocks(msg).reverse_each { |block| content_blocks.unshift(block) }

          content_blocks
        end

        def render_thinking_blocks(msg : Message) : Array(JSON::Any)
          blocks = truthy_value(msg.raw_reasoning.try(&.as_h?).try(&.["anthropic"]?))
          if blocks
            copy = Support::Utils.deep_dup(blocks)
            return copy.as_a? || [copy]
          end

          block = build_thinking_block(msg)
          block ? [JSON::Any.new(block)] : [] of JSON::Any
        end

        # Claude takes a thinking block back only with the signature it issued.
        def build_thinking_block(msg : Message) : Payload?
          thinking = msg.thinking
          signature = own_signature(msg) if thinking
          return unless thinking && signature

          if text = thinking.text
            json(type: "thinking", thinking: text, signature: signature)
          else
            json(type: "redacted_thinking", data: signature)
          end
        end

        def append_formatted_content(content_blocks : Array(JSON::Any), msg : Message, *,
                                     citations : Bool = false) : Array(JSON::Any)
          content_blocks.concat(Media.render_content(replayed_text(msg), msg.attachments, citations: citations))
        end

        # A turn can hold blank text, which Claude writes but refuses to take back.
        def replayed_text(msg : Message) : String?
          msg.content unless msg.content.to_s.strip.empty? && msg.role == "assistant"
        end

        def cache_boundary?(message : Message, *, caching : Caching = nil) : Bool
          caching != false && message.cache_until_here?
        end

        # Marks the last of *blocks* as a cache boundary, in place, unless it
        # already is one. A thinking block takes no cache marker and is
        # cached with the content before the next one.
        def inject_cache_control(blocks : Array(JSON::Any), *, caching : Caching = nil,
                                 ttl : Message::CacheTTL? = nil) : Array(JSON::Any)
          index = blocks.rindex { |block| !thinking_block?(block) }
          last = blocks[index].as_h? if index
          return blocks unless index && last
          return blocks if truthy_value(last["cache_control"]?)

          blocks[index] = JSON::Any.new(last.merge({"cache_control" => JSON::Any.new(prompt_cache_control(caching, ttl: ttl))}))
          blocks
        end

        def prompt_cache_control(caching : Caching = nil, *, ttl : Message::CacheTTL? = nil) : Payload
          options = prompt_cache_options(caching)
          lifetime = ttl ? Protocol::CacheLifetime.render(ttl) : render_cache_lifetime(options["ttl"]?)

          control = json(type: CACHE_CONTROL_TYPE)
          control["ttl"] = JSON::Any.new(lifetime) if lifetime
          control
        end

        def prompt_cache_options(caching : Caching) : Payload
          options = caching.is_a?(Hash) ? caching : Payload.new
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError.new("Anthropic prompt caching accepts :ttl, got #{format_cache_option_keys(unsupported)}")
        end

        private def cache_option_names : Array(String)?
          PROMPT_CACHE_OPTIONS
        end

        def format_cache_option_keys(keys : Array(String)) : String
          keys.join(", ") { |key| ":#{key}" }
        end

        def convert_role(role : String) : String
          case role
          when "tool", "user" then "user"
          else                     "assistant"
          end
        end

        def add_thinking_fields(payload : Payload, thinking : Thinking::Config?, model : Model) : Nil
          thinking_payload = build_thinking_payload(thinking, model, payload["max_tokens"].as_i64)
          return unless thinking_payload

          truthy_value(thinking_payload["thinking"]?).try { |settings| payload["thinking"] = settings }
          output_config = thinking_payload["output_config"]?.try(&.as_h?)
          return unless output_config

          merge_output_config(payload, output_config)
        end

        def build_thinking_payload(thinking : Thinking::Config?, model : Model, max_tokens : Int64) : Payload?
          return nil unless thinking && thinking.enabled?

          return json(thinking: {type: thinking_off_type(model)}) if thinking.enabled == false

          effort = resolve_effort(thinking)
          return nil if effort == "none"

          payload = Payload.new
          mode = thinking_mode(thinking, model, effort, max_tokens)
          payload["thinking"] = JSON::Any.new(mode) if mode
          payload["output_config"] = json_value({effort: effort}) if effort
          payload
        end

        # Effort alone never turns thinking on; Claude needs a thinking block.
        # Generations that take a budget get one sized from the effort with
        # the levels Bedrock publishes. Generations without a budget option
        # think adaptively, and so does a bare switch, except on generations
        # that only take a budget, which get the smallest one.
        def thinking_mode(thinking : Thinking::Config, model : Model, effort : String?,
                          max_tokens : Int64) : Payload?
          return toggle_mode(model) if thinking.enabled == true

          budget = thinking.budget || effort_budget(effort, model, max_tokens)
          mode = if budget
                   json(type: "enabled", budget_tokens: budget)
                 elsif adaptive_thinking?(thinking, effort, model)
                   json(type: "adaptive")
                 end
          display = thinking.display
          mode["display"] = JSON::Any.new(display) if mode && display
          mode
        end

        def toggle_mode(model : Model) : Payload
          budget = model.reasoning_option("budget_tokens")
          return json(type: "adaptive") unless budget && !model.reasoning_option("effort")

          json(type: "enabled", budget_tokens: {minimum_budget(budget), EFFORT_BUDGETS["low"]}.max)
        end

        def adaptive_thinking?(thinking : Thinking::Config, effort : String?, model : Model) : Bool
          return true if thinking.display
          return false unless effort

          !model.reasoning_option("effort").nil? && model.reasoning_option("budget_tokens").nil?
        end

        def effort_budget(effort : String?, model : Model, max_tokens : Int64) : Int64?
          option = model.reasoning_option("budget_tokens")
          return nil unless effort && option

          budget = EFFORT_BUDGETS.fetch(effort, EFFORT_BUDGETS["high"])
          minimum = {minimum_budget(option), 1_i64}.max
          budget.clamp(minimum, {max_tokens - 1, minimum}.max)
        end

        def thinking_off_type(model : Model) : String
          between_tools_off?(model.id) ? "between_tools" : "disabled"
        end

        # Asks the provider's class, which answers for the models it serves.
        def between_tools_off?(model_id : String) : Bool
          @provider.class.between_tools_off?(model_id)
        end

        def resolve_effort(thinking : Thinking::Config) : String?
          effort = thinking.effort.to_s
          effort.empty? ? nil : effort
        end

        # Ruby's `option[:min].to_i`.
        private def minimum_budget(option : Hash(String, JSON::Any)) : Int64
          case raw = option["min"]?.try(&.raw)
          when Int64   then raw
          when Float64 then raw.to_i64
          when String  then raw.to_i64? || 0_i64
          else              0_i64
          end
        end

        private def merge_output_config(payload : Payload, output_config : Payload) : Nil
          current = payload["output_config"]?.try(&.as_h?) || Payload.new
          payload["output_config"] = JSON::Any.new(current.merge(output_config))
        end

        private def render_cache_lifetime(ttl : JSON::Any?) : String?
          case raw = ttl.try(&.raw)
          when Nil, false             then nil
          when String, Int64, Float64 then Protocol::CacheLifetime.render(raw)
          else                             ttl.to_json
          end
        end

        private def empty_content?(content : JSON::Any?) : Bool
          case raw = content.try(&.raw)
          when Nil    then true
          when Array  then raw.empty?
          when Hash   then raw.empty?
          when String then raw.empty?
          else             false
          end
        end

        private def block_type(block : JSON::Any) : String?
          block.as_h?.try(&.["type"]?).try(&.as_s?)
        end

        # Ruby's `Array(value)` over the blocks of a payload: a list is its
        # elements, a String one element, and anything else none, since no
        # pair of a Hash is a block.
        private def block_list(value : JSON::Any?) : Array(JSON::Any)
          case raw = value.try(&.raw)
          when Array  then raw
          when String then [value.as(JSON::Any)]
          else             [] of JSON::Any
          end
        end

        # Ruby's `value || other` over wire data: *value* unless it is
        # missing, JSON null, or false.
        private def truthy_value(value : JSON::Any?) : JSON::Any?
          value if Support::JSONValue.truthy?(value)
        end
      end
    end
  end
end
