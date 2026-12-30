# ported from lib/ruby_llm/protocols/mistral/multi_completion.rb @ ruby_llm 2.2.3
require "json"
require "./content"

module CrystalLLM
  module Protocols
    module Mistral
      # The turns Mistral's default chat API answers with several messages:
      # the calls of the tools it ran itself, their results, and the answer.
      #
      # :nodoc:
      module MultiCompletion
        include Mistral::Content

        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["image_generation"] = Support::JSONValue.object(tool: {type: "image_generation"})
          aliases["mcp"] = Support::JSONValue.object(tool: {type: "connector"})
          aliases
        end

        @multi_messages : Hash(Int64, Hash(String, JSON::Any)) = {} of Int64 => Hash(String, JSON::Any)
        @multi_usage : Hash(String, JSON::Any) = {} of String => JSON::Any
        @multi_finish_reason : String? = nil
        @multi_model : String? = nil

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          messages = Support::JSONValue.dig?(data, "choices", 0, "messages").try(&.as_a?)
          return super unless messages

          parse_multi_message(data, messages, raw: raw)
        end

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          hosted = json_list(payload["tools"]?).any? do |tool|
            Support::JSONValue.string?(Support::JSONValue.dig?(tool, "type")) != "function"
          end
          return super(payload, additional_headers, &block) unless hosted

          @multi_messages = {} of Int64 => Hash(String, JSON::Any)
          @multi_usage = {} of String => JSON::Any
          @multi_finish_reason = nil
          received = false
          url = completion_url
          response = stream_events(url, payload, additional_headers) do |data|
            received = true
            block.call(build_multi_chunk(data))
          end
          @stream_finished = !@multi_finish_reason.nil?
          require_finished_stream(response, received)

          message = parse_completion_body(JSON::Any.new(multi_response), raw: response).not_nil!
          block.call(Chunk.new(role: "assistant", content: nil, tokens: message.tokens, model: message.model,
            citations: message.citations, server_tool_calls: message.server_tool_calls,
            tool_calls: message.tool_calls, raw_content: message.raw_content,
            attachments: message.attachments, finish_reason: message.finish_reason))
          message
        end

        private def render_message_group(group : Array(Message), *,
                                         caching : Protocol::Caching = nil) : Array(Protocol::Payload)
          content = group.first.raw_content.try(&.as_a?)
          replayed = group.size == 1 && content && content.all? do |entry|
            fields = entry.as_h?
            fields && Support::JSONValue.truthy?(fields["role"]?) && !Support::JSONValue.truthy?(fields["type"]?)
          end
          return super unless content && replayed

          ids = Protocol::ReplayedArguments.malformed_call_ids(group.first)
          content.map { |entry| replayed_multi_entry(entry.as_h.reject("index"), ids) }
        end

        private def replayed_multi_entry(entry : Protocol::Payload, malformed_ids : Array(String)) : Protocol::Payload
          calls = entry["tool_calls"]?.try(&.as_a?)
          return entry if malformed_ids.empty? || calls.nil?

          blanked = calls.map do |call|
            id = Support::JSONValue.dig?(call, "id").try(&.as_s?)
            next call unless id && malformed_ids.includes?(id)

            function = Support::JSONValue.dig?(call, "function").try(&.as_h?) || Protocol::Payload.new
            JSON::Any.new(call.as_h.merge(
              {"function" => JSON::Any.new(function.merge({"arguments" => JSON::Any.new("{}")}))}))
          end
          entry.merge({"tool_calls" => JSON::Any.new(blanked)})
        end

        private def multi_content(messages : Array(JSON::Any)) : Protocols::Mistral::Content::Parsed
          output = messages.compact_map do |message|
            fields = message.as_h?
            next unless fields && fields["role"]?.try(&.as_s?) == "assistant"

            JSON::Any.new(fields.merge({"type" => JSON::Any.new("message.output")}))
          end
          parse_conversation_content(output)
        end

        private def multi_pending_calls(calls : Array(JSON::Any), results : Hash(String, JSON::Any), *,
                                        raw : Message::Raw?) : Array(JSON::Any)
          pending = calls.reject { |call| results.has_key?(multi_call_id(call)) }
          hosted = pending.any? do |call|
            Support::JSONValue.truthy?(Support::JSONValue.dig?(call, "metadata", "tool_type")) ||
              Support::JSONValue.truthy?(Support::JSONValue.dig?(call, "metadata", "integration_id"))
          end
          if hosted
            raise Error.new("Mistral returned an unfinished hosted tool call on Chat Completions",
              response: raw.as?(Transport::Response))
          end

          pending
        end

        private def parse_multi_message(data : JSON::Any, messages : Array(JSON::Any), *,
                                        raw : Message::Raw?) : Message
          content = multi_content(messages)
          results = {} of String => JSON::Any
          messages.each do |message|
            next unless Support::JSONValue.dig?(message, "role").try(&.as_s?) == "tool"

            results[Support::JSONValue.string?(Support::JSONValue.dig?(message, "tool_call_id")).to_s] = message
          end
          calls = messages.flat_map { |message| json_list(Support::JSONValue.dig?(message, "tool_calls")) }
          pending = multi_pending_calls(calls, results, raw: raw)
          attachments = content.attachments + parse_multi_images(calls, results)
          usage = Support::JSONValue.dig?(data, "usage").try(&.as_h?) || {} of String => JSON::Any
          Message.new(role: "assistant", content: content.content,
            thinking: Thinking.build(text: content.thinking_text),
            attachments: attachments.uniq(&.source), citations: content.citations,
            tool_calls: parse_tool_calls(JSON::Any.new(pending), response: raw.as?(Transport::Response),
              finish_reason: "tool_calls"),
            server_tool_calls: parse_multi_steps(calls, results), raw_content: JSON::Any.new(messages),
            input_tokens: input_tokens(usage), output_tokens: output_tokens(usage),
            cache_read_tokens: cache_read_tokens(usage),
            model: Support::JSONValue.string?(Support::JSONValue.dig?(data, "model")), raw: raw,
            finish_reason: normalize_finish_reason(Support::JSONValue.dig?(data, "choices", 0, "finish_reason")))
        end

        private def parse_multi_images(calls : Array(JSON::Any), results : Hash(String, JSON::Any)) : Array(Attachment)
          calls.compact_map do |call|
            result = results[multi_call_id(call)]?
            next unless result
            next unless Support::JSONValue.dig?(call, "metadata", "tool_type").try(&.as_s?) == "image"

            parse_generated_image(Support::JSONValue.dig?(result, "content"))
          end
        end

        private def parse_multi_steps(calls : Array(JSON::Any), results : Hash(String, JSON::Any)) : Array(ServerToolCall)
          calls.compact_map do |call|
            result = results[multi_call_id(call)]?
            next unless result

            ServerToolCall.new(
              type: Support::JSONValue.string?(Support::JSONValue.dig?(result, "role")).to_s,
              id: Support::JSONValue.dig?(call, "id").try(&.as_s?),
              name: Support::JSONValue.dig?(call, "function", "name").try(&.as_s?),
              input: Support::JSONValue.presence(Support::JSONValue.dig?(call, "function", "arguments")),
              result: Support::JSONValue.presence(Support::JSONValue.dig?(result, "content")), raw: result)
          end
        end

        private def multi_call_id(call : JSON::Any) : String
          Support::JSONValue.string?(Support::JSONValue.dig?(call, "id")).to_s
        end

        private def build_multi_chunk(data : Hash(String, JSON::Any)) : Chunk
          @multi_model = Support::JSONValue.string?(data["model"]?)
          if usage = truthy_value(data["usage"]?)
            @multi_usage[Support::JSONValue.string?(data["id"]?).to_s] = usage
          end
          choice = Support::JSONValue.dig?(data, "choices", 0).try(&.as_h?) || {} of String => JSON::Any
          delta = choice["delta"]?.try(&.as_h?) || {} of String => JSON::Any
          index = Support::JSONValue.integer?(delta["index"]?) || 0_i64
          @multi_finish_reason = nil unless @multi_messages.has_key?(index)
          entry = (@multi_messages[index] ||= {
            "content"    => JSON::Any.new([] of JSON::Any),
            "tool_calls" => JSON::Any.new([] of JSON::Any),
          })
          %w[role tool_call_id metadata].each { |key| delta[key]?.try { |value| entry[key] = value } }
          append_multi_content(entry, delta["content"]?)
          append_multi_calls(entry, delta["tool_calls"]?)
          truthy_value(choice["finish_reason"]?).try do |reason|
            @multi_finish_reason = Support::JSONValue.string?(reason)
          end
          content, thinking = nil, nil
          if entry["role"]?.try(&.as_s?) == "assistant"
            content, thinking = parse_content_and_thinking(delta["content"]?)
          end
          Chunk.new(role: "assistant", content: content, thinking: Thinking.build(text: thinking),
            model: Support::JSONValue.string?(data["model"]?), tokens: multi_tokens(data))
        end

        private def multi_tokens(data : Hash(String, JSON::Any)) : Tokens?
          return unless truthy_value(data["usage"]?)

          usage = multi_usage
          Tokens.new(input: input_tokens(usage), output: output_tokens(usage), cache_read: cache_read_tokens(usage))
        end

        private def append_multi_content(entry : Hash(String, JSON::Any), content : JSON::Any?) : Nil
          return if content.nil? || content.raw.nil?

          parts = entry["content"].as_a
          if text = content.as_s?
            parts << JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(text)})
          else
            parts.concat(content.as_a)
          end
        end

        private def append_multi_calls(entry : Hash(String, JSON::Any), calls : JSON::Any?) : Nil
          targets = entry["tool_calls"].as_a
          json_list(calls).each do |call|
            index = (Support::JSONValue.integer?(Support::JSONValue.dig?(call, "index")) || 0_i64).to_i
            while targets.size <= index
              targets << JSON::Any.new(nil)
            end
            if targets[index].raw.nil?
              targets[index] = JSON::Any.new(
                {"function" => JSON::Any.new({"arguments" => JSON::Any.new("")} of String => JSON::Any)})
            end
            target = targets[index].as_h
            %w[id type metadata].each do |key|
              Support::JSONValue.dig?(call, key).try { |value| target[key] = value }
            end
            function = target["function"].as_h
            if name = truthy_value(Support::JSONValue.dig?(call, "function", "name"))
              function["name"] = name
            end
            fragment = Support::JSONValue.dig?(call, "function", "arguments")
            function["arguments"] = JSON::Any.new(function["arguments"].as_s + multi_fragment(fragment))
          end
        end

        # Ruby's `to_s` of an argument fragment.
        private def multi_fragment(fragment : JSON::Any?) : String
          return "" if fragment.nil? || fragment.raw.nil?

          fragment.as_s? || fragment.to_json
        end

        private def multi_response : Hash(String, JSON::Any)
          json(model: @multi_model, usage: multi_usage,
            choices: [{messages: multi_messages, finish_reason: @multi_finish_reason}])
        end

        private def multi_usage : Hash(String, JSON::Any)
          usages = @multi_usage.values
          usage = {} of String => JSON::Any
          %w[prompt_tokens completion_tokens total_tokens].each do |key|
            usage[key] = JSON::Any.new(usages.sum { |value| Support::JSONValue.integer?(Support::JSONValue.dig?(value, key)) || 0_i64 })
          end
          cached = usages.sum do |value|
            Support::JSONValue.integer?(Support::JSONValue.dig?(value, "prompt_tokens_details", "cached_tokens")) || 0_i64
          end
          usage["prompt_tokens_details"] = json_value({cached_tokens: cached})
          usage
        end

        private def multi_messages : Array(JSON::Any)
          @multi_messages.to_a.sort_by!(&.first).map do |(_, entry)|
            message = entry.reject { |key, value| key == "tool_calls" && value.as_a.empty? }
            parts = message["content"].as_a
            if message["role"]?.try(&.as_s?) == "tool" &&
               parts.all? { |part| Support::JSONValue.dig?(part, "type").try(&.as_s?) == "text" }
              message["content"] = JSON::Any.new(parts.join { |part| multi_fragment(Support::JSONValue.dig?(part, "text")) })
            end
            JSON::Any.new(message)
          end
        end
      end
    end
  end
end
