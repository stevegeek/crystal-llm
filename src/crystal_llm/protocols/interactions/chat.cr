# ported from lib/ruby_llm/protocols/interactions/chat.rb @ ruby_llm 2.2.3
require "json"
require "../gemini/tools"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Chat methods of the Gemini Interactions API.
      #
      # Divergences from ruby_llm:
      # - `parse_completion_body` keeps the seam's signature; the form that
      #   takes `model:` and `cost:` is an overload beside it.
      # - A grounding tool count without a count is left out of
      #   `server_tool_use`, where ruby_llm keeps it as nil.
      #
      # :nodoc:
      module Chat
        FINISH_REASONS          = {"completed" => "stop", "requires_action" => "tool_calls", "incomplete" => "max_tokens"}
        SERVER_TOOL_USAGE_NAMES = {"google_search" => "web_search"}

        # The statuses of an interaction that produced a turn.
        TURN_STATUSES = %w[completed requires_action incomplete]

        # What `parse_interaction_usage` returns, ready to splat into
        # `Message.new`.
        alias Usage = NamedTuple(input_tokens: Int64?, output_tokens: Int64?, cache_read_tokens: Int64?,
          thinking_tokens: Int64?)

        private def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        def completion_url : String
          "interactions"
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          ensure_interaction_carries(messages, caching)
          config = compact(json(temperature: temperature, max_output_tokens: max_output_tokens))
          config.merge!(render_interaction_thinking(thinking)) if thinking
          choice = Support::JSONValue.string?(tool_prefs.try(&.["choice"]?))
          config["tool_choice"] = render_interaction_choice(choice) if choice
          payload = json(
            model: model.id, input: render_interaction_input(messages), stream: stream, store: false,
            system_instruction: messages.select { |message| message.role == "system" }.map(&.content.to_s).join("\n\n"),
            generation_config: config, tools: render_interaction_tools(tools)
          )
          if schema
            payload["response_format"] = json_value({type: "text", mime_type: "application/json",
                                                     schema: schema["schema"]?})
          end
          payload
        end

        private def ensure_interaction_carries(messages : Array(Message), caching : Caching) : Nil
          if caching.is_a?(Hash) && Support::JSONValue.truthy?(caching["id"]?)
            raise ArgumentError.new("Gemini Interactions does not accept a cached content id")
          end

          attachment = messages.select { |message| message.role == "system" }.flat_map(&.attachments).first?
          raise UnsupportedAttachmentError.new(attachment.mime_type) if attachment
        end

        private def render_interaction_thinking(thinking : Thinking::Config) : Payload
          if thinking.disabled? || thinking.budget.try(&.zero?)
            raise ArgumentError.new("Gemini Interactions does not expose a thinking-off control")
          end
          if thinking.budget
            raise ArgumentError.new("Gemini Interactions accepts thinking effort, not a token budget")
          end

          compact(json(thinking_level: thinking.effort,
            thinking_summaries: render_interaction_summaries(thinking.display)))
        end

        private def render_interaction_summaries(display : String?) : String
          unless display.nil? || display == "summarized" || display == "omitted"
            raise ArgumentError.new("Gemini Interactions thinking display must be summarized or omitted")
          end

          display == "omitted" ? "none" : "auto"
        end

        # Gemini requires a signature on the first call of each step in the
        # current turn, which starts at the last user message.
        private def render_interaction_input(messages : Array(Message)) : Array(JSON::Any)
          calls = {} of String? => ToolCall
          messages.each { |message| message.tool_calls.each { |call| calls[call.id] = call } }
          turn_start = messages.rindex { |message| message.role == "user" }
          input = [] of JSON::Any
          messages.each_with_index do |message, index|
            next if message.role == "system"

            input.concat(render_interaction_turn(message, calls, current: turn_start.nil? || index > turn_start))
          end
          input
        end

        private def render_interaction_turn(message : Message, calls : Hash(String?, ToolCall), *,
                                            current : Bool) : Array(JSON::Any)
          raw_content = message.raw_content
          if raw_content && interaction_state?(raw_content)
            steps = Support::JSONValue.dig?(raw_content, "response", "steps").try(&.as_a?) || [] of JSON::Any
            steps = Protocol::ReplayedArguments.blank(steps, message, id: "id", arguments: "arguments",
              empty: JSON::Any.new({} of String => JSON::Any))
            render_interaction_history(steps, current: current)
          elsif message.tool_result?
            [render_interaction_result(message, calls)]
          else
            render_interaction_message(message, current: current)
          end
        end

        private def render_interaction_result(message : Message, calls : Hash(String?, ToolCall)) : JSON::Any
          JSON::Any.new(compact(json(
            type: "function_result", call_id: message.provider_call_id,
            name: calls[message.tool_call_id]?.try(&.name),
            result: render_interaction_content(message.content, message.attachments)
          )))
        end

        private def render_interaction_history(steps : Array(JSON::Any), *, current : Bool) : Array(JSON::Any)
          answered = interaction_answered_calls(steps)
          steps.compact_map do |step|
            fields = step.as_h?
            next step unless fields

            if interaction_step_type(step) == "model_output"
              render_interaction_output(fields)
            elsif replayed_unsigned?(step, answered, current: current)
              JSON::Any.new(fields.reject("signature"))
            else
              step
            end
          end
        end

        private def replayed_unsigned?(step : JSON::Any, answered : Array(String), *, current : Bool) : Bool
          type = interaction_step_type(step).to_s
          id = interaction_field(step, "id").try(&.as_s?) || interaction_field(step, "call_id").try(&.as_s?)
          type.starts_with?("mcp_server_") || (!id.nil? && answered.includes?(id)) ||
            (@unsigned_thoughts && type == "thought" && !current)
        end

        private def render_interaction_output(step : Hash(String, JSON::Any)) : JSON::Any?
          content = (step["content"]?.try(&.as_a?) || [] of JSON::Any).reject do |part|
            interaction_step_type(part) == "text" &&
              Support::JSONValue.string?(interaction_field(part, "text")).to_s.empty?
          end
          JSON::Any.new(step.merge({"content" => JSON::Any.new(content)})) unless content.empty?
        end

        private def render_interaction_message(message : Message, *, current : Bool) : Array(JSON::Any)
          steps = [] of JSON::Any
          content = render_interaction_content(message.content, message.attachments)
          unless content.empty?
            steps << json_value({type: message.role == "assistant" ? "model_output" : "user_input", content: content})
          end
          message.tool_calls.each_with_index do |call, position|
            signature = call.thought_signature ||
                        (current && position.zero? ? Gemini::Tools::PLACEHOLDER_SIGNATURE : nil)
            steps << JSON::Any.new(compact(json(type: "function_call", id: call.provider_call_id, name: call.name,
              arguments: call.arguments, signature: signature)))
          end
          steps
        end

        private def interaction_state?(content : JSON::Any?) : Bool
          Support::JSONValue.dig?(content, "response", "object").try(&.as_s?) == "interaction"
        end

        private def raise_failed_interaction(data : JSON::Any, raw : Message::Raw?) : NoReturn
          response = raw.as?(Transport::Response)
          message = interaction_error_messages(data).join("; ")
          if message.empty?
            status = Support::JSONValue.string?(data.as_h?.try(&.["status"]?))
            raise Error.new("Gemini interaction ended with status #{status}", response: response)
          end

          raise Error.new(provider_message: message, response: response, redact: @config.redact_error_messages)
        end

        # The messages of the errors an interaction recorded.
        private def interaction_error_messages(data : JSON::Any) : Array(String)
          errors = data.as_h?.try(&.["errors"]?).try(&.as_a?) || [] of JSON::Any
          errors.compact_map { |error| Support::JSONValue.string?(error.as_h?.try(&.["message"]?)) }
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          model = Support::JSONValue.string?(data.as_h?.try(&.["model"]?)) || @model.try(&.id)
          parse_completion_body(data, raw: raw, model: model, cost: nil)
        end

        # Reads an interaction as *model*'s turn, at *cost* when the caller
        # priced it.
        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?, model : String?,
                                  cost : Cost? = nil) : Message
          fields = data.as_h? || Payload.new
          status = fields["status"]?.try(&.as_s?)
          raise_failed_interaction(data, raw) unless status && TURN_STATUSES.includes?(status)

          response = raw.as?(Transport::Response)
          steps = fields["steps"]?.try(&.as_a?) || [] of JSON::Any
          content = parse_interaction_content(steps)
          calls = parse_interaction_calls(steps, response: response, finish_reason: finish_reasons[status]?)
          status = interaction_status(status, calls, steps)
          if status == "requires_action" && calls.empty?
            raise Error.new("Gemini interaction requires an unsupported action", response: response)
          end

          Message.new(
            **parse_interaction_usage(fields["usage"]?),
            role: "assistant", content: content[:text], attachments: content[:attachments],
            citations: content[:citations], thinking: parse_interaction_thinking(steps),
            tool_calls: calls, server_tool_calls: parse_interaction_server_calls(steps),
            raw_content: kept_interaction(fields, steps),
            model: model, raw: raw, cost: cost,
            finish_reason: interaction_finish_reason(status, calls),
            server_tool_use: parse_interaction_server_tool_use(fields["usage"]?)
          )
        end

        private def interaction_status(status : String, calls : Hash(ToolCall::Collection::Key, ToolCall),
                                       steps : Array(JSON::Any)) : String
          return status unless status == "requires_action" && calls.empty?
          return status if interaction_answered_calls(steps).empty?

          steps.any? { |step| interaction_step_type(step) == "model_output" } ? "completed" : status
        end

        private def parse_interaction_server_tool_use(usage : JSON::Any?) : Hash(String, Int64)
          counts = {} of String => Int64
          groundings = usage.try(&.as_h?).try(&.["grounding_tool_count"]?).try(&.as_a?) || [] of JSON::Any
          groundings.each do |grounding|
            tool = Support::JSONValue.string?(grounding.as_h?.try(&.["type"]?)).to_s
            count = Support::JSONValue.integer?(grounding.as_h?.try(&.["count"]?))
            counts["#{SERVER_TOOL_USAGE_NAMES.fetch(tool, tool)}_requests"] = count if count
          end
          counts
        end

        private def kept_interaction(data : Hash(String, JSON::Any), steps : Array(JSON::Any)) : JSON::Any
          kept = data.merge({"steps" => JSON::Any.new(steps.map { |step| without_search_suggestions(step) })})
          JSON::Any.new({"response" => JSON::Any.new(kept)})
        end

        private def interaction_finish_reason(status : String, calls : Hash(ToolCall::Collection::Key, ToolCall)) : String
          return "tool_calls" unless calls.empty?

          finish_reasons[status]
        end

        private def parse_interaction_thinking(steps : Array(JSON::Any)) : Thinking?
          thoughts = steps.select { |step| interaction_step_type(step) == "thought" }
          summaries = thoughts.flat_map { |step| interaction_field(step, "summary").try(&.as_a?) || [] of JSON::Any }
          text = summaries.compact_map { |part| Support::JSONValue.string?(part.as_h?.try(&.["text"]?)) }.join
          signature = thoughts.last?.try { |step| interaction_field(step, "signature") }
          Thinking.build(text: text.empty? ? nil : text, signature: Support::JSONValue.string?(signature))
        end

        private def parse_interaction_usage(usage : JSON::Any?) : Usage
          fields = usage.try(&.as_h?) || Payload.new
          prompt = Support::JSONValue.integer?(fields["total_input_tokens"]?)
          cached = Support::JSONValue.integer?(fields["total_cached_tokens"]?)
          thoughts = Support::JSONValue.integer?(fields["total_thought_tokens"]?)
          output = Support::JSONValue.integer?(fields["total_output_tokens"]?)
          tool_use = Support::JSONValue.integer?(fields["total_tool_use_tokens"]?) || 0_i64
          {
            input_tokens:      prompt.try { |count| {count + tool_use - (cached || 0_i64), 0_i64}.max },
            output_tokens:     output.try { |count| count + (thoughts || 0_i64) },
            cache_read_tokens: cached,
            thinking_tokens:   thoughts,
          }
        end
      end
    end
  end
end
