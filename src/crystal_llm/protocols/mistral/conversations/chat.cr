# ported from lib/ruby_llm/protocols/mistral/conversations/chat.rb @ ruby_llm 2.2.3
require "digest/sha256"
require "json"

module CrystalLLM
  module Protocols
    module Mistral
      class Conversations < ChatCompletions
        # :nodoc:
        module Chat
          SERVER_TOOL_USAGE_NAMES = {
            "code_interpreter" => "code_execution", "document_library" => "file_search",
          }

          COMPLETION_ARGS = %w[temperature max_tokens response_format reasoning_effort tool_choice]

          def completion_url : String
            "conversations"
          end

          def render(messages : Array(Message), **options) : Payload
            payload = super(messages, **options)
            tools = json_list(payload["tools"]?).uniq
            payload["tools"] = JSON::Any.new(tools)
            confirmed = tools.any? do |tool|
              !json_list(Support::JSONValue.dig?(tool, "tool_configuration", "requires_confirmation")).empty?
            end
            if confirmed
              raise ArgumentError.new("Mistral hosted tool confirmations require provider conversation storage")
            end

            payload
          end

          def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                             stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                             thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                             tool_prefs : Payload? = nil) : Payload
            raise ArgumentError.new("Mistral has no thinking budget; use effort:") if thinking.try(&.budget)

            options = super(messages, tools: tools, temperature: temperature, model: model, stream: stream,
              max_output_tokens: max_output_tokens, schema: schema, thinking: thinking, citations: false,
              caching: nil, tool_prefs: tool_prefs)
            normalize_conversation_choice(options)
            if options["parallel_tool_calls"]?.try(&.raw) == false
              raise ArgumentError.new("Mistral Conversations does not accept calls: :one")
            end

            instructions = messages.select { |message| message.role == "system" }.join("\n\n", &.content.to_s)
            json(
              model: model.id,
              inputs: render_entries(messages),
              instructions: instructions,
              completion_args: options.select(COMPLETION_ARGS),
              tools: options["tools"]? || [] of JSON::Any,
              store: false,
              stream: stream
            )
          end

          def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
            output = data.as_h["outputs"].as_a
            content = parse_conversation_content(output)
            calls = parse_conversation_calls(output, raw: raw)
            response_model = output.compact_map { |entry| Support::JSONValue.dig?(entry, "model").try(&.as_s?) }.last? ||
                             @model.try(&.id)
            Message.new(
              **parse_conversation_usage(Support::JSONValue.dig?(data, "usage").try(&.as_h?) || Payload.new),
              role: "assistant", content: content.content, attachments: content.attachments,
              citations: content.citations, thinking: Thinking.build(text: content.thinking_text),
              tool_calls: calls, server_tool_calls: parse_conversation_steps(output),
              raw_content: JSON::Any.new(output), model: response_model,
              finish_reason: calls.empty? ? "stop" : "tool_calls", raw: raw
            )
          end

          private def normalize_conversation_choice(options : Payload) : Nil
            choice = options["tool_choice"]?
            if choice.try(&.as_h?)
              raise ArgumentError.new("Mistral Conversations supports :auto, :none, or :required for tool choice")
            end

            options["tool_choice"] = JSON::Any.new("any") if choice.try(&.as_s?) == "required"
          end

          private def render_entries(messages : Array(Message)) : Array(JSON::Any)
            entries = messages.reject { |message| message.role == "system" }
              .chunk_while { |previous, current| previous.tool_result? && current.tool_result? }
              .flat_map { |group| render_entry_group(group) }
              .to_a
            replayed = [] of JSON::Any
            entries.each_with_index { |entry, index| replayed.concat(replay_conversation_entry(entry, index)) }
            replayed
          end

          # Function results are text-only on the wire and a round's results
          # stay consecutive, so tool attachments ride a user entry after them.
          private def render_entry_group(group : Array(Message)) : Array(JSON::Any)
            carriers = group.select do |message|
              message.tool_result? && message.raw_content.nil? && !message.attachments.empty?
            end

            group.flat_map { |message| render_entry(message) } +
              carriers.map do |message|
                JSON::Any.new({"type" => JSON::Any.new("message.input")}.merge(tool_attachment_message(message)))
              end
          end

          private def render_entry(message : Message) : Array(JSON::Any)
            raw_content = message.raw_content
            if raw_content && conversation_entries?(raw_content)
              Protocol::ReplayedArguments.blank(raw_content.as_a, message, id: "tool_call_id",
                arguments: "arguments", empty: JSON::Any.new("{}"))
            elsif message.tool_result?
              [json_value({type: "function.result", tool_call_id: message.provider_call_id,
                           result: message.content.to_s})]
            else
              render_conversation_message(message)
            end
          end

          private def conversation_entries?(content : JSON::Any) : Bool
            entries = content.as_a?
            return false unless entries

            entries.all? { |entry| entry.as_h?.try { |fields| Support::JSONValue.truthy?(fields["type"]?) } || false }
          end

          # A rendered entry carries none of the fields this drops, so it
          # passes through as it is.
          private def replay_conversation_entry(entry : JSON::Any, index : Int32) : Array(JSON::Any)
            fields = entry.as_h
            type = fields["type"]?.try(&.as_s?)
            return replay_conversation_execution(fields, index) if type == "tool.execution"

            result = fields.reject("id", "object", "created_at", "completed_at")
            if type == "message.output" && (parts = fields["content"]?.try(&.as_a?))
              result["content"] = JSON::Any.new(parts.map do |part|
                next part unless Support::JSONValue.dig?(part, "type").try(&.as_s?) == "tool_reference"

                title = conversation_text(Support::JSONValue.dig?(part, "title"))
                url = conversation_text(Support::JSONValue.dig?(part, "url"))
                json_value({type: "text", text: "[#{title}](#{url})"})
              end)
            end
            [JSON::Any.new(result)]
          end

          private def replay_conversation_execution(entry : Hash(String, JSON::Any), index : Int32) : Array(JSON::Any)
            identity = truthy_value(entry["id"]?).try { |id| conversation_text(id) } || "#{index}:#{entry.to_json}"
            id = truthy_value(entry["tool_call_id"]?) || JSON::Any.new(Digest::SHA256.hexdigest(identity)[0, 9])
            info = entry["info"]?
            details = info.try(&.as_h?)
            result = details && details.has_key?("result") ? details["result"] : info
            text = result.try(&.as_s?) || (result || JSON::Any.new(nil)).to_json
            [
              json_value({type: "function.call", tool_call_id: id,
                          name: truthy_value(entry["function"]?) || entry["name"]?, arguments: entry["arguments"]?}),
              json_value({type: "function.result", tool_call_id: id, result: text}),
            ]
          end

          private def render_conversation_message(message : Message) : Array(JSON::Any)
            entries = [] of JSON::Any
            if message.content || !message.attachments.empty?
              entries << json_value({type: "message.input", role: message.role,
                                     content: render_message_content(message)})
            end
            message.tool_calls.each_value do |call|
              entries << json_value({type: "function.call", tool_call_id: call.provider_call_id, name: call.name,
                                     arguments: call.arguments.to_json})
            end
            entries
          end

          private def parse_conversation_calls(output : Array(JSON::Any), *,
                                               raw : Message::Raw?) : Hash(ToolCall::Collection::Key, ToolCall)
            confirming = output.any? do |entry|
              conversation_field(entry, "type") == "function.call" &&
                conversation_field(entry, "confirmation_status") == "pending"
            end
            if confirming
              raise Error.new("Mistral returned a hosted tool confirmation that requires provider conversation storage",
                response: raw.as?(Transport::Response))
            end

            calls = output.select { |entry| pending_conversation_call?(entry) }.map do |entry|
              json_value({id: Support::JSONValue.dig?(entry, "tool_call_id"), type: "function",
                          function: entry.as_h.select("name", "arguments")})
            end
            parse_tool_calls(JSON::Any.new(calls), response: raw.as?(Transport::Response),
              finish_reason: "tool_calls") || {} of ToolCall::Collection::Key => ToolCall
          end

          private def pending_conversation_call?(entry : JSON::Any) : Bool
            conversation_field(entry, "type") == "function.call" &&
              Support::JSONValue.dig?(entry, "confirmation_status").nil?
          end

          private def parse_conversation_steps(output : Array(JSON::Any)) : Array(ServerToolCall)
            output.compact_map do |entry|
              type = conversation_field(entry, "type")
              next unless type == "tool.execution" || (type == "function.call" && !pending_conversation_call?(entry))

              ServerToolCall.new(type: type.to_s, name: conversation_field(entry, "name"),
                id: conversation_field(entry, "id"), input: Support::JSONValue.dig?(entry, "arguments"),
                result: Support::JSONValue.dig?(entry, "info"), raw: entry)
            end
          end

          private def parse_conversation_usage(usage : Hash(String, JSON::Any))
            prompt = Support::JSONValue.integer?(usage["prompt_tokens"]?)
            input = prompt && prompt + (Support::JSONValue.integer?(usage["connector_tokens"]?) || 0_i64)
            {
              input_tokens:    input,
              output_tokens:   Support::JSONValue.integer?(usage["completion_tokens"]?),
              server_tool_use: parse_connector_usage(usage["connectors"]?),
            }
          end

          private def parse_connector_usage(connectors : JSON::Any?) : Hash(String, JSON::Any)
            (connectors.try(&.as_h?) || Payload.new).transform_keys do |connector|
              "#{SERVER_TOOL_USAGE_NAMES.fetch(connector, connector)}_requests"
            end
          end
        end
      end
    end
  end
end
