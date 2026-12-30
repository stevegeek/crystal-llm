# ported from lib/ruby_llm/providers/bedrock/anthropic.rb @ ruby_llm 2.3.0
require "base64"
require "json"
require "../../protocols/anthropic"
require "../../protocols/converse"
require "../../protocols/bedrock/event_stream"

module CrystalLLM
  module Providers
    class Bedrock < Provider
      # The Anthropic Messages API on Bedrock's InvokeModel endpoints, which
      # serve every Claude model and cross-region inference profile. Unlike
      # Converse, it carries Anthropic's own features, such as tool search,
      # so a prompt cache survives the tools a model loads on demand.
      class Anthropic < Protocols::Anthropic
        include Protocols::Bedrock::EventStream
        include Protocols::Anthropic::InlineSources

        ANTHROPIC_VERSION = "bedrock-2023-05-31"
        TOOL_SEARCH_BETA  = "tool-search-tool-2025-10-19"

        def completion_url : String
          model_path(request_model.id, "invoke")
        end

        def stream_url : String
          model_path(request_model.id, "invoke-with-response-stream")
        end

        # Bedrock counts tokens for the foundation model, not for the
        # inference profiles that serve it.
        def count_tokens_url : String
          model_path(Protocols::Converse::Chat.foundation_model_id(request_model.id), "count-tokens")
        end

        def render_payload(messages : Array(Message), *, tools : ToolSet, temperature : Float64?, model : Model,
                           stream : Bool = false, max_output_tokens : Int64? = nil, schema : Payload? = nil,
                           thinking : Thinking::Config? = nil, citations : Bool = false, caching : Caching = nil,
                           tool_prefs : Payload? = nil) : Payload
          payload = inline_payload_sources(super.reject("model", "stream"))
          payload.merge({"anthropic_version" => JSON::Any.new(ANTHROPIC_VERSION)})
        end

        def render_count_tokens_payload(messages : Array(Message), *, tools : ToolSet, model : Model,
                                        tool_prefs : Payload? = nil, thinking : Thinking::Config? = nil,
                                        schema : Payload? = nil, citations : Bool = false,
                                        caching : Caching = nil) : Payload
          counted = super
          if settings = counted["thinking"]?.try(&.as_h?)
            counted["thinking"] = JSON::Any.new(settings.reject("block_binding"))
          end
          counted
        end

        def parse_count_tokens_response(response : Transport::Response) : Int64
          response.body["inputTokens"].as_i64
        end

        # The body names the foundation model; pricing and the transcript
        # follow the inference profile or ARN that was called.
        def parse_response_model_id(data : Hash(String, JSON::Any)) : String?
          called_model_id(super)
        end

        def parse_model_id(data : Hash(String, JSON::Any)) : String?
          called_model_id(super)
        end

        def called_model_id(named : String?) : String?
          named && (@model.try(&.id) || named)
        end

        private def provider_file_references? : Bool
          false
        end

        private def sync_response(payload : Payload, additional_headers : Headers = Headers.new) : Message
          headers = beta_headers(additional_headers, payload)
          url = completion_url
          response = @connection.post(url, render_invoke_body(payload, headers).to_json, usage: @usage_tracker) do |request|
            without_beta_header(headers).each { |name, value| request.headers[name] = value }
          end
          with_advisor_usage { parse_completion_response(response) }
        end

        def stream_events(url : String, payload, additional_headers : Hash(String, String) = {} of String => String,
                          &handler : Hash(String, JSON::Any) ->) : Transport::Response
          body = render_invoke_body(payload.as(Payload), additional_headers).to_json
          super(url, body, without_beta_header(additional_headers), &handler)
        end

        private def post_count_tokens(payload : Payload) : Transport::Response
          body = payload.reject("model").merge({
            "anthropic_version" => JSON::Any.new(ANTHROPIC_VERSION),
            "max_tokens"        => JSON::Any.new(1_i64),
          })
          body = render_invoke_body(body, beta_headers(Headers.new, payload)).to_json
          request = json(input: {invokeModel: {body: Base64.strict_encode(body)}})
          url = count_tokens_url
          @connection.post(url, request.to_json)
        end

        # Bedrock still gates the tool search tool behind its beta.
        private def beta_headers(additional_headers : Headers, payload : Payload) : Headers
          headers = super
          tools = Protocols::Converse.json_list(payload["tools"]?)
          tools.any? { |tool| search_tool?(tool) } ? add_beta(headers, TOOL_SEARCH_BETA) : headers
        end

        # InvokeModel takes Anthropic's betas in the body, not as a header.
        private def render_invoke_body(payload : Payload, headers : Headers) : Payload
          betas = canonical_beta_headers(headers)[Chat::BETA_HEADER]?.to_s.split(',').map(&.strip).reject(&.empty?)
          return payload if betas.empty?

          existing = Protocols::Converse.json_list(payload["anthropic_beta"]?).compact_map(&.as_s?)
          payload.merge({"anthropic_beta" => Support::JSONValue.from((existing + betas).uniq)})
        end

        private def without_beta_header(headers : Headers) : Headers
          canonical_beta_headers(headers).reject(Chat::BETA_HEADER)
        end

        # Application inference profile ARNs contain '/', which Bedrock
        # expects escaped inside the model segment.
        private def model_path(model_id : String?, action : String) : String
          "/model/#{model_id.to_s.gsub('/', "%2F")}/#{action}"
        end
      end
    end
  end
end
