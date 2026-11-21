# ported from lib/ruby_llm/providers/deepseek/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class DeepSeek < Provider
      # Chat methods of the DeepSeek API integration.
      module Chat
        def render_payload(messages : Array(Message), *, tools : Protocol::ToolSet, temperature : Float64?,
                           model : Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                           schema : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                           citations : Bool = false, caching : Protocol::Caching = nil,
                           tool_prefs : Protocol::Payload? = nil) : Protocol::Payload
          if schema
            raise ArgumentError.new("DeepSeek Chat Completions cannot enforce a schema. Use protocol: :responses.")
          end

          payload = super
          configure_thinking_payload(payload, thinking)
          payload
        end

        def apply_end_user(payload : Protocol::Payload, identifier : String) : Protocol::Payload
          payload.merge({"user_id" => JSON::Any.new(identifier)})
        end

        def supported_attachment?(attachment : Attachment) : Bool
          Protocols::ChatCompletions::Media.supported_attachment?(
            attachment, document_attachments: :none, audio_attachments: false
          )
        end

        private def render_role(role : String) : String
          role
        end

        private def configure_thinking_payload(payload : Protocol::Payload, thinking : Thinking::Config?) : Nil
          return unless thinking && thinking.enabled?

          raise ArgumentError.new("DeepSeek has no thinking budget; use effort:") if thinking.budget

          if thinking.disabled?
            payload.delete("reasoning_effort")
            payload["thinking"] = json_value({type: "disabled"})
          else
            payload["thinking"] = json_value({type: "enabled"})
          end
        end

        private def render_thinking(msg : Message) : Protocol::Payload
          payload = Protocol::Payload.new
          return payload unless msg.role == "assistant"

          thinking = msg.thinking
          text = thinking.try(&.text).to_s
          payload["reasoning_content"] = JSON::Any.new(text)
          payload["reasoning"] = JSON::Any.new(text) unless text.empty?
          thinking.try(&.signature).try { |signature| payload["reasoning_signature"] = JSON::Any.new(signature) }
          payload
        end

        private def render_content(content : String?,
                                   attachments : Array(Attachment) = [] of Attachment) : Protocols::ChatCompletions::Media::Content
          Protocols::ChatCompletions::Media.render_content(
            content,
            attachments,
            document_attachments: :none,
            audio_attachments: false
          )
        end
      end
    end
  end
end
