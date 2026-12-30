# ported from lib/ruby_llm/providers/deepgram.rb @ ruby_llm 2.3.0
require "../protocols/chat_completions"
require "../protocols/deepgram"
require "./deepgram/chat"

# The options `register` defines at runtime in ruby_llm.
class CrystalLLM::Configuration
  nilable_string_option deepgram_api_key
  nilable_string_option deepgram_api_base
  nilable_string_option deepgram_protocol
end

module CrystalLLM
  module Providers
    # Integrates Deepgram transcription, speech synthesis, and chat.
    class Deepgram < Provider
      # Deepgram's dialect of the Chat Completions API.
      class ChatCompletions < Protocols::ChatCompletions
        include Providers::Deepgram::Chat
      end

      private THINK_BASE = "https://agent.deepgram.com"

      protocol :deepgram, Protocols::Deepgram
      protocol :chat_completions, ChatCompletions

      def api_base : String
        configured_api_base("deepgram_api_base", "https://api.deepgram.com",
          endpoints: /\/v1\/(?:listen|speak|think)\z/)
      end

      # Chat runs on its own host. Speech, transcription, and the model
      # listing stay on the Deepgram protocol.
      def protocol_for(model : Model?, request : Request) : Protocol.class
        request.operation ? super : fetch_protocol("chat_completions")
      end

      # :nodoc:
      def think_url : String
        "#{(@config.deepgram_api_base || THINK_BASE).chomp('/')}/v1/think"
      end

      def headers : Hash(String, String)
        {"Authorization" => "Token #{@config.deepgram_api_key}"}
      end

      # Deepgram reports failures as an err_msg alongside an err_code, which
      # the generic error parser does not know to look for.
      def parse_error(response : Transport::Response) : String?
        fields = parse_error_body(response).try(&.as_h?)
        return super unless fields

        message = fields["err_msg"]?
        return super unless message && Support::JSONValue.truthy?(message)

        message.as_s? || message.to_json
      end

      def self.configuration_options : Array(String)
        %w[deepgram_api_key deepgram_api_base]
      end

      def self.configuration_requirements : Array(String)
        %w[deepgram_api_key]
      end
    end
  end

  Provider.register :deepgram, Providers::Deepgram
end
