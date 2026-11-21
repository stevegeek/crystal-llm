# ported from lib/ruby_llm/protocols/vertexai/embedding_prediction/requests.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    module VertexAI
      class EmbeddingPrediction < Protocol
        # Input identity and model-specific batch embedding request formats.
        module Requests
          private def validate_embedding_request!(request : Payload) : Nil
            text = request.fetch("text") { raise KeyError.new(%(Missing hash key: "text")) }
            values = text.as_a? || [text]
            unless !values.empty? && values.all?(&.as_s?)
              raise ArgumentError.new("Vertex AI embedding batches require a nonempty list of text strings")
            end

            payload = embedding_request_payload(request)
            validate_embedding_payload_keys!(payload)
            inputs = embedding_batch_inputs(payload)
            if GEMINI_MODELS.includes?(embedding_request_model(request))
              validate_gemini_embedding_options!(payload, inputs)
            end
            return if inputs.size == values.size

            raise ArgumentError.new("Vertex AI embedding batch payload does not match the number of texts")
          end

          private def validate_embedding_payload_keys!(payload : Payload) : Nil
            supported = if payload.has_key?("instances")
                          %w[instances parameters]
                        elsif payload.has_key?("requests")
                          %w[requests]
                        else
                          %w[content outputDimensionality taskType title model]
                        end
            unknown = payload.keys - supported
            return if unknown.empty?

            raise ArgumentError.new("Unsupported Vertex AI embedding batch options: #{unknown.join(", ")}")
          end

          private def validate_gemini_embedding_options!(payload : Payload, inputs : Array(JSON::Any)) : Nil
            parameters = (payload["parameters"]?.try(&.as_h?).try(&.keys) || [] of String) - ["outputDimensionality"]
            supported = %w[content task_type taskType title outputDimensionality model]
            unsupported = inputs.flat_map { |input| input.as_h?.try(&.keys) || [] of String }.uniq - supported
            return if parameters.empty? && unsupported.empty?

            raise ArgumentError.new("Vertex AI Gemini embedding batches do not support these options: " \
                                    "#{(parameters + unsupported).join(", ")}")
          end

          private def embedding_batch_inputs(payload : Payload) : Array(JSON::Any)
            return json_items(payload["instances"]) if payload.has_key?("instances")
            return json_items(payload["requests"]) if payload.has_key?("requests")
            return [JSON::Any.new(payload)] if payload.has_key?("content")

            raise ArgumentError.new("Vertex AI embedding batches require embedding request payloads")
          end

          private def render_embedding_batch_rows(request : Payload) : Array(Payload)
            payload = embedding_request_payload(request)
            inputs = embedding_batch_inputs(payload)
            array = !request["text"]?.try(&.as_a?).nil?
            custom_id = Support::JSONValue.string?(request["custom_id"]?)
            inputs.each_with_index.map do |input, index|
              key = "rllm-#{custom_id}-#{index}-#{inputs.size}-#{array ? 'a' : 's'}"
              if LEGACY_MODELS.includes?(embedding_request_model(request))
                (input.as_h? || Payload.new).merge({"key" => JSON::Any.new(key)})
              else
                json(key: key, request: render_gemini_embedding_request(input, payload))
              end
            end.to_a
          end

          private def render_gemini_embedding_request(input : JSON::Any, payload : Payload) : Payload
            content = Support::JSONValue.dig?(input, "content")
            if text = content.try(&.as_s?)
              content = json_value({parts: [{text: text}]})
            end
            config = compact(json(
              output_dimensionality: truthy(Support::JSONValue.dig?(input, "outputDimensionality")) ||
                                     Support::JSONValue.dig?(payload, "parameters", "outputDimensionality"),
              task_type: truthy(Support::JSONValue.dig?(input, "task_type")) ||
                         Support::JSONValue.dig?(input, "taskType"),
              title: Support::JSONValue.dig?(input, "title")
            ))
            json(content: content, embed_content_config: config)
          end

          # Ruby's `value || other`: nil for a missing value, JSON null, or false.
          private def truthy(value : JSON::Any?) : JSON::Any?
            value if Support::JSONValue.truthy?(value)
          end

          private def embedding_request_payload(request : Payload) : Payload
            payload = request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }
            payload.as_h
          end

          private def embedding_request_model(request : Payload) : String?
            Support::JSONValue.string?(request.fetch("model") { raise KeyError.new(%(Missing hash key: "model")) })
          end

          private def json_items(value : JSON::Any) : Array(JSON::Any)
            value.as_a? || [value]
          end
        end
      end
    end
  end
end
