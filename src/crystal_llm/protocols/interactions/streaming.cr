# ported from lib/ruby_llm/protocols/interactions/streaming.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Streaming methods of the Gemini Interactions API. The events of a
      # stream rebuild the interaction step by step, and the Message is read
      # from the whole of it once it completes.
      #
      # :nodoc:
      module Streaming
        ERROR_STATUSES = {
          "invalid_request" => 400, "failed_precondition" => 400, "authentication" => 401,
          "payment_required" => 402, "permission_denied" => 403, "not_found" => 404,
          "rate_limit_exceeded" => 429, "quota_exceeded" => 429, "too_many_requests" => 429,
          "api_error" => 500, "service_unavailable" => 503, "deadline_exceeded" => 504,
        }

        MEDIA_DELTAS = %w[image audio video document]

        @interaction_steps : Hash(Int64, Hash(String, JSON::Any))? = nil
        @interaction_response : Hash(String, JSON::Any)? = nil
        @interaction_done = false

        def stream_response(payload : Hash(String, JSON::Any),
                            additional_headers : Hash(String, String) = {} of String => String,
                            &block : Chunk ->) : Message
          @interaction_steps = {} of Int64 => Hash(String, JSON::Any)
          @interaction_response = {} of String => JSON::Any
          @interaction_done = false
          url = completion_url
          response = stream_events(url, payload, additional_headers) { |data| block.call(build_chunk(data)) }
          unless @interaction_done
            raise Error.new("Gemini interaction stream ended before completion", response: response)
          end

          parse_completion_body(JSON::Any.new(streamed_interaction), raw: response).not_nil!
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          case data["event_type"]?.try(&.as_s?)
          when "interaction.created"
            interaction_response.merge!(data["interaction"].as_h)
          when "interaction.completed"
            @interaction_done = true
            interaction_response.merge!(data["interaction"].as_h)
            return final_interaction_chunk
          when "error"
            raise Error.new(Support::JSONValue.string?(Support::JSONValue.dig?(data, "error", "message")) ||
                            "Gemini interaction failed")
          when "step.start"
            interaction_steps[data["index"].as_i64] = Support::Utils.deep_dup(data["step"].as_h)
          when "step.delta"
            step = interaction_steps[data["index"].as_i64]
            return append_interaction_delta(step, data["delta"])
          end
          Chunk.new(role: "assistant", content: nil)
        end

        private def append_interaction_delta(step : Hash(String, JSON::Any), delta : JSON::Any) : Chunk
          case type = interaction_step_type(delta)
          when "text"
            text = interaction_field(delta, "text")
            append_interaction_text(step, Support::JSONValue.string?(text))
            return Chunk.new(role: "assistant", content: text.try(&.as_s?))
          when "text_annotation"
            append_interaction_text(step, "")
            part = interaction_step_content(step).last.as_h
            notes = part["annotations"]?.try(&.as_a?) || [] of JSON::Any
            notes << (delta.as_h["annotation"]? || JSON::Any.new(nil))
            part["annotations"] = JSON::Any.new(notes)
          when "thought_summary"
            summary = step["summary"]?.try(&.as_a?) || [] of JSON::Any
            summary << (delta.as_h["content"]? || JSON::Any.new(nil))
            step["summary"] = JSON::Any.new(summary)
            thought = Support::JSONValue.string?(Support::JSONValue.dig?(delta, "content", "text"))
            return Chunk.new(role: "assistant", content: nil, thinking: Thinking.build(text: thought))
          when "thought_signature"
            step["signature"] = delta.as_h["signature"]? || JSON::Any.new(nil)
          when "arguments_delta"
            written = step["arguments"]?.try(&.as_s?) || ""
            added = Support::JSONValue.string?(interaction_field(delta, "arguments")).to_s
            step["arguments"] = JSON::Any.new(written + added)
          else
            if type && MEDIA_DELTAS.includes?(type)
              interaction_step_content(step) << Support::Utils.deep_dup(delta)
            else
              step.merge!(delta.as_h.reject("type"))
            end
          end
          Chunk.new(role: "assistant", content: nil)
        end

        private def append_interaction_text(step : Hash(String, JSON::Any), text : String?) : Nil
          content = interaction_step_content(step)
          unless content.last?.try { |part| interaction_step_type(part) } == "text"
            content << JSON::Any.new({"type" => JSON::Any.new("text"), "text" => JSON::Any.new("")})
          end
          part = content.last.as_h
          part["text"] = JSON::Any.new(part["text"].as_s + text.to_s)
        end

        private def streamed_interaction : Hash(String, JSON::Any)
          steps = interaction_steps.to_a.sort_by!(&.first).map do |(_index, step)|
            next JSON::Any.new(step) unless step["type"]?.try(&.as_s?) == "function_call"

            # Text that is not arguments stays as it came, for the call to
            # report as malformed.
            parsed = ToolCall.parse_arguments(step["arguments"]?)
            next JSON::Any.new(step) if parsed[:malformed_arguments]

            JSON::Any.new(step.merge({"arguments" => JSON::Any.new(parsed[:arguments])}))
          end
          interaction_response.merge({"steps" => JSON::Any.new(steps)})
        end

        private def parse_streaming_error(data : String) : {Int32?, String?}?
          error = JSON.parse(data)
          if fields = error.as_h?
            error = fields["error"]? || JSON::Any.new(nil)
          end
          details = error.as_h?
          return super unless details

          {ERROR_STATUSES.fetch(Support::JSONValue.string?(details["code"]?).to_s, 500),
           Support::JSONValue.string?(details["message"]?)}
        end

        private def final_interaction_chunk : Chunk
          message = parse_completion_body(JSON::Any.new(streamed_interaction), raw: nil).not_nil!
          Chunk.new(role: "assistant", content: nil, model: message.model, tokens: message.tokens,
            citations: message.citations, tool_calls: message.tool_calls,
            server_tool_calls: message.server_tool_calls, raw_content: message.raw_content,
            attachments: message.attachments, finish_reason: message.finish_reason)
        end

        private def interaction_steps : Hash(Int64, Hash(String, JSON::Any))
          @interaction_steps ||= {} of Int64 => Hash(String, JSON::Any)
        end

        private def interaction_response : Hash(String, JSON::Any)
          @interaction_response ||= {} of String => JSON::Any
        end

        # The content parts of a step being streamed, added to in place.
        private def interaction_step_content(step : Hash(String, JSON::Any)) : Array(JSON::Any)
          content = step["content"]?.try(&.as_a?)
          return content if content

          content = [] of JSON::Any
          step["content"] = JSON::Any.new(content)
          content
        end
      end
    end
  end
end
