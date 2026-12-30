# ported from lib/ruby_llm/providers/chatgpt.rb @ ruby_llm 2.3.0
require "../protocols/responses"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option chatgpt_token
  nilable_string_option chatgpt_protocol
end

module CrystalLLM
  module Providers
    # ChatGPT plan usage through Sign in with ChatGPT. The app supplies
    # a plan-authorized access token on a separate context for each user.
    #
    #     context = CrystalLLM.context { |config| config.chatgpt_token = user.chatgpt_token }
    #     context.chat(provider: :chatgpt, model: "gpt-5.5").ask "Hello"
    class ChatGPT < Provider
      # Plan requests always stream, even when the caller wants one answer.
      class Responses < Protocols::Responses
        def complete(messages : Array(Message), **options) : Message
          return super(messages, **options) if options[:on_chunk]?

          super(messages, **options.merge(on_chunk: ChunkHandler.new { |_chunk| }))
        end

        def complete_request(payload : Payload, headers : Headers, *, usage_recorder : UsageRecorder? = nil,
                             progress_recorder : ProgressRecorder? = nil, on_chunk : ChunkHandler? = nil) : Message
          super(payload.merge(json(store: false, stream: true)), headers, usage_recorder: usage_recorder,
            progress_recorder: progress_recorder, on_chunk: on_chunk)
        end

        def build_chunk(data : Hash(String, JSON::Any)) : Chunk
          return super unless data["type"]? == "response.incomplete"

          @usage_tracker.try(&.observe(build_final_chunk(data)))
          raise Error.new("ChatGPT returned an incomplete response")
        end

        def parse_list_models_response(response : Transport::Response, slug : String) : Array(Model)
          response.body["models"].as_a.compact_map do |entry|
            next unless entry["visibility"]? == "list"

            Model.new(json(id: entry["slug"], name: entry["display_name"], provider: slug))
          end
        end
      end

      protocol :responses, ChatGPT::Responses

      def api_base : String
        "https://api.openai.com/v1"
      end

      def headers : Hash(String, String)
        {"Authorization" => "Bearer #{@config.chatgpt_token}"}
      end

      def self.configuration_options : Array(String)
        %w[chatgpt_token]
      end

      def self.configuration_requirements : Array(String)
        configuration_options
      end

      def self.assume_models_exist? : Bool
        true
      end
    end
  end

  Provider.register :chatgpt, Providers::ChatGPT
end
