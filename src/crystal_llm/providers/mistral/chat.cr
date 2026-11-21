# ported from lib/ruby_llm/providers/mistral/chat.rb @ ruby_llm 2.2.3
require "json"

module CrystalLLM
  module Providers
    class Mistral < Provider
      # Chat methods for Mistral API
      module Chat
        PROMPT_CACHE_OPTIONS = %w[key]
        FINISH_REASONS       = Protocols::ChatCompletions::Chat::FINISH_REASONS.merge({"model_length" => "max_tokens"})

        def render_payload(messages : Array(Message), *, tools : Protocol::ToolSet, temperature : Float64?,
                           model : Model, stream : Bool = false, max_output_tokens : Int64? = nil,
                           schema : Protocol::Payload? = nil, thinking : Thinking::Config? = nil,
                           citations : Bool = false, caching : Protocol::Caching = nil,
                           tool_prefs : Protocol::Payload? = nil) : Protocol::Payload
          raise ArgumentError.new("Mistral has no thinking budget; use effort:") if thinking.try(&.budget)

          payload = super
          payload.delete("stream_options")
          normalize_required_tool_choice(payload)
          payload.merge!(prompt_cache_params(caching)) if caching
          payload
        end

        private def finish_reasons : Hash(String, String)
          FINISH_REASONS
        end

        # A tool that supplies numbered sources gets reference chunks back,
        # whose reference_ids are the keys of that tool's own result.
        private def extract_citations(message_data : Hash(String, JSON::Any), data : Hash(String, JSON::Any),
                                      content : String?) : Array(Citation)
          references = reference_citations(message_data["content"]?)
          references.empty? ? super : references
        end

        private def parse_chunk_citations(delta : Hash(String, JSON::Any),
                                          data : Hash(String, JSON::Any)) : Array(Citation)
          references = reference_citations(delta["content"]?, offsets: false)
          references.empty? ? super : references
        end

        private def reference_citations(content : JSON::Any?, *, offsets : Bool = true) : Array(Citation)
          parts = content.try(&.as_a?)
          return [] of Citation unless parts

          position = 0
          parts.flat_map do |part|
            if Support::JSONValue.string?(Support::JSONValue.dig?(part, "type")) == "text"
              position += reference_text(Support::JSONValue.dig?(part, "text")).size
            end
            json_list(Support::JSONValue.dig?(part, "reference_ids")).map do |id|
              source_index = Support::JSONValue.integer?(id)
              if offsets
                Citation.new(source_index: source_index, start_index: position, end_index: position)
              else
                Citation.new(source_index: source_index)
              end
            end
          end
        end

        # Ruby's `to_s` of a text part's text.
        private def reference_text(text : JSON::Any?) : String
          return "" if text.nil? || text.raw.nil?

          text.as_s? || text.to_json
        end

        private def render_role(role : String) : String
          role
        end

        private def openai_prompt_caching? : Bool
          false
        end

        private def prompt_cache_params(caching : Protocol::Caching) : Protocol::Payload
          options = prompt_cache_options(caching)

          params = Protocol::Payload.new
          truthy_value(options["key"]?).try { |key| params["prompt_cache_key"] = key }
          params
        end

        private def prompt_cache_options(caching : Protocol::Caching) : Protocol::Payload
          options = caching.is_a?(Hash) ? caching : Protocol::Payload.new
          unsupported = options.keys - PROMPT_CACHE_OPTIONS
          return options if unsupported.empty?

          raise ArgumentError.new("Mistral prompt caching accepts :key, got #{format_cache_option_keys(unsupported)}")
        end

        private def cache_option_names : Array(String)?
          PROMPT_CACHE_OPTIONS
        end

        private def format_cache_option_keys(keys : Array(String)) : String
          keys.join(", ") { |key| ":#{key}" }
        end

        # extra_content carries Gemini's thought signatures on Google's
        # OpenAI-compatible endpoints, and Mistral refuses any field it does
        # not define.
        def render_tool_calls(tool_calls : Enumerable(ToolCall)?) : Array(JSON::Any)?
          super.try(&.map { |call| JSON::Any.new(call.as_h.reject("extra_content")) })
        end

        def build_tool_choice(tool_choice : JSON::Any | String | Symbol) : JSON::Any
          name = tool_choice.is_a?(JSON::Any) ? Support::JSONValue.string?(tool_choice) : tool_choice.to_s
          return JSON::Any.new("any") if name == "required"

          Protocols::ChatCompletions::Tools.build_tool_choice(tool_choice)
        end

        private def normalize_required_tool_choice(payload : Protocol::Payload) : Nil
          tools = payload["tools"]?.try(&.as_a?)
          return unless payload["tool_choice"]?.try(&.as_s?) == "any" && tools && tools.size == 1

          function_name = Support::JSONValue.dig?(tools.first, "function", "name")
          return unless function_name && Support::JSONValue.truthy?(function_name)

          payload["tool_choice"] = json_value({type: "function", function: {name: function_name}})
        end

        # Mistral carries reasoning in content blocks, not in the top-level
        # reasoning fields the rest of the Chat Completions family uses.
        private def render_message_content(msg : Message, *,
                                           caching : Protocol::Caching = nil) : Protocols::ChatCompletions::Media::Content
          formatted_content = super
          return formatted_content unless msg.role == "assistant" && msg.thinking

          content_blocks = build_thinking_blocks(msg)
          append_formatted_content(content_blocks, formatted_content)

          content_blocks
        end

        private def render_thinking(msg : Message) : Protocol::Payload
          Protocol::Payload.new
        end

        private def build_thinking_blocks(msg : Message) : Array(JSON::Any)
          text = msg.thinking.try(&.text)
          signature = own_signature(msg)

          if text
            block = json(type: "thinking", thinking: [{type: "text", text: text}], signature: signature)
            [JSON::Any.new(compact(block))]
          elsif signature
            [json_value({type: "thinking", signature: signature})]
          else
            [] of JSON::Any
          end
        end

        private def append_formatted_content(content_blocks : Array(JSON::Any),
                                             formatted_content : Protocols::ChatCompletions::Media::Content) : Nil
          case formatted_content
          when Array
            content_blocks.concat(formatted_content)
          when String
            content_blocks << json_value({type: "text", text: formatted_content}) unless formatted_content.empty?
          end
        end
      end
    end
  end
end
