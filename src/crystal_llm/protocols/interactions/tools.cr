# ported from lib/ruby_llm/protocols/interactions/tools.rb @ ruby_llm 2.3.0
require "json"

module CrystalLLM
  module Protocols
    class Interactions < Protocol
      # Tools methods of the Gemini Interactions API. The module is both
      # included in the protocol and called directly
      # (`Tools.parse_interaction_calls(steps)`), as ruby_llm's
      # `module_function` allows.
      #
      # :nodoc:
      module Tools
        extend self

        def render_interaction_tools(tools : Hash(String, Tool)) : Array(JSON::Any)
          tools.values.map do |tool|
            parameters = tool.parameters_schema ||
                         Tool::SchemaDefinition.from_parameters(tool.declared_parameters).try(&.json_schema)
            definition = Support::JSONValue.compact(Support::JSONValue.object(
              type: "function", name: tool.name, description: tool.description, parameters: parameters))
            JSON::Any.new(Support::Utils.deep_merge(definition, tool.provider_options))
          end
        end

        def render_interaction_choice(choice : String | Symbol) : JSON::Any
          choice = choice.to_s
          return JSON::Any.new("any") if choice == "required"
          return JSON::Any.new(choice) if choice == "auto" || choice == "none"

          Support::JSONValue.any({allowed_tools: {mode: "any", tools: [choice]}})
        end

        def parse_interaction_calls(steps : Array(JSON::Any), *, response : Transport::Response? = nil,
                                    finish_reason : String | Symbol | Nil = nil) : Hash(ToolCall::Collection::Key, ToolCall)
          answered = interaction_answered_calls(steps)
          pending = steps.select do |step|
            id = interaction_field(step, "id").try(&.as_s?)
            interaction_step_type(step) == "function_call" && !(id && answered.includes?(id))
          end
          cut_off = finish_reason.to_s == "max_tokens" && !pending.empty? &&
                    blank_interaction_arguments?(interaction_field(pending.last, "arguments"))
          raise ToolCallTruncatedError.new(response: response) if cut_off

          calls = pending.map do |step|
            ToolCall.new(
              **ToolCall.parse_arguments(interaction_field(step, "arguments"), response: response,
                finish_reason: finish_reason),
              provider_call_id: step["id"].as_s, name: step["name"].as_s,
              thought_signature: Support::JSONValue.string?(interaction_field(step, "signature"))
            )
          end
          ToolCall.index(calls, by: "provider_call_id")
        end

        def interaction_answered_calls(steps : Array(JSON::Any)) : Array(String)
          calls = steps.compact_map do |step|
            interaction_field(step, "id").try(&.as_s?) if interaction_step_type(step) == "function_call"
          end
          results = steps.compact_map do |step|
            interaction_field(step, "call_id").try(&.as_s?) if interaction_step_type(step) == "function_result"
          end
          calls & results
        end

        def parse_interaction_server_calls(steps : Array(JSON::Any)) : Array(ServerToolCall)
          answered = interaction_answered_calls(steps)
          steps.compact_map do |step|
            type = interaction_step_type(step).to_s
            next unless type.ends_with?("_call") || type.ends_with?("_result")

            id = interaction_field(step, "id").try(&.as_s?) || interaction_field(step, "call_id").try(&.as_s?)
            next if type.starts_with?("function_") && !(id && answered.includes?(id))

            kept = without_search_suggestions(step)
            ServerToolCall.new(
              type: type, id: id, name: Support::JSONValue.string?(interaction_field(kept, "name")),
              input: interaction_field(kept, "arguments"), result: interaction_field(kept, "result"), raw: kept,
              search_suggestions: search_suggestions(step)
            )
          end
        end

        # Google's terms forbid storing search suggestions, and a replayed
        # google_search_result keeps the shape it needs without them.
        def without_search_suggestions(step : JSON::Any) : JSON::Any
          fields = step.as_h?
          return step unless fields && interaction_step_type(step) == "google_search_result"

          results = interaction_results(step).map do |item|
            item.as_h?.try { |result| JSON::Any.new(result.reject("search_suggestions")) } || item
          end
          JSON::Any.new(fields.merge({"result" => JSON::Any.new(results)}))
        end

        def search_suggestions(step : JSON::Any) : String?
          suggestions = interaction_results(step).compact_map do |item|
            Support::JSONValue.string?(item.as_h?.try(&.["search_suggestions"]?))
          end
          suggestions.join unless suggestions.empty?
        end

        # The type of a step or of a content part.
        def interaction_step_type(step : JSON::Any) : String?
          step.as_h?.try(&.["type"]?).try(&.as_s?)
        end

        # A field of a step or of a content part, nil when it is missing or
        # JSON null.
        def interaction_field(step : JSON::Any, key : String) : JSON::Any?
          Support::JSONValue.presence(step.as_h?.try(&.[key]?))
        end

        # Ruby's `Array(step['result'])`.
        private def interaction_results(step : JSON::Any) : Array(JSON::Any)
          result = interaction_field(step, "result")
          return [] of JSON::Any unless result

          result.as_a? || [result]
        end

        # Arguments the model had not begun to write: none, an empty String,
        # or an empty object.
        private def blank_interaction_arguments?(arguments : JSON::Any?) : Bool
          case raw = arguments.try(&.raw)
          when Nil    then true
          when String then raw.empty?
          when Hash   then raw.empty?
          else             false
          end
        end
      end
    end
  end
end
