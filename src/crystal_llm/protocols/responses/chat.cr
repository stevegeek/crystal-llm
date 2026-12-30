# ported from lib/ruby_llm/protocols/responses/chat.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Responses < ChatCompletions
      # Chat methods of the OpenAI Responses API.
      #
      # Divergences from ruby_llm:
      # - Every item is a `JSON::Any` with String keys, whether it was rendered
      #   from a Message or replayed from its raw content, where ruby_llm tells
      #   the two apart by the type of their keys. `namespace_searched_calls`
      #   (in `Tools`) therefore works on the messages before they are
      #   rendered, so replayed items stay untouched as they do upstream.
      # - What ruby_llm also calls on the module (`Chat.parse_usage`,
      #   `Chat.parse_answer_text`, `Chat.parse_web_sources`) is a class
      #   method here; the instance method of the same name delegates to it.
      # - ruby_llm repeats the prompt cache helpers and the upload hooks of
      #   `ChatCompletions::Chat` here, since its module functions cannot
      #   inherit them. The ones that are the same word for word
      #   (`prompt_cache_params`, `build_prompt_cache_options`,
      #   `render_cache_lifetime`, `retention_ttl`, `cache_option_names`,
      #   `format_cache_option_keys`, `default_large_file_upload_threshold`,
      #   `provider_file_upload_options`) are inherited instead.
      module Chat
        PROMPT_CACHE_OPTIONS = %w[key ttl mode retention]
        ENCRYPTED_REASONING  = "reasoning.encrypted_content"

        # context_management is an OpenAI parameter that only OpenAI's own
        # endpoints serve; the other services on this wire format reject it.
        COMPACTION_PROVIDERS = %w[openai azure]

        NATIVE_CALL_ITEM_TYPES   = %w[computer_call apply_patch_call]
        CLIENT_CALL_ITEM_TYPES   = ["function_call"] + NATIVE_CALL_ITEM_TYPES
        CLIENT_OUTPUT_ITEM_TYPES = %w[message reasoning] + CLIENT_CALL_ITEM_TYPES
        TOOL_SEARCH_ITEM_TYPES   = %w[tool_search_call tool_search_output]

        PORTABLE_OUTPUT_ITEM_TYPES = %w[message function_call computer_call] + TOOL_SEARCH_ITEM_TYPES

        # Result payloads differ by item type; compaction items carry an
        # opaque encrypted_content instead of a readable result, and a web
        # search keeps the sources it found in its action.
        SERVER_TOOL_RESULT_KEYS = %w[result results outputs output encrypted_content]

        MESSAGE_TEXT_KEYS = {"output_text" => "text", "refusal" => "refusal"}
        MESSAGE_SEPARATOR = "\n\n"

        FINISH_REASONS = {
          "completed" => "stop", "function_call" => "tool_calls",
          "max_output_tokens" => "max_tokens", "content_filter" => "content_filter", "pause_turn" => "pause_turn",
        }

        # What `parse_usage` returns, ready to splat into `Message.new`.
        alias Usage = NamedTuple(input_tokens: Int64?, output_tokens: Int64?, cache_read_tokens: Int64?,
          cache_write_tokens: Int64?, thinking_tokens: Int64?)

        def native_tool_namespace?(namespace : String) : Bool
          true
        end

        # Tool search loads a deferred function declared outside any
        # namespace as a namespace named after the function, and the model
        # calls it under that namespace.
        #
        # :nodoc:
        def searched_tool_namespace?(call : ToolCall, tools : Hash(String, Tool)) : Bool
          function = tools[call.name]?
          return false if function.nil? || function.namespace || call.namespace != call.name

          tools.each_value.none? { |tool| tool.namespace == call.namespace }
        end

        def completion_url : String
          "responses"
        end

        def wire_parameters : Hash(String, String)
          super.merge({"reasoning" => "thinking", "reasoning.effort" => "thinking",
                       "max_output_tokens" => "max_output_tokens"})
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          warn_unsupported_citations(model) if citations && !model.supports?("citations")
          tool_prefs ||= Payload.new
          messages = namespace_searched_calls(messages, tools) unless tools.empty?
          # store: false leaves the provider holding no state, so reasoning has
          # to ride back in the response.
          payload = compact(json(
            model: model.id,
            input: render_input(messages, caching: caching),
            instructions: render_instructions(messages, caching: caching),
            stream: stream,
            store: false
          ))
          payload["include"] = json_value([ENCRYPTED_REASONING]) if encrypted_reasoning_on_request?

          payload["temperature"] = JSON::Any.new(temperature) unless temperature.nil?
          payload["max_output_tokens"] = JSON::Any.new(max_output_tokens) unless max_output_tokens.nil?

          unless tools.empty?
            payload["tools"] = JSON::Any.new(render_tools(tools, background: background_tool_calls?))
            if choice = Support::JSONValue.string?(tool_prefs["choice"]?)
              Protocol::ToolNamespaces.validate_tool_choice(tools, choice)
              payload["tool_choice"] = build_tool_choice(choice)
            end
            if calls = Support::JSONValue.string?(tool_prefs["calls"]?)
              payload["parallel_tool_calls"] = JSON::Any.new(calls == "many")
            end
          end

          payload["text"] = json_value({format: schema_format(schema)}) if schema

          effort = resolve_effort(thinking)
          reasoning = Payload.new
          reasoning["effort"] = JSON::Any.new(effort) if effort
          reasoning["summary"] = JSON::Any.new("auto") if thinking.try(&.display) == "summarized"
          payload["reasoning"] = JSON::Any.new(reasoning) unless reasoning.empty?
          payload.merge!(prompt_cache_params(caching)) if caching

          payload
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          response = raw.as?(Transport::Response)
          raise_failed_response(data) if Support::JSONValue.truthy?(data["error"]?)
          if data["status"]?.try(&.as_s?) == "failed"
            raise Error.new("The provider reported a failed response", response: response)
          end

          output = data["output"]?.try(&.as_a?) || [] of JSON::Any
          content = parse_output_text(output)
          server_tool_calls = parse_server_tool_items(output)

          finish_reason = parse_finish_reason(data)

          Message.new(
            **parse_completion_usage(data.as_h),
            reported_cost: usage_reported_cost(data["usage"]?),
            role: "assistant",
            content: content,
            citations: parse_citations(data, output, content),
            thinking: Thinking.build(
              text: parse_reasoning_summary(output),
              signature: parse_reasoning_signature(output)
            ),
            tool_calls: parse_pending_tool_calls(output, response: response, finish_reason: finish_reason),
            server_tool_calls: server_tool_calls,
            raw_content: keep_raw_output?(output, server_tool_calls) ? JSON::Any.new(output) : nil,
            phase: parse_phase(output),
            model: data["model"]?.try(&.as_s?),
            raw: raw,
            finish_reason: finish_reason,
            content_filters: ChatCompletions::ContentFilters.parse_content_filters(data)
          )
        end

        def parse_completion_usage(data : Hash(String, JSON::Any))
          parse_usage(data["usage"]?).merge(server_tool_use: parse_server_tool_use(data))
        end

        # OpenAI names the threshold compact_threshold and takes the entries
        # as a flat array, where Anthropic nests a trigger object under
        # context_management.edits.
        def apply_compaction(payload : Payload, compaction : Payload) : Payload
          return super unless COMPACTION_PROVIDERS.includes?(@provider.slug)

          entry = json(type: "compaction")
          Support::JSONValue.presence(compaction["at"]?).try { |at| entry["compact_threshold"] = at }
          payload.merge(json(context_management: [entry]))
        end

        # A message carries one thinking signature and one phase, so output
        # with more reasoning items or phases than that only replays whole
        # from its raw items.
        def keep_raw_output?(output : Array(JSON::Any), server_tool_calls : Array(ServerToolCall)) : Bool
          @continuing_turn || !server_tool_calls.empty? || local_shell_output?(output) ||
            output.any? { |item| raw_only_call?(item) } ||
            output.count { |item| Chat.item_type(item) == "reasoning" } > 1 || message_phases(output).uniq.size > 1
        end

        # A function call made by a program the model wrote, rather than by
        # the model itself. Its output has to name the same caller for the
        # program to resume.
        def program_call?(item : JSON::Any) : Bool
          return false unless Chat.item_type(item) == "function_call"

          caller = item["caller"]?.try(&.as_h?)
          !caller.nil? && caller["type"]?.try(&.as_s?) != "direct"
        end

        def parse_phase(output : Array(JSON::Any)) : String?
          message_phases(output).compact.last?
        end

        # Structured output lives in the final_answer items, and a turn is
        # read whole only when none of its items carries a phase, as in
        # OpenAI's SDKs. Commentary, unphased text beside a final answer,
        # and phases OpenAI adds later are not the answer. A turn whose
        # items carry different phases keeps them in raw_content; otherwise
        # its one phase tells.
        def self.parse_answer_text(message : Message) : String?
          output = message.raw_content.try(&.as_a?)
          if output && message_phases(output).any?
            parse_output_text(output.select { |item| item["phase"]?.try(&.as_s?) == "final_answer" }) || ""
          elsif !message.phase.nil? && message.phase != "final_answer"
            ""
          end
        end

        # :ditto:
        def parse_answer_text(message : Message) : String?
          Chat.parse_answer_text(message)
        end

        # The phase of each message item, nil for one that has none.
        def self.message_phases(output : Array(JSON::Any)) : Array(String?)
          output.select { |item| item_type(item) == "message" }.map do |item|
            item.as_h?.try(&.["phase"]?).try(&.as_s?)
          end
        end

        # :ditto:
        def message_phases(output : Array(JSON::Any)) : Array(String?)
          Chat.message_phases(output)
        end

        # :nodoc:
        def self.item_type(item : JSON::Any) : String?
          item.as_h?.try(&.["type"]?).try(&.as_s?)
        end

        def namespaced_call?(item : JSON::Any) : Bool
          Chat.item_type(item) == "function_call" && Support::JSONValue.truthy?(item["namespace"]?)
        end

        private def portable_raw_content(message : Message) : JSON::Any?
          items = message.raw_content.try(&.as_a?)
          return unless items
          return unless items.any? { |item| model_independent_call?(item) }

          kept = items.reject { |item| Chat.item_type(item) == "reasoning" }
          JSON::Any.new(kept) if kept.all? { |item| PORTABLE_OUTPUT_ITEM_TYPES.includes?(Chat.item_type(item)) }
        end

        def raw_only_call?(item : JSON::Any) : Bool
          namespaced_call?(item) || program_call?(item) || NATIVE_CALL_ITEM_TYPES.includes?(Chat.item_type(item))
        end

        def computer_call?(item : JSON::Any) : Bool
          Chat.item_type(item) == "computer_call"
        end

        def model_independent_call?(item : JSON::Any) : Bool
          TOOL_SEARCH_ITEM_TYPES.includes?(Chat.item_type(item)) || namespaced_call?(item) || computer_call?(item)
        end

        # Output items beyond text, reasoning, and function calls record
        # provider-executed tool steps (web_search_call, code_interpreter_call,
        # and whatever OpenAI ships next). They are kept raw and replayed.
        def parse_server_tool_items(output : Array(JSON::Any)) : Array(ServerToolCall)
          answered = answered_shell_calls(output)
          steps = output.reject do |item|
            CLIENT_OUTPUT_ITEM_TYPES.includes?(Chat.item_type(item)) || local_shell_call?(item, answered)
          end
          steps.map do |item|
            ServerToolCall.new(
              type: Support::JSONValue.string?(item["type"]?) || "",
              name: Support::JSONValue.string?(item["name"]?),
              id: Support::JSONValue.string?(item["id"]?),
              input: Support::JSONValue.presence(item["action"]?) || Support::JSONValue.presence(item["arguments"]?) ||
                     Support::JSONValue.presence(item["code"]?),
              result: server_tool_result(item),
              raw: item
            )
          end
        end

        def server_tool_result(item : JSON::Any) : JSON::Any?
          key = SERVER_TOOL_RESULT_KEYS.find { |candidate| Support::JSONValue.truthy?(item[candidate]?) }
          return item[key] if key

          item["action"]?.try(&.as_h?).try { |action| Support::JSONValue.presence(action["sources"]?) }
        end

        # Only what a search returned. The address in an open_page or
        # find_in_page action is the model's own choice and need not be a
        # result, so text the model read could steer it there.
        def self.parse_web_sources(message : Message) : Array(WebSource)
          searches = message.server_tool_calls.select { |call| call.type == "web_search_call" }
          sources = searches.flat_map do |call|
            Support::JSONValue.dig?(call.raw, "action", "sources").try(&.as_a?) || [] of JSON::Any
          end
          sources.compact_map do |source|
            url = source.as_h?.try(&.["url"]?).try(&.as_s?)
            WebSource.new(url: url, title: source["title"]?.try(&.as_s?)) if url
          end
        end

        # :ditto:
        def parse_web_sources(message : Message) : Array(WebSource)
          Chat.parse_web_sources(message)
        end

        # Where the text of each streamed content part starts in the
        # message, its length, and its citation markers, by the index of its
        # output item and its own.
        alias StreamedParts = Hash({Int64, Int64}, {Int64, Int64, CitationMarkers})

        def parse_citations(data : JSON::Any, output : Array(JSON::Any), content : String? = nil, *,
                            streamed_parts : StreamedParts = StreamedParts.new) : Array(Citation)
          citations = parse_output_citations(output, content, streamed_parts)
          citations.empty? ? parse_root_citations(data.as_h? || Payload.new) : citations
        end

        def parse_output_citations(output : Array(JSON::Any), content : String?,
                                   streamed_parts : StreamedParts) : Array(Citation)
          offset = 0_i64
          seen_message = false
          citations = [] of Citation
          output.each_with_index do |message, output_index|
            next unless Chat.text_message?(message)

            offset += MESSAGE_SEPARATOR.size if seen_message
            seen_message = true
            (message["content"]?.try(&.as_a?) || [] of JSON::Any).each_with_index do |part, content_index|
              key = MESSAGE_TEXT_KEYS[Chat.item_type(part)]?
              next unless key

              if part_state = streamed_parts[{output_index.to_i64, content_index.to_i64}]?
                offset, length, markers = part_state
              else
                text, markers = CitationMarkers.strip(Support::JSONValue.string?(part[key]?) || "")
                length = text.size.to_i64
              end
              citations.concat(offset_citations(parse_annotations(part["annotations"]?, nil), offset, content,
                markers))
              offset += length
            end
          end
          citations
        end

        def parse_annotations(annotations : JSON::Any?, content : String?) : Array(Citation)
          (annotations.try(&.as_a?) || [] of JSON::Any).compact_map do |entry|
            case Chat.item_type(entry)
            when "file_citation", "container_file_citation"
              parse_file_citation(entry, content)
            else
              super(JSON::Any.new([normalize_annotation(entry)]), content).first?
            end
          end
        end

        def parse_file_citation(entry : JSON::Any, content : String?) : Citation
          start_index = Support::JSONValue.integer?(entry["start_index"]?)
          end_index = Support::JSONValue.integer?(entry["end_index"]?)

          Citation.new(
            source_id: Support::JSONValue.string?(entry["file_id"]?),
            title: Support::JSONValue.string?(entry["filename"]?),
            source_index: Support::JSONValue.integer?(entry["index"]?),
            text: annotated_text(content, start_index, end_index),
            start_index: start_index,
            end_index: end_index
          )
        end

        def offset_citations(citations : Array(Citation), offset : Int, content : String?,
                             markers : CitationMarkers = CitationMarkers.new) : Array(Citation)
          citations.map do |citation|
            start_index = citation.start_index.try { |index| markers.shift(index) + offset }
            end_index = citation.end_index.try { |index| markers.shift(index) + offset }

            Citation.new(
              url: citation.url, title: citation.title, cited_text: citation.cited_text,
              source_id: citation.source_id, source_index: citation.source_index,
              start_page: citation.start_page, end_page: citation.end_page,
              start_index: start_index,
              end_index: end_index,
              text: annotated_text(content, start_index, end_index)
            )
          end
        end

        def normalize_annotation(entry : JSON::Any) : JSON::Any
          fields = entry.as_h?
          return entry unless fields
          return entry if fields.has_key?("url_citation") || fields["type"]?.try(&.as_s?) != "url_citation"

          JSON::Any.new({"url_citation" => entry})
        end

        private def prompt_cache_options(caching : Caching) : Payload
          options = caching.is_a?(Hash) ? caching : Payload.new
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError.new(
            "Responses prompt caching accepts :key, :ttl, and :mode, got #{format_cache_option_keys(unsupported)}")
        end

        def self.parse_usage(usage : JSON::Any?) : Usage
          fields = usage.try(&.as_h?) || {} of String => JSON::Any
          details = Support::JSONValue.presence(fields["input_tokens_details"]?).try(&.as_h?) ||
                    Support::JSONValue.presence(fields["prompt_tokens_details"]?).try(&.as_h?) ||
                    {} of String => JSON::Any
          cached = Support::JSONValue.integer?(details["cached_tokens"]?)
          cache_writes = Support::JSONValue.integer?(details["cache_write_tokens"]?)
          input = Support::JSONValue.integer?(fields["input_tokens"]?)

          {
            input_tokens:       input.try { |count| {count - (cached || 0) - (cache_writes || 0), 0_i64}.max },
            output_tokens:      Support::JSONValue.integer?(fields["output_tokens"]?),
            cache_read_tokens:  cached,
            cache_write_tokens: cache_writes,
            thinking_tokens:    Support::JSONValue.integer?(
              Support::JSONValue.dig?(usage, "output_tokens_details", "reasoning_tokens")),
          }
        end

        # :ditto:
        def parse_usage(usage : JSON::Any?) : Usage
          Chat.parse_usage(usage)
        end

        # The cost *usage* reports, for a dialect whose `reported_cost` reads
        # one. ruby_llm's dialects merge it into what `parse_usage` returns;
        # here it travels beside it, so `Usage` keeps one shape.
        def usage_reported_cost(usage : JSON::Any?) : Float64?
          reported_cost(usage.try(&.as_h?) || {} of String => JSON::Any)
        end

        # Searches are billed by tool_usage, not by the web_search_call items
        # in the output, which can each run several.
        def parse_server_tool_use(response : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          counts = {} of String => Int64
          Support::JSONValue.dig?(response, "tool_usage").try(&.as_h?).try(&.each do |tool, usage|
            requests = Support::JSONValue.integer?(usage.as_h?.try(&.["num_requests"]?))
            counts["#{tool}_requests"] = requests if requests
          end)
          counts
        end

        def schema_format(schema : Payload) : Payload
          json(type: "json_schema", name: schema["name"]?, schema: schema["schema"]?, strict: schema_strict(schema))
        end

        # The `instructions` parameter is a plain string and cannot carry a
        # breakpoint marker or a file. When any system message needs one, every
        # system message rides along as an input item, so their order holds.
        def render_instructions(messages : Array(Message), *, caching : Caching = nil) : String?
          system = messages.select { |message| message.role == "system" }
          return if system.empty? || system_input_items?(system, caching: caching)

          system.map(&.content.to_s).join("\n\n")
        end

        def render_input(messages : Array(Message), *, caching : Caching = nil) : Array(JSON::Any)
          system, conversation = messages.partition { |message| message.role == "system" }
          system_items = if system_input_items?(system, caching: caching)
                           system.flat_map { |message| render_item(message, caching: caching) }
                         else
                           [] of JSON::Any
                         end

          system_items + with_callers(render_conversation(conversation, caching: caching))
        end

        # Each function_call_output names the caller of the call it answers,
        # copied from the replayed call, as the API requires.
        def with_callers(input : Array(JSON::Any)) : Array(JSON::Any)
          callers = {} of String? => JSON::Any
          input.map do |item|
            case Chat.item_type(item)
            when "function_call"
              caller = Support::JSONValue.presence(item["caller"]?)
              callers[item["call_id"]?.try(&.as_s?)] = caller if caller
              item
            when "function_call_output"
              caller = callers[item["call_id"]?.try(&.as_s?)]?
              next item if caller.nil? || Support::JSONValue.truthy?(item["caller"]?)

              JSON::Any.new(item.as_h.merge({"caller" => caller}))
            else
              item
            end
          end
        end

        def render_conversation(messages : Array(Message), *, caching : Caching = nil) : Array(JSON::Any)
          background = background_results(messages)
          ids = background.map(&.provider_call_id)
          native = native_calls(messages)
          input = [] of JSON::Any
          messages.each do |message|
            raw = message.raw_content.try(&.as_h?)
            if raw && raw["object"]?.try(&.as_s?) == "response.compaction"
              input = raw["output"].as_a.dup
            elsif background.none?(&.same?(message))
              input.concat(render_turn(message, messages, native: native, background: ids, caching: caching))
            end
          end
          input
        end

        # The calls of a conversation that native tools asked the application
        # to run: the ids of the computer's calls, and the shell_call and
        # apply_patch_call items by call id.
        record NativeCalls, computer : Set(String?), shell : Hash(String, JSON::Any), patch : Hash(String, JSON::Any)

        def render_turn(message : Message, messages : Array(Message), *, native : NativeCalls,
                        background : Array(String?), caching : Caching = nil) : Array(JSON::Any)
          render_native_result(message, messages, native) ||
            background_calls(render_item(message, caching: caching), background)
        end

        # The results that say a background call runs, which the API takes no
        # output for. Where it can't take results later, they replay as
        # ordinary results.
        def background_results(messages : Array(Message)) : Array(Message)
          background_tool_calls? ? messages.select(&.background?) : [] of Message
        end

        # A background call has no result until it finishes, which the API
        # accepts only for a call it marked as async.
        def background_calls(items : Array(JSON::Any), background : Array(String?)) : Array(JSON::Any)
          return items if background.empty?

          items.map do |item|
            next item unless Chat.item_type(item) == "function_call" &&
                             background.includes?(item["call_id"]?.try(&.as_s?))

            JSON::Any.new(item.as_h.merge(json(async: true)))
          end
        end

        def native_calls(messages : Array(Message)) : NativeCalls
          NativeCalls.new(computer: computer_members(messages), shell: shell_calls(messages),
            patch: patch_calls(messages))
        end

        # The output items of *type* the messages replay, by call id.
        private def replayed_calls(messages : Array(Message), type : String) : Hash(String, JSON::Any)
          calls = {} of String => JSON::Any
          messages.each do |message|
            message.raw_content.try(&.as_a?).try(&.each do |item|
              calls[item["call_id"].as_s] = item if Chat.item_type(item) == type
            end)
          end
          calls
        end

        # Results of the calls a native tool asked the application to run
        # answer in that tool's own output item.
        def render_native_result(message : Message, messages : Array(Message),
                                 native : NativeCalls) : Array(JSON::Any)?
          return render_computer_result(message, messages) if native.computer.includes?(message.tool_call_id)

          if shell = shell_call_id(message, native.shell)
            return render_shell_result(message, messages, native.shell[shell])
          end

          [render_patch_result(message)] if native.patch.has_key?(message.provider_call_id)
        end

        def system_input_items?(messages : Array(Message), *, caching : Caching = nil) : Bool
          messages.any? { |message| system_input_item?(message, caching: caching) }
        end

        def system_input_item?(message : Message, *, caching : Caching = nil) : Bool
          message.role == "system" &&
            ((caching != false && message.cache_until_here?) || !message.attachments.empty?)
        end

        # The input items of one message. ruby_llm returns one item or an
        # Array of them and flattens at the call; here it is always an Array.
        def render_item(message : Message, *, caching : Caching = nil) : Array(JSON::Any)
          case message.role
          when "system"
            item = json(role: "system", content: render_content(message.content, message.attachments))
            item = inject_cache_breakpoint(item) if caching != false && message.cache_until_here?
            [JSON::Any.new(item)]
          when "tool"
            render_tool_items(message)
          when "assistant"
            render_assistant_items(message)
          else
            item = json(role: "user", content: render_content(message.content, message.attachments))
            item = inject_cache_breakpoint(item) if caching != false && message.cache_until_here?
            [JSON::Any.new(item)]
          end
        end

        # Marks the last content part of *item* as a cache breakpoint.
        def inject_cache_breakpoint(item : Payload) : Payload
          content = item["content"]?
          parts = cache_breakpoint_parts(content.try(&.as_a?) || content.try(&.as_s?))
          last = parts.try(&.last?).try(&.as_h?)
          return item unless parts && last

          parts[-1] = JSON::Any.new(last.merge(json(prompt_cache_breakpoint: {mode: "explicit"})))
          item.merge({"content" => JSON::Any.new(parts)})
        end

        private def cache_breakpoint_parts(content : ChatCompletions::Media::Content) : Array(JSON::Any)?
          case content
          when Array  then content.dup
          when String then content.empty? ? nil : [json_value({type: "input_text", text: content})]
          end
        end

        # Function call outputs are text-only on the wire, so tool attachments
        # ride a user item spliced in right after the result.
        def render_tool_items(message : Message) : Array(JSON::Any)
          if raw = message.raw_content
            return raw.as_a? || [raw]
          end

          items = [json_value({
            type:    "function_call_output",
            call_id: message.provider_call_id,
            output:  render_content(message.content),
          })]

          unless message.attachments.empty?
            items << render_attachment_item("Attachments from tool call #{message.provider_call_id}:",
              message.attachments)
          end

          items
        end

        def render_attachment_item(label : String, attachments : Array(Attachment)) : JSON::Any
          parts = [json_value({type: "input_text", text: label})]
          rendered = render_content(nil, attachments)
          parts.concat(rendered) if rendered.is_a?(Array)
          json_value({role: "user", content: parts})
        end

        # Assistant output is text-only on the wire, so the attachments of a
        # replayed assistant turn ride a user item spliced in after it.
        def render_assistant_items(message : Message) : Array(JSON::Any)
          # Turns that used server tools replay their output items verbatim,
          # reasoning and tool results included, as stateless chaining expects.
          if replayed = replayed_output(message)
            return replayed.as_a? || [replayed]
          end

          items = [] of JSON::Any
          thinking = message.thinking
          items << render_reasoning_item(thinking) if thinking && own_signature(message)
          items << render_output_item(message) unless empty_content?(message.content)
          items.concat(render_function_call_items(message.tool_calls)) if message.tool_call?
          unless message.attachments.empty?
            items << render_attachment_item("Attachments from the assistant:", message.attachments)
          end
          items
        end

        def render_reasoning_item(thinking : Thinking) : JSON::Any
          text = thinking.text
          json_value({
            type:              "reasoning",
            summary:           text ? [{type: "summary_text", text: text}] : [] of JSON::Any,
            encrypted_content: thinking.signature,
          })
        end

        def replayed_output(message : Message) : JSON::Any?
          Protocol::ReplayedArguments.blank(message.raw_content, message, id: %w[call_id id], arguments: "arguments",
            empty: JSON::Any.new("{}"))
        end

        def render_function_call_items(tool_calls : Enumerable(ToolCall)) : Array(JSON::Any)
          tool_calls.map do |call|
            JSON::Any.new(compact(json(
              type: "function_call",
              call_id: call.provider_call_id,
              name: call.name,
              namespace: call.namespace,
              arguments: call.arguments.to_json
            )))
          end
        end

        def render_output_item(message : Message) : JSON::Any
          JSON::Any.new(compact(json(role: "assistant", content: [{type: "output_text", text: message.content}],
            phase: message.phase)))
        end

        def empty_content?(content : String?) : Bool
          content.nil? || content.strip.empty?
        end

        def self.parse_output_text(output : Array(JSON::Any)) : String?
          texts = text_messages(output).map do |message|
            (message["content"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |part|
              key = MESSAGE_TEXT_KEYS[item_type(part)]?
              text = key ? Support::JSONValue.string?(part[key]?) : nil
              CitationMarkers.strip(text).first if text
            end.join
          end

          texts.empty? ? nil : texts.join(MESSAGE_SEPARATOR)
        end

        # :ditto:
        def parse_output_text(output : Array(JSON::Any)) : String?
          Chat.parse_output_text(output)
        end

        def self.text_messages(output : Array(JSON::Any)) : Array(JSON::Any)
          output.select { |item| text_message?(item) }
        end

        # :nodoc:
        def self.text_message?(item : JSON::Any) : Bool
          item_type(item) == "message" &&
            (item["content"]?.try(&.as_a?) || [] of JSON::Any).any? do |part|
              MESSAGE_TEXT_KEYS.has_key?(item_type(part))
            end
        end

        # :ditto:
        def text_messages(output : Array(JSON::Any)) : Array(JSON::Any)
          Chat.text_messages(output)
        end

        def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        def parse_finish_reason(data : JSON::Any) : String?
          normalize_finish_reason(
            Support::JSONValue.string?(Support::JSONValue.dig?(data, "incomplete_details", "reason")) ||
            parse_completed_reason(data))
        end

        def parse_completed_reason(data : JSON::Any) : String?
          return unless data.as_h?.try(&.["status"]?).try(&.as_s?) == "completed"

          output = data["output"]?.try(&.as_a?) || [] of JSON::Any
          calls = output.any? { |item| CLIENT_CALL_ITEM_TYPES.includes?(Chat.item_type(item)) } ||
                  local_shell_output?(output)
          return "function_call" if calls

          program_paused?(output) ? "pause_turn" : "completed"
        end

        # A program can finish without the model's answer, which then comes
        # from a request that continues the turn, unless the response asks the
        # application to approve a call first.
        def program_paused?(output : Array(JSON::Any)) : Bool
          types = output.map { |item| Chat.item_type(item) }
          types.includes?("program_output") && !types.includes?("message") && !types.includes?("mcp_approval_request")
        end

        def parse_function_calls(output : Array(JSON::Any), *, response : Transport::Response? = nil,
                                 finish_reason : String? = nil) : Hash(ToolCall::Collection::Key, ToolCall)?
          calls = output.select { |item| Chat.item_type(item) == "function_call" }
          return nil if calls.empty?

          ToolCall.index(calls.map do |call|
            ToolCall.new(
              **ToolCall.parse_arguments(call["arguments"]?, response: response, finish_reason: finish_reason),
              provider_call_id: Support::JSONValue.string?(call["call_id"]?),
              name: Support::JSONValue.string?(call["name"]?),
              namespace: Support::JSONValue.string?(call["namespace"]?)
            )
          end, by: "provider_call_id")
        end

        def parse_reasoning_summary(output : Array(JSON::Any)) : String?
          texts = output.select { |item| Chat.item_type(item) == "reasoning" }.flat_map do |item|
            (item["summary"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |part|
              Support::JSONValue.string?(part.as_h?.try(&.["text"]?))
            end
          end

          texts.empty? ? nil : texts.join("\n\n")
        end

        def parse_reasoning_signature(output : Array(JSON::Any)) : String?
          reasoning = output.find { |item| Chat.item_type(item) == "reasoning" }
          Support::JSONValue.string?(reasoning.try(&.["encrypted_content"]?))
        end

        private def provider_file_references? : Bool
          true
        end

        private def provider_file_attachable?(attachment : Attachment) : Bool
          attachment.pdf? || attachment.document?
        end
      end
    end
  end
end
