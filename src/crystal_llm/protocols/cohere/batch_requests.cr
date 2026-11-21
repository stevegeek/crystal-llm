# ported from lib/ruby_llm/protocols/cohere/batch_requests.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Cohere < Protocol
      # :nodoc:
      module BatchRequests
        private CHAT_FIELDS = %w[
          messages tools temperature p frequency_penalty presence_penalty reasoning thinking_budget
          return_prompt logprobs max_tokens max_input_tokens k seed
        ]
        private EMBEDDING_FIELDS = %w[texts images input_type inputs max_tokens output_dimension embedding_types
          truncate]

        def batch_dataset_type(requests : Array(Protocol::Payload)) : String
          types = requests.map do |request|
            body = request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }
            body.as_h.has_key?("messages") ? "batch-chat-v2-input" : "batch-embed-v2-input"
          end.uniq!
          raise ArgumentError.new("Cohere batches cannot mix chat and embeddings") unless types.size == 1

          types.first
        end

        def render_batch_request(request : Protocol::Payload, *, type : String) : Protocol::Payload
          body = Support::Utils.deep_dup(batch_payload(request, except: "model"))
          render_batch_chat(body) if type == "batch-chat-v2-input"
          allowed = type == "batch-chat-v2-input" ? CHAT_FIELDS : EMBEDDING_FIELDS
          unsupported = body.keys - allowed
          unless unsupported.empty?
            raise ArgumentError.new(
              "Cohere batches do not support these request options: #{unsupported.join(", ")}")
          end

          custom_id = Support::JSONValue.string?(
            request.fetch("custom_id") { raise KeyError.new(%(Missing hash key: "custom_id")) })
          custom_id = "#{custom_id}:array" if request["text"]?.try(&.as_a?)
          json(custom_id: custom_id, body: body)
        end

        private def render_batch_chat(body : Protocol::Payload) : Nil
          if thinking = Support::JSONValue.presence(body.delete("thinking"))
            body["reasoning"] = JSON::Any.new(Support::JSONValue.dig?(thinking, "type").try(&.as_s?) != "disabled")
            if budget = Support::JSONValue.dig?(thinking, "token_budget")
              body["thinking_budget"] = budget if Support::JSONValue.truthy?(budget)
            end
          end
          batch_list(body["messages"]?).each { |message| message.as_h?.try { |fields| render_batch_message(fields) } }
          batch_list(body["tools"]?).each do |tool|
            function = tool["function"].as_h
            parameters = function["parameters"]?
            next if parameters.nil? || parameters.as_s?

            function["parameters"] = JSON::Any.new(parameters.to_json)
          end
        end

        private def render_batch_message(message : Protocol::Payload) : Nil
          content = message["content"]?
          if text = content.try(&.as_s?)
            content = Support::JSONValue.any([{"type" => "text", "text" => text}])
          end
          parts = content.try(&.as_a?)
          message["content"] = parts ? JSON::Any.new(parts.map { |part| render_batch_content(part) }) : JSON::Any.new(nil)
        end

        private def render_batch_content(part : JSON::Any) : JSON::Any
          type = Support::JSONValue.string?(Support::JSONValue.dig?(part, "type"))
          unless %w[text thinking image_url].includes?(type)
            raise ArgumentError.new("Cohere batches do not support #{type} content")
          end

          fields = part.as_h.dup
          if image = fields["image_url"]?.try(&.as_h?)
            fields["image_url"] = image.fetch("url") { raise KeyError.new(%(Missing hash key: "url")) }
          end
          JSON::Any.new(fields)
        end

        # Ruby's `Array(value)` over a request body.
        private def batch_list(value : JSON::Any?) : Array(JSON::Any)
          return [] of JSON::Any if value.nil? || value.raw.nil?

          value.as_a? || [value]
        end
      end
    end
  end
end
