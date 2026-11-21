# ported from lib/ruby_llm/protocols/gemini/batches.rb @ ruby_llm 2.2.3
require "json"
require "random/secure"
require "./embedding_batches"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Gemini Batch API with inlined generateContent requests.
      #
      # Divergences from ruby_llm:
      # - A batch is named `crystal_llm_<hex>` (`displayName`), where ruby_llm
      #   writes `ruby_llm_<hex>`: the port's rename convention.
      # - Requests, descriptions, and results have the shapes `batch.cr`
      #   describes: `Hash(String, JSON::Any)` with String keys, and a
      #   `Batch::Result` for ruby_llm's `[index, result, failure_status]`.
      #   A description leaves out the counts a batch does not report, where
      #   ruby_llm writes nil.
      # - `ENUM_VALUE_TYPES`, a table of lambdas upstream, is the method
      #   `enum_value_of?`; `enum_key`, which tells Symbol from String keys,
      #   is not needed.
      module Batches
        include CrystalLLM::Batch::Helpers
        include Gemini::EmbeddingBatches

        # The wire enum is BATCH_STATE_*; the SDKs print JOB_STATE_*. Match the
        # suffix so either spelling works.
        TERMINAL = %w[SUCCEEDED FAILED CANCELLED EXPIRED]

        JSON_SCHEMA_ONLY_KEYS = %w[$schema $id additionalProperties strict]

        TYPE_KEYWORDS = {
          "string"  => %w[format maxLength minLength pattern],
          "number"  => %w[format maximum minimum exclusiveMaximum exclusiveMinimum multipleOf],
          "integer" => %w[format maximum minimum exclusiveMaximum exclusiveMinimum multipleOf],
          "object"  => %w[properties required maxProperties minProperties propertyOrdering],
          "array"   => %w[items maxItems minItems prefixItems uniqueItems],
        }
        TYPED_KEYWORDS = TYPE_KEYWORDS.values.flatten.uniq!

        def create_batch(requests : Array(Payload)) : Payload
          model = single_batch_model!(requests, "gemini")
          action = embedding_batch?(requests) ? "asyncBatchEmbedContent" : "batchGenerateContent"
          inlined = requests.flat_map do |request|
            if embedding_batch_payload?(batch_request_payload(request))
              embedding_batch_requests(request, model)
            else
              [JSON::Any.new(gemini_batch_request(request, model))]
            end
          end
          response = @connection.post("models/#{model}:#{action}", json(
            batch: {
              displayName: "crystal_llm_#{Random::Secure.hex(8)}",
              inputConfig: {requests: {requests: inlined}},
            }
          ), idempotent: false)

          parse_batch_response(response.body)
        end

        def find_batch(id : String) : Payload
          parse_batch_response @connection.get(batch_name(id)).body
        end

        def cancel_batch(id : String) : Payload
          @connection.post("#{batch_name(id)}:cancel", Payload.new)
          find_batch(id)
        end

        # Inline answers are correlated by the key we sent (the submission index);
        # Gemini also returns them in order, so we fall back to position.
        def batch_results(id : String) : Array(CrystalLLM::Batch::Result)
          body = @connection.get(batch_name(id)).body
          inlined = inline_batch_responses(body)
          return parse_embedding_batch_results(inlined) if embedding_batch_response?(body)

          inlined.map_with_index { |response, index| parse_inline_response(response, index) }
        end

        def parse_batch_status(raw_status : String?, *, completed : Bool) : String
          return "pending" unless completed
          return "succeeded" if raw_status.try(&.ends_with?("SUCCEEDED"))
          return "cancelled" if raw_status.try(&.ends_with?("CANCELLED"))

          "failed"
        end

        private def inline_batch_responses(body : JSON::Any) : Array(JSON::Any)
          found = truthy_value(dig(body, "response", "inlinedEmbedContentResponses", "inlinedResponses")) ||
                  truthy_value(dig(body, "output", "inlinedEmbedContentResponses", "inlinedResponses")) ||
                  truthy_value(dig(body, "response", "inlinedResponses", "inlinedResponses")) ||
                  truthy_value(dig(body, "output", "inlinedResponses", "inlinedResponses")) ||
                  truthy_value(dig(body, "metadata", "output", "inlinedResponses", "inlinedResponses"))
          json_list(found)
        end

        private def gemini_batch_request(request : Payload, model : String?) : Hash(String, JSON::Any)
          json(
            request: batch_schema_payload(batch_payload(request)).merge(
              {"model" => JSON::Any.new("models/#{model}")}),
            metadata: {custom_id: request["custom_id"]?}
          )
        end

        # batchGenerateContent ignores responseJsonSchema and returns JSON of
        # its own shape, while the legacy responseSchema field is honored, so
        # batches carry the schema in Gemini's Schema dialect.
        private def batch_schema_payload(payload : Payload) : Payload
          config = payload["generationConfig"]?.try(&.as_h?)
          return payload unless config && config.has_key?("responseJsonSchema")

          schema = response_schema(config["responseJsonSchema"])
          converted = config.reject("responseJsonSchema").merge({"responseSchema" => schema})
          payload.merge({"generationConfig" => JSON::Any.new(converted)})
        end

        private def response_schema(node : JSON::Any) : JSON::Any
          case raw = node.raw
          when Hash  then JSON::Any.new(response_schema_hash(raw))
          when Array then JSON::Any.new(raw.map { |value| response_schema(value) })
          else            node
          end
        end

        private def response_schema_hash(node : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          schema = {} of String => JSON::Any
          node.each do |key, value|
            next if JSON_SCHEMA_ONLY_KEYS.includes?(key)

            properties = value.as_h? if key == "properties"
            schema[key] = if properties
                            JSON::Any.new(properties.transform_values { |property| response_schema(property) })
                          else
                            response_schema(value)
                          end
          end
          numeric_enum(type_union(schema))
        end

        # Gemini's Schema takes one type, so a JSON Schema type array becomes
        # nullable plus anyOf, each member keeping the keywords and enum
        # values of its type.
        private def type_union(schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          listed = schema["type"]?.try(&.as_a?)
          return schema unless listed

          types = listed.map { |type| ruby_string(type) }.uniq!
          return schema.merge({"type" => JSON::Any.new(types.first)}) if types.size == 1

          types = enum_types(schema, types)
          others = types - ["null"]
          return schema.merge({"type" => JSON::Any.new("null")}) if others.empty?

          union = type_union_members(schema.reject("type"), others)
          types.includes?("null") ? union.merge({"nullable" => JSON::Any.new(true)}) : union
        end

        private def type_union_members(schema : Hash(String, JSON::Any),
                                       types : Array(String)) : Hash(String, JSON::Any)
          return union_member(schema, types.first) if types.size == 1

          {"anyOf" => JSON::Any.new(types.map { |type| JSON::Any.new(union_member(schema, type)) })}
        end

        private def union_member(schema : Hash(String, JSON::Any), type : String) : Hash(String, JSON::Any)
          own = TYPE_KEYWORDS.fetch(type) { [] of String }
          member = schema.reject { |name, _| TYPED_KEYWORDS.includes?(name) && !own.includes?(name) }
          if values = member["enum"]?.try(&.as_a?)
            member = member.merge({"enum" => JSON::Any.new(values.select { |value| enum_value_of?(type, value) })})
          end
          numeric_enum({"type" => JSON::Any.new(type)}.merge(member))
        end

        # Gemini's Schema.enum is a list of strings; it constrains an integer
        # or number schema to those values written as strings.
        private def numeric_enum(schema : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          type = schema["type"]?.try(&.as_s?)
          values = schema["enum"]?.try(&.as_a?)
          return schema unless values && (type == "integer" || type == "number")

          strings = values.map do |value|
            case raw = value.raw
            when Int64, Float64 then JSON::Any.new(raw.to_s)
            else                     value
            end
          end
          schema.merge({"enum" => JSON::Any.new(strings)})
        end

        private def enum_types(schema : Hash(String, JSON::Any), types : Array(String)) : Array(String)
          values = schema["enum"]?.try(&.as_a?)
          return types unless values

          matching = types.select { |type| values.any? { |value| enum_value_of?(type, value) } }
          matching.empty? ? types : matching
        end

        # Whether *value* is a value of the JSON Schema *type*.
        private def enum_value_of?(type : String, value : JSON::Any) : Bool
          raw = value.raw
          case type
          when "string"  then raw.is_a?(String)
          when "number"  then raw.is_a?(Int64) || raw.is_a?(Float64)
          when "integer" then raw.is_a?(Int64)
          when "boolean" then raw.is_a?(Bool)
          when "object"  then raw.is_a?(Hash)
          when "array"   then raw.is_a?(Array)
          when "null"    then raw.nil?
          else                true
          end
        end

        private def batch_name(id : String) : String
          id.starts_with?("batches/") ? id : "batches/#{id}"
        end

        # A batch starts as an Operation wrapping the batch in `metadata`; polling
        # returns the batch directly. Read either shape.
        private def parse_batch_response(data : JSON::Any) : Payload
          batch = truthy_value(dig(data, "metadata")) || data
          state = Support::JSONValue.string?(dig(batch, "state"))
          request_counts = truthy_value(dig(batch, "batchStats"))
          request_count = unless embedding_batch_response?(data)
            batch_request_count(dig(request_counts, "requestCount"))
          end

          json(
            id: truthy_value(dig(data, "name")) || dig(batch, "name"),
            raw_status: state,
            completed: TERMINAL.any? { |terminal| state.try(&.ends_with?(terminal)) || false }
          ).merge(compact(json(request_counts: request_counts, request_count: request_count)))
        end

        # Ruby's `to_i` of a count Google writes as a String: its leading
        # digits, or 0.
        private def batch_request_count(value : JSON::Any?) : Int64?
          case raw = value.try(&.raw)
          when Int64   then raw
          when Float64 then raw.to_i64
          when String  then raw.to_i64?(underscore: true, strict: false) || 0_i64
          end
        end

        # Ruby's `to_s` of a JSON value: null is the empty String.
        private def ruby_string(value : JSON::Any) : String
          case raw = value.raw
          when Nil    then ""
          when String then raw
          else             value.to_json
          end
        end

        private def parse_inline_response(inline : JSON::Any, index : Int32) : CrystalLLM::Batch::Result
          key = Support::JSONValue.string?(
            truthy_value(dig(inline, "metadata", "custom_id")) || truthy_value(dig(inline, "metadata", "key")))
          index = batch_result_index(key) if key
          if body = truthy_value(dig(inline, "response"))
            CrystalLLM::Batch::Result.new(index: index, result: parse_completion_body(body, raw: body.as_h))
          else
            CrystalLLM::Batch::Result.new(index: index,
              failure_status: batch_failure(key || index.to_s,
                Support::JSONValue.string?(dig(inline, "error", "message"))))
          end
        end
      end
    end
  end
end
