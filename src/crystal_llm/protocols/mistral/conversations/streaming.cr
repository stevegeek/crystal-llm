# ported from lib/ruby_llm/protocols/mistral/conversations/streaming.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    module Mistral
      class Conversations < ChatCompletions
        # :nodoc:
        module Streaming
          ENTRY_FIELDS   = %w[id model name tool_call_id confirmation_status function info]
          MESSAGE_FIELDS = %w[id model role]

          @conversation_output : Hash(Int64, Hash(String, JSON::Any)) = {} of Int64 => Hash(String, JSON::Any)
          @conversation_response : Hash(String, JSON::Any) = {
            "object" => JSON::Any.new("conversation.response"),
          }

          def stream_response(payload : Hash(String, JSON::Any),
                              additional_headers : Hash(String, String) = {} of String => String,
                              &block : Chunk ->) : Message
            @conversation_output = {} of Int64 => Hash(String, JSON::Any)
            @conversation_response = {"object" => JSON::Any.new("conversation.response")}
            @stream_finished = false
            received = false
            url = completion_url
            response = stream_events(url, payload, additional_headers) do |data|
              received = true
              block.call(build_chunk(data))
            end
            require_finished_stream(response, received)

            parse_completion_body(JSON::Any.new(streamed_conversation_response), raw: response).not_nil!
          end

          def build_chunk(data : Hash(String, JSON::Any)) : Chunk
            case data["type"]?.try(&.as_s?)
            when "conversation.response.done"
              @stream_finished = true
              @conversation_response["usage"] = data["usage"]? || JSON::Any.new(nil)
              return final_conversation_chunk
            when "conversation.response.error"
              raise_conversation_error(data)
            when "message.output.delta"
              return conversation_text_chunk(data)
            when "function.call.delta", "tool.execution.started", "tool.execution.delta", "tool.execution.done"
              accumulate_conversation_entry(data)
            end
            Chunk.new(role: "assistant", content: nil)
          end

          private def raise_conversation_error(data : Hash(String, JSON::Any)) : NoReturn
            code = data["code"]? || JSON::Any.new(nil)
            message = truthy_value(data["message"]?)
            raise Error.new("Mistral conversation failed", provider: @provider.slug) unless message

            body = json_value({error: {code: code, message: message}})
            status = code.as_i64?
            raise_stream_error(body.to_json, body, nil) if status && status.in?(400..599)
            raise Error.new(provider_message: conversation_text(message), provider: @provider.slug,
              redact: @config.redact_error_messages)
          end

          private def streamed_conversation_response : Hash(String, JSON::Any)
            outputs = @conversation_output.to_a.sort_by!(&.first).map { |(_, entry)| JSON::Any.new(entry) }
            @conversation_response.merge({"outputs" => JSON::Any.new(outputs)})
          end

          private def accumulate_conversation_entry(data : Hash(String, JSON::Any)) : Nil
            type = data["type"].as_s.chomp(".delta").chomp(".started").chomp(".done")
            entry = (@conversation_output[conversation_index(data, "output_index")] ||= {
              "type" => JSON::Any.new(type), "arguments" => JSON::Any.new(""),
            })
            entry.merge!(data.select(ENTRY_FIELDS))
            entry["arguments"] = JSON::Any.new(entry["arguments"].as_s + conversation_text(data["arguments"]?))
          end

          private def conversation_text_chunk(data : Hash(String, JSON::Any)) : Chunk
            entry = (@conversation_output[conversation_index(data, "output_index")] ||= {
              "type" => JSON::Any.new("message.output"), "content" => JSON::Any.new([] of JSON::Any),
            })
            entry.merge!(data.select(MESSAGE_FIELDS))
            content = data["content"]? || JSON::Any.new(nil)
            part = if text = content.as_s?
                     JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new(text)})
                   else
                     content
                   end
            merge_conversation_part(entry["content"].as_a, conversation_index(data, "content_index").to_i, part)
            parsed = Protocols::Mistral::Content::Parsed.new
            parse_conversation_parts(JSON::Any.new([part]), parsed)
            Chunk.new(role: "assistant", content: parsed.content,
              model: Support::JSONValue.string?(data["model"]?),
              thinking: Thinking.build(text: parsed.thinking_text))
          end

          private def conversation_index(data : Hash(String, JSON::Any), key : String) : Int64
            Support::JSONValue.integer?(data[key]?) || 0_i64
          end

          private def merge_conversation_part(parts : Array(JSON::Any), index : Int32, part : JSON::Any) : Nil
            existing = parts[index]?.try(&.as_h?)
            type = Support::JSONValue.dig?(part, "type").try(&.as_s?)
            if existing && type == "text"
              existing["text"] = JSON::Any.new(
                conversation_text(existing["text"]?) + conversation_text(Support::JSONValue.dig?(part, "text")))
            elsif existing && type == "thinking"
              existing["thinking"].as_a.concat(conversation_list(Support::JSONValue.dig?(part, "thinking")))
            else
              while parts.size <= index
                parts << JSON::Any.new(nil)
              end
              parts[index] = Support::Utils.deep_dup(part)
            end
          end

          private def final_conversation_chunk : Chunk
            message = parse_completion_body(JSON::Any.new(streamed_conversation_response), raw: nil).not_nil!
            Chunk.new(role: "assistant", content: nil, model: message.model, tokens: message.tokens,
              citations: message.citations, tool_calls: message.tool_calls,
              server_tool_calls: message.server_tool_calls, raw_content: message.raw_content,
              attachments: message.attachments, finish_reason: message.finish_reason)
          end
        end
      end
    end
  end
end
