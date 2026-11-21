# ported from lib/ruby_llm/protocols/cohere/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # Chat methods for the Cohere v2 API implementation.
      #
      # Divergences from ruby_llm:
      # - Finish reasons are Strings ("stop", "max_tokens", "tool_calls").
      # - The usage a response reports is a NamedTuple of the keywords of
      #   `Message.new` (`Usage`).
      module Chat
        FINISH_REASONS = {
          "COMPLETE" => "stop", "STOP_SEQUENCE" => "stop", "MAX_TOKENS" => "max_tokens", "TOOL_CALL" => "tool_calls",
        }

        # The usage a completion reports, as the keywords of `Message.new`.
        alias Usage = NamedTuple(input_tokens: Int64?, output_tokens: Int64?, thinking_tokens: Int64?)

        # Where each text block of a response starts in its joined content.
        alias Offsets = Hash(Int64, Int32)

        def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        def normalize_finish_reason(reason : JSON::Any | String | Nil) : String?
          text = reason.is_a?(JSON::Any) ? Support::JSONValue.string?(reason) : reason
          return nil if text.nil?

          finish_reasons.fetch(text) { text.downcase }
        end

        def completion_url : String
          "v2/chat"
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          warn_unsupported_citations(model) if citations && !model.supports?("citations")
          reject_caching_options(caching)

          payload = json(
            model: model.id,
            messages: render_messages(messages, citations: citations),
            stream: stream
          )

          add_optional_fields(payload, messages, temperature: temperature, max_output_tokens: max_output_tokens,
            citations: citations, schema: schema)
          add_tools(payload, tools, tool_prefs || Payload.new)
          add_thinking(payload, thinking)
          payload
        end

        def parse_completion_body(data : JSON::Any, *, raw : Message::Raw?) : Message?
          response = raw.as?(Transport::Response)
          if Support::JSONValue.string?(Support::JSONValue.dig?(data, "finish_reason")) == "ERROR"
            raise_failed_generation(nil, response: response)
          end

          message_data = Support::JSONValue.dig?(data, "message").try(&.as_h?) || Payload.new
          blocks = json_list(message_data["content"]?)
          content, offsets = parse_text(blocks)
          finish_reason = normalize_finish_reason(Support::JSONValue.dig?(data, "finish_reason"))

          Message.new(
            **parse_completion_usage(data),
            role: "assistant",
            content: content,
            citations: parse_citations(message_data["citations"]?, offsets),
            thinking: Thinking.build(text: parse_thinking(blocks, message_data)),
            tool_calls: Tools.parse_tool_calls(message_data["tool_calls"]?, response: response,
              finish_reason: finish_reason),
            finish_reason: finish_reason,
            model: @model.try(&.id),
            raw: raw
          )
        end

        def parse_completion_usage(data : JSON::Any) : Usage
          usage_tokens(Support::JSONValue.dig?(data, "usage"))
        end

        # Cohere answers a generation that failed on its side with an ERROR
        # finish reason instead of an error status.
        def raise_failed_generation(message : String?, *, response : Transport::Response? = nil) : NoReturn
          unless message
            raise ServerError.new("The generation failed due to an internal error", response: response)
          end

          raise ServerError.new(provider_message: message, response: response,
            redact: @config.redact_error_messages)
        end

        # Cohere reports what it charges for under billed_units and what the
        # model processed under tokens. The processed counts and cached_tokens
        # include Cohere's own preamble, which it does not bill, so a reply's
        # usage is its billed units.
        def usage_tokens(usage : JSON::Any?) : Usage
          tokens = Support::JSONValue.dig?(usage, "tokens")
          billed = Support::JSONValue.dig?(usage, "billed_units")

          {
            input_tokens: Support::JSONValue.integer?(
              truthy_value(Support::JSONValue.dig?(billed, "input_tokens")) ||
              Support::JSONValue.dig?(tokens, "input_tokens")),
            output_tokens: Support::JSONValue.integer?(
              truthy_value(Support::JSONValue.dig?(billed, "output_tokens")) ||
              Support::JSONValue.dig?(tokens, "output_tokens")),
            thinking_tokens: Support::JSONValue.integer?(Support::JSONValue.dig?(tokens, "reasoning_tokens")),
          }
        end

        # Only citations of the response text carry offsets into `Message#content`.
        # Citations of the thinking blocks or the tool plan point into text
        # CrystalLLM exposes elsewhere, so they keep their snippet without a span.
        def parse_citation(data : JSON::Any, offsets : Offsets = Offsets.new) : Citation
          source = json_list(Support::JSONValue.dig?(data, "sources")).first?
          document = source_document(source)
          start_index, end_index = citation_span(data, offsets)

          Citation.new(
            url: citation_url(document),
            title: Support::JSONValue.string?(truthy_value(document["title"]?) || document["id"]?),
            cited_text: Support::JSONValue.string?(truthy_value(document["text"]?) || document["snippet"]?),
            text: Support::JSONValue.string?(Support::JSONValue.dig?(data, "text")),
            start_index: start_index,
            end_index: end_index,
            source_id: tool_output_id(source),
            source_index: source_index(source)
          )
        end

        private def cache_option_names : Array(String)?
          [] of String
        end

        private def reject_caching_options(caching : Caching) : Nil
          return unless caching.is_a?(Hash) && !caching.empty?

          raise ArgumentError.new(
            "Cohere caches on its own and does not accept #{caching.keys.join(", ")} for caching")
        end

        private def add_optional_fields(payload : Payload, messages : Array(Message), *, temperature : Float64?,
                                        max_output_tokens : Int64?, citations : Bool, schema : Payload?) : Nil
          payload["temperature"] = json_value(temperature) unless temperature.nil?
          payload["max_tokens"] = json_value(max_output_tokens) unless max_output_tokens.nil?
          if citations && Media.documents?(messages)
            payload["documents"] = JSON::Any.new(Media.render_documents(messages))
          end
          payload["response_format"] = JSON::Any.new(build_response_format(schema)) if schema
        end

        private def warn_unsupported_citations(model : Model) : Nil
          CrystalLLM.logger.warn do
            "#{model.id} does not support citations according to the model registry. " \
            "with_citations may have no effect."
          end
        end

        private def add_tools(payload : Payload, tools : ToolSet, tool_prefs : Payload) : Nil
          return if tools.empty?

          payload["tools"] = json_value(tools.values.map { |tool| Tools.function_for(tool) })
          tool_choice = Tools.build_tool_choice(Support::JSONValue.presence(tool_prefs["choice"]?))
          payload["tool_choice"] = JSON::Any.new(tool_choice) if tool_choice
        end

        # Cohere takes a bare JSON Schema under json_schema, with no name or
        # strict wrapper.
        private def build_response_format(schema : Payload) : Payload
          normalized = Support::Utils.deep_dup(schema["schema"]? || JSON::Any.new(nil))
          normalized.as_h?.try(&.delete("strict"))

          json(type: "json_object", json_schema: normalized)
        end

        # Reasoning is on by default for models that support it, so an
        # explicit disable is as meaningful as an explicit enable.
        private def add_thinking(payload : Payload, thinking : Thinking::Config?) : Nil
          return unless thinking && thinking.enabled?

          if thinking.disabled?
            payload["thinking"] = json_value({type: "disabled"})
            return
          end

          payload["thinking"] = JSON::Any.new(compact(json(type: "enabled", token_budget: thinking.budget)))
        end

        private def render_messages(messages : Array(Message), *, citations : Bool = false) : Array(Payload)
          messages.map { |msg| render_message(msg, citations: citations) }
        end

        private def render_message(msg : Message, *, citations : Bool = false) : Payload
          return Tools.render_tool_result(msg) if msg.tool_result?
          return render_assistant_message(msg) if msg.role == "assistant"

          json(
            role: msg.role,
            content: Media.render_content(msg.content, msg.attachments, citations: citations)
          )
        end

        # Cohere returns tool_plan alongside tool calls, and CrystalLLM
        # surfaces it as thinking, but the newer models reject it on the way
        # back in. It is optional in a request, so the plan stays out of the
        # history.
        private def render_assistant_message(msg : Message) : Payload
          message = json(role: "assistant")
          content = Media.render_content(msg.content, msg.attachments)
          message["content"] = JSON::Any.new(content) unless content.empty?
          if msg.tool_call?
            message["tool_calls"] = JSON::Any.new(Tools.render_tool_calls(msg.tool_calls))
          end
          message
        end

        # Returns the joined text of the response along with the offset each
        # content block starts at, so citation spans resolve against the
        # content string CrystalLLM exposes.
        private def parse_text(blocks : Array(JSON::Any)) : {String, Offsets}
          text = String::Builder.new
          length = 0
          offsets = Offsets.new

          blocks.each_with_index do |block, index|
            next unless Support::JSONValue.string?(Support::JSONValue.dig?(block, "type")) == "text"

            offsets[index.to_i64] = length
            part = Support::JSONValue.string?(Support::JSONValue.dig?(block, "text")).to_s
            length += part.size
            text << part
          end

          {text.to_s, offsets}
        end

        # The tool plan is the model's reasoning for a tool-calling turn, and
        # is the only reasoning Cohere returns when thinking blocks are absent.
        private def parse_thinking(blocks : Array(JSON::Any), message_data : Payload) : String?
          thoughts = blocks
            .select { |block| Support::JSONValue.string?(Support::JSONValue.dig?(block, "type")) == "thinking" }
            .join { |block| Support::JSONValue.string?(Support::JSONValue.dig?(block, "thinking")).to_s }
          thoughts.empty? ? Support::JSONValue.string?(message_data["tool_plan"]?) : thoughts
        end

        private def parse_citations(citations : JSON::Any?, offsets : Offsets) : Array(Citation)
          json_list(citations).map { |citation| parse_citation(citation, offsets) }
        end

        private def citation_span(data : JSON::Any, offsets : Offsets) : {Int64?, Int64?}
          return {nil, nil} unless text_citation?(data)

          offset = offsets[Support::JSONValue.integer?(Support::JSONValue.dig?(data, "content_index")) || 0_i64]?
          return {nil, nil} unless offset

          first = Support::JSONValue.integer?(Support::JSONValue.dig?(data, "start"))
          last = Support::JSONValue.integer?(Support::JSONValue.dig?(data, "end"))
          {first.try { |index| index + offset }, last.try { |index| index + offset }}
        end

        private def text_citation?(data : JSON::Any) : Bool
          type = Support::JSONValue.dig?(data, "type").try(&.raw)
          type.nil? || type == "TEXT_CONTENT"
        end

        private def source_document(source : JSON::Any?) : Payload
          return Payload.new unless source

          (truthy_value(Support::JSONValue.dig?(source, "document")) ||
            Support::JSONValue.dig?(source, "tool_output")).try(&.as_h?) || Payload.new
        end

        private def citation_url(document : Payload) : String?
          url = document["url"]?.try(&.as_s?)
          url if url && url.matches?(/\Ahttps?:\/\//i)
        end

        # Cohere cites a tool output by the id its document was sent with,
        # so a search result comes back with its source_id or URL.
        private def tool_output_id(source : JSON::Any?) : String?
          return unless source && Support::JSONValue.string?(Support::JSONValue.dig?(source, "type")) == "tool"

          Support::JSONValue.string?(Support::JSONValue.dig?(source, "id"))
        end

        # Documents CrystalLLM sends, and those Cohere numbers itself, are
        # identified as doc:N where N is the document's position.
        private def source_index(source : JSON::Any?) : Int64?
          id = Support::JSONValue.dig?(source, "id").try(&.as_s?)
          return unless id

          id.match(/\Adoc:(\d+)\z/).try(&.[1].to_i64)
        end
      end
    end
  end
end
