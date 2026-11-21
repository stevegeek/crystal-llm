# ported from lib/ruby_llm/protocols/gemini/tools.rb @ ruby_llm 2.2.3
require "json"
require "uuid"
require "./media"
require "./schemas"

module CrystalLLM
  module Protocols
    class Gemini < Protocol
      # Tools methods for the Gemini API implementation.
      #
      # Divergences from ruby_llm:
      # - `sign_step` finds the function calls ruby_llm rendered by their
      #   Symbol keys, which a model's replayed parts (String keys) never
      #   match. Here every part has String keys, so the message formatter
      #   signs only the steps it rendered itself, never replayed parts. It is
      #   public because the formatter calls it (ruby_llm: `send`).
      # - The model generation is compared as a number, not a `Gem::Version`.
      module Tools
        MULTIMODAL_FUNCTION_RESPONSE_GENERATION = 3.0

        # The signature Google documents for a function call Gemini did not
        # make, such as one from another provider. Vertex AI accepts no other.
        PLACEHOLDER_SIGNATURE = "skip_thought_signature_validator"

        TOOL_CHOICE_MODES = %w[auto none required]

        def render_tools(tools : ToolSet) : Array(Media::Part)
          return [] of Media::Part if tools.empty?

          [json(functionDeclarations: tools.values.map { |tool| function_declaration_for(tool) })]
        end

        # Gemini signs only the first of parallel calls, so each call goes back
        # with its own signature or none, never one another part carried.
        def render_tool_call(msg : Message) : Array(Media::Part)
          parts = [] of Media::Part

          content = msg.content
          text = content unless content.nil? || content.empty?
          parts.concat(Media.render_content(text, msg.attachments))

          msg.tool_calls.each do |tool_call|
            part = json(functionCall: {name: tool_call.name, args: tool_call.arguments})
            tool_call.thought_signature.try { |signature| part["thoughtSignature"] = JSON::Any.new(signature) }
            parts << part
          end

          parts
        end

        def render_tool_result(msg : Message, function_name : String? = nil) : Array(Media::Part)
          function_name ||= msg.tool_call_id
          content = msg.content
          content = nil if content && content.empty?
          content = "(no output)" if content.nil? && msg.attachments.empty?

          texts, files = split_text_attachments(msg.attachments)
          response_content = Media.render_content(content) + texts.map { |text| Media.render_content_attachment(text) }
          function_response = json(
            name: function_name,
            response: {name: function_name, content: response_content}
          )

          media_parts, sibling_parts = partition_tool_result_attachments(files)
          function_response["parts"] = json_value(media_parts) unless media_parts.empty?

          [json(functionResponse: function_response)] + sibling_parts
        end

        def parse_tool_calls(data : JSON::Any | Hash(String, JSON::Any) | Nil) : Hash(String, ToolCall)?
          parts = dig(data, "candidates", 0, "content", "parts").try(&.as_a?)
          return nil unless parts

          tool_calls = {} of String => ToolCall
          parts.each do |part|
            function_data = truthy_value(dig(part, "functionCall"))
            next unless function_data

            id = UUID.random.to_s
            thought_signature = Support::JSONValue.string?(
              truthy_value(dig(part, "thoughtSignature")) || truthy_value(dig(part, "thought_signature")))

            tool_calls[id] = ToolCall.new(
              id: id,
              name: Support::JSONValue.string?(dig(function_data, "name")),
              arguments: truthy_value(dig(function_data, "args")).try(&.as_h?) || {} of String => JSON::Any,
              thought_signature: thought_signature
            )
          end

          tool_calls.empty? ? nil : tool_calls
        end

        # Gemini 3 refuses a step of the current turn whose first function
        # call carries no signature.
        #
        # :nodoc:
        def sign_step(parts : Array(Media::Part)) : Array(Media::Part)
          first_call = parts.index(&.has_key?("functionCall"))
          return parts if first_call.nil? || parts[first_call].has_key?("thoughtSignature")

          parts.map_with_index do |part, index|
            index == first_call ? part.merge({"thoughtSignature" => JSON::Any.new(PLACEHOLDER_SIGNATURE)}) : part
          end
        end

        # Vertex refuses text parts beside a functionResponse, so text files
        # travel inside its response.
        private def split_text_attachments(attachments : Array(Attachment)) : {Array(Attachment), Array(Attachment)}
          attachments.partition { |attachment| attachment.type == "text" && !attachment.provider_file? }
        end

        # functionResponse.parts only accepts inline bytes, and pre-Gemini 3 models reject it
        private def partition_tool_result_attachments(
          attachments : Array(Attachment),
        ) : {Array(Media::Part), Array(Media::Part)}
          return {[] of Media::Part, [] of Media::Part} if attachments.empty?

          parts = attachments.map { |attachment| Media.render_content_attachment(attachment) }
          return {[] of Media::Part, parts} unless multimodal_function_responses_supported?(@model)

          parts.partition(&.has_key?("inline_data"))
        end

        # Neither the model listing nor the registry distinguishes a Gemini
        # generation, so the id is the only signal available. The -latest
        # aliases always track the newest release.
        private def multimodal_function_responses_supported?(model : Model | String | Nil) : Bool
          id = model.is_a?(Model) ? model.id : model.to_s
          return false unless id.starts_with?("gemini-")
          return true if id.ends_with?("-latest")

          generation = id.match(/\Agemini-(\d+(?:\.\d+)?)(?:-|\z)/).try(&.[1])
          generation ? generation.to_f64 >= MULTIMODAL_FUNCTION_RESPONSE_GENERATION : false
        end

        private def function_declaration_for(tool : Tool) : Hash(String, JSON::Any)
          parameters_schema = tool.parameters_schema ||
                              Tool::SchemaDefinition.from_parameters(tool.declared_parameters).try(&.json_schema)

          declaration = json(name: tool.name, description: tool.description)

          if parameters_schema
            declaration["parametersJsonSchema"] = JSON::Any.new(Schemas.render_schema(parameters_schema))
          end

          return declaration if tool.provider_options.empty?

          Support::Utils.deep_merge(declaration, tool.provider_options)
        end

        private def build_tool_config(tool_choice : JSON::Any) : Hash(String, JSON::Any)
          config = {"mode" => forced_tool_choice?(tool_choice) ? JSON::Any.new("any") : tool_choice}
          # Use allowedFunctionNames to simulate specific tool choice
          config["allowedFunctionNames"] = JSON::Any.new([tool_choice]) if specific_tool_choice?(tool_choice)
          {"functionCallingConfig" => JSON::Any.new(config)}
        end

        private def forced_tool_choice?(tool_choice : JSON::Any) : Bool
          tool_choice.as_s? == "required" || specific_tool_choice?(tool_choice)
        end

        private def specific_tool_choice?(tool_choice : JSON::Any) : Bool
          !TOOL_CHOICE_MODES.includes?(tool_choice.as_s?)
        end
      end
    end
  end
end
