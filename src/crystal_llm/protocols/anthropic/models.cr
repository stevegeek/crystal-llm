# ported from lib/ruby_llm/protocols/anthropic/models.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Anthropic < Protocol
      # Models methods of the Anthropic API integration.
      #
      # Divergence from ruby_llm: the usage a response or a stream event
      # reports is a `Hash(String, JSON::Any)`, and a count read from it an
      # `Int64?`.
      module Models
        ITERATION_TOKEN_KEYS = %w[
          input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens
        ]

        REPORTED_CAPABILITIES = {
          "batch"              => "batch",
          "citations"          => "citations",
          "image_input"        => "vision",
          "structured_outputs" => "structured_output",
          "thinking"           => "reasoning",
        }

        # The usage of the advisor's runs while a request is accounted for, or
        # nil when none is.
        @advisor_iterations : Array(JSON::Any)? = nil

        def list_models : Array(Model)
          models = [] of Model
          after_id = nil
          url = models_url

          loop do
            response = @connection.get(url) do |request|
              request.params["limit"] = "1000"
              after_id.try { |id| request.params["after_id"] = id }
            end

            models.concat(parse_list_models_response(response, @provider.slug))
            break unless Support::JSONValue.truthy?(Support::JSONValue.dig?(response.body, "has_more"))

            after_id = Support::JSONValue.string?(Support::JSONValue.dig?(response.body, "last_id"))
          end

          models
        end

        def models_url : String
          "v1/models"
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          list = Support::JSONValue.dig?(response.body, "data").try(&.as_a?) || [] of JSON::Any
          list.map do |entry|
            model_data = entry.as_h? || {} of String => JSON::Any
            model_id = Support::JSONValue.string?(model_data["id"]?).to_s

            Model.build(
              id: model_id,
              name: Support::JSONValue.string?(model_data["display_name"]?) || model_id,
              provider: slug,
              created_at: Time.parse_rfc3339(model_data["created_at"].as_s),
              context_window: Support::JSONValue.integer?(model_data["max_input_tokens"]?),
              max_output_tokens: Support::JSONValue.integer?(model_data["max_tokens"]?),
              capabilities: model_capabilities(model_data),
              metadata: {} of String => JSON::Any
            )
          end
        end

        private def model_capabilities(model_data : Hash(String, JSON::Any)) : Array(String)
          reported = model_data["capabilities"]?.try(&.as_h?)
          return [] of String unless reported

          reported.compact_map do |name, detail|
            REPORTED_CAPABILITIES[name]? if Support::JSONValue.truthy?(detail.as_h?.try(&.["supported"]?))
          end
        end

        # The model a stream event names. A host that calls the model by
        # another id overrides it.
        def parse_model_id(data : Hash(String, JSON::Any)) : String?
          Support::JSONValue.string?(Support::JSONValue.dig?(data, "message", "model"))
        end

        private def parse_input_tokens(data : Hash(String, JSON::Any)) : Int64?
          usage_count(message_usage(data)["input_tokens"]?) || usage_count(delta_usage(data)["input_tokens"]?)
        end

        private def parse_output_tokens(data : Hash(String, JSON::Any)) : Int64?
          usage_count(message_usage(data)["output_tokens"]?) || usage_count(delta_usage(data)["output_tokens"]?)
        end

        private def parse_thinking_tokens(data : Hash(String, JSON::Any)) : Int64?
          usage_thinking_tokens(message_usage(data)) || usage_thinking_tokens(delta_usage(data))
        end

        private def usage_thinking_tokens(usage : Hash(String, JSON::Any)) : Int64?
          usage_count(Support::JSONValue.dig?(usage, "output_tokens_details", "thinking_tokens")) ||
            usage_count(Support::JSONValue.dig?(usage, "output_tokens_details", "reasoning_tokens")) ||
            usage_count(usage["thinking_tokens"]?) ||
            usage_count(usage["reasoning_tokens"]?)
        end

        private def parse_cache_read_tokens(data : Hash(String, JSON::Any)) : Int64?
          usage_count(message_usage(data)["cache_read_input_tokens"]?) ||
            usage_count(delta_usage(data)["cache_read_input_tokens"]?)
        end

        private def parse_cache_write_tokens(data : Hash(String, JSON::Any)) : Int64?
          direct = usage_count(message_usage(data)["cache_creation_input_tokens"]?) ||
                   usage_count(delta_usage(data)["cache_creation_input_tokens"]?)
          return direct if direct

          breakdown = cache_creation_breakdown(data)
          return unless breakdown

          breakdown.values.sum { |count| usage_count(count) || 0_i64 }
        end

        private def parse_cache_write_by_ttl(data : Hash(String, JSON::Any)) : Hash(String, Int64)?
          breakdown = cache_creation_breakdown(data)
          return unless breakdown

          by_ttl = {} of String => Int64
          breakdown.each do |key, count|
            ttl = key.match(/\Aephemeral_(.+)_input_tokens\z/).try(&.[1])
            by_ttl[ttl] = usage_count(count) || 0_i64 if ttl
          end
          by_ttl
        end

        private def cache_creation_breakdown(data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)?
          breakdown = Support::JSONValue.presence(message_usage(data)["cache_creation"]?) ||
                      Support::JSONValue.presence(delta_usage(data)["cache_creation"]?)
          breakdown.try(&.as_h?)
        end

        private def message_usage(data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          aggregate_usage(Support::JSONValue.dig?(data, "message", "usage"))
        end

        private def delta_usage(data : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          aggregate_usage(data["usage"]?)
        end

        # A compacted turn runs the model more than once, and the top-level
        # counts cover only the final iteration. Everything billed is in
        # usage.iterations, so their sum is what the request cost.
        private def aggregate_usage(usage : JSON::Any?) : Hash(String, JSON::Any)
          fields = usage.try(&.as_h?)
          return {} of String => JSON::Any unless fields

          iterations = executor_iterations(fields["iterations"]?.try(&.as_a?))
          return fields unless iterations && !iterations.empty?

          summed = fields.dup
          ITERATION_TOKEN_KEYS.each do |key|
            total = iterations.sum { |iteration| usage_count(iteration.as_h?.try(&.[key]?)) || 0_i64 }
            summed[key] = JSON::Any.new(total)
          end
          iteration_cache_creation(iterations).try { |breakdown| summed["cache_creation"] = JSON::Any.new(breakdown) }
          summed
        end

        # Advisor iterations ran on another model and are billed apart,
        # except in a batch result, which records one entry per request.
        private def executor_iterations(iterations : Array(JSON::Any)?) : Array(JSON::Any)?
          return iterations unless @advisor_iterations && iterations

          advisor, executor = iterations.partition do |item|
            item.as_h?.try(&.["type"]?).try(&.as_s?) == "advisor_message"
          end
          @advisor_iterations = advisor
          executor
        end

        private def advisor_tokens(usage : Hash(String, JSON::Any)) : Tokens
          Tokens.new(input: usage_count(usage["input_tokens"]?), output: usage_count(usage["output_tokens"]?),
            cache_read: usage_count(usage["cache_read_input_tokens"]?),
            cache_write: usage_count(usage["cache_creation_input_tokens"]?),
            cache_write_by_ttl: parse_cache_write_by_ttl({"usage" => JSON::Any.new(usage)}))
        end

        private def iteration_cache_creation(iterations : Array(JSON::Any)) : Hash(String, JSON::Any)?
          breakdowns = iterations.compact_map { |iteration| iteration.as_h?.try(&.["cache_creation"]?).try(&.as_h?) }
          breakdowns.reduce? do |total, breakdown|
            total.merge(breakdown) do |_, sum, count|
              JSON::Any.new((usage_count(sum) || 0_i64) + (usage_count(count) || 0_i64))
            end
          end
        end

        # A token count as the API reports one.
        private def usage_count(value : JSON::Any?) : Int64?
          case raw = value.try(&.raw)
          when Int64   then raw
          when Float64 then raw.to_i64
          end
        end
      end
    end
  end
end
