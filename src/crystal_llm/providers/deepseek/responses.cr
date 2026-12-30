# ported from lib/ruby_llm/providers/deepseek/responses.rb @ ruby_llm 2.3.0
require "json"
require "../../protocols/responses"

module CrystalLLM
  module Providers
    class DeepSeek < Provider
      # DeepSeek's dialect of the OpenAI Responses API.
      # Reasoning arrives as reasoning_text content parts
      # instead of summaries, both in responses and in the stream.
      class Responses < Protocols::Responses
        SERVER_TOOL_ALIASES = begin
          aliases = CrystalLLM::Tools::ProviderTools::Aliases.new
          aliases["web_search"] = Support::JSONValue.object(tool: {type: "web_search"})
          aliases["apply_patch"] = Support::JSONValue.object(tool: {type: "custom", name: "apply_patch"})
          aliases
        end

        SERVER_TOOL_USAGE_NAMES = {"tool_search" => "web_search", "tool_fetch" => "web_fetch"}

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          raise ArgumentError.new("DeepSeek has no thinking budget; use effort:") if thinking.try(&.budget)

          super
        end

        # DeepSeek counts searches and page opens in usage, unlike tool_usage
        # on the other Responses APIs.
        def parse_server_tool_use(response : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          counts = {} of String => Int64
          Support::JSONValue.dig?(response, "usage", "server_tool_use").try(&.as_h?).try(&.each do |tool, count|
            requests = Support::JSONValue.integer?(count)
            counts["#{SERVER_TOOL_USAGE_NAMES.fetch(tool, tool)}_requests"] = requests if requests
          end)
          counts
        end

        def apply_end_user(payload : Payload, identifier : String) : Payload
          payload.merge({"user_id" => JSON::Any.new(identifier)})
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          if data["type"]?.try(&.as_s?) == "response.reasoning_text.delta"
            return chunk(thinking: Thinking.build(text: Support::JSONValue.string?(data["delta"]?)))
          end

          super
        end

        def parse_reasoning_summary(output : Array(JSON::Any)) : String?
          texts = output.select { |item| Chat.item_type(item) == "reasoning" }.flat_map do |item|
            (item["content"]?.try(&.as_a?) || [] of JSON::Any).compact_map do |part|
              fields = part.as_h?
              next unless fields && fields["type"]?.try(&.as_s?) == "reasoning_text"

              Support::JSONValue.string?(fields["text"]?)
            end
          end

          texts.empty? ? super : texts.join("\n")
        end

        def render_assistant_items(message : Message) : Array(JSON::Any)
          items = super
          thinking = message.thinking
          return items if message.raw_content || thinking.nil? || thinking.text.to_s.empty? || thinking.signature

          items.unshift(render_reasoning_item(thinking))
        end

        def render_reasoning_item(thinking : Thinking) : JSON::Any
          json_value({type: "reasoning", content: [{type: "reasoning_text", text: thinking.text}]})
        end

        def render_tool_items(message : Message) : Array(JSON::Any)
          [json_value({
            type:    "function_call_output",
            call_id: message.provider_call_id,
            output:  render_content(message.content, message.attachments),
          })]
        end

        def render_provider_file(file : Attachment) : Protocols::ChatCompletions::Media::Part
          raise UnsupportedAttachmentError.new(file.mime_type) unless file.image?

          json(type: "input_image", file_id: file.provider_file_id)
        end

        def render_document(document : Attachment) : Protocols::ChatCompletions::Media::Part
          raise UnsupportedAttachmentError.new(document.mime_type)
        end

        def supported_attachment?(attachment : Attachment) : Bool
          return attachment.image? if attachment.provider_file?

          %w[image text].includes?(attachment.type)
        end
      end
    end
  end
end
