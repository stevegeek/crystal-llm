# ported from lib/ruby_llm/protocols/openrouter/batches.rb @ ruby_llm 2.3.0
require "json"
require "./responses"

module CrystalLLM
  module Protocols
    module OpenRouter
      # OpenRouter's inline Batch API: the requests travel in the submission
      # itself and the answers come back in the batch.
      #
      # Divergences from ruby_llm:
      # - A Responses answer is read by `ResponsesParser`, the Responses
      #   dialect with the batch helpers, so the usage of an answer that
      #   could not be read is still reported.
      # - An embedding answer without its rows fails its own slot.
      #
      # :nodoc:
      module Batches
        include CrystalLLM::Batch::Helpers

        private TERMINAL_STATUSES = %w[completed failed expired cancelled]

        # :nodoc:
        class ResponsesParser < Protocols::OpenRouter::Responses
          include CrystalLLM::Batch::Helpers

          # The usage of an answer, with the cost OpenRouter reports for it.
          def batch_completion_usage(body : JSON::Any)
            parse_completion_usage(body.as_h).merge(reported_cost: usage_reported_cost(body["usage"]?))
          end
        end

        def create_batch(requests : Array(Protocol::Payload)) : Protocol::Payload
          model = single_batch_model!(requests, "OpenRouter")
          endpoints = requests.map { |request| batch_request_endpoint(request) }.uniq!
          unless endpoints.size == 1
            raise ArgumentError.new("OpenRouter batches require one API protocol per submission")
          end

          endpoint = endpoints.first
          rows = requests.map { |request| render_batch_request(request, endpoint: endpoint) }
          response = @connection.post(batch_api_base, json(endpoint: endpoint, model: model, requests: rows),
            idempotent: false)
          parse_batch_response(response.body)
        end

        def find_batch(id : String) : Protocol::Payload
          parse_batch_response(batch_data(id))
        end

        def cancel_batch(id : String) : Protocol::Payload
          raise Error.new("OpenRouter does not expose batch cancellation")
        end

        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          data = batch_data(id)
          json_list(Support::JSONValue.dig?(data, "results")).map { |row| parse_batch_result(row, data: data) }
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed
          return "succeeded" if raw_status == "completed"
          return "cancelled" if raw_status == "cancelled"

          "failed"
        end

        # ruby_llm asks its provider, which is always OpenRouter there.
        private def batch_api_base : String
          provider = @provider
          provider.is_a?(Providers::OpenRouter) ? provider.batch_api_base : "#{provider.api_base}/batches"
        end

        private def batch_data(id : String) : JSON::Any
          @connection.get("#{batch_api_base}/#{id}").body
        end

        private def batch_request_endpoint(request : Protocol::Payload) : String
          return "/v1/embeddings" if request.has_key?("text")

          payload = request.fetch("payload") { raise KeyError.new(%(Missing hash key: "payload")) }.as_h
          return "/v1/chat/completions" if payload.has_key?("messages")
          return "/v1/responses" if payload.has_key?("input")

          raise ArgumentError.new("OpenRouter batches require chat or embedding requests")
        end

        private def render_batch_request(request : Protocol::Payload, *, endpoint : String) : Protocol::Payload
          body = batch_payload(request)
          validate_batch_body(body, endpoint: endpoint)
          id = Support::JSONValue.string?(
            request.fetch("custom_id") { raise KeyError.new(%(Missing hash key: "custom_id")) })
          id = "#{id}:array" if endpoint == "/v1/embeddings" && request["text"]?.try(&.as_a?)
          json(custom_id: id, body: body)
        end

        private def validate_batch_body(body : Protocol::Payload, *, endpoint : String) : Nil
          if endpoint == "/v1/embeddings"
            unsupported = body.keys & %w[input_type provider]
            if !unsupported.empty? || !text_embedding_input?(body["input"]?)
              raise ArgumentError.new(
                "OpenRouter embedding batches accept text only, without task_type or provider preferences")
            end
          elsif !(body.keys & %w[modalities audio image_config]).empty?
            raise ArgumentError.new("OpenRouter batches return text only")
          end
        end

        private def text_embedding_input?(input : JSON::Any?) : Bool
          case raw = input.try(&.raw)
          when String then true
          when Array  then raw.all? { |part| text_embedding_part?(part) }
          else             false
          end
        end

        private def text_embedding_part?(part : JSON::Any) : Bool
          case raw = part.raw
          when String, Int64 then true
          when Array         then raw.all? { |nested| text_embedding_part?(nested) }
          else                    false
          end
        end

        private def parse_batch_response(data : JSON::Any) : Protocol::Payload
          status = data["status"].as_s
          request_counts = Support::JSONValue.presence(Support::JSONValue.dig?(data, "request_counts"))

          compact(json(
            id: data["id"],
            raw_status: status,
            completed: TERMINAL_STATUSES.includes?(status),
            reported_cost: parse_batch_reported_cost(Support::JSONValue.dig?(data, "usage")),
            request_counts: request_counts,
            request_count: Support::JSONValue.dig?(request_counts, "total")
          ))
        end

        # The cost as the Hash `Cost#to_h` returns, which is how a batch's
        # description carries it.
        private def parse_batch_reported_cost(usage : JSON::Any?) : Hash(String, JSON::Any)?
          cost = Support::JSONValue.float?(Support::JSONValue.dig?(usage, "cost"))
          return if cost.nil?

          Cost.from_h({"total" => JSON::Any.new(cost)}).to_h
        end

        private def parse_batch_result(row : JSON::Any, *, data : JSON::Any) : CrystalLLM::Batch::Result
          parts = row["custom_id"].as_s.split(':', 2)
          custom_id = parts[0]
          shape = parts[1]?
          index = batch_result_index(custom_id)
          response = Support::JSONValue.dig?(row, "response")
          unless batch_response_succeeded?(response) && !Support::JSONValue.truthy?(Support::JSONValue.dig?(row, "error"))
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(custom_id, batch_error_message(row)))
          end

          body = response.not_nil!["body"]
          endpoint = data["endpoint"].as_s
          if endpoint == "/v1/embeddings" && !embedding_positions?(body)
            return CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(custom_id, "Invalid or duplicate embedding record positions"))
          end

          model = Support::JSONValue.string?(data["model"])
          if endpoint == "/v1/embeddings"
            parsed_batch_result(index, custom_id) { parse_batch_embedding(body, model: model, shape: shape) }
          elsif endpoint == "/v1/responses"
            parser = ResponsesParser.new(@provider)
            parsed_batch_result(index, custom_id, body, parser: parser) do
              parser.parse_completion_body(body, raw: body.as_h)
            end
          else
            parsed_batch_result(index, custom_id, body) { parse_completion_body(body, raw: body.as_h) }
          end
        end

        private def embedding_positions?(body : JSON::Any) : Bool
          rows = Support::JSONValue.dig?(body, "data").try(&.as_a?)
          !rows.nil? && valid_embedding_positions?(rows)
        end

        private def parse_batch_embedding(body : JSON::Any, *, model : String?, shape : String?) : Embedding
          rows = body["data"].as_a.sort_by { |row| row["index"].as_i64 }
          ordered = JSON::Any.new(body.as_h.merge({"data" => JSON::Any.new(rows)}))
          response = Transport::Response.new(status: 200, body: ordered)
          parse_embedding_response(response,
            model: Support::JSONValue.string?(truthy_value(Support::JSONValue.dig?(body, "model"))) || model,
            text: shape == "array" ? [] of String : nil)
        end
      end
    end
  end
end
