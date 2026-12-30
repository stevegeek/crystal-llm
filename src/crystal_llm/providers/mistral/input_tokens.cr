# ported from lib/ruby_llm/providers/mistral/input_tokens.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/responses"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Counts a request through Mistral's Responses input-token endpoint,
      # the only token counting route Mistral offers, whichever protocol the
      # chat itself runs on.
      class InputTokens < Protocols::Responses
        include Protocols::Responses::TokenCounting

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          payload = super(messages.flat_map { |message| countable_messages(message) }, tools: tools, model: model,
            tool_prefs: tool_prefs, thinking: thinking, schema: schema, citations: citations, caching: caching)
          input = payload["input"].as_a.map { |item| typed_item(item) }
          payload.merge({"input" => JSON::Any.new(input)})
        end

        # Mistral rejects an input item that doesn't name its type.
        private def typed_item(item : JSON::Any) : JSON::Any
          fields = item.as_h?
          return item unless fields && fields.has_key?("role")

          JSON::Any.new({"type" => JSON::Any.new("message")}.merge(fields))
        end

        # Native content from other protocols doesn't fit Responses input,
        # and the endpoint can't take unsigned thinking, so thinking goes in
        # as text to keep it in the count.
        private def countable_messages(message : Message) : Array(Message)
          plain = message.without_native_content
          text = message.thinking.try(&.text)
          text ? [Message.new(role: "assistant", content: text), plain] : [plain]
        end
      end
    end
  end
end
