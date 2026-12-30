# ported from lib/ruby_llm/open_telemetry/attributes.rb @ ruby_llm 2.3.0
module CrystalLLM
  class OpenTelemetry < Instrumenter
    # The span names, kinds, and attributes of the OpenTelemetry GenAI
    # semantic conventions, read from instrumentation payloads.
    #
    # :nodoc:
    module Attributes
      alias Payload = Support::Instrumentation::Payload
      alias Value = Support::Instrumentation::Value

      OPERATIONS = {
        "agent.crystal_llm"          => "invoke_agent",
        "chat.crystal_llm"           => "chat",
        "embedding.crystal_llm"      => "embeddings",
        "image.crystal_llm"          => "generate_content",
        "speech.crystal_llm"         => "generate_content",
        "transcription.crystal_llm"  => "transcription",
        "ocr.crystal_llm"            => "ocr",
        "rerank.crystal_llm"         => "rerank",
        "moderation.crystal_llm"     => "moderation",
        "judgment.crystal_llm"       => "judgment",
        "tool_call.crystal_llm"      => "execute_tool",
        "code_execution.crystal_llm" => "crystal_llm.code_execution",
        "workflow.crystal_llm"       => "invoke_workflow",
        "workflow_step.crystal_llm"  => "crystal_llm.workflow_step",
      }
      INTERNAL_OPERATIONS = %w[
        invoke_agent execute_tool invoke_workflow crystal_llm.workflow_step crystal_llm.code_execution
      ]

      def self.span_name(operation : String, payload : Payload, *, content : Bool = false) : String
        target = case operation
                 when "invoke_agent"               then [string(payload, "agent_name")]
                 when "execute_tool"               then [string(payload, "tool_name")] + skill(payload, content: content).values
                 when "invoke_workflow"            then [string(payload, "workflow_name")]
                 when "crystal_llm.workflow_step"  then [string(payload, "workflow_step_name")]
                 when "crystal_llm.code_execution" then [text(payload["language"]?)]
                 else                                   [string(payload, "model")]
                 end
        ([operation] + target).compact.join(" ")
      end

      def self.span_kind(operation : String) : SpanKind
        INTERNAL_OPERATIONS.includes?(operation) ? SpanKind::Internal : SpanKind::Client
      end

      def self.request(operation : String, payload : Payload, *, event : String, content : Bool = false) : AttributeMap
        return workflow(operation, payload) if {"invoke_workflow", "crystal_llm.workflow_step"}.includes?(operation)
        return agent(payload) if operation == "invoke_agent"
        return tool(payload, content: content) if operation == "execute_tool"
        return code_execution_request(payload) if operation == "crystal_llm.code_execution"

        compact({
          "gen_ai.operation.name"             => operation,
          "gen_ai.provider.name"              => provider_name(string(payload, "provider")),
          "gen_ai.request.model"              => string(payload, "model"),
          "gen_ai.request.temperature"        => number(payload["temperature"]?),
          "gen_ai.request.max_tokens"         => number(payload["max_output_tokens"]?),
          "gen_ai.request.stream"             => (true if payload["streaming"]? == true),
          "gen_ai.request.reasoning.level"    => reasoning_level(payload["thinking"]?),
          "gen_ai.embeddings.dimension.count" => number(payload["dimensions"]?),
          "gen_ai.output.type"                => output_type(event, payload),
        })
      end

      def self.provider_name(slug : String?) : String?
        provider = slug ? Provider.resolve(slug) : nil
        provider ? provider.open_telemetry_name : slug
      end

      def self.reasoning_level(thinking : Value) : String?
        thinking.effort if thinking.is_a?(Thinking::Config)
      end

      def self.output_type(event : String, payload : Payload) : String?
        return "json" if present?(payload["schema"]?)
        return "image" if event == "image.crystal_llm"
        return "speech" if event == "speech.crystal_llm"

        nil
      end

      def self.response(payload : Payload) : AttributeMap
        response = payload["response"]?
        finish_reason = response.finish_reason if response.is_a?(Message)
        attributes = code_execution(payload)
        string(payload, "response_model").try { |model| attributes["gen_ai.response.model"] = model }
        attributes["gen_ai.response.finish_reasons"] = [finish_reason] if finish_reason
        if seconds = payload["time_to_first_chunk"]?.as?(Float64)
          attributes["gen_ai.response.time_to_first_chunk"] = seconds
        end
        if payload["tokens"]?
          tokens = payload["response_tokens"]?.as?(Tokens) || payload["tokens"]?.as?(Tokens)
          attributes.merge!(tokens(tokens)) if tokens
        end
        attributes
      end

      def self.tokens(tokens : Tokens) : AttributeMap
        input = [tokens.input, tokens.cache_read, tokens.cache_write].compact
        compact({
          "gen_ai.usage.input_tokens"             => (input.sum unless input.empty?),
          "gen_ai.usage.output_tokens"            => tokens.output,
          "gen_ai.usage.cache_read.input_tokens"  => tokens.cache_read,
          "gen_ai.usage.cache_write.input_tokens" => tokens.cache_write,
          "gen_ai.usage.reasoning.output_tokens"  => tokens.thinking,
        })
      end

      def self.code_execution_request(payload : Payload) : AttributeMap
        AttributeMap{"crystal_llm.code_execution.language" => text(payload["language"]?) || ""}
      end

      def self.code_execution(payload : Payload) : AttributeMap
        return AttributeMap.new unless payload.has_key?("timed_out")

        compact({
          "crystal_llm.code_execution.exit_code" => number(payload["exit_code"]?),
          "crystal_llm.code_execution.timed_out" => payload["timed_out"]?.as?(Bool),
          "crystal_llm.code_execution.duration"  => number(payload["duration"]?),
        })
      end

      def self.tool(payload : Payload, *, content : Bool) : AttributeMap
        attributes = compact({
          "gen_ai.operation.name"   => "execute_tool",
          "gen_ai.tool.name"        => string(payload, "tool_name"),
          "gen_ai.tool.call.id"     => string(payload, "tool_call_id"),
          "gen_ai.tool.description" => payload["tool"]?.as?(Tool).try(&.description),
          "gen_ai.tool.type"        => "function",
          "gen_ai.agent.name"       => string(payload, "agent_name"),
        })
        attributes.merge!(skill(payload, content: content))
      end

      # A skill name the chat does not have, or the file a call asks for,
      # is a model's argument, so it is content.
      def self.skill(payload : Payload, *, content : Bool) : Hash(String, String)
        skill = {} of String => String
        loader = payload["tool"]?
        arguments = payload["tool_arguments"]?
        return skill unless loader.is_a?(Skill::Loader) && arguments.is_a?(Hash(String, JSON::Any))

        name = arguments["skill"]?.try { |value| value.as_s? || value.to_s } || ""
        return skill unless loader.skill?(name)

        skill["gen_ai.skill.name"] = name
        if content && (resource = Skill::Loader.resource_name(name, arguments["file"]?))
          skill["gen_ai.skill.resource.name"] = resource
        end
        skill
      end

      def self.agent(payload : Payload) : AttributeMap
        compact({
          "gen_ai.operation.name"    => "invoke_agent",
          "gen_ai.agent.name"        => string(payload, "agent_name"),
          "gen_ai.agent.description" => string(payload, "agent_description"),
          "gen_ai.conversation.id"   => text(payload["chat_id"]?),
        })
      end

      def self.workflow(operation : String, payload : Payload) : AttributeMap
        compact({
          "gen_ai.operation.name"          => (operation unless operation == "crystal_llm.workflow_step"),
          "gen_ai.workflow.name"           => string(payload, "workflow_name"),
          "crystal_llm.workflow.id"        => string(payload, "workflow_id"),
          "crystal_llm.workflow.step.name" => string(payload, "workflow_step_name"),
          "crystal_llm.workflow.step.id"   => string(payload, "workflow_step_id"),
        })
      end

      # Drops the attributes without a value, as Ruby's `Hash#compact`.
      private def self.compact(attributes : Hash(String, _)) : AttributeMap
        compacted = AttributeMap.new
        attributes.each do |key, value|
          compacted[key] = value.is_a?(Int) ? value.to_i64 : value unless value.nil?
        end
        compacted
      end

      private def self.string(payload : Payload, key : String) : String?
        payload[key]?.as?(String)
      end

      # A payload value Ruby turns into a String with `to_s`.
      private def self.text(value : Value) : String?
        case value
        when String, Int32, Int64, Float64, Bool then value.to_s
        when JSON::Any                           then value.raw.nil? ? nil : (value.as_s? || value.to_json)
        end
      end

      private def self.number(value : Value) : Int64 | Float64 | Nil
        case value
        when Int32, Int64 then value.to_i64
        when Float64      then value
        end
      end

      # Ruby's truthiness of a payload value.
      private def self.present?(value : Value) : Bool
        !value.nil? && value != false && !(value.is_a?(JSON::Any) && value.raw.nil?)
      end
    end
  end
end
