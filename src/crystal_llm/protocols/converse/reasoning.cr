# ported from lib/ruby_llm/protocols/converse/reasoning.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Protocols
    class Converse < Protocol
      # Reasoning request fields for Bedrock Converse, whose shape depends on
      # the model family.
      #
      # Divergence: the rendered fields and the schemas Bedrock publishes are
      # read with String keys, where ruby_llm symbolizes them.
      module Reasoning
        RANGED_EFFORTS                = %w[low medium high]
        MINIMUM_BUDGET_TOKENS         = 1_i64
        NOVA_DEFAULT_REASONING_EFFORT = "low"

        alias Fields = Hash(String, JSON::Any)

        def self.render_reasoning_fields(thinking : Thinking::Config?, model : Model?,
                                         max_output_tokens : Int64? = nil) : Fields?
          return nil unless thinking && thinking.enabled?
          return render_nova_reasoning_fields(thinking, model) if nova_model?(model)
          return disabled_reasoning_fields(model) if thinking.enabled == false
          return render_adaptive_reasoning_fields(thinking) if adaptive_thinking?(thinking, model)

          effort = thinking.effort.to_s
          budget = reasoning_budget(thinking, effort, model, max_output_tokens)
          return Support::JSONValue.object(reasoning_config: {type: "enabled", budget_tokens: budget}) if budget

          render_effort_fields(effort, model) unless effort.empty?
        end

        def self.disabled_reasoning_fields(model : Model?) : Fields
          return Support::JSONValue.object(thinking: {type: "between_tools"}) if between_tools_off?(model)

          Support::JSONValue.object(reasoning_config: {type: "disabled"})
        end

        def self.between_tools_off?(model : Model?) : Bool
          return false unless model

          provider = model.provider_class
          return false unless provider

          provider.responds_to?(:between_tools_off?) && provider.between_tools_off?(model.id)
        end

        # Models that publish a reasoning_config enum, such as OpenAI's GPT
        # models, take the effort as its value and reject reasoning_effort.
        def self.render_effort_fields(effort : String, model : Model?) : Fields?
          return Support::JSONValue.object(reasoning_config: effort) if reasoning_config_schema(model)

          Support::JSONValue.object(reasoning_effort: effort) unless effort == "none"
        end

        # Claude generations that take an effort but no budget only think
        # adaptively, and reject a reasoning_config that enables a budget.
        def self.adaptive_thinking?(thinking : Thinking::Config, model : Model?) : Bool
          return false unless thinking.budget.nil?
          return false unless claude_model?(model)

          registered = registered_model(model)
          !registered.nil? && !registered.reasoning_option("effort").nil? &&
            registered.reasoning_option("budget_tokens").nil?
        end

        def self.render_adaptive_reasoning_fields(thinking : Thinking::Config) : Fields?
          effort = thinking.effort.to_s
          return nil if effort == "none"
          return Support::JSONValue.object(thinking: {type: "adaptive"}) if effort.empty?

          Support::JSONValue.object(thinking: {type: "adaptive"}, output_config: {effort: effort})
        end

        # Inference profile ARNs and unlisted regional ids carry no reasoning
        # options of their own, so use another entry for the same model.
        def self.registered_model(model : Model?) : Model?
          return nil unless model
          return model unless model.reasoning_options.empty?

          foundation_id = Chat.foundation_model_id(model.id)
          CrystalLLM.models.all.find do |candidate|
            candidate.provider == "bedrock" && !candidate.reasoning_options.empty? &&
              Chat.foundation_model_id(candidate.id) == foundation_id
          end
        end

        def self.claude_model?(model : Model?) : Bool
          Chat.foundation_model_id(model.try(&.id)).starts_with?("anthropic.claude")
        end

        def self.nova_model?(model : Model?) : Bool
          Chat.foundation_model_id(model.try(&.id)).starts_with?("amazon.nova")
        end

        # Nova 2 takes reasoningConfig with an effort level instead of a token
        # budget, and rejects an enabled reasoningConfig that names no effort.
        def self.render_nova_reasoning_fields(thinking : Thinking::Config, model : Model?) : Fields?
          if budget = thinking.budget
            raise ArgumentError.new(
              "#{model.try(&.id)} takes a reasoning effort, not a token budget of #{budget}. " \
              "Pass with_thinking(effort:) instead.")
          end

          return Support::JSONValue.object(reasoningConfig: {type: "disabled"}) if thinking.enabled == false

          effort = thinking.effort.to_s
          return nil if effort == "none"

          effort = NOVA_DEFAULT_REASONING_EFFORT if effort.empty?
          Support::JSONValue.object(reasoningConfig: {type: "enabled", maxReasoningEffort: effort})
        end

        def self.reasoning_budget(thinking : Thinking::Config, effort : String, model : Model?,
                                  max_output_tokens : Int64?) : Int64?
          if budget = thinking.budget
            return budget
          end
          return nil if effort == "none"
          return toggle_budget(thinking, model) if effort.empty?

          schema = reasoning_budget_schema(model)
          schema && effort_budget_tokens(effort, schema, max_output_tokens)
        end

        # Claude generations that take a budget have no bare switch, so
        # turning thinking on sends the smallest budget the model accepts.
        def self.toggle_budget(thinking : Thinking::Config, model : Model?) : Int64?
          return nil unless thinking.enabled == true && claude_model?(model)

          minimum = registered_model(model).try(&.reasoning_option("budget_tokens")).try(&.["min"]?)
          minimum_value = minimum.try(&.raw)
          {minimum_value, MINIMUM_BUDGET_TOKENS}.max if minimum_value.is_a?(Int64)
        end

        def self.reasoning_budget_schema(model : Model?) : Fields?
          request_fields_schema(model) { |schema| Support::JSONValue.dig?(schema, "reasoningConfig", "budgetTokens") }
        end

        def self.reasoning_config_schema(model : Model?) : Fields?
          request_fields_schema(model) do |schema|
            config = schema["reasoning_config"]?
            fields = config.try(&.as_h?)
            config if fields && Support::JSONValue.string?(fields["type"]?) == "enum"
          end
        end

        # Bedrock only publishes Converse metadata for some regional entries,
        # so use the schema from another entry for the same foundation model
        # when needed.
        def self.request_fields_schema(model : Model?, &block : Fields -> JSON::Any?) : Fields?
          schema = published_schema(model, &block)
          return schema if schema
          return unless model

          foundation_id = Chat.foundation_model_id(model.id)
          CrystalLLM.models.all.each do |candidate|
            next unless candidate.provider == "bedrock" && candidate.id != model.id
            next unless Chat.foundation_model_id(candidate.id) == foundation_id

            if schema = published_schema(candidate, &block)
              return schema
            end
          end

          nil
        end

        def self.published_schema(model : Model?, & : Fields -> JSON::Any?) : Fields?
          raw_schema = model.try { |entry| Support::JSONValue.dig?(entry.metadata, "converse", "additionalRequestFieldsSchema") }
          text = raw_schema.try(&.as_s?)
          return unless text

          schema = JSON.parse(text).as_h?
          found = schema ? yield(schema) : nil
          found.try(&.as_h?)
        rescue JSON::ParseException
          nil
        end

        # Models that take a budget reject reasoning_effort, so effort has to
        # become a budget. Bedrock names the levels of an enumerated budget
        # after the efforts they stand for; otherwise the effort spans the
        # range the schema allows.
        def self.effort_budget_tokens(effort : String, schema : Fields, max_output_tokens : Int64?) : Int64?
          budget = enumerated_budget(effort, schema) || ranged_budget(effort, schema)
          return nil unless budget

          minimum_value = schema["minimum"]?.try(&.raw)
          minimum = minimum_value.is_a?(Int64) ? minimum_value : MINIMUM_BUDGET_TOKENS
          return {budget, minimum}.max unless max_output_tokens

          budget.clamp(minimum, {max_output_tokens - 1, minimum}.max)
        end

        def self.enumerated_budget(effort : String, schema : Fields) : Int64?
          levels = schema["enum"]?.try(&.as_h?)
          level = levels.try(&.[effort]?).try(&.raw)
          level if level.is_a?(Int64)
        end

        def self.ranged_budget(effort : String, schema : Fields) : Int64?
          minimum = schema["minimum"]?.try(&.raw)
          maximum = schema["maximum"]?.try(&.raw)
          return nil unless minimum.is_a?(Int64) && maximum.is_a?(Int64)

          case effort
          when "low"    then minimum
          when "medium" then minimum + ((maximum - minimum) // 2)
          when "high"   then maximum
          else               raise ArgumentError.new(unknown_effort_message(effort, schema))
          end
        end

        def self.unknown_effort_message(effort : String, schema : Fields) : String
          levels = schema["enum"]?.try(&.as_h?).try(&.keys) || [] of String
          levels |= RANGED_EFFORTS
          "Bedrock has no reasoning budget for effort #{effort.inspect}. " \
          "Use #{levels.join(", ")}, or pass an explicit budget."
        end
      end
    end
  end
end
