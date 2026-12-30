# ported from lib/ruby_llm/protocols/perplexity/agent.rb @ ruby_llm 2.3.0
require "json"
require "../responses"
require "../anthropic"

module CrystalLLM
  module Protocols
    module Perplexity
      # Perplexity's Agent API, a dialect of the Responses API. A request names
      # either a preset, which bundles a model, search settings, and
      # instructions, or a model in provider/model form.
      #
      # Divergence from ruby_llm: `parse_usage` adds the cache writes
      # Perplexity reports under another name, but not the billed cost, which
      # `Protocols::Responses` reads beside the usage through
      # `usage_reported_cost` and `reported_cost` here.
      class Agent < Responses
        PRESETS             = %w[fast low medium high xhigh wide-research]
        SERVER_TOOL_ALIASES = begin
          aliases = Protocols::Responses::SERVER_TOOL_ALIASES.dup
          aliases["web_fetch"] = Support::JSONValue.object(tool: {type: "fetch_url"})
          aliases["code_execution"] = Support::JSONValue.object(tool: {type: "sandbox"})
          aliases["code_interpreter"] = Support::JSONValue.object(tool: {type: "sandbox"})
          aliases
        end
        SERVER_TOOL_USAGE_NAMES = {
          "search_web" => "web_search",
          "fetch_url"  => "web_fetch",
          "sandbox"    => "code_execution",
        }

        def server_tool_aliases : CrystalLLM::Tools::ProviderTools::Aliases?
          SERVER_TOOL_ALIASES
        end

        def completion_url : String
          @provider.as(Providers::Perplexity).agent_url
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          max_output_tokens ||= default_max_output_tokens(model)
          payload = super(messages, tools: tools, temperature: temperature, model: model, stream: stream,
            max_output_tokens: max_output_tokens, schema: schema, thinking: thinking, citations: citations,
            caching: caching, tool_prefs: tool_prefs)
          return payload unless PRESETS.includes?(model.id)

          payload.delete("model")
          payload.merge({"preset" => JSON::Any.new(model.id)})
        end

        def parse_citations(data : JSON::Any, output : Array(JSON::Any), content : String? = nil, *,
                            streamed_parts : StreamedParts = StreamedParts.new) : Array(Citation)
          citations = super
          return citations unless citations.empty?

          results = output.select { |item| Responses::Chat.item_type(item) == "search_results" }
            .flat_map { |item| json_list(Support::JSONValue.dig?(item, "results")) }
          parse_search_results(results)
        end

        def parse_usage(usage : JSON::Any?) : Usage
          fields = usage.try(&.as_h?)
          return super unless fields

          details = Support::JSONValue.presence(fields["input_tokens_details"]?).try(&.as_h?) ||
                    {} of String => JSON::Any
          merged = {"cache_write_tokens" => details["cache_creation_input_tokens"]? || JSON::Any.new(nil)}
            .merge(details)

          super(JSON::Any.new(fields.merge({"input_tokens_details" => JSON::Any.new(merged)})))
        end

        def parse_server_tool_use(response : JSON::Any | Hash(String, JSON::Any)) : Hash(String, Int64)
          counts = {} of String => Int64
          Support::JSONValue.dig?(response, "usage", "tool_calls_details").try(&.as_h?).try(&.each do |tool, details|
            invocations = Support::JSONValue.integer?(Support::JSONValue.dig?(details, "invocation"))
            counts["#{SERVER_TOOL_USAGE_NAMES.fetch(tool, tool)}_requests"] = invocations if invocations
          end)
          counts
        end

        # Perplexity sends each function call whole, without argument deltas,
        # and announces its own web searches as function calls whose items
        # finish as search_results. Only a finished function_call item is a
        # call for the application to run.
        def build_item_added_chunk(data : Hash(String, JSON::Any)) : Chunk
          item = data["item"]?
          item && Responses::Chat.item_type(item) == "function_call" ? chunk : super
        end

        def build_item_done_chunk(data : Hash(String, JSON::Any)) : Chunk
          item = data["item"]?
          return super unless item && Responses::Chat.item_type(item) == "function_call"

          chunk tool_calls: {
            output_index(data) => ToolCall.new(provider_call_id: Support::JSONValue.string?(item["call_id"]?),
              name: Support::JSONValue.string?(item["name"]?),
              arguments: Support::JSONValue.string?(item["arguments"]?) || ""),
          }
        end

        # Perplexity rejects its own search_results and fetch_url_results
        # items as input, so a replayed turn keeps only messages, reasoning,
        # and function calls.
        def render_assistant_items(message : Message) : Array(JSON::Any)
          super.select do |item|
            type = Support::JSONValue.string?(Support::JSONValue.dig?(item, "type"))
            type.nil? || Responses::Chat::CLIENT_OUTPUT_ITEM_TYPES.includes?(type)
          end
        end

        private def default_max_output_tokens(model : Model) : Int64?
          return unless model.id.starts_with?("anthropic/")

          model.max_output_tokens || Protocols::Anthropic::DEFAULT_MAX_OUTPUT_TOKENS.to_i64
        end

        private def provider_file_references? : Bool
          false
        end

        private def reported_cost(usage : Hash(String, JSON::Any)) : Float64?
          Support::JSONValue.float?(Support::JSONValue.dig?(usage, "cost", "total_cost"))
        end
      end
    end
  end
end
